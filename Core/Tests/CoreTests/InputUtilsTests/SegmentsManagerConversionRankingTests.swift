#if os(macOS)
import Core
import Foundation
import KanaKanjiConverterModuleWithDefaultDictionary
import Testing

private final class ConversionRankingContext: SegmentManagerDelegate {
    func getLeftSideContext(maxCount: Int) -> String? { "めて" }
    func getRightSideContext(maxCount: Int) -> String? { nil }
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["AZOOKEY_TEST_ZENZAI_RESOURCES"] != nil), .timeLimit(.minutes(1)))
func spaceShowsDictionaryAlternativesWithZenzaiEnabled() throws {
    let resources = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AZOOKEY_TEST_ZENZAI_RESOURCES"]))
    try #require(FileManager.default.isReadableFile(atPath: resources.appendingPathComponent("ggml-model-Q5_K_M.gguf").path))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let manager = SegmentsManager(
        kanaKanjiConverter: .withDefaultDictionary(),
        applicationDirectoryURL: directory,
        containerURL: nil,
        context: .init(useZenzai: true, resourcesDirectoryURL: resources)
    )
    let delegate = ConversionRankingContext()
    manager.delegate = delegate
    defer {
        manager.stopComposition()
        withExtendedLifetime(delegate) {}
    }
    manager.insertAtCursorPosition("okuimi", inputStyle: .roman2kana)
    #expect(manager.convertTarget == "おくいみ")
    manager.enterCandidateSelection(inputStyle: .roman2kana)

    guard case let .selecting(candidates, _) = manager.getCurrentCandidateWindow(inputState: .selecting) else {
        Issue.record("Spaceで変換候補が表示されません。")
        return
    }
    let row = try #require(candidates.prefix(9).firstIndex(where: { $0.text == "置く意味" }))
    #expect(manager.makeCandidatePresentations(candidates)[row].displayContext.annotationText == nil)
    manager.requestSelectingRow(row)
    #expect(manager.commitMarkedText(inputState: .selecting) == "置く意味")
}
#endif
