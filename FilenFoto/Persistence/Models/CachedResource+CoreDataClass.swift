//
//  CachedResource+CoreDataClass.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/15/25.
//
//

import Foundation
import CoreData


public class CachedResource: NSManagedObject {
    private var pendingRemoval: (FFResourceCacheManager, UUID)?

    // Capture values on the owning queue. Only a successful store save may
    // remove a file when deletion cascades from a RemoteResource.
    public override func willSave() {
        super.willSave()
        pendingRemoval = nil
        guard isDeleted, let context = managedObjectContext, context.parent == nil,
              context.userInfo["cacheTransaction"] == nil, let name = fileName else { return }
        let cache = context.userInfo["resourceCache"] as? FFResourceCacheManager ?? .shared
        pendingRemoval = (cache, name)
    }

    public override func didSave() {
        super.didSave()
        guard let (cache, name) = pendingRemoval else { return }
        pendingRemoval = nil
        Task { await cache.handleCascade(name) }
    }

}
