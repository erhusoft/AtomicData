// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation

// MARK: - Schema

/// Describes the persistent model entities, attributes, relationships, and version of a container.
public final class Schema: Hashable, @unchecked Sendable {
    public struct Version: Codable, Comparable, Hashable, Sendable, CustomStringConvertible {
        public let major: Int
        public let minor: Int
        public let patch: Int

        public init(_ major: Int, _ minor: Int, _ patch: Int) {
            self.major = major
            self.minor = minor
            self.patch = patch
        }

        public var description: String { "\(major).\(minor).\(patch)" }

        init?(storedValue: String) {
            let parts = storedValue.split(separator: ".").compactMap { Int($0) }
            guard parts.count == 3 else { return nil }
            self.init(parts[0], parts[1], parts[2])
        }

        public static func < (lhs: Version, rhs: Version) -> Bool {
            (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
        }
    }

    public final class Attribute: Hashable, @unchecked Sendable {
        public struct Option: Hashable, @unchecked Sendable {
            enum Kind: Hashable {
                case unique
                case externalStorage
                case allowsCloudEncryption
                case preserveValueOnDeletion
                case ephemeral
                case spotlight
                case indexed
                case transformable(String)
            }
            let kind: Kind
            private init(_ kind: Kind) { self.kind = kind }

            public static let unique = Option(.unique)
            public static let externalStorage = Option(.externalStorage)
            public static let allowsCloudEncryption = Option(.allowsCloudEncryption)
            public static let preserveValueOnDeletion = Option(.preserveValueOnDeletion)
            public static let ephemeral = Option(.ephemeral)
            public static let spotlight = Option(.spotlight)
            public static let indexed = Option(.indexed)

            public static func transformable(by transformerType: Any.Type) -> Option {
                Option(.transformable(String(describing: transformerType)))
            }

            public static func transformable(by transformerName: String) -> Option {
                Option(.transformable(transformerName))
            }
        }

        public let name: String
        public let originalName: String
        public let options: [Option]
        public let valueType: Any.Type
        public let isOptional: Bool
        public let isUnique: Bool
        public let isTransient: Bool
        public let hashModifier: String?

        init(
            name: String,
            originalName: String? = nil,
            options: [Option] = [],
            valueType: Any.Type,
            isOptional: Bool = false,
            isUnique: Bool = false,
            isTransient: Bool = false,
            hashModifier: String? = nil
        ) {
            self.name = name
            self.originalName = originalName ?? name
            self.options = options
            self.valueType = valueType
            self.isOptional = isOptional
            self.isUnique = isUnique || options.contains(.unique)
            self.isTransient = isTransient || options.contains(.ephemeral)
            self.hashModifier = hashModifier
        }

        public static func == (lhs: Attribute, rhs: Attribute) -> Bool {
            lhs.name == rhs.name
                && lhs.originalName == rhs.originalName
                && lhs.options == rhs.options
                && lhs.isOptional == rhs.isOptional
                && lhs.isUnique == rhs.isUnique
                && lhs.hashModifier == rhs.hashModifier
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(name)
            hasher.combine(originalName)
            hasher.combine(options)
            hasher.combine(isOptional)
            hasher.combine(isUnique)
            hasher.combine(hashModifier)
        }
    }

    public final class Relationship: Hashable, @unchecked Sendable {
        public enum DeleteRule: String, Codable, Hashable, Sendable {
            case nullify
            case cascade
            case deny
            case noAction
        }

        public struct Option: Hashable, Sendable {
            let rawValue: String
            private init(_ rawValue: String) { self.rawValue = rawValue }
            public static let unique = Option("unique")
        }

        public let name: String
        public let originalName: String
        public let options: [Option]
        public let deleteRule: DeleteRule
        public let destination: String
        public let inverseName: String?
        public let isToOneRelationship: Bool
        public let minimumModelCount: Int
        public let maximumModelCount: Int
        public let hashModifier: String?

        init(
            name: String,
            originalName: String? = nil,
            options: [Option] = [],
            deleteRule: DeleteRule = .nullify,
            destination: String,
            inverseName: String? = nil,
            isToOneRelationship: Bool,
            minimumModelCount: Int = 0,
            maximumModelCount: Int = 0,
            hashModifier: String? = nil
        ) {
            self.name = name
            self.originalName = originalName ?? name
            self.options = options
            self.deleteRule = deleteRule
            self.destination = destination
            self.inverseName = inverseName
            self.isToOneRelationship = isToOneRelationship
            self.minimumModelCount = minimumModelCount
            self.maximumModelCount = maximumModelCount
            self.hashModifier = hashModifier
        }

        public static func == (lhs: Relationship, rhs: Relationship) -> Bool {
            lhs.name == rhs.name
                && lhs.destination == rhs.destination
                && lhs.inverseName == rhs.inverseName
                && lhs.deleteRule == rhs.deleteRule
                && lhs.isToOneRelationship == rhs.isToOneRelationship
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(name)
            hasher.combine(destination)
            hasher.combine(inverseName)
            hasher.combine(deleteRule)
            hasher.combine(isToOneRelationship)
        }
    }

