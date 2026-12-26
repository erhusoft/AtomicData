// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import AtomicCore
import AtomicUI

private struct ModelContextKey: EnvironmentKey {
    static let defaultValue: ModelContext? = nil
}

extension EnvironmentValues {
    /// The `ModelContext` supplied by the nearest `.modelContainer(...)` or `.modelContext(...)` modifier.
    public var modelContext: ModelContext {
        get {
            guard let modelContextIfAny else {
                fatalError("AtomicData: no model container in this environment. Add .modelContainer(...) or .modelContext(...).")
            }
            return modelContextIfAny
        }
        set { self[ModelContextKey.self] = newValue }
    }

    package var modelContextIfAny: ModelContext? {
        get { self[ModelContextKey.self] }
        set { self[ModelContextKey.self] = newValue }
    }
}

private func makeModifierContainer(
    for modelTypes: [any PersistentModel.Type],
    inMemory: Bool,
    isAutosaveEnabled: Bool,
    isUndoEnabled: Bool,
    onSetup: @escaping (Result<ModelContainer, Error>) -> Void
) -> ModelContainer? {
    let config = ModelConfiguration(isStoredInMemoryOnly: inMemory)
    do {
        let container = try ModelContainer(for: Schema(modelTypes), configurations: [config])
        container._mainContext.autosaveEnabled = isAutosaveEnabled
        if isUndoEnabled {
            #if canImport(Darwin)
            container._mainContext.undoManager = UndoManager()
            #else
            MainActor.assumeIsolated {
                container._mainContext.undoManager = UndoManager()
            }
            #endif
        }
        onSetup(.success(container))
        return container
    } catch {
        onSetup(.failure(error))
        return nil
    }
}

// MARK: - View Modifiers

extension View {
    /// Injects `container.mainContext` into the environment for `@Query` and `@Environment(\.modelContext)`.
    public func modelContainer(_ container: ModelContainer) -> some View {
        environment(\.modelContextIfAny, container.mainContext)
    }

    /// Injects an explicit `ModelContext` into the environment.
    public func modelContext(_ modelContext: ModelContext) -> some View {
        environment(\.modelContextIfAny, modelContext)
    }

    /// Creates and injects a `ModelContainer` for a single persistent model type.
    public func modelContainer(
        for modelType: any PersistentModel.Type,
        inMemory: Bool = false,
        isAutosaveEnabled: Bool = true,
        isUndoEnabled: Bool = false,
        onSetup: @escaping (Result<ModelContainer, Error>) -> Void = { _ in }
    ) -> some View {
        modelContainer(
            for: [modelType],
            inMemory: inMemory,
            isAutosaveEnabled: isAutosaveEnabled,
            isUndoEnabled: isUndoEnabled,
            onSetup: onSetup
        )
    }

    /// Creates and injects a `ModelContainer` for multiple persistent model types.
    public func modelContainer(
        for modelTypes: [any PersistentModel.Type],
        inMemory: Bool = false,
        isAutosaveEnabled: Bool = true,
        isUndoEnabled: Bool = false,
        onSetup: @escaping (Result<ModelContainer, Error>) -> Void = { _ in }
    ) -> some View {
        let container = makeModifierContainer(
            for: modelTypes,
            inMemory: inMemory,
            isAutosaveEnabled: isAutosaveEnabled,
            isUndoEnabled: isUndoEnabled,
            onSetup: onSetup
        )
        return environment(\.modelContextIfAny, container?._mainContext)
    }
}

// MARK: - Scene Modifiers

extension Scene {
    /// Gives every window of this scene the container's `mainContext`.
    public func modelContainer(_ container: ModelContainer) -> some Scene {
        environment(\.modelContextIfAny, container._mainContext)
    }

    /// Gives every window of this scene an explicit `ModelContext`.
    public func modelContext(_ modelContext: ModelContext) -> some Scene {
        environment(\.modelContextIfAny, modelContext)
    }

    public func modelContainer(
        for modelType: any PersistentModel.Type,
        inMemory: Bool = false,
        isAutosaveEnabled: Bool = true,
        isUndoEnabled: Bool = false,
        onSetup: @escaping (Result<ModelContainer, Error>) -> Void = { _ in }
    ) -> some Scene {
        modelContainer(
            for: [modelType],
            inMemory: inMemory,
            isAutosaveEnabled: isAutosaveEnabled,
            isUndoEnabled: isUndoEnabled,
            onSetup: onSetup
        )
    }

    public func modelContainer(
        for modelTypes: [any PersistentModel.Type],
        inMemory: Bool = false,
        isAutosaveEnabled: Bool = true,
        isUndoEnabled: Bool = false,
        onSetup: @escaping (Result<ModelContainer, Error>) -> Void = { _ in }
    ) -> some Scene {
        let container = makeModifierContainer(
            for: modelTypes,
            inMemory: inMemory,
            isAutosaveEnabled: isAutosaveEnabled,
            isUndoEnabled: isUndoEnabled,
            onSetup: onSetup
        )
        return environment(\.modelContextIfAny, container?._mainContext)
    }
}
