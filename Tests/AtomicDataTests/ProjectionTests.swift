// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest
@testable import AtomicData

@Model
private final class Article {
    var title: String
    var body: String
    var views: Int
    var tag: String? = nil

    init(_ title: String, views: Int, tag: String? = nil) {
        self.title = title
        self.body = String(repeating: "x", count: 1000)
        self.views = views
        self.tag = tag
    }
}

final class ProjectionTests: XCTestCase {
    private var keepAlive: [ModelContainer] = []

    private func reader() throws -> ModelContext {
        let container = try ModelContainer(for: Article.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        for i in 0..<6 { writer.insert(Article("a\(i)", views: i * 10, tag: i % 2 == 0 ? "even" : nil)) }
        try writer.save()
        keepAlive.append(container)
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    func testProjectionReadsOnlyRequestedColumnsAndBuildsNoModels() throws {
        let context = try reader()
        var descriptor = FetchDescriptor<Article>(
            predicate: #Predicate { $0.views >= 20 },
            sortBy: [SortDescriptor(\Article.views, order: .reverse)]
        )
        descriptor.fetchLimit = 3
        let rows = try context.fetchValues(descriptor, properties: [\Article.title, \Article.tag])
        XCTAssertEqual(try rows.map { try $0.value(\Article.title) }, ["a5", "a4", "a3"])
        XCTAssertEqual(try rows.map { try $0.value(\Article.tag) }, [nil, "even", nil])
        XCTAssertEqual(context.materializedCount, 0, "a projection must not build models")
        XCTAssertThrowsError(try rows[0].value(\Article.body)) { error in
            guard case ProjectionError.notProjected = error else { return XCTFail("\(error)") }
        }
        let full = context.model(for: rows[0].persistentModelID) as? Article
        XCTAssertEqual(full?.title, "a5", "the row id resolves to the full model on demand")
    }

    func testProjectionSeesUnsavedChangesLikeFetch() throws {
        let context = try reader()
        let first = try context.fetch(FetchDescriptor<Article>(predicate: #Predicate { $0.views == 0 })).first!
        first.title = "edited"
        let rows = try context.fetchValues(
            FetchDescriptor<Article>(sortBy: [SortDescriptor(\Article.views)]),
            properties: [\Article.title]
        )
        XCTAssertEqual(try rows.first?.value(\Article.title), "edited")
        XCTAssertEqual(rows.count, 6)
    }

    func testNonAttributePropertyIsRejected() throws {
        let context = try reader()
        XCTAssertThrowsError(try context.fetchValues(FetchDescriptor<Article>(), properties: [\Article.persistentModelID]))
    }
}