    public final class Entity: Hashable, @unchecked Sendable {
        public let name: String
        public let attributes: [Attribute]
        public let relationships: [Relationship]
        public let uniquenessConstraints: [[String]]
        public let indices: [[String]]
        public var attributesByName: [String: Attribute] {
            Dictionary(uniqueKeysWithValues: attributes.map { ($0.name, $0) })
        }
        public var relationshipsByName: [String: Relationship] {
            Dictionary(uniqueKeysWithValues: relationships.map { ($0.name, $0) })
        }

        init(from modelSchema: ModelSchema) {
            self.name = modelSchema.tableName
            self.attributes = modelSchema.attributes.map { attr in
                Attribute(
                    name: attr.name,
                    originalName: attr.originalName,
                    options: attr.options,
                    valueType: attr.valueType,
                    isOptional: attr.isOptional,
                    isUnique: attr.isUnique,
                    isTransient: attr.isEphemeral,
                    hashModifier: attr.hashModifier
                )
            }
            self.relationships = modelSchema.relationships.map { rel in
                Relationship(
                    name: rel.name,
                    originalName: rel.originalName,
                    deleteRule: rel.deleteRule,
                    destination: rel.destinationTable,
                    inverseName: rel.inverseName,
                    isToOneRelationship: !rel.isToMany,
                    minimumModelCount: rel.minimumModelCount,
                    maximumModelCount: rel.maximumModelCount
                )
            }
            self.uniquenessConstraints = modelSchema.uniqueConstraints
            self.indices = modelSchema.compositeIndices
        }

        public static func == (lhs: Entity, rhs: Entity) -> Bool {
            lhs.name == rhs.name
                && lhs.attributes == rhs.attributes
                && lhs.relationships == rhs.relationships
                && lhs.uniquenessConstraints == rhs.uniquenessConstraints
                && lhs.indices == rhs.indices
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(name)
            hasher.combine(attributes)
            hasher.combine(relationships)
            hasher.combine(uniquenessConstraints)
            hasher.combine(indices)
        }
    }

    public let version: Version
    public let entities: [Entity]
    public let entitiesByName: [String: Entity]
    let modelSchemas: [ModelSchema]

    public init(_ types: [any PersistentModel.Type] = [], version: Version = Version(1, 0, 0)) {
        self.version = version
        let built = types.map { $0._buildModelSchema() }
        self.modelSchemas = built
        let ents = built.map(Entity.init(from:))
        self.entities = ents
        self.entitiesByName = Dictionary(ents.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    public convenience init(_ types: any PersistentModel.Type..., version: Version = Version(1, 0, 0)) {
        self.init(types, version: version)
    }

    public convenience init(versionedSchema: any VersionedSchema.Type) {
        self.init(versionedSchema.models, version: versionedSchema.versionIdentifier)
    }

    init(modelSchemas: [ModelSchema], version: Version = Version(1, 0, 0)) {
        self.version = version
        self.modelSchemas = modelSchemas
        let ents = modelSchemas.map(Entity.init(from:))
        self.entities = ents
        self.entitiesByName = Dictionary(ents.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    public func entity(for type: any PersistentModel.Type) -> Entity? {
        entitiesByName[entityName(for: type)]
    }

    public func entityName(for type: any PersistentModel.Type) -> String {
        type._tableName
    }

    public static func == (lhs: Schema, rhs: Schema) -> Bool {
        lhs.version == rhs.version && lhs.entities == rhs.entities
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(version)
        hasher.combine(entities)
    }
}

// MARK: - Versioned Schema & Migration Plan (Native SwiftData API)

/// A versioned snapshot of the model types in a store.
public protocol VersionedSchema {
    static var versionIdentifier: Schema.Version { get }
    static var models: [any PersistentModel.Type] { get }
}

/// One step between two consecutive schema versions.
public enum MigrationStage: @unchecked Sendable {
    case lightweight(
        fromVersion: any VersionedSchema.Type,
        toVersion: any VersionedSchema.Type
    )
    case custom(
        fromVersion: any VersionedSchema.Type,
        toVersion: any VersionedSchema.Type,
        willMigrate: (@Sendable (ModelContext) throws -> Void)? = nil,
        didMigrate: (@Sendable (ModelContext) throws -> Void)? = nil
    )

    var fromSchemaType: any VersionedSchema.Type {
        switch self {
        case .lightweight(let from, _), .custom(let from, _, _, _): return from
        }
    }

    var toSchemaType: any VersionedSchema.Type {
        switch self {
        case .lightweight(_, let to), .custom(_, let to, _, _): return to
        }
    }
}

/// Declares the ordered schema versions and migration stages for a `ModelContainer`.
public protocol SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { get }
    static var stages: [MigrationStage] { get }
}

// MARK: - SwiftDataError

/// Standard errors matching Apple's `SwiftData.SwiftDataError`.
public struct SwiftDataError: Error, Hashable, CustomStringConvertible, Sendable {
    public let code: Int
    public let message: String

    private init(_ code: Int, _ message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { message }

    public static let loadIssueModelContainer = SwiftDataError(1, "Failed to load model container")
    public static let loadIssueModelContext = SwiftDataError(2, "Failed to load model context")
    public static let missingModelContainer = SwiftDataError(3, "Missing model container")
    public static let unsupportedFeature = SwiftDataError(4, "Unsupported feature")
    public static let unsupportedRelationship = SwiftDataError(5, "Unsupported relationship")
    public static let invalidSchema = SwiftDataError(6, "Invalid schema")
    public static let storeReadOnly = SwiftDataError(7, "Model configuration does not allow saving")
}
