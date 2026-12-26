// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation

// MARK: - PersistentModel Protocol

/// A model class managed by `ModelContext` and persisted by `ModelContainer`.
/// Apply `@Model` to a class to synthesize conformance automatically.
public protocol PersistentModel: AnyObject, Observable, Hashable, Identifiable {
    /// Internal initializer synthesized by `@Model` for materializing rows from SQLite.
    init(_atomicEmpty: ())
    /// Unified property descriptors emitted by `@Model` (type-checked into attributes & relationships).
    static var _propertyDescriptors: [_PropertyDescriptor<Self>] { get }
    /// Composite `#Unique` constraints declared on this model.
    static var uniqueConstraints: [[String]] { get }
    /// Composite `#Index` definitions declared on this model.
    static var compositeIndices: [[String]] { get }

    var persistentModelID: PersistentIdentifier { get }
    static var schema: [Attribute<Self>] { get }
    static var relationships: [RelationshipAttribute<Self>] { get }
    static var tableName: String { get }
    static var modelSchema: ModelSchema { get }
}

public extension PersistentModel {
    static var _propertyDescriptors: [_PropertyDescriptor<Self>] { [] }
    static var uniqueConstraints: [[String]] { [] }
    static var compositeIndices: [[String]] { [] }

    static var schema: [Attribute<Self>] {
        _propertyDescriptors.compactMap { $0.attribute }
    }

    static var relationships: [RelationshipAttribute<Self>] {
        _propertyDescriptors.compactMap { $0.relationship }
    }

    static var tableName: String {
        // Strip enclosing namespace/module prefixes only for nested VersionedSchema types if desired?
        // Keep stable, deterministic table name matching Swift type name (e.g. "Item", or "V1_Item" if nested).
        String(describing: Self.self).replacingOccurrences(of: ".", with: "_")
    }

    /// Safe existential helper so `any PersistentModel.Type` never triggers Windows Swift 6.4 existential-opening ICEs.
    static var _tableName: String { tableName }
    static func _buildModelSchema() -> ModelSchema { ModelSchema(Self.self) }

    static var modelSchema: ModelSchema { ModelSchema(Self.self) }

    var persistentModelID: PersistentIdentifier {
        PersistentIdentifierRegistry.shared.identifier(for: self, entityName: Self.tableName)
    }

    var id: PersistentIdentifier { persistentModelID }

    /// The `ModelContext` currently managing this model, or `nil` if unmanaged/uninserted.
    var modelContext: ModelContext? {
        ModelRuntimeRegistry.shared.context(for: self)
    }

    /// Whether this model has unsaved modifications in its `modelContext`.
    var hasChanges: Bool {
        ModelRuntimeRegistry.shared.hasChanges(for: self)
    }

    /// Whether this model has been marked for deletion in its `modelContext`.
    var isDeleted: Bool {
        ModelRuntimeRegistry.shared.isDeleted(for: self)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs === rhs || lhs.persistentModelID == rhs.persistentModelID
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(persistentModelID)
    }
}

// MARK: - ModelSchema (Type-Erased Runtime Metadata)

/// Type-erased description of a model used by `ModelContainer` and `ModelContext`.
public struct ModelSchema: @unchecked Sendable {
    public let tableName: String
    let modelIdentifier: ObjectIdentifier
    let attributes: [AnyAttribute]
    let relationships: [AnyRelationship]
    let uniqueConstraints: [[String]]
    let compositeIndices: [[String]]
    let makeModel: () -> AnyObject
    let makeHistoryInsert: (Int64, Int64, PersistentIdentifier) -> HistoryChange
    let makeHistoryUpdate: (Int64, Int64, PersistentIdentifier, [String]) -> HistoryChange
    let makeHistoryDelete: (Int64, Int64, PersistentIdentifier, [TombstoneEntry]) -> HistoryChange

