// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import AtomicCore
import AtomicUI

// MARK: - SortDescriptor SQL Helper

extension SortDescriptor {
    /// The column-backed property this descriptor sorts on, when SQLite orders it exactly as Swift does.
    var sqlSortKeyPath: AnyKeyPath? {
        guard let keyPath else { return nil }
        let valueType = type(of: keyPath).valueType
        let exact: [Any.Type] = [
            Int.self, Int64.self, Int32.self, Int16.self, Int8.self,
            Double.self, Float.self, Date.self, String.self,
            Int?.self, Int64?.self, Int32?.self, Int16?.self, Int8?.self,
            Double?.self, Float?.self, Date?.self, String?.self,
        ]
        return exact.contains { $0 == valueType } ? keyPath : nil
    }
}

// MARK: - FetchDescriptor

public struct FetchDescriptor<T: PersistentModel>: @unchecked Sendable {
    public var predicate: Predicate<T>?
    public var filter: ((T) -> Bool)?
    public var sortBy: [SortDescriptor<T>]
    public var fetchLimit: Int?
    public var fetchOffset: Int?
    public var includePendingChanges: Bool
    public var propertiesToFetch: [PartialKeyPath<T>]
    public var relationshipKeyPathsForPrefetching: [PartialKeyPath<T>]

    public init(predicate: Predicate<T>? = nil, sortBy: [SortDescriptor<T>] = []) {
        self.predicate = predicate
        self.filter = nil
        self.sortBy = sortBy
        self.fetchLimit = nil
        self.fetchOffset = nil
        self.includePendingChanges = true
        self.propertiesToFetch = []
        self.relationshipKeyPathsForPrefetching = []
    }

    public init(filter: @escaping (T) -> Bool, sortBy: [SortDescriptor<T>] = []) {
        self.predicate = nil
        self.filter = filter
        self.sortBy = sortBy
        self.fetchLimit = nil
        self.fetchOffset = nil
        self.includePendingChanges = true
        self.propertiesToFetch = []
        self.relationshipKeyPathsForPrefetching = []
    }
}

// MARK: - FetchResultsCollection

/// Random-access collection returned by batched `ModelContext.fetch(_:batchSize:)` and `fetchIdentifiers(_:batchSize:)`.
public struct FetchResultsCollection<Element>: RandomAccessCollection, @unchecked Sendable {
    private let elements: [Element]

    init(_ elements: [Element]) {
        self.elements = elements
    }

    public var startIndex: Int { elements.startIndex }
    public var endIndex: Int { elements.endIndex }
    public var count: Int { elements.count }
    public var isEmpty: Bool { elements.isEmpty }

    public subscript(position: Int) -> Element {
        elements[position]
    }
}

// MARK: - @Query Property Wrapper (Native SwiftData + SwiftUI API)

@propertyWrapper
public struct Query<Element: PersistentModel>: DynamicProperty {
    @Environment(\.modelContextIfAny) private var environmentContext
    private let descriptor: FetchDescriptor<Element>
    private let animation: Animation?
    private let explicitTransaction: Transaction?
    private final class ErrorBox: @unchecked Sendable { var error: Error? }
    private let errorBox = ErrorBox()

    public init(_ descriptor: FetchDescriptor<Element>, animation: Animation = .default) {
        self.descriptor = descriptor
        self.animation = animation
        self.explicitTransaction = nil
    }

    public init(_ descriptor: FetchDescriptor<Element>, transaction: Transaction) {
        self.descriptor = descriptor
        self.animation = transaction.animation
        self.explicitTransaction = transaction
    }

    public init(
        filter: Predicate<Element>? = nil,
        sort: [SortDescriptor<Element>] = [],
        animation: Animation = .default
    ) {
        self.descriptor = FetchDescriptor(predicate: filter, sortBy: sort)
        self.animation = animation
        self.explicitTransaction = nil
    }

    public init(
        filter: Predicate<Element>? = nil,
        sort: [SortDescriptor<Element>] = [],
        transaction: Transaction
    ) {
        self.descriptor = FetchDescriptor(predicate: filter, sortBy: sort)
        self.animation = transaction.animation
        self.explicitTransaction = transaction
    }

    public init<Value: Comparable>(
        filter: Predicate<Element>? = nil,
        sort keyPath: KeyPath<Element, Value>,
        order: Foundation.SortOrder = .forward,
        animation: Animation = .default
    ) {
        self.descriptor = FetchDescriptor(predicate: filter, sortBy: [SortDescriptor(keyPath, order: order)])
        self.animation = animation
        self.explicitTransaction = nil
    }

