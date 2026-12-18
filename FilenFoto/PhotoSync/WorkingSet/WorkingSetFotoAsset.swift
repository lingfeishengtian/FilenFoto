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


enum WorkingAssetState {
    case unknown
    case needsSync
    case needsDownloadFromCloud
    case alreadySynced
}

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
    var cacheOut: (FFObjectID<RemoteResource>, URL) async -> Bool = {
        await FFResourceCacheManager.shared.cacheOut(from: $0, to: $1)
    }
    var insert: (FFObjectID<RemoteResource>, URL) async throws -> Void = {
        try await FFResourceCacheManager.shared.insert(remoteResourceId: $0, fileUrl: $1)
    }
    var download: (WorkingResource, URL, Bool) async throws -> Void
    var cancel: (WorkingResource) throws -> Void
}

actor WorkingSetFotoAsset {
    private let io: WorkingSetIO
    private let manager: FFCoreDataManager
    nonisolated let assetID: FFObjectID<FotoAsset>
    nonisolated let workingSetRootFolder: URL
    private let assetManager: FFResourceManager
    private let logger = Logger(subsystem: "com.github.hunterhan.FilenFoto", category: "WorkingSetFotoAsset")

    private var retrieval: Task<Void, Error>?
    private var downloads: [UUID: Transfer] = [:]

    nonisolated var placemarkName: String? {
        try? manager.backgroundRead(assetID) { $0.placemark?.name }
    }

    init(asset: FFObjectID<FotoAsset>, manager: FFCoreDataManager = .shared,
         directory: URL = FileManager.workingSetDirectory, io: WorkingSetIO? = nil) {
        let assetManager = FFResourceManager()
        self.assetManager = assetManager
        self.manager = manager
        self.io = io ?? WorkingSetIO(download: assetManager.filenDownload, cancel: assetManager.cancelDownload)
        self.assetID = asset
        // A weak-map replacement can start before the previous instance finishes deinit.
        self.workingSetRootFolder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    func retrieveResources(withSupportingPHAsset iosAsset: PHAsset? = nil) async throws {
        if let retrieval { return try await retrieval.value }
        guard let iosAsset else {
            guard try manager.backgroundRead(assetID, { $0.countOfRemoteResources > 0 }) else {
                throw FilenFotoError.missingResources
            }
            return
        }

        // PhotoKit can clear the working directory. Drain existing readers and prevent
        // new transfers until the updated files and resource records are ready.
        let pending = downloads.values.map(\.task)
        let task = Task {
            defer { retrieval = nil }
            for transfer in pending { await transfer.value }
            let state = try await assetManager.fetchAssets(for: assetID, from: iosAsset, writeTo: workingSetRootFolder)
            guard try manager.backgroundRead(assetID, { $0.countOfRemoteResources > 0 }) else {
                throw FilenFotoError.missingResources
            }
            if state == .needsSync {
                try await assetManager.syncResources(in: workingSetRootFolder, for: assetID)
            }
        }
        retrieval = task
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

    func resource(for resourceType: PHAssetResourceType, cancellable: Bool = false) async throws -> URL {
        io.requestStarted()
        while let retrieval { try await retrieval.value }
        try Task.checkCancellation()
        let resource = try manager.backgroundRead(assetID) { asset -> WorkingResource in
            guard let remote = asset.remoteResourcesArray.first(where: {
                $0.assetResourceType == resourceType && !$0.isMarkedForDeletion
            }) else { throw FilenFotoError.remoteResourceNotFoundInFilen }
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
                return try await self.resource(for: resourceType, cancellable: cancellable)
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
