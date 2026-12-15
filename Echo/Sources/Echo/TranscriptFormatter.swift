import Foundation

//MARK: - Transcript Segment
///A single transcribed segment from Whisper, carrying acoustic timestamps.
///
///reviewer 0dd8079 also carried a speaker-turn flag here, sourced from whisper.cpp's
///tinydiarize support - removed (2026-09-11, reviewer +) because it was dead at
///runtime (fullParams.tdrz_enable was never set, so the underlying whisper.cpp call
///always returned false) and, more fundamentally, only whisper.cpp's single
///small.en-tdrz model supports it at all - no large/turbo/multilingual variant does,
///so wiring it up for real would mean trading away the accuracy and language
///coverage `ggml-large-v3-turbo.bin` was chosen for. author: "it's really the pause
///stuff I care about" - that's the only paragraph-break signal this needs.
public struct TranscriptSegment: Equatable, Sendable {
    public let text: String
 ///Start time on the original audio timeline in centiseconds (10ms units; 100cs = 1.0s).
    public let t0: Int64
 ///End time on the original audio timeline in centiseconds (10ms units; 100cs = 1.0s).
    public let t1: Int64
 ///Clean canonical speaker label associated with this segment (e.g. "Speaker A", "Speaker B").
    public var speakerId: String?
 ///Acoustic clustering confidence quality score (0.0 to 1.0).
    public var qualityScore: Float?
 ///Structural or acoustic diagnostic uncertainty flags.
    public var flags: [String]
 ///Audio input source mode (e.g. microphone or system audio).
    public var source: AudioInputMode?
 ///Whisper decoder noSpeech probability (0.0 to 1.0), if available.
    public var noSpeechProb: Float?

    private static let uncertainFlags: Set<String> = [
        "multi_speaker_overlap",
        "no_acoustic_coverage",
        "micro_cluster_folded",
        "pending_label",
        "low_acoustic_confidence"
    ]

 ///Whether this segment is considered low-confidence or acoustically uncertain.
 ///Excludes routine seam deduplication flags ("dedup_trimmed").
    public var isUncertain: Bool {
        if let q = qualityScore, q < 0.60 {
            return true
        }
        return flags.contains { Self.uncertainFlags.contains($0) }
    }

 ///Formatted speaker label for human transcript rendering, appending `(?)` if uncertain.
    public var displaySpeakerLabel: String? {
        guard let speaker = speakerId else { return nil }
        return isUncertain ? "\(speaker) (?)" : speaker
    }
    
    public init(
        text: String,
        t0: Int64,
        t1: Int64,
        speakerId: String? = nil,
        qualityScore: Float? = nil,
        flags: [String] = [],
        source: AudioInputMode? = .microphone,
        noSpeechProb: Float? = nil
    ) {
        self.text = text
        self.t0 = t0
        self.t1 = t1
        self.speakerId = speakerId
        self.qualityScore = qualityScore
        self.flags = flags
        self.source = source
        self.noSpeechProb = noSpeechProb
    }
}

//MARK: - Intelligent Transcript Formatter
///Pure, dependency-free speech formatter that turns raw Whisper segments into structured paragraphs.
///Applies meeting streaming timing heuristics:
///1. Natural paragraph breaks: pause >= 1.5s following sentence-ending punctuation (., ?, !, 。, etc.).
///2. Extended silence breaks: prolonged pause >= 3.0s even without explicit terminal punctuation.
///3. Speaker turns: forces a paragraph break and prefixes the new speaker ("Speaker A:", "Speaker B:").
///4. Clean typography: normalizes whitespace, eliminates duplicate spaces, and trims paragraph indentation.
public enum TranscriptFormatter {
    
    private static let sentenceTerminals: [String] = [
        ".", "?", "!", "…",
        ".\"", "?\"", "!\"",
        ".'", "?'", "!'",
        ".”", "!”", "?”",
        "。”", "！”", "？”",
        "。", "！", "？"
    ]
    
