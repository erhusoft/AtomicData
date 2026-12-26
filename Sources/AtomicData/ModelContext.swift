// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation
import AtomicCore
import AtomicUI

/// The unit of work for a `ModelContainer`, tracking inserted, changed, and deleted models.
public final class ModelContext: Observable, Equatable, @unchecked Sendable {
    public private(set) weak var container: ModelContainer?
    public var autosaveEnabled = true
    public var author: String?
    public var undoManager: UndoManager?

    private let database: SQLiteDatabase

    public convenience init(_ container: ModelContainer) {
        self.init(container: container, autosaveEnabled: false)
    }

    init(container: ModelContainer, autosaveEnabled: Bool = true) {
        self.container = container
        self.autosaveEnabled = autosaveEnabled
        self.database = container.database
        container.registerContext(self)
    }

    public static func == (lhs: ModelContext, rhs: ModelContext) -> Bool {
        lhs === rhs
    }

    // MARK: - Notifications (Native SwiftData API)

    public static let willSave = Notification.Name("AtomicDataModelContextWillSave")
    public static let didSave = Notification.Name("AtomicDataModelContextDidSave")

    public enum NotificationKey: String, Hashable, Sendable {
        case insertedIdentifiers
        case updatedIdentifiers
        case deletedIdentifiers
        case invalidatedAllIdentifiers
        case queryGeneration
    }

    // MARK: - Internal State

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var byRow: [String: [Int64: Entry]] = [:]
    private var live: [String: [AnyObject]] = [:]
    private var loadedTables = Set<String>()
    private var allLoaded = false
    private var edited = Set<ObjectIdentifier>()
    private var processingScheduled = false
    private var transactionInProgress = false
    private var isApplyingUndo = false
    private var queryAnimation: Animation?

    final class Entry {
        let model: AnyObject
        let table: String
        let schema: ModelSchema
        var row: Int64?
        var deleted = false
        var relationshipSnapshot: [String: [ObjectIdentifier]] = [:]
        var manyToManySnapshot: [String: [Int64]] = [:]
        var foreignKeys: [String: Int64?] = [:]
        weak var context: ModelContext?
        var snapshot: [SQLValue]
        var lastUndoValues: [SQLValue]

        init(model: AnyObject, table: String, schema: ModelSchema, row: Int64?, context: ModelContext?) {
            self.model = model
            self.table = table
            self.schema = schema
            self.row = row
            self.context = context
            self.snapshot = []
            self.lastUndoValues = []
            let initial = (try? currentValues()) ?? []
            self.snapshot = initial
            self.lastUndoValues = Array(initial.prefix(persistedAttributes.count))
        }

        var persistedAttributes: [AnyAttribute] {
            schema.attributes.filter { !$0.isEphemeral }
        }

        func currentScalarValues() throws -> [SQLValue] {
            try persistedAttributes.map { try $0.read(model) }
        }

        func currentValues() throws -> [SQLValue] {
            try currentScalarValues() +
            schema.relationships.filter { !$0.isToMany }.map { relationship in
                if let related = relationship.readRelated(model).first,
                   let pk = context?.rowID(for: related) {
                    return SQLValue.integer(pk)
                }
                return SQLValue.null
            }
        }

        func currentManyToManySnapshot() -> [String: [Int64]] {
            var map: [String: [Int64]] = [:]
            for rel in schema.relationships where rel.isManyToMany {
                let pks = rel.readRelated(model).map { related -> Int64 in
                    context?.rowID(for: related) ?? -Int64(abs(ObjectIdentifier(related).hashValue))
                }
                map[rel.name] = pks
            }
            return map
        }

        var hasManyToManyChanges: Bool {
            let m2m = schema.relationships.filter(\.isManyToMany)
            guard !m2m.isEmpty else { return false }
            let current = currentManyToManySnapshot()
            for rel in m2m {
                if (current[rel.name] ?? []) != (manyToManySnapshot[rel.name] ?? []) {
                    return true
                }
            }
            return false
        }

        var isInserted: Bool { row == nil && !deleted }
        var isUpdated: Bool {
            guard row != nil, !deleted else { return false }
            if hasManyToManyChanges { return true }
            guard let current = try? currentValues() else { return true }
            return current != snapshot
        }

        var needsSave: Bool {
            if row == nil || deleted { return true }
            if hasManyToManyChanges { return true }
            guard let current = try? currentValues() else { return true }
            return current != snapshot
        }
    }

    private let registrar = ObservationRegistrar()
    private var _version = 0

    var version: Int {
        registrar.access(self, keyPath: \.version)
        return _version
    }

    private func bump() {
        if let queryAnimation {
            withAnimation(queryAnimation) {
                registrar.withMutation(of: self, keyPath: \.version) { _version += 1 }
            }
        } else {
            registrar.withMutation(of: self, keyPath: \.version) { _version += 1 }
        }
    }

    func setQueryAnimation(_ animation: Animation?) { queryAnimation = animation }

    /// Number of models this context has built so far (for tests).
    var materializedCount: Int { entries.count }

    func rowID(for model: AnyObject) -> Int64? {
        entries[ObjectIdentifier(model)]?.row
    }

    func modelHasChanges(_ model: AnyObject) -> Bool {
        entries[ObjectIdentifier(model)]?.needsSave ?? false
    }

    func modelIsDeleted(_ model: AnyObject) -> Bool {
        entries[ObjectIdentifier(model)]?.deleted ?? false
    }

    // MARK: - Pending Change Inspection (Native SwiftData API)

    public var hasChanges: Bool { entries.values.contains { $0.needsSave } }

    public var insertedModelsArray: [any PersistentModel] {
        entries.values.filter(\.isInserted).compactMap { $0.model as? any PersistentModel }
    }

    public var changedModelsArray: [any PersistentModel] {
        entries.values.filter(\.isUpdated).compactMap { $0.model as? any PersistentModel }
    }

    public var deletedModelsArray: [any PersistentModel] {
        entries.values.filter(\.deleted).compactMap { $0.model as? any PersistentModel }
    }

    // MARK: - Loading

    private func ensureLoaded() throws {
        guard !allLoaded else { return }
        guard let container else { return }
        for schema in container.schemas where !lazyTables.contains(schema.tableName) {
            try loadTable(schema)
        }
        allLoaded = container.schemas.allSatisfy { loadedTables.contains($0.tableName) }
    }

    private lazy var lazyTables: Set<String> = {
        guard let container else { return [] }
        return Set(container.schemas.map(\.tableName))
    }()

    private func columnList(_ schema: ModelSchema) -> String {
        let attrs = schema.attributes.filter { !$0.isEphemeral }.map(\.name)
        let fkColumns = schema.relationships.filter { !$0.isToMany }.map { $0.storageName! }
        return (["_pk"] + attrs + fkColumns).map(quoted).joined(separator: ", ")
    }

