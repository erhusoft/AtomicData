// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest
import AtomicUI
@testable import AtomicData

// MARK: - Models for Fase 2 (Undo, History + Tombstone, Many-to-Many, DataStore)

@Model
private final class UndoItem {
    @Attribute(.preserveValueOnDeletion) var code: String
    var title: String
    var count: Int = 0

    init(code: String, title: String, count: Int = 0) {
        self.code = code
        self.title = title
        self.count = count
    }
}

@Model
private final class ArticlePost {
    var title: String
    var tags: [TopicTag] = []

    init(title: String, tags: [TopicTag] = []) {
        self.title = title
        self.tags = tags
    }
}

@Model
private final class TopicTag {
    var label: String
    @Relationship(deleteRule: .nullify, inverse: \ArticlePost.tags) var posts: [ArticlePost] = []

    init(label: String) {
        self.label = label
    }
}

@Model
private final class Playlist {
    var name: String
    // Unidirectional to-many (no inverse property on Track)
    var tracks: [Track] = []

    init(name: String, tracks: [Track] = []) {
        self.name = name
        self.tracks = tracks
    }
}

@Model
private final class Track {
    var title: String
    init(title: String) { self.title = title }
}

final class Fase2FeaturesTests: XCTestCase {

    // MARK: - 1. UndoManager Integration

