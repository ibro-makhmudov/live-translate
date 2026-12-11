import CWhisper
import Foundation

struct Segment {
    let id: Int
    let source: String
    var samples: [Float]
    /// Wall-clock time the first and the last spoken sample reached this app.
    var startWall: Date
    var endWall: Date

    var duration: Double { Double(samples.count) / 16000 }
}

/// Cuts a 16 kHz stream into phrases at pauses, using the Silero VAD that ships with whisper.cpp.
/// Audio without speech never leaves this class, so Whisper cannot hallucinate on silence or noise.
final class Segmenter {
    static let frame = 512
    private static let frameSeconds = Double(frame) / 16000
    private static var nextID = 0
    private static let idLock = NSLock()

    let source: String
    private let vad: OpaquePointer
    private let lock = NSLock()
    private let onFinal: (Segment) -> Void

    private var pending: [Float] = []
    private var preroll: [Float] = []
    private var current: [Float]?
    private var currentID = 0
    private var probabilities: [Float] = []
    private var speechFrames = 0
    private var silentFrames = 0
    private var lastFeed = Date()
    /// Loudest sample since the last call to `takePeak`.
    private var peak: Float = 0
    private var receivedSamples = 0
    private var vadSeconds = 0.0

    private let speechThreshold: Float = 0.5
    private let silenceThreshold: Float = 0.35
    private let prerollFrames = 10
    private let maxSeconds = 8.0

    init(source: String, vadModelPath: String, onFinal: @escaping (Segment) -> Void) throws {
        var params = whisper_vad_default_context_params()
        params.n_threads = 1
        guard let vad = whisper_vad_init_from_file_with_params(vadModelPath, params) else {
            throw AudioError.message("cannot load VAD model at \(vadModelPath)")
        }
        self.vad = vad
        self.source = source
        self.onFinal = onFinal
    }

    deinit { whisper_vad_free(vad) }

    func feed(_ samples: [Float]) {
        lock.lock()
        defer { lock.unlock() }
        lastFeed = Date()
        receivedSamples += samples.count
        for s in samples where abs(s) > peak { peak = abs(s) }
        process(samples)
    }

    /// The system tap stops calling back when nothing plays. Without this a phrase followed by
    /// total silence would stay open forever, so stalls are filled with silence by the wall clock.
    func tick() {
        lock.lock()
        defer { lock.unlock() }
        guard current != nil, Date().timeIntervalSince(lastFeed) > 0.25 else { return }
        process([Float](repeating: 0, count: 1600))
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        pending = []
        preroll = []
        current = nil
        whisper_vad_reset_state(vad)
    }

    /// The phrase being spoken right now, for a tentative translation.
    func openSegment() -> Segment? {
        lock.lock()
        defer { lock.unlock() }
        guard let current, speechFrames >= 8 else { return nil }
        let now = Date()
        return Segment(id: currentID, source: source, samples: current,
                       startWall: now.addingTimeInterval(-Double(current.count) / 16000), endWall: now)
    }

    /// Since the previous call: loudest sample, samples received, seconds spent in the VAD.
    func takeStats() -> (peak: Float, samples: Int, vadSeconds: Double) {
        lock.lock()
        defer {
            peak = 0
            receivedSamples = 0
            vadSeconds = 0
            lock.unlock()
        }
        return (peak, receivedSamples, vadSeconds)
    }

    private func process(_ samples: [Float]) {
        pending.append(contentsOf: samples)
        var offset = 0
        while pending.count - offset >= Self.frame {
            let frame = Array(pending[offset..<offset + Self.frame])
            offset += Self.frame
            step(frame, probability: speechProbability(frame))
        }
        pending.removeFirst(offset)
    }

    private func speechProbability(_ frame: [Float]) -> Float {
        let started = Date()
        defer { vadSeconds += Date().timeIntervalSince(started) }
        guard whisper_vad_detect_speech_no_reset(vad, frame, Int32(frame.count)) else { return 0 }
        let n = Int(whisper_vad_n_probs(vad))
        guard n > 0, let probs = whisper_vad_probs(vad) else { return 0 }
        return probs[n - 1]
    }

    private func step(_ frame: [Float], probability: Float) {
        guard current != nil else {
            preroll.append(contentsOf: frame)
            if preroll.count > prerollFrames * Self.frame { preroll.removeFirst(Self.frame) }
            if probability >= speechThreshold {
                current = preroll
                probabilities = [Float](repeating: 0, count: preroll.count / Self.frame - 1) + [probability]
                preroll = []
                speechFrames = 1
                silentFrames = 0
                Self.idLock.lock()
                Self.nextID += 1
                currentID = Self.nextID
                Self.idLock.unlock()
            }
            return
        }
        current!.append(contentsOf: frame)
        probabilities.append(probability)
        if probability >= speechThreshold { speechFrames += 1 }
        silentFrames = probability < silenceThreshold ? silentFrames + 1 : 0

        let seconds = Double(current!.count) / 16000
        // A short phrase needs a real pause to end; the longer it runs, the smaller the pause we accept.
        let neededPause = seconds < 2.5 ? 22 : seconds < 5 ? 12 : 6
        if silentFrames >= neededPause {
            finish(keepFrames: probabilities.count - max(0, silentFrames - 4), silenceAfter: silentFrames)
        } else if seconds >= maxSeconds {
            // Nobody paused: cut at the least speech-like moment of the last 2.5 s and carry the rest over.
            let window = (probabilities.count - 78)..<(probabilities.count - 6)
            let cut = window.min { probabilities[$0] < probabilities[$1] }!
            finish(keepFrames: cut, silenceAfter: 0)
        }
    }

    private func finish(keepFrames: Int, silenceAfter: Int) {
        guard let all = current else { return }
        let kept = Array(all[0..<keepFrames * Self.frame])
        let rest = Array(all[keepFrames * Self.frame..<all.count])
        let restProbabilities = Array(probabilities[keepFrames...])
        let now = Date()
        let end = now.addingTimeInterval(-Double(max(silenceAfter, probabilities.count - keepFrames)) * Self.frameSeconds)
        if speechFrames >= 8 {
            onFinal(Segment(id: currentID, source: source, samples: kept,
                            startWall: now.addingTimeInterval(-Double(all.count) / 16000), endWall: end))
        }
        if silenceAfter > 0 {
            current = nil
            preroll = Array(rest.suffix(prerollFrames * Self.frame))
        } else {
            current = rest
            probabilities = restProbabilities
            speechFrames = restProbabilities.filter { $0 >= speechThreshold }.count
            silentFrames = 0
            Self.idLock.lock()
            Self.nextID += 1
            currentID = Self.nextID
            Self.idLock.unlock()
        }
    }
}
