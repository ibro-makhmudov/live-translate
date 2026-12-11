import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

enum AudioError: Error, CustomStringConvertible {
    case coreAudio(String, OSStatus)
    case message(String)

    var description: String {
        switch self {
        case .coreAudio(let what, let status): return "\(what) failed (OSStatus \(status))"
        case .message(let text): return text
        }
    }
}

/// Mono float at any rate in, 16 kHz mono float out.
final class Resampler {
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var inFormat: AVAudioFormat?

    func convert(_ mono: [Float], rate: Double) -> [Float] {
        guard !mono.isEmpty, rate > 0 else { return [] }
        if rate == 16000 { return mono }
        if converter == nil || inFormat?.sampleRate != rate {
            inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
            converter = inFormat.flatMap { AVAudioConverter(from: $0, to: outFormat) }
        }
        guard let converter, let inFormat,
              let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(mono.count)),
              let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(Double(mono.count) * 16000 / rate) + 64)
        else { return [] }
        inBuf.frameLength = AVAudioFrameCount(mono.count)
        mono.withUnsafeBufferPointer { inBuf.floatChannelData![0].update(from: $0.baseAddress!, count: mono.count) }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: outBuf, error: &error) { _, inputStatus in
            if fed { inputStatus.pointee = .noDataNow; return nil }
            fed = true
            inputStatus.pointee = .haveData
            return inBuf
        }
        guard status != .error else { return [] }
        return Array(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: Int(outBuf.frameLength)))
    }
}

private func downmix(_ abl: UnsafePointer<AudioBufferList>, _ asbd: AudioStreamBasicDescription) -> [Float] {
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: abl))
    guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32,
          let first = buffers.first, first.mData != nil else { return [] }
    if asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 {
        let frames = Int(first.mDataByteSize) / 4
        var mono = [Float](repeating: 0, count: frames)
        var used: Float = 0
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let p = data.assumingMemoryBound(to: Float.self)
            used += 1
            for i in 0..<min(frames, Int(buffer.mDataByteSize) / 4) { mono[i] += p[i] }
        }
        if used > 1 { for i in 0..<frames { mono[i] /= used } }
        return mono
    }
    let channels = max(Int(asbd.mChannelsPerFrame), 1)
    let frames = Int(first.mDataByteSize) / (4 * channels)
    let p = first.mData!.assumingMemoryBound(to: Float.self)
    var mono = [Float](repeating: 0, count: frames)
    for i in 0..<frames {
        var sum: Float = 0
        for c in 0..<channels { sum += p[i * channels + c] }
        mono[i] = sum / Float(channels)
    }
    return mono
}

private func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T,
                         qualifier: UnsafeRawPointer? = nil, qualifierSize: UInt32 = 0) -> OSStatus {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(object, &address, qualifierSize, qualifier, &size, &value)
}

/// Everything the Mac plays (except this app), captured with a Core Audio process tap. No audio driver needed.
final class SystemAudioTap {
    private let queue = DispatchQueue(label: "livetranslate.tap")
    private let resampler = Resampler()
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var formatListener: AudioObjectPropertyListenerBlock?
    private let onSamples: ([Float]) -> Void
    private let onError: (String) -> Void

    init(onSamples: @escaping ([Float]) -> Void, onError: @escaping (String) -> Void) {
        self.onSamples = onSamples
        self.onError = onError
    }

    /// Runs on `queue`. Core Audio may still be reconfiguring right after a change, so one retry.
    private func restart(_ why: String) {
        Log.write("\(why), restarting tap")
        close()
        do { try open() } catch {
            Log.write("tap restart failed, retrying: \(error)")
            queue.asyncAfter(deadline: .now() + 0.5) { [self] in
                close()
                do { try open() } catch { onError("System audio capture stopped: \(error). Restart LiveTranslate.") }
            }
        }
    }

