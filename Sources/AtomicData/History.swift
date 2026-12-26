// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation

// MARK: - HistoryToken

public protocol HistoryToken: Comparable, Codable, Hashable, Identifiable, Sendable {
    associatedtype TokenType: Codable, Hashable, Sendable
    var tokenValue: TokenType? { get }
}

public struct DefaultHistoryToken: HistoryToken, Comparable, Hashable, Identifiable, Codable, Sendable {
    public typealias TokenType = [String: Int64]

    public var tokenValue: [String: Int64]?

    public var id: Int {
        var hasher = Hasher()
        hasher.combine(tokenValue)
        return hasher.finalize()
    }

    public init(tokenValue: [String: Int64]? = nil) {
        self.tokenValue = tokenValue
    }

    init(storeIdentifier: String, transactionID: Int64) {
        self.tokenValue = [storeIdentifier: transactionID]
    }

    public static func < (lhs: DefaultHistoryToken, rhs: DefaultHistoryToken) -> Bool {
        let lMax = lhs.tokenValue?.values.max() ?? 0
        let rMax = rhs.tokenValue?.values.max() ?? 0
        if lMax != rMax { return lMax < rMax }
        let lKeys = (lhs.tokenValue ?? [:]).keys.sorted()
        let rKeys = (rhs.tokenValue ?? [:]).keys.sorted()
        return lKeys.lexicographicallyPrecedes(rKeys)
    }
}

// MARK: - HistoryTombstone

public struct HistoryTombstone<Model: PersistentModel>: Sequence, @unchecked Sendable {
    public struct Iterator: IteratorProtocol {
        public typealias Element = Any
        private var inner: Dictionary<AnyKeyPath, Any>.Values.Iterator
        init(_ dict: [AnyKeyPath: Any]) {
            self.inner = dict.values.makeIterator()
        }
        public mutating func next() -> Any? {
            inner.next()
        }
    }

    private let values: [AnyKeyPath: Any]

    public init() {
        self.values = [:]
    }

    init(values: [AnyKeyPath: Any]) {
        self.values = values
    }

    public subscript(keyPath: PartialKeyPath<Model>) -> (any Sendable)? {
        guard let raw = values[keyPath] else { return nil }
        return unsafeBitCast(raw, to: (any Sendable).self)
    }

    public func makeIterator() -> Iterator {
        Iterator(values)
    }
}

// MARK: - HistoryInsert / HistoryUpdate / HistoryDelete / HistoryChange

public protocol HistoryInsert<Model>: Sendable {
    associatedtype Model: PersistentModel
    associatedtype TransactionIdentifier: Comparable, Hashable, Sendable
    associatedtype ChangeIdentifier: Comparable, Hashable, Sendable
    var changeIdentifier: ChangeIdentifier { get }
    var transactionIdentifier: TransactionIdentifier { get }
    var changedPersistentIdentifier: PersistentIdentifier { get }
}

public protocol HistoryUpdate<Model>: Sendable {
    associatedtype Model: PersistentModel
    associatedtype TransactionIdentifier: Comparable, Hashable, Sendable
    associatedtype ChangeIdentifier: Comparable, Hashable, Sendable
    typealias PropertyUpdate = PartialKeyPath<Model> & Sendable
    var changeIdentifier: ChangeIdentifier { get }
    var transactionIdentifier: TransactionIdentifier { get }
    var changedPersistentIdentifier: PersistentIdentifier { get }
    var updatedAttributes: [any PartialKeyPath<Model> & Sendable] { get }
}

public protocol HistoryDelete<Model>: Sendable {
    associatedtype Model: PersistentModel
    associatedtype TransactionIdentifier: Comparable, Hashable, Sendable
    associatedtype ChangeIdentifier: Comparable, Hashable, Sendable
    var changeIdentifier: ChangeIdentifier { get }
    var transactionIdentifier: TransactionIdentifier { get }
    var changedPersistentIdentifier: PersistentIdentifier { get }
    var tombstone: HistoryTombstone<Model> { get }
}

public enum HistoryChange: Sendable {
    case insert(any HistoryInsert)
    case update(any HistoryUpdate)
    case delete(any HistoryDelete)