    /// Builds the model for one stored row and registers it. The caller has checked that the row is not loaded yet.
    private func materialize(_ schema: ModelSchema, row: [SQLValue], pk: Int64) throws -> AnyObject {
        let table = schema.tableName
        let model = schema.makeModel()
        PersistentIdentifierRegistry.shared.assign(
            PersistentIdentifier(entityName: table, rawValue: pk), to: model
        )
        ModelRuntimeRegistry.shared.attach(model, to: self)
        var index = 1
        for attribute in schema.attributes where !attribute.isEphemeral {
            try attribute.write(model, row[index])
            index += 1
        }
        var fkMap: [String: Int64?] = [:]
        for relationship in schema.relationships where !relationship.isToMany {
            let value = row[index]
            index += 1
            if case .integer(let x) = value { fkMap[relationship.name] = x } else { fkMap[relationship.name] = nil }
        }
        let entry = Entry(model: model, table: table, schema: schema, row: pk, context: self)
        entry.foreignKeys = fkMap
        entries[ObjectIdentifier(model)] = entry
        byRow[table, default: [:]][pk] = entry
        live[table, default: []].append(model)
        try hydrateRelationships(for: entry)
        let hydratedValues = (try? entry.currentValues()) ?? []
        entry.snapshot = hydratedValues
        entry.lastUndoValues = Array(hydratedValues.prefix(entry.persistedAttributes.count))
        entry.relationshipSnapshot = Dictionary(uniqueKeysWithValues: schema.relationships.map {
            ($0.name, $0.readRelated(model).map(ObjectIdentifier.init))
        })
        entry.manyToManySnapshot = entry.currentManyToManySnapshot()
        watch(entry)
        return model
    }

    private func loadTable(_ schema: ModelSchema) throws {
        let table = schema.tableName
        guard !loadedTables.contains(table) else { return }
        for row in try database.run("SELECT \(columnList(schema)) FROM \(quoted(table)) ORDER BY _pk") {
            guard case .integer(let pk) = row[0], byRow[table]?[pk] == nil else { continue }
            _ = try materialize(schema, row: row, pk: pk)
        }
        let existing = live[table] ?? []
        let saved = existing.filter { entries[ObjectIdentifier($0)]?.row != nil }
            .sorted { (entries[ObjectIdentifier($0)]?.row ?? 0) < (entries[ObjectIdentifier($1)]?.row ?? 0) }
        live[table] = saved + existing.filter { entries[ObjectIdentifier($0)]?.row == nil }
        loadedTables.insert(table)
        if let container { allLoaded = container.schemas.allSatisfy { loadedTables.contains($0.tableName) } }
    }

    private func hydrateRelationships(for entry: Entry) throws {
        guard let container else { return }
        let model = entry.model
        for relationship in entry.schema.relationships where !relationship.isToMany {
            var related: AnyObject?
            if let foreignKey = entry.foreignKeys[relationship.name] ?? nil,
               let existing = byRow[relationship.destinationTable]?[foreignKey] {
                related = existing.model
            } else if let foreignKey = entry.foreignKeys[relationship.name] ?? nil,
                      let destination = container.schemasByTable[relationship.destinationTable] {
                let sql = "SELECT \(columnList(destination)) FROM \(quoted(destination.tableName)) WHERE _pk = ?"
                if let row = try database.run(sql, [.integer(foreignKey)]).first {
                    related = try materialize(destination, row: row, pk: foreignKey)
                }
            }
            relationship.writeRelated(model, related.map { [$0] } ?? [])
        }

        for relationship in entry.schema.relationships where relationship.isToMany {
            if let jt = relationship.joinTable, let destination = container.schemasByTable[relationship.destinationTable] {
                let sql = "SELECT \(quoted(jt.targetColumn)) FROM \(quoted(jt.tableName)) WHERE \(quoted(jt.ownerColumn)) = ? ORDER BY rowid"
                var related: [AnyObject] = []
                for row in try database.run(sql, [.integer(entry.row ?? 0)]) {
                    guard case .integer(let targetPK) = row.first else { continue }
                    if let existing = byRow[destination.tableName]?[targetPK] {
                        related.append(existing.model)
                    } else {
                        let destSQL = "SELECT \(columnList(destination)) FROM \(quoted(destination.tableName)) WHERE _pk = ?"
                        if let destRow = try database.run(destSQL, [.integer(targetPK)]).first {
                            related.append(try materialize(destination, row: destRow, pk: targetPK))
                        }
                    }
                }
                relationship.writeRelated(model, related)
                continue
            }
            guard let inverseName = relationship.inverseName,
                  let destination = container.schemasByTable[relationship.destinationTable],
                  let inverse = destination.relationships.first(where: { $0.name == inverseName }),
                  !inverse.isToMany, let foreignKeyColumn = inverse.storageName else {
                relationship.writeRelated(model, [])
                continue
            }
            let sql = "SELECT \(columnList(destination)) FROM \(quoted(destination.tableName)) WHERE \(quoted(foreignKeyColumn)) = ? ORDER BY _pk"
            var related = try database.run(sql, [.integer(entry.row ?? 0)]).compactMap { row -> AnyObject? in
                guard case .integer(let pk) = row.first else { return nil }
                if let existing = byRow[destination.tableName]?[pk] { return existing.model }
                return try materialize(destination, row: row, pk: pk)
            }
            let known = Set(related.map(ObjectIdentifier.init))
            related += (live[destination.tableName] ?? []).filter { child in
                guard entries[ObjectIdentifier(child)]?.row == nil,
                      inverse.readRelated(child).first === model else { return false }
                return !known.contains(ObjectIdentifier(child))
            }
            relationship.writeRelated(model, related)
        }
    }

    // MARK: - Multi-Context Refresh & External Clear

    func handleRemoteSave(changedTables: Set<String>) {
        let work = { [weak self] in
            guard let self else { return }
            // Refresh unmodified cached entries for changed tables and allow lazy re-reads.
            for table in changedTables {
                self.loadedTables.remove(table)
                self.allLoaded = false
                if let rows = self.byRow[table], let schema = self.container?.schemasByTable[table] {
                    for (pk, entry) in rows where !entry.needsSave {
                        let sql = "SELECT \(self.columnList(schema)) FROM \(quoted(table)) WHERE _pk = ?"
                        if let row = try? self.database.run(sql, [.integer(pk)]).first {
                            var idx = 1
                            for attr in schema.attributes where !attr.isEphemeral {
                                try? attr.write(entry.model, row[idx])
                                idx += 1
                            }
                            entry.snapshot = (try? entry.currentValues()) ?? []
                        } else {
                            // Row was deleted remotely.
                            ModelRuntimeRegistry.shared.detach(entry.model)
                            self.entries[ObjectIdentifier(entry.model)] = nil
                            self.byRow[table]?[pk] = nil
                            self.live[table]?.removeAll { $0 === entry.model }
                        }
                    }
                }
            }
            self.bump()
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    func resetAfterExternalClear() {
        for entry in entries.values {
            ModelRuntimeRegistry.shared.detach(entry.model)
            PersistentIdentifierRegistry.shared.remove(entry.model)
        }
        entries.removeAll()
        byRow.removeAll()
        live.removeAll()
        loadedTables.removeAll()
        allLoaded = false
        edited.removeAll()
        bump()
    }

    // MARK: - Observation & Undo

    private func registerUndoAction(_ action: @escaping () -> Void) {
        guard let undoManager else { return }
        #if canImport(Darwin)
        undoManager.registerUndo(withTarget: self) { _ in action() }
        #else
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                undoManager.registerUndo(withTarget: self) { _ in action() }
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, let um = self.undoManager else { return }
                MainActor.assumeIsolated {
                    um.registerUndo(withTarget: self) { _ in action() }
                }
            }
        }
        #endif
    }