    /// Column name for each stored scalar property, keyed by its key path. Used to turn predicates and sorts into SQL.
    var columnsByKeyPath: [AnyKeyPath: String] {
        Dictionary(attributes.filter(\.isSQLComparable).map { ($0.keyPath, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    public init<Model: PersistentModel>(_ modelType: Model.Type) {
        tableName = Model.tableName
        modelIdentifier = ObjectIdentifier(modelType)
        let typedAttributes = Model.schema
        let anyAttributes = typedAttributes.map(AnyAttribute.init)
        attributes = anyAttributes
        relationships = Model.relationships.map(AnyRelationship.init)
        uniqueConstraints = Model.uniqueConstraints
        compositeIndices = Model.compositeIndices
        makeModel = { Model(_atomicEmpty: ()) }

        makeHistoryInsert = { changeID, txID, pid in
            .insert(DefaultHistoryInsert<Model>(
                changeIdentifier: changeID,
                transactionIdentifier: txID,
                changedPersistentIdentifier: pid
            ))
        }
        makeHistoryUpdate = { changeID, txID, pid, colNames in
            let colSet = Set(colNames)
            let updatedPaths: [any PartialKeyPath<Model> & Sendable] = anyAttributes.compactMap { attr in
                guard colSet.contains(attr.name), let kp = attr.keyPath as? PartialKeyPath<Model> else { return nil }
                return kp
            }
            return .update(DefaultHistoryUpdate<Model>(
                changeIdentifier: changeID,
                transactionIdentifier: txID,
                changedPersistentIdentifier: pid,
                updatedAttributes: updatedPaths
            ))
        }
        makeHistoryDelete = { changeID, txID, pid, entries in
            var dict: [AnyKeyPath: Any] = [:]
            if !entries.isEmpty {
                let scratch = Model(_atomicEmpty: ())
                for entry in entries {
                    if let attr = anyAttributes.first(where: { $0.name == entry.column }),
                       let kp = attr.keyPath as? PartialKeyPath<Model> {
                        try? attr.write(scratch, entry.sqlValue)
                        dict[kp] = scratch[keyPath: kp]
                    }
                }
            }
            return .delete(DefaultHistoryDelete<Model>(
                changeIdentifier: changeID,
                transactionIdentifier: txID,
                changedPersistentIdentifier: pid,
                tombstone: HistoryTombstone<Model>(values: dict)
            ))
        }
    }

    func withRelationships(_ updated: [AnyRelationship]) -> ModelSchema {
        ModelSchema(
            tableName: tableName,
            modelIdentifier: modelIdentifier,
            attributes: attributes,
            relationships: updated,
            uniqueConstraints: uniqueConstraints,
            compositeIndices: compositeIndices,
            makeModel: makeModel,
            makeHistoryInsert: makeHistoryInsert,
            makeHistoryUpdate: makeHistoryUpdate,
            makeHistoryDelete: makeHistoryDelete
        )
    }

    private init(
        tableName: String,
        modelIdentifier: ObjectIdentifier,
        attributes: [AnyAttribute],
        relationships: [AnyRelationship],
        uniqueConstraints: [[String]],
        compositeIndices: [[String]],
        makeModel: @escaping () -> AnyObject,
        makeHistoryInsert: @escaping (Int64, Int64, PersistentIdentifier) -> HistoryChange,
        makeHistoryUpdate: @escaping (Int64, Int64, PersistentIdentifier, [String]) -> HistoryChange,
        makeHistoryDelete: @escaping (Int64, Int64, PersistentIdentifier, [TombstoneEntry]) -> HistoryChange
    ) {
        self.tableName = tableName
        self.modelIdentifier = modelIdentifier
        self.attributes = attributes
        self.relationships = relationships
        self.uniqueConstraints = uniqueConstraints
        self.compositeIndices = compositeIndices
        self.makeModel = makeModel
        self.makeHistoryInsert = makeHistoryInsert
        self.makeHistoryUpdate = makeHistoryUpdate
        self.makeHistoryDelete = makeHistoryDelete
    }
}

// MARK: - PersistentIdentifier

/// Stable identity assigned by the store. Conforms to `Codable`, `Comparable`, `Identifiable`,
/// `Hashable`, `Sendable`, and `RawRepresentable` (enabling `@AppStorage` / `@SceneStorage`).
public struct PersistentIdentifier: Hashable, Identifiable, Equatable, Comparable, Codable, Sendable, RawRepresentable, CustomStringConvertible {
    public let entityName: String
    public let rawRowID: Int64
    public let isTemporary: Bool
    public let storeIdentifier: String?

    public var id: PersistentIdentifier { self }

    public init(entityName: String, rawValue: Int64, isTemporary: Bool = false, storeIdentifier: String? = nil) {
        self.entityName = entityName
        self.rawRowID = rawValue
        self.isTemporary = isTemporary
        self.storeIdentifier = storeIdentifier
    }

    public var description: String {
        "\(entityName)#\(isTemporary ? "temp:" : "")\(rawRowID)"
    }

    // RawRepresentable<String> for @AppStorage / @SceneStorage interoperability
    public var rawValue: String {
        "\(entityName)|\(isTemporary ? "t" : "p")|\(rawRowID)|\(storeIdentifier ?? "")"
    }

    public init?(rawValue: String) {
        let parts = rawValue.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 3, let row = Int64(parts[2]) else { return nil }
        self.entityName = String(parts[0])
        self.isTemporary = (parts[1] == "t")
        self.rawRowID = row
        self.storeIdentifier = (parts.count >= 4 && !parts[3].isEmpty) ? String(parts[3]) : nil
    }

    public static func < (lhs: PersistentIdentifier, rhs: PersistentIdentifier) -> Bool {
        if lhs.entityName != rhs.entityName { return lhs.entityName < rhs.entityName }
        if lhs.isTemporary != rhs.isTemporary { return !lhs.isTemporary && rhs.isTemporary }
        return lhs.rawRowID < rhs.rawRowID
    }

    private enum CodingKeys: String, CodingKey {
        case entityName, rawRowID, isTemporary, storeIdentifier
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.entityName = try c.decode(String.self, forKey: .entityName)
        self.rawRowID = try c.decode(Int64.self, forKey: .rawRowID)
        self.isTemporary = try c.decode(Bool.self, forKey: .isTemporary)
        self.storeIdentifier = try c.decodeIfPresent(String.self, forKey: .storeIdentifier)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(entityName, forKey: .entityName)
        try c.encode(rawRowID, forKey: .rawRowID)
        try c.encode(isTemporary, forKey: .isTemporary)
        try c.encodeIfPresent(storeIdentifier, forKey: .storeIdentifier)
    }
}

// MARK: - Runtime Registries

private final class WeakModelReference {
    weak var value: AnyObject?
    init(_ value: AnyObject) { self.value = value }
}

final class PersistentIdentifierRegistry: @unchecked Sendable {
    static let shared = PersistentIdentifierRegistry()
    private let lock = NSLock()
    private var values: [ObjectIdentifier: (WeakModelReference, PersistentIdentifier)] = [:]
    private var nextTemporaryValue: Int64 = -1

    func identifier(for model: AnyObject, entityName: String) -> PersistentIdentifier {
        lock.lock(); defer { lock.unlock() }
        let key = ObjectIdentifier(model)
        if let (reference, identifier) = values[key], reference.value === model { return identifier }
        let identifier = PersistentIdentifier(entityName: entityName, rawValue: nextTemporaryValue, isTemporary: true)
        nextTemporaryValue -= 1
        values[key] = (WeakModelReference(model), identifier)
        return identifier
    }

    func assign(_ identifier: PersistentIdentifier, to model: AnyObject) {
        lock.lock(); defer { lock.unlock() }
        values[ObjectIdentifier(model)] = (WeakModelReference(model), identifier)
    }

    func remove(_ model: AnyObject) {
        lock.lock(); defer { lock.unlock() }
        values[ObjectIdentifier(model)] = nil
    }
}

final class ModelRuntimeRegistry: @unchecked Sendable {
    static let shared = ModelRuntimeRegistry()
    private let lock = NSLock()
    private struct Slot {
        weak var model: AnyObject?
        weak var context: ModelContext?
    }
    private var slots: [ObjectIdentifier: Slot] = [:]

    func attach(_ model: AnyObject, to context: ModelContext) {
        lock.lock(); defer { lock.unlock() }
        slots[ObjectIdentifier(model)] = Slot(model: model, context: context)
    }

    func detach(_ model: AnyObject) {
        lock.lock(); defer { lock.unlock() }
        slots[ObjectIdentifier(model)] = nil
    }

    func context(for model: AnyObject) -> ModelContext? {
        lock.lock()
        let slot = slots[ObjectIdentifier(model)]
        lock.unlock()
        guard let slot, slot.model === model else { return nil }
        return slot.context
    }

    func hasChanges(for model: AnyObject) -> Bool {
        guard let ctx = context(for: model) else { return false }
        return ctx.modelHasChanges(model)
    }

    func isDeleted(for model: AnyObject) -> Bool {
        guard let ctx = context(for: model) else { return false }
        return ctx.modelIsDeleted(model)
    }
}

// MARK: - Type-Checked _PropertyDescriptor (used by @Model expansion)

/// Disambiguates attributes, enums, Codable payloads, and relationships via Swift's type checker
/// so `@Model` never has to guess types from raw syntax text.
public struct _PropertyDescriptor<Owner: PersistentModel>: @unchecked Sendable {
    let attribute: Attribute<Owner>?
    let relationship: RelationshipAttribute<Owner>?

    private init(attribute: Attribute<Owner>) {
        self.attribute = attribute
        self.relationship = nil
    }

    private init(relationship: RelationshipAttribute<Owner>) {
        self.attribute = nil
        self.relationship = relationship
    }

    // --- 1. Explicit @Relationship overloads ---

    public static func relationship<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, Destination?>,
        set setter: ((Owner, Destination?) -> Void)? = nil,
        deleteRule: Schema.Relationship.DeleteRule = .nullify,
        inverse: String? = nil,
        originalName: String? = nil,
        minimumModelCount: Int = 0,
        maximumModelCount: Int = 0
    ) -> _PropertyDescriptor<Owner> {
        _PropertyDescriptor(relationship: RelationshipAttribute(
            name, keyPath, set: setter, inverse: inverse, deleteRule: deleteRule,
            originalName: originalName, minimumModelCount: minimumModelCount, maximumModelCount: maximumModelCount
        ))
    }

    public static func relationship<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, Destination>,
        set setter: ((Owner, Destination) -> Void)? = nil,
        deleteRule: Schema.Relationship.DeleteRule = .nullify,
        inverse: String? = nil,
        originalName: String? = nil,
        minimumModelCount: Int = 0,
        maximumModelCount: Int = 0
    ) -> _PropertyDescriptor<Owner> {
        _PropertyDescriptor(relationship: RelationshipAttribute(
            name, keyPath, set: setter, inverse: inverse, deleteRule: deleteRule,
            originalName: originalName, minimumModelCount: minimumModelCount, maximumModelCount: maximumModelCount
        ))
    }

    public static func relationship<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, [Destination]>,
        set setter: ((Owner, [Destination]) -> Void)? = nil,
        deleteRule: Schema.Relationship.DeleteRule = .nullify,
        inverse: String? = nil,
        originalName: String? = nil,
        minimumModelCount: Int = 0,
        maximumModelCount: Int = 0
    ) -> _PropertyDescriptor<Owner> {
        _PropertyDescriptor(relationship: RelationshipAttribute(
            name, keyPath, set: setter, inverse: inverse, deleteRule: deleteRule,
            originalName: originalName, minimumModelCount: minimumModelCount, maximumModelCount: maximumModelCount
        ))
    }

    public static func relationship<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, [Destination]?>,
        set setter: ((Owner, [Destination]?) -> Void)? = nil,
        deleteRule: Schema.Relationship.DeleteRule = .nullify,
        inverse: String? = nil,
        originalName: String? = nil,
        minimumModelCount: Int = 0,
        maximumModelCount: Int = 0
    ) -> _PropertyDescriptor<Owner> {
        _PropertyDescriptor(relationship: RelationshipAttribute(
            name, keyPath, set: setter, inverse: inverse, deleteRule: deleteRule,
            originalName: originalName, minimumModelCount: minimumModelCount, maximumModelCount: maximumModelCount
        ))
    }