    public var changedPersistentIdentifier: PersistentIdentifier {
        switch self {
        case .insert(let change): return change.changedPersistentIdentifier
        case .update(let change): return change.changedPersistentIdentifier
        case .delete(let change): return change.changedPersistentIdentifier
        }
    }
}

// MARK: - DefaultHistoryInsert / Update / Delete

public struct DefaultHistoryInsert<Model: PersistentModel>: HistoryInsert, Hashable, Sendable {
    public typealias TransactionIdentifier = Int64
    public typealias ChangeIdentifier = Int64

    public let changeIdentifier: Int64
    public let transactionIdentifier: Int64
    public let changedPersistentIdentifier: PersistentIdentifier

    public init(changeIdentifier: Int64, transactionIdentifier: Int64, changedPersistentIdentifier: PersistentIdentifier) {
        self.changeIdentifier = changeIdentifier
        self.transactionIdentifier = transactionIdentifier
        self.changedPersistentIdentifier = changedPersistentIdentifier
    }
}

public struct DefaultHistoryUpdate<Model: PersistentModel>: HistoryUpdate, Hashable, @unchecked Sendable {
    public typealias TransactionIdentifier = Int64
    public typealias ChangeIdentifier = Int64
    public typealias PropertyUpdate = PartialKeyPath<Model> & Sendable

    public let changeIdentifier: Int64
    public let transactionIdentifier: Int64
    public let changedPersistentIdentifier: PersistentIdentifier
    public let updatedAttributes: [any PartialKeyPath<Model> & Sendable]

    public init(
        changeIdentifier: Int64,
        transactionIdentifier: Int64,
        changedPersistentIdentifier: PersistentIdentifier,
        updatedAttributes: [any PartialKeyPath<Model> & Sendable]
    ) {
        self.changeIdentifier = changeIdentifier
        self.transactionIdentifier = transactionIdentifier
        self.changedPersistentIdentifier = changedPersistentIdentifier
        self.updatedAttributes = updatedAttributes
    }

    public static func == (lhs: DefaultHistoryUpdate<Model>, rhs: DefaultHistoryUpdate<Model>) -> Bool {
        lhs.changeIdentifier == rhs.changeIdentifier
            && lhs.transactionIdentifier == rhs.transactionIdentifier
            && lhs.changedPersistentIdentifier == rhs.changedPersistentIdentifier
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(changeIdentifier)
        hasher.combine(transactionIdentifier)
        hasher.combine(changedPersistentIdentifier)
    }
}

public struct DefaultHistoryDelete<Model: PersistentModel>: HistoryDelete, Hashable, @unchecked Sendable {
    public typealias TransactionIdentifier = Int64
    public typealias ChangeIdentifier = Int64

    public let changeIdentifier: Int64
    public let transactionIdentifier: Int64
    public let changedPersistentIdentifier: PersistentIdentifier
    public let tombstone: HistoryTombstone<Model>

    public init(
        changeIdentifier: Int64,
        transactionIdentifier: Int64,
        changedPersistentIdentifier: PersistentIdentifier,
        tombstone: HistoryTombstone<Model> = HistoryTombstone()
    ) {
        self.changeIdentifier = changeIdentifier
        self.transactionIdentifier = transactionIdentifier
        self.changedPersistentIdentifier = changedPersistentIdentifier
        self.tombstone = tombstone
    }

    public static func == (lhs: DefaultHistoryDelete<Model>, rhs: DefaultHistoryDelete<Model>) -> Bool {
        lhs.changeIdentifier == rhs.changeIdentifier
            && lhs.transactionIdentifier == rhs.transactionIdentifier
            && lhs.changedPersistentIdentifier == rhs.changedPersistentIdentifier
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(changeIdentifier)
        hasher.combine(transactionIdentifier)
        hasher.combine(changedPersistentIdentifier)
    }
}

// MARK: - HistoryTransaction & DefaultHistoryTransaction

public protocol HistoryTransaction: Hashable, Identifiable, Sendable {
    associatedtype TokenType: Comparable, Hashable, Identifiable, Sendable
    associatedtype TransactionIdentifier: Comparable, Hashable, Sendable
    var timestamp: Date { get }
    var changes: [HistoryChange] { get }
    var token: TokenType { get }
    var transactionIdentifier: TransactionIdentifier { get }
    var storeIdentifier: String { get }
    var author: String? { get }
}

