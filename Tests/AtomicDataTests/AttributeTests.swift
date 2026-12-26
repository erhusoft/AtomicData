// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest
@testable import AtomicData

@Model
private final class AccountV1 {
    static var tableName: String { "AttrAccount" }
    var email: String = ""
    var nick: String = ""

    init(_ email: String, nick: String) {
        self.email = email
        self.nick = nick
    }
}

/// Same table as `AccountV1`, with `nick` renamed to `handle` and `email` now unique.
@Model
private final class AccountV2 {
    static var tableName: String { "AttrAccount" }
    @Attribute(.unique) var email: String = ""
    @Attribute(originalName: "nick") var handle: String = ""
    @Transient var scratch: String = "initial"

    init(_ email: String, handle: String) {
        self.email = email
        self.handle = handle
    }
}

@Model
private final class Indexed {
    @Attribute(.unique) var code: String = ""
    @Attribute(.indexed) var label: String = ""
}

@Model
private final class AccountV1Dup {
    static var tableName: String { "DupTable" }
    var code: String = ""
    init(_ code: String) { self.code = code }
}

@Model
private final class UniqueDup {
    static var tableName: String { "DupTable" }
    @Attribute(.unique) var code: String = ""
}

final class AttributeTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-attr-\(UUID().uuidString).store")
    }

    func testUniqueAttributeRejectsDuplicates() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(for: AccountV2.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let context = container.mainContext
            context.autosaveEnabled = false
            context.insert(AccountV2("a@x.com", handle: "a"))
            try context.save()
            context.insert(AccountV2("a@x.com", handle: "b"))
            XCTAssertThrowsError(try context.save()) { error in
                guard case ModelContextError.uniqueConstraint = error else {
                    return XCTFail("expected uniqueConstraint, got \(error)")
                }
            }
            context.rollback()
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<AccountV2>()), 1)
        }
    }

    func testRenamedColumnKeepsDataAndTransientIsNotStoredAcrossReopen() throws {
        try MainActor.assumeIsolated {
            let url = tempURL()
            defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + s) } }

            do {
                let v1 = try ModelContainer(for: AccountV1.self, configurations: ModelConfiguration(url: url))
                v1.mainContext.autosaveEnabled = false
                v1.mainContext.insert(AccountV1("a@x.com", nick: "alpha"))
                try v1.mainContext.save()
            }
            do {
                let v2 = try ModelContainer(for: AccountV2.self, configurations: ModelConfiguration(url: url))
                v2.mainContext.autosaveEnabled = false
                let rows = try v2.mainContext.fetch(FetchDescriptor<AccountV2>())
                XCTAssertEqual(rows.map(\.handle), ["alpha"], "originalName should rename the column and keep its data")
                XCTAssertEqual(rows[0].scratch, "initial")
                rows[0].scratch = "changed"
                rows[0].handle = "beta"
                try v2.mainContext.save()
            }
            do {
                let reopened = try ModelContainer(for: AccountV2.self, configurations: ModelConfiguration(url: url))
                let rows = try reopened.mainContext.fetch(FetchDescriptor<AccountV2>())
                XCTAssertEqual(rows.map(\.handle), ["beta"])
                XCTAssertEqual(rows[0].scratch, "initial", "@Transient properties are re-initialized on load")
            }
        }
    }
}

final class TransactionTests: XCTestCase {
    func testTransactionRollsBackOnErrorAndRejectsPriorPendingChanges() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(for: AccountV2.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let context = container.mainContext
            context.autosaveEnabled = false
            struct Boom: Error {}

            XCTAssertThrowsError(try context.transaction {
                context.insert(AccountV2("t@x.com", handle: "t"))
                throw Boom()
            })
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<AccountV2>()), 0)

            try context.transaction { context.insert(AccountV2("ok@x.com", handle: "ok")) }
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<AccountV2>()), 1)

            context.insert(AccountV2("pending@x.com", handle: "p"))
            XCTAssertThrowsError(try context.transaction {}) { error in
                guard case ModelContextError.pendingChangesBeforeTransaction = error else { return XCTFail("\(error)") }
            }
        }
    }
}