    public init<Value: Comparable>(
        filter: Predicate<Element>? = nil,
        sort keyPath: KeyPath<Element, Value?>,
        order: Foundation.SortOrder = .forward,
        animation: Animation = .default
    ) {
        self.descriptor = FetchDescriptor(predicate: filter, sortBy: [SortDescriptor(keyPath, order: order)])
        self.animation = animation
        self.explicitTransaction = nil
    }

    public init(
        filter: Predicate<Element>? = nil,
        sort keyPath: KeyPath<Element, String>,
        order: Foundation.SortOrder = .forward,
        animation: Animation = .default
    ) {
        self.descriptor = FetchDescriptor(predicate: filter, sortBy: [SortDescriptor(keyPath, order: order)])
        self.animation = animation
        self.explicitTransaction = nil
    }

    public init(
        filter: Predicate<Element>? = nil,
        sort keyPath: KeyPath<Element, String?>,
        order: Foundation.SortOrder = .forward,
        animation: Animation = .default
    ) {
        self.descriptor = FetchDescriptor(predicate: filter, sortBy: [SortDescriptor(keyPath, order: order)])
        self.animation = animation
        self.explicitTransaction = nil
    }

    public init<Value: Comparable>(
        filter: Predicate<Element>? = nil,
        sort keyPath: KeyPath<Element, Value>,
        order: Foundation.SortOrder = .forward,
        transaction: Transaction
    ) {
        self.descriptor = FetchDescriptor(predicate: filter, sortBy: [SortDescriptor(keyPath, order: order)])
        self.animation = transaction.animation
        self.explicitTransaction = transaction
    }

    public init<Value: Comparable>(
        filter: Predicate<Element>? = nil,
        sort keyPath: KeyPath<Element, Value?>,
        order: Foundation.SortOrder = .forward,
        transaction: Transaction
    ) {
        self.descriptor = FetchDescriptor(predicate: filter, sortBy: [SortDescriptor(keyPath, order: order)])
        self.animation = transaction.animation
        self.explicitTransaction = transaction
    }

    public init(
        filter: @escaping (Element) -> Bool,
        sort: [SortDescriptor<Element>] = [],
        animation: Animation? = nil
    ) {
        self.descriptor = FetchDescriptor(filter: filter, sortBy: sort)
        self.animation = animation
        self.explicitTransaction = nil
    }

    public var wrappedValue: [Element] {
        guard let context = environmentContext else {
            fatalError("AtomicData: @Query needs a .modelContainer(...) or .modelContext(...) on the scene or an ancestor view.")
        }
        context.setQueryAnimation(animation)
        do {
            errorBox.error = nil
            return try context.fetch(descriptor)
        } catch {
            errorBox.error = error
            print("AtomicData: @Query failed: \(error)")
            return []
        }
    }

    public var fetchError: Error? { errorBox.error }
    public var modelContext: ModelContext? { environmentContext }
}

// MARK: - Localized String-Aware SortDescriptor Ordering

extension Array {
    /// Whether `a` sorts before `b` under these descriptors. Text is compared using `localizedStandard`
    /// ("Tarea 2" before "Tarea 10"), matching Apple's SwiftData and SQLite's `SWIFT_LOCALIZED` collation.
    func inOrder<T>(_ a: T, _ b: T) -> Bool where Element == SortDescriptor<T> {
        for descriptor in self {
            var result = descriptor.compare(a, b)
            if let keyPath = descriptor.keyPath {
                let valueType = type(of: keyPath).valueType
                if valueType == String.self || valueType == String?.self {
                    let x = a[keyPath: keyPath] as? String
                    let y = b[keyPath: keyPath] as? String
                    let ascending: ComparisonResult
                    switch (x, y) {
                    case (nil, nil): ascending = .orderedSame
                    case (nil, _): ascending = .orderedAscending
                    case (_, nil): ascending = .orderedDescending
                    case let (x?, y?): ascending = x.localizedStandardCompare(y)
                    }
                    result = ascending
                    if descriptor.order == .reverse {
                        result = result == .orderedAscending ? .orderedDescending
                            : result == .orderedDescending ? .orderedAscending : .orderedSame
                    }
                }
            }
            if result != .orderedSame { return result == .orderedAscending }
        }
        return false
    }
}
