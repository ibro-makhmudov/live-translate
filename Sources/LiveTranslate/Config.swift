import Foundation

struct Config {
    var modelPath: String
    var vadPath: String
    var language = "ru"
    var mic = false
    var partials = true
    var beam = true
    var headless = false
    var filePath: String?
    var exitAfter: Double?
    var transcriptDir: String
    var fontSize: Double = 18

    static let supportDir = NSHomeDirectory() + "/Library/Application Support/LiveTranslate"
    static let modelsDir = supportDir + "/models"
    static let logPath = NSHomeDirectory() + "/Library/Logs/LiveTranslate/live-translate.log"
    static let modelAliases = [
        "large": "ggml-large-v3-q5_0.bin",
        "medium": "ggml-medium-q5_0.bin",
    ]

    static let usage = """
    LiveTranslate: local live speech -> English translation overlay.

      --model medium|large|<path>   Whisper model (default: medium; large is more accurate, slower)
      --lang ru|uz|<code>           spoken language (default: ru)
      --mic                         also translate the microphone
      --no-partials                 show only finished phrases
      --greedy                      greedy decoding instead of beam 5 (a bit faster)
      --transcript-dir <dir>        where transcripts are saved (default: ~/Documents/LiveTranslate)
      --font-size <pt>              overlay text size (default: 18)
      --file <audio file>           translate a file at real-time speed instead of system audio
      --headless                    no window, print lines to stdout
      --exit-after <seconds>        quit after N seconds
    """

    static func parse(_ argv: [String]) -> Config {
        var c = Config(
            modelPath: modelsDir + "/" + modelAliases[UserDefaults.standard.string(forKey: "model") ?? "medium", default: modelAliases["medium"]!],
            vadPath: modelsDir + "/ggml-silero-v5.1.2.bin",
            transcriptDir: NSHomeDirectory() + "/Documents/LiveTranslate"
        )
        var it = argv.dropFirst().makeIterator()
        func value(_ flag: String) -> String {
            guard let v = it.next() else { fail("missing value for \(flag)") }
            return v
        }
        while let a = it.next() {
            switch a {
            case "--model":
                let v = value(a)
                c.modelPath = modelAliases[v].map { modelsDir + "/" + $0 } ?? (v as NSString).expandingTildeInPath
            case "--vad-model": c.vadPath = (value(a) as NSString).expandingTildeInPath
            case "--lang": c.language = value(a)
            case "--mic": c.mic = true
            case "--no-partials": c.partials = false
            case "--greedy": c.beam = false
            case "--headless": c.headless = true
            case "--file": c.filePath = (value(a) as NSString).expandingTildeInPath
            case "--exit-after": c.exitAfter = Double(value(a))
            case "--transcript-dir": c.transcriptDir = (value(a) as NSString).expandingTildeInPath
            case "--font-size": c.fontSize = Double(value(a)) ?? c.fontSize
            case "-h", "--help": print(usage); exit(0)
            default:
                if a.hasPrefix("-psn") { continue }
                fail("unknown option \(a)\n\n\(usage)")
            }
        }
        return c
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
        exit(2)
    }
}

enum Log {
    private static let handle: FileHandle? = {
        let dir = (Config.logPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: Config.logPath) {
            FileManager.default.createFile(atPath: Config.logPath, contents: nil)
        }
        let h = FileHandle(forWritingAtPath: Config.logPath)
        h?.seekToEndOfFile()
        return h
    }()
    private static let lock = NSLock()
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func write(_ message: String) {
        let line = "\(stamp.string(from: Date())) \(message)\n".data(using: .utf8)!
        lock.lock()
        handle?.write(line)
        FileHandle.standardError.write(line)
        lock.unlock()
    }
}
