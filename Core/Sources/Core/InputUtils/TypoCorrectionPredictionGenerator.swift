import Foundation
import KanaKanjiConverterModuleWithDefaultDictionary

struct TypoCorrection: Sendable {
    let reading: String
    let candidate: Candidate
}

actor TypoCorrectionPredictionGenerator {
    static let shared = TypoCorrectionPredictionGenerator()

    private lazy var typoConverter = KanaKanjiConverter.withDefaultDictionary()
    private lazy var surfaceConverter = KanaKanjiConverter.withDefaultDictionary()
    private let refinementWorker = RefinementWorker()

    enum Presentation {
        case prediction, mixedPrediction, conversion
    }

    // swiftlint:disable:next cyclomatic_complexity function_parameter_count
    func corrections(
        for input: ComposingText,
        inputStyle: InputStyle,
        keyboardLayout: Config.KeyboardLayout.Value,
        previousDisplay: String,
        leftSideContext: String,
        modelDirectory: URL,
        options: ConvertRequestOptions,
        afterBackspace: Bool,
        presentation: Presentation,
        onCandidates: @MainActor @Sendable ([TypoCorrection]) -> Void
    ) async throws -> [TypoCorrection] {
        try Task.checkCancellation()
        guard DebugTypoCorrectionWeights.canReadRequiredWeightFiles(modelDirectoryURL: modelDirectory) else {
            return []
        }
        let languageModel = ExperimentalTypoCorrectionConfig.LanguageModel.ngram(
            .init(prefix: modelDirectory.appendingPathComponent("lm_").path)
        )
        let originalReading = input.convertTarget.toHiragana()
        let detachedVoicingRepairs = Self.detachedVoicingRepairs(for: originalReading)
        let containsKana = originalReading.unicodeScalars.contains { (0x3041...0x3096).contains($0.value) }
        let english = containsKana ? Self.englishRuns(in: originalReading) : []
        var scoring = ReadingScoring(languageModel: languageModel, options: options, leftSideContext: leftSideContext, english: english)
        var parallelScores: [String: Float] = [:]
        func readingScore(_ reading: String) -> Float? {
            parallelScores[reading] ?? scoring.score(reading, using: self.typoConverter)
        }

        func correctionScore(_ reading: String, cost: Float) -> Float? {
            let penaltyPerUnitCost: Float = 0.02
            return readingScore(reading).map { $0 - penaltyPerUnitCost * cost }
        }

        let usesKanaBrackets = Self.reading(for: [.init(piece: Self.replacementKey("「"), inputStyle: inputStyle)]) == "゛"
            && Self.reading(for: [.init(piece: Self.replacementKey("」"), inputStyle: inputStyle)]) == "゜"
        let layout = TypoKeyboardLayout.layout(for: keyboardLayout, usesKanaBrackets: usesKanaBrackets)
        var costs: [String: Float] = [:]
        func isCorrectionReading(_ reading: String) -> Bool {
            reading.count >= 2 && reading != originalReading
                && !reading.contains(where: { Self.detachedVoicingMarks[$0] != nil })
        }
        func addReading(_ reading: String, cost: Float) {
            guard isCorrectionReading(reading) else {
                return
            }
            costs[reading] = min(costs[reading] ?? cost, cost)
        }

        func addKeyRefinements(to seed: KeyAlternative) throws {
            for (reading, cost) in try Self.keyRefinementCosts(from: [seed.refinementSeed], layout: layout, inputStyle: inputStyle) {
                addReading(reading, cost: cost)
            }
        }

        func addModelRepairs(to seed: ComposingText, cost: Float) throws {
            try Task.checkCancellation()
            let results = self.typoConverter.experimentalRequestTypoCorrection(
                leftSideContext: leftSideContext,
                composingText: seed,
                options: options,
                inputStyle: inputStyle,
                config: .init(
                    languageModel: languageModel,
                    beamSize: 24,
                    topK: 32,
                    nBest: 12,
                    alpha: 0.5,
                    beta: afterBackspace ? 2 : 2.5,
                    gamma: 1.25
                )
            )
            let originalKeys = Array(seed.input.map(\.piece).inputString().lowercased())
            let original = results.first { $0.channelCost == 0 }
            let hasUniformInputStyle = originalKeys.count == seed.input.count && seed.input.allSatisfy { $0.inputStyle == inputStyle }
            let knownKeys = Set(originalKeys)
            for result in results where result.channelCost > 0 {
                let correctedKeys = Array(result.correctedInput)
                guard afterBackspace || correctedKeys.count == originalKeys.count else { continue }
                let canReplay = hasUniformInputStyle && (
                    inputStyle == .roman2kana || original?.correctedInput == String(originalKeys)
                    || correctedKeys.allSatisfy { $0.isASCII || knownKeys.contains($0) }
                )
                let reading = canReplay
                    ? Self.replayedReading(result.correctedInput, replacing: originalKeys, in: seed, inputStyle: inputStyle)
                    : result.convertedText.toHiragana()
                addReading(reading, cost: cost + result.channelCost)
            }
        }

        guard readingScore(originalReading) != nil else {
            return []
        }
        var conversionOptions = options
        conversionOptions.learningType = .nothing
        conversionOptions.shouldResetMemory = false
        conversionOptions.experimentalZenzaiPredictiveInput = false
        var dictionaryOptions = conversionOptions
        dictionaryOptions.zenzaiMode = .off
        let usesZenzai = conversionOptions.zenzaiMode != .off
        var dictionaryCandidates: [String: [Candidate]] = [:]
        var zenzaiCandidates: [String: [Candidate]] = [:]

        func convertedCandidates(for text: ComposingText, options: ConvertRequestOptions) -> [Candidate] {
            let results = self.surfaceConverter.requestCandidates(text, options: options)
            self.surfaceConverter.stopComposition()
            var seen: Set<String> = []
            return results.mainResults.filter {
                (english.isEmpty || Self.englishRuns(in: $0.text) == english)
                    && $0.data.map(\.ruby).joined().toHiragana() == text.convertTarget
                    && seen.insert($0.text).inserted
            }
        }

        var scoringOptions = dictionaryOptions
        scoringOptions.N_best = 1
        var dictionaryScores: [String: Float] = [:]
        var zenzaiReadingScores: [String: Float] = [:]

        func dictionaryScore(for reading: String) -> Float {
            if let score = dictionaryScores[reading] {
                return score
            }
            var text = ComposingText()
            text.insertAtCursorPosition(reading, inputStyle: .direct)
            let score = convertedCandidates(for: text, options: scoringOptions).first?.value ?? -.infinity
            dictionaryScores[reading] = score
            return score
        }

        func rankReadings(preview: Bool) throws -> (dictionary: [String], zenzai: [String]) {
            var upcoming: [(reading: String, score: Float)] = []
            for (reading, cost) in costs where usesZenzai || dictionaryScores[reading] == nil {
                try Task.checkCancellation()
                if let score = correctionScore(reading, cost: cost) {
                    if usesZenzai {
                        zenzaiReadingScores[reading] = max(zenzaiReadingScores[reading] ?? -.infinity, score)
                    }
                    if dictionaryScores[reading] == nil {
                        upcoming.append((reading, score))
                    }
                }
            }
            upcoming.sort {
                $0.score == $1.score ? $0.reading < $1.reading : $0.score > $1.score
            }

            // Zenzaiの変換順位は読みごとに返るため、読み間は打鍵訂正のスコア順で評価する。
            let zenzai = zenzaiReadingScores.sorted {
                $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
            }.prefix(preview ? 1 : 4).map(\.key)

            let originalScore = dictionaryScore(for: originalReading)
            for (reading, _) in upcoming.prefix(preview ? 12 : 40) {
                try Task.checkCancellation()
                _ = dictionaryScore(for: reading)
            }
            let dictionary = dictionaryScores
                .filter { $0.value > originalScore }
                .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                .map(\.key)
            return (dictionary, zenzai)
        }

        func rankedCorrections(
            for readings: [String],
            options: ConvertRequestOptions,
            cache: inout [String: [Candidate]],
            preview: Bool
        ) throws -> [TypoCorrection] {
            let readingLimit = preview ? 1 : 4
            let spellingLimit = presentation == .conversion ? 2 : 3
            var seenSurfaces: Set<String> = [previousDisplay]
            var corrections: [TypoCorrection] = []
            var spellingAlternatives = [[TypoCorrection]](repeating: [], count: spellingLimit)

            for reading in readings {
                try Task.checkCancellation()
                let candidates: [Candidate]
                if let cached = cache[reading] {
                    candidates = cached
                } else {
                    var corrected = ComposingText()
                    corrected.insertAtCursorPosition(reading, inputStyle: .direct)
                    candidates = convertedCandidates(for: corrected, options: options)
                    cache[reading] = candidates
                }
                guard let candidate = candidates.first, seenSurfaces.insert(candidate.text).inserted else { continue }
                corrections.append(.init(reading: reading, candidate: candidate))

                if !preview, presentation == .conversion || (presentation == .prediction && corrections.count == 1 && usesZenzai) {
                    let alternatives = candidates.lazy.filter { !seenSurfaces.contains($0.text) }.prefix(spellingLimit)
                    for (index, candidate) in alternatives.enumerated() {
                        spellingAlternatives[index].append(.init(reading: reading, candidate: candidate))
                    }
                }
                if corrections.count == readingLimit {
                    break
                }
            }
            corrections.append(contentsOf: spellingAlternatives.joined().filter { seenSurfaces.insert($0.candidate.text).inserted })
            return corrections
        }

        func makeCorrections(preview: Bool) throws -> [TypoCorrection] {
            let readings = try rankReadings(preview: preview)
            let dictionary = try rankedCorrections(
                for: readings.dictionary, options: dictionaryOptions, cache: &dictionaryCandidates, preview: preview
            )
            guard usesZenzai else {
                return dictionary
            }
            let zenzai = try rankedCorrections(
                for: readings.zenzai, options: conversionOptions, cache: &zenzaiCandidates, preview: preview
            )
            let limit = preview ? 1 : presentation == .mixedPrediction ? 4 : presentation == .conversion ? 12 : 7
            return Array(Self.fuseRankings(zenzai: zenzai, dictionary: dictionary).prefix(limit))
        }

        let keys = Self.keyStrokes(in: input, inputStyle: inputStyle)
        let physicalKeys = Dictionary(uniqueKeysWithValues: keys.map { ($0.index, layout.physicalKey(for: $0.raw)) })
        var deletionSeeds: [KeyRefinementSeed] = []
        for (index, raw) in keys {
            try Task.checkCancellation()
            let key = layout.physicalKey(for: raw)
            let previous = physicalKeys[index - 1]
            let next = physicalKeys[index + 1]
            let repeatedKey = key == previous || key == next
            let adjacentKey = layout.neighbors[key]?.contains { $0.key == previous || $0.key == next } ?? false
            guard repeatedKey || adjacentKey else { continue }
            var remaining = input.input
            remaining.remove(at: index)
            var corrected = ComposingText()
            corrected.insertAtCursorPosition(remaining)
            addReading(corrected.convertTarget.toHiragana(), cost: 0.5)
            deletionSeeds.append(.init(input: corrected, cost: 0.5, excludedIndex: nil))
        }
        for repair in detachedVoicingRepairs {
            addReading(repair.reading, cost: repair.cost)
        }
        var lastOccurrence: [Character: Int] = [:]
        var nextOccurrence: [Int: Int] = [:]
        for (index, key) in keys {
            if let previous = lastOccurrence.updateValue(index, forKey: key) {
                nextOccurrence[previous] = index
            }
        }
        let nearby = try Self.nearbyInputs(for: input, layout: layout, inputStyle: inputStyle, excluding: nil)
        for alternative in nearby {
            let reading = alternative.input.convertTarget.toHiragana()
            addReading(reading, cost: alternative.cost)
            if !detachedVoicingRepairs.isEmpty {
                for repair in Self.detachedVoicingRepairs(for: reading) {
                    addReading(repair.reading, cost: alternative.cost + repair.cost)
                }
                if let originalKey = physicalKeys[alternative.index],
                   let replacementKey = [alternative.input.input[alternative.index].piece].inputString(preferIntention: false).first,
                   layout.isKanaBracketSwap(from: originalKey, to: replacementKey),
                   !reading.contains(where: { Self.detachedVoicingMarks[$0] != nil }) {
                    try addKeyRefinements(to: alternative)
                }
            }
            if let next = nextOccurrence[alternative.index] {
                var pieces = alternative.input.input
                pieces[next].piece = pieces[alternative.index].piece
                addReading(Self.reading(for: pieces), cost: 2 * alternative.cost)
            }
        }
        for reading in Self.voicingAlternatives(for: originalReading) {
            addReading(reading, cost: 0.5)
        }
        if afterBackspace, presentation != .mixedPrediction { try addModelRepairs(to: input, cost: 0) }

        var previewCandidates: [TypoCorrection] = []
        if presentation != .mixedPrediction, detachedVoicingRepairs.isEmpty {
            var seenReadings: Set<String> = []
            let oneKeyCorrections = deletionSeeds + nearby.map(\.refinementSeed)
            let seeds = oneKeyCorrections.compactMap { seed -> (seed: KeyRefinementSeed, score: Float)? in
                let reading = seed.input.convertTarget.toHiragana()
                guard costs[reading] != nil, seenReadings.insert(reading).inserted,
                      let score = correctionScore(reading, cost: seed.cost) else { return nil }
                return (seed, score)
            }.sorted(by: { $0.score > $1.score }).prefix(4).map(\.seed)
            let refinements = try Self.keyRefinementCosts(from: seeds, layout: layout, inputStyle: inputStyle)
            let unscored = refinements.keys.filter { costs[$0] == nil && isCorrectionReading($0) }.sorted()
            if !unscored.isEmpty {
                // 採点を分担しながら、一打訂正の最上位を先に表示する。
                let midpoint = (unscored.count + 1) / 2
                let initialScoring = scoring
                async let parallel = self.refinementWorker.scores(for: unscored.suffix(from: midpoint), using: initialScoring)

                previewCandidates = try makeCorrections(preview: true)
                if !previewCandidates.isEmpty { await onCandidates(previewCandidates) }
                try Task.checkCancellation()

                for reading in unscored.prefix(midpoint) {
                    try Task.checkCancellation()
                    _ = readingScore(reading)
                }
                parallelScores = try await parallel
                try Task.checkCancellation()
            }
            for (reading, cost) in refinements {
                addReading(reading, cost: cost)
            }
        }
        let initial = try makeCorrections(preview: false)
        guard presentation != .mixedPrediction else {
            return initial
        }
        if !initial.isEmpty, initial.map(\.candidate) != previewCandidates.map(\.candidate) { await onCandidates(initial) }
        try Task.checkCancellation()
        costs.removeAll(keepingCapacity: true)

        if !afterBackspace { try addModelRepairs(to: input, cost: 0) }
        var shifts: [(input: ComposingText, score: Float)] = []
        if keys.count > 1 {
            for shift in layout.shifts {
                try Task.checkCancellation()
                let replacements = keys.compactMap { index, raw -> (Int, InputPiece)? in
                    let key = layout.physicalKey(for: raw)
                    guard let target = shift[key] else {
                        return nil
                    }
                    return (index, Self.replacementKey(layout.character(for: target, matchingShiftOf: raw)))
                }
                guard replacements.count == keys.count else { continue }
                var pieces = input.input
                for (index, piece) in replacements {
                    pieces[index].piece = piece
                }
                var shifted = ComposingText()
                shifted.insertAtCursorPosition(pieces)
                let reading = shifted.convertTarget.toHiragana()
                addReading(reading, cost: 1)
                if let score = readingScore(reading) { shifts.append((shifted, score)) }
            }
        }

        // 全体のずれを戻した入力から、個別のキーのずれも探索する。
        for shift in shifts.sorted(by: { $0.score > $1.score }).prefix(2) {
            try addModelRepairs(to: shift.input, cost: 1)
            var refinements: [(alternative: KeyAlternative, score: Float)] = []
            for alternative in try Self.nearbyInputs(for: shift.input, layout: layout, inputStyle: inputStyle, excluding: nil) {
                try Task.checkCancellation()
                let reading = alternative.input.convertTarget.toHiragana()
                let cost = 1 + alternative.cost
                addReading(reading, cost: cost)
                if let score = correctionScore(reading, cost: cost) {
                    refinements.append((.init(input: alternative.input, cost: cost, index: alternative.index), score))
                }
            }
            for (refinement, _) in refinements.sorted(by: { $0.score > $1.score }).prefix(2) {
                try addKeyRefinements(to: refinement)
                try addModelRepairs(to: refinement.input, cost: refinement.cost)
            }
        }
        return try makeCorrections(preview: false)
    }

    private static func isEnglishLetter(_ character: Character) -> Bool {
        character.isASCII && character.isLetter
    }

    private static func englishRuns(in text: String) -> [Substring] {
        text.split { !self.isEnglishLetter($0) }
    }

    private static func fuseRankings(zenzai: [TypoCorrection], dictionary: [TypoCorrection]) -> [TypoCorrection] {
        let rankOffset = 1
        struct RankedCorrection {
            let correction: TypoCorrection
            let score: Double
            let dictionaryRank: Int
        }
        var scores: [String: RankedCorrection] = [:]
        for (index, correction) in dictionary.enumerated() {
            let rank = index + 1
            scores[correction.candidate.text] = .init(
                correction: correction, score: 1 / Double(rankOffset + rank), dictionaryRank: rank
            )
        }
        for (index, correction) in zenzai.enumerated() {
            let rank = index + 1
            let previous = scores[correction.candidate.text]
            let score = 1 / Double(rankOffset + rank) + (previous?.score ?? 0)
            scores[correction.candidate.text] = .init(
                correction: correction, score: score, dictionaryRank: previous?.dictionaryRank ?? .max
            )
        }
        return scores.values.sorted {
            $0.score == $1.score ? $0.dictionaryRank < $1.dictionaryRank : $0.score > $1.score
        }.map(\.correction)
    }

    private static let detachedVoicingMarks: [Character: String] = ["゛": "\u{3099}", "゜": "\u{309A}"]

    private static func detachedVoicingRepairs(for reading: String) -> [(reading: String, cost: Float)] {
        var cleaned: [Character] = []
        var marksAfter: [Int: Set<String>] = [:]
        for character in reading {
            if let mark = Self.detachedVoicingMarks[character] {
                if let index = cleaned.indices.last {
                    marksAfter[index, default: []].insert(mark)
                }
            } else {
                cleaned.append(character)
            }
        }
        guard cleaned.count < reading.count else {
            return []
        }

        let removalCost = 0.5 * Float(reading.count - cleaned.count)
        var repairs = [(String(cleaned), removalCost)]
        for (index, marks) in marksAfter {
            for mark in marks {
                let combined = (String(cleaned[index]) + mark).precomposedStringWithCanonicalMapping
                guard combined.unicodeScalars.count == 1, let kana = combined.first else { continue }
                var repaired = cleaned
                repaired[index] = kana
                repairs.append((String(repaired), removalCost - 0.5))
            }
        }
        return repairs
    }

    private static func voicingAlternatives(for reading: String) -> [String] {
        let dakuten = "\u{3099}"
        let handakuten = "\u{309A}"
        return reading.indices.flatMap { index -> [String] in
            let original = String(reading[index])
            let base = original.decomposedStringWithCanonicalMapping
                .replacingOccurrences(of: dakuten, with: "")
                .replacingOccurrences(of: handakuten, with: "")
            guard base.unicodeScalars.count == 1 else {
                return []
            }
            return ["", dakuten, handakuten].compactMap { mark in
                let replacement = (base + mark).precomposedStringWithCanonicalMapping
                guard replacement != original, replacement.unicodeScalars.count == 1 else {
                    return nil
                }
                var corrected = reading
                corrected.replaceSubrange(index...index, with: replacement)
                return corrected
            }
        }
    }

    private static func keyStrokes(in input: ComposingText, inputStyle: InputStyle) -> [(index: Int, raw: Character)] {
        input.input.enumerated().compactMap { index, element in
            guard element.inputStyle == inputStyle,
                  let raw = [element.piece].inputString(preferIntention: false).first else { return nil }
            return (index, raw)
        }
    }

    private struct ReadingScoring: Sendable {
        let languageModel: ExperimentalTypoCorrectionConfig.LanguageModel
        let options: ConvertRequestOptions
        let leftSideContext: String
        let english: [Substring]
        var segmentScores: [String: [Substring: Float]] = [:]

        mutating func score(_ reading: String, using converter: KanaKanjiConverter) -> Float? {
            guard !english.isEmpty else {
                return segmentScore(reading[...], context: leftSideContext, using: converter)
            }
            guard TypoCorrectionPredictionGenerator.englishRuns(in: reading) == english else {
                return nil
            }
            let japanese = reading.split(whereSeparator: TypoCorrectionPredictionGenerator.isEnglishLetter)
            guard !japanese.isEmpty else {
                return nil
            }
            let startsWithEnglish = reading.first.map(TypoCorrectionPredictionGenerator.isEnglishLetter) ?? false
            var total: Float = 0
            for (index, segment) in japanese.enumerated() {
                let context = index == 0 && !startsWithEnglish ? leftSideContext : ""
                guard let score = segmentScore(segment, context: context, using: converter) else {
                    return nil
                }
                total += score
            }
            return total
        }

        private mutating func segmentScore(_ reading: Substring, context: String, using converter: KanaKanjiConverter) -> Float? {
            if let cached = segmentScores[context]?[reading] {
                return cached
            }
            var text = ComposingText()
            text.insertAtCursorPosition(String(reading), inputStyle: .direct)
            let scores = converter.experimentalRequestTypoCorrection(
                leftSideContext: context,
                composingText: text,
                options: options,
                inputStyle: .direct,
                config: .init(languageModel: languageModel, nBest: 1, maxSteps: 0)
            )
            guard let score = scores.first?.lmScore else {
                return nil
            }
            segmentScores[context, default: [:]][reading] = score
            return score
        }
    }

    private actor RefinementWorker {
        private lazy var converter = KanaKanjiConverter.withDefaultDictionary()

        func scores(for readings: ArraySlice<String>, using source: ReadingScoring) throws -> [String: Float] {
            var scoring = source
            var scores: [String: Float] = [:]
            for reading in readings {
                try Task.checkCancellation()
                scores[reading] = scoring.score(reading, using: self.converter)
            }
            return scores
        }
    }

    private struct KeyAlternative {
        let input: ComposingText
        let cost: Float
        let index: Int

        var refinementSeed: KeyRefinementSeed {
            .init(input: self.input, cost: self.cost, excludedIndex: self.index)
        }
    }

    private struct KeyRefinementSeed {
        let input: ComposingText
        let cost: Float
        let excludedIndex: Int?
    }

    private static func keyRefinementCosts(
        from seeds: some Sequence<KeyRefinementSeed>, layout: TypoKeyboardLayout.Layout, inputStyle: InputStyle
    ) throws -> [String: Float] {
        var costs: [String: Float] = [:]
        for seed in seeds {
            let refinements = try Self.nearbyInputs(for: seed.input, layout: layout, inputStyle: inputStyle, excluding: seed.excludedIndex)
            for refinement in refinements {
                let reading = refinement.input.convertTarget.toHiragana()
                let cost = seed.cost + refinement.cost
                costs[reading] = min(costs[reading] ?? cost, cost)
            }
        }
        return costs
    }

    private static func nearbyInputs(
        for input: ComposingText,
        layout: TypoKeyboardLayout.Layout,
        inputStyle: InputStyle,
        excluding excludedIndex: Int?
    ) throws -> [KeyAlternative] {
        var alternatives: [KeyAlternative] = []
        let originalReading = input.convertTarget.toHiragana()
        func replacingKey(at index: Int, with key: InputPiece) -> ComposingText {
            var pieces = input.input
            pieces[index].piece = key
            var corrected = ComposingText()
            corrected.insertAtCursorPosition(pieces)
            return corrected
        }
        for (index, raw) in Self.keyStrokes(in: input, inputStyle: inputStyle) where index != excludedIndex {
            try Task.checkCancellation()
            let key = layout.physicalKey(for: raw)
            guard let adjacent = layout.neighbors[key] else { continue }
            for neighbor in adjacent {
                let replacement = layout.character(for: neighbor.key, matchingShiftOf: raw)
                let corrected = replacingKey(at: index, with: Self.replacementKey(replacement))
                alternatives.append(.init(input: corrected, cost: 0.5 * neighbor.distance, index: index))
            }
            if let shifted = layout.shiftedKeys[raw] {
                let corrected = replacingKey(at: index, with: Self.replacementKey(shifted))
                if Self.isMissingShiftCorrection(from: originalReading, to: corrected.convertTarget.toHiragana()) {
                    alternatives.append(.init(input: corrected, cost: 0.5, index: index))
                }
            }
        }
        return alternatives
    }

    private static let smallKana = Dictionary(uniqueKeysWithValues: zip("あいうえおつやゆよわかけ", "ぁぃぅぇぉっゃゅょゎゕゖ"))

    private struct CharacterChange {
        let position: Int
        let original: Character
        let replacement: Character
    }

    private static func singleCharacterChange(
        from original: String, to corrected: String
    ) -> CharacterChange? {
        guard original.count == corrected.count else {
            return nil
        }
        let changes = zip(original, corrected).enumerated().filter { $0.element.0 != $0.element.1 }
        guard changes.count == 1, let change = changes.first else {
            return nil
        }
        return .init(position: change.offset, original: change.element.0, replacement: change.element.1)
    }

    private static func isMissingShiftCorrection(from original: String, to corrected: String) -> Bool {
        guard let change = Self.singleCharacterChange(from: original, to: corrected) else {
            return false
        }
        return self.smallKana[change.original] == change.replacement || change.replacement == "ー"
    }

    private static func replacementKey(_ key: Character) -> InputPiece {
        key.isNumber ? .character(key) : .key(intention: KeyMap.h2zMap(key), input: key, modifiers: [])
    }

    private static func reading(for input: [ComposingText.InputElement]) -> String {
        var corrected = ComposingText()
        corrected.insertAtCursorPosition(input)
        return corrected.convertTarget.toHiragana()
    }

    private static func replayedReading(
        _ correctedKeys: String,
        replacing originalKeys: [Character],
        in input: ComposingText,
        inputStyle: InputStyle
    ) -> String {
        var elements = input.input
        for change in Array(correctedKeys).difference(from: originalKeys) {
            switch change {
            case .remove(let offset, _, _):
                elements.remove(at: offset)
            case .insert(let offset, let key, _):
                elements.insert(.init(character: key, inputStyle: inputStyle), at: offset)
            }
        }
        return Self.reading(for: elements)
    }
}
