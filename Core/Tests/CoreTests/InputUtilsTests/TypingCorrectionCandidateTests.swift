#if os(macOS)
@testable import Core
import EfficientNGram
import Foundation
import KanaKanjiConverterModuleWithDefaultDictionary
import Testing

private struct SpaceTypingCorrectionCase: Sendable {
    let table: String
    let keys: String
    let reading: String
    let corrections: [String]
    let expectsPreview: Bool
    let corpus: [(reading: String, count: Int)]

    static let adjacentKey = Self(
        table: "2\tふ\n3\tあ\n4\tう\nh\tく\nr\tす\n",
        keys: "3hr4",
        reading: "あくすう",
        corrections: ["複数"],
        expectsPreview: false,
        corpus: [("アクスウ", 8), ("フクスウ", 4), ("アクウ", 12), ("アンスウ", 16), ("アクスイ", 12), ("アクス", 16)]
    )

    static let detachedVoicingMark = Self(
        table: "5\tえ\n6\tお\ny\tん\ng\tき\nw\tて\nr\tす\nt\tか\n「\t゛\n」\t゜\nて「\tで\n",
        keys: "6ygw」",
        reading: "おんきて゜",
        corrections: ["延期で"],
        expectsPreview: false,
        corpus: [("オンステ", 64), ("オキキデ", 32), ("カンキデ", 24), ("エンキデ", 12), ("オンキデ", 4), ("オンキテ゜", 2)]
    )

    static let leadingVoicingMark = Self(
        table: "p\tせ\n’\tけ\nZ\tっ\nw\tて\ne\tい\nq\tた\ns\tと\n「\t゛\n」\t゜\nて「\tで\nた「\tだ\nと「\tど\n",
        keys: "「Zwew「",
        reading: "゛っていで",
        corrections: ["設定で", "決定で"],
        expectsPreview: false,
        corpus: [("ッテイイ", 64), ("ッテイテ", 48), ("ッテイド", 40), ("ッテイダ", 32), ("ケッテイデ", 18), ("セッテイデ", 12), ("゛ッテイデ", 2)]
    )

    static let twoAdjacentKeys = Self(
        table: "b\tこ\nn\tみ\nv\tひ\n4\tう\n5\tえ\n-\tほ\n「\t゛\nこ「\tご\n」\t゜\n",
        keys: "b「nv5-",
        reading: "ごみひえほ",
        corrections: ["ごみ候補"],
        expectsPreview: true,
        corpus: [("ゴミコウホ", 64), ("ゴミコエホ", 24), ("ゴミヒウホ", 8), ("ゴミヒエホ", 4)]
    )

    static let extraKeyAndAdjacentKey = Self(
        table: "f\tは\nd\tし\nr\tす\nx\tさ\nc\tそ\n4\tう\nt\tか\n「\t゛\n」\t゜\nす「\tず\n",
        keys: "fdr「x4t",
        reading: "はしずさうか",
        corrections: ["外そうか"],
        expectsPreview: true,
        corpus: [("ハズソウカ", 64), ("ハズサウカ", 24), ("ハシズソウカ", 8), ("ハシズサウカ", 4)]
    )
}

@MainActor
private final class SpaceCorrectionUpdates: SegmentManagerDelegate {
    private weak var manager: SegmentsManager?
    private let expected: [String]
    private(set) var sawPreview = false

    init(manager: SegmentsManager, expected: [String]) {
        self.manager = manager
        self.expected = expected
    }

    nonisolated func getLeftSideContext(maxCount: Int) -> String? { nil }
    nonisolated func getRightSideContext(maxCount: Int) -> String? { nil }

    func candidatesDidChange() {
        guard let manager, case let .selecting(candidates, _) = manager.getCurrentCandidateWindow(inputState: .selecting) else {
            return
        }
        let corrections = manager.makeCandidatePresentations(candidates).prefix(9)
            .filter { $0.displayContext.annotationText == "訂正" }
        if !corrections.isEmpty, corrections.allSatisfy({ !expected.contains($0.candidate.text) }) {
            sawPreview = true
        }
    }
}

