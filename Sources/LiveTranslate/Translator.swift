import CWhisper
import Foundation

struct Translation {
    let segmentID: Int
    let source: String
    let text: String
    let isFinal: Bool
    let audioSeconds: Double
    let decodeSeconds: Double
    /// Seconds from the last / the first spoken word of the phrase to the moment the text is ready.
    let lagFromEnd: Double
    let lagFromStart: Double
}

/// Owns the Whisper model and one worker thread. Finished phrases are translated in order;
/// while none is waiting, the phrase still being spoken gets a tentative translation.
final class Translator {
    var language: String
    var paused = false
    var onTranslation: ((Translation) -> Void)?
    var onReady: (() -> Void)?
    var onError: ((String) -> Void)?

    private let config: Config
    private let condition = NSCondition()
    private var queue: [Segment] = []
    private var segmenters: [Segmenter] = []
    private var partialSamples: [Int: Int] = [:]
    private var context: OpaquePointer?
    private var requestedModel: String?
    private(set) var modelPath: String
    private var decodeStarted = Date()
    private var decodeIsPartial = false
    private var decodeTokenLimit = 0
    private var endOfText: Int32 = 0
    private var vocabularySize = 0

    init(config: Config) {
        self.config = config
        self.language = config.language
        self.modelPath = config.modelPath
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.stackSize = 8 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func add(_ segmenter: Segmenter) {
        condition.lock()
        segmenters.append(segmenter)
        condition.unlock()
    }

    func remove(_ segmenter: Segmenter) {
        condition.lock()
        segmenters.removeAll { $0 === segmenter }
        condition.unlock()
    }

    func enqueue(_ segment: Segment) {
        condition.lock()
        if !paused { queue.append(segment) }
        condition.signal()
        condition.unlock()
    }

    /// Switches the model; the worker picks it up between two phrases.
    func load(modelPath: String) {
        condition.lock()
        requestedModel = modelPath
        queue = []
        condition.signal()
        condition.unlock()
    }

    var backlog: Int {
        condition.lock()
        defer { condition.unlock() }
        return queue.count
    }

    private func run() {
        loadModel()
        while true {
            condition.lock()
            if let path = requestedModel {
                requestedModel = nil
                modelPath = path
                condition.unlock()
                loadModel()
                continue
            }
            if context == nil {
                condition.wait()
                condition.unlock()
                continue
            }
            var final: Segment?
            var waiting = 0
            if !queue.isEmpty {
                final = queue.removeFirst()
                waiting = queue.count
            }
            let sources = segmenters
            condition.unlock()

            if let segment = final {
                partialSamples[segment.id] = nil
                translate(segment, isFinal: true, beam: config.beam && waiting == 0)
            } else if config.partials, !paused, let open = nextPartial(sources) {
                partialSamples[open.id] = open.samples.count
                translate(open, isFinal: false, beam: false)
            } else {
                condition.lock()
                if queue.isEmpty { condition.wait(until: Date().addingTimeInterval(0.1)) }
                condition.unlock()
            }
        }
    }

    private func loadModel() {
        let started = Date()
        if let context { whisper_free(context) }
        var params = whisper_context_default_params()
        params.use_gpu = true
        params.flash_attn = true
        context = whisper_init_from_file_with_params(modelPath, params)
        guard context != nil else {
            onError?("Cannot load the Whisper model at \(modelPath). Run install.sh again.")
            return
        }
        endOfText = whisper_token_eot(context)
        vocabularySize = Int(whisper_n_vocab(context))
        _ = decode([Float](repeating: 0, count: 16000), beam: false, partial: false)
        Log.write("model ready in \(String(format: "%.1f", Date().timeIntervalSince(started))) s: \(modelPath)")
        onReady?()
    }

    /// A phrase gets a tentative translation once it has 1.2 s of audio, and again for every further 1.2 s.
    private func nextPartial(_ sources: [Segmenter]) -> Segment? {
        sources.compactMap { $0.openSegment() }
            .filter { $0.samples.count - (partialSamples[$0.id] ?? 0) >= 19200 }
            .max { $0.samples.count < $1.samples.count }
    }

    private func translate(_ segment: Segment, isFinal: Bool, beam: Bool) {
        let started = Date()
        guard let raw = decode(segment.samples, beam: beam, partial: !isFinal) else { return }
        let text = Self.clean(raw)
        let now = Date()
        onTranslation?(Translation(
            segmentID: segment.id, source: segment.source, text: text, isFinal: isFinal,
            audioSeconds: segment.duration, decodeSeconds: now.timeIntervalSince(started),
            lagFromEnd: now.timeIntervalSince(segment.endWall), lagFromStart: now.timeIntervalSince(segment.startWall)))
    }

    /// Returns nil when the decode was abandoned (a tentative one that a finished phrase overtook, or a runaway one).
    private func decode(_ samples: [Float], beam: Bool, partial: Bool) -> String? {
        guard let context else { return nil }
        var audio = samples
        // whisper.cpp refuses clips shorter than one second.
        if audio.count < 17600 { audio.append(contentsOf: [Float](repeating: 0, count: 17600 - audio.count)) }

        var params = whisper_full_default_params(beam ? WHISPER_SAMPLING_BEAM_SEARCH : WHISPER_SAMPLING_GREEDY)
        params.n_threads = 4
        params.translate = true
        params.no_context = true
        params.no_timestamps = true
        params.single_segment = true
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.print_special = false
        params.suppress_blank = true
        params.temperature = 0
        params.temperature_inc = 0
        params.greedy.best_of = 1
        params.beam_search.beam_size = 5
        // A tentative translation only looks at as much audio as it has; several times faster, and the
        // occasional slip does not matter because the finished phrase replaces it.
        if partial { params.audio_ctx = Int32(min(1500, audio.count / 320 + 128)) }
        // whisper.cpp cannot be interrupted on the GPU, and a decode that starts repeating itself runs for
        // seconds. Both are handled here: once the decode should stop, every token except "end of text" is
        // ruled out, so it finishes on the next step.
        let this = Unmanaged.passUnretained(self).toOpaque()
        params.encoder_begin_callback = { _, _, data in
            !Unmanaged<Translator>.fromOpaque(data!).takeUnretainedValue().overtaken()
        }
        params.encoder_begin_callback_user_data = this
        params.logits_filter_callback = { _, _, _, count, logits, data in
            let translator = Unmanaged<Translator>.fromOpaque(data!).takeUnretainedValue()
            guard let logits, translator.shouldStop(tokens: Int(count)) else { return }
            for token in 0..<translator.vocabularySize where token != Int(translator.endOfText) {
                logits[token] = -.infinity
            }
        }
        params.logits_filter_callback_user_data = this

        decodeStarted = Date()
        decodeIsPartial = partial
        // People speak at most about five tokens a second; anything far beyond that is a loop.
        decodeTokenLimit = audio.count / 16000 * 8 + 24
        let status = language.withCString { code -> Int32 in
            params.language = code
            return whisper_full(context, params, audio, Int32(audio.count))
        }
        guard status == 0, !overtaken() else { return nil }
        var text = ""
        for i in 0..<whisper_full_n_segments(context) {
            if let part = whisper_full_get_segment_text(context, i) { text += String(cString: part) }
        }
        return text
    }

    /// A tentative translation is pointless once a finished phrase is waiting.
    private func overtaken() -> Bool {
        guard decodeIsPartial else { return false }
        condition.lock()
        defer { condition.unlock() }
        return !queue.isEmpty
    }

    private func shouldStop(tokens: Int) -> Bool {
        tokens > decodeTokenLimit || Date().timeIntervalSince(decodeStarted) > (decodeIsPartial ? 1.5 : 6) || overtaken()
    }

    private static let phantoms: Set<String> = [
        "the end", "the", "you", "so", "bye", "i'm sorry", "thank you for watching", "thanks for watching",
        "thank you very much for watching", "blank_audio", "music", "soft music",
    ]

    /// Removes what Whisper invents on non-speech: bracketed sound labels, stock phrases, repeated sentences.
    static func clean(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*|♪"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        text = text.replacingOccurrences(of: #"^[,.\-–—\s]+"#, with: "", options: .regularExpression)

        let key = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .!?…"))
        if phantoms.contains(key) || key.hasPrefix("subtitles by") || key.hasPrefix("translated by") { return "" }

        // A decode that loops says the same sentences again; keep everything before the first repeat.
        var sentences: [String] = []
        var looped = false
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, _, _, stop in
            guard let sentence = sentence?.trimmingCharacters(in: .whitespaces), !sentence.isEmpty else { return }
            if sentence.count > 12, sentences.contains(where: { $0.lowercased() == sentence.lowercased() }) {
                looped = true
                stop = true
            } else {
                sentences.append(sentence)
            }
        }
        return looped ? sentences.joined(separator: " ") : text
    }
}
