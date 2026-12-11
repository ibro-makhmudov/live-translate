import AppKit
import CWhisper
import Foundation

final class Transcript {
    let path: String
    private let handle: FileHandle?
    private let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init(directory: String) {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let name = DateFormatter()
        name.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        path = directory + "/" + name.string(from: Date()) + ".txt"
        FileManager.default.createFile(atPath: path, contents: nil)
        handle = FileHandle(forWritingAtPath: path)
    }

    func append(_ text: String, at date: Date) {
        handle?.write("[\(time.string(from: date))] \(text)\n".data(using: .utf8)!)
    }
}

/// Everything except the window: sources -> segmenters -> translator -> transcript.
final class Pipeline {
    let config: Config
    let translator: Translator
    let transcript: Transcript
    var onLine: ((Translation) -> Void)?
    var onStatus: ((String) -> Void)?

    private var systemSegmenter: Segmenter?
    private var micSegmenter: Segmenter?
    private var tap: SystemAudioTap?
    private var microphone: Microphone?
    private var fileSource: FileSource?
    private var timer: DispatchSourceTimer?
    private var ready = false
    private var problem: String?
    private var lastLag: Double?
    private var silentSeconds = 0.0
    private var seconds = 0
    private var heard = 0.0
    private var vadSeconds = 0.0
    private var finals: [Translation] = []
    private(set) var micOn = false

    init(config: Config) {
        self.config = config
        translator = Translator(config: config)
        transcript = Transcript(directory: config.transcriptDir)
    }