final class SaveNotificationTests: XCTestCase {
    func testWillAndDidSaveFireInOrderWithNotificationKeysOnlyForRealSaves() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(for: AccountV2.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let context = container.mainContext
            context.autosaveEnabled = false
            final class Log: @unchecked Sendable {
                var items: [String] = []
                var lastInserted: [PersistentIdentifier] = []
            }
            let log = Log()
            let center = NotificationCenter.default
            let will = center.addObserver(forName: ModelContext.willSave, object: context, queue: nil) { _ in
                log.items.append("will")
            }
            let did = center.addObserver(forName: ModelContext.didSave, object: context, queue: nil) { note in
                log.items.append("did")
                if let ids = note.userInfo?[ModelContext.NotificationKey.insertedIdentifiers] as? [PersistentIdentifier] {
                    log.lastInserted = ids
                }
            }
            defer { center.removeObserver(will); center.removeObserver(did) }

            try context.save()
            XCTAssertEqual(log.items, [], "a save with no changes posts nothing")

            let inserted = AccountV2("n@x.com", handle: "n")
            context.insert(inserted)
            try context.save()
            XCTAssertEqual(log.items, ["will", "did"])
            XCTAssertEqual(log.lastInserted, [inserted.persistentModelID])

            log.items = []
            context.insert(AccountV2("n@x.com", handle: "dup"))
            XCTAssertThrowsError(try context.save())
            XCTAssertFalse(log.items.contains("did"), "a failed save must not post didSave")
            context.rollback()
            log.items = []
            try context.save()
            XCTAssertEqual(log.items, [], "nothing left to save after rollback")
        }
    }
}

final class IdentifierTests: XCTestCase {
    func testTemporaryBecomesPermanentAndResolvesAcrossContextsAndReopen() throws {
        try MainActor.assumeIsolated {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-id-\(UUID().uuidString).store")
            defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + s) } }
            var saved: PersistentIdentifier!
            do {
                let container = try ModelContainer(for: AccountV2.self, configurations: ModelConfiguration(url: url))
                let context = container.mainContext
                context.autosaveEnabled = false
                let account = AccountV2("id@x.com", handle: "i")
                context.insert(account)
                let temporary = account.persistentModelID
                XCTAssertTrue(temporary.isTemporary)
                XCTAssertTrue(context.model(for: temporary) === account, "a temporary id resolves to the unsaved model")
                let regTemp: AccountV2? = context.registeredModel(for: temporary)
                XCTAssertTrue(regTemp === account)
                try context.save()
                saved = account.persistentModelID
                XCTAssertFalse(saved.isTemporary)
                XCTAssertEqual(saved.entityName, "AttrAccount")
                XCTAssertEqual(try context.fetchIdentifiers(FetchDescriptor<AccountV2>()), [saved])
                XCTAssertTrue(context.model(for: saved) === account)

                let other = ModelContext(container)
                XCTAssertNil(other.registeredModel(for: saved) as AccountV2?)
                let resolved = other.model(for: saved) as? AccountV2
                XCTAssertEqual(resolved?.email, "id@x.com", "another context materializes the stored row")
                XCTAssertTrue(resolved !== account)
                let regOther: AccountV2? = other.registeredModel(for: saved)
                XCTAssertTrue(regOther === resolved)
            }
            let reopened = try ModelContainer(for: AccountV2.self, configurations: ModelConfiguration(url: url))
            let again = reopened.mainContext.model(for: saved) as? AccountV2
            XCTAssertEqual(again?.handle, "i")
            XCTAssertEqual(again?.persistentModelID, saved)
        }
    }

    func testDeletedAndUnknownIdentifiersResolveToNilViaTryModel() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(for: AccountV2.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let context = container.mainContext
            context.autosaveEnabled = false
            let account = AccountV2("d@x.com", handle: "d")
            context.insert(account)
            try context.save()
            let id = account.persistentModelID
            context.delete(account)
            try context.save()
            XCTAssertNil(try context.tryModel(for: id))
            XCTAssertNil(try ModelContext(container).tryModel(for: id))
            XCTAssertNil(try context.tryModel(for: PersistentIdentifier(entityName: "Nope", rawValue: 1)))
            XCTAssertNil(try context.tryModel(for: PersistentIdentifier(entityName: "AttrAccount", rawValue: 9999)))
        }
    }
}

