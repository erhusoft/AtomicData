// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Serial executor that owns a `ModelContext` for a `ModelActor`.
public protocol ModelExecutor: AnyObject, Sendable {
    var modelContext: ModelContext { get }
    func enqueue(_ job: UnownedJob)
    func asUnownedSerialExecutor() -> UnownedSerialExecutor
}

/// Marker protocol matching Apple's `SwiftData.SerialModelExecutor`.
public protocol SerialModelExecutor: ModelExecutor, SerialExecutor {}

/// Default serial executor backed by a dedicated serial `DispatchQueue`.
public final class DefaultSerialModelExecutor: SerialModelExecutor, @unchecked Sendable {
    public let modelContext: ModelContext
    private let queue: DispatchQueue

    public init(modelContext: ModelContext) {
        self.modelContext = modelContext
        self.queue = DispatchQueue(label: "com.atomicdata.modelactor.\(ObjectIdentifier(modelContext).hashValue)")
    }

    public func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        let executor = asUnownedSerialExecutor()
        queue.async {
            unowned.runSynchronously(on: executor)
        }
    }

    public func enqueue(_ job: UnownedJob) {
        let executor = asUnownedSerialExecutor()
        queue.async {
            job.runSynchronously(on: executor)
        }
    }

    public func asUnownedSerialExecutor() -> UnownedSerialExecutor {
        UnownedSerialExecutor(ordinary: self)
    }
}

/// An actor that performs isolated `ModelContext` work on a background serial executor.
public protocol ModelActor: Actor {
    nonisolated var modelContainer: ModelContainer { get }
    nonisolated var modelExecutor: any ModelExecutor { get }
}

public extension ModelActor {
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        modelExecutor.asUnownedSerialExecutor()
    }

    var modelContext: ModelContext {
        modelExecutor.modelContext
    }

    subscript<T: PersistentModel>(id: PersistentIdentifier, as modelType: T.Type) -> T? {
        modelContext.registeredModel(for: id) ?? (try? modelContext.tryModel(for: id) as? T)
    }
}
