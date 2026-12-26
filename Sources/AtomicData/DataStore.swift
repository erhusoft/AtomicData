// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation

// MARK: - EditingState & BackingData

public struct EditingState: Hashable, Identifiable, Sendable {
    public let id: UUID
    public var author: String?

    public init(id: UUID = UUID(), author: String? = nil) {
        self.id = id
        self.author = author
    }
}

public protocol BackingData<Model>: AnyObject {
    associatedtype Model: PersistentModel
    var persistentModelID: PersistentIdentifier { get }
    func getValue<Value>(forKey keyPath: KeyPath<Model, Value>) -> Value
    func setValue<Value>(forKey keyPath: ReferenceWritableKeyPath<Model, Value>, to newValue: Value)
}

public final class DefaultBackingData<Model: PersistentModel>: BackingData {
    let instance: Model
    public var persistentModelID: PersistentIdentifier { instance.persistentModelID }

    public init(for model: Model) {
        self.instance = model
    }

    public func getValue<Value>(forKey keyPath: KeyPath<Model, Value>) -> Value {
        instance[keyPath: keyPath]
    }

    public func setValue<Value>(forKey keyPath: ReferenceWritableKeyPath<Model, Value>, to newValue: Value) {
        instance[keyPath: keyPath] = newValue
    }
}

// MARK: - DataStore Protocols & Types (Native SwiftData macOS 15 API)

public enum DataStoreError: Error, Hashable, Sendable {
    case unsupportedFeature
    case preferInMemoryFilter
    case preferInMemorySort
    case invalidPredicate
}

public protocol DataStoreConfiguration: Hashable {
    associatedtype Store: DataStore where Self == Self.Store.Configuration
    var name: String { get }
    var schema: Schema? { get set }
    func validate() throws
}

public typealias DataStoreSnapshotValue = Codable & Sendable

public enum DataStoreSnapshotCodingKey: CodingKey, Hashable {
    case persistentIdentifier
    case modeledProperty(String)

    public var stringValue: String {
        switch self {
        case .persistentIdentifier: return "persistentIdentifier"
        case .modeledProperty(let name): return name
        }
    }

    public init?(stringValue: String) {
        if stringValue == "persistentIdentifier" {
            self = .persistentIdentifier
        } else {
            self = .modeledProperty(stringValue)
        }
    }

    public var intValue: Int? { nil }
    public init?(intValue: Int) { nil }
}

public protocol DataStoreSnapshot: Codable, Sendable {
    var persistentIdentifier: PersistentIdentifier { get }
    init(from: any BackingData, relatedBackingDatas: inout [PersistentIdentifier: any BackingData])
    func copy(
        persistentIdentifier: PersistentIdentifier,
        remappedIdentifiers: [PersistentIdentifier: PersistentIdentifier]?
    ) -> Self
}

public struct DefaultSnapshot: DataStoreSnapshot, @unchecked Sendable {
    public let persistentIdentifier: PersistentIdentifier
    private let properties: [String: Data]

    public init(
        persistentIdentifier: PersistentIdentifier,
        properties: [String: Data] = [:]
    ) {
        self.persistentIdentifier = persistentIdentifier
        self.properties = properties
    }

    public init(
        from backingData: any BackingData,
        relatedBackingDatas: inout [PersistentIdentifier: any BackingData]
    ) {
        _ = relatedBackingDatas
        self.persistentIdentifier = backingData.persistentModelID
        self.properties = [:]
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.persistentIdentifier = try c.decode(PersistentIdentifier.self, forKey: .persistentIdentifier)
        self.properties = try c.decodeIfPresent([String: Data].self, forKey: .properties) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(persistentIdentifier, forKey: .persistentIdentifier)
        try c.encode(properties, forKey: .properties)
    }

    public func copy(
        persistentIdentifier: PersistentIdentifier,
        remappedIdentifiers: [PersistentIdentifier: PersistentIdentifier]? = [:]
    ) -> DefaultSnapshot {
        _ = remappedIdentifiers
        return DefaultSnapshot(persistentIdentifier: persistentIdentifier, properties: properties)
    }

    private enum CodingKeys: String, CodingKey {
        case persistentIdentifier, properties
    }
}

public struct DataStoreFetchRequest<T: PersistentModel>: Sendable {
    public let editingState: EditingState
    public let descriptor: FetchDescriptor<T>

    public init(descriptor: FetchDescriptor<T>, editingState: EditingState = EditingState()) {
        self.descriptor = descriptor
        self.editingState = editingState
    }
}

public struct DataStoreFetchResult<ModelType: PersistentModel, SnapshotType: DataStoreSnapshot>: Sendable {
    public let descriptor: FetchDescriptor<ModelType>
    public let fetchedSnapshots: [SnapshotType]
    public let relatedSnapshots: [PersistentIdentifier: SnapshotType]

    public init(
        descriptor: FetchDescriptor<ModelType>,
        fetchedSnapshots: [SnapshotType],
        relatedSnapshots: [PersistentIdentifier: SnapshotType] = [:]
    ) {
        self.descriptor = descriptor
        self.fetchedSnapshots = fetchedSnapshots
        self.relatedSnapshots = relatedSnapshots
    }
}

public struct DataStoreSaveChangesRequest<SnapshotType: DataStoreSnapshot>: Sendable {
    public let inserted: [SnapshotType]
    public let updated: [SnapshotType]
    public let deleted: [SnapshotType]
    public let editingState: EditingState

    public init(
        inserted: [SnapshotType] = [],
        updated: [SnapshotType] = [],
        deleted: [SnapshotType] = [],
        editingState: EditingState = EditingState()
    ) {
        self.inserted = inserted
        self.updated = updated
        self.deleted = deleted
        self.editingState = editingState
    }
}

