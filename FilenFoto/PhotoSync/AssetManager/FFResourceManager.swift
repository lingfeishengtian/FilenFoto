//
//  FFAssetManager.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/15/25.
//

import CoreData
import Foundation
import Photos
import os.log

class FFResourceManager {
    let logger = Logger(subsystem: Bundle.main.bundlePath, category: "FFAssetManager")

    let manager: FFCoreDataManager
    let session: PhotoContext

    init(manager: FFCoreDataManager, session: PhotoContext) {
        self.manager = manager
        self.session = session
    }

    private func validate(remoteResources: [RemoteResource], existIn workingDirectory: URL) -> Bool {
        let contentsOfWorkingDirectory = (try? FileManager.default.contentsOfDirectory(at: workingDirectory, includingPropertiesForKeys: .none)) ?? []

        for remoteResource in remoteResources {
            if !contentsOfWorkingDirectory.contains(remoteResource.fileURL(in: workingDirectory)!) {
                return false
            }
        }

        return true
    }

    /// Fetches assets for the given FotoAsset from the iOS Photo asset and writes to the specified destination folder. Throws if context generation fails.
    ///
    /// - Returns: Whether or not a remote sync to the cloud service provider is required.
    func fetchAssets(for parentContextFotoAsset: FFObjectID<FotoAsset>, from iosPhotoAsset: PHAsset, writeTo destinationFolder: URL) async throws
        -> WorkingAssetState
    {
        let resources = PHAssetResource.assetResources(for: iosPhotoAsset)
        let existingState = try await withTemporaryManagedObjectContext(parentContextFotoAsset, manager: manager) { [self] dbAsset -> WorkingAssetState? in
            let existing = dbAsset.remoteResourcesArray
            guard !existing.isEmpty, iosPhotoAsset.modificationDate == dbAsset.dateModified,
                  resources.count == existing.count else { return nil }

            let filesPresent = validate(remoteResources: existing, existIn: destinationFolder)
            if existing.allSatisfy({ $0.filenUuid != nil }) {
                return filesPresent ? .alreadySynced : .needsDownloadFromCloud
            }
            return filesPresent ? .needsSync : nil
        }
        if let existingState { return existingState }

        try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
        try FileManager.default.clearDirectoryContents(at: destinationFolder)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true

        // Stage every file before replacing metadata, so a failed export cannot commit a partial set.
        var staged: [(id: UUID, type: PHAssetResourceType, name: String, hash: Data)] = []
        for resource in resources {
            let id = UUID()
            let url = destinationFolder.appending(path: id.uuidString)
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options)
            let hash = Data(try FileManager.getSHA256(forFile: url))
            staged.append((id, resource.type, resource.originalFilename, hash))
        }

        try await withTemporaryManagedObjectContext(parentContextFotoAsset, manager: manager) { [staged] dbAsset, context in
            for oldResource in dbAsset.remoteResourcesArray {
                oldResource.isMarkedForDeletion = true
            }
            for item in staged {
                let resource = RemoteResource(context: context)
                resource.uuid = item.id
                resource.assetResourceType = item.type
                resource.originalFilename = item.name
                resource.parentAsset = dbAsset
                resource.fileHashBinary = item.hash
            }
        }
        return .needsSync
    }

    /// Syncs resources from the working directory without retaining managed objects during transfers.
    func syncResources(in workingDirectory: URL, for fotoAssetId: FFObjectID<FotoAsset>) async throws {
        let folder = try await filenCreateRootFolderIfNeeded(fotoAssetId: fotoAssetId)
        let (uploads, deletions) = try await withTemporaryManagedObjectContext(fotoAssetId, manager: manager) { dbAsset in
            let resources = dbAsset.remoteResourcesArray
            let uploads = resources.filter { $0.filenUuid == nil && !$0.isMarkedForDeletion }.map { typedID($0) }
            let deletions = resources.filter { $0.isMarkedForDeletion }.map { typedID($0) }
            return (uploads, deletions)
        }
        for resource in uploads {
            try await filenUpload(resource: resource, inCloudFolder: folder.uuidString, inLocalFolder: workingDirectory)
        }
        for resource in deletions {
            try await filenDelete(resource: resource, inLocalFolder: workingDirectory)
        }
    }

    private func filenCreateRootFolderIfNeeded(fotoAssetId: FFObjectID<FotoAsset>) async throws -> UUID {
        if let existing = try await withTemporaryManagedObjectContext(fotoAssetId, manager: manager, { $0.filenResourceFolderUuid }) {
            return existing
        }
        let client = try session.unwrappedFilenClient()
        let root = try session.unwrappedRootFolderDirectory()
        let directory = try await client.createDirInDir(parentUuid: root.uuidString, name: UUID().uuidString)
        guard let id = UUID(uuidString: directory.uuid) else { throw FilenFotoError.invalidFile }
        try await withTemporaryManagedObjectContext(fotoAssetId, manager: manager) { $0.filenResourceFolderUuid = id }
        return id
    }

    // TODO: Validate sync status (filen folder and file contents exist?)
    // TODO: Vaildate file hashes (after they're downloaded into the working set)
}