    public static func relationship<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, Set<Destination>>,
        set setter: ((Owner, Set<Destination>) -> Void)? = nil,
        deleteRule: Schema.Relationship.DeleteRule = .nullify,
        inverse: String? = nil,
        originalName: String? = nil,
        minimumModelCount: Int = 0,
        maximumModelCount: Int = 0
    ) -> _PropertyDescriptor<Owner> {
        _PropertyDescriptor(relationship: RelationshipAttribute(
            name, keyPath, set: setter, inverse: inverse, deleteRule: deleteRule,
            originalName: originalName, minimumModelCount: minimumModelCount, maximumModelCount: maximumModelCount
        ))
    }

    // --- 2. Implicit Relationship detection (no @Relationship needed, matching native SwiftData) ---

    public static func property<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, Destination?>,
        set setter: ((Owner, Destination?) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        originalName: String? = nil,
        hashModifier: String? = nil
    ) -> _PropertyDescriptor<Owner> {
        _PropertyDescriptor(relationship: RelationshipAttribute(name, keyPath, set: setter, originalName: originalName))
    }

    public static func property<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, Destination>,
        set setter: ((Owner, Destination) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        originalName: String? = nil,
        hashModifier: String? = nil
    ) -> _PropertyDescriptor<Owner> {
        _PropertyDescriptor(relationship: RelationshipAttribute(name, keyPath, set: setter, originalName: originalName))
    }

    public static func property<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, [Destination]>,
        set setter: ((Owner, [Destination]) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        originalName: String? = nil,
        hashModifier: String? = nil
    ) -> _PropertyDescriptor<Owner> {
        _PropertyDescriptor(relationship: RelationshipAttribute(name, keyPath, set: setter, originalName: originalName))
    }

    public static func property<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, [Destination]?>,
        set setter: ((Owner, [Destination]?) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        originalName: String? = nil,
        hashModifier: String? = nil
    ) -> _PropertyDescriptor<Owner> {
        _PropertyDescriptor(relationship: RelationshipAttribute(name, keyPath, set: setter, originalName: originalName))
    }

    public static func property<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, Set<Destination>>,
        set setter: ((Owner, Set<Destination>) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        originalName: String? = nil,
        hashModifier: String? = nil
    ) -> _PropertyDescriptor<Owner> {
        _PropertyDescriptor(relationship: RelationshipAttribute(name, keyPath, set: setter, originalName: originalName))
    }

    // --- 3. SQLPersistable scalar attributes ---

    public static func property<Value: SQLPersistable>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, Value>,
        set setter: ((Owner, Value) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        originalName: String? = nil,
        hashModifier: String? = nil
    ) -> _PropertyDescriptor<Owner> {
        _PropertyDescriptor(attribute: Attribute(
            name, keyPath,
            set: setter,
            options: options,
            originalName: originalName,
            hashModifier: hashModifier
        ))
    }

    // --- 4. RawRepresentable enums (non-optional & optional) ---

    public static func property<Value: RawRepresentable>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, Value>,
        set setter: ((Owner, Value) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        originalName: String? = nil,
        hashModifier: String? = nil
    ) -> _PropertyDescriptor<Owner> where Value.RawValue: SQLPersistable {
        _PropertyDescriptor(attribute: Attribute(
            name, keyPath,
            set: setter,
            options: options,
            originalName: originalName,
            hashModifier: hashModifier
        ))
    }

    public static func property<Value: RawRepresentable>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, Value?>,
        set setter: ((Owner, Value?) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        originalName: String? = nil,
        hashModifier: String? = nil
    ) -> _PropertyDescriptor<Owner> where Value.RawValue: SQLPersistable {
        _PropertyDescriptor(attribute: Attribute(
            name, keyPath,
            set: setter,
            options: options,
            originalName: originalName,
            hashModifier: hashModifier
        ))
    }

    // --- 5. Automatic Codable fallback (structs, arrays, dicts — matching native SwiftData) ---

    @_disfavoredOverload
    public static func property<Value: Codable>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, Value>,
        set setter: ((Owner, Value) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        originalName: String? = nil,
        hashModifier: String? = nil
    ) -> _PropertyDescriptor<Owner> {
        _PropertyDescriptor(attribute: Attribute.codable(
            name, keyPath,
            set: setter,
            options: options,
            originalName: originalName,
            hashModifier: hashModifier
        ))
    }

    @_disfavoredOverload
    public static func property<Value: Codable>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, Value?>,
        set setter: ((Owner, Value?) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        originalName: String? = nil,
        hashModifier: String? = nil
    ) -> _PropertyDescriptor<Owner> {
        _PropertyDescriptor(attribute: Attribute.codable(
            name, keyPath,
            set: setter,
            options: options,
            originalName: originalName,
            hashModifier: hashModifier
        ))
    }
}

