// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation

// MARK: - ModelConfiguration

public struct ModelConfiguration: Identifiable, Hashable, @unchecked Sendable {
    public struct GroupContainer: Hashable, Sendable {
        enum Kind: Hashable { case automatic, none, identifier(String) }
        let kind: Kind
        private init(_ kind: Kind) { self.kind = kind }
        public static let automatic = GroupContainer(.automatic)
        public static let none = GroupContainer(.none)
        public static func identifier(_ identifier: String) -> GroupContainer { GroupContainer(.identifier(identifier)) }
    }

    public struct CloudKitDatabase: Hashable, Sendable {
        enum Kind: Hashable { case automatic, none, `private`(String) }
        let kind: Kind
        private init(_ kind: Kind) { self.kind = kind }
        public static let automatic = CloudKitDatabase(.automatic)
        public static let none = CloudKitDatabase(.none)
        public static func `private`(_ privateDBName: String) -> CloudKitDatabase { CloudKitDatabase(.private(privateDBName)) }
    }

    public var id: String { "\(name):\(isStoredInMemoryOnly ? "memory" : url.path)" }
    public var name: String
    public var schema: Schema?
    public var url: URL
    public var isStoredInMemoryOnly: Bool
    public var allowsSave: Bool
    public var groupContainer: GroupContainer
    public var cloudKitDatabase: CloudKitDatabase

    public init(
        _ name: String? = nil,
        schema: Schema? = nil,
        isStoredInMemoryOnly: Bool = false,
        allowsSave: Bool = true,
        groupContainer: GroupContainer = .automatic,
        cloudKitDatabase: CloudKitDatabase = .automatic
    ) {
        let resolvedName = name ?? "default"
        self.name = resolvedName
        self.schema = schema
        self.isStoredInMemoryOnly = isStoredInMemoryOnly
        self.allowsSave = allowsSave
        self.groupContainer = groupContainer
        self.cloudKitDatabase = cloudKitDatabase
        self.url = Self.defaultStoreURL(name: resolvedName)
    }

    public init(
        _ name: String? = nil,
        schema: Schema? = nil,
        url: URL,
        allowsSave: Bool = true,
        cloudKitDatabase: CloudKitDatabase = .automatic
    ) {
        self.name = name ?? url.deletingPathExtension().lastPathComponent
        self.schema = schema
        self.url = url
        self.isStoredInMemoryOnly = false
        self.allowsSave = allowsSave
        self.groupContainer = .none
        self.cloudKitDatabase = cloudKitDatabase
    }

    public init(
        for forTypes: any PersistentModel.Type...,
        name: String? = nil,
        isStoredInMemoryOnly: Bool = false,
        allowsSave: Bool = true,
        groupContainer: GroupContainer = .automatic,
        cloudKitDatabase: CloudKitDatabase = .automatic
    ) {
        self.init(
            name,
            schema: forTypes.isEmpty ? nil : Schema(forTypes),
            isStoredInMemoryOnly: isStoredInMemoryOnly,
            allowsSave: allowsSave,
            groupContainer: groupContainer,
            cloudKitDatabase: cloudKitDatabase
        )
    }

    /// Convenience compatibility initializer matching earlier `AtomicData` / `SwiftArkData` call sites.
    public init(url: URL?, isStoredInMemoryOnly: Bool = false, allowsSave: Bool = true) {
        if let url {
            self.init(nil, schema: nil, url: url, allowsSave: allowsSave)
            self.isStoredInMemoryOnly = isStoredInMemoryOnly
        } else {
            self.init(nil, schema: nil, isStoredInMemoryOnly: isStoredInMemoryOnly, allowsSave: allowsSave)
        }
    }

    public static let `default` = ModelConfiguration()

    public static func defaultStoreURL(name: String = "default") -> URL {
        let environment = ProcessInfo.processInfo.environment
        let base = environment["APPDATA"].map(URL.init(fileURLWithPath:))
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("AtomicData", isDirectory: true)
            .appendingPathComponent("\(name).store")
    }
}

