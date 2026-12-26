// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest
@_spi(Host) import AtomicCore
import AtomicUI
@testable import AtomicData

@Model
private final class TestNote {
    var title: String
    var complete: Bool = false
    var createdAt: Date = Date(timeIntervalSince1970: 0)

    init(_ title: String, complete: Bool = false) {
        self.title = title
        self.complete = complete
    }
}

@Model
private final class TestTag {
    var name: String
    init(_ name: String) { self.name = name }
}

@Model
private final class CycleA {
    var name: String = "A"
    var peer: CycleB?
}

@Model
private final class CycleB {
    var name: String = "B"
    var peer: CycleA?
}

@Model
private final class SelfCyclePeer {
    var label: String = "peer"
    var peer: SelfCyclePeer?
}

@Model
private final class Todo {
    var title: String
    init(_ title: String) { self.title = title }
}

// MARK: - Headless AtomicUI Test Harness

@MainActor
private final class HeadlessStage {
    let host = GraphHost()
    let renderer: HeadlessViewRenderer
    private let readItems: () -> [DisplayListItem]

    init<V: View>(_ view: V, size: LayoutSize = LayoutSize(width: 320, height: 320)) {
        renderer = HeadlessViewRenderer(host: host)
        host.setViewportSize(size)
        let outputs = host.makeRootView(view) { V._makeView(view: $0, inputs: $1) }
        let displayList = outputs[DisplayListOutputKey.self]
        readItems = { displayList?.value.items ?? [] }
    }

    func items() -> [DisplayListItem] {
        var result: [DisplayListItem] = []
        renderer.render(at: Time(seconds: 0)) { _ in
            result = readItems()
        }
        return result
    }

    func texts() -> [String] {
        items().compactMap { item in
            if case let .text(string, _, _, _, _, _, _, _, _) = item.content { return string }
            return nil
        }
    }

    func tapText(_ label: String, occurrence: Int = 0) {
        let matches = items().filter { item in
            if case let .text(string, _, _, _, _, _, _, _, _) = item.content { return string == label }
            return false
        }
        guard matches.indices.contains(occurrence) else {
            XCTFail("Could not find text '\(label)' at index \(occurrence)")
            return
        }
        let item = matches[occurrence]
        let center = LayoutPoint(x: item.frame.x + item.size.width / 2, y: item.frame.y + item.size.height / 2)
        _ = host.send(.down(center, time: 1))
        _ = host.send(.up(center, time: 1.05))
    }
}

private struct TodoListView: View {
    @Query(sort: \Todo.title) private var todos: [Todo]
    var body: some View {
        VStack { ForEach(todos) { Text($0.title) } }
    }
}

private struct FilteredNoteListView: View {
    @Query(filter: #Predicate<TestNote> { !$0.complete }, sort: \TestNote.title)
    private var notes: [TestNote]
    var body: some View {
        VStack { ForEach(notes) { Text($0.title) } }
    }
}

private struct DeletableTodoListView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Todo.title) private var todos: [Todo]
    var body: some View {
        VStack {
            ForEach(todos) { todo in
                HStack {
                    Text(todo.title)
                    Button("Delete") {
                        context.delete(todo)
                        try? context.save()
                    }
                }
            }
        }
    }
}