// MARK: - Attribute & AnyAttribute

/// One persisted property of a `PersistentModel`.
public struct Attribute<Model: PersistentModel>: @unchecked Sendable {
    public let name: String
    public let isUnique: Bool
    public let isIndexed: Bool
    public let isEphemeral: Bool
    public let originalName: String?
    public let hashModifier: String?
    public let options: [Schema.Attribute.Option]
    let valueType: Any.Type
    let isOptional: Bool
    let sqlType: String
    let isSQLComparable: Bool
    let keyPath: AnyKeyPath
    let read: (Model) throws -> SQLValue
    let write: (Model, SQLValue) throws -> Void

    public init<Value: SQLPersistable>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Model, Value>,
        set setter: ((Model, Value) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        isUnique: Bool = false,
        isIndexed: Bool = false,
        originalName: String? = nil,
        hashModifier: String? = nil
    ) {
        self.name = name
        self.options = options
        self.isUnique = isUnique || options.contains(.unique)
        self.isIndexed = isIndexed || options.contains(.indexed)
        self.isEphemeral = options.contains(.ephemeral)
        self.originalName = originalName
        self.hashModifier = hashModifier
        self.valueType = Value.self
        self.isOptional = Value.isOptionalSQLType
        self.keyPath = keyPath
        sqlType = Value.sqliteType
        isSQLComparable = Value.isSQLComparable
        read = { $0[keyPath: keyPath].encodeSQL() }
        write = { model, value in
            let decoded = try Value.decodeSQL(value)
            if let setter { setter(model, decoded) } else { model[keyPath: keyPath] = decoded }
        }
    }