    private func recordPropertyUndoIfNeeded(_ entry: Entry) {
        guard undoManager != nil, !isApplyingUndo, !entry.deleted else { return }
        guard let current = try? entry.currentScalarValues(), current != entry.lastUndoValues else { return }
        let previous = entry.lastUndoValues
        entry.lastUndoValues = current
        registerUndoAction { [weak self, weak entry] in
            guard let self, let entry else { return }
            self.applyUndoScalarSnapshot(previous, to: entry)
        }
    }

    private func applyUndoScalarSnapshot(_ values: [SQLValue], to entry: Entry) {
        let currentBefore = (try? entry.currentScalarValues()) ?? entry.lastUndoValues
        isApplyingUndo = true
        for (attribute, value) in zip(entry.persistedAttributes, values) {
            try? attribute.write(entry.model, value)
        }
        entry.lastUndoValues = values
        isApplyingUndo = false
        registerUndoAction { [weak self, weak entry] in
            guard let self, let entry else { return }
            self.applyUndoScalarSnapshot(currentBefore, to: entry)
        }
        bump()
    }

    private func watch(_ entry: Entry) {
        let id = ObjectIdentifier(entry.model)
        withObservationTracking {
            _ = try? entry.currentValues()
            for rel in entry.schema.relationships where rel.isManyToMany {
                _ = rel.readRelated(entry.model)
            }
        } onChange: { [weak self] in
            if Thread.isMainThread { self?.modelWillChange(id) }
            else { DispatchQueue.main.async { [weak self] in self?.modelWillChange(id) } }
        }
    }

    private func modelWillChange(_ id: ObjectIdentifier) {
        edited.insert(id)
        scheduleProcessing()
    }

    private func changed() {
        bump()
        scheduleProcessing()
    }

    private func scheduleProcessing() {
        guard !processingScheduled else { return }
        processingScheduled = true
        DispatchQueue.main.async { [weak self] in self?.processPendingChanges() }
    }

    public func processPendingChanges() {
        processingScheduled = false
        if !edited.isEmpty {
            let ids = edited
            edited.removeAll()
            for id in ids {
                if let entry = entries[id] {
                    recordPropertyUndoIfNeeded(entry)
                    watch(entry)
                }
            }
            reconcileAllRelationships()
            bump()
        }
        guard autosaveEnabled else { return }
        do { try save() } catch { print("AtomicData: autosave failed: \(error)") }
    }

    // MARK: - Inserts / Deletes

    public func insert<T: PersistentModel>(_ model: T) {
        let id = ObjectIdentifier(model)
        if let current = entries[id], current.table != T.tableName { return }
        guard let container, let schema = try? container.schema(for: T.self) else {
            print("AtomicData: cannot insert unregistered model type \(T.tableName)")
            return
        }
        if let entry = entries[id] {
            guard entry.deleted else { return }
            entry.deleted = false
            live[entry.table, default: []].append(model)
        } else {
            do { try ensureLoaded() }
            catch {
                print("AtomicData: cannot load the store before insert: \(error)")
                return
            }
            ModelRuntimeRegistry.shared.attach(model, to: self)
            let entry = Entry(model: model, table: T.tableName, schema: schema, row: nil, context: self)
            entries[id] = entry
            live[T.tableName, default: []].append(model)
            var snapshot: [String: [ObjectIdentifier]] = [:]
            for relationship in schema.relationships {
                snapshot[relationship.name] = []
            }
            entry.relationshipSnapshot = snapshot
            let vals = (try? entry.currentValues()) ?? []
            entry.snapshot = vals
            entry.lastUndoValues = Array(vals.prefix(entry.persistedAttributes.count))
            entry.manyToManySnapshot = [:]
            watch(entry)
        }
        registerUndoAction { [weak self, model] in
            self?.delete(model)
        }
        changed()
    }

    public func delete<T: PersistentModel>(_ model: T) {
        let id = ObjectIdentifier(model)
        guard let entry = entries[id], entry.table == T.tableName else { return }
        guard !entry.deleted else { return }
        live[entry.table]?.removeAll { $0 === model }
        if entry.row == nil {
            ModelRuntimeRegistry.shared.detach(model)
            entries[id] = nil
        } else {
            entry.deleted = true
        }
        registerUndoAction { [weak self, model] in
            self?.insert(model)
        }
        changed()
    }

    public func delete<T: PersistentModel>(
        model: T.Type,
        where predicate: Predicate<T>? = nil,
        includeSubclasses: Bool = true
    ) throws {
        _ = includeSubclasses
        for item in try fetch(FetchDescriptor(predicate: predicate)) { delete(item) }
    }

    // MARK: - Save & Transactions

    @discardableResult
    public func transaction<Result>(_ body: () throws -> Result) throws -> Result {
        guard !transactionInProgress else { throw ModelContextError.transactionAlreadyInProgress }
        guard !hasChanges else { throw ModelContextError.pendingChangesBeforeTransaction }
        transactionInProgress = true
        let result: Result
        do {
            result = try body()
        } catch {
            transactionInProgress = false
            rollback()
            throw error
        }
        transactionInProgress = false
        do {
            try save()
            return result
        } catch {
            rollback()
            throw error
        }
    }

