//
//  WorkingSet.swift
//  FilenFoto
//
//  Created by Hunter Han on 10/4/25.
//

import Foundation
import CoreData
import os

final class FFWorkingSet {
    private let assetManager: FFResourceManager
    private let directory: URL
    private let io: WorkingSetIO

    init(assetManager: FFResourceManager, cache: FFResourceCacheManager, directory: URL) {
        self.assetManager = assetManager
        self.directory = directory
        io = WorkingSetIO(
            cacheOut: { await cache.cacheOut(from: $0, to: $1) },
            insert: { try await cache.insert(remoteResourceId: $0, fileUrl: $1) },
            download: assetManager.filenDownload,
            cancel: assetManager.cancelDownload
        )
    }
    
    private let workingSetMap = NSMapTable<NSManagedObjectID, WorkingSetFotoAsset>(
        keyOptions: .strongMemory,
        valueOptions: .weakMemory
    )
    
    private let lock = OSAllocatedUnfairLock()
    
    func requestWorkingSet(for asset: FotoAsset) -> WorkingSetFotoAsset {
        requestWorkingSet(for: typedID(asset))
    }

    func requestWorkingSet(for typedObjectId: FFObjectID<FotoAsset>) -> WorkingSetFotoAsset {
        let assetObjectId = typedObjectId.raw
        
        return lock.withLock {
            if let workingAsset = workingSetMap.object(forKey: assetObjectId) {
                return workingAsset
            }
            
            let workingAsset = WorkingSetFotoAsset(asset: typedObjectId, assetManager: assetManager, directory: directory, io: io)

            workingSetMap.setObject(workingAsset, forKey: assetObjectId)
            return workingAsset
        }
    }
    
    #if DEBUG
    func assertWorkingSetIsEmpty() {
        lock.withLock {
            assert(workingSetMap.count == 0)
        }
    }
    #endif
}