    /// Persists a raw-representable value using its SQL-persistable raw value.
    public init<Value: RawRepresentable>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Model, Value>,
        set setter: ((Model, Value) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        isUnique: Bool = false,
        isIndexed: Bool = false,
        originalName: String? = nil,
        hashModifier: String? = nil
    ) where Value.RawValue: SQLPersistable {
        self.name = name
        self.options = options
        self.isUnique = isUnique || options.contains(.unique)
        self.isIndexed = isIndexed || options.contains(.indexed)
        self.isEphemeral = options.contains(.ephemeral)
        self.originalName = originalName
        self.hashModifier = hashModifier
        self.valueType = Value.self
        self.isOptional = false
        self.keyPath = keyPath
        sqlType = Value.RawValue.sqliteType
        isSQLComparable = Value.RawValue.isSQLComparable
        read = { $0[keyPath: keyPath].rawValue.encodeSQL() }
        write = { model, value in
            let rawValue = try Value.RawValue.decodeSQL(value)
            guard let decoded = Value(rawValue: rawValue) else {
                throw SQLDecodingError.invalidValue("Stored raw value '\(rawValue)' is invalid for \(Value.self)")
            }
            if let setter { setter(model, decoded) } else { model[keyPath: keyPath] = decoded }
        }
    }

    /// Persists optional raw-representable values using their SQL-persistable raw value.
    public init<Value: RawRepresentable>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Model, Value?>,
        set setter: ((Model, Value?) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        isUnique: Bool = false,
        isIndexed: Bool = false,
        originalName: String? = nil,
        hashModifier: String? = nil
    ) where Value.RawValue: SQLPersistable {
        self.name = name
        self.options = options
        self.isUnique = isUnique || options.contains(.unique)
        self.isIndexed = isIndexed || options.contains(.indexed)
        self.isEphemeral = options.contains(.ephemeral)
        self.originalName = originalName
        self.hashModifier = hashModifier
        self.valueType = Value?.self
        self.isOptional = true
        self.keyPath = keyPath
        sqlType = Value.RawValue.sqliteType
        isSQLComparable = Value.RawValue.isSQLComparable
        read = { model in
            guard let value = model[keyPath: keyPath] else { return .null }
            return value.rawValue.encodeSQL()
        }
        write = { model, value in
            if case .null = value {
                if let setter { setter(model, nil) } else { model[keyPath: keyPath] = nil }
            } else {
                let rawValue = try Value.RawValue.decodeSQL(value)
                guard let decoded = Value(rawValue: rawValue) else {
                    throw SQLDecodingError.invalidValue("Stored raw value '\(rawValue)' is invalid for \(Value.self)")
                }
                if let setter { setter(model, decoded) } else { model[keyPath: keyPath] = decoded }
            }
        }
    }

    private init(
        name: String,
        keyPath: AnyKeyPath,
        options: [Schema.Attribute.Option],
        isUnique: Bool,
        isIndexed: Bool,
        originalName: String?,
        hashModifier: String?,
        valueType: Any.Type,
        isOptional: Bool,
        sqlType: String,
        isSQLComparable: Bool,
        read: @escaping (Model) throws -> SQLValue,
        write: @escaping (Model, SQLValue) throws -> Void
    ) {
        self.name = name
        self.options = options
        self.isUnique = isUnique || options.contains(.unique)
        self.isIndexed = isIndexed || options.contains(.indexed)
        self.isEphemeral = options.contains(.ephemeral)
        self.originalName = originalName
        self.hashModifier = hashModifier
        self.valueType = valueType
        self.isOptional = isOptional
        self.keyPath = keyPath
        self.sqlType = sqlType
        self.isSQLComparable = isSQLComparable
        self.read = read
        self.write = write
    }

    /// Stores any Codable value as JSON in a SQLite BLOB column.
    public static func codable<Value: Codable>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Model, Value>,
        set setter: ((Model, Value) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        isUnique: Bool = false,
        isIndexed: Bool = false,
        originalName: String? = nil,
        hashModifier: String? = nil
    ) -> Attribute<Model> {
        Attribute(
            name: name,
            keyPath: keyPath,
            options: options,
            isUnique: isUnique,
            isIndexed: isIndexed,
            originalName: originalName,
            hashModifier: hashModifier,
            valueType: Value.self,
            isOptional: false,
            sqlType: "BLOB",
            isSQLComparable: false,
            read: { model in .blob(try JSONEncoder().encode(model[keyPath: keyPath])) },
            write: { model, value in
                if case .null = value { return }
                guard case .blob(let data) = value else {
                    throw CodableAttributeError.invalidStorage(name)
                }
                let decoded = try JSONDecoder().decode(Value.self, from: data)
                if let setter { setter(model, decoded) } else { model[keyPath: keyPath] = decoded }
            }
        )
    }

    /// Stores an optional Codable value as JSON in a SQLite BLOB column.
    public static func codable<Value: Codable>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Model, Value?>,
        set setter: ((Model, Value?) -> Void)? = nil,
        options: [Schema.Attribute.Option] = [],
        isUnique: Bool = false,
        isIndexed: Bool = false,
        originalName: String? = nil,
        hashModifier: String? = nil
    ) -> Attribute<Model> {
        Attribute(
            name: name,
            keyPath: keyPath,
            options: options,
            isUnique: isUnique,
            isIndexed: isIndexed,
            originalName: originalName,
            hashModifier: hashModifier,
            valueType: Value?.self,
            isOptional: true,
            sqlType: "BLOB",
            isSQLComparable: false,
            read: { model in
                guard let value = model[keyPath: keyPath] else { return .null }
                return .blob(try JSONEncoder().encode(value))
            },
            write: { model, value in
                if case .null = value {
                    if let setter { setter(model, nil) } else { model[keyPath: keyPath] = nil }
                } else {
                    guard case .blob(let data) = value else {
                        throw CodableAttributeError.invalidStorage(name)
                    }
                    let decoded = try JSONDecoder().decode(Value.self, from: data)
                    if let setter { setter(model, decoded) } else { model[keyPath: keyPath] = decoded }
                }
            }
        )
    }
}

