//
//  WorkingSetObject.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/14/25.
//

import Foundation
import CoreData
import Photos.PHAssetResource
import os.log
import UIKit

enum WorkingAssetState {
    case unknown
    case needsSync
    case needsDownloadFromCloud
    case alreadySynced
}

struct WorkingSetIO {
    var requestStarted: () -> Void = {}
    var cacheOut: (FFObjectID<RemoteResource>, URL) async -> Bool = {
        await FFResourceCacheManager.shared.cacheOut(from: $0, to: $1)
    }
    var insert: (FFObjectID<RemoteResource>, URL) async throws -> Void = {
        try await FFResourceCacheManager.shared.insert(remoteResourceId: $0, fileUrl: $1)
    }
    var download: (ReadOnlyNSManagedObject<RemoteResource>, URL, Bool) async throws -> Void
    var cancel: (ReadOnlyNSManagedObject<RemoteResource>) throws -> Void
}

actor WorkingSetFotoAsset {
    private let io: WorkingSetIO
    private let manager: FFCoreDataManager
    nonisolated let asset: ReadOnlyNSManagedObject<FotoAsset>
    nonisolated let workingSetRootFolder: URL
    let assetManager: FFResourceManager
    let logger: Logger

    private var resourceState: WorkingAssetState = .unknown
    
    var thumbnail: UIImage? {
        ThumbnailProvider.shared.thumbnail(for: asset)
    }
    
    init(asset: FFObjectID<FotoAsset>, manager: FFCoreDataManager = .shared,
         directory: URL = FileManager.workingSetDirectory, io: WorkingSetIO? = nil) {
        let assetManager = FFResourceManager()
        self.assetManager = assetManager
        self.manager = manager
        self.io = io ?? WorkingSetIO(download: assetManager.filenDownload, cancel: assetManager.cancelDownload)
        guard let asset = asset.getReadOnlyObject(manager: manager) else {
            fatalError("Tried making a WorkingSetFotoAsset with a nil asset")
        }
        
        if asset.uuid == nil {
            fatalError("Asset must have a UUID")
        }
        
        self.asset = asset
        self.workingSetRootFolder = directory.appendingPathComponent(asset.uuid!.uuidString, conformingTo: .folder)
        self.logger = .init(subsystem: "com.github.hunterhan.FilenFoto", category: "WorkingSetFotoAsset")
    }
    
    func retrieveResources(withSupportingPHAsset iosAsset: PHAsset? = nil) async throws {
        if iosAsset == nil && asset.countOfRemoteResources == 0 {
            throw FilenFotoError.missingResources
        }
        
        if let iosAsset {
            resourceState = try await assetManager.fetchAssets(for: typedID(asset), from: iosAsset, writeTo: workingSetRootFolder)
        } else {
            resourceState = .needsDownloadFromCloud
        }
        
        if asset.countOfRemoteResources == 0 {
            throw FilenFotoError.missingResources
        }
        
        if resourceState == .needsSync {
            try await assetManager.syncResources(in: workingSetRootFolder, for: typedID(asset))
            
            resourceState = .alreadySynced
        }
    }
    
    func resource(for resourceType: PHAssetResourceType, cancellable: Bool = false) async throws -> URL {
        io.requestStarted()
        try? FileManager.default.createDirectory(at: workingSetRootFolder, withIntermediateDirectories: true)

        let remoteResource = asset.remoteResourcesArray.first {
            $0.assetResourceType == resourceType
        }
        
        guard let remoteResource else {
            throw FilenFotoError.remoteResourceNotFoundInFilen
        }
        
        let fileUrl = remoteResource.fileURL(in: workingSetRootFolder)
        
        guard let fileUrl else {
            throw FilenFotoError.invalidFile
        }
        
        if FileManager.default.fileExists(atPath: fileUrl.path()) {
            await cache(remoteResource)
            return fileUrl
        }
        
        if await io.cacheOut(typedID(remoteResource), fileUrl) {
            return fileUrl
        }
        
        try await io.download(ReadOnlyNSManagedObject(remoteResource, manager: manager), workingSetRootFolder, cancellable)
        await cache(remoteResource)

        return fileUrl
    }
    
    func cache(_ remoteResource: RemoteResource) async {
        let fileURL = remoteResource.fileURL(in: workingSetRootFolder)!
        let doesFileExist = FileManager.default.fileExists(atPath: fileURL.path())
        
        if !doesFileExist {
            return
        }
        
        do {
            try await io.insert(typedID(remoteResource), fileURL)
        } catch {
            logger.error("Failed to insert remote resource into cache or failed to cancel download: \(error)")
        }
    }
    
    deinit {
        // Clean working directory just in case a session before exited abnormally
        for remoteResource in asset.remoteResourcesArray {
            try? io.cancel(ReadOnlyNSManagedObject(remoteResource, manager: manager))
        }
        
        try? FileManager.default.clearDirectoryContents(at: workingSetRootFolder)
        try? FileManager.default.removeItem(at: workingSetRootFolder)
    }
}
