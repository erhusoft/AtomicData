// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest
@testable import AtomicData

@Model
private final class Author {
    var name: String
    init(_ name: String) { self.name = name }
}

@Model
private final class Book {
    var title: String
    var author: Author?
    init(_ title: String, author: Author?) {
        self.title = title
        self.author = author
    }
}

final class JoinQueryTests: XCTestCase {
    private var keepAlive: [ModelContainer] = []

    /// Six books: three by Ann, two by Bea (accented, to exercise text order), one without author.
    private func reader() throws -> ModelContext {
        let container = try ModelContainer(
            for: Author.self, Book.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        let ann = Author("Ann"), bea = Author("Éa")
        [ann, bea].forEach { writer.insert($0) }
        for (title, author) in [("b1", ann), ("b2", bea), ("b3", ann), ("b4", nil), ("b5", bea), ("b6", ann)] as [(String, Author?)] {
            writer.insert(Book(title, author: author))
        }
        try writer.save()
        keepAlive.append(container)
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    func testPredicateOnRelatedColumnIncludingNulls() throws {
        let context = try reader()
        let ann = try context.fetch(FetchDescriptor<Book>(predicate: #Predicate { $0.author?.name == "Ann" }))
        XCTAssertEqual(ann.map(\.title).sorted(), ["b1", "b3", "b6"])
        let none = try context.fetch(FetchDescriptor<Book>(predicate: #Predicate { $0.author?.name == nil }))
        XCTAssertEqual(none.map(\.title), ["b4"])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Book>(predicate: #Predicate { $0.author?.name == "Ann" })), 3)
    }

    func testSortByRelatedColumnWithLimitAndOffset() throws {
        let context = try reader()
        var descriptor = FetchDescriptor<Book>(sortBy: [SortDescriptor(\Book.author?.name), SortDescriptor(\Book.title)])
        XCTAssertEqual(try context.fetch(descriptor).map(\.title), ["b4", "b1", "b3", "b6", "b2", "b5"],
                       "nil author first, then Ann, then Éa; ties by title")
        descriptor.fetchLimit = 2
        descriptor.fetchOffset = 2
        XCTAssertEqual(try context.fetch(descriptor).map(\.title), ["b3", "b6"])
        descriptor.sortBy = [SortDescriptor(\Book.author?.name, order: .reverse), SortDescriptor(\Book.title)]
        descriptor.fetchOffset = 0
        XCTAssertEqual(try context.fetch(descriptor).map(\.title), ["b2", "b5"])
    }

    func testUnsavedChangeToRelatedRowIsSeenByTheQuery() throws {
        let context = try reader()
        let books = try context.fetch(FetchDescriptor<Book>())
        let first = books.first { $0.title == "b1" }!
        first.author?.name = "Zed"
        let zed = try context.fetch(FetchDescriptor<Book>(predicate: #Predicate { $0.author?.name == "Zed" }))
        XCTAssertEqual(zed.map(\.title).sorted(), ["b1", "b3", "b6"])
        XCTAssertTrue(zed.contains { $0 === first })
        let ann = try context.fetch(FetchDescriptor<Book>(predicate: #Predicate { $0.author?.name == "Ann" }))
        XCTAssertTrue(ann.isEmpty, "all three books share the edited author")
    }
}