public final class DataStoreSaveChangesResult<T: DataStoreSnapshot>: @unchecked Sendable {
    public let remappedIdentifiers: [PersistentIdentifier: PersistentIdentifier]
    public let storeIdentifier: String
    public let snapshotsToReregister: [PersistentIdentifier: T]

    public init(
        for storeIdentifier: String,
        remappedIdentifiers: [PersistentIdentifier: PersistentIdentifier] = [:],
        snapshotsToReregister: [PersistentIdentifier: T] = [:]
    ) {
        self.storeIdentifier = storeIdentifier
        self.remappedIdentifiers = remappedIdentifiers
        self.snapshotsToReregister = snapshotsToReregister
    }
}

public struct DataStoreBatchDeleteRequest<T: PersistentModel>: Sendable {
    public let predicate: Predicate<T>?
    public let editingState: EditingState

    public init(predicate: Predicate<T>? = nil, editingState: EditingState = EditingState()) {
        self.predicate = predicate
        self.editingState = editingState
    }
}

public protocol DataStore: AnyObject {
    associatedtype Configuration: DataStoreConfiguration where Self == Self.Configuration.Store
    associatedtype Snapshot: DataStoreSnapshot

    var identifier: String { get }
    var schema: Schema { get }
    var configuration: Configuration { get }

    init(_ configuration: Configuration, migrationPlan: (any SchemaMigrationPlan.Type)?) throws
    func erase() throws
    func fetch<T: PersistentModel>(_ request: DataStoreFetchRequest<T>) throws -> DataStoreFetchResult<T, Snapshot>
    func fetchCount<T: PersistentModel>(_ request: DataStoreFetchRequest<T>) throws -> Int
    func fetchIdentifiers<T: PersistentModel>(_ request: DataStoreFetchRequest<T>) throws -> [PersistentIdentifier]
    func save(_ request: DataStoreSaveChangesRequest<Snapshot>) throws -> DataStoreSaveChangesResult<Snapshot>
    func initializeState(for editingState: EditingState)
    func invalidateState(for editingState: EditingState)
    func cachedSnapshots(
        for persistentIdentifiers: [PersistentIdentifier],
        editingState: EditingState
    ) throws -> [PersistentIdentifier: Snapshot]
}

public extension DataStore {
    func initializeState(for editingState: EditingState) { _ = editingState }
    func invalidateState(for editingState: EditingState) { _ = editingState }
    func cachedSnapshots(
        for persistentIdentifiers: [PersistentIdentifier],
        editingState: EditingState
    ) throws -> [PersistentIdentifier: Snapshot] {
        _ = persistentIdentifiers
        _ = editingState
        return [:]
    }
}

public protocol DataStoreBatching: DataStore {
    func delete<T: PersistentModel>(_ request: DataStoreBatchDeleteRequest<T>) throws
}

// MARK: - DefaultStore (SQLite DataStore backing ModelConfiguration)

public final class DefaultStore: DataStore, HistoryProviding, @unchecked Sendable {
    public typealias Configuration = ModelConfiguration
    public typealias Snapshot = DefaultSnapshot
    public typealias HistoryType = DefaultHistoryTransaction

    public static var historyType: DefaultHistoryTransaction.Type { DefaultHistoryTransaction.self }

    public let identifier: String
    public let schema: Schema
    public let configuration: ModelConfiguration
    let container: ModelContainer

    public init(_ configuration: ModelConfiguration, migrationPlan: (any SchemaMigrationPlan.Type)? = nil) throws {
        let resolvedSchema = configuration.schema ?? Schema([])
        self.configuration = configuration
        self.schema = resolvedSchema
        self.identifier = configuration.id
        self.container = try ModelContainer(for: resolvedSchema, migrationPlan: migrationPlan, configurations: [configuration])
    }

    public func erase() throws {
        try container.erase()
    }

    public func fetch<T: PersistentModel>(_ request: DataStoreFetchRequest<T>) throws -> DataStoreFetchResult<T, DefaultSnapshot> {
        let ctx = ModelContext(container)
        let models = try ctx.fetch(request.descriptor)
        let snapshots = models.map { DefaultSnapshot(persistentIdentifier: $0.persistentModelID) }
        return DataStoreFetchResult(descriptor: request.descriptor, fetchedSnapshots: snapshots)
    }

    public func fetchCount<T: PersistentModel>(_ request: DataStoreFetchRequest<T>) throws -> Int {
        let ctx = ModelContext(container)
        return try ctx.fetchCount(request.descriptor)
    }

    public func fetchIdentifiers<T: PersistentModel>(_ request: DataStoreFetchRequest<T>) throws -> [PersistentIdentifier] {
        let ctx = ModelContext(container)
        return try ctx.fetchIdentifiers(request.descriptor)
    }

    public func save(_ request: DataStoreSaveChangesRequest<DefaultSnapshot>) throws -> DataStoreSaveChangesResult<DefaultSnapshot> {
        DataStoreSaveChangesResult(for: identifier)
    }

    public func fetchHistory(_ descriptor: HistoryDescriptor<DefaultHistoryTransaction>) throws -> [DefaultHistoryTransaction] {
        let ctx = ModelContext(container)
        return try ctx.fetchHistory(descriptor)
    }

    public func deleteHistory(_ descriptor: HistoryDescriptor<DefaultHistoryTransaction>) throws {
        let ctx = ModelContext(container)
        try ctx.deleteHistory(descriptor)
    }
}

extension ModelConfiguration: DataStoreConfiguration {
    public typealias Store = DefaultStore

    public func validate() throws {
        if name.isEmpty {
            throw SwiftDataError.invalidSchema
        }
    }
}