 ///Generates a clean human-readable speaker label from a 0-based index (e.g. 0 -> "Speaker A", 1 -> "Speaker B").
    public static func canonicalSpeakerLabel(for index: Int) -> String {
        let alphabet = ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M", "N", "O", "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y", "Z"]
        if index < alphabet.count {
            return "Speaker \(alphabet[index])"
        }
        let first = alphabet[(index / 26) - 1]
        let second = alphabet[index % 26]
        return "Speaker \(first)\(second)"
    }

 ///Resolves a canonical speaker label (e.g. "Speaker A", "Speaker Z", "Speaker AA") back to its 0-based index.
    public static func canonicalIndex(for label: String) -> Int {
        let prefix = "Speaker "
        guard label.hasPrefix(prefix) else { return Int.max }
        let letters = String(label.dropFirst(prefix.count))
        let alphabet = ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M", "N", "O", "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y", "Z"]
        if letters.count == 1, let idx = alphabet.firstIndex(of: letters) {
            return idx
        }
        if letters.count == 2 {
            let firstChar = String(letters.prefix(1))
            let secondChar = String(letters.suffix(1))
            if let firstIdx = alphabet.firstIndex(of: firstChar),
               let secondIdx = alphabet.firstIndex(of: secondChar) {
                return (firstIdx + 1) * 26 + secondIdx
            }
        }
        return Int.max
    }
    
 ///A continuous time interval associated with a stable canonical speaker letter.
    public struct LabeledInterval: Sendable, Equatable {
        public let start: Double
        public let end: Double
        public let letter: String

        public init(start: Double, end: Double, letter: String) {
            self.start = start
            self.end = end
            self.letter = letter
        }
    }

