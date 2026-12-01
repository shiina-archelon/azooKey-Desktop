enum ReciprocalRankFusion {
    private struct Ranked<Element> {
        let element: Element
        let score: Double
        let dictionaryRank: Int
        let zenzaiRank: Int
    }

    static func rank<Element>(
        zenzai: [Element],
        dictionary: [Element],
        preferZenzaiOnTie: Bool,
        displayText: (Element) -> String
    ) -> [Element] {
        let offset = 1
        var ranked: [String: Ranked<Element>] = [:]
        for (index, element) in dictionary.enumerated() {
            let text = displayText(element)
            guard ranked[text] == nil else { continue }
            let rank = index + 1
            ranked[text] = .init(element: element, score: 1 / Double(offset + rank), dictionaryRank: rank, zenzaiRank: .max)
        }
        for (index, element) in zenzai.enumerated() {
            let text = displayText(element)
            let previous = ranked[text]
            guard (previous?.zenzaiRank ?? .max) == .max else { continue }
            let rank = index + 1
            let score = 1 / Double(offset + rank) + (previous?.score ?? 0)
            ranked[text] = .init(element: element, score: score, dictionaryRank: previous?.dictionaryRank ?? .max, zenzaiRank: rank)
        }
        return ranked.values.sorted {
            if $0.score != $1.score {
                return $0.score > $1.score
            }
            return preferZenzaiOnTie ? $0.zenzaiRank < $1.zenzaiRank : $0.dictionaryRank < $1.dictionaryRank
        }.map(\.element)
    }
}
