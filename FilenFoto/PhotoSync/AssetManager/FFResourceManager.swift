//
//  FFResourceManager.swift
//  FilenFoto
//

import CoreData
import Foundation
import Photos

struct PhotoSource {
    struct Resource {
        let type: PHAssetResourceType
        let name: String
        let export: (URL) async throws -> Void
    }

    let metadata: PhotoMetadata
    let resources: [Resource]
    let isCurrent: () -> Bool

    func checkRevision() throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw SyncError.sourceChanged }
    }
}

extension PhotoSource {
    init(_ asset: PHAsset) {
        let metadata = PhotoMetadata(asset)
        let assetResources = PHAssetResource.assetResources(for: asset)
        let resourceNames = Self.resourceNames(assetResources)
        let resources = assetResources.map { resource in
            Resource(type: resource.type, name: resource.originalFilename) { url in
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = true
                try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options)
            }
        }
        self.init(metadata: metadata, resources: resources) {
            guard let current = PHAsset.fetchAssets(withLocalIdentifiers: [metadata.localIdentifier], options: nil).firstObject,
                  PhotoMetadata(current) == metadata else { return false }
            return Self.resourceNames(PHAssetResource.assetResources(for: current)) == resourceNames
        }
    }

    private static func resourceNames(_ resources: [PHAssetResource]) -> [String] {
        resources.map { "\($0.type.rawValue):\($0.originalFilename)" }.sorted()
    }
}

enum SyncError: Error {
    case sourceChanged, ambiguousRemote
}

class FFResourceManager {
    let manager: FFCoreDataManager
    let session: PhotoContext
    private let remote: (any SyncRemote)?

    init(manager: FFCoreDataManager, session: PhotoContext, remote: (any SyncRemote)? = nil) {
        self.manager = manager
        self.session = session
        self.remote = remote
    }

    func synchronize(_ workingAsset: WorkingSetFotoAsset, from asset: PHAsset) async throws {
        try await synchronize(workingAsset, from: PhotoSource(asset))
    }

    func synchronize(_ workingAsset: WorkingSetFotoAsset, from source: PhotoSource) async throws {
        let id = workingAsset.assetID
        try await workingAsset.withCoordinatedWrite { folder in
            try await self.synchronize(id, from: source, in: folder)
        }
    }

    func synchronize(_ id: FFObjectID<FotoAsset>, from source: PhotoSource, in folder: URL) async throws {
        try source.checkRevision()
        let plan = try await fetchAssets(for: id, from: source, writeTo: folder)
        if plan != .complete {
            try await syncResources(in: folder, for: id, initial: plan == .initial, checkRevision: source.checkRevision)
        }
        try source.checkRevision()
    }

    func checkpoint<T: Sendable>(_ id: FFObjectID<FotoAsset>, _ body: (FotoAsset, NSManagedObjectContext) throws -> T) throws -> T {
        try manager.assetCheckpoint(id, body)
    }

    enum Plan { case complete, initial, resume }

    private struct Export {
        let id: UUID
        let type: PHAssetResourceType
        let name: String
        let hash: Data
    }

    func fetchAssets(for id: FFObjectID<FotoAsset>, from source: PhotoSource, writeTo folder: URL) async throws -> Plan {
        guard !source.resources.isEmpty else { throw FilenFotoError.missingResources }
        let existing = try checkpoint(id) { asset, _ -> Plan? in
            guard asset.localUuid == source.metadata.localIdentifier else { throw SyncError.sourceChanged }
            let all = asset.remoteResourcesArray
            let active = all.filter { !$0.isMarkedForDeletion }
            guard source.metadata.modified == asset.dateModified, active.count == source.resources.count else {
                return nil
            }
            var unmatched = active
            for item in source.resources {
                guard let index = unmatched.firstIndex(where: {
                    $0.assetResourceType == item.type && $0.originalFilename == item.name
                }) else { return nil }
                let resource = unmatched.remove(at: index)
                if resource.filenUuid == nil {
                    guard let url = resource.fileURL(in: folder),
                          FileManager.default.fileExists(atPath: url.path) else { return nil }
                }
            }
            try source.checkRevision()
            source.metadata.apply(to: asset)
            return all.contains { $0.isMarkedForDeletion || $0.filenUuid == nil } ? .resume : .complete
        }
        if let existing { return existing }

        let files = FileManager.default
        let staging = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }

        var exports: [Export] = []
        for item in source.resources {
            try Task.checkCancellation()
            let uuid = UUID()
            let url = staging.appending(path: uuid.uuidString)
            try await item.export(url)
            exports.append(Export(id: uuid, type: item.type, name: item.name,
                                  hash: Data(try FileManager.getSHA256(forFile: url))))
        }
        try source.checkRevision()
        return try checkpoint(id) { asset, context in
            try source.checkRevision()
            guard asset.localUuid == source.metadata.localIdentifier else { throw SyncError.sourceChanged }
            let old = asset.remoteResourcesArray
            var unmatched = old.filter { !$0.isMarkedForDeletion }
            var addedResource = false
            for item in exports {
                // A retry may have lost every working file. Match the bytes one-to-one
                // to preserve both confirmed uploads and ambiguous operation names.
                let uuid: UUID
                if let index = unmatched.firstIndex(where: {
                    $0.uuid != nil && $0.assetResourceType == item.type && $0.originalFilename == item.name
                        && $0.fileHashBinary == item.hash
                }), let existing = unmatched.remove(at: index).uuid {
                    uuid = existing
                } else {
                    uuid = item.id
                    addedResource = true
                    let resource = RemoteResource(context: context)
                    resource.uuid = uuid
                    resource.assetResourceType = item.type
                    resource.originalFilename = item.name
                    resource.parentAsset = asset
                    resource.fileHashBinary = item.hash
                }
                let destination = folder.appending(path: uuid.uuidString)
                if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }
                try files.moveItem(at: staging.appending(path: item.id.uuidString), to: destination)
            }
            for resource in unmatched { resource.isMarkedForDeletion = true }
            source.metadata.apply(to: asset, resourcesChanged: addedResource || !unmatched.isEmpty)
            // No earlier create could have run before the first resource plan was saved.
            return old.isEmpty && asset.filenResourceFolderUuid == nil ? .initial : .resume
        }
    }

    func syncClient() throws -> any SyncRemote {
        if let remote { return remote }
        return try session.unwrappedFilenClient()
    }
}
