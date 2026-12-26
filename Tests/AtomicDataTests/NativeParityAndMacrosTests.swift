// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation
import XCTest
@testable import AtomicData

// MARK: - Models Exercising Native SwiftData Patterns (no @Observable, no init(), implicit relationships, #Unique, #Index)

@Model
private final class Folder {
    var name: String
    @Relationship(deleteRule: .cascade, inverse: \Doc.folder) var docs: [Doc] = []

    init(name: String) {
        self.name = name
    }
}

@Model
private final class Doc {
    var title: String
    var folder: Folder?

    init(title: String, folder: Folder? = nil) {
        self.title = title
        self.folder = folder
    }
}

@Model
private final class Team {
    var name: String
    // No @Relationship needed: automatic relationship detection + automatic inverse inference!
    var members: [Member] = []

    init(name: String) {
        self.name = name
    }
}

@Model
private final class Member {
    var username: String
    var team: Team?

    init(username: String, team: Team? = nil) {
        self.username = username
        self.team = team
    }
}

@Model
private final class StrictParent {
    var title: String
    @Relationship(deleteRule: .deny, inverse: \StrictChild.parent) var children: [StrictChild] = []

    init(title: String) { self.title = title }
}

@Model
private final class StrictChild {
    var name: String
    var parent: StrictParent?

    init(name: String, parent: StrictParent? = nil) {
        self.name = name
        self.parent = parent
    }
}

@Model
private final class TenantUser {
    #Unique<TenantUser>([\.tenant, \.email])
    #Index<TenantUser>([\.tenant, \.role])

    var tenant: String
    var email: String
    var role: String

    init(tenant: String, email: String, role: String = "member") {
        self.tenant = tenant
        self.email = email
        self.role = role
    }
}

@ModelActor
private actor BackgroundWriter {
    func addUser(tenant: String, email: String) throws -> PersistentIdentifier {
        let u = TenantUser(tenant: tenant, email: email)
        modelContext.insert(u)
        try modelContext.save()
        return u.persistentModelID
    }

    func readEmail(id: PersistentIdentifier) -> String? {
        self[id, as: TenantUser.self]?.email
    }
}

