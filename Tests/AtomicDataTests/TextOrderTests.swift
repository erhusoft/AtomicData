// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest
@testable import AtomicData

@Model
private final class Word {
    var text: String = ""
    var tag: String? = nil

    init(_ text: String, tag: String? = nil) {
        self.text = text
        self.tag = tag
    }
}

final class TextOrderTests: XCTestCase {
    private var keepAlive: [ModelContainer] = []

    private let samples = [
        "Zoe", "zoe", "Álvaro", "alvaro", "Éric", "eric", "e\u{301}clair", "ñandú", "nube",
        "Tarea 10", "Tarea 2", "10", "2", "b", "B", "résumé", "resume", "日本", "ábaco",
    ]

    private func readerContext(_ words: [Word]) throws -> ModelContext {
        let container = try ModelContainer(for: Word.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        words.forEach { writer.insert($0) }
        try writer.save()
        keepAlive.append(container)
        let reader = ModelContext(container)
        reader.autosaveEnabled = false
        return reader
    }

    func testSQLiteTextOrderMatchesSwiftOrderIncludingUnicode() throws {
        let words = samples.map { Word($0) }
        let reader = try readerContext(words)
        for order in [SortOrder.forward, .reverse] {
            let descriptors = [SortDescriptor(\Word.text, order: order)]
            let fromStore = try reader.fetch(FetchDescriptor<Word>(sortBy: descriptors)).map(\.text)
            let inSwift = words.sorted { descriptors.inOrder($0, $1) }.map(\.text)
            XCTAssertEqual(fromStore, inSwift, "text order should not depend on where the sort runs (\(order))")
        }
    }

    func testOptionalTextOrderMatchesSwiftOrder() throws {
        let tags: [String?] = ["b", nil, "A", "á", nil, "a", "10", "2"]
        let words = tags.map { Word("w", tag: $0) }
        let reader = try readerContext(words)
        let descriptors = [SortDescriptor(\Word.tag)]
        let fromStore = try reader.fetch(FetchDescriptor<Word>(sortBy: descriptors)).map(\.tag)
        let inSwift = words.sorted { descriptors.inOrder($0, $1) }.map(\.tag)
        XCTAssertEqual(fromStore, inSwift, "optional text should sort the same in SQLite and in Swift")
    }
}

final class UnicodeEqualityTests: XCTestCase {
    private var keepAlive: [ModelContainer] = []

    func testEqualityAndContainsMatchCanonicallyEquivalentText() throws {
        let container = try ModelContainer(for: Word.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        writer.insert(Word("caf\u{E9}", tag: "x"))
        writer.insert(Word("cafe\u{301} au lait", tag: nil))
        writer.insert(Word("cafe"))
        try writer.save()
        keepAlive.append(container)
        let reader = ModelContext(container)
        reader.autosaveEnabled = false

        let decomposed = "cafe\u{301}"
        let precomposed = "caf\u{E9}"
        let eq1 = try reader.fetch(FetchDescriptor<Word>(predicate: #Predicate { $0.text == decomposed }))
        XCTAssertEqual(eq1.map(\.text.count), [4], "== should match the precomposed form like Swift does")
        let eq2 = try reader.fetch(FetchDescriptor<Word>(predicate: #Predicate { $0.text == precomposed }))
        XCTAssertEqual(eq2.count, 1)
        let has = try reader.fetch(FetchDescriptor<Word>(predicate: #Predicate { $0.text.contains(precomposed) }))
        XCTAssertEqual(has.count, 2, "contains should see both the precomposed and decomposed rows")
        let tagged = try reader.fetch(FetchDescriptor<Word>(predicate: #Predicate { $0.tag == "x" }))
        XCTAssertEqual(tagged.count, 1)
    }
}