 ///Matches raw acoustic cluster IDs across consecutive diarization passes using greedy time overlap.
 ///Matches raw acoustic cluster IDs across consecutive diarization passes using greedy time overlap.
 ///Ensures consistent canonical speaker letters ("Speaker A", "Speaker B") even when raw cluster IDs
 ///change or cluster counts flap between passes.
 ///
 ///- Mint Gate: Unassigned clusters require >= 10.0s of speech and >= 5% of pass speech
 ///to establish a new canonical speaker letter (first speaker exempt). Sub-gate clusters are folded into
 ///the temporally nearest established speaker, preventing transient micro-clusters (1.1-2.3s) from ratcheting
 ///the speaker alphabet.
    @discardableResult
    public static func matchClustersByOverlap(
        speakerSegments: [SpeakerSegment],
        previousIntervals: [LabeledInterval],
        nextAvailableIndex: inout Int,
        minOverlap: Double = 0.5,
        foldedClusters: inout Set<String>
    ) -> (speakerMap: [String: String], newIntervals: [LabeledInterval]) {
        guard !speakerSegments.isEmpty else {
            return ([:], previousIntervals)
        }

        let distinctClusters = Array(Set(speakerSegments.map(\.speakerId)))
        var speakerMap: [String: String] = [:]

 //1. Calculate speech duration per cluster and total speech duration in the current pass
        var clusterDurations: [String: Double] = [:]
        var totalSpeechDuration: Double = 0.0
        for s in speakerSegments {
            let dur = max(0.0, s.end - s.start)
            clusterDurations[s.speakerId, default: 0.0] += dur
            totalSpeechDuration += dur
        }

 //Helper to find the temporally nearest established speaker for a cluster
        func nearestEstablishedSpeaker(for cluster: String, establishedMap: [String: String]) -> String? {
            let clusterSegs = speakerSegments.filter { $0.speakerId == cluster }
            guard !clusterSegs.isEmpty else { return nil }

            var minDistance = Double.infinity
            var nearestSpeaker: String? = nil

 //Check against already established clusters in this pass
            for (estCluster, estSpeaker) in establishedMap {
                guard estCluster != cluster else { continue }
                let estSegs = speakerSegments.filter { $0.speakerId == estCluster }
                for cSeg in clusterSegs {
                    for eSeg in estSegs {
                        let dist: Double
                        if cSeg.end < eSeg.start {
                            dist = eSeg.start - cSeg.end
                        } else if cSeg.start > eSeg.end {
                            dist = cSeg.start - eSeg.end
                        } else {
                            dist = 0.0 // overlapping or adjacent
                        }
                        if dist < minDistance {
                            minDistance = dist
                            nearestSpeaker = estSpeaker
                        }
                    }
                }
            }

 //If no match in current pass, check against historical intervals
            if nearestSpeaker == nil {
                for cSeg in clusterSegs {
                    for pInt in previousIntervals {
                        let dist: Double
                        if cSeg.end < pInt.start {
                            dist = pInt.start - cSeg.end
                        } else if cSeg.start > pInt.end {
                            dist = cSeg.start - pInt.end
                        } else {
                            dist = 0.0
                        }
                        if dist < minDistance {
                            minDistance = dist
                            nearestSpeaker = pInt.letter
                        }
                    }
                }
            }
            return nearestSpeaker
        }

        if previousIntervals.isEmpty {
 //First pass of session: order clusters by earliest appearance t0
            var earliestT0: [String: Double] = [:]
            for s in speakerSegments {
                earliestT0[s.speakerId] = min(earliestT0[s.speakerId] ?? Double.infinity, s.start)
            }
            let sortedClusters = distinctClusters.sorted {
                (earliestT0[$0] ?? 0.0) < (earliestT0[$1] ?? 0.0)
            }
            for (idx, cluster) in sortedClusters.enumerated() {
                let cDur = clusterDurations[cluster] ?? 0.0
                let pct = totalSpeechDuration > 0 ? (cDur / totalSpeechDuration) : 0.0
 //First speaker of session is exempt from gate.
 //Subsequent clusters require >= 10.0s speech and >= 5% of total speech.
                let qualifies = (idx == 0) || (cDur >= 10.0 && pct >= 0.05)
                let underCap = nextAvailableIndex < 10

                if qualifies && underCap {
                    let label = canonicalSpeakerLabel(for: nextAvailableIndex)
                    nextAvailableIndex += 1
                    speakerMap[cluster] = label
                } else {
 //Fold into temporally nearest established speaker
                    if let nearest = nearestEstablishedSpeaker(for: cluster, establishedMap: speakerMap) {
                        speakerMap[cluster] = nearest
                        foldedClusters.insert(cluster)
                    } else if let lowestSpeaker = speakerMap.values.min(by: { canonicalIndex(for: $0) < canonicalIndex(for: $1) }) {
                        speakerMap[cluster] = lowestSpeaker
                        foldedClusters.insert(cluster)
                    } else {
                        let label = canonicalSpeakerLabel(for: nextAvailableIndex)
                        nextAvailableIndex += 1
                        speakerMap[cluster] = label
                    }
                }
            }
        } else {
 //Compute total overlap between each new cluster and each previously known letter
            struct Candidate {
                let cluster: String
                let letter: String
                let overlap: Double
            }

            let distinctLetters = Array(Set(previousIntervals.map(\.letter)))
            var candidates: [Candidate] = []

            for cluster in distinctClusters {
                let clusterSegs = speakerSegments.filter { $0.speakerId == cluster }
                for letter in distinctLetters {
                    let letterIntervals = previousIntervals.filter { $0.letter == letter }
                    var totalOverlap: Double = 0.0
                    for cSeg in clusterSegs {
                        for lInt in letterIntervals {
                            let start = max(cSeg.start, lInt.start)
                            let end = min(cSeg.end, lInt.end)
                            if end > start {
                                totalOverlap += (end - start)
                            }
                        }
                    }
                    if totalOverlap >= minOverlap {
                        candidates.append(Candidate(cluster: cluster, letter: letter, overlap: totalOverlap))
                    }
                }
            }

 //Sort candidates by overlap descending (greedy one-to-one)
            candidates.sort { $0.overlap > $1.overlap }

            var assignedClusters = Set<String>()
            var claimedLetters = Set<String>()

            for cand in candidates {
                if !assignedClusters.contains(cand.cluster) && !claimedLetters.contains(cand.letter) {
                    speakerMap[cand.cluster] = cand.letter
                    assignedClusters.insert(cand.cluster)
                    claimedLetters.insert(cand.letter)
                }
            }

 //For unassigned clusters: apply 10.0s / 5% mint gate & 10-speaker cap
            let unassigned = distinctClusters.filter { !assignedClusters.contains($0) }
            if !unassigned.isEmpty {
                var earliestT0: [String: Double] = [:]
                for s in speakerSegments {
                    if unassigned.contains(s.speakerId) {
                        earliestT0[s.speakerId] = min(earliestT0[s.speakerId] ?? Double.infinity, s.start)
                    }
                }
                let sortedUnassigned = unassigned.sorted {
                    (earliestT0[$0] ?? 0.0) < (earliestT0[$1] ?? 0.0)
                }
                for cluster in sortedUnassigned {
                    let cDur = clusterDurations[cluster] ?? 0.0
                    let pct = totalSpeechDuration > 0 ? (cDur / totalSpeechDuration) : 0.0
                    let qualifies = (cDur >= 10.0 && pct >= 0.05)
                    let underCap = nextAvailableIndex < 10

                    if qualifies && underCap {
                        let label = canonicalSpeakerLabel(for: nextAvailableIndex)
                        nextAvailableIndex += 1
                        speakerMap[cluster] = label
                        assignedClusters.insert(cluster)
                    } else {
 //Sub-gate cluster (or cap reached): fold into temporally nearest established speaker
                        if let nearest = nearestEstablishedSpeaker(for: cluster, establishedMap: speakerMap) {
                            speakerMap[cluster] = nearest
                            assignedClusters.insert(cluster)
                            foldedClusters.insert(cluster)
                        } else if let fallback = speakerMap.values.min(by: { canonicalIndex(for: $0) < canonicalIndex(for: $1) }) ?? previousIntervals.map(\.letter).min(by: { canonicalIndex(for: $0) < canonicalIndex(for: $1) }) {
                            speakerMap[cluster] = fallback
                            assignedClusters.insert(cluster)
                            foldedClusters.insert(cluster)
                        } else {
                            let label = canonicalSpeakerLabel(for: nextAvailableIndex)
                            nextAvailableIndex += 1
                            speakerMap[cluster] = label
                            assignedClusters.insert(cluster)
                        }
                    }
                }
            }
        }

 //Build new labeled intervals for future passes:
 //Only intervals from qualified (non-folded) clusters establish historical intervals,
 //preventing transient micro-clusters from generating ghost intervals.
        let currentPassIntervals = speakerSegments.compactMap { seg -> LabeledInterval? in
            guard !foldedClusters.contains(seg.speakerId), let label = speakerMap[seg.speakerId] else { return nil }
            return LabeledInterval(start: seg.start, end: seg.end, letter: label)
        }

 //Maintain per-letter interval history across passes:
 //Retain historical intervals for speakers absent in the current pass (e.g. temporary dropout,
 //flapping cluster count, or 1-cluster collapse pass) so they match their historical letter
 //upon returning and are never erased from history.
        let presentLetters = Set(currentPassIntervals.map(\.letter))
        let preservedHistoricalIntervals = previousIntervals.filter { !presentLetters.contains($0.letter) }
        let newIntervals = currentPassIntervals + preservedHistoricalIntervals

        return (speakerMap, newIntervals)
    }