final class IndexAndWALTests: XCTestCase {
    func testIndexesAreCreatedOnceAndDiskStoresUseWAL() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-idx-\(UUID().uuidString).store")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }

        for _ in 0..<2 {
            let container = try ModelContainer(for: Indexed.self, configurations: ModelConfiguration(url: url))
            let names = try container.database.run("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'Indexed'")
                .compactMap { row -> String? in if case .text(let n)? = row.first { return n }; return nil }
            XCTAssertTrue(names.contains("_atomic_unique_Indexed_code"), "\(names)")
            XCTAssertTrue(names.contains("_atomic_index_Indexed_label"), "\(names)")
            XCTAssertFalse(names.contains("_atomic_index_Indexed_code"), "unique attributes need no second index")
            let mode = try container.database.run("PRAGMA journal_mode").first?.first
            XCTAssertEqual(mode, .text("wal"))
        }
    }

    func testInMemoryStoreDoesNotUseWAL() throws {
        let container = try ModelContainer(for: Indexed.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let mode = try container.database.run("PRAGMA journal_mode").first?.first
        XCTAssertEqual(mode, .text("memory"))
    }

    func testUniqueIndexOnExistingDuplicatesFailsClearly() throws {
        try MainActor.assumeIsolated {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-dup-\(UUID().uuidString).store")
            defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
            do {
                let old = try ModelContainer(for: AccountV1Dup.self, configurations: ModelConfiguration(url: url))
                old.mainContext.autosaveEnabled = false
                old.mainContext.insert(AccountV1Dup("dup"))
                old.mainContext.insert(AccountV1Dup("dup"))
                try old.mainContext.save()
            }
            XCTAssertThrowsError(try ModelContainer(for: UniqueDup.self, configurations: ModelConfiguration(url: url))) { error in
                guard case ModelContainerError.invalidSchema = error else { return XCTFail("\(error)") }
            }
        }
    }
}

final class StoreFailureTests: XCTestCase {
    private func cleanup(_ url: URL) { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }

    func testSaveReportsStoreFailureWhileAnotherConnectionHoldsTheWriteLock() throws {
        try MainActor.assumeIsolated {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-lock-\(UUID().uuidString).store")
            defer { cleanup(url) }
            let holder = try ModelContainer(for: AccountV2.self, configurations: ModelConfiguration(url: url))
            let writer = try ModelContainer(for: AccountV2.self, configurations: ModelConfiguration(url: url))
            writer.mainContext.autosaveEnabled = false

            try holder.database.execute("BEGIN IMMEDIATE")
            writer.mainContext.insert(AccountV2("l@x.com", handle: "l"))
            XCTAssertThrowsError(try writer.mainContext.save()) { error in
                guard case ModelContextError.storeFailure = error else { return XCTFail("expected storeFailure, got \(error)") }
            }
            try holder.database.execute("ROLLBACK")

            writer.mainContext.insert(AccountV2("l@x.com", handle: "l"))
            try writer.mainContext.save()
            XCTAssertEqual(try writer.mainContext.fetchCount(FetchDescriptor<AccountV2>()), 1,
                           "the failed attempt must not leave a ghost row; the retry saves once")
        }
    }

    func testUncommittedWritesAreLostButCommittedOnesSurviveAnAbruptClose() throws {
        try MainActor.assumeIsolated {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-crash-\(UUID().uuidString).store")
            defer { cleanup(url) }
            do {
                let container = try ModelContainer(for: AccountV2.self, configurations: ModelConfiguration(url: url))
                container.mainContext.autosaveEnabled = false
                container.mainContext.insert(AccountV2("kept@x.com", handle: "k"))
                try container.mainContext.save()
                try container.database.execute("BEGIN IMMEDIATE")
                try container.database.execute("INSERT INTO \"AttrAccount\" (\"email\", \"handle\") VALUES ('lost@x.com', 'x')")
            }
            let reopened = try ModelContainer(for: AccountV2.self, configurations: ModelConfiguration(url: url))
            let emails = try reopened.mainContext.fetch(FetchDescriptor<AccountV2>()).map(\.email)
            XCTAssertEqual(emails, ["kept@x.com"])
        }
    }
}