    func testUndoAndRedoForInsertUpdateAndDelete() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(
                for: UndoItem.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            let ctx = container.mainContext
            ctx.autosaveEnabled = false
            let undo = UndoManager()
            ctx.undoManager = undo

            // 1. Insert -> Undo -> Redo
            let item = UndoItem(code: "A1", title: "Original", count: 1)
            ctx.insert(item)
            XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<UndoItem>()), 1)
            XCTAssertTrue(undo.canUndo)

            undo.undo()
            XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<UndoItem>()), 0, "undoing insert removes the model")
            XCTAssertTrue(undo.canRedo)

            undo.redo()
            XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<UndoItem>()), 1, "redoing insert restores the model")
            try ctx.save()

            // Clear insert group before testing update undo independently
            undo.removeAllActions()

            // 2. Property Update -> Undo -> Redo
            item.title = "Edited"
            item.count = 42
            ctx.processPendingChanges()
            XCTAssertTrue(undo.canUndo)

            undo.undo()
            XCTAssertEqual(item.title, "Original", "undo restores previous title")
            XCTAssertEqual(item.count, 1, "undo restores previous count")

            undo.redo()
            XCTAssertEqual(item.title, "Edited", "redo reapplies edited title")
            XCTAssertEqual(item.count, 42, "redo reapplies edited count")
            try ctx.save()

            undo.removeAllActions()

            // 3. Delete -> Undo -> Redo
            ctx.delete(item)
            XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<UndoItem>()), 0)
            XCTAssertTrue(undo.canUndo)

            undo.undo()
            XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<UndoItem>()), 1, "undoing delete restores the model")
            XCTAssertFalse(item.isDeleted)

            undo.redo()
            XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<UndoItem>()), 0, "redoing delete deletes it again")
        }
    }

    // MARK: - 2. History API (fetchHistory, deleteHistory, tokens, authors, tombstones)

    func testHistoryTracksInsertsUpdatesDeletesWithTombstonesAndAuthor() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(
                for: UndoItem.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            let ctx = container.mainContext
            ctx.autosaveEnabled = false

            // Tx 1: Insert by "sync-bot"
            ctx.author = "sync-bot"
            let item = UndoItem(code: "SKU-99", title: "Widget", count: 5)
            ctx.insert(item)
            try ctx.save()
            let savedID = item.persistentModelID

            // Tx 2: Update title only by "editor"
            ctx.author = "editor"
            item.title = "Widget Pro"
            try ctx.save()

            // Tx 3: Delete by "cleanup" (with .preserveValueOnDeletion tombstone on `code`)
            ctx.author = "cleanup"
            ctx.delete(item)
            try ctx.save()

            let allTx = try ctx.fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>())
            XCTAssertEqual(allTx.count, 3)
            XCTAssertEqual(allTx.map(\.author), ["sync-bot", "editor", "cleanup"])
            XCTAssertLessThan(allTx[0].token, allTx[1].token)
            XCTAssertLessThan(allTx[1].token, allTx[2].token)

            // Verify Tx 1: insert
            if case .insert(let ins) = allTx[0].changes.first {
                XCTAssertEqual(ins.changedPersistentIdentifier.entityName, savedID.entityName)
                XCTAssertEqual(ins.changedPersistentIdentifier.rawRowID, savedID.rawRowID)
            } else {
                XCTFail("expected insert change in tx 1")
            }

            // Verify Tx 2: update with exact updatedAttributes
            if case .update(let upd) = allTx[1].changes.first,
               let typedUpd = upd as? DefaultHistoryUpdate<UndoItem> {
                XCTAssertTrue(typedUpd.updatedAttributes.contains(where: { $0 == \UndoItem.title }))
                XCTAssertFalse(typedUpd.updatedAttributes.contains(where: { $0 == \UndoItem.count }))
            } else {
                XCTFail("expected typed update change in tx 2")
            }

            // Verify Tx 3: delete with tombstone preserving `code`
            if case .delete(let del) = allTx[2].changes.first,
               let typedDel = del as? DefaultHistoryDelete<UndoItem> {
                XCTAssertEqual(typedDel.tombstone[\UndoItem.code] as? String, "SKU-99")
                XCTAssertNil(typedDel.tombstone[\UndoItem.title], "attributes without .preserveValueOnDeletion are not in tombstone")
            } else {
                XCTFail("expected typed delete change in tx 3")
            }

            // Predicate filtering by token (incremental sync pattern!)
            let tokenAfterFirst = allTx[0].token
            let sinceFirst = try ctx.fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>(
                predicate: #Predicate { $0.token > tokenAfterFirst }
            ))
            XCTAssertEqual(sinceFirst.count, 2)
            XCTAssertEqual(sinceFirst.map(\.author), ["editor", "cleanup"])

            // Delete history up to tokenAfterFirst
            try ctx.deleteHistory(HistoryDescriptor<DefaultHistoryTransaction>(
                predicate: #Predicate { $0.token <= tokenAfterFirst }
            ))
            let remaining = try ctx.fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>())
            XCTAssertEqual(remaining.count, 2)
            XCTAssertEqual(remaining.map(\.author), ["editor", "cleanup"])
        }
    }

    // MARK: - 3. Many-to-Many & Unidirectional To-Many Relationships

    func testManyToManyRelationshipsPersistSymmetricallyAcrossReopenAndNullifyOnDelete() throws {
        try MainActor.assumeIsolated {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-m2m-\(UUID().uuidString).store")
            defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + s) } }

            do {
                let container = try ModelContainer(
                    for: ArticlePost.self, TopicTag.self,
                    configurations: ModelConfiguration(url: url)
                )
                let ctx = container.mainContext
                ctx.autosaveEnabled = false

                let swift = TopicTag(label: "Swift")
                let sqlite = TopicTag(label: "SQLite")
                let p1 = ArticlePost(title: "Intro", tags: [swift, sqlite])
                let p2 = ArticlePost(title: "Advanced", tags: [swift])
                ctx.insert(swift); ctx.insert(sqlite); ctx.insert(p1); ctx.insert(p2)
                try ctx.save()

                XCTAssertEqual(swift.posts.map(\.title).sorted(), ["Advanced", "Intro"])
                XCTAssertEqual(sqlite.posts.map(\.title), ["Intro"])
            }

            // Reopen from SQLite and verify both directions hydrate cleanly
            do {
                let reopened = try ModelContainer(
                    for: ArticlePost.self, TopicTag.self,
                    configurations: ModelConfiguration(url: url)
                )
                let ctx = reopened.mainContext
                ctx.autosaveEnabled = false

                let posts = try ctx.fetch(FetchDescriptor<ArticlePost>(sortBy: [SortDescriptor(\.title)]))
                XCTAssertEqual(posts.map(\.title), ["Advanced", "Intro"])
                XCTAssertEqual(posts[0].tags.map(\.label), ["Swift"])
                XCTAssertEqual(posts[1].tags.map(\.label).sorted(), ["SQLite", "Swift"])

                let tags = try ctx.fetch(FetchDescriptor<TopicTag>(sortBy: [SortDescriptor(\.label)]))
                XCTAssertEqual(tags.map(\.label), ["SQLite", "Swift"])
                XCTAssertEqual(tags[0].posts.map(\.title), ["Intro"])
                XCTAssertEqual(tags[1].posts.map(\.title).sorted(), ["Advanced", "Intro"])

                // Mutate from tag side: unlink Swift from Advanced
                tags[1].posts.removeAll { $0.title == "Advanced" }
                try ctx.save()

                // Delete SQLite tag -> nullify should clean join table without deleting Intro post
                ctx.delete(tags[0])
                try ctx.save()
            }

            // Verify final state after reopen
            do {
                let reopened = try ModelContainer(
                    for: ArticlePost.self, TopicTag.self,
                    configurations: ModelConfiguration(url: url)
                )
                let posts = try reopened.mainContext.fetch(FetchDescriptor<ArticlePost>(sortBy: [SortDescriptor(\.title)]))
                XCTAssertEqual(posts.map(\.title), ["Advanced", "Intro"])
                XCTAssertEqual(posts[0].tags.map(\.label), [], "unlinked Swift should be gone from Advanced")
                XCTAssertEqual(posts[1].tags.map(\.label), ["Swift"], "deleted SQLite tag should be cleaned from Intro")
            }
        }
    }

    func testUnidirectionalToManyPersistsViaJoinTable() throws {
        try MainActor.assumeIsolated {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-uni-\(UUID().uuidString).store")
            defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + s) } }

            do {
                let container = try ModelContainer(for: Playlist.self, configurations: ModelConfiguration(url: url))
                let ctx = container.mainContext
                ctx.autosaveEnabled = false
                let t1 = Track(title: "Track 1")
                let t2 = Track(title: "Track 2")
                let pl = Playlist(name: "Favorites", tracks: [t1, t2])
                ctx.insert(t1); ctx.insert(t2); ctx.insert(pl)
                try ctx.save()
            }

            let reopened = try ModelContainer(for: Playlist.self, configurations: ModelConfiguration(url: url))
            let lists = try reopened.mainContext.fetch(FetchDescriptor<Playlist>())
            XCTAssertEqual(lists.count, 1)
            XCTAssertEqual(lists[0].tracks.map(\.title), ["Track 1", "Track 2"])
        }
    }

    // MARK: - 4. DataStore & DefaultStore

    func testDefaultStoreConformsToDataStoreAndHistoryProviding() throws {
        let schema = Schema([UndoItem.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        try config.validate()
        let store = try DefaultStore(config)

        let ctx = ModelContext(store.container)
        ctx.author = "datastore-test"
        ctx.insert(UndoItem(code: "DS1", title: "Stored"))
        try ctx.save()

        let req = DataStoreFetchRequest(descriptor: FetchDescriptor<UndoItem>())
        let result = try store.fetch(req)
        XCTAssertEqual(result.fetchedSnapshots.count, 1)
        XCTAssertEqual(try store.fetchCount(req), 1)
        XCTAssertEqual(try store.fetchIdentifiers(req).count, 1)

        let history = try store.fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>())
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history[0].author, "datastore-test")
    }
}
