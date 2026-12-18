//
//  FFAssetManager.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/13/25.
//

import CoreData
import Foundation
import Photos.PHAssetResource
import os.log

actor FFResourceCacheManager {
    static let shared = FFResourceCacheManager()

    // Temporary constant variable for now
    let photoCacheMaximumSize: UInt64
    private let manager: FFCoreDataManager
    var currentSizeOfCache: UInt64

    let logger = Logger(subsystem: "com.hunterhan.FilenFoto", category: "AssetManager")
    let persistedPhotoCacheFolder: URL

    init(manager: FFCoreDataManager = .shared, directory: URL = FileManager.photoCacheDirectory,
         capacity: UInt64 = 200 * 1024 * 1024) {
        self.manager = manager
        self.persistedPhotoCacheFolder = directory
        self.photoCacheMaximumSize = capacity
        self.currentSizeOfCache = 0

        let cacheFetchRequest: NSFetchRequest<NSFetchRequestResult> = CachedResource.fetchRequest()

        let sumExpression = NSExpression(
            forFunction: "sum:",
            arguments: [
                NSExpression(forKeyPath: #keyPath(CachedResource.fileSize))
            ])

        let sumExpressionDescription = NSExpressionDescription()
        sumExpressionDescription.name = "totalFileSize"
        sumExpressionDescription.expression = sumExpression
        sumExpressionDescription.expressionResultType = .integer64AttributeType

        cacheFetchRequest.resultType = .dictionaryResultType
        cacheFetchRequest.propertiesToFetch = [sumExpressionDescription]

        do {
            let objectContext = manager.newChildContext()
            let fetchedQueryResult = try objectContext.fetch(cacheFetchRequest)

            if let resultDict = fetchedQueryResult.first as? [String: Any],
                let totalFileSize = resultDict["totalFileSize"] as? UInt64
            {
                self.currentSizeOfCache = totalFileSize
            }
        } catch {
            logger.error("Failed to fetch cache size: \(error.localizedDescription)")
        }
    }

    /// I allow this to be CachedResource since the only caller will be CachedResource itself
    fileprivate func delete(_ cachedResource: CachedResource) async {
        guard let name = cachedResource.fileName else {
            logger.error("Tried to delete cached asset file but the CachedAsset had no fileName")

            return
        }

        let fileURL = persistedPhotoCacheFolder.appendingPathComponent(name.uuidString)

        do {
            try FileManager.default.removeItem(at: fileURL)
            currentSizeOfCache -= UInt64(cachedResource.fileSize)
        } catch {
            logger.error("Failed to delete cached asset file at \(fileURL.path): \(error.localizedDescription)")
        }
    }

    func ensureCacheSizeLimit() async {
        if currentSizeOfCache <= photoCacheMaximumSize {
            return
        }

        let objectContext = manager.newChildContext()
        
        objectContext.userInfo["resourceCache"] = self
        let fetchRequest = CachedResource.fetchRequest()
        fetchRequest.sortDescriptors = [NSSortDescriptor(key: #keyPath(CachedResource.lastAccessDate), ascending: true)]

        // Delete until we're under the limit
        let fetchedAssets: [CachedResource] = (try? objectContext.fetch(fetchRequest)) ?? []
        for cachedAsset in fetchedAssets {
            if currentSizeOfCache <= photoCacheMaximumSize {
                break
            }

            objectContext.delete(cachedAsset)
        }
        
        do {
            try objectContext.save()
            
            await manager.saveContextIfNeeded()
        } catch {
            logger.error("Failed to save context: \(error.localizedDescription)")
        }
    }

    /// This will move the file from the given URL into the cache and create a corresponding CachedResource object
    func insert(remoteResourceId: FFObjectID<RemoteResource>, fileUrl: URL) async throws {
        guard let fileSize = FileManager.default.sizeOfFile(at: fileUrl) else {
            throw FilenFotoError.invalidFile
        }
        
        try await withTemporaryManagedObjectContext(remoteResourceId, manager: manager) { remoteResource, objectContext in
            if let cachedResource = remoteResource.cachedResource {
                cachedResource.lastAccessDate = .now
                return
            }
            
            let cachedResource = CachedResource(context: objectContext)
            cachedResource.remoteResource = remoteResource
            cachedResource.fileName = UUID()
            cachedResource.fileSize = fileSize
            cachedResource.lastAccessDate = Date()
            
            let destinationUrl = persistedPhotoCacheFolder.appendingPathComponent(cachedResource.fileName!.uuidString)
            
            assert((FileManager.default.sizeOfFile(at: fileUrl) ?? 0) > 0)
            
            do {
                try FileManager.default.copyItem(at: fileUrl, to: destinationUrl)
                currentSizeOfCache += UInt64(fileSize)
                
                await ensureCacheSizeLimit()
            } catch {
                objectContext.userInfo["resourceCache"] = self
                objectContext.delete(cachedResource)
                
                throw error
            }
        }
    }
    
    // TODO: Temp move all instances of getting the cache directory into an extension of the cache NSManagedObject
    func cacheOut(from remoteResourceId: FFObjectID<RemoteResource>, to destinationURL: URL) async -> Bool {
        do {
            return try await withTemporaryManagedObjectContext(remoteResourceId, manager: manager) { remoteResource, objectContext in
                guard let cachedResource = remoteResource.cachedResource else {
                    return false
                }
                
                guard let fileName = cachedResource.fileName, cachedResource.remoteResource != nil else {
                    return false
                }
                
                cachedResource.lastAccessDate = .now
                let cachedUrlLocation = persistedPhotoCacheFolder.appending(path: fileName.uuidString)
                
                do {
                    try FileManager.default.copyItem(at: cachedUrlLocation, to: destinationURL)
                    return true
                } catch {
                    logger.warning("The cache file doesn't exist at \(cachedUrlLocation) or \(error), deleting the CacheResource")
                }
                
                objectContext.userInfo["resourceCache"] = self
                objectContext.delete(cachedResource)
                return false
            }
        } catch {
            logger.error("Found context error: \(error)")
            
            return false
        }
    }
}

extension CachedResource {
    override public func prepareForDeletion() {
        super.prepareForDeletion()

        // Direct eviction belongs to the cache that owns this context.
        let cache = managedObjectContext?.userInfo["resourceCache"] as? FFResourceCacheManager ?? .shared
        Task {
            await cache.delete(self)
        }
    }
}