 ///Convenience overload of matchClustersByOverlap without foldedClusters inout parameter.
    public static func matchClustersByOverlap(
        speakerSegments: [SpeakerSegment],
        previousIntervals: [LabeledInterval],
        nextAvailableIndex: inout Int,
        minOverlap: Double = 0.5
    ) -> (speakerMap: [String: String], newIntervals: [LabeledInterval]) {
        var unused = Set<String>()
        return matchClustersByOverlap(
            speakerSegments: speakerSegments,
            previousIntervals: previousIntervals,
            nextAvailableIndex: &nextAvailableIndex,
            minOverlap: minOverlap,
            foldedClusters: &unused
        )
    }

 ///Merges raw Whisper transcript segments with speaker diarization segments based on maximum timestamp overlap.
 ///Maps raw cluster IDs to clean sequential labels (e.g. "Speaker A", "Speaker B").
    public static func mergeSpeakers(
        transcriptSegments: [TranscriptSegment],
        speakerSegments: [SpeakerSegment],
        speakerMap: [String: String]? = nil,
        prefixEndTime: Double? = nil,
        fallbackSpeaker: String? = nil,
        foldedClusters: Set<String> = [],
        isFinal: Bool = false
    ) -> [TranscriptSegment] {
        guard !transcriptSegments.isEmpty else { return [] }

 //Case A: Acoustic diarization produced segments
        if !speakerSegments.isEmpty {
 //Calculate total speech duration per cluster
            var clusterDurations: [String: Double] = [:]
            var totalSpeechDuration: Double = 0.0
            for sSeg in speakerSegments {
                let dur = max(0.0, sSeg.end - sSeg.start)
                clusterDurations[sSeg.speakerId, default: 0.0] += dur
                totalSpeechDuration += dur
            }

 //Identify dominant speaker if one exists
            let dominantSpeaker = clusterDurations.max { $0.value < $1.value }

            var rawSpeakerToLabel: [String: String] = speakerMap ?? [:]
            var nextSpeakerIndex = 0

            let diarizationFlags: Set<String> = [
                "multi_speaker_overlap",
                "no_acoustic_coverage",
                "micro_cluster_folded",
                "pending_label",
                "suppressed_hallucination"
            ]

            var mergedSegments: [TranscriptSegment] = []
            var lastAssignedSpeaker: String? = fallbackSpeaker

            for seg in transcriptSegments {
                if seg.flags.contains("pinned_local_speaker") {
                    var pinnedFlags = seg.flags.filter { $0 != "suppressed_hallucination" }
                    if isFinal,
                       WhisperEngine.isStandaloneOutroPhrase(seg.text),
                       (seg.noSpeechProb ?? 0.0) > 0.25 {
                        pinnedFlags.append("suppressed_hallucination")
                    }
                    mergedSegments.append(TranscriptSegment(
                        text: seg.text,
                        t0: seg.t0,
                        t1: seg.t1,
                        speakerId: seg.speakerId,
                        qualityScore: nil,
                        flags: pinnedFlags,
                        source: seg.source,
                        noSpeechProb: seg.noSpeechProb
                    ))
                    continue
                }

                let segStart = Double(seg.t0) / 100.0
                let segEnd = Double(seg.t1) / 100.0
                let segDuration = max(0.01, segEnd - segStart)

 //Strip prior diarization flags to prevent accumulation across re-merges
                var flags = seg.flags.filter { !diarizationFlags.contains($0) }

 //If segment starts past the diarized prefix window during rolling live pass, treat as pending
                if let prefixEnd = prefixEndTime, segStart >= prefixEnd {
                    flags.append("pending_label")
                    let provisionalSpeaker = seg.speakerId ?? lastAssignedSpeaker
                    mergedSegments.append(TranscriptSegment(
                        text: seg.text,
                        t0: seg.t0,
                        t1: seg.t1,
                        speakerId: provisionalSpeaker,
                        qualityScore: seg.qualityScore,
                        flags: flags,
                        source: seg.source,
                        noSpeechProb: seg.noSpeechProb
                    ))
                    continue
                }

                var maxOverlap: Double = 0.0
                var bestSpeaker: String? = nil
                var bestQuality: Float? = nil
                var bestSpeakerSegment: SpeakerSegment? = nil

                var overlappingSpeakers = Set<String>()
                for sSeg in speakerSegments {
                    let overlapStart = max(segStart, sSeg.start)
                    let overlapEnd = min(segEnd, sSeg.end)
                    let overlap = max(0.0, overlapEnd - overlapStart)

                    if overlap >= 0.20 || (overlap / segDuration) >= 0.20 {
                        overlappingSpeakers.insert(sSeg.speakerId)
                    }

                    if overlap > maxOverlap {
                        maxOverlap = overlap
                        bestSpeaker = sSeg.speakerId
                        bestQuality = sSeg.qualityScore
                        bestSpeakerSegment = sSeg
                    }
                }

                if overlappingSpeakers.count >= 2 || (bestSpeakerSegment?.flags.contains("multi_speaker_overlap") == true) {
                    if !flags.contains("multi_speaker_overlap") {
                        flags.append("multi_speaker_overlap")
                    }
                }

 //If no direct overlap, check if seg falls into a small boundary gap near a speaker segment
                if bestSpeaker == nil {
                    var minDistance: Double = Double.infinity
                    var nearestSegment: SpeakerSegment? = nil
                    for sSeg in speakerSegments {
                        let distance: Double
                        if segEnd < sSeg.start {
                            distance = sSeg.start - segEnd
                        } else if segStart > sSeg.end {
                            distance = segStart - sSeg.end
                        } else {
                            distance = 0.0
                        }
                        if distance < minDistance {
                            minDistance = distance
                            nearestSegment = sSeg
                        }
                    }
                    if let nearest = nearestSegment, minDistance <= 0.75 {
                        bestSpeaker = nearest.speakerId
                        bestQuality = nearest.qualityScore
                        if nearest.flags.contains("multi_speaker_overlap"), !flags.contains("multi_speaker_overlap") {
                            flags.append("multi_speaker_overlap")
                        }
                    } else {
                        flags.append("no_acoustic_coverage")
                    }
                }

                if let q = bestQuality, q < 0.60, !flags.contains("low_acoustic_confidence") {
                    flags.append("low_acoustic_confidence")
                }

 //Acoustic Hallucination Shield (flag-and-hide)
 //Suppresses Whisper hallucinated outro phrases ("Thank you.", "Bye.", etc.) during non-speech periods (e.g. applause)
 //Applied strictly on final transcript at stop (isFinal == true) per author decision.
                if isFinal,
                   !speakerSegments.isEmpty,
                   !flags.contains("pending_label"),
                   WhisperEngine.isStandaloneOutroPhrase(seg.text),
                   bestSpeaker == nil || flags.contains("no_acoustic_coverage") {
                    let qualifiesNoSpeech = (seg.noSpeechProb ?? 0.0) > 0.25
                    if qualifiesNoSpeech {
                        if !flags.contains("no_acoustic_coverage") {
                            flags.append("no_acoustic_coverage")
                        }
                        if !flags.contains("suppressed_hallucination") {
                            flags.append("suppressed_hallucination")
                        }
                    }
                }

 //If raw cluster was folded under mint gate, flag as micro_cluster_folded (?)
                if let raw = bestSpeaker, foldedClusters.contains(raw) {
                    flags.append("micro_cluster_folded")
                }

 //Noise-rejection: If a secondary cluster represents < 10% of total speech AND < 1.0s, fold into dominant speaker
                if let raw = bestSpeaker, let dom = dominantSpeaker, dom.key != raw {
                    let rawDuration = clusterDurations[raw] ?? 0.0
                    if rawDuration < 1.0 && (totalSpeechDuration > 0 && (rawDuration / totalSpeechDuration) < 0.10) {
                        bestSpeaker = dom.key
                        if !flags.contains("micro_cluster_folded") {
                            flags.append("micro_cluster_folded")
                        }
                    }
                }

                let finalLabel: String?
                if let raw = bestSpeaker {
                    if let mapped = rawSpeakerToLabel[raw] {
                        finalLabel = mapped
                    } else {
                        let label = canonicalSpeakerLabel(for: nextSpeakerIndex)
                        rawSpeakerToLabel[raw] = label
                        nextSpeakerIndex += 1
                        finalLabel = label
                    }
                } else {
                    finalLabel = nil
                }

                if let fl = finalLabel {
                    lastAssignedSpeaker = fl
                }

                if !flags.isEmpty, let label = finalLabel {
                    AppLogger.shared.debug(
                        "Segment [\(String(format: "%.2f", segStart))s - \(String(format: "%.2f", segEnd))s] attributed to \(label) with flags: \(flags.joined(separator: ", "))",
                        subsystem: "Diarization"
                    )
                }

                mergedSegments.append(TranscriptSegment(
                    text: seg.text,
                    t0: seg.t0,
                    t1: seg.t1,
                    speakerId: finalLabel,
                    qualityScore: bestQuality,
                    flags: flags,
                    source: seg.source,
                    noSpeechProb: seg.noSpeechProb
                ))
            }

            return mergedSegments
        }

 //Case B: Diarization segments are empty (< 5s threshold or no acoustic clusters).
 //Audio without acoustic multi-speaker clusters remains single speaker (no synthetic alternation on pauses).
        if isFinal && transcriptSegments.contains(where: { $0.flags.contains("pinned_local_speaker") }) {
            return transcriptSegments.map { seg in
                guard seg.flags.contains("pinned_local_speaker") else { return seg }
                var pinnedFlags = seg.flags.filter { $0 != "suppressed_hallucination" }
                if WhisperEngine.isStandaloneOutroPhrase(seg.text),
                   (seg.noSpeechProb ?? 0.0) > 0.25 {
                    pinnedFlags.append("suppressed_hallucination")
                }
                return TranscriptSegment(
                    text: seg.text,
                    t0: seg.t0,
                    t1: seg.t1,
                    speakerId: seg.speakerId,
                    qualityScore: nil,
                    flags: pinnedFlags,
                    source: seg.source,
                    noSpeechProb: seg.noSpeechProb
                )
            }
        }
        return transcriptSegments
    }
    