struct AnyAttribute {
    let name: String
    let isUnique: Bool
    let isIndexed: Bool
    let isEphemeral: Bool
    let preservesValueOnDeletion: Bool
    let originalName: String?
    let hashModifier: String?
    let options: [Schema.Attribute.Option]
    let valueType: Any.Type
    let isOptional: Bool
    let sqlType: String
    let isSQLComparable: Bool
    let keyPath: AnyKeyPath
    let read: (AnyObject) throws -> SQLValue
    let write: (AnyObject, SQLValue) throws -> Void

    init<Model>(_ attribute: Attribute<Model>) where Model: PersistentModel {
        name = attribute.name
        isUnique = attribute.isUnique
        isIndexed = attribute.isIndexed
        isEphemeral = attribute.isEphemeral
        preservesValueOnDeletion = attribute.options.contains(.preserveValueOnDeletion)
        originalName = attribute.originalName
        hashModifier = attribute.hashModifier
        options = attribute.options
        valueType = attribute.valueType
        isOptional = attribute.isOptional
        keyPath = attribute.keyPath
        sqlType = attribute.sqlType
        isSQLComparable = attribute.isSQLComparable
        read = { model in
            guard let model = model as? Model else {
                preconditionFailure("AtomicData: schema used with the wrong model type")
            }
            return try attribute.read(model)
        }
        write = { model, value in
            guard let model = model as? Model else {
                preconditionFailure("AtomicData: schema used with the wrong model type")
            }
            try attribute.write(model, value)
        }
    }
}

enum CodableAttributeError: Error, CustomStringConvertible {
    case invalidStorage(String)
    var description: String {
        switch self { case .invalidStorage(let name): "Stored Codable attribute '\(name)' is not a BLOB" }
    }
}

// MARK: - SQLPersistable

public protocol SQLPersistable {
    static var sqliteType: String { get }
    static var isSQLComparable: Bool { get }
    static var isOptionalSQLType: Bool { get }
    func encodeSQL() -> SQLValue
    static func decodeSQL(_ value: SQLValue) throws -> Self
}

public extension SQLPersistable {
    static var isSQLComparable: Bool { true }
    static var isOptionalSQLType: Bool { false }
}

extension String: SQLPersistable {
    public static var sqliteType: String { "TEXT" }
    public func encodeSQL() -> SQLValue { .text(self) }
    public static func decodeSQL(_ value: SQLValue) throws -> String { if case .text(let x) = value { x } else { "" } }
}
extension Int: SQLPersistable {
    public static var sqliteType: String { "INTEGER" }
    public func encodeSQL() -> SQLValue { .integer(Int64(self)) }
    public static func decodeSQL(_ value: SQLValue) throws -> Int { if case .integer(let x) = value { Int(x) } else { 0 } }
}
extension Int64: SQLPersistable {
    public static var sqliteType: String { "INTEGER" }
    public func encodeSQL() -> SQLValue { .integer(self) }
    public static func decodeSQL(_ value: SQLValue) throws -> Int64 { if case .integer(let x) = value { x } else { 0 } }
}
extension Int32: SQLPersistable {
    public static var sqliteType: String { "INTEGER" }
    public func encodeSQL() -> SQLValue { .integer(Int64(self)) }
    public static func decodeSQL(_ value: SQLValue) throws -> Int32 { if case .integer(let x) = value { Int32(truncatingIfNeeded: x) } else { 0 } }
}
extension Int16: SQLPersistable {
    public static var sqliteType: String { "INTEGER" }
    public func encodeSQL() -> SQLValue { .integer(Int64(self)) }
    public static func decodeSQL(_ value: SQLValue) throws -> Int16 { if case .integer(let x) = value { Int16(truncatingIfNeeded: x) } else { 0 } }
}
extension Int8: SQLPersistable {
    public static var sqliteType: String { "INTEGER" }
    public func encodeSQL() -> SQLValue { .integer(Int64(self)) }
    public static func decodeSQL(_ value: SQLValue) throws -> Int8 { if case .integer(let x) = value { Int8(truncatingIfNeeded: x) } else { 0 } }
}
extension UInt: SQLPersistable {
    public static var sqliteType: String { "INTEGER" }
    public func encodeSQL() -> SQLValue { .integer(Int64(bitPattern: UInt64(self))) }
    public static func decodeSQL(_ value: SQLValue) throws -> UInt { if case .integer(let x) = value { UInt(truncatingIfNeeded: UInt64(bitPattern: x)) } else { 0 } }
}
extension UInt64: SQLPersistable {
    public static var sqliteType: String { "INTEGER" }
    public func encodeSQL() -> SQLValue { .integer(Int64(bitPattern: self)) }
    public static func decodeSQL(_ value: SQLValue) throws -> UInt64 { if case .integer(let x) = value { UInt64(bitPattern: x) } else { 0 } }
}
extension UInt32: SQLPersistable {
    public static var sqliteType: String { "INTEGER" }
    public func encodeSQL() -> SQLValue { .integer(Int64(self)) }
    public static func decodeSQL(_ value: SQLValue) throws -> UInt32 { if case .integer(let x) = value { UInt32(truncatingIfNeeded: x) } else { 0 } }
}
extension UInt16: SQLPersistable {
    public static var sqliteType: String { "INTEGER" }
    public func encodeSQL() -> SQLValue { .integer(Int64(self)) }
    public static func decodeSQL(_ value: SQLValue) throws -> UInt16 { if case .integer(let x) = value { UInt16(truncatingIfNeeded: x) } else { 0 } }
}
extension UInt8: SQLPersistable {
    public static var sqliteType: String { "INTEGER" }
    public func encodeSQL() -> SQLValue { .integer(Int64(self)) }
    public static func decodeSQL(_ value: SQLValue) throws -> UInt8 { if case .integer(let x) = value { UInt8(truncatingIfNeeded: x) } else { 0 } }
}
extension Double: SQLPersistable {
    public static var sqliteType: String { "REAL" }
    public func encodeSQL() -> SQLValue { .real(self) }
    public static func decodeSQL(_ value: SQLValue) throws -> Double {
        switch value { case .real(let x): x; case .integer(let x): Double(x); default: 0 }
    }
}
extension Float: SQLPersistable {
    public static var sqliteType: String { "REAL" }
    public func encodeSQL() -> SQLValue { .real(Double(self)) }
    public static func decodeSQL(_ value: SQLValue) throws -> Float {
        switch value { case .real(let x): Float(x); case .integer(let x): Float(x); default: 0 }
    }
}
extension Bool: SQLPersistable {
    public static var sqliteType: String { "INTEGER" }
    public func encodeSQL() -> SQLValue { .integer(self ? 1 : 0) }
    public static func decodeSQL(_ value: SQLValue) throws -> Bool { if case .integer(let x) = value { x != 0 } else { false } }
}
extension Date: SQLPersistable {
    public static var sqliteType: String { "REAL" }
    public func encodeSQL() -> SQLValue { .real(timeIntervalSince1970) }
    public static func decodeSQL(_ value: SQLValue) throws -> Date {
        switch value { case .real(let x): Date(timeIntervalSince1970: x); case .integer(let x): Date(timeIntervalSince1970: Double(x)); default: Date(timeIntervalSince1970: 0) }
    }
}
extension Data: SQLPersistable {
    public static var sqliteType: String { "BLOB" }
    public func encodeSQL() -> SQLValue { .blob(self) }
    public static func decodeSQL(_ value: SQLValue) throws -> Data { if case .blob(let x) = value { x } else { Data() } }
}
extension UUID: SQLPersistable {
    public static var sqliteType: String { "TEXT" }
    public func encodeSQL() -> SQLValue { .text(uuidString) }
    public static func decodeSQL(_ value: SQLValue) throws -> UUID {
        if case .text(let text) = value, let uuid = UUID(uuidString: text) { return uuid }
        if case .null = value { return UUID() }
        throw SQLDecodingError.invalidValue("Stored value \(value) is not a valid UUID")
    }
}
extension URL: SQLPersistable {
    public static var sqliteType: String { "TEXT" }
    public func encodeSQL() -> SQLValue { .text(absoluteString) }
    public static func decodeSQL(_ value: SQLValue) throws -> URL {
        if case .text(let text) = value, let url = URL(string: text) { return url }
        if case .null = value { return URL(fileURLWithPath: "") }
        throw SQLDecodingError.invalidValue("Stored value \(value) is not a valid URL")
    }
}
extension Decimal: SQLPersistable {
    public static var sqliteType: String { "TEXT" }
    public static var isSQLComparable: Bool { false }
    public func encodeSQL() -> SQLValue { .text(NSDecimalNumber(decimal: self).stringValue) }
    public static func decodeSQL(_ value: SQLValue) throws -> Decimal {
        if case .text(let text) = value,
           let decimal = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) { return decimal }
        if case .null = value { return .zero }
        throw SQLDecodingError.invalidValue("Stored value \(value) is not a valid Decimal")
    }
}
extension Optional: SQLPersistable where Wrapped: SQLPersistable {
    public static var sqliteType: String { Wrapped.sqliteType }
    public static var isSQLComparable: Bool { Wrapped.isSQLComparable }
    public static var isOptionalSQLType: Bool { true }
    public func encodeSQL() -> SQLValue { switch self { case .some(let value): value.encodeSQL(); case .none: .null } }
    public static func decodeSQL(_ value: SQLValue) throws -> Optional<Wrapped> { if case .null = value { nil } else { try Wrapped.decodeSQL(value) } }
}

