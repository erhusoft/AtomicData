// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest
@testable import AtomicData

@Model
private final class StoreItem {
    var title: String = ""
    var done: Bool = false
    var count: Int = 0
    var note: String? = nil
    var at: Date = Date(timeIntervalSince1970: 0)

    init(_ title: String, done: Bool = false, count: Int = 0, note: String? = nil, at: Double = 0) {
        self.title = title
        self.done = done
        self.count = count
        self.note = note
        self.at = Date(timeIntervalSince1970: at)
    }
}

final class StoreQueryTests: XCTestCase {
    private var keepAlive: [ModelContainer] = []

    private func freshContext() throws -> ModelContext {
        let container = try ModelContainer(for: StoreItem.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        for i in 0..<10 {
            writer.insert(StoreItem("item \(i)", done: i % 2 == 0, count: i, note: i % 3 == 0 ? nil : "n\(i)", at: Double(i * 100)))
            try writer.save()
        }
        keepAlive.append(container)
        let reader = ModelContext(container)
        reader.autosaveEnabled = false
        return reader
    }

    func testPredicateRunsInSQLiteAndBuildsOnlyMatchingModels() throws {
        let context = try freshContext()
        let found = try context.fetch(FetchDescriptor<StoreItem>(predicate: #Predicate { $0.count >= 7 }))
        XCTAssertEqual(found.map(\.count), [7, 8, 9])
        XCTAssertEqual(context.materializedCount, 3, "only the rows the query returned should be built")
    }

    func testTranslatedPredicatesMatchSwiftSemantics() throws {
        let context = try freshContext()
        func titles(_ predicate: Predicate<StoreItem>) throws -> [String] {
            try context.fetch(FetchDescriptor(predicate: predicate)).map(\.title)
        }
        let limit = 4
        let cutoff = Date(timeIntervalSince1970: 750)
        XCTAssertEqual(try titles(#Predicate { $0.done }).count, 5)
        XCTAssertEqual(try titles(#Predicate { !$0.done }).count, 5)
        XCTAssertEqual(try titles(#Predicate { $0.done == false && $0.count > limit }), ["item 5", "item 7", "item 9"])
        XCTAssertEqual(try titles(#Predicate { $0.count < 2 || $0.count == 9 }), ["item 0", "item 1", "item 9"])
        XCTAssertEqual(try titles(#Predicate { $0.note == nil }), ["item 0", "item 3", "item 6", "item 9"])
        XCTAssertEqual(try titles(#Predicate { $0.note != nil && $0.count < 3 }), ["item 1", "item 2"])
        XCTAssertEqual(try titles(#Predicate { $0.count != 3 }).count, 9)
        XCTAssertEqual(try titles(#Predicate { $0.title.contains("m 1") }), ["item 1"])
        XCTAssertEqual(try titles(#Predicate { $0.at > cutoff }), ["item 8", "item 9"])
        XCTAssertEqual(try titles(#Predicate { !($0.count > 1 && $0.count < 8) }).count, 4)
    }

    func testUntranslatablePartIsStillAppliedInSwift() throws {
        let context = try freshContext()
        let found = try context.fetch(FetchDescriptor<StoreItem>(
            predicate: #Predicate { $0.count > 2 && $0.title.starts(with: "item 5") }))
        XCTAssertEqual(found.map(\.title), ["item 5"])
        let either = try context.fetch(FetchDescriptor<StoreItem>(
            predicate: #Predicate { $0.count == 0 || $0.title.starts(with: "item 5") }))
        XCTAssertEqual(either.map(\.title), ["item 0", "item 5"])
        let closure = try context.fetch(FetchDescriptor<StoreItem>(filter: { $0.count % 4 == 0 }))
        XCTAssertEqual(closure.map(\.count), [0, 4, 8])
    }

    func testSortLimitAndOffsetAreAppliedByTheStore() throws {
        let context = try freshContext()
        var descriptor = FetchDescriptor<StoreItem>(
            predicate: #Predicate { $0.count >= 2 },
            sortBy: [SortDescriptor(\StoreItem.count, order: .reverse)]
        )
        descriptor.fetchLimit = 3
        descriptor.fetchOffset = 1
        XCTAssertEqual(try context.fetch(descriptor).map(\.count), [8, 7, 6])
        XCTAssertEqual(context.materializedCount, 3, "limit and offset should be applied before any model is built")
        XCTAssertEqual(try context.fetchCount(descriptor), 3)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<StoreItem>(predicate: #Predicate { $0.done })), 5)
    }

    func testStringSortKeepsLocalizedOrderEvenWithLimit() throws {
        let container = try ModelContainer(for: StoreItem.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        for title in ["Tarea 10", "Tarea 2", "Tarea 1"] { writer.insert(StoreItem(title)) }
        try writer.save()
        keepAlive.append(container)
        let reader = ModelContext(container)
        reader.autosaveEnabled = false
        var descriptor = FetchDescriptor<StoreItem>(sortBy: [SortDescriptor(\StoreItem.title)])
        descriptor.fetchLimit = 2
        XCTAssertEqual(try reader.fetch(descriptor).map(\.title), ["Tarea 1", "Tarea 2"])
    }

    func testFetchedModelsKeepTheirIdentityAndSeeUnsavedChanges() throws {
        let context = try freshContext()
        let first = try context.fetch(FetchDescriptor<StoreItem>(predicate: #Predicate { $0.count == 1 })).first!
        let again = try context.fetch(FetchDescriptor<StoreItem>(predicate: #Predicate { $0.count < 3 }))
        XCTAssertTrue(again.contains { $0 === first }, "the same row must give the same object")

        first.count = 100
        let edited = try context.fetch(FetchDescriptor<StoreItem>(predicate: #Predicate { $0.count == 100 }))
        XCTAssertEqual(edited.count, 1)
        XCTAssertTrue(edited[0] === first)

        let inserted = StoreItem("nuevo", count: 500)
        context.insert(inserted)
        XCTAssertEqual(try context.fetch(FetchDescriptor<StoreItem>(predicate: #Predicate { $0.count == 500 })).count, 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<StoreItem>()), 11)
        try context.save()
        XCTAssertEqual(try context.fetch(FetchDescriptor<StoreItem>()).count, 11)
    }

    func testDeleteWherePredicateWorksOnLazyTables() throws {
        let context = try freshContext()
        try context.delete(model: StoreItem.self, where: #Predicate { $0.done })
        try context.save()
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<StoreItem>()), 5)
        XCTAssertEqual(try context.fetch(FetchDescriptor<StoreItem>(predicate: #Predicate { $0.done })).count, 0)
    }
}
