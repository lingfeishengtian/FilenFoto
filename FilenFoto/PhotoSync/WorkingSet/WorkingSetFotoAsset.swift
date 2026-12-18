//
//  WorkingSetObject.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/14/25.
//

import Foundation
import CoreData
import Photos.PHAssetResource
import os


struct WorkingResource {
    let id: FFObjectID<RemoteResource>
    let uuid: UUID
    let filenUuid: UUID?

    func fileURL(in directory: URL) -> URL {
        directory.appending(path: uuid.uuidString)
    }
}

struct WorkingSetIO {
    var willRetire: () throws -> Void = {}
    var requestStarted: () -> Void = {}
    var cacheOut: (FFObjectID<RemoteResource>, URL) async -> Bool
    var insert: (FFObjectID<RemoteResource>, URL) async throws -> Void
    var download: (WorkingResource, URL, Bool) async throws -> Void
    var cancel: (WorkingResource) throws -> Void
}

actor WorkingSetFotoAsset {
    private let io: WorkingSetIO
    private let manager: FFCoreDataManager
    nonisolated let assetID: FFObjectID<FotoAsset>
    nonisolated let workingSetRootFolder: URL
    private let logger = Logger(subsystem: "com.github.hunterhan.FilenFoto", category: "WorkingSetFotoAsset")

    private var activeWrite: Task<Void, Error>?
    private var downloads: [UUID: Transfer] = [:]

    nonisolated var placemarkName: String? {
        try? manager.backgroundRead(assetID) { $0.placemark?.name }
    }

    init(asset: FFObjectID<FotoAsset>, manager: FFCoreDataManager, directory: URL, io: WorkingSetIO) {
        self.manager = manager
        self.io = io
        self.assetID = asset
        // A weak-map replacement can start before the previous instance finishes deinit.
        self.workingSetRootFolder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    /// Concurrent write requests for this asset share the active operation and its result.
    func withCoordinatedWrite(_ operation: @Sendable @escaping (URL) async throws -> Void) async throws {
        if let activeWrite { return try await activeWrite.value }

        // Reserve the directory before waiting so new transfers queue behind the write.
        let pending = downloads.values.map(\.task)
        let task = Task {
            defer { activeWrite = nil }
            for transfer in pending { await transfer.value }
            try await operation(workingSetRootFolder)
        }
        activeWrite = task
        try await task.value
    }

    // Each caller gets its own stream so a cancelled waiter returns promptly.
    // Cancellation handlers run outside the actor and must synchronously detach
    // the waiter before a suspended writer can resume and publish its file.
    private typealias Response = AsyncThrowingStream<URL, Error>
    private typealias Listeners = OSAllocatedUnfairLock<[UUID: Response.Continuation]>
    private struct Transfer {
        let listeners: Listeners
        let task: Task<Void, Never>
    }

    func imageResource(cancellable: Bool = false) async throws -> URL {
        try await resource(for: [.fullSizePhoto, .photo], cancellable: cancellable)
    }

    func resource(for resourceType: PHAssetResourceType, cancellable: Bool = false) async throws -> URL {
        try await resource(for: [resourceType], cancellable: cancellable)
    }

    private func resource(for resourceTypes: [PHAssetResourceType], cancellable: Bool) async throws -> URL {
        io.requestStarted()
        // Read the latest resource records even if sync failed. A failed write can
        // leave usable local files or remote resources behind.
        while let activeWrite { _ = await activeWrite.result }
        try Task.checkCancellation()
        let resource = try manager.backgroundRead(assetID) { asset -> WorkingResource in
            let active = asset.remoteResourcesArray.filter { !$0.isMarkedForDeletion }
            guard let remote = resourceTypes.lazy.compactMap({ type in
                active.first { $0.assetResourceType == type }
            }).first else { throw FilenFotoError.remoteResourceNotFoundInFilen }
            guard let uuid = remote.uuid else { throw FilenFotoError.invalidFile }
            return WorkingResource(id: typedID(remote), uuid: uuid, filenUuid: remote.filenUuid)
        }

        let caller = UUID()
        let (stream, continuation) = Response.makeStream()
        let transfer: Transfer
        if let current = downloads[resource.uuid] {
            let joined = current.listeners.withLock { listeners in
                guard !listeners.isEmpty else { return false }
                listeners[caller] = continuation
                return true
            }
            guard joined else {
                // The last caller cancelled. Let the old transfer finish cleanup
                // before registering another request for the same Filen UUID.
                await current.task.value
                return try await self.resource(for: resourceTypes, cancellable: cancellable)
            }
            transfer = current
        } else {
            let listeners = Listeners(initialState: [caller: continuation])
            let task = Task {
                let result: Result<URL, Error>
                do { result = .success(try await load(resource, cancellable: cancellable)) }
                catch { result = .failure(error) }
                downloads[resource.uuid] = nil
                let pending = listeners.withLock { $0.values }
                for waiter in pending {
                    waiter.yield(with: result)
                    waiter.finish()
                }
            }
            transfer = Transfer(listeners: listeners, task: task)
            downloads[resource.uuid] = transfer
        }
        return try await withTaskCancellationHandler {
            var iterator = stream.makeAsyncIterator()
            guard let url = try await iterator.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return url
        } onCancel: {
            let last = transfer.listeners.withLock { listeners in
                listeners.removeValue(forKey: caller)
                return listeners.isEmpty
            }
            if last { transfer.task.cancel() }
        }
    }

    private func load(_ resource: WorkingResource, cancellable: Bool) async throws -> URL {
        try Task.checkCancellation()
        let files = FileManager.default
        let url = resource.fileURL(in: workingSetRootFolder)
        if !files.fileExists(atPath: url.path) {
            let staging = workingSetRootFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try files.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? files.removeItem(at: staging) }
            let temporary = resource.fileURL(in: staging)
            let cached = await io.cacheOut(resource.id, temporary)
            try Task.checkCancellation()
            if !cached {
                let io = self.io
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    try await io.download(resource, staging, cancellable)
                } onCancel: {
                    if cancellable { try? io.cancel(resource) }
                }
            }
            try Task.checkCancellation()
            try files.moveItem(at: temporary, to: url)
            if cached { return url }
        }
        do { try await io.insert(resource.id, url) }
        catch { logger.error("Could not cache downloaded resource: \(error)") }
        return url
    }

    deinit {
        try? io.willRetire()
        try? FileManager.default.removeItem(at: workingSetRootFolder)
    }
}