    public func save() throws {
        guard !transactionInProgress else { throw ModelContextError.saveDuringTransaction }
        if let container, !container.configuration.allowsSave {
            throw SwiftDataError.storeReadOnly
        }
        let preSaveValues = Dictionary(uniqueKeysWithValues: try entries.values.map {
            (ObjectIdentifier($0.model), ($0, try $0.currentValues()))
        })
        let preSaveRows = Dictionary(uniqueKeysWithValues: entries.values.map {
            (ObjectIdentifier($0.model), ($0, $0.row, ($0.model as? any PersistentModel)?.persistentModelID))
        })
        let preSaveRelationships = Dictionary(uniqueKeysWithValues: entries.values.map { entry in
            (ObjectIdentifier(entry.model), (entry, entry.schema.relationships.map { ($0, $0.readRelated(entry.model)) }))
        })
        do {
            for entry in entries.values { recordPropertyUndoIfNeeded(entry) }
            syncRelationshipChanges()
            let dirtyEntries = entries.values.filter(\.needsSave)
            let anyChanges = !dirtyEntries.isEmpty

            var insertedEntries: [Entry] = []
            var updatedEntries: [Entry] = []
            var deletedIDs: [PersistentIdentifier] = []
            var changedTables = Set<String>()
            var updatedColumnsByID: [ObjectIdentifier: [String]] = [:]

            if anyChanges {
                for e in dirtyEntries {
                    changedTables.insert(e.table)
                    if e.deleted {
                        if let m = e.model as? any PersistentModel { deletedIDs.append(m.persistentModelID) }
                    } else if e.row == nil {
                        insertedEntries.append(e)
                    } else {
                        updatedEntries.append(e)
                        let currentVals = (try? e.currentValues()) ?? []
                        let attrs = e.persistedAttributes
                        var cols: [String] = []
                        for i in 0..<min(attrs.count, min(currentVals.count, e.snapshot.count)) {
                            if currentVals[i] != e.snapshot[i] { cols.append(attrs[i].name) }
                        }
                        updatedColumnsByID[ObjectIdentifier(e.model)] = cols
                    }
                }
                let willInfo: [AnyHashable: Any] = [
                    NotificationKey.insertedIdentifiers: insertedEntries.compactMap { ($0.model as? any PersistentModel)?.persistentModelID },
                    NotificationKey.updatedIdentifiers: updatedEntries.compactMap { ($0.model as? any PersistentModel)?.persistentModelID },
                    NotificationKey.deletedIdentifiers: deletedIDs,
                ]
                NotificationCenter.default.post(name: ModelContext.willSave, object: self, userInfo: willInfo)
            }

            try database.transaction {
                var historyRecords: [PendingHistoryChangeRecord] = []

                // Apply delete rules for models marked as deleted.
                var pendingDeletions: [Entry] = entries.values.filter(\.deleted)
                var processedDeletions = Set<ObjectIdentifier>()
                while !pendingDeletions.isEmpty {
                    let entry = pendingDeletions.removeFirst()
                    let id = ObjectIdentifier(entry.model)
                    guard processedDeletions.insert(id).inserted else { continue }
                    for relationship in entry.schema.relationships {
                        let related = relationship.readRelated(entry.model)
                        switch relationship.deleteRule {
                        case .deny:
                            if !related.isEmpty {
                                throw ModelContextError.deleteDenied("Cannot delete \(entry.table)#\(entry.row ?? -1) because \(relationship.name) is not empty")
                            }
                        case .cascade:
                            for relatedModel in related {
                                if let relatedEntry = entries[ObjectIdentifier(relatedModel)], !relatedEntry.deleted {
                                    changedTables.insert(relatedEntry.table)
                                    if let m = relatedModel as? any PersistentModel { deletedIDs.append(m.persistentModelID) }
                                    deleteModel(relatedModel)
                                    pendingDeletions.append(relatedEntry)
                                }
                            }
                        case .nullify:
                            for relatedModel in related {
                                if let inverseName = relationship.inverseName,
                                   let container,
                                   let destSchema = container.schemasByTable[relationship.destinationTable],
                                   let inverse = destSchema.relationships.first(where: { $0.name == inverseName }) {
                                    changedTables.insert(destSchema.tableName)
                                    if inverse.isToMany {
                                        let filtered = inverse.readRelated(relatedModel).filter { $0 !== entry.model }
                                        inverse.writeRelated(relatedModel, filtered)
                                    } else if inverse.readRelated(relatedModel).first === entry.model {
                                        inverse.writeRelated(relatedModel, [])
                                    }
                                }
                            }
                        case .noAction:
                            break
                        }
                    }
                }

                var persisted = Set<ObjectIdentifier>()
                var visiting = Set<ObjectIdentifier>()
                func persist(_ entry: Entry) throws {
                    let id = ObjectIdentifier(entry.model)
                    guard !persisted.contains(id) else { return }
                    let shouldDetectCycle = entry.row == nil
                    if shouldDetectCycle && !visiting.insert(id).inserted {
                        throw ModelContextError.relationshipCycle("A cycle of unsaved to-one relationships includes \(entry.table)")
                    }
                    if entry.deleted {
                        if let row = entry.row {
                            // Capture tombstone for attributes marked .preserveValueOnDeletion.
                            var tombstone: [TombstoneEntry] = []
                            for attr in entry.persistedAttributes where attr.preservesValueOnDeletion {
                                if let val = try? attr.read(entry.model) {
                                    tombstone.append(TombstoneEntry(column: attr.name, value: val))
                                }
                            }
                            for rel in entry.schema.relationships {
                                if let jt = rel.joinTable, rel.deleteRule != .noAction {
                                    try database.execute(
                                        "DELETE FROM \(quoted(jt.tableName)) WHERE \(quoted(jt.ownerColumn)) = ?",
                                        [.integer(row)]
                                    )
                                }
                            }
                            try database.execute("DELETE FROM \(quoted(entry.table)) WHERE _pk = ?", [.integer(row)])
                            historyRecords.append(PendingHistoryChangeRecord(
                                kind: .delete, entity: entry.table, rowPK: row, updatedColumns: [], tombstone: tombstone
                            ))
                        }
                        if shouldDetectCycle { visiting.remove(id) }
                        persisted.insert(id)
                        return
                    }
                    // Persist dependencies first.
                    for relationship in entry.schema.relationships where !relationship.isToMany {
                        if let related = relationship.readRelated(entry.model).first,
                           let relatedEntry = entries[ObjectIdentifier(related)],
                           relatedEntry.row == nil {
                            try persist(relatedEntry)
                        }
                    }

                    let columns = entryColumns(entry)
                    let values = try entry.currentValues()
                    let table = quoted(entry.table)
                    if let row = entry.row {
                        if !columns.isEmpty {
                            let set = columns.map { "\(quoted($0)) = ?" }.joined(separator: ", ")
                            try database.execute("UPDATE \(table) SET \(set) WHERE _pk = ?", values + [.integer(row)])
                        }
                        historyRecords.append(PendingHistoryChangeRecord(
                            kind: .update,
                            entity: entry.table,
                            rowPK: row,
                            updatedColumns: updatedColumnsByID[id] ?? [],
                            tombstone: []
                        ))
                    } else {
                        if columns.isEmpty {
                            try database.execute("INSERT INTO \(table) DEFAULT VALUES")
                        } else {
                            let names = columns.map(quoted).joined(separator: ", ")
                            let marks = Array(repeating: "?", count: columns.count).joined(separator: ", ")
                            try database.execute("INSERT INTO \(table) (\(names)) VALUES (\(marks))", values)
                        }
                        let newRow = database.lastInsertRowID
                        entry.row = newRow
                        byRow[entry.table, default: [:]][newRow] = entry
                        historyRecords.append(PendingHistoryChangeRecord(
                            kind: .insert, entity: entry.table, rowPK: newRow, updatedColumns: [], tombstone: []
                        ))
                    }
                    if shouldDetectCycle { visiting.remove(id) }
                    persisted.insert(id)
                }

                var progress = true
                while progress {
                    progress = false
                    let batch = entries.values.filter { $0.needsSave && !persisted.contains(ObjectIdentifier($0.model)) }
                    for entry in batch {
                        try persist(entry)
                        progress = true
                    }
                }

                // Persist many-to-many join table links now that every live model has a row PK.
                // Write each canonical pivot table from its "a_pk" owner side so symmetric sides never collide.
                for entry in entries.values where !entry.deleted {
                    guard let ownerPK = entry.row else { continue }
                    let currentM2M = entry.currentManyToManySnapshot()
                    for rel in entry.schema.relationships {
                        guard let jt = rel.joinTable, jt.ownerColumn == "a_pk" else { continue }
                        let currentTargets = currentM2M[rel.name] ?? []
                        let savedTargets = entry.manyToManySnapshot[rel.name] ?? []
                        if currentTargets != savedTargets || persisted.contains(ObjectIdentifier(entry.model)) {
                            let tbl = quoted(jt.tableName)
                            let ownerCol = quoted(jt.ownerColumn)
                            let targetCol = quoted(jt.targetColumn)
                            try database.execute("DELETE FROM \(tbl) WHERE \(ownerCol) = ?", [.integer(ownerPK)])
                            for related in rel.readRelated(entry.model) {
                                if let targetPK = entries[ObjectIdentifier(related)]?.row,
                                   entries[ObjectIdentifier(related)]?.deleted != true {
                                    try database.execute(
                                        "INSERT OR IGNORE INTO \(tbl) (\(ownerCol), \(targetCol)) VALUES (?, ?)",
                                        [.integer(ownerPK), .integer(targetPK)]
                                    )
                                }
                            }
                        }
                    }
                }

                // Persist History transaction & change rows if any changes were committed.
                if !historyRecords.isEmpty, let container {
                    let now = Date().timeIntervalSince1970
                    let storeID = container.storeIdentifier
                    let bundleID = Bundle.main.bundleIdentifier ?? ""
                    let processID = ProcessInfo.processInfo.processName
                    try database.execute(
                        "INSERT INTO \"_atomic_history_tx\" (\"timestamp\", \"store_id\", \"author\", \"bundle_id\", \"process_id\") VALUES (?, ?, ?, ?, ?)",
                        [
                            .real(now),
                            .text(storeID),
                            author.map(SQLValue.text) ?? .null,
                            .text(bundleID),
                            .text(processID),
                        ]
                    )
                    let txID = database.lastInsertRowID
                    let encoder = JSONEncoder()
                    for rec in historyRecords {
                        let colsText = rec.updatedColumns.isEmpty ? SQLValue.null : SQLValue.text(rec.updatedColumns.joined(separator: ","))
                        let tombBlob: SQLValue = rec.tombstone.isEmpty
                            ? .null
                            : ((try? encoder.encode(rec.tombstone)).map(SQLValue.blob) ?? .null)
                        try database.execute(
                            "INSERT INTO \"_atomic_history_change\" (\"tx_id\", \"kind\", \"entity\", \"row_pk\", \"updated_cols\", \"tombstone_json\") VALUES (?, ?, ?, ?, ?, ?)",
                            [
                                .integer(txID),
                                .text(rec.kind.rawValue),
                                .text(rec.entity),
                                .integer(rec.rowPK),
                                colsText,
                                tombBlob,
                            ]
                        )
                    }
                }
            }

            // Post-save cleanup.
            for entry in Array(entries.values) {
                if entry.deleted {
                    ModelRuntimeRegistry.shared.detach(entry.model)
                    PersistentIdentifierRegistry.shared.remove(entry.model)
                    entries[ObjectIdentifier(entry.model)] = nil
                    if let row = entry.row { byRow[entry.table]?[row] = nil }
                    live[entry.table]?.removeAll { $0 === entry.model }
                } else {
                    if let row = entry.row {
                        PersistentIdentifierRegistry.shared.assign(
                            PersistentIdentifier(entityName: entry.table, rawValue: row), to: entry.model
                        )
                    }
                    let vals = try entry.currentValues()
                    entry.snapshot = vals
                    entry.lastUndoValues = Array(vals.prefix(entry.persistedAttributes.count))
                    var snapshot: [String: [ObjectIdentifier]] = [:]
                    for relationship in entry.schema.relationships {
                        snapshot[relationship.name] = relationship.readRelated(entry.model).map(ObjectIdentifier.init)
                    }
                    entry.relationshipSnapshot = snapshot
                    entry.manyToManySnapshot = entry.currentManyToManySnapshot()
                }
            }
            reconcileAllRelationships()
            bump()
            if anyChanges {
                let didInfo: [AnyHashable: Any] = [
                    NotificationKey.insertedIdentifiers: insertedEntries.compactMap { ($0.model as? any PersistentModel)?.persistentModelID },
                    NotificationKey.updatedIdentifiers: updatedEntries.compactMap { ($0.model as? any PersistentModel)?.persistentModelID },
                    NotificationKey.deletedIdentifiers: deletedIDs,
                    NotificationKey.queryGeneration: _version,
                ]
                NotificationCenter.default.post(name: ModelContext.didSave, object: self, userInfo: didInfo)
                container?.notifyContextDidSave(self, changedTables: changedTables)
            }
        } catch {
            let caughtError = error
            for (_, (entry, previousRow, previousIdentifier)) in preSaveRows {
                if let currentRow = entry.row, currentRow != previousRow {
                    byRow[entry.table]?[currentRow] = nil
                }
                entry.row = previousRow
                if let previousRow { byRow[entry.table, default: [:]][previousRow] = entry }
                if let previousIdentifier { PersistentIdentifierRegistry.shared.assign(previousIdentifier, to: entry.model) }
            }
            for (_, (entry, values)) in preSaveValues {
                let attrs = entry.persistedAttributes
                let scalarValues = Array(values.prefix(attrs.count))
                for (attribute, value) in zip(attrs, scalarValues) {
                    try? attribute.write(entry.model, value)
                }
            }
            for (_, (entry, relationships)) in preSaveRelationships {
                for (relationship, related) in relationships {
                    relationship.writeRelated(entry.model, related)
                }
            }
            rollback()
            if let sqliteError = caughtError as? SQLiteError,
               case .step(let message) = sqliteError,
               message.contains("UNIQUE constraint failed") {
                throw ModelContextError.uniqueConstraint(message)
            }
            if let sqliteError = caughtError as? SQLiteError {
                throw ModelContextError.storeFailure(sqliteError.description)
            }
            throw caughtError
        }
    }