public struct DefaultHistoryTransaction: HistoryTransaction, Hashable, Identifiable, Sendable {
    public typealias TransactionIdentifier = Int64
    public typealias TokenType = DefaultHistoryToken

    public var id: Int64 { transactionIdentifier }
    public let timestamp: Date
    public let changes: [HistoryChange]
    public let token: DefaultHistoryToken
    public let transactionIdentifier: Int64
    public let storeIdentifier: String
    public let bundleIdentifier: String
    public let processIdentifier: String
    public let author: String?

    public init(
        timestamp: Date,
        changes: [HistoryChange],
        token: DefaultHistoryToken,
        transactionIdentifier: Int64,
        storeIdentifier: String,
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "",
        processIdentifier: String = ProcessInfo.processInfo.processName,
        author: String? = nil
    ) {
        self.timestamp = timestamp
        self.changes = changes
        self.token = token
        self.transactionIdentifier = transactionIdentifier
        self.storeIdentifier = storeIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.processIdentifier = processIdentifier
        self.author = author
    }

    public static func == (lhs: DefaultHistoryTransaction, rhs: DefaultHistoryTransaction) -> Bool {
        lhs.transactionIdentifier == rhs.transactionIdentifier
            && lhs.storeIdentifier == rhs.storeIdentifier
            && lhs.timestamp == rhs.timestamp
            && lhs.author == rhs.author
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(transactionIdentifier)
        hasher.combine(storeIdentifier)
        hasher.combine(timestamp)
        hasher.combine(author)
    }
}

// MARK: - HistoryDescriptor & HistoryProviding

public struct HistoryDescriptor<TransactionType: HistoryTransaction>: @unchecked Sendable {
    public var predicate: Predicate<TransactionType>?
    public var fetchLimit: UInt64
    public var sortBy: [SortDescriptor<TransactionType>]

    public init(predicate: Predicate<TransactionType>? = nil) {
        self.predicate = predicate
        self.fetchLimit = 0
        self.sortBy = []
    }

    public init(predicate: Predicate<TransactionType>? = nil, sortBy: [SortDescriptor<TransactionType>] = []) {
        self.predicate = predicate
        self.fetchLimit = 0
        self.sortBy = sortBy
    }
}

public protocol HistoryProviding {
    associatedtype HistoryType: HistoryTransaction
    static var historyType: HistoryType.Type { get }
    func fetchHistory(_ descriptor: HistoryDescriptor<HistoryType>) throws -> [HistoryType]
    func deleteHistory(_ descriptor: HistoryDescriptor<HistoryType>) throws
}

// MARK: - Internal SQLite History Encoding

struct TombstoneEntry: Codable {
    let column: String
    let type: String
    let intVal: Int64?
    let doubleVal: Double?
    let textVal: String?
    let blobVal: Data?

    init(column: String, value: SQLValue) {
        self.column = column
        switch value {
        case .integer(let v):
            self.type = "i"; self.intVal = v; self.doubleVal = nil; self.textVal = nil; self.blobVal = nil
        case .real(let v):
            self.type = "r"; self.intVal = nil; self.doubleVal = v; self.textVal = nil; self.blobVal = nil
        case .text(let v):
            self.type = "t"; self.intVal = nil; self.doubleVal = nil; self.textVal = v; self.blobVal = nil
        case .blob(let v):
            self.type = "b"; self.intVal = nil; self.doubleVal = nil; self.textVal = nil; self.blobVal = v
        case .null:
            self.type = "n"; self.intVal = nil; self.doubleVal = nil; self.textVal = nil; self.blobVal = nil
        }
    }

    var sqlValue: SQLValue {
        switch type {
        case "i": return .integer(intVal ?? 0)
        case "r": return .real(doubleVal ?? 0)
        case "t": return .text(textVal ?? "")
        case "b": return .blob(blobVal ?? Data())
        default: return .null
        }
    }
}

struct PendingHistoryChangeRecord {
    enum Kind: String { case insert, update, delete }
    let kind: Kind
    let entity: String
    let rowPK: Int64
    let updatedColumns: [String]
    let tombstone: [TombstoneEntry]
}
