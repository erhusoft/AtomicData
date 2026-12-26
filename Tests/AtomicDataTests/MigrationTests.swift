// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest
@testable import AtomicData

private enum MigSchemaV1: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(1, 0, 0) }
    static var models: [any PersistentModel.Type] { [MigPerson.self] }

    @Model
    final class MigPerson {
        var name: String = ""
        var nick: String = ""

        init(_ name: String, nick: String) {
            self.name = name
            self.nick = nick
        }
    }
}

private enum MigSchemaV2: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(2, 0, 0) }
    static var models: [any PersistentModel.Type] { [MigPerson.self] }

    @Model
    final class MigPerson {
        var name: String = ""
        @Attribute(originalName: "nick") var handle: String = ""
        var age: Int = 7

        init(_ name: String, handle: String, age: Int = 7) {
            self.name = name
            self.handle = handle
            self.age = age
        }
    }
}

private enum LightweightPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [MigSchemaV1.self, MigSchemaV2.self] }
    static var stages: [MigrationStage] {
        [.lightweight(fromVersion: MigSchemaV1.self, toVersion: MigSchemaV2.self)]
    }
}

private enum CustomPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [MigSchemaV1.self, MigSchemaV2.self] }
    static var stages: [MigrationStage] {
        [
            .custom(
                fromVersion: MigSchemaV1.self,
                toVersion: MigSchemaV2.self,
                willMigrate: { context in
                    let people = try context.fetch(FetchDescriptor<MigSchemaV1.MigPerson>())
                    for p in people { p.name = p.name.uppercased() }
                    try context.save()
                },
                didMigrate: { context in
                    let people = try context.fetch(FetchDescriptor<MigSchemaV2.MigPerson>())
                    for p in people { p.age = 30 }
                    try context.save()
                }
            )
        ]
    }
}

private enum MissingStagePlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [MigSchemaV1.self, MigSchemaV2.self] }
    static var stages: [MigrationStage] { [] }
}

private enum GuardPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [MigSchemaV1.self, MigSchemaV2.self] }
    static var stages: [MigrationStage] {
        [
            .custom(
                fromVersion: MigSchemaV1.self,
                toVersion: MigSchemaV2.self,
                willMigrate: { context in
                    let people = try context.fetch(FetchDescriptor<MigSchemaV1.MigPerson>())
                    for p in people { p.name = "MIGRATED" }
                    try context.save()
                }
            )
        ]
    }
}

final class MigrationTests: XCTestCase {
    private func cleanup(_ url: URL) {
        for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + s) }
    }

    private func makeV1Store(at url: URL) throws {
        try MainActor.assumeIsolated {
            let v1 = try ModelContainer(for: MigSchemaV1.MigPerson.self, configurations: ModelConfiguration(url: url))
            v1.mainContext.autosaveEnabled = false
            v1.mainContext.insert(MigSchemaV1.MigPerson("Ana", nick: "anita"))
            v1.mainContext.insert(MigSchemaV1.MigPerson("Luis", nick: "lu"))
            try v1.mainContext.save()
        }
    }

    func testLightweightMigrationKeepsDataAddsAndRenamesColumns() throws {
        try MainActor.assumeIsolated {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-mig-\(UUID().uuidString).store")
            defer { cleanup(url) }
            try makeV1Store(at: url)

            for _ in 0..<2 {
                let migrated = try ModelContainer(
                    for: MigSchemaV2.MigPerson.self,
                    migrationPlan: LightweightPlan.self,
                    configurations: ModelConfiguration(url: url)
                )
                migrated.mainContext.autosaveEnabled = false
                let rows = try migrated.mainContext.fetch(FetchDescriptor<MigSchemaV2.MigPerson>(sortBy: [SortDescriptor(\.name)]))
                XCTAssertEqual(rows.map(\.name), ["Ana", "Luis"])
                XCTAssertEqual(rows.map(\.handle), ["anita", "lu"], "renamed column should keep its data")
                XCTAssertEqual(rows.map(\.age), [0, 0], "added column should load without error")
            }
        }
    }

    func testCustomStageRunsWillAndDidMigrateWithRealModelContexts() throws {
        try MainActor.assumeIsolated {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-mig-\(UUID().uuidString).store")
            defer { cleanup(url) }
            try makeV1Store(at: url)

            let migrated = try ModelContainer(
                for: MigSchemaV2.MigPerson.self,
                migrationPlan: CustomPlan.self,
                configurations: ModelConfiguration(url: url)
            )
            let rows = try migrated.mainContext.fetch(FetchDescriptor<MigSchemaV2.MigPerson>(sortBy: [SortDescriptor(\.name)]))
            XCTAssertEqual(rows.map(\.name), ["ANA", "LUIS"])
            XCTAssertEqual(rows.map(\.age), [30, 30])
            XCTAssertEqual(rows.map(\.handle), ["anita", "lu"])
        }
    }

    func testMissingStageFailsClearly() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-mig-\(UUID().uuidString).store")
        defer { cleanup(url) }
        try makeV1Store(at: url)
        XCTAssertThrowsError(try ModelContainer(
            for: MigSchemaV2.MigPerson.self,
            migrationPlan: MissingStagePlan.self,
            configurations: ModelConfiguration(url: url)
        ))
    }

    func testUnversionedStoreWithV2ShapeIsNotMigratedAgain() throws {
        try MainActor.assumeIsolated {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-mig-\(UUID().uuidString).store")
            defer { cleanup(url) }
            do {
                let plain = try ModelContainer(for: MigSchemaV2.MigPerson.self, configurations: ModelConfiguration(url: url))
                plain.mainContext.autosaveEnabled = false
                plain.mainContext.insert(MigSchemaV2.MigPerson("Ana", handle: "a", age: 5))
                try plain.mainContext.save()
            }
            let container = try ModelContainer(
                for: MigSchemaV2.MigPerson.self,
                migrationPlan: GuardPlan.self,
                configurations: ModelConfiguration(url: url)
            )
            XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<MigSchemaV2.MigPerson>()).map(\.name), ["Ana"],
                           "a store that already has the v2 columns must not run the 1->2 stage")
        }
    }
}