// MARK: - Relationships

public typealias DeleteRule = Schema.Relationship.DeleteRule

/// Metadata for one relationship property of a model.
public struct RelationshipAttribute<Owner: PersistentModel>: @unchecked Sendable {
    public let name: String
    public let originalName: String?
    let keyPath: AnyKeyPath
    public let destinationType: any PersistentModel.Type
    public let destinationTable: String
    public let isToMany: Bool
    public let inverseName: String?
    public let deleteRule: DeleteRule
    public let storageName: String?
    public let minimumModelCount: Int
    public let maximumModelCount: Int

    let readRelated: (AnyObject) -> [AnyObject]
    let writeRelated: (AnyObject, [AnyObject]) -> Void

    public init<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, Destination?>,
        set setter: ((Owner, Destination?) -> Void)? = nil,
        inverse: String? = nil,
        deleteRule: DeleteRule = .nullify,
        originalName: String? = nil,
        minimumModelCount: Int = 0,
        maximumModelCount: Int = 0
    ) {
        self.name = name
        self.originalName = originalName
        self.keyPath = keyPath
        self.destinationType = Destination.self
        self.destinationTable = Destination.tableName
        self.isToMany = false
        self.inverseName = inverse
        self.deleteRule = deleteRule
        self.storageName = name
        self.minimumModelCount = minimumModelCount
        self.maximumModelCount = maximumModelCount
        self.readRelated = { owner in
            guard let owner = owner as? Owner else { return [] }
            if let destination = owner[keyPath: keyPath] { return [destination] }
            return []
        }
        self.writeRelated = { owner, related in
            guard let owner = owner as? Owner else { return }
            let val = related.first as? Destination
            if let setter { setter(owner, val) } else { owner[keyPath: keyPath] = val }
        }
    }

    public init<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, Destination>,
        set setter: ((Owner, Destination) -> Void)? = nil,
        inverse: String? = nil,
        deleteRule: DeleteRule = .nullify,
        originalName: String? = nil,
        minimumModelCount: Int = 0,
        maximumModelCount: Int = 0
    ) {
        self.name = name
        self.originalName = originalName
        self.keyPath = keyPath
        self.destinationType = Destination.self
        self.destinationTable = Destination.tableName
        self.isToMany = false
        self.inverseName = inverse
        self.deleteRule = deleteRule
        self.storageName = name
        self.minimumModelCount = minimumModelCount
        self.maximumModelCount = maximumModelCount
        self.readRelated = { owner in
            guard let owner = owner as? Owner else { return [] }
            return [owner[keyPath: keyPath]]
        }
        self.writeRelated = { owner, related in
            guard let owner = owner as? Owner, let first = related.first as? Destination else { return }
            if let setter { setter(owner, first) } else { owner[keyPath: keyPath] = first }
        }
    }

    public init<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, [Destination]>,
        set setter: ((Owner, [Destination]) -> Void)? = nil,
        inverse: String? = nil,
        deleteRule: DeleteRule = .nullify,
        originalName: String? = nil,
        minimumModelCount: Int = 0,
        maximumModelCount: Int = 0
    ) {
        self.name = name
        self.originalName = originalName
        self.keyPath = keyPath
        self.destinationType = Destination.self
        self.destinationTable = Destination.tableName
        self.isToMany = true
        self.inverseName = inverse
        self.deleteRule = deleteRule
        self.storageName = nil
        self.minimumModelCount = minimumModelCount
        self.maximumModelCount = maximumModelCount
        self.readRelated = { owner in
            guard let owner = owner as? Owner else { return [] }
            return owner[keyPath: keyPath].map { $0 as AnyObject }
        }
        self.writeRelated = { owner, related in
            guard let owner = owner as? Owner else { return }
            let val = related.compactMap { $0 as? Destination }
            if let setter { setter(owner, val) } else { owner[keyPath: keyPath] = val }
        }
    }

    public init<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, [Destination]?>,
        set setter: ((Owner, [Destination]?) -> Void)? = nil,
        inverse: String? = nil,
        deleteRule: DeleteRule = .nullify,
        originalName: String? = nil,
        minimumModelCount: Int = 0,
        maximumModelCount: Int = 0
    ) {
        self.name = name
        self.originalName = originalName
        self.keyPath = keyPath
        self.destinationType = Destination.self
        self.destinationTable = Destination.tableName
        self.isToMany = true
        self.inverseName = inverse
        self.deleteRule = deleteRule
        self.storageName = nil
        self.minimumModelCount = minimumModelCount
        self.maximumModelCount = maximumModelCount
        self.readRelated = { owner in
            guard let owner = owner as? Owner else { return [] }
            return (owner[keyPath: keyPath] ?? []).map { $0 as AnyObject }
        }
        self.writeRelated = { owner, related in
            guard let owner = owner as? Owner else { return }
            let val = related.compactMap { $0 as? Destination }
            if let setter { setter(owner, val) } else { owner[keyPath: keyPath] = val }
        }
    }

    public init<Destination: PersistentModel>(
        _ name: String,
        _ keyPath: ReferenceWritableKeyPath<Owner, Set<Destination>>,
        set setter: ((Owner, Set<Destination>) -> Void)? = nil,
        inverse: String? = nil,
        deleteRule: DeleteRule = .nullify,
        originalName: String? = nil,
        minimumModelCount: Int = 0,
        maximumModelCount: Int = 0
    ) {
        self.name = name
        self.originalName = originalName
        self.keyPath = keyPath
        self.destinationType = Destination.self
        self.destinationTable = Destination.tableName
        self.isToMany = true
        self.inverseName = inverse
        self.deleteRule = deleteRule
        self.storageName = nil
        self.minimumModelCount = minimumModelCount
        self.maximumModelCount = maximumModelCount
        self.readRelated = { owner in
            guard let owner = owner as? Owner else { return [] }
            return owner[keyPath: keyPath].map { $0 as AnyObject }
        }
        self.writeRelated = { owner, related in
            guard let owner = owner as? Owner else { return }
            let val = Set(related.compactMap { $0 as? Destination })
            if let setter { setter(owner, val) } else { owner[keyPath: keyPath] = val }
        }
    }
}

