// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest
@testable import AtomicData

private enum Level: String { case low, high }
private enum Rank: Int { case first = 1, second }
private struct Config: Codable, Equatable { var theme: String; var sizes: [Int] }

@Model
private final class Sample {
    var uuid: UUID = UUID()
    var link: URL = URL(string: "https://example.com")!
    var price: Decimal = Decimal(0)
    var level: Level = Level.low
    var rank: Rank = Rank.first
    var config: Config = Config(theme: "", sizes: [])
    var tags: [String] = []
    var optId: UUID? = nil
    var optLink: URL? = nil
    var optPrice: Decimal? = nil
    var optLevel: Level? = nil
    var optConfig: Config? = nil
}

final class PersistentTypesTests: XCTestCase {
    private func roundTrip(_ make: (Sample) -> Void, check: (Sample) -> Void) throws {
        try MainActor.assumeIsolated {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-types-\(UUID().uuidString).store")
            defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + s) } }
            do {
                let container = try ModelContainer(for: Sample.self, configurations: ModelConfiguration(url: url))
                container.mainContext.autosaveEnabled = false
                let sample = Sample()
                make(sample)
                container.mainContext.insert(sample)
                try container.mainContext.save()
            }
            let reopened = try ModelContainer(for: Sample.self, configurations: ModelConfiguration(url: url))
            let rows = try reopened.mainContext.fetch(FetchDescriptor<Sample>())
            XCTAssertEqual(rows.count, 1)
            check(rows[0])
        }
    }

    private let fixedID = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!

    func testValuesSurviveSavingAndReopening() throws {
        try roundTrip({ s in
            s.uuid = self.fixedID
            s.link = URL(string: "https://example.com/a?b=c#d")!
            s.price = Decimal(string: "12345.6789")!
            s.level = .high
            s.rank = .second
            s.config = Config(theme: "dark", sizes: [1, 2, 3])
            s.tags = ["swift", "atomic"]
            s.optId = self.fixedID
            s.optLink = URL(string: "file:///tmp/x")
            s.optPrice = Decimal(string: "-0.05")
            s.optLevel = .high
            s.optConfig = Config(theme: "x", sizes: [])
        }, check: { s in
            XCTAssertEqual(s.uuid, self.fixedID)
            XCTAssertEqual(s.link.absoluteString, "https://example.com/a?b=c#d")
            XCTAssertEqual(s.price, Decimal(string: "12345.6789"))
            XCTAssertEqual(s.level, .high)
            XCTAssertEqual(s.rank, .second)
            XCTAssertEqual(s.config, Config(theme: "dark", sizes: [1, 2, 3]))
            XCTAssertEqual(s.tags, ["swift", "atomic"])
            XCTAssertEqual(s.optId, self.fixedID)
            XCTAssertEqual(s.optLink?.absoluteString, "file:///tmp/x")
            XCTAssertEqual(s.optPrice, Decimal(string: "-0.05"))
            XCTAssertEqual(s.optLevel, .high)
            XCTAssertEqual(s.optConfig, Config(theme: "x", sizes: []))
        })
    }

    func testNilOptionalsStayNil() throws {
        try roundTrip({ _ in }, check: { s in
            XCTAssertNil(s.optId)
            XCTAssertNil(s.optLink)
            XCTAssertNil(s.optPrice)
            XCTAssertNil(s.optLevel)
            XCTAssertNil(s.optConfig)
        })
    }

    func testCorruptCodableStorageThrowsInsteadOfLoadingGarbage() throws {
        try MainActor.assumeIsolated {
            let container = try ModelContainer(for: Sample.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            container.mainContext.autosaveEnabled = false
            container.mainContext.insert(Sample())
            try container.mainContext.save()
            let reader = ModelContext(container)
            reader.autosaveEnabled = false
            try container.database.execute("UPDATE \"Sample\" SET \"config\" = x'DEADBEEF'")
            XCTAssertThrowsError(try reader.fetch(FetchDescriptor<Sample>()))
        }
    }

    func testMalformedScalarValuesThrowInsteadOfInventingData() throws {
        try MainActor.assumeIsolated {
            for (column, bad) in [("uuid", "not-a-uuid"), ("price", "abc"), ("level", "nonsense"), ("link", "http://[bad")] {
                let container = try ModelContainer(for: Sample.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
                container.mainContext.autosaveEnabled = false
                container.mainContext.insert(Sample())
                try container.mainContext.save()
                try container.database.execute("UPDATE \"Sample\" SET \"\(column)\" = '\(bad)'")
                XCTAssertThrowsError(try ModelContext(container).fetch(FetchDescriptor<Sample>()),
                                     "corrupt \(column) should not load silently")
            }
        }
    }
}