public enum ModelContainerError: Error, CustomStringConvertible {
    case invalidSchema(String)
    case fileSystem(String)
    case storeFailure(String)
    public var description: String {
        switch self { case .invalidSchema(let s), .fileSystem(let s), .storeFailure(let s): s }
    }
}

// MARK: - ModelContainer

/// Owns the SQLite store, its schema, and its `mainContext`.
public final class ModelContainer: @unchecked Sendable {
    let database: SQLiteDatabase
    let _mainContextStorageLock = NSLock()
    private var _mainContextBox: ModelContext?
    var _mainContext: ModelContext {
        _mainContextStorageLock.lock()
        defer { _mainContextStorageLock.unlock() }
        if let existing = _mainContextBox { return existing }
        let ctx = ModelContext(container: self)
        _mainContextBox = ctx
        return ctx
    }

    /// The primary context bound to the main actor, matching native `SwiftData.ModelContainer.mainContext`.
    @MainActor public var mainContext: ModelContext { _mainContext }

    public let schema: Schema
    public let configurations: Set<ModelConfiguration>
    public let configuration: ModelConfiguration
    public let migrationPlan: (any SchemaMigrationPlan.Type)?
    var storeIdentifier: String { configuration.id }

    private let schemasByType: [ObjectIdentifier: ModelSchema]
    let schemasByTable: [String: ModelSchema]

    private let contextLock = NSLock()
    private final class WeakContextBox {
        weak var context: ModelContext?
        init(_ context: ModelContext) { self.context = context }
    }
    private var registeredContexts: [WeakContextBox] = []

    // MARK: - Native SwiftData Initializers

    public convenience init(
        for forTypes: any PersistentModel.Type...,
        migrationPlan: (any SchemaMigrationPlan.Type)? = nil,
        configurations: ModelConfiguration...
    ) throws {
        let schema = Schema(forTypes)
        try self.init(for: schema, migrationPlan: migrationPlan, configurations: configurations)
    }

    public convenience init(
        for schema: Schema,
        migrationPlan: (any SchemaMigrationPlan.Type)? = nil,
        configurations: ModelConfiguration...
    ) throws {
        try self.init(for: schema, migrationPlan: migrationPlan, configurations: configurations)
    }

    public init(
        for schema: Schema,
        migrationPlan: (any SchemaMigrationPlan.Type)? = nil,
        configurations: [ModelConfiguration]
    ) throws {
        let resolvedConfigs = configurations.isEmpty ? [ModelConfiguration.default] : configurations
        let primaryConfig = resolvedConfigs[0]
        let rawSchemas = schema.modelSchemas
        guard !rawSchemas.isEmpty else {
            throw ModelContainerError.invalidSchema("At least one model type is required")
        }

        let (resolvedSchemas, byType, byTable) = try Self.validateAndInferRelationships(rawSchemas)

        self.schema = Schema(modelSchemas: resolvedSchemas, version: schema.version)
        self.configurations = Set(resolvedConfigs)
        self.configuration = primaryConfig
        self.migrationPlan = migrationPlan
        self.schemasByType = byType
        self.schemasByTable = byTable

        let location: String
        if primaryConfig.isStoredInMemoryOnly {
            location = ":memory:"
        } else {
            let file = primaryConfig.url
            do { try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true) }
            catch { throw ModelContainerError.fileSystem(error.localizedDescription) }
            location = file.path
        }
        do {
            self.database = try SQLiteDatabase(path: location)
        } catch {
            if let sqliteError = error as? SQLiteError {
                throw ModelContainerError.storeFailure(sqliteError.description)
            }
            throw error
        }

