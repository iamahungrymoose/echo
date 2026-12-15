import Foundation
import CWhisper
import os

public enum WhisperError: LocalizedError {
    case modelNotFound(String)
    case contextInitializationFailed
    case transcriptionFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .modelNotFound(let path):
            return "Whisper model file not found at: \(path)"
        case .contextInitializationFailed:
            return "Failed to initialize whisper.cpp context on Metal GPU."
        case .transcriptionFailed(let code):
            return "whisper_full failed with status code: \(code)"
        }
    }
}

///Abstraction over `WhisperEngine.transcribeSegments`, seamed in so streaming code
///(`LiveStreamingCoordinator`) can be exercised in tests against a double that
///returns arbitrary segments - including ones that echo the `initialPrompt` back -
///without a live ggml model on disk. Added specifically to make
///Verification Plan item 5 (initial_prompt echo-back resilience) actually testable;
///see `LiveStreamingCoordinatorTests.pipelineSurvivesInitialPromptEchoBack`.
public protocol WhisperTranscribing: AnyObject {
    var modelPath: String { get }
    var isMultilingual: Bool { get }
    var supportsTranslation: Bool { get }
    var detectedLanguage: String? { get }
    func transcribeSegments(samples: [Float], initialPrompt: String?, language: String) throws -> [TranscriptSegment]
    func transcribeSegments(samples: [Float], initialPrompt: String?, language: String, translate: Bool) throws -> [TranscriptSegment]
    func transcribeDualPass(samples: [Float], initialPrompt: String?, language: String) throws -> (original: String, translated: String, detectedLanguage: String?, noSpeechProb: Float?)
    func freeContext()
}

//NOTE: the two `transcribeSegments` defaults below each call the
//OTHER's protocol requirement, not each other's default body - Swift resolves that call
//to whichever witness a conforming type provides. That only terminates because every
//conformer today (`WhisperEngine`, `SimpleMockWhisperEngine`) implements at least one of
//the two concretely, breaking the cycle. A hypothetical future conformer that implemented
//NEITHER would recurse infinitely between these two defaults. If you add a new
//`WhisperTranscribing` conformer, make sure it implements at least one of these directly.
extension WhisperTranscribing {
    public var isMultilingual: Bool { true }
    public var supportsTranslation: Bool { isMultilingual }
    public var detectedLanguage: String? { nil }
    public func freeContext() {}

    public func transcribeSegments(samples: [Float], initialPrompt: String?, language: String) throws -> [TranscriptSegment] {
        try transcribeSegments(samples: samples, initialPrompt: initialPrompt, language: language, translate: false)
    }

    public func transcribeSegments(samples: [Float], initialPrompt: String?, language: String, translate: Bool) throws -> [TranscriptSegment] {
        try transcribeSegments(samples: samples, initialPrompt: initialPrompt, language: language)
    }

    public func transcribeDualPass(
        samples: [Float],
        initialPrompt: String?,
        language: String
    ) throws -> (original: String, translated: String, detectedLanguage: String?, noSpeechProb: Float?) {
        let origSegments = try transcribeSegments(samples: samples, initialPrompt: initialPrompt, language: language, translate: false)
        let transSegments = try transcribeSegments(samples: samples, initialPrompt: nil, language: language, translate: true)
        let origText = origSegments.map { $0.text }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let transText = transSegments.map { $0.text }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let probs = origSegments.compactMap(\.noSpeechProb)
        let avgNoSpeech: Float? = probs.isEmpty ? nil : (probs.reduce(0, +) / Float(probs.count))
        return (origText, transText, detectedLanguage, avgNoSpeech)
    }
}

///Native Swift wrapper around the self-contained whisper.cpp C-API engine.
public final class WhisperEngine: WhisperTranscribing {
    private var context: OpaquePointer?
    public let modelPath: String
    public let useGPU: Bool
    public let useCoreML: Bool

