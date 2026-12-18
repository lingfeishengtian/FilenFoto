//
//  CachedResource+CoreDataClass.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/15/25.
//
//

import Foundation
import CoreData
import os


// The contexts keep the reference alive without making the cache and its manager retain each other.
final class ResourceCacheOwner: Sendable {
    static let contextKey = "resourceCacheOwner"

    private struct Reference {
        weak var cache: FFResourceCacheManager?
    }

    private let reference = OSAllocatedUnfairLock(initialState: Reference())

    func set(_ cache: FFResourceCacheManager) {
        reference.withLock { $0.cache = cache }
    }

    var cache: FFResourceCacheManager? {
        reference.withLock { $0.cache }
    }
}

public class CachedResource: NSManagedObject {
    private var pendingRemoval: (FFResourceCacheManager, UUID)?

    // Capture values on the owning queue. Only a successful store save may
    // remove a file when deletion cascades from a RemoteResource.
    public override func willSave() {
        super.willSave()
        pendingRemoval = nil
        guard isDeleted, let context = managedObjectContext, context.parent == nil,
              context.userInfo["cacheTransaction"] == nil, let name = fileName,
              let owner = context.userInfo[ResourceCacheOwner.contextKey] as? ResourceCacheOwner,
              let cache = owner.cache else { return }
        pendingRemoval = (cache, name)
    }

    public override func didSave() {
        super.didSave()
        guard let (cache, name) = pendingRemoval else { return }
        pendingRemoval = nil
        Task { await cache.handleCascade(name) }
    }

}