    public func rollback() {
        for entry in Array(entries.values) {
            if entry.row == nil {
                ModelRuntimeRegistry.shared.detach(entry.model)
                entries[ObjectIdentifier(entry.model)] = nil
                live[entry.table]?.removeAll { $0 === entry.model }
                continue
            }
            if entry.deleted {
                entry.deleted = false
                live[entry.table, default: []].append(entry.model)
            }
            let attrs = entry.persistedAttributes
            let scalarSnapshot = Array(entry.snapshot.prefix(attrs.count))
            for (attribute, value) in zip(attrs, scalarSnapshot) {
                try? attribute.write(entry.model, value)
            }
            let toOneRelationships = entry.schema.relationships.filter { !$0.isToMany }
            var offset = attrs.count
            for relationship in toOneRelationships {
                let value = (offset < entry.snapshot.count) ? entry.snapshot[offset] : SQLValue.null
                offset += 1
                let related: AnyObject? = {
                    guard case .integer(let pk) = value else { return nil }
                    return byRow[relationship.destinationTable]?[pk]?.model
                }()
                relationship.writeRelated(entry.model, related.map { [$0] } ?? [])
            }
            for relationship in entry.schema.relationships where relationship.isToMany {
                if relationship.isManyToMany {
                    let savedPKs = entry.manyToManySnapshot[relationship.name] ?? []
                    let restored: [AnyObject] = savedPKs.compactMap { pk in
                        byRow[relationship.destinationTable]?[pk]?.model
                    }
                    relationship.writeRelated(entry.model, restored)
                } else if let inverseName = relationship.inverseName,
                   let container,
                   let destSchema = container.schemasByTable[relationship.destinationTable],
                   let inverse = destSchema.relationships.first(where: { $0.name == inverseName }) {
                    let related = (live[relationship.destinationTable] ?? []).filter { inverse.readRelated($0).first === entry.model }
                    relationship.writeRelated(entry.model, related)
                } else {
                    relationship.writeRelated(entry.model, [])
                }
            }
            var snapshot: [String: [ObjectIdentifier]] = [:]
            for relationship in entry.schema.relationships {
                snapshot[relationship.name] = relationship.readRelated(entry.model).map(ObjectIdentifier.init)
            }
            entry.relationshipSnapshot = snapshot
            let vals = (try? entry.currentValues()) ?? []
            entry.snapshot = vals
            entry.lastUndoValues = Array(vals.prefix(entry.persistedAttributes.count))
            watch(entry)
        }
        reconcileAllRelationships()
        bump()
    }