@MainActor
@Test(.serialized, .timeLimit(.minutes(1)), arguments: [
    SpaceTypingCorrectionCase.adjacentKey, .detachedVoicingMark, .leadingVoicingMark, .twoAdjacentKeys, .extraKeyAndAdjacentKey
])
private func spaceShowsTypingCorrectionOnTheFirstPage(fixture: SpaceTypingCorrectionCase) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let models = DebugTypoCorrectionWeights.modelDirectoryURL(azooKeyApplicationSupportDirectoryURL: directory)
    try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let corpus = fixture.corpus.flatMap { Array(repeating: "\u{EE00}" + $0.reading, count: $0.count) }
    trainNGram(lines: corpus, n: 5, baseFilePattern: "lm", outputDir: models.path, resumeFilePattern: nil)

    let tableURL = directory.appendingPathComponent("input.tsv")
    try fixture.table.write(to: tableURL, atomically: true, encoding: .utf8)
    let tableName = "typing-correction-\(UUID())"
    InputStyleManager.registerInputStyle(table: try InputStyleManager.loadTable(from: tableURL), for: tableName)
    let style = InputStyle.mapped(id: .tableName(tableName))
    let defaults = Config.userDefaults
    let domain = UserDefaults.argumentDomain
    let saved = defaults.volatileDomain(forName: domain)
    defer { defaults.setVolatileDomain(saved, forName: domain) }
    var settings = saved
    settings[Config.DebugTypoCorrection.key] = true
    settings[Config.KeyboardLayout.key] = try JSONEncoder().encode(Config.KeyboardLayout.Value.qwerty)
    defaults.setVolatileDomain(settings, forName: domain)

    let manager = SegmentsManager(
        kanaKanjiConverter: .withDefaultDictionary(),
        applicationDirectoryURL: directory.appendingPathComponent("memory", isDirectory: true),
        containerURL: nil,
        context: .init(useZenzai: false)
    )
    let updates = SpaceCorrectionUpdates(manager: manager, expected: fixture.corrections)
    manager.delegate = updates
    defer { manager.stopComposition() }
    manager.insertAtCursorPosition(fixture.keys, inputStyle: style)
    #expect(manager.convertTarget == fixture.reading)
    manager.enterCandidateSelection(inputStyle: style)

    let deadline = ContinuousClock.now + .seconds(15)
    while ContinuousClock.now < deadline {
        if case let .selecting(candidates, _) = manager.getCurrentCandidateWindow(inputState: .selecting) {
            let rows = manager.makeCandidatePresentations(candidates)
            let indices = rows.prefix(9).indices.filter { index in
                rows[index].displayContext.annotationText == "訂正" && fixture.corrections.contains(rows[index].candidate.text)
            }
            if indices.count == fixture.corrections.count {
                #expect(indices.map { rows[$0].candidate.text } == fixture.corrections)
                if fixture.expectsPreview {
                    #expect(updates.sawPreview)
                }
                manager.requestSelectingRow(try #require(indices.first))
                #expect(manager.commitMarkedText(inputState: .selecting) == fixture.corrections[0])
                return
            }
        }
        try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Spaceで開く変換候補一覧の最初の9件にすべての訂正候補がありません（\(fixture.corrections)）。")
}

@Test(.serialized, .timeLimit(.minutes(1)), arguments: [("6ygw「」", "おんきで゜"), ("6ygw」", "おんきて゜")])
func predictionCombinesAdjacentKeyCorrectionWithVoicingMarkRepair(keys: String, originalReading: String) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let models = DebugTypoCorrectionWeights.modelDirectoryURL(azooKeyApplicationSupportDirectoryURL: directory)
    try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let corpus = [("エンキデ", 24), ("オンキデ", 8), (originalReading.toKatakana(), 3)].flatMap { reading, count in
        Array(repeating: "\u{EE00}" + reading, count: count)
    }
    trainNGram(lines: corpus, n: 5, baseFilePattern: "lm", outputDir: models.path, resumeFilePattern: nil)

    let tableURL = directory.appendingPathComponent("input.tsv")
    try "5\tえ\n6\tお\ny\tん\ng\tき\nw\tて\n「\t゛\n」\t゜\nて「\tで\n"
        .write(to: tableURL, atomically: true, encoding: .utf8)
    let tableName = "typing-correction-voicing-\(UUID())"
    InputStyleManager.registerInputStyle(table: try InputStyleManager.loadTable(from: tableURL), for: tableName)
    let style = InputStyle.mapped(id: .tableName(tableName))
    var input = ComposingText()
    input.insertAtCursorPosition(keys, inputStyle: style)
    #expect(input.convertTarget == originalReading)

    let options = ConvertRequestOptions(
        requireJapanesePrediction: .disabled, requireEnglishPrediction: .disabled, keyboardLanguage: .ja_JP,
        learningType: .nothing, memoryDirectoryURL: directory, sharedContainerURL: directory,
        textReplacer: .withDefaultEmojiDictionary(), specialCandidateProviders: KanaKanjiConverter.defaultSpecialCandidateProviders,
        metadata: nil
    )
    let corrections = try await TypoCorrectionPredictionGenerator().corrections(
        for: input, inputStyle: style, keyboardLayout: .qwerty,
        previousDisplay: originalReading, leftSideContext: "", modelDirectory: models,
        options: options, afterBackspace: false, presentation: .prediction, onCandidates: { _ in }
    )
    #expect(corrections.prefix(4).map(\.candidate.text).contains("延期で"))
}

