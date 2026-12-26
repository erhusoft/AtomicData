// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
@_exported import Observation

/// Transforms a class into a persistent model with built-in Observation tracking and SQLite persistence.
@attached(member, names: named(_$observationRegistrar), named(access), named(withMutation), named(init), named(_propertyDescriptors), named(uniqueConstraints), named(compositeIndices))
@attached(memberAttribute)
@attached(extension, conformances: PersistentModel, Observable, Hashable, Identifiable)
public macro Model() = #externalMacro(module: "AtomicDataMacros", type: "PersistentModelMacro")

/// Internal macro applied automatically by `@Model` to every persisted stored property.
@attached(peer, names: prefixed(_))
@attached(accessor, names: named(init), named(get), named(set))
public macro _PersistedProperty() = #externalMacro(module: "AtomicDataMacros", type: "PersistedPropertyMacro")

/// Configures persistence options for a stored property of a `@Model` class.
@attached(peer)
public macro Attribute(
    _ options: Schema.Attribute.Option...,
    originalName: String? = nil,
    hashModifier: String? = nil
) = #externalMacro(module: "AtomicDataMacros", type: "AttributePropertyMacro")

/// Configures a relationship property of a `@Model` class.
@attached(peer)
public macro Relationship(
    _ options: Schema.Relationship.Option...,
    deleteRule: Schema.Relationship.DeleteRule = .nullify,
    minimumModelCount: Int? = 0,
    maximumModelCount: Int? = 0,
    originalName: String? = nil,
    inverse: AnyKeyPath? = nil,
    hashModifier: String? = nil
) = #externalMacro(module: "AtomicDataMacros", type: "RelationshipPropertyMacro")

/// Excludes a stored property of a `@Model` class from persistence.
@attached(peer)
public macro Transient() = #externalMacro(module: "AtomicDataMacros", type: "TransientPropertyMacro")

/// Declares compound uniqueness constraints inside a `@Model` class.
@freestanding(declaration)
public macro Unique<T>(_ keyPaths: [PartialKeyPath<T>]...) = #externalMacro(module: "AtomicDataMacros", type: "UniqueConstraintsMacro")

/// Declares compound SQLite indices inside a `@Model` class.
@freestanding(declaration)
public macro Index<T>(_ keyPaths: [PartialKeyPath<T>]...) = #externalMacro(module: "AtomicDataMacros", type: "IndexMacro")

/// Synthesizes `ModelActor` conformance (`modelExecutor`, `modelContainer`, `init(modelContainer:)`).
@attached(member, names: named(modelExecutor), named(modelContainer), named(init))
@attached(extension, conformances: ModelActor)
public macro ModelActor() = #externalMacro(module: "AtomicDataMacros", type: "PersistentModelActorMacro")