    func start() throws {
        try queue.sync { try open() }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.restart("default output device changed")
        }
        outputListener = listener
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
    }

    func stop() {
        if let listener = outputListener {
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                     mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
            outputListener = nil
        }
        queue.sync { close() }
    }

    private func open() throws {
        var excluded: [AudioObjectID] = []
        var pid = getpid()
        var ownProcess = AudioObjectID(kAudioObjectUnknown)
        if property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyTranslatePIDToProcessObject, &ownProcess,
                    qualifier: &pid, qualifierSize: UInt32(MemoryLayout<pid_t>.size)) == noErr, ownProcess != kAudioObjectUnknown {
            excluded = [ownProcess]
        }
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        description.uuid = UUID()
        description.name = "LiveTranslate"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else { throw AudioError.coreAudio("creating the system audio tap", status) }

        var format = AudioStreamBasicDescription()
        status = property(tapID, kAudioTapPropertyFormat, &format)
        guard status == noErr, format.mSampleRate > 0 else { close(); throw AudioError.coreAudio("reading the tap format", status) }

        // A Bluetooth headset drops to 16 or 24 kHz when a call opens its microphone; the tap must follow.
        var formatAddress = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                       mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let formatChanged: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.restart("tap format changed")
        }
        formatListener = formatChanged
        AudioObjectAddPropertyListenerBlock(tapID, &formatAddress, queue, formatChanged)

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "LiveTranslate",
            kAudioAggregateDeviceUIDKey: "livetranslate-\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else { close(); throw AudioError.coreAudio("creating the aggregate device", status) }

        status = AudioDeviceCreateIOProcIDWithBlock(&ioProc, aggregateID, nil) { [weak self] _, input, _, _, _ in
            let mono = downmix(input, format)
            guard !mono.isEmpty, let self else { return }
            self.queue.async { self.onSamples(self.resampler.convert(mono, rate: format.mSampleRate)) }
        }
        guard status == noErr else { close(); throw AudioError.coreAudio("creating the audio callback", status) }
        status = AudioDeviceStart(aggregateID, ioProc)
        guard status == noErr else { close(); throw AudioError.coreAudio("starting the tap", status) }
        Log.write("system audio tap started: \(format.mSampleRate) Hz, \(format.mChannelsPerFrame) ch")
    }

    private func close() {
        if aggregateID != kAudioObjectUnknown {
            if let ioProc {
                AudioDeviceStop(aggregateID, ioProc)
                AudioDeviceDestroyIOProcID(aggregateID, ioProc)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        ioProc = nil
        if tapID != kAudioObjectUnknown {
            if let formatListener {
                var formatAddress = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                AudioObjectRemovePropertyListenerBlock(tapID, &formatAddress, queue, formatListener)
            }
            formatListener = nil
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }
}

final class Microphone {
    private let engine = AVAudioEngine()
    private var observer: NSObjectProtocol?
    private let queue = DispatchQueue(label: "livetranslate.mic")
    private let resampler = Resampler()
    private let onSamples: ([Float]) -> Void

    init(onSamples: @escaping ([Float]) -> Void) {
        self.onSamples = onSamples
    }

    func start(completion: @escaping (Error?) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async {
                guard granted else {
                    completion(AudioError.message("Microphone access is off. Allow it in System Settings > Privacy & Security > Microphone."))
                    return
                }
                do {
                    try self.startEngine()
                    // The engine stops itself when the input device or its format changes.
                    self.observer = NotificationCenter.default.addObserver(
                        forName: .AVAudioEngineConfigurationChange, object: self.engine, queue: .main
                    ) { [weak self] _ in
                        guard let self else { return }
                        Log.write("microphone configuration changed, restarting")
                        self.engine.inputNode.removeTap(onBus: 0)
                        do { try self.startEngine() } catch { completion(error) }
                    }
                    completion(nil)
                } catch {
                    completion(error)
                }
            }
        }
    }

    private func startEngine() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw AudioError.message("No microphone found.") }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            let mono = downmix(buffer.audioBufferList, format.streamDescription.pointee)
            guard !mono.isEmpty else { return }
            self.queue.async { self.onSamples(self.resampler.convert(mono, rate: format.sampleRate)) }
        }
        try engine.start()
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

/// Plays an audio file into the pipeline at real-time speed (for testing without a call).
final class FileSource {
    private let samples: [Float]
    private let queue = DispatchQueue(label: "livetranslate.file")
    private var timer: DispatchSourceTimer?
    private var position = 0
    private var started = Date()

    init(path: String) throws {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw AudioError.message("cannot read \(path)")
        }
        try file.read(into: buffer)
        let mono = downmix(buffer.audioBufferList, format.streamDescription.pointee)
        samples = Resampler().convert(mono, rate: format.sampleRate)
    }

    func start(onSamples: @escaping ([Float]) -> Void, onEnd: @escaping () -> Void) {
        started = Date()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [self] in
            let due = min(samples.count, Int(Date().timeIntervalSince(started) * 16000))
            if due > position {
                onSamples(Array(samples[position..<due]))
                position = due
            }
            if position >= samples.count {
                timer.cancel()
                onEnd()
            }
        }
        self.timer = timer
        timer.resume()
    }
}
