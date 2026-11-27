#if os(macOS)
@testable import Core
import EfficientNGram
import Foundation
import KanaKanjiConverterModuleWithDefaultDictionary
import Testing

@MainActor
@Test(.timeLimit(.minutes(1)))
func spaceOffersAdjacentKeyCorrectionWhenLiteralKanaLeadsDictionaryConversion() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let models = DebugTypoCorrectionWeights.modelDirectoryURL(azooKeyApplicationSupportDirectoryURL: directory)
    try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    // 「ふくすう」の読みのスコアだけでは「あくすう」を上回らないモデルを作る。
    let corpus = [
        (reading: "アクスウ", count: 8),
        (reading: "フクスウ", count: 4),
        (reading: "アクウ", count: 12),
        (reading: "アンスウ", count: 16),
        (reading: "アクスイ", count: 12),
        (reading: "アクス", count: 16)
    ].flatMap { Array(repeating: "\u{EE00}" + $0.reading, count: $0.count) }
    trainNGram(lines: corpus, n: 5, baseFilePattern: "lm", outputDir: models.path, resumeFilePattern: nil)

    let tableURL = directory.appendingPathComponent("input.tsv")
    try "2\tふ\n3\tあ\n4\tう\nh\tく\nr\tす\n".write(to: tableURL, atomically: true, encoding: .utf8)
    let tableName = "typing-correction-\(UUID())"
    InputStyleManager.registerInputStyle(table: try InputStyleManager.loadTable(from: tableURL), for: tableName)
    let style = InputStyle.mapped(id: .tableName(tableName))
    let enabled = Config.DebugTypoCorrection().value
    defer { Config.DebugTypoCorrection().value = enabled }
    Config.DebugTypoCorrection().value = true

    let manager = SegmentsManager(
        kanaKanjiConverter: .withDefaultDictionary(),
        applicationDirectoryURL: directory.appendingPathComponent("memory", isDirectory: true),
        containerURL: nil,
        context: .init(useZenzai: false)
    )
    defer { manager.stopComposition() }
    manager.insertAtCursorPosition("3hr4", inputStyle: style)
    #expect(manager.convertTarget == "あくすう")
    manager.enterCandidateSelection(inputStyle: style)

    let deadline = ContinuousClock.now + .seconds(15)
    while ContinuousClock.now < deadline {
        if case let .selecting(candidates, _) = manager.getCurrentCandidateWindow(inputState: .selecting),
           let index = candidates.firstIndex(where: { $0.text == "複数" }) {
            #expect(manager.makeCandidatePresentations(candidates)[index].displayContext.annotationText == "訂正")
            manager.requestSelectingRow(index)
            #expect(manager.commitMarkedText(inputState: .selecting) == "複数")
            return
        }
        try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("Spaceで開く変換候補一覧に「複数」がありません。")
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
        options: options, afterBackspace: false, presentation: .prediction, onInitialCandidates: { _ in }
    )
    #expect(corrections.prefix(4).map(\.candidate.text).contains("延期で"))
}
#endif