final class AtomicDataTests: XCTestCase {
    func testContainerRegistersHeterogeneousModelsAndModelMacroBuildsSchema() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(
                for: TestNote.self, TestTag.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            let context = container.mainContext
            context.autosaveEnabled = false

            context.insert(TestNote("Nota"))
            context.insert(TestTag("Importante"))
            try context.save()

            XCTAssertEqual(try context.fetch(FetchDescriptor<TestNote>()).map(\.title), ["Nota"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<TestTag>()).map(\.name), ["Importante"])
            XCTAssertEqual(TestTag.schema.map(\.name), ["name"], "@Model should include stored scalar properties")
        }
    }

    func testInsertSaveAndFetchWithFilterAndSort() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(
                for: TestNote.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            let context = container.mainContext
            context.autosaveEnabled = false
            context.insert(TestNote("Tarea 10"))
            context.insert(TestNote("Tarea 2"))
            context.insert(TestNote("Terminada", complete: true))

            XCTAssertTrue(context.hasChanges)
            try context.save()
            XCTAssertFalse(context.hasChanges)

            let descriptor = FetchDescriptor<TestNote>(
                predicate: #Predicate { !$0.complete },
                sortBy: [SortDescriptor(\TestNote.title)]
            )
            let result = try context.fetch(descriptor)
            XCTAssertEqual(result.map(\.title), ["Tarea 2", "Tarea 10"])
            XCTAssertEqual(try context.fetchCount(descriptor), 2)
        }
    }

    func testChangesCanRollbackAndFileStoreCanReopen() throws {
        try MainActor.assumeIsolated {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-\(UUID().uuidString).store")
            defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + s) } }

            do {
                let container = try ModelContainer(for: TestNote.self, configurations: ModelConfiguration(url: url))
                container.mainContext.autosaveEnabled = false
                container.mainContext.insert(TestNote("Persistida"))
                try container.mainContext.save()
                XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<TestNote>()).map(\.title), ["Persistida"])
            }

            do {
                let reopened = try ModelContainer(for: TestNote.self, configurations: ModelConfiguration(url: url))
                reopened.mainContext.autosaveEnabled = false
                let loaded = try reopened.mainContext.fetch(FetchDescriptor<TestNote>())
                XCTAssertEqual(loaded.map(\.title), ["Persistida"])

                loaded[0].title = "Temporal"
                reopened.mainContext.rollback()
                XCTAssertEqual(loaded[0].title, "Persistida")
            }
        }
    }

    func testSaveDetectsCyclesInUnsavedToOneRelationships() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(
                for: CycleA.self, CycleB.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            container.mainContext.autosaveEnabled = false
            let a = CycleA(), b = CycleB()
            a.peer = b
            b.peer = a
            container.mainContext.insert(a)
            container.mainContext.insert(b)

            XCTAssertThrowsError(try container.mainContext.save()) { error in
                guard case ModelContextError.relationshipCycle = error else {
                    return XCTFail("expected a relationshipCycle error, got \(error)")
                }
            }
            XCTAssertFalse(container.mainContext.hasChanges)
            container.mainContext.rollback()
        }
    }

    func testSelfRelationshipCycleInUnsavedModelsFailsSafely() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(
                for: SelfCyclePeer.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            container.mainContext.autosaveEnabled = false
            let first = SelfCyclePeer(), second = SelfCyclePeer()
            first.peer = second
            second.peer = first
            container.mainContext.insert(first)
            container.mainContext.insert(second)

            XCTAssertThrowsError(try container.mainContext.save()) { error in
                guard case ModelContextError.relationshipCycle = error else {
                    return XCTFail("expected a relationshipCycle error, got \(error)")
                }
            }
            XCTAssertFalse(container.mainContext.hasChanges)
        }
    }

    func testInsertIgnoresUnregisteredModel() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(
                for: TestNote.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            container.mainContext.autosaveEnabled = false
            container.mainContext.insert(TestTag("No registrada"))
            XCTAssertFalse(container.mainContext.hasChanges)
            XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<TestNote>()).count, 0)
        }
    }

    func testQueryRendersSortedModelsAndRefreshesOnLiveChanges() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(for: TestNote.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let ctx = container.mainContext
            ctx.autosaveEnabled = false
            ctx.insert(TestNote("beta"))
            ctx.insert(TestNote("alpha"))
            try ctx.save()

            let stage = HeadlessStage(FilteredNoteListView().modelContainer(container))
            XCTAssertEqual(stage.texts(), ["alpha", "beta"])

            ctx.insert(TestNote("aardvark"))
            try ctx.save()
            XCTAssertEqual(stage.texts(), ["aardvark", "alpha", "beta"])

            let alpha = try ctx.fetch(FetchDescriptor<TestNote>(predicate: #Predicate { $0.title == "alpha" })).first!
            alpha.complete = true
            try ctx.save()
            XCTAssertEqual(stage.texts(), ["aardvark", "beta"])
        }
    }

    func testDeletingFromAButtonInAQueryRowUpdatesTheList() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(for: Todo.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let ctx = container.mainContext
            ctx.autosaveEnabled = false
            ctx.insert(Todo("alpha"))
            ctx.insert(Todo("beta"))
            try ctx.save()

            let stage = HeadlessStage(DeletableTodoListView().modelContainer(container))
            XCTAssertEqual(stage.texts().filter { $0 == "alpha" || $0 == "beta" }, ["alpha", "beta"])
            stage.tapText("Delete", occurrence: 0)
            XCTAssertEqual(try ctx.fetch(FetchDescriptor<Todo>()).map(\.title), ["beta"])
            XCTAssertEqual(stage.texts().filter { $0 == "alpha" || $0 == "beta" }, ["beta"])
        }
    }

    func testViewModelContainerModifierWithModelType() {
        MainActor.assumeIsolated {
            let stage = HeadlessStage(TodoListView().modelContainer(for: Todo.self, inMemory: true))
            XCTAssertEqual(stage.texts(), [])
        }
    }
}