    private static let signposter = OSSignposter(subsystem: "com.projectecho.Echo", category: "Inference")
    public private(set) var lastEncoderDuration: Double = 0.0

 ///True if the Core ML encoder is actively loaded and running on the Apple Neural Engine or GPU.
    public var isCoreMLActive: Bool {
        guard let ctx = context else { return false }
        return whisper_is_coreml_active(ctx) != 0
    }

 ///True if the loaded GGML model has a multilingual vocabulary (>1 language).
    public var isMultilingual: Bool {
        guard let ctx = context else { return false }
        return whisper_is_multilingual(ctx) != 0
    }

 ///both transcribeSegments and transcribeDualPass
 ///converted a whisper.cpp language ID to its string code with the same two-line
 ///`whisper_lang_str` + `String(cString:)` pattern; this is that pattern in one place.
    private static func langString(_ langID: Int32) -> String? {
        guard langID >= 0, let cStr = whisper_lang_str(langID) else { return nil }
        return String(cString: cStr)
    }

 ///Determines whether a given model path points to weights supporting translation to English.
 ///- Returns false for English-only (`.en`) models, Kotoba Whisper (ASR specialist), and Turbo (decoder pruned).
 ///- Returns true for full multilingual models such as Whisper Medium (`ggml-medium.bin`) and Large v3.
    public static func modelSupportsTranslation(path: String) -> Bool {
        let lower = path.lowercased()
        if lower.contains(".en.") || lower.hasSuffix(".en.bin") || lower.hasSuffix(".en") {
            return false
        }
        if lower.contains("turbo") || lower.contains("kotoba") {
            return false
        }
        return true
    }

 ///True if the model supports translating foreign speech into English.
 ///
 ///Per OpenAI's Whisper design:
 ///- English-only (`.en`) models lack multilingual and translation tokens.
 ///- Large v3 Turbo is a speed-distilled model not trained for translation.
 ///- Kotoba Whisper is a fine-tuned specialist for Japanese ASR only.
 ///Standard multilingual models (e.g. Medium, Large v3) support full English translation.
    public var supportsTranslation: Bool {
        guard isMultilingual else { return false }
        return WhisperEngine.modelSupportsTranslation(path: modelPath)
    }

 ///The language detected during the most recent transcribeSegments call, if multilingual.
    public private(set) var detectedLanguage: String? = nil

    public init(modelPath: String, useGPU: Bool = true, useCoreML: Bool = false) throws {
        self.modelPath = modelPath
        self.useGPU = useGPU
        self.useCoreML = useCoreML

        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw WhisperError.modelNotFound(modelPath)
        }

        ggml_backend_load_all()

        var cparams = whisper_context_default_params()
        cparams.use_gpu = useGPU
        cparams.flash_attn = true
        cparams.use_coreml = useCoreML

