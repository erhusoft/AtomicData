// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

// Measures inserts and queries at several table sizes, comparing a query SQLite answers (`#Predicate`) with
// the same query done in Swift (`filter:` closure, which must build every model first).
//
//   swift run -c release AtomicDataBenchmark [rows ...]      (default: 1000 10000 100000)

import Foundation
import AtomicData

@Model
final class Row {
    var name: String = ""
    var value: Int = 0
    var payload: String = ""

    init(_ index: Int, payload: String) {
        self.name = "row-\(index)"
        self.value = index
        self.payload = payload
    }
}

func seconds<T>(_ body: () throws -> T) rethrows -> (T, Double) {
    let start = ContinuousClock.now
    let result = try body()
    let d = start.duration(to: .now)
    return (result, Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18)
}

func ms(_ s: Double) -> String { String(format: "%.1f ms", s * 1000) }

let sizes = CommandLine.arguments.dropFirst().compactMap(Int.init)
let payload = String(repeating: "x", count: 256)

print("| rows | insert+save | WHERE 1% closure | WHERE 1% Predicate | ORDER BY+LIMIT 100 | COUNT closure | COUNT Predicate |")
print("|---:|---:|---:|---:|---:|---:|---:|")

for n in (sizes.isEmpty ? [1_000, 10_000, 100_000] : sizes) {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("atomicdata-bench-\(UUID().uuidString).sqlite")
    defer { for suffix in ["", "-journal", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }

    var container: ModelContainer? = try ModelContainer(for: Row.self, configurations: ModelConfiguration(url: url))
    let writer = ModelContext(container!)
    writer.autosaveEnabled = false
    let (_, insertTime) = try seconds {
        for i in 0..<n { writer.insert(Row(i, payload: payload)) }
        try writer.save()
    }
    container = nil

    let threshold = n - max(n / 100, 1)

    func freshContext() throws -> (ModelContainer, ModelContext) {
        let c = try ModelContainer(for: Row.self, configurations: ModelConfiguration(url: url))
        let ctx = ModelContext(c)
        ctx.autosaveEnabled = false
        return (c, ctx)
    }

    var closureFetch = 0.0, predicateFetch = 0.0, ordered = 0.0, closureCount = 0.0, predicateCount = 0.0
    do {
        let (c, ctx) = try freshContext(); _ = c
        let (rows, t) = try seconds { try ctx.fetch(FetchDescriptor<Row>(filter: { $0.value >= threshold })) }
        closureFetch = t; precondition(rows.count == n - threshold)
    }
    do {
        let (c, ctx) = try freshContext(); _ = c
        let (rows, t) = try seconds { try ctx.fetch(FetchDescriptor<Row>(predicate: #Predicate { $0.value >= threshold })) }
        predicateFetch = t; precondition(rows.count == n - threshold)
    }
    do {
        let (c, ctx) = try freshContext(); _ = c
        var d = FetchDescriptor<Row>(sortBy: [SortDescriptor(\Row.value, order: .reverse)])
        d.fetchLimit = 100
        let (rows, t) = try seconds { try ctx.fetch(d) }
        ordered = t; precondition(rows.count == min(100, n))
    }
    do {
        let (c, ctx) = try freshContext(); _ = c
        let (k, t) = try seconds { try ctx.fetchCount(FetchDescriptor<Row>(filter: { $0.value >= threshold })) }
        closureCount = t; precondition(k == n - threshold)
    }
    do {
        let (c, ctx) = try freshContext(); _ = c
        let (k, t) = try seconds { try ctx.fetchCount(FetchDescriptor<Row>(predicate: #Predicate { $0.value >= threshold })) }
        predicateCount = t; precondition(k == n - threshold)
    }
    print("| \(n) | \(ms(insertTime)) | \(ms(closureFetch)) | \(ms(predicateFetch)) | \(ms(ordered)) | \(ms(closureCount)) | \(ms(predicateCount)) |")
}
