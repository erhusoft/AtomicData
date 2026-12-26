// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

// Browses tens of thousands of rows stored in SQLite, one page at a time.
// Run it with `swift run -c release AtomicDataScaleDemo`.
import Foundation
import AtomicData
import AtomicUI

enum ProductStatus: Int {
    case active = 1
    case discontinued = 2
}

struct ProductMetadata: Codable {
    var supplier: String
    var tags: [String]
}

@Model
final class Product {
    @Attribute(.unique) var code: String = ""
    @Transient var isSelected: Bool = false
    var name: String = ""
    var category: String = ""
    var status: ProductStatus? = .active
    var metadata: ProductMetadata = ProductMetadata(supplier: "Atomic", tags: ["catalog", "demo"])
    var checkpoints: [Int] = []
    var optionalMetadata: ProductMetadata? = nil
    var quantity: Int = 0
    var price: Double = 0.0
    var active: Bool = true

    init(_ index: Int) {
        let categories = ["Tools", "Garden", "Kitchen", "Office", "Toys", "Sports"]
        code = "P" + String(format: "%06d", index)
        name = "Product \(index) \(categories[index % categories.count].lowercased())"
        category = categories[index % categories.count]
        quantity = (index * 37) % 1000
        price = Double((index * 53) % 10_000) / 100
        active = index % 7 != 0
    }
}

@main
struct ScaleDemoApp: App {
    var body: some Scene {
        WindowGroup("AtomicData · scale") { ScaleDemo() }
            .defaultSize(width: 760, height: 780)
            .defaultPosition(.center)
            .modelContainer(for: Product.self, inMemory: true, isAutosaveEnabled: false)
    }
}

struct ScaleDemo: View {
    @Environment(\.modelContext) private var context
    @State private var page = 0
    @State private var search = ""
    @State private var prepareSeconds: Double?
    @State private var preparing = false
    @State private var preparedCount = 0
    @State private var preparationTarget = 0
    @State private var preparationStart: ContinuousClock.Instant?
    @State private var preparationError: String?

    private let pageSize = 40
    private let preparationBatchSize = 500

    private func seconds<T>(_ body: () throws -> T) rethrows -> (T, Double) {
        let start = ContinuousClock.now
        let value = try body()
        let d = start.duration(to: .now)
        return (value, Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18)
    }

    private func descriptor() -> FetchDescriptor<Product> {
        let q = search
        var desc = FetchDescriptor<Product>(
            predicate: q.isEmpty ? nil : #Predicate<Product> { $0.name.contains(q) },
            sortBy: [SortDescriptor(\Product.quantity, order: .reverse)]
        )
        desc.includePendingChanges = true
        return desc
    }

    private func prepare(_ count: Int) {
        guard !preparing else { return }
        preparing = true
        preparedCount = 0
        preparationTarget = count
        preparationStart = .now
        preparationError = nil
        page = 0
        prepareNextBatch()
    }

    private func prepareNextBatch() {
        guard preparing else { return }
        let end = min(preparedCount + preparationBatchSize, preparationTarget)
        do {
            for idx in preparedCount..<end {
                context.insert(Product(idx))
            }
            try context.save()
            preparedCount = end
            if end == preparationTarget {
                if let start = preparationStart {
                    let duration = start.duration(to: .now)
                    prepareSeconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
                }
                preparing = false
            } else {
                DispatchQueue.main.async { prepareNextBatch() }
            }
        } catch {
            preparationError = error.localizedDescription
            preparing = false
        }
    }

    var body: some View {
        let all = descriptor()
        let (total, countTime) = seconds { (try? context.fetchCount(all)) ?? 0 }
        var paged = all
        paged.fetchLimit = pageSize
        paged.fetchOffset = page * pageSize
        let (rows, fetchTime) = seconds { (try? context.fetch(paged)) ?? [] }
        let pages = max((total + pageSize - 1) / pageSize, 1)

        return VStack(alignment: .leading, spacing: 8) {
            Text("Products").font(.title)
            HStack {
                Button("Create 10,000") { prepare(10_000) }.disabled(total > 0 || !search.isEmpty || preparing)
                Button("Create 100,000") { prepare(100_000) }.disabled(total > 0 || !search.isEmpty || preparing)
                if let prepareSeconds { Text(String(format: "created in %.2f s", prepareSeconds)).foregroundStyle(.secondary) }
            }
            if preparing { Text("Creating products: \(preparedCount) / \(preparationTarget)") }
            if let preparationError { Text("Could not create products: \(preparationError)") }
            TextField("Search by name", text: $search)
            HStack {
                Button("Previous") { page = max(page - 1, 0) }.disabled(page == 0)
                Text("Page \(page + 1) of \(pages) · \(total) rows")
                Button("Next") { page = min(page + 1, pages - 1) }.disabled(page >= pages - 1)
            }
            Text(String(format: "page %.1f ms · count %.1f ms", fetchTime * 1000, countTime * 1000)).foregroundStyle(.secondary)
            ForEach(rows) { product in
                HStack {
                    Text(product.code)
                    Text(product.name)
                    Spacer()
                    Text("\(product.quantity) pcs")
                    Text(String(format: "%.2f", product.price))
                }
            }
            Spacer()
        }
        .padding(14)
    }
}
