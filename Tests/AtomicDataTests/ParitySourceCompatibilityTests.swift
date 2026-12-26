// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0
//
// Identical source code compiled against AtomicData+AtomicUI in this package,
// and verified via `swiftc -typecheck` against Apple's native SwiftData+SwiftUI on macOS 15.

import Foundation
import XCTest
#if NATIVE_SWIFTDATA_CHECK
import SwiftData
import SwiftUI
#else
import AtomicData
import AtomicUI
#endif

@Model
final class ParityFolder {
    @Attribute(.unique) var name: String
    @Relationship(deleteRule: .cascade, inverse: \ParityNote.folder) var notes: [ParityNote] = []
    @Transient var cachedCount: Int = 0

    init(name: String) {
        self.name = name
    }
}

@Model
final class ParityNote {
    #Unique<ParityNote>([\.slug, \.locale])
    #Index<ParityNote>([\.title, \.createdAt])

    var slug: String
    var locale: String
    var title: String
    var body: String = ""
    var tags: [String] = []
    var createdAt: Date = Date()
    var folder: ParityFolder?

    init(slug: String, locale: String = "en", title: String, folder: ParityFolder? = nil) {
        self.slug = slug
        self.locale = locale
        self.title = title
        self.folder = folder
    }
}

enum ParitySchemaV1: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(1, 0, 0) }
    static var models: [any PersistentModel.Type] { [ParityFolder.self, ParityNote.self] }
}

enum ParityMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [ParitySchemaV1.self] }
    static var stages: [MigrationStage] { [] }
}

@ModelActor
actor ParityBackgroundActor {
    func insertNote(slug: String, title: String) throws -> PersistentIdentifier {
        let note = ParityNote(slug: slug, title: title)
        modelContext.insert(note)
        try modelContext.save()
        return note.persistentModelID
    }
}

struct ParityNotesView: View {
    @Environment(\.modelContext) private var context
    @Query(
        filter: #Predicate<ParityNote> { !$0.title.isEmpty },
        sort: \ParityNote.title,
        order: .forward
    ) private var notes: [ParityNote]

    var body: some View {
        VStack {
            ForEach(notes) { note in
                Text(note.title)
            }
            Button("Add") {
                context.insert(ParityNote(slug: UUID().uuidString, title: "New"))
                try? context.save()
            }
        }
    }
}

final class ParitySourceCompatibilityTests: XCTestCase {
    func testIdenticalNativeSwiftDataSourceRunsEndToEnd() throws {
        try MainActor.assumeIsolated {
            let config = ModelConfiguration(isStoredInMemoryOnly: true)
            let container = try ModelContainer(
                for: ParityFolder.self, ParityNote.self,
                migrationPlan: ParityMigrationPlan.self,
                configurations: config
            )
            let ctx = container.mainContext
            let folder = ParityFolder(name: "Work")
            let note = ParityNote(slug: "n1", title: "Alpha", folder: folder)
            note.tags = ["swiftdata", "parity"]
            ctx.insert(folder)
            ctx.insert(note)
            try ctx.save()

            let desc = FetchDescriptor<ParityNote>(
                predicate: #Predicate { $0.title == "Alpha" },
                sortBy: [SortDescriptor(\ParityNote.createdAt)]
            )
            let fetched = try ctx.fetch(desc)
            XCTAssertEqual(fetched.count, 1)
            XCTAssertEqual(fetched[0].folder?.name, "Work")
            XCTAssertEqual(fetched[0].tags, ["swiftdata", "parity"])
            XCTAssertEqual(try ctx.fetchCount(desc), 1)
            let ids = try ctx.fetchIdentifiers(desc)
            XCTAssertEqual(ids.count, 1)
            let resolved = ctx.model(for: ids[0]) as? ParityNote
            XCTAssertEqual(resolved?.slug, "n1")

            let history = try ctx.fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>())
            XCTAssertFalse(history.isEmpty)
        }
    }
}