        do {
            if !primaryConfig.isStoredInMemoryOnly {
                try database.execute("PRAGMA journal_mode = WAL")
            }
            if let migrationPlan {
                try Self.apply(migrationPlan, database: database, primaryConfig: primaryConfig)
                try database.transaction {
                    try Self.prepareHistoryTables(database: database)
                    for s in resolvedSchemas { try Self.prepareJoinTables(s, database: database) }
                }
            } else {
                try database.transaction {
                    try Self.prepareHistoryTables(database: database)
                    for s in resolvedSchemas {
                        try Self.prepareTable(s, database: database)
                        try Self.prepareJoinTables(s, database: database)
                    }
                }
            }
        } catch {
            if let sqliteError = error as? SQLiteError {
                throw ModelContainerError.storeFailure(sqliteError.description)
            }
            throw error
        }
    }

    /// Creates a container from pre-erased schemas (compatibility helper).
    public convenience init(schemas: [ModelSchema], configurations: ModelConfiguration = .default) throws {
        try self.init(for: Schema(modelSchemas: schemas), migrationPlan: nil, configurations: [configurations])
    }

    /// Internal lightweight container sharing an already-open SQLite handle (used during custom migration stages).
    init(migrationSchemas rawSchemas: [ModelSchema], database: SQLiteDatabase, configuration: ModelConfiguration) throws {
        let (resolvedSchemas, byType, byTable) = try Self.validateAndInferRelationships(rawSchemas)
        self.schema = Schema(modelSchemas: resolvedSchemas)
        self.configurations = [configuration]
        self.configuration = configuration
        self.migrationPlan = nil
        self.schemasByType = byType
        self.schemasByTable = byTable
        self.database = database
    }

    // MARK: - Context Registration & Multi-Context Sync

    func registerContext(_ context: ModelContext) {
        contextLock.lock(); defer { contextLock.unlock() }
        registeredContexts.removeAll { $0.context == nil }
        if !registeredContexts.contains(where: { $0.context === context }) {
            registeredContexts.append(WeakContextBox(context))
        }
    }

    func notifyContextDidSave(_ source: ModelContext, changedTables: Set<String>) {
        contextLock.lock()
        registeredContexts.removeAll { $0.context == nil }
        let peers = registeredContexts.compactMap(\.context).filter { $0 !== source }
        contextLock.unlock()
        guard !peers.isEmpty else { return }
        for peer in peers {
            peer.handleRemoteSave(changedTables: changedTables)
        }
    }

    // MARK: - Data Management

    /// Deletes all rows across all registered model tables and clears active contexts.
    public func deleteAllData() {
        _ = try? database.transaction {
            var clearedPivots = Set<String>()
            for s in schemas {
                for rel in s.relationships {
                    if let jt = rel.joinTable, clearedPivots.insert(jt.tableName).inserted {
                        try database.execute("DELETE FROM \(quoted(jt.tableName))")
                    }
                }
                try database.execute("DELETE FROM \(quoted(s.tableName))")
            }
        }
        contextLock.lock()
        let allContexts = registeredContexts.compactMap(\.context)
        contextLock.unlock()
        for ctx in allContexts {
            ctx.resetAfterExternalClear()
        }
    }

    /// Deletes all data and removes backing SQLite files when stored on disk.
    public func erase() throws {
        deleteAllData()
        database.close()
        guard !configuration.isStoredInMemoryOnly else { return }
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let path = configuration.url.path + suffix
            if fm.fileExists(atPath: path) {
                do {
                    try fm.removeItem(atPath: path)
                } catch {
                    if suffix.isEmpty { throw error }
                }
            }
        }
    }

    public var schemas: [ModelSchema] { Array(schemasByTable.values) }

    func schema<Model: PersistentModel>(for modelType: Model.Type) throws -> ModelSchema {
        guard let schema = schemasByType[ObjectIdentifier(modelType)] else {
            throw ModelContainerError.invalidSchema("\(modelType.tableName) is not registered in this model container")
        }
        return schema
    }

    // MARK: - Schema Validation & Automatic Inverse Inference

    private static func validateAndInferRelationships(
        _ rawSchemas: [ModelSchema]
    ) throws -> ([ModelSchema], [ObjectIdentifier: ModelSchema], [String: ModelSchema]) {
        var byType: [ObjectIdentifier: ModelSchema] = [:]
        var byTable: [String: ModelSchema] = [:]
        var allSchemas: [ModelSchema] = []
        for s in rawSchemas {
            guard byType[s.modelIdentifier] == nil else {
                throw ModelContainerError.invalidSchema("Model \(s.tableName) was registered more than once")
            }
            guard byTable[s.tableName] == nil else {
                throw ModelContainerError.invalidSchema("More than one model uses table \(s.tableName)")
            }
            byType[s.modelIdentifier] = s
            byTable[s.tableName] = s
            allSchemas.append(s)
        }

        // Auto-discover transitively referenced relationship destination models (matching native SwiftData).
        var scanIndex = 0
        while scanIndex < allSchemas.count {
            let current = allSchemas[scanIndex]
            scanIndex += 1
            for rel in current.relationships where byTable[rel.destinationTable] == nil {
                let discovered = rel.destinationBuildSchema()
                if byType[discovered.modelIdentifier] == nil && byTable[discovered.tableName] == nil {
                    byType[discovered.modelIdentifier] = discovered
                    byTable[discovered.tableName] = discovered
                    allSchemas.append(discovered)
                }
            }
        }

        // Pass 1: Automatically infer missing inverse names when unambiguous (matching native SwiftData).
        var inferredSchemas: [ModelSchema] = []
        for s in allSchemas {
            var updatedRels: [AnyRelationship] = []
            for var rel in s.relationships {
                guard let dest = byTable[rel.destinationTable] else {
                    throw ModelContainerError.invalidSchema(
                        "Relationship \(s.tableName).\(rel.name) points to unregistered model \(rel.destinationTable)"
                    )
                }
                if rel.inverseName == nil {
                    // 1. Check if a relationship on `dest` explicitly declares `inverse: rel.name` pointing back to `s`.
                    if let explicitBack = dest.relationships.first(where: {
                        $0.destinationTable == s.tableName && $0.inverseName == rel.name
                    }) {
                        rel.inverseName = explicitBack.name
                    } else {
                        // 2. Otherwise, if `dest` has a unique complementary relationship pointing back to `s`, infer it.
                        // Prefer 1:N candidates first; if none, allow M:N candidate.
                        let nonM2M = dest.relationships.filter {
                            $0.destinationTable == s.tableName && ($0.inverseName == nil || $0.inverseName == rel.name)
                                && !(rel.isToMany && $0.isToMany)
                        }
                        if nonM2M.count == 1 {
                            rel.inverseName = nonM2M[0].name
                        } else if nonM2M.isEmpty {
                            let allBack = dest.relationships.filter {
                                $0.destinationTable == s.tableName && ($0.inverseName == nil || $0.inverseName == rel.name)
                            }
                            if allBack.count == 1 {
                                rel.inverseName = allBack[0].name
                            }
                        }
                    }
                }
                updatedRels.append(rel)
            }
            let updated = s.withRelationships(updatedRels)
            inferredSchemas.append(updated)
            byType[updated.modelIdentifier] = updated
            byTable[updated.tableName] = updated
        }

        // Pass 2: Validate all relationships and assign canonical join tables for M:N pairs.
        var finalizedSchemas: [ModelSchema] = []
        for s in inferredSchemas {
            var finalRels: [AnyRelationship] = []
            for var rel in s.relationships {
                guard let dest = byTable[rel.destinationTable] else {
                    throw ModelContainerError.invalidSchema(
                        "Relationship \(s.tableName).\(rel.name) points to unregistered model \(rel.destinationTable)"
                    )
                }
                if let inverseName = rel.inverseName {
                    guard let inverse = dest.relationships.first(where: { $0.name == inverseName }) else {
                        throw ModelContainerError.invalidSchema(
                            "Relationship \(s.tableName).\(rel.name) declares inverse \(inverseName) that does not exist on \(rel.destinationTable)"
                        )
                    }
                    guard inverse.destinationTable == s.tableName else {
                        throw ModelContainerError.invalidSchema(
                            "Inverse \(rel.destinationTable).\(inverseName) does not point back to \(s.tableName)"
                        )
                    }
                    if rel.isToMany && inverse.isToMany {
                        let leftKey = "\(s.tableName)_\(rel.name)"
                        let rightKey = "\(dest.tableName)_\(inverse.name)"
                        if leftKey <= rightKey {
                            rel.joinTable = ManyToManyJoinTable(
                                tableName: "_atomic_m2m_\(leftKey)_\(rightKey)",
                                ownerColumn: "a_pk",
                                targetColumn: "b_pk"
                            )
                        } else {
                            rel.joinTable = ManyToManyJoinTable(
                                tableName: "_atomic_m2m_\(rightKey)_\(leftKey)",
                                ownerColumn: "b_pk",
                                targetColumn: "a_pk"
                            )
                        }
                    }
                } else if rel.isToMany {
                    // Standalone unidirectional to-many: give it its own join table so it works seamlessly like native SwiftData.
                    let key = "\(s.tableName)_\(rel.name)_\(dest.tableName)"
                    rel.joinTable = ManyToManyJoinTable(
                        tableName: "_atomic_m2m_\(key)",
                        ownerColumn: "a_pk",
                        targetColumn: "b_pk"
                    )
                }
                finalRels.append(rel)
            }
            let finalized = s.withRelationships(finalRels)
            finalizedSchemas.append(finalized)
            byType[finalized.modelIdentifier] = finalized
            byTable[finalized.tableName] = finalized
        }
        return (finalizedSchemas, byType, byTable)
    }

    // MARK: - SQLite DDL

    static func prepareTable(_ schema: ModelSchema, database: SQLiteDatabase) throws {
        let attributes = schema.attributes.filter { !$0.isEphemeral }
        let relationColumns = schema.relationships.filter { !$0.isToMany }
        var names = Set<String>()
        for attribute in attributes {
            guard !attribute.name.isEmpty, attribute.name != "_pk", names.insert(attribute.name).inserted else {
                throw ModelContainerError.invalidSchema("Duplicate or reserved attribute name in \(schema.tableName)")
            }
        }
        for relationship in relationColumns {
            guard let storage = relationship.storageName, names.insert(storage).inserted else {
                throw ModelContainerError.invalidSchema("Duplicate or reserved relationship name in \(schema.tableName)")
            }
        }
        let columns = attributes.map { "\(quoted($0.name)) \($0.sqlType)" }
            + relationColumns.map { "\(quoted($0.storageName!)) INTEGER" }
        let body = (["\(quoted("_pk")) INTEGER PRIMARY KEY AUTOINCREMENT"] + columns).joined(separator: ", ")
        try database.execute("CREATE TABLE IF NOT EXISTS \(quoted(schema.tableName)) (\(body))")

        let info = try database.run("PRAGMA table_info(\(quoted(schema.tableName)))")
        let existing = Set(info.compactMap { row -> String? in
            guard row.count > 1, case .text(let name) = row[1] else { return nil }
            return name
        })
        for attribute in attributes where !existing.contains(attribute.name) {
            if let oldName = attribute.originalName, existing.contains(oldName) {
                try database.execute("ALTER TABLE \(quoted(schema.tableName)) RENAME COLUMN \(quoted(oldName)) TO \(quoted(attribute.name))")
            } else {
                try database.execute("ALTER TABLE \(quoted(schema.tableName)) ADD COLUMN \(quoted(attribute.name)) \(attribute.sqlType)")
            }
        }
        for relationship in relationColumns {
            let storage = relationship.storageName!
            if !existing.contains(storage) {
                if let oldName = relationship.originalName, existing.contains(oldName) {
                    try database.execute("ALTER TABLE \(quoted(schema.tableName)) RENAME COLUMN \(quoted(oldName)) TO \(quoted(storage))")
                } else {
                    try database.execute("ALTER TABLE \(quoted(schema.tableName)) ADD COLUMN \(quoted(storage)) INTEGER")
                }
            }
        }
        for attribute in attributes where attribute.isUnique {
            let index = quoted("_atomic_unique_\(schema.tableName)_\(attribute.name)")
            do {
                try database.execute("CREATE UNIQUE INDEX IF NOT EXISTS \(index) ON \(quoted(schema.tableName)) (\(quoted(attribute.name)))")
            } catch {
                throw ModelContainerError.invalidSchema("Cannot apply uniqueness to \(schema.tableName).\(attribute.name): \(error)")
            }
        }
        for attribute in attributes where attribute.isIndexed && !attribute.isUnique {
            let index = quoted("_atomic_index_\(schema.tableName)_\(attribute.name)")
            try database.execute("CREATE INDEX IF NOT EXISTS \(index) ON \(quoted(schema.tableName)) (\(quoted(attribute.name)))")
        }
        // Composite #Unique constraints
        for (i, group) in schema.uniqueConstraints.enumerated() where !group.isEmpty {
            let cols = group.map(quoted).joined(separator: ", ")
            let index = quoted("_atomic_cunique_\(schema.tableName)_\(i)_\(group.joined(separator: "_"))")
            do {
                try database.execute("CREATE UNIQUE INDEX IF NOT EXISTS \(index) ON \(quoted(schema.tableName)) (\(cols))")
            } catch {
                throw ModelContainerError.invalidSchema("Cannot apply #Unique(\(group.joined(separator: ", "))) on \(schema.tableName): \(error)")
            }
        }
        // Composite #Index definitions
        for (i, group) in schema.compositeIndices.enumerated() where !group.isEmpty {
            let cols = group.map(quoted).joined(separator: ", ")
            let index = quoted("_atomic_cindex_\(schema.tableName)_\(i)_\(group.joined(separator: "_"))")
            try database.execute("CREATE INDEX IF NOT EXISTS \(index) ON \(quoted(schema.tableName)) (\(cols))")
        }
    }

    static func prepareJoinTables(_ schema: ModelSchema, database: SQLiteDatabase) throws {
        for rel in schema.relationships {
            guard let jt = rel.joinTable else { continue }
            let tbl = quoted(jt.tableName)
            try database.execute(
                "CREATE TABLE IF NOT EXISTS \(tbl) (\"a_pk\" INTEGER NOT NULL, \"b_pk\" INTEGER NOT NULL, PRIMARY KEY (\"a_pk\", \"b_pk\"))"
            )
            let revIndex = quoted("_idx_\(jt.tableName)_b")
            try database.execute("CREATE INDEX IF NOT EXISTS \(revIndex) ON \(tbl) (\"b_pk\")")
        }
    }

    static func prepareHistoryTables(database: SQLiteDatabase) throws {
        try database.execute("""
            CREATE TABLE IF NOT EXISTS "_atomic_history_tx" (
                "_tx" INTEGER PRIMARY KEY AUTOINCREMENT,
                "timestamp" REAL NOT NULL,
                "store_id" TEXT NOT NULL,
                "author" TEXT,
                "bundle_id" TEXT NOT NULL,
                "process_id" TEXT NOT NULL
            )
            """)
        try database.execute("""
            CREATE TABLE IF NOT EXISTS "_atomic_history_change" (
                "_cid" INTEGER PRIMARY KEY AUTOINCREMENT,
                "tx_id" INTEGER NOT NULL,
                "kind" TEXT NOT NULL,
                "entity" TEXT NOT NULL,
                "row_pk" INTEGER NOT NULL,
                "updated_cols" TEXT,
                "tombstone_json" BLOB
            )
            """)
        try database.execute("""
            CREATE INDEX IF NOT EXISTS "_idx_atomic_history_change_tx" ON "_atomic_history_change" ("tx_id")
            """)
    }

    // MARK: - Native SchemaMigrationPlan Execution

    private static func apply(
        _ plan: any SchemaMigrationPlan.Type,
        database: SQLiteDatabase,
        primaryConfig: ModelConfiguration
    ) throws {
        let schemaTypes = plan.schemas
        guard let first = schemaTypes.first, let latest = schemaTypes.last else {
            throw ModelContainerError.invalidSchema("A migration plan must contain at least one schema version")
        }
        let versions = schemaTypes.map { $0.versionIdentifier }
        guard Set(versions).count == versions.count else {
            throw ModelContainerError.invalidSchema("A migration plan cannot repeat schema versions")
        }

        try database.execute("CREATE TABLE IF NOT EXISTS \(quoted("_atomic_schema")) (\(quoted("version")) TEXT NOT NULL)")
        let stored = try database.run("SELECT \(quoted("version")) FROM \(quoted("_atomic_schema")) LIMIT 1").first?.first
        var current: Schema.Version
        if case .text(let text)? = stored {
            guard let decoded = Schema.Version(storedValue: text),
                  schemaTypes.contains(where: { $0.versionIdentifier == decoded }) else {
                throw ModelContainerError.invalidSchema("The store contains an unknown schema version")
            }
            current = decoded
        } else {
            let firstModels = first.models.map { $0._buildModelSchema() }
            let hasLegacyTables = try firstModels.contains { s in
                try !database.run("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [.text(s.tableName)]).isEmpty
            }
            if hasLegacyTables {
                current = try schemaTypes.last { schemaType in
                    let models = schemaType.models.map { $0._buildModelSchema() }
                    return try models.allSatisfy { s in
                        let info = try database.run("PRAGMA table_info(\(quoted(s.tableName)))")
                        let cols = Set(info.compactMap { row -> String? in
                            guard row.count > 1, case .text(let name) = row[1] else { return nil }
                            return name
                        })
                        return !cols.isEmpty && s.attributes.filter { !$0.isEphemeral }.allSatisfy { cols.contains($0.name) }
                    }
                }?.versionIdentifier ?? first.versionIdentifier
            } else {
                current = latest.versionIdentifier
            }
        }

        let stages = plan.stages
        while current < latest.versionIdentifier {
            guard let stage = stages.first(where: { $0.fromSchemaType.versionIdentifier == current }),
                  stage.toSchemaType.versionIdentifier > current,
                  let destination = schemaTypes.first(where: { $0.versionIdentifier == stage.toSchemaType.versionIdentifier }),
                  let sourceType = schemaTypes.first(where: { $0.versionIdentifier == current }) else {
                throw ModelContainerError.invalidSchema("No migration stage advances schema \(current) toward \(latest.versionIdentifier)")
            }

            let sourceModels = sourceType.models.map { $0._buildModelSchema() }
            let destModels = destination.models.map { $0._buildModelSchema() }

            switch stage {
            case .lightweight:
                try database.transaction {
                    for s in destModels { try prepareTable(s, database: database) }
                }
            case .custom(_, _, let willMigrate, let didMigrate):
                if let willMigrate {
                    let preContainer = try ModelContainer(migrationSchemas: sourceModels, database: database, configuration: primaryConfig)
                    let preContext = ModelContext(container: preContainer)
                    preContext.autosaveEnabled = false
                    try willMigrate(preContext)
                }
                try database.transaction {
                    for s in destModels { try prepareTable(s, database: database) }
                }
                if let didMigrate {
                    let postContainer = try ModelContainer(migrationSchemas: destModels, database: database, configuration: primaryConfig)
                    let postContext = ModelContext(container: postContainer)
                    postContext.autosaveEnabled = false
                    try didMigrate(postContext)
                }
            }

            let nextVersion = destination.versionIdentifier
            try database.transaction {
                try database.execute("DELETE FROM \(quoted("_atomic_schema"))")
                try database.execute("INSERT INTO \(quoted("_atomic_schema")) (\(quoted("version"))) VALUES (?)", [.text(nextVersion.description)])
            }
            current = nextVersion
        }

        let latestModels = latest.models.map { $0._buildModelSchema() }
        try database.transaction {
            for s in latestModels { try prepareTable(s, database: database) }
            try database.execute("DELETE FROM \(quoted("_atomic_schema"))")
            try database.execute("INSERT INTO \(quoted("_atomic_schema")) (\(quoted("version"))) VALUES (?)", [.text(latest.versionIdentifier.description)])
        }
    }
}