@MainActor
@Test(.timeLimit(.minutes(1)))
func predictionKeepsTheBestConvertedCorrectionWhenTheSearchWidens() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let models = DebugTypoCorrectionWeights.modelDirectoryURL(azooKeyApplicationSupportDirectoryURL: directory)
    try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let corpus = [
        ("ワゾンニナッタノハ", 100), ("ワゾクニナッテノハ", 80), ("セゾンニナッタノハ", 60), ("ホゾンニナッタノハ", 18),
        ("ワゾンニナッテノハ", 10), ("セゾンニナッテノハ", 7), ("ホゾンニナッテノハ", 3)
    ].flatMap { reading, count in Array(repeating: "\u{EE00}" + reading, count: count) }
    trainNGram(lines: corpus, n: 5, baseFilePattern: "lm", outputDir: models.path, resumeFilePattern: nil)

    let tableURL = directory.appendingPathComponent("input.tsv")
    try ("-\tほ\n0\tわ\np\tせ\nc\tそ\ny\tん\nh\tく\ni\tに\nu\tな\nZ\tっ\nw\tて\nq\tた\nk\tの\nf\tは\n"
         + "「\t゛\n」\t゜\nそ「\tぞ\n").write(to: tableURL, atomically: true, encoding: .utf8)
    let name = "typing-correction-ranking-\(UUID())"
    InputStyleManager.registerInputStyle(table: try InputStyleManager.loadTable(from: tableURL), for: name)
    let style = InputStyle.mapped(id: .tableName(name))
    var input = ComposingText()
    input.insertAtCursorPosition("-c「yiuZwkf", inputStyle: style)
    #expect(input.convertTarget == "ほぞんになってのは")

    let options = ConvertRequestOptions(
        requireJapanesePrediction: .disabled, requireEnglishPrediction: .disabled, keyboardLanguage: .ja_JP,
        learningType: .nothing, memoryDirectoryURL: directory, sharedContainerURL: directory,
        textReplacer: .withDefaultEmojiDictionary(), specialCandidateProviders: KanaKanjiConverter.defaultSpecialCandidateProviders,
        metadata: nil
    )
    var published: [[String]] = []
    let final = try await TypoCorrectionPredictionGenerator().corrections(
        for: input, inputStyle: style, keyboardLayout: .qwerty,
        previousDisplay: "保存になってのは", leftSideContext: "", modelDirectory: models,
        options: options, afterBackspace: false, presentation: .prediction
    ) { corrections in
        published.append(corrections.map(\.candidate.text))
    }
    #expect(published.count >= 2)
    let intended = "保存になったのは"
    #expect(published.allSatisfy { $0.first == intended })
    #expect(final.first?.candidate.text == intended)
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["AZOOKEY_TEST_ZENZAI_RESOURCES"] != nil), .timeLimit(.minutes(1)))
func zenzaiCanSuggestACorrectionBelowTheDictionaryCutoff() async throws {
    let resources = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AZOOKEY_TEST_ZENZAI_RESOURCES"]))
    try #require(FileManager.default.isReadableFile(atPath: resources.appendingPathComponent("ggml-model-Q5_K_M.gguf").path))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let models = DebugTypoCorrectionWeights.modelDirectoryURL(azooKeyApplicationSupportDirectoryURL: directory)
    try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let corpus = Array(repeating: "\u{EE00}クラムシェル", count: 32) + ["\u{EE00}コラムシェル"]
    trainNGram(lines: corpus, n: 5, baseFilePattern: "lm", outputDir: models.path, resumeFilePattern: nil)
    let tableURL = directory.appendingPathComponent("input.tsv")
    try "b\tこ\nh\tく\no\tら\n¥\tむ\nd\tし\n%\tぇ\n.\tる\n".write(to: tableURL, atomically: true, encoding: .utf8)
    let tableName = "typing-correction-zenzai-\(UUID())"
    InputStyleManager.registerInputStyle(table: try InputStyleManager.loadTable(from: tableURL), for: tableName)
    let style = InputStyle.mapped(id: .tableName(tableName))
    let defaults = Config.userDefaults
    let domain = UserDefaults.argumentDomain
    let saved = defaults.volatileDomain(forName: domain)
    defer { defaults.setVolatileDomain(saved, forName: domain) }
    var settings = saved
    settings[Config.DebugTypoCorrection.key] = true
    settings[Config.DebugPredictiveTyping.key] = true
    settings[Config.LiveConversion.key] = true
    settings[Config.MixedLanguageCandidates.key] = false
    settings[Config.KeyboardLayout.key] = try JSONEncoder().encode(Config.KeyboardLayout.Value.qwerty)
    defaults.setVolatileDomain(settings, forName: domain)

    let manager = SegmentsManager(
        kanaKanjiConverter: .withDefaultDictionary(),
        applicationDirectoryURL: directory.appendingPathComponent("memory", isDirectory: true),
        containerURL: nil,
        context: .init(useZenzai: true, resourcesDirectoryURL: resources)
    )
    defer { manager.stopComposition() }
    manager.insertAtCursorPosition("bo¥d%.", inputStyle: style)
    #expect(manager.convertTarget == "こらむしぇる")

    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
        if manager.requestPreferredPredictionCandidates().prefix(9).contains(where: {
            $0.isTypoCorrection && $0.displayText == "クラムシェル"
        }) {
            return
        }
        try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Zenzai が変換できる表記が予測候補の最初の9件にありません。")
}
#endif