 ///Determines whether the given text segment ends with sentence-terminating punctuation.
    public static func endsWithSentenceTerminal(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return sentenceTerminals.contains { trimmed.hasSuffix($0) }
    }
    
 ///Returns true if a segment should be rendered in human-facing transcripts and relabeled Markdown files.
 ///Segments retained only for sidecar diagnostics ("suppressed_hallucination" or unconfirmed high-noSpeechProb
 ///standalone outro hallucinations) return false.
    internal static func shouldRenderInTranscript(_ segment: TranscriptSegment) -> Bool {
        let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if segment.flags.contains("suppressed_hallucination") { return false }
        if WhisperEngine.isStandaloneOutroPhrase(trimmed) && (segment.noSpeechProb ?? 0.0) > 0.30 {
 //If this segment has an acoustically confirmed diarized speaker assignment, keep it.
 //Pinned local mic segments ("You") are device-attributed rather than acoustically diarized,
 //so they still filter high-noSpeechProb (> 0.30) breath/noise outro hallucinations.
            if let speaker = segment.speakerId,
               !speaker.isEmpty,
               !segment.flags.contains("no_acoustic_coverage"),
               !segment.flags.contains("pinned_local_speaker") {
                return true
            }
            return false
        }
        return true
    }

 ///Formats an array of Whisper segments into formatted text with natural paragraph breaks
 ///and speaker labels if present.
 ///
 ///- Parameters:
 ///- segments: Raw segments with timestamps and optional speaker attribution.
 ///- paragraphPauseThreshold: Minimum pause (in seconds) after a complete sentence to start a new paragraph (default 1.5s).
 ///- extendedPauseThreshold: Extended silence (in seconds) that forces a new paragraph even without explicit terminal punctuation (default 3.0s).
 ///- Returns: Formatted text with double-newline (\n\n) paragraph breaks and "Speaker X: " prefixes on turns.
    public static func format(
        segments: [TranscriptSegment],
        paragraphPauseThreshold: Double = 1.5,
        extendedPauseThreshold: Double = 3.0
    ) -> String {
 //Filter out completely blank segments, acoustically suppressed hallucinations,
 //and standalone outro hallucinations on non-diarized/dictation/pinned-mic paths.
        let validSegments = segments.filter { shouldRenderInTranscript($0) }
        
        guard let first = validSegments.first else {
            return ""
        }
        
        var currentSpeaker = first.displaySpeakerLabel
        let firstText = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var result: String
        if let speaker = currentSpeaker {
            result = "\(speaker): \(firstText)"
        } else {
            result = firstText
        }
        
        for i in 1..<validSegments.count {
            let prev = validSegments[i - 1]
            let curr = validSegments[i]
            
            let currClean = curr.text.trimmingCharacters(in: .newlines)
            let currTrimmed = currClean.trimmingCharacters(in: .whitespaces)
            guard !currTrimmed.isEmpty else { continue }
            
            let pauseSeconds = max(0.0, Double(curr.t0 - prev.t1) / 100.0)
            let prevEndsSentence = endsWithSentenceTerminal(prev.text)
            
            let speakerChanged = (curr.displaySpeakerLabel != currentSpeaker)
            
            let isParagraphBreak = speakerChanged
                || (pauseSeconds >= paragraphPauseThreshold && prevEndsSentence)
                || (pauseSeconds >= extendedPauseThreshold)
            
            if isParagraphBreak {
                if speakerChanged, let newSpeaker = curr.displaySpeakerLabel {
                    result += "\n\n" + "\(newSpeaker): " + currTrimmed
                    currentSpeaker = newSpeaker
                } else if speakerChanged && curr.displaySpeakerLabel == nil {
                    result += "\n\n" + currTrimmed
                    currentSpeaker = nil
                } else {
                    result += "\n\n" + currTrimmed
                }
            } else {
                if result.hasSuffix(" ") {
                    result += currTrimmed
                } else if currClean.hasPrefix(" ") {
                    result += currClean
                } else {
                    result += " " + currTrimmed
                }
            }
        }
        
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

 ///Merges transcript segments with speaker segments and formats the resulting conversation.
    public static func format(
        segments: [TranscriptSegment],
        speakerSegments: [SpeakerSegment],
        paragraphPauseThreshold: Double = 1.5,
        extendedPauseThreshold: Double = 3.0
    ) -> String {
        let merged = mergeSpeakers(
            transcriptSegments: segments,
            speakerSegments: speakerSegments
        )
        return format(
            segments: merged,
            paragraphPauseThreshold: paragraphPauseThreshold,
            extendedPauseThreshold: extendedPauseThreshold
        )
    }

 ///Matches Stage 2 offline diarization clusters against session intervals.
 ///Matches only against letters that passed the 10s gate; if fewer than 2 qualified letters exist,
 ///or if Stage 2 clusters overlap none, labels by earliest appearance (Speaker A, Speaker B).
    public static func matchStage2Clusters(
        segments: [SpeakerSegment],
        sessionIntervals: [LabeledInterval],
        nextSpeakerIndex: Int
    ) -> [String: String] {
        let distinctHistoryLetters = Array(Set(sessionIntervals.map(\.letter)))
        if distinctHistoryLetters.count < 2 {
            return fallbackStage2SpeakerMap(for: segments)
        }

        var nextIdx = nextSpeakerIndex
        var folded = Set<String>()
        let (stage2Map, _) = matchClustersByOverlap(
            speakerSegments: segments,
            previousIntervals: sessionIntervals,
            nextAvailableIndex: &nextIdx,
            foldedClusters: &folded
        )

        let mappedLetters = Set(stage2Map.values)
        let distinctClusters = Set(segments.map(\.speakerId))
        if distinctClusters.count >= 2 && mappedLetters.count < 2 {
            return fallbackStage2SpeakerMap(for: segments)
        }

        return stage2Map
    }

 ///Generates canonical labels (Speaker A, Speaker B, etc.) based strictly on earliest appearance t0.
    public static func fallbackStage2SpeakerMap(for segments: [SpeakerSegment]) -> [String: String] {
        var earliestT0: [String: Double] = [:]
        for s in segments {
            earliestT0[s.speakerId] = min(earliestT0[s.speakerId] ?? Double.infinity, s.start)
        }
        let sortedClusters = Array(Set(segments.map(\.speakerId))).sorted {
            (earliestT0[$0] ?? 0.0) < (earliestT0[$1] ?? 0.0)
        }
        var map: [String: String] = [:]
        for (idx, cluster) in sortedClusters.enumerated() {
            map[cluster] = canonicalSpeakerLabel(for: idx)
        }
        return map
    }
}