        guard let ctx = whisper_init_from_file_with_params(modelPath, cparams) else {
            throw WhisperError.contextInitializationFailed
        }
        self.context = ctx
    }

 ///Explicitly deallocates whisper_context and releases its Metal GPU resources.
 ///Necessary before exit(0) to avoid ggml-metal assertion failures on process termination.
    public func freeContext() {
        if let ctx = context {
            whisper_free(ctx)
            context = nil
        }
    }

    deinit {
        freeContext()
    }

 ///System information reported by whisper.cpp engine
    public static var systemInfo: String {
        if let info = whisper_print_system_info() {
            return String(cString: info)
        }
        return "Unknown"
    }

 ///Transcribes an in-memory buffer of 16kHz mono Float32 audio samples into raw
 ///timestamped segments (no formatting applied - see transcribe(...) for that).
 ///
 ///- Parameters:
 ///- samples: Raw 16kHz float samples in RAM.
 ///- initialPrompt: Optional prior text prompt for style or context conditioning.
 ///- language: Language code (e.g. "en" or "auto").
 ///- translate: When true, Whisper translates the spoken foreign audio into English.
    public func transcribeSegments(
        samples: [Float],
        initialPrompt: String? = nil,
        language: String = "en",
        translate: Bool = false
    ) throws -> [TranscriptSegment] {
        guard let ctx = context else {
            throw WhisperError.contextInitializationFailed
        }

        var fullParams = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        fullParams.print_realtime = false
        fullParams.print_progress = false
        fullParams.print_timestamps = false
        fullParams.no_timestamps = false
        fullParams.single_segment = false
        fullParams.translate = translate
        fullParams.suppress_nst = true

 //Custom prompt biasing
        let promptCString = initialPrompt.flatMap { strdup($0) }
        defer {
            if let ptr = promptCString { free(ptr) }
        }
        if let ptr = promptCString {
            fullParams.initial_prompt = UnsafePointer(ptr)
        }

        let langCString = strdup(language)
        defer { free(langCString) }
        fullParams.language = UnsafePointer(langCString)

        let status = whisper_full(ctx, fullParams, samples, Int32(samples.count))
        guard status == 0 else {
            throw WhisperError.transcriptionFailed(status)
        }

        if isMultilingual {
            detectedLanguage = WhisperEngine.langString(whisper_full_lang_id(ctx))
        }

        let nSegments = whisper_full_n_segments(ctx)
        var segments: [TranscriptSegment] = []
        segments.reserveCapacity(Int(nSegments))

        for i in 0..<nSegments {
            let noSpeechProb = whisper_full_get_segment_no_speech_prob(ctx, i)
            if noSpeechProb > 0.55 {
                continue
            }
            if let segmentCStr = whisper_full_get_segment_text(ctx, i) {
                let segmentText = String(cString: segmentCStr)
                // plumber: filter punctuation-only / musical non-speech and ambiguous solitary hums at the shared whisper_full boundary
                if WhisperEngine.isPureMusicOrNonSpeech(segmentText) {
                    continue
                }
                if WhisperEngine.isSolitaryAcousticArtifact(segmentText) && noSpeechProb > 0.25 {
                    continue
                }
                let t0 = whisper_full_get_segment_t0(ctx, i)
                let t1 = whisper_full_get_segment_t1(ctx, i)
                segments.append(TranscriptSegment(text: segmentText, t0: t0, t1: t1, noSpeechProb: noSpeechProb))
            }
        }

        return segments
    }

 ///Optimized shared-encoder dual-decode pipeline:
 ///1. Computes the mel spectrogram and runs the audio encoder ONCE for the chunk.
 ///2. Decodes Pass 1: Transcribe in native spoken language (with rolling prompt context).
 ///3. Decodes Pass 2: Translate directly to English (promptless to avoid source-language bleed).
 ///
 ///Running the heavy encoder once saves ~85% of inference time compared to two separate whisper_full calls.
    public func transcribeDualPass(
        samples: [Float],
        initialPrompt: String? = nil,
        language: String = "auto"
    ) throws -> (original: String, translated: String, detectedLanguage: String?, noSpeechProb: Float?) {
        guard let ctx = context else {
            throw WhisperError.contextInitializationFailed
        }
        guard samples.count >= 1600 else {
            return ("", "", nil, nil)
        }

 //Fast acoustic energy rejection: if the chunk RMS is below the digital noise
 //floor (-62 dBFS), reject mic silence immediately without invoking GPU encoder or decoder steps.
 //shares AudioMetering.calculate with the other
 //five copies of this same sum-of-squares loop across AudioCapture, AudioRingBuffer
 //and SystemAudioCapture.
        let rms = AudioMetering.calculate(samples).rms
        if rms < 0.0008 {
            return ("", "", nil, nil)
        }

        let multilingual = isMultilingual
        let nThreads = Int32(min(4, max(1, ProcessInfo.processInfo.activeProcessorCount)))

 //1. Compute log mel spectrogram once
        let melStatus = whisper_pcm_to_mel(ctx, samples, Int32(samples.count), nThreads)
        guard melStatus == 0 else {
            throw WhisperError.transcriptionFailed(melStatus)
        }

 //Determine language ID - only meaningful (and only safe to compute) on
 //multilingual models.
        var langID: Int32 = 0
        if multilingual {
            if language == "auto" || language.isEmpty {
                langID = whisper_lang_auto_detect(ctx, 0, nThreads, nil)
                if langID < 0 { langID = 0 }
            } else {
                langID = whisper_lang_id(language)
                if langID < 0 { langID = 0 }
            }
        }
        let detectedCode: String? = multilingual ? WhisperEngine.langString(langID) : nil
        detectedLanguage = detectedCode

 //2. Run encoder ONCE with os_signpost interval
        let encoderSignpostID = Self.signposter.makeSignpostID()
        let encoderInterval = Self.signposter.beginInterval("WhisperEncode", id: encoderSignpostID)
        let encoderStart = CFAbsoluteTimeGetCurrent()

        let encodeStatus = whisper_encode(ctx, 0, nThreads)

        let encoderElapsed = CFAbsoluteTimeGetCurrent() - encoderStart
        Self.signposter.endInterval("WhisperEncode", encoderInterval)
        lastEncoderDuration = encoderElapsed

        guard encodeStatus == 0 else {
            throw WhisperError.transcriptionFailed(encodeStatus)
        }

 //3. Decode Pass 1 (Original Speech).
        var promptTokens: [whisper_token] = []
        if let prompt = initialPrompt, !prompt.isEmpty {
            var pTokens = [whisper_token](repeating: 0, count: 256)
            let count = whisper_tokenize(ctx, prompt, &pTokens, 256)
            if count > 0 {
                let slice = pTokens.prefix(Int(min(count, 64)))
                promptTokens = [whisper_token_prev(ctx)] + slice
            }
        }

        var origPrefix = promptTokens + [whisper_token_sot(ctx)]
        if multilingual {
            origPrefix += [whisper_token_lang(ctx, langID), whisper_token_transcribe(ctx)]
        }
        origPrefix += [whisper_token_not(ctx)]
        let pass1 = decodeGreedy(ctx: ctx, prefixTokens: origPrefix, nThreads: nThreads)
        let originalText = pass1.text
        let pass1NoSpeechProb = pass1.noSpeechProb

 //If Pass 1 produced no speech (silence or non-speech audio), skip Pass 2 entirely.
        if originalText.isEmpty {
            return ("", "", detectedCode, pass1NoSpeechProb)
        }

 //4. Decode Pass 2 (Translated to English) - reusing same encoder state.
 //Guardrail: skip Pass 2 on English-only models and transcription-only models
 //(Turbo, Kotoba) which do not support translation to English.
        guard multilingual && supportsTranslation else {
            return (originalText, "", detectedCode, pass1NoSpeechProb)
        }

        let transPrefix: [whisper_token] = [
            whisper_token_sot(ctx),
            whisper_token_lang(ctx, langID),
            whisper_token_translate(ctx),
            whisper_token_not(ctx)
        ]
        let rawTranslated = decodeGreedy(ctx: ctx, prefixTokens: transPrefix, nThreads: nThreads).text
        let translatedText = WhisperEngine.isHallucinatedOutroPhrase(rawTranslated, originalSourceText: originalText) ? "" : rawTranslated

        return (originalText, translatedText, detectedCode, pass1NoSpeechProb)
    }

 //plumber: calculates no_speech probability over raw logits on step 0, breaks multi-token repetition loops, and rejects musical artifacts
    private func decodeGreedy(
        ctx: OpaquePointer,
        prefixTokens: [whisper_token],
        nThreads: Int32,
        maxTokens: Int = 128
    ) -> (text: String, noSpeechProb: Float) {
        var nPast: Int32 = 0
        var currentTokens = prefixTokens
        var outputTokens: [whisper_token] = []
        var tokenLogprobs: [Float] = []
        var noSpeechProb: Float = 0.0
        let eot = whisper_token_eot(ctx)
        let nVocab = whisper_n_vocab(ctx)
        let nospToken = whisper_token_nosp(ctx)
        var didBreakRepetitionLoop = false

        for step in 0..<maxTokens {
            let status = whisper_decode(ctx, currentTokens, Int32(currentTokens.count), nPast, nThreads)
            guard status == 0 else { break }
            nPast += Int32(currentTokens.count)

            guard let logitsPtr = whisper_get_logits(ctx) else { break }
            let lastTokenOffset = (currentTokens.count - 1) * Int(nVocab)

 //Compute log-sum-exp over the FULL vocabulary (including whisper_token_nosp and special tokens)
 //Normalizing over all logits ensures token logprobs reflect true probability mass.
            var maxAllLogit: Float = -Float.infinity
            for i in 0..<Int(nVocab) {
                let l = logitsPtr[lastTokenOffset + i]
                if l > maxAllLogit { maxAllLogit = l }
            }
            var sumExpAll: Float = 0.0
            for i in 0..<Int(nVocab) {
                let l = logitsPtr[lastTokenOffset + i]
                if l > -1e30 {
                    sumExpAll += exp(l - maxAllLogit)
                }
            }
            let stepLogSumExp = (sumExpAll > 0 ? log(sumExpAll) : 0) + maxAllLogit

 //Step 0: Calculate no_speech probability over the entire vocabulary prior to logit filtering.
 //On non-speech audio (music, silence, room noise), Whisper concentrates probability on whisper_token_nosp.
            if step == 0 && nospToken >= 0 && nospToken < nVocab {
                let nospLogit = logitsPtr[lastTokenOffset + Int(nospToken)]
                noSpeechProb = exp(nospLogit - stepLogSumExp)

 //If non-speech probability is high (>0.70), immediately reject the chunk.
                if noSpeechProb > 0.70 {
                    return ("", noSpeechProb)
                }
            }

            var bestToken: whisper_token = eot
            var bestLogit: Float = -Float.infinity
            let searchLimit = min(Int(eot), Int(nVocab - 1))

            for i in 0...searchLimit {
                let logit = logitsPtr[lastTokenOffset + i]
                if logit > bestLogit {
                    bestLogit = logit
                    bestToken = whisper_token(i)
                }
            }

            if bestToken == eot { break }

            let tokenLogprob = bestLogit - stepLogSumExp

 //Step 0 check: if non-speech probability is moderate and top text token has low confidence, reject immediately
            if step == 0 && noSpeechProb > 0.50 && tokenLogprob < -1.0 {
                return ("", noSpeechProb)
            }

            tokenLogprobs.append(tokenLogprob)

            outputTokens.append(bestToken)

 //Multi-token repetition loop detection (e.g. "I'm sorry. I'm sorry.", "おやすみなさい おやすみなさい")
            if let loopInfo = WhisperEngine.detectRepetitionLoop(tokens: outputTokens) {
                didBreakRepetitionLoop = true
 //If this is a runaway repetition sink on low-confidence audio, terminate immediately
                if outputTokens.count <= loopInfo.cycleLength * 3 && noSpeechProb > 0.35 {
                    return ("", noSpeechProb)
                }
 //Strip trailing repeated cycle so valid preceding speech is not polluted
                outputTokens.removeLast(loopInfo.cycleLength)
                break
            }

            currentTokens = [bestToken]
        }

        guard !outputTokens.isEmpty else { return ("", noSpeechProb) }

 //Standard OpenAI Whisper threshold: if no_speech_prob > 0.50 AND average logprob < -1.0,
 //classify the entire segment as non-speech.
        let avgLogprob = tokenLogprobs.reduce(0, +) / Float(max(1, tokenLogprobs.count))
        if noSpeechProb > 0.50 && avgLogprob < -1.0 {
            return ("", noSpeechProb)
        }

 //If decoding broke due to a repetition loop and the sequence has low confidence, discard
        if didBreakRepetitionLoop && (noSpeechProb > 0.40 || avgLogprob < -0.80) {
            return ("", noSpeechProb)
        }

        var rawBytes: [UInt8] = []
        for token in outputTokens {
            if let cStr = whisper_token_to_str(ctx, token) {
                let len = strlen(cStr)
                cStr.withMemoryRebound(to: UInt8.self, capacity: len) { ptr in
                    rawBytes.append(contentsOf: UnsafeBufferPointer(start: ptr, count: len))
                }
            }
        }
        let result = String(decoding: rawBytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

 //Strip pure musical notes, wave dashes, and subtitle cue hallucinations (e.g. "♪〜 ♪〜", "[Music]")
        if WhisperEngine.isPureMusicOrNonSpeech(result) {
            return ("", noSpeechProb)
        }

 //Strip solitary acoustic artifacts (e.g. solitary "ん", "ー", "っ", or ellipses) on ambiguous audio
        if WhisperEngine.isSolitaryAcousticArtifact(result) && noSpeechProb > 0.25 {
            return ("", noSpeechProb)
        }

        return (result, noSpeechProb)
    }

 ///Detects repeating phrase cycles from 1 to 8 tokens long.
 ///Whisper hallucination sinks manifest as 1-8 token cycles repeating consecutively.
 ///
 ///requiredCycles was 3 (n==1) / 2 (n>1), which fires on a
 ///single natural repeat - and reduplication for emphasis is common, especially in
 ///Japanese ("ちょっとちょっと" = "hold on, hold on",
 ///"はいはい" = "yeah yeah"). The caller (decodeGreedy) treats any
 ///detected loop as a stop signal and discards everything decoded afterward in that
 ///chunk, so a false positive here doesn't just drop one duplicated word - it
 ///truncates the rest of the utterance in both the transcript and translation passes.
 ///Raising the bar to 4 reps (n==1) / 3 reps (n>1) still catches genuine hallucination
 ///sinks, which loop far beyond 3 repeats once the decoder gets stuck, while tolerating
 ///a single legitimate double-repeat.
    public static func detectRepetitionLoop(tokens: [whisper_token]) -> (isLoop: Bool, cycleLength: Int)? {
        let count = tokens.count
        for n in 1...8 {
            let requiredCycles = (n == 1) ? 4 : 3
            let neededTokens = n * requiredCycles
            guard count >= neededTokens else { continue }

            let pattern = tokens[(count - n)..<count]
            var isLoop = true
            for cycle in 1..<requiredCycles {
                let cycleStart = count - (cycle + 1) * n
                let cycleSlice = tokens[cycleStart..<(cycleStart + n)]
                if !cycleSlice.elementsEqual(pattern) {
                    isLoop = false
                    break
                }
            }
            if isLoop {
                return (true, n)
            }
        }
        return nil
    }

 ///Evaluates whether decoded text consists solely of musical notes, wave dashes,
 ///subtitle sound tags, or punctuation without any real spoken words/glyphs.
    public static func isPureMusicOrNonSpeech(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        let lower = trimmed.lowercased()
        let nonSpeechPhrases: Set<String> = [
            "[music]", "(music)", "[applause]", "(applause)",
            "[laughter]", "(laughter)", "[silence]", "(silence)",
            "[blank_audio]", "(blank_audio)", "[cough]", "(cough)",
            "[snicker]", "(snicker)", "[cheering]", "(cheering)"
        ]
        if nonSpeechPhrases.contains(lower) {
            return true
        }

        var hasSpeechGlyph = false
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            let isCJK = (v >= 0x3040 && v <= 0x309F) ||
                        (v >= 0x30A0 && v <= 0x30FF) ||
                        (v >= 0x4E00 && v <= 0x9FFF) ||
                        (v >= 0xAC00 && v <= 0xD7AF)
            if CharacterSet.alphanumerics.contains(scalar) || isCJK {
                hasSpeechGlyph = true
                break
            }
        }

        return !hasSpeechGlyph
    }

 ///Evaluates whether decoded text consists solely of solitary acoustic filler sounds
 ///(such as Japanese nasal hum "ん", prolonged tone "ー", choked sound "っ", or ellipses)
 ///that are generated when background music or low-frequency hum vibrates without speech.
    public static func isSolitaryAcousticArtifact(_ text: String) -> Bool {
        let stripped = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".…。、!！?？ -〜~"))
        let solitaryHums: Set<String> = [
            "ん", "ン", "ー", "っ", "ッ", "んー", "うーん", "えー", "えっと", "n", "m", "mm", "mmm"
        ]
        return stripped.isEmpty || solitaryHums.contains(stripped)
    }

 ///Known standalone outro and credit phrases that Whisper characteristically hallucinates
 ///during silence, low-energy background room noise, or trailing chunks.
    public static let standaloneOutroPhrases: Set<String> = [
        "thank you",
        "thank you very much",
        "thank you so much",
        "thankyou",
        "thanks",
        "thanks a lot",
        "thank you guys",
        "thank you all",
        "thank you for watching",
        "thank you for watching this video",
        "thanks for watching",
        "thanks for watching this video",
        "thank you for listening",
        "thanks for listening",
        "thank you very much for watching",
        "please subscribe",
        "please subscribe to my channel",
        "subscribe to my channel",
        "like and subscribe",
        "don't forget to subscribe",
        "see you in the next video",
        "see you next time",
        "bye bye",
        "bye-bye",
        "i'm sorry",
        "i am sorry",
        "sorry",
        "french citizens were taken captive"
    ]

 ///Detects if a phrase is an isolated outro hallucination emitted on low energy or trailing silence.
    public static func isStandaloneOutroPhrase(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalized = trimmed
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?,…~- \"'"))
            .lowercased()
        return standaloneOutroPhrases.contains(normalized)
    }

 ///Detects hallucinated outro phrases (e.g. "Thank you for watching.", "Please subscribe.")
 ///that Whisper emits during music, silence, or acoustic hums when translated to English.
 ///Returns true if the phrase is hallucinated and not present in the original source text.
    public static func isHallucinatedOutroPhrase(_ translated: String, originalSourceText: String) -> Bool {
        let trimmed = translated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let normalized = trimmed
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?,…~- \"'"))
            .lowercased()

        if standaloneOutroPhrases.contains(normalized) {
            let orig = originalSourceText.lowercased()
            let legitimateKeywords = [
                "ありがとう", "有難う", "感謝",
                "視聴", "見て", "ご視聴", "ご覧",
                "チャンネル", "登録",
                "thank", "watch", "subscrib", "listen", "merci", "gracias", "danke"
            ]
            let isLegit = legitimateKeywords.contains { orig.contains($0) }
            return !isLegit
        }

        return false
    }

 ///Transcribes an in-memory buffer of 16kHz mono Float32 audio samples and formats the
 ///resulting speech with intelligent pause-aware paragraph breaks.
 ///
 ///- Parameters:
 ///- samples: Raw 16kHz float samples in RAM.
 ///- initialPrompt: Optional prior text prompt for style or context conditioning.
 ///- language: Language code (e.g. "en").
 ///- translate: When true, Whisper translates the spoken foreign audio into English.
 ///- Returns: Formatted text with natural paragraph breaks.
    public func transcribe(
        samples: [Float],
        initialPrompt: String? = nil,
        language: String = "en",
        translate: Bool = false
    ) throws -> String {
        let segments = try transcribeSegments(samples: samples, initialPrompt: initialPrompt, language: language, translate: translate)
        return TranscriptFormatter.format(segments: segments)
    }
}