final class NativeParityAndMacrosTests: XCTestCase {
    func testModelWithoutDefaultValuesOrEmptyInitWorksAndTracksObservation() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(for: Doc.self, Folder.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let ctx = container.mainContext
            ctx.autosaveEnabled = false

            let doc = Doc(title: "Spec")
            XCTAssertNil(doc.modelContext)
            XCTAssertFalse(doc.hasChanges)
            XCTAssertFalse(doc.isDeleted)

            // Verify @Model synthesized Observation tracking without needing @Observable
            final class Flag: @unchecked Sendable { var value = false }
            let observedChange = Flag()
            withObservationTracking {
                _ = doc.title
            } onChange: {
                observedChange.value = true
            }
            doc.title = "Spec v2"
            XCTAssertTrue(observedChange.value, "@Model must synthesize Observation tracking")

            ctx.insert(doc)
            XCTAssertTrue(doc.modelContext === ctx)
            XCTAssertTrue(doc.hasChanges)
            XCTAssertEqual(ctx.insertedModelsArray.count, 1)
            XCTAssertEqual(ctx.changedModelsArray.count, 0)
            XCTAssertEqual(ctx.deletedModelsArray.count, 0)

            try ctx.save()
            XCTAssertFalse(doc.hasChanges)
            XCTAssertEqual(ctx.insertedModelsArray.count, 0)

            doc.title = "Spec v3"
            XCTAssertTrue(doc.hasChanges)
            XCTAssertEqual(ctx.changedModelsArray.count, 1)
            try ctx.save()

            ctx.delete(doc)
            XCTAssertTrue(doc.isDeleted)
            XCTAssertEqual(ctx.deletedModelsArray.count, 1)
            try ctx.save()
            XCTAssertNil(doc.modelContext)
        }
    }

    func testImplicitRelationshipsAndAutomaticInverseInference() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(
                for: Team.self, Member.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            let ctx = container.mainContext
            ctx.autosaveEnabled = false

            let eng = Team(name: "Core")
            let alice = Member(username: "alice", team: eng)
            let bob = Member(username: "bob", team: eng)
            ctx.insert(eng)
            ctx.insert(alice)
            ctx.insert(bob)
            try ctx.save()

            let fresh = ModelContext(container)
            let teams = try fresh.fetch(FetchDescriptor<Team>())
            XCTAssertEqual(teams.count, 1)
            XCTAssertEqual(teams[0].members.map(\.username).sorted(), ["alice", "bob"])
        }
    }

    func testCascadeAndDenyDeleteRules() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(
                for: Folder.self, Doc.self, StrictParent.self, StrictChild.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            let ctx = container.mainContext
            ctx.autosaveEnabled = false

            // Cascade
            let f = Folder(name: "Inbox")
            let d1 = Doc(title: "A", folder: f)
            let d2 = Doc(title: "B", folder: f)
            ctx.insert(f); ctx.insert(d1); ctx.insert(d2)
            try ctx.save()
            XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<Doc>()), 2)

            ctx.delete(f)
            try ctx.save()
            XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<Folder>()), 0)
            XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<Doc>()), 0, "cascade should delete child docs")

            // Deny
            let p = StrictParent(title: "Root")
            let c = StrictChild(name: "Leaf", parent: p)
            ctx.insert(p); ctx.insert(c)
            try ctx.save()

            ctx.delete(p)
            XCTAssertThrowsError(try ctx.save()) { error in
                guard case ModelContextError.deleteDenied = error else {
                    return XCTFail("expected deleteDenied, got \(error)")
                }
            }
        }
    }

    func testCompositeUniqueAndIndexMacros() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(
                for: TenantUser.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            )
            let entity = container.schema.entity(for: TenantUser.self)
            XCTAssertEqual(entity?.uniquenessConstraints, [["tenant", "email"]])
            XCTAssertEqual(entity?.indices, [["tenant", "role"]])

            let indexNames = try container.database
                .run("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'TenantUser'")
                .compactMap { row -> String? in if case .text(let s)? = row.first { return s }; return nil }
            XCTAssertTrue(indexNames.contains { $0.contains("cunique") && $0.contains("tenant_email") }, "\(indexNames)")
            XCTAssertTrue(indexNames.contains { $0.contains("cindex") && $0.contains("tenant_role") }, "\(indexNames)")

            let ctx = container.mainContext
            ctx.autosaveEnabled = false
            ctx.insert(TenantUser(tenant: "acme", email: "a@b.com"))
            ctx.insert(TenantUser(tenant: "globex", email: "a@b.com")) // same email, different tenant: OK!
            try ctx.save()

            ctx.insert(TenantUser(tenant: "acme", email: "a@b.com")) // duplicate (tenant, email): must fail!
            XCTAssertThrowsError(try ctx.save()) { error in
                guard case ModelContextError.uniqueConstraint = error else {
                    return XCTFail("expected uniqueConstraint, got \(error)")
                }
            }
            ctx.rollback()
            XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<TenantUser>()), 2)
        }
    }

    func testFetchResultsCollectionAndEnumerate() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(for: Doc.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let ctx = container.mainContext
            ctx.autosaveEnabled = false
            for i in 0..<25 { ctx.insert(Doc(title: "Doc \(i)")) }
            try ctx.save()

            let desc = FetchDescriptor<Doc>(sortBy: [SortDescriptor(\Doc.title)])
            let batch = try ctx.fetch(desc, batchSize: 10)
            XCTAssertEqual(batch.count, 25)
            XCTAssertEqual(batch[0].title, "Doc 0")
            XCTAssertEqual(batch[24].title, "Doc 24")

            let idBatch = try ctx.fetchIdentifiers(desc, batchSize: 10)
            XCTAssertEqual(idBatch.count, 25)

            var seen: [String] = []
            try ctx.enumerate(desc, batchSize: 7) { doc in
                seen.append(doc.title)
            }
            XCTAssertEqual(seen.count, 25)
            XCTAssertEqual(seen.first, "Doc 0")
            XCTAssertEqual(seen.last, "Doc 24")
        }
    }

    func testAllowsSaveFalseDeleteAllDataAndErase() throws {
        try MainActor.assumeIsolated {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-ro-\(UUID().uuidString).store")
            defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + s) } }

            // Write initial row
            do {
                let rw = try ModelContainer(for: Doc.self, configurations: ModelConfiguration(url: url, allowsSave: true))
                rw.mainContext.autosaveEnabled = false
                rw.mainContext.insert(Doc(title: "One"))
                try rw.mainContext.save()
            }

            // Read-only rejects save
            do {
                let ro = try ModelContainer(for: Doc.self, configurations: ModelConfiguration(url: url, allowsSave: false))
                ro.mainContext.autosaveEnabled = false
                XCTAssertEqual(try ro.mainContext.fetchCount(FetchDescriptor<Doc>()), 1)
                ro.mainContext.insert(Doc(title: "Blocked"))
                XCTAssertThrowsError(try ro.mainContext.save()) { error in
                    XCTAssertEqual(error as? SwiftDataError, .storeReadOnly)
                }
            }

            // deleteAllData & erase
            let rw2 = try ModelContainer(for: Doc.self, configurations: ModelConfiguration(url: url))
            XCTAssertEqual(try rw2.mainContext.fetchCount(FetchDescriptor<Doc>()), 1)
            rw2.deleteAllData()
            XCTAssertEqual(try rw2.mainContext.fetchCount(FetchDescriptor<Doc>()), 0)
            try rw2.erase()
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testPersistentIdentifierCodableComparableAndRawRepresentable() throws {
        let a = PersistentIdentifier(entityName: "Doc", rawValue: 1)
        let b = PersistentIdentifier(entityName: "Doc", rawValue: 2)
        XCTAssertLessThan(a, b)

        let encoded = try JSONEncoder().encode(a)
        let decoded = try JSONDecoder().decode(PersistentIdentifier.self, from: encoded)
        XCTAssertEqual(decoded, a)

        let raw = a.rawValue
        let fromRaw = PersistentIdentifier(rawValue: raw)
        XCTAssertEqual(fromRaw, a)
    }

    func testModelActorBackgroundWriteRefreshesMainContext() async throws {
        let container = try ModelContainer(
            for: TenantUser.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let writer = BackgroundWriter(modelContainer: container)
        let savedID = try await writer.addUser(tenant: "bg", email: "worker@atomic.dev")
        let readBack = await writer.readEmail(id: savedID)
        XCTAssertEqual(readBack, "worker@atomic.dev")

        let count = try await MainActor.run {
            try container.mainContext.fetchCount(FetchDescriptor<TenantUser>())
        }
        XCTAssertEqual(count, 1)
    }
}
