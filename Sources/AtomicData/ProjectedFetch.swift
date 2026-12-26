// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// A read-only row holding only the properties a projection asked for. It is a plain value, not a managed model:
/// it is never tracked by the context and cannot be saved.
public struct ProjectedRow<Model: PersistentModel>: @unchecked Sendable {
    /// Identity of the row in the store; use it with ``ModelContext/model(for:)`` to get the full model.
    public let persistentModelID: PersistentIdentifier
    let values: [AnyKeyPath: Any]

    /// The projected value for `keyPath`. Throws if the property was not part of the projection.
    public func value<Value>(_ keyPath: KeyPath<Model, Value>) throws -> Value {
        guard let stored = values[keyPath] as? Value else { throw ProjectionError.notProjected(String(describing: keyPath)) }
        return stored
    }
}

public enum ProjectionError: Error, CustomStringConvertible {
    case notProjected(String)
    case unsupportedProperty(String)
    public var description: String {
        switch self {
        case .notProjected(let path): "Property \(path) was not requested in this projection"
        case .unsupportedProperty(let path): "Property \(path) is not a stored attribute of the model and cannot be projected"
        }
    }
}

extension ModelContext {
    /// Fetches only the listed stored attributes. When SQLite can answer the whole query, only those columns are read
    /// and no models are built; otherwise the values are taken from the fetched models.
    public func fetchValues<T: PersistentModel>(
        _ descriptor: FetchDescriptor<T>,
        properties: [PartialKeyPath<T>]
    ) throws -> [ProjectedRow<T>] {
        guard let container, let schema = try? container.schema(for: T.self) else { return [] }
        var attributes: [(AnyKeyPath, AnyAttribute)] = []
        for keyPath in properties {
            guard let attribute = schema.attributes.first(where: { $0.keyPath == keyPath && !$0.isEphemeral }) else {
                throw ProjectionError.unsupportedProperty(String(describing: keyPath))
            }
            attributes.append((keyPath, attribute))
        }
        if let rows = try projectedFromStore(descriptor, schema: schema, attributes: attributes) { return rows }
        return try fetch(descriptor).map { model in
            var values: [AnyKeyPath: Any] = [:]
            for (keyPath, _) in attributes { values[keyPath] = model[keyPath: keyPath] }
            return ProjectedRow(persistentModelID: model.persistentModelID, values: values)
        }
    }
}