struct ManyToManyJoinTable: Hashable, Sendable {
    let tableName: String
    let ownerColumn: String
    let targetColumn: String
}

struct AnyRelationship {
    let name: String
    let originalName: String?
    let keyPath: AnyKeyPath
    let destinationTable: String
    let destinationBuildSchema: () -> ModelSchema
    let isToMany: Bool
    var inverseName: String?
    var joinTable: ManyToManyJoinTable?
    var isManyToMany: Bool { joinTable != nil }
    let deleteRule: DeleteRule
    let storageName: String?
    let minimumModelCount: Int
    let maximumModelCount: Int
    let readRelated: (AnyObject) -> [AnyObject]
    let writeRelated: (AnyObject, [AnyObject]) -> Void

    init<Owner: PersistentModel>(_ relationship: RelationshipAttribute<Owner>) {
        name = relationship.name
        originalName = relationship.originalName
        keyPath = relationship.keyPath
        destinationTable = relationship.destinationTable
        let destType = relationship.destinationType
        destinationBuildSchema = { destType._buildModelSchema() }
        isToMany = relationship.isToMany
        inverseName = relationship.inverseName
        joinTable = nil
        deleteRule = relationship.deleteRule
        storageName = relationship.storageName
        minimumModelCount = relationship.minimumModelCount
        maximumModelCount = relationship.maximumModelCount
        readRelated = relationship.readRelated
        writeRelated = relationship.writeRelated
    }
}

public typealias Relationship = RelationshipAttribute

/// A stored value that cannot be turned back into its Swift type (corrupt or incompatible data).
public enum SQLDecodingError: Error, CustomStringConvertible {
    case invalidValue(String)
    public var description: String { switch self { case .invalidValue(let message): message } }
}