    func start() {
        for path in [config.modelPath, config.vadPath] where !FileManager.default.fileExists(atPath: path) {
            fail("Model file is missing: \(path). Run install.sh.")
            return
        }
        translator.onReady = { [weak self] in DispatchQueue.main.async { self?.ready = true; self?.problem = nil; self?.refreshStatus() } }
        translator.onError = { [weak self] message in DispatchQueue.main.async { self?.fail(message) } }
        translator.onTranslation = { [weak self] result in DispatchQueue.main.async { self?.handle(result) } }
        translator.start()

        do {
            let segmenter = try makeSegmenter(source: "system")
            systemSegmenter = segmenter
            if let path = config.filePath {
                let source = try FileSource(path: path)
                fileSource = source
                source.start(onSamples: { segmenter.feed($0) }, onEnd: { Log.write("file finished") })
            } else {
                // Off the main thread: the first start waits for the answer to the macOS permission prompt.
                let tap = SystemAudioTap(onSamples: { segmenter.feed($0) }, onError: { [weak self] message in
                    DispatchQueue.main.async { self?.fail(message) }
                })
                self.tap = tap
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    do { try tap.start() } catch { DispatchQueue.main.async { self?.fail("\(error)") } }
                }
            }
        } catch {
            fail("\(error)")
            return
        }
        if config.mic { setMic(true) }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.1, repeating: .milliseconds(100))
        var ticks = 0
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.systemSegmenter?.tick()
            self.micSegmenter?.tick()
            ticks += 1
            if ticks % 10 == 0 { self.watchForSilentTap() }
        }
        timer.resume()
        self.timer = timer
        refreshStatus()
    }

    func setMic(_ on: Bool) {
        guard on != micOn else { return }
        micOn = on
        if !on {
            microphone?.stop()
            microphone = nil
            if let micSegmenter { translator.remove(micSegmenter) }
            micSegmenter = nil
            refreshStatus()
            return
        }
        do {
            let segmenter = try makeSegmenter(source: "mic")
            let microphone = Microphone { segmenter.feed($0) }
            micSegmenter = segmenter
            self.microphone = microphone
            microphone.start { [weak self] error in
                guard let self, let error else { return }
                self.micOn = false
                self.problem = "\(error)"
                self.refreshStatus()
            }
        } catch {
            micOn = false
            problem = "\(error)"
        }
        refreshStatus()
    }

    var paused: Bool {
        get { translator.paused }
        set {
            translator.paused = newValue
            if newValue {
                systemSegmenter?.reset()
                micSegmenter?.reset()
            }
            refreshStatus()
        }
    }

    /// `alias` is "large" or "medium"; the choice is remembered for the next launch.
    func setModel(_ alias: String) {
        guard let file = Config.modelAliases[alias] else { return }
        UserDefaults.standard.set(alias, forKey: "model")
        ready = false
        translator.load(modelPath: Config.modelsDir + "/" + file)
        refreshStatus()
    }

    var modelFile: String { (translator.modelPath as NSString).lastPathComponent }

    func setLanguage(_ code: String) {
        translator.language = code
        refreshStatus()
    }

    /// Called right before the process exits; the private tap and its device die with the process.
    func stop() {
        logSummary()
    }

    private func makeSegmenter(source: String) throws -> Segmenter {
        let segmenter = try Segmenter(source: source, vadModelPath: config.vadPath) { [weak self] segment in
            self?.translator.enqueue(segment)
        }
        translator.add(segmenter)
        return segmenter
    }

    private func handle(_ result: Translation) {
        if result.isFinal {
            lastLag = result.lagFromEnd
            finals.append(result)
            if !result.text.isEmpty {
                let text = result.source == "mic" ? "(me) " + result.text : result.text
                transcript.append(text, at: Date().addingTimeInterval(-result.lagFromStart))
            }
        }
        Log.write(String(format: "%@ id=%d src=%@ audio=%.2fs decode=%.2fs lag_end=%.2fs lag_start=%.2fs text=%@",
                         result.isFinal ? "FINAL" : "PARTIAL", result.segmentID, result.source, result.audioSeconds,
                         result.decodeSeconds, result.lagFromEnd, result.lagFromStart, result.text))
        onLine?(result)
        refreshStatus()
    }

    /// A denied "System Audio Recording" permission gives no error, only a stream of exact zeros.
    private func watchForSilentTap() {
        guard let stats = systemSegmenter?.takeStats() else { return }
        seconds += 1
        heard += Double(stats.samples) / 16000
        vadSeconds += stats.vadSeconds
        if seconds % 30 == 0 {
            Log.write(String(format: "AUDIO last 30 s: %.1f s received, VAD used %.2f s", heard, vadSeconds))
            heard = 0
            vadSeconds = 0
        }
        guard tap != nil else { return }
        if stats.samples > 8000 && stats.peak == 0 {
            silentSeconds += 1
        } else if stats.peak > 0 {
            silentSeconds = 0
            if problem?.hasPrefix("Only silence") == true { problem = nil; refreshStatus() }
        }
        if silentSeconds == 8 {
            Log.write("only digital silence for 8 s: System Audio Recording permission is probably missing")
            problem = "Only silence is arriving. If sound is playing, allow LiveTranslate under System Settings > Privacy & Security > Screen & System Audio Recording > System Audio Recording Only, then restart it."
            refreshStatus()
        }
    }

    private func fail(_ message: String) {
        Log.write("ERROR \(message)")
        problem = message
        refreshStatus()
    }

    private func refreshStatus() {
        if let problem {
            onStatus?("⚠︎ " + problem)
            return
        }
        var parts = [!ready ? "Loading model…" : paused ? "Paused" : "Listening"]
        parts.append("\(translator.language) → en")
        parts.append(modelFile.replacingOccurrences(of: "ggml-", with: "").replacingOccurrences(of: ".bin", with: ""))
        if micOn { parts.append("mic on") }
        if let lastLag { parts.append(String(format: "lag %.1f s", lastLag)) }
        if translator.backlog > 1 { parts.append("catching up (\(translator.backlog))") }
        onStatus?(parts.joined(separator: " · "))
    }

    private func logSummary() {
        let shown = finals.filter { !$0.text.isEmpty }
        guard !shown.isEmpty else { return }
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        func p90(_ values: [Double]) -> Double { values.sorted()[min(values.count - 1, values.count * 9 / 10)] }
        let end = shown.map(\.lagFromEnd), start = shown.map(\.lagFromStart), decode = shown.map(\.decodeSeconds)
        Log.write(String(format: "SUMMARY phrases=%d lag_end median=%.2f p90=%.2f max=%.2f | lag_start median=%.2f p90=%.2f | decode median=%.2f max=%.2f | audio median=%.2f",
                         shown.count, median(end), p90(end), end.max()!, median(start), p90(start), median(decode), decode.max()!, median(shown.map(\.audioSeconds))))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let pipeline: Pipeline
    private var overlay: Overlay!
    private var statusItem: NSStatusItem!
    private var pauseItem: NSMenuItem!
    private var micItem: NSMenuItem!
    private var languageItems: [NSMenuItem] = []
    private var modelItems: [NSMenuItem] = []

    init(pipeline: Pipeline) {
        self.pipeline = pipeline
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        overlay = Overlay(fontSize: pipeline.config.fontSize)
        pipeline.onStatus = { [weak self] in self?.overlay.setStatus($0) }
        pipeline.onLine = { [weak self] result in
            guard let self else { return }
            let text = result.source == "mic" && !result.text.isEmpty ? "(me) " + result.text : result.text
            if result.isFinal {
                self.overlay.addLine(text, source: result.source)
            } else {
                self.overlay.setTentative(text, source: result.source)
            }
        }
        buildMenu()
        pipeline.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        pipeline.stop()
        _exit(0)
    }

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "captions.bubble", accessibilityDescription: "LiveTranslate")
        let menu = NSMenu()
        func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            menu.addItem(item)
            return item
        }
        pauseItem = item("Pause", #selector(togglePause))
        micItem = item("Also translate my microphone", #selector(toggleMic))
        micItem.state = pipeline.config.mic ? .on : .off
        menu.addItem(.separator())
        for (title, code) in [("Spoken language: Russian", "ru"), ("Spoken language: Uzbek (poor quality)", "uz")] {
            let language = item(title, #selector(chooseLanguage(_:)))
            language.representedObject = code
            language.state = code == pipeline.config.language ? .on : .off
            languageItems.append(language)
        }
        menu.addItem(.separator())
        for (title, alias) in [("Model: fast (medium)", "medium"), ("Model: accurate, slower (large-v3)", "large")] {
            let model = item(title, #selector(chooseModel(_:)))
            model.representedObject = alias
            model.state = Config.modelAliases[alias] == pipeline.modelFile ? .on : .off
            modelItems.append(model)
        }
        menu.addItem(.separator())
        _ = item("Larger text", #selector(largerText))
        _ = item("Smaller text", #selector(smallerText))
        _ = item("Clear window", #selector(clearWindow))
        menu.addItem(.separator())
        _ = item("Show transcript file", #selector(showTranscript))
        _ = item("Show log file", #selector(showLog))
        menu.addItem(.separator())
        _ = item("Quit LiveTranslate", #selector(quit), key: "q")
        statusItem.menu = menu
    }

    @objc private func togglePause() {
        pipeline.paused.toggle()
        pauseItem.title = pipeline.paused ? "Resume" : "Pause"
    }

    @objc private func toggleMic() {
        pipeline.setMic(!pipeline.micOn)
        micItem.state = pipeline.micOn ? .on : .off
    }

    @objc private func chooseLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String else { return }
        pipeline.setLanguage(code)
        for item in languageItems { item.state = item === sender ? .on : .off }
    }

    @objc private func chooseModel(_ sender: NSMenuItem) {
        guard let alias = sender.representedObject as? String else { return }
        pipeline.setModel(alias)
        for item in modelItems { item.state = item === sender ? .on : .off }
    }

    @objc private func largerText() { overlay.fontSize = min(overlay.fontSize + 2, 48) }
    @objc private func smallerText() { overlay.fontSize = max(overlay.fontSize - 2, 10) }
    @objc private func clearWindow() { overlay.clear() }
    @objc private func showTranscript() { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: pipeline.transcript.path)]) }
    @objc private func showLog() { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: Config.logPath)]) }
    @objc private func quit() { NSApp.terminate(nil) }
}

let config = Config.parse(CommandLine.arguments)
whisper_log_set({ _, _, _ in }, nil)
ggml_log_set({ _, _, _ in }, nil)
// Homebrew's ggml ships Metal and CPU as plug-ins; nothing works until they are loaded.
ggml_backend_load_all()
let pipeline = Pipeline(config: config)
Log.write("start pid=\(getpid()) lang=\(config.language) model=\(config.modelPath) transcript=\(pipeline.transcript.path)")

if let seconds = config.exitAfter {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
        pipeline.stop()
        fflush(stdout)
        // Not exit(): the Whisper thread may be mid-decode and the library's teardown would crash under it.
        _exit(0)
    }
}

if config.headless {
    pipeline.onStatus = { Log.write("STATUS \($0)") }
    pipeline.onLine = { if $0.isFinal && !$0.text.isEmpty { print($0.text); fflush(stdout) } }
    pipeline.start()
    dispatchMain()
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate(pipeline: pipeline)
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