    // MARK: - Fetching & Enumeration

    public func fetch<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) throws -> [T] {
        _ = version
        do {
            try ensureLoaded()
            if let fetched = try fetchFromStore(descriptor) { return fetched }
            var models = try all(T.self)
            if !descriptor.includePendingChanges {
                models = models.filter { model in
                    guard let entry = entries[ObjectIdentifier(model)] else { return true }
                    return entry.row != nil
                }
            }
            if let predicate = descriptor.predicate { models = try models.filter { try predicate.evaluate($0) } }
            if let filter = descriptor.filter { models = models.filter(filter) }
            if !descriptor.sortBy.isEmpty { models.sort { descriptor.sortBy.inOrder($0, $1) } }
            let start = min(max(descriptor.fetchOffset ?? 0, 0), models.count)
            let end = descriptor.fetchLimit.map { min(start + max($0, 0), models.count) } ?? models.count
            return Array(models[start..<end])
        } catch {
            throw publicStoreError(error)
        }
    }

    public func fetch<T: PersistentModel>(_ descriptor: FetchDescriptor<T>, batchSize: Int) throws -> FetchResultsCollection<T> {
        _ = batchSize
        return FetchResultsCollection(try fetch(descriptor))
    }

    public func fetchIdentifiers<T: PersistentModel>(_ descriptor: FetchDescriptor<T> = FetchDescriptor<T>()) throws -> [PersistentIdentifier] {
        try fetch(descriptor).map(\.persistentModelID)
    }

    public func fetchIdentifiers<T: PersistentModel>(_ descriptor: FetchDescriptor<T>, batchSize: Int) throws -> FetchResultsCollection<PersistentIdentifier> {
        _ = batchSize
        return FetchResultsCollection(try fetchIdentifiers(descriptor))
    }

    public func enumerate<T: PersistentModel>(
        _ fetch: FetchDescriptor<T>,
        batchSize: Int = 5000,
        allowEscapingMutations: Bool = false,
        block: (T) throws -> Void
    ) throws {
        _ = allowEscapingMutations
        let step = max(batchSize, 1)
        let total = try fetchCount(fetch)
        let baseOffset = fetch.fetchOffset ?? 0
        let maxCount = fetch.fetchLimit ?? total
        var delivered = 0
        while delivered < maxCount {
            var page = fetch
            page.fetchOffset = baseOffset + delivered
            page.fetchLimit = min(step, maxCount - delivered)
            let items = try self.fetch(page)
            if items.isEmpty { break }
            for item in items {
                try block(item)
            }
            delivered += items.count
            if items.count < step { break }
        }
    }

    /// Returns the model if it is already registered (loaded or inserted) in this context, without hitting SQLite.
    public func registeredModel<T: PersistentModel>(for id: PersistentIdentifier) -> T? {
        if id.isTemporary {
            return entries.values.first {
                $0.row == nil && !$0.deleted && ($0.model as? T)?.persistentModelID == id
            }?.model as? T
        }
        guard id.rawRowID > 0 else { return nil }
        guard let existing = byRow[id.entityName]?[id.rawRowID], !existing.deleted else { return nil }
        return existing.model as? T
    }

    /// Resolves an identifier to its model in this context, materializing the stored row if needed.
    /// Matches Apple's `SwiftData.ModelContext.model(for:)` non-optional signature.
    public func model(for id: PersistentIdentifier) -> any PersistentModel {
        guard let found = try? tryModel(for: id) else {
            fatalError("AtomicData: no model found for PersistentIdentifier \(id)")
        }
        return found
    }

    /// Safe throwing/optional variant for resolving an identifier.
    public func tryModel(for identifier: PersistentIdentifier) throws -> (any PersistentModel)? {
        guard let container, let schema = container.schemasByTable[identifier.entityName] else { return nil }
        if identifier.isTemporary {
            return entries.values.first {
                $0.row == nil && !$0.deleted && ($0.model as? any PersistentModel)?.persistentModelID == identifier
            }?.model as? any PersistentModel
        }
        guard identifier.rawRowID > 0 else { return nil }
        try ensureLoaded()
        if let existing = byRow[schema.tableName]?[identifier.rawRowID] {
            return existing.deleted ? nil : existing.model as? any PersistentModel
        }
        let sql = "SELECT \(columnList(schema)) FROM \(quoted(schema.tableName)) WHERE _pk = ?"
        guard let row = try database.run(sql, [.integer(identifier.rawRowID)]).first else { return nil }
        let model = try materialize(schema, row: row, pk: identifier.rawRowID)
        return model as? any PersistentModel
    }

    public func fetchCount<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) throws -> Int {
        _ = version
        do {
            if let plan = try storePlan(descriptor), plan.isExact {
                let inner = "SELECT \(quoted("root")).\(quoted("_pk")) FROM \(plan.fromClause)\(plan.whereClause)\(plan.limitClause(descriptor))"
                if let count = try database.run("SELECT COUNT(*) FROM (\(inner))", plan.arguments).first?.first,
                   case .integer(let n) = count { return Int(n) }
            }
            return try fetch(descriptor).count
        } catch {
            throw publicStoreError(error)
        }
    }

    private func publicStoreError(_ error: Error) -> Error {
        guard let sqliteError = error as? SQLiteError else { return error }
        return ModelContextError.storeFailure(sqliteError.description)
    }

    // MARK: - SQLite Query Planner

    private struct StorePlan {
        let schema: ModelSchema
        var table: String { schema.tableName }
        let whereClause: String
        let arguments: [SQLValue]
        let joins: String
        let selectedColumns: String
        var fromClause: String { "\(quoted(table)) AS \(quoted("root"))\(joins)" }
        let isExact: Bool
        let orderClause: String?

        func limitClause<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) -> String {
            guard isExact, descriptor.filter == nil else { return "" }
            var clause = ""
            if let limit = descriptor.fetchLimit { clause = " LIMIT \(max(limit, 0))" }
            if let offset = descriptor.fetchOffset, offset > 0 {
                clause = (clause.isEmpty ? " LIMIT -1" : clause) + " OFFSET \(offset)"
            }
            return clause
        }
    }

    private func storePlan<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) throws -> StorePlan? {
        let table = T.tableName
        guard lazyTables.contains(table), !loadedTables.contains(table),
              let container, let schema = try? container.schema(for: T.self) else { return nil }
        if entries.values.contains(where: { $0.table == table && $0.needsSave }) { return nil }
        let joinedTables = Set(schema.relationships.filter { !$0.isToMany }.map(\.destinationTable))
        if entries.values.contains(where: { joinedTables.contains($0.table) && $0.needsSave }) { return nil }
        let rootAlias = "root"
        let persistedAttrs = schema.attributes.filter { !$0.isEphemeral }
        var columns = Dictionary(uniqueKeysWithValues: persistedAttrs.filter(\.isSQLComparable).map {
            ($0.keyPath, "\(quoted(rootAlias)).\(quoted($0.name))")
        })
        var joins = ""
        for (index, relationship) in schema.relationships.enumerated() where !relationship.isToMany {
            guard let foreignKey = relationship.storageName,
                  let destination = container.schemasByTable[relationship.destinationTable] else { continue }
            let alias = "r\(index)"
            joins += " LEFT JOIN \(quoted(destination.tableName)) AS \(quoted(alias)) ON \(quoted(rootAlias)).\(quoted(foreignKey)) = \(quoted(alias)).\(quoted("_pk"))"
            for attribute in destination.attributes where !attribute.isEphemeral && attribute.isSQLComparable {
                guard let path = relationship.keyPath.appending(path: attribute.keyPath) else { continue }
                columns[path] = "\(quoted(alias)).\(quoted(attribute.name))"
            }
        }
        let selectedColumns = (["_pk"] + persistedAttrs.map(\.name) + schema.relationships.filter { !$0.isToMany }.map { $0.storageName! })
            .map { "\(quoted(rootAlias)).\(quoted($0))" }.joined(separator: ", ")
        var whereClause = ""
        var arguments: [SQLValue] = []
        var exact = descriptor.filter == nil
        if let predicate = descriptor.predicate {
            if let filter = PredicateSQL.filter(for: predicate, columns: columns) {
                whereClause = " WHERE \(filter.sql)"
                arguments = filter.arguments
                exact = exact && filter.isExact
            } else {
                exact = false
            }
        }
        var order: String? = ""
        for sort in descriptor.sortBy {
            guard let keyPath = sort.sqlSortKeyPath, let column = columns[keyPath] else { order = nil; break }
            let valueType = type(of: keyPath).valueType
            let collation = valueType == String.self || valueType == String?.self ? " COLLATE SWIFT_LOCALIZED" : ""
            order! += "\(order!.isEmpty ? "" : ", ")\(column)\(collation) \(sort.order == .reverse ? "DESC" : "ASC")"
        }
        if order != nil { order! += "\(order!.isEmpty ? "" : ", ")\(quoted(rootAlias)).\(quoted("_pk"))" }
        return StorePlan(
            schema: schema,
            whereClause: whereClause,
            arguments: arguments,
            joins: joins,
            selectedColumns: selectedColumns,
            isExact: exact && order != nil,
            orderClause: order
        )
    }

    private func fetchFromStore<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) throws -> [T]? {
        guard let plan = try storePlan(descriptor) else { return nil }
        let order = plan.isExact ? (plan.orderClause ?? "\(quoted("root")).\(quoted("_pk"))") : "\(quoted("root")).\(quoted("_pk"))"
        let sql = "SELECT \(plan.selectedColumns) FROM \(plan.fromClause)\(plan.whereClause) ORDER BY \(order)"
            + plan.limitClause(descriptor)
        var models: [T] = []
        for row in try database.run(sql, plan.arguments) {
            guard case .integer(let pk) = row[0] else { continue }
            let model: AnyObject
            if let existing = byRow[plan.table]?[pk] {
                model = existing.model
            } else {
                model = try materialize(plan.schema, row: row, pk: pk)
            }
            if let typed = model as? T { models.append(typed) }
        }
        if plan.isExact { return models }
        if let predicate = descriptor.predicate { models = try models.filter { try predicate.evaluate($0) } }
        if let filter = descriptor.filter { models = models.filter(filter) }
        if !descriptor.sortBy.isEmpty { models.sort { descriptor.sortBy.inOrder($0, $1) } }
        let start = min(max(descriptor.fetchOffset ?? 0, 0), models.count)
        let end = descriptor.fetchLimit.map { min(start + max($0, 0), models.count) } ?? models.count
        return Array(models[start..<end])
    }

    func projectedFromStore<T: PersistentModel>(
        _ descriptor: FetchDescriptor<T>,
        schema: ModelSchema,
        attributes: [(AnyKeyPath, AnyAttribute)]
    ) throws -> [ProjectedRow<T>]? {
        do {
            try ensureLoaded()
            guard let plan = try storePlan(descriptor), plan.isExact, let order = plan.orderClause else { return nil }
            let columns = (["_pk"] + attributes.map { $0.1.name }).map { "\(quoted("root")).\(quoted($0))" }.joined(separator: ", ")
            let sql = "SELECT \(columns) FROM \(plan.fromClause)\(plan.whereClause) ORDER BY \(order)" + plan.limitClause(descriptor)
            var rows: [ProjectedRow<T>] = []
            for row in try database.run(sql, plan.arguments) {
                guard case .integer(let pk) = row[0] else { continue }
                let scratch = schema.makeModel()
                var values: [AnyKeyPath: Any] = [:]
                for (index, (keyPath, attribute)) in attributes.enumerated() {
                    try attribute.write(scratch, row[index + 1])
                    values[keyPath] = (scratch as! T)[keyPath: keyPath as! PartialKeyPath<T>]
                }
                rows.append(ProjectedRow(
                    persistentModelID: PersistentIdentifier(entityName: schema.tableName, rawValue: pk),
                    values: values
                ))
            }
            return rows
        } catch {
            throw publicStoreError(error)
        }
    }

    private func all<T: PersistentModel>(_ type: T.Type) throws -> [T] {
        try ensureLoaded()
        if lazyTables.contains(T.tableName), let container, let schema = try? container.schema(for: T.self) {
            try loadTable(schema)
        }
        return (live[T.tableName] ?? []).compactMap { $0 as? T }
    }

    // MARK: - History API (Native SwiftData macOS 15)

    public func fetchHistory<T: HistoryTransaction>(_ descriptor: HistoryDescriptor<T>) throws -> [T] {
        guard T.self == DefaultHistoryTransaction.self else { return [] }
        guard let container else { return [] }
        let txRows = try database.run(
            "SELECT \"_tx\", \"timestamp\", \"store_id\", \"author\", \"bundle_id\", \"process_id\" FROM \"_atomic_history_tx\" ORDER BY \"_tx\" ASC"
        )
        let decoder = JSONDecoder()
        var transactions: [DefaultHistoryTransaction] = []
        for txRow in txRows {
            guard txRow.count >= 6,
                  case .integer(let txID) = txRow[0],
                  case .real(let ts) = txRow[1],
                  case .text(let storeID) = txRow[2],
                  case .text(let bundleID) = txRow[4],
                  case .text(let processID) = txRow[5] else { continue }
            let authorStr: String? = {
                if case .text(let s) = txRow[3] { return s }
                return nil
            }()
            let changeRows = try database.run(
                "SELECT \"_cid\", \"kind\", \"entity\", \"row_pk\", \"updated_cols\", \"tombstone_json\" FROM \"_atomic_history_change\" WHERE \"tx_id\" = ? ORDER BY \"_cid\" ASC",
                [.integer(txID)]
            )
            var changes: [HistoryChange] = []
            for cr in changeRows {
                guard cr.count >= 6,
                      case .integer(let cid) = cr[0],
                      case .text(let kind) = cr[1],
                      case .text(let entity) = cr[2],
                      case .integer(let rowPK) = cr[3],
                      let schema = container.schemasByTable[entity] else { continue }
                let pid = PersistentIdentifier(entityName: entity, rawValue: rowPK, storeIdentifier: storeID)
                switch kind {
                case "insert":
                    changes.append(schema.makeHistoryInsert(cid, txID, pid))
                case "update":
                    let cols: [String] = {
                        if case .text(let s) = cr[4], !s.isEmpty { return s.split(separator: ",").map(String.init) }
                        return []
                    }()
                    changes.append(schema.makeHistoryUpdate(cid, txID, pid, cols))
                case "delete":
                    let entries: [TombstoneEntry] = {
                        if case .blob(let data) = cr[5], let decoded = try? decoder.decode([TombstoneEntry].self, from: data) {
                            return decoded
                        }
                        return []
                    }()
                    changes.append(schema.makeHistoryDelete(cid, txID, pid, entries))
                default:
                    break
                }
            }
            let tx = DefaultHistoryTransaction(
                timestamp: Date(timeIntervalSince1970: ts),
                changes: changes,
                token: DefaultHistoryToken(storeIdentifier: storeID, transactionID: txID),
                transactionIdentifier: txID,
                storeIdentifier: storeID,
                bundleIdentifier: bundleID,
                processIdentifier: processID,
                author: authorStr
            )
            transactions.append(tx)
        }

        var typed = transactions.compactMap { $0 as? T }
        if let predicate = descriptor.predicate {
            typed = try typed.filter { try predicate.evaluate($0) }
        }
        if !descriptor.sortBy.isEmpty {
            typed.sort { descriptor.sortBy.inOrder($0, $1) }
        }
        if descriptor.fetchLimit > 0 && typed.count > Int(descriptor.fetchLimit) {
            typed = Array(typed.prefix(Int(descriptor.fetchLimit)))
        }
        return typed
    }

    public func deleteHistory<T: HistoryTransaction>(_ descriptor: HistoryDescriptor<T>) throws {
        let matching = try fetchHistory(descriptor)
        let ids: [Int64] = matching.compactMap { ($0 as? DefaultHistoryTransaction)?.transactionIdentifier }
        guard !ids.isEmpty else { return }
        try database.transaction {
            for txID in ids {
                try database.execute("DELETE FROM \"_atomic_history_change\" WHERE \"tx_id\" = ?", [.integer(txID)])
                try database.execute("DELETE FROM \"_atomic_history_tx\" WHERE \"_tx\" = ?", [.integer(txID)])
            }
        }
    }

    // MARK: - Relationship Helpers

    private func entryColumns(_ entry: Entry) -> [String] {
        entry.persistedAttributes.map(\.name) + entry.schema.relationships.filter { !$0.isToMany }.map { $0.storageName! }
    }

    private func deleteModel(_ model: AnyObject) {
        if let entry = entries[ObjectIdentifier(model)], !entry.deleted {
            live[entry.table]?.removeAll { $0 === model }
            if entry.row == nil {
                ModelRuntimeRegistry.shared.detach(model)
                entries[ObjectIdentifier(model)] = nil
            } else {
                entry.deleted = true
            }
        }
    }

    private func syncRelationshipChanges() {
        guard let container else { return }
        // 1. To-many (1:N and M:N) edits -> propagate to inverse side.
        for schema in container.schemas {
            for model in (live[schema.tableName] ?? []) {
                guard let entry = entries[ObjectIdentifier(model)] else { continue }
                for relationship in schema.relationships where relationship.isToMany {
                    guard let inverseName = relationship.inverseName,
                          let destSchema = container.schemasByTable[relationship.destinationTable],
                          let inverse = destSchema.relationships.first(where: { $0.name == inverseName }) else { continue }
                    let current = relationship.readRelated(model)
                    let currentIds = Set(current.map(ObjectIdentifier.init))
                    let previousIds = Set(entry.relationshipSnapshot[relationship.name] ?? [])
                    if !inverse.isToMany {
                        for related in current where !previousIds.contains(ObjectIdentifier(related)) {
                            inverse.writeRelated(related, [model])
                        }
                        for id in previousIds where !currentIds.contains(id) {
                            if let relatedEntry = entries[id] {
                                if inverse.readRelated(relatedEntry.model).first === model {
                                    inverse.writeRelated(relatedEntry.model, [])
                                }
                            }
                        }
                    } else if currentIds != previousIds {
                        // Many-to-many sync: keep inverse to-many collection symmetric.
                        for related in current where !previousIds.contains(ObjectIdentifier(related)) {
                            var coll = inverse.readRelated(related)
                            if !coll.contains(where: { $0 === model }) {
                                coll.append(model)
                                inverse.writeRelated(related, coll)
                            }
                        }
                        for id in previousIds where !currentIds.contains(id) {
                            if let relatedEntry = entries[id] {
                                let filtered = inverse.readRelated(relatedEntry.model).filter { $0 !== model }
                                inverse.writeRelated(relatedEntry.model, filtered)
                            }
                        }
                    }
                }
            }
        }
        // 2. To-one edits -> propagate to inverse to-many.
        for schema in container.schemas {
            for model in (live[schema.tableName] ?? []) {
                guard let entry = entries[ObjectIdentifier(model)] else { continue }
                for relationship in schema.relationships where !relationship.isToMany {
                    guard let inverseName = relationship.inverseName,
                          let destSchema = container.schemasByTable[relationship.destinationTable],
                          let inverse = destSchema.relationships.first(where: { $0.name == inverseName }),
                          inverse.isToMany else { continue }
                    let current = relationship.readRelated(model)
                    let currentIds = Set(current.map(ObjectIdentifier.init))
                    let previousIds = Set(entry.relationshipSnapshot[relationship.name] ?? [])
                    if currentIds != previousIds {
                        for id in previousIds where !currentIds.contains(id) {
                            if let relatedEntry = entries[id] {
                                let filtered = inverse.readRelated(relatedEntry.model).filter { $0 !== model }
                                inverse.writeRelated(relatedEntry.model, filtered)
                            }
                        }
                        for related in current {
                            var collection = inverse.readRelated(related)
                            if !collection.contains(where: { $0 === model }) {
                                collection.append(model)
                                inverse.writeRelated(related, collection)
                            }
                        }
                    }
                }
            }
        }
        for entry in entries.values {
            var snapshot: [String: [ObjectIdentifier]] = [:]
            for relationship in entry.schema.relationships {
                snapshot[relationship.name] = relationship.readRelated(entry.model).map(ObjectIdentifier.init)
            }
            entry.relationshipSnapshot = snapshot
        }
    }

    private func reconcileAllRelationships() {
        guard let container else { return }
        for schema in container.schemas {
            for model in (live[schema.tableName] ?? []) {
                for relationship in schema.relationships where relationship.isToMany && !relationship.isManyToMany {
                    if let inverseName = relationship.inverseName,
                       let destSchema = container.schemasByTable[relationship.destinationTable],
                       let inverse = destSchema.relationships.first(where: { $0.name == inverseName }),
                       !inverse.isToMany {
                        let related = (live[relationship.destinationTable] ?? []).filter { inverse.readRelated($0).first === model }
                        relationship.writeRelated(model, related)
                    }
                }
            }
        }
    }
}

public enum ModelContextError: Error, CustomStringConvertible {
    case deleteDenied(String)
    case relationshipCycle(String)
    case uniqueConstraint(String)
    case storeFailure(String)
    case transactionAlreadyInProgress
    case saveDuringTransaction
    case pendingChangesBeforeTransaction

    public var description: String {
        switch self {
        case .deleteDenied(let message), .relationshipCycle(let message), .uniqueConstraint(let message), .storeFailure(let message): message
        case .transactionAlreadyInProgress: "A ModelContext transaction is already in progress"
        case .pendingChangesBeforeTransaction: "Save or roll back pending changes before starting a ModelContext transaction"
        case .saveDuringTransaction: "Call save() after the ModelContext transaction body returns"
        }
    }
}

public extension Notification.Name {
    static let atomicDataContextWillSave = ModelContext.willSave
    static let atomicDataContextDidSave = ModelContext.didSave
}
