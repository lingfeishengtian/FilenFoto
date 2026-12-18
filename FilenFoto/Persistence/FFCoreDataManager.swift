//
//  FFCoreDataManager.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/6/25.
//

import Foundation
import CoreData
import Photos
import os

actor FFCoreDataManager {
    private let persistentContainer: NSPersistentContainer
    private let backgroundContext: NSManagedObjectContext
    private let cacheOwner = ResourceCacheOwner()
    private let assetCheckpoints = OSAllocatedUnfairLock(initialState: ())
    
    let logger = Logger(subsystem: "com.hunterhan.FilenFoto", category: "CoreData")
    
    // Reuse a single model so multiple temporary stores resolve the same entity classes.
    private static let model = NSPersistentContainer(name: "FilenFotoModel").managedObjectModel

    init(storeURL: URL? = nil) {
        persistentContainer = NSPersistentContainer(name: "FilenFotoModel", managedObjectModel: Self.model)
        
#if DEBUG
        let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
        if isPreview {
            if let description = persistentContainer.persistentStoreDescriptions.first {
                description.url = URL(fileURLWithPath: "/dev/null")
            }
        }
#endif
        
        if let storeURL {
            persistentContainer.persistentStoreDescriptions = [NSPersistentStoreDescription(url: storeURL)]
        }

        for description in persistentContainer.persistentStoreDescriptions {
            description.shouldMigrateStoreAutomatically = true
            description.shouldInferMappingModelAutomatically = true
        }
        persistentContainer.loadPersistentStores { description, error in
            if let error = error {
                fatalError("Failed to load Core Data stack: \(error)")
            }
        }
        let viewContext = persistentContainer.viewContext
        let cacheOwner = self.cacheOwner
        viewContext.automaticallyMergesChangesFromParent = true
        viewContext.userInfo[ResourceCacheOwner.contextKey] = cacheOwner

        let writer = persistentContainer.newBackgroundContext()
        writer.performAndWait {
            writer.automaticallyMergesChangesFromParent = true
            writer.userInfo[ResourceCacheOwner.contextKey] = cacheOwner
        }
        backgroundContext = writer
    }
    
    nonisolated func findFotoAsset(for localUuid: String) throws -> FFObjectID<FotoAsset>? {
        try backgroundContext.performAndWait {
            try lookupOnWriter(localUuid)
        }
    }

    private nonisolated func lookupOnWriter(_ localUuid: String) throws -> FFObjectID<FotoAsset>? {
        let request = FotoAsset.fetchRequest()
        request.predicate = NSPredicate(format: "localUuid == %@", localUuid)
        request.fetchLimit = 1
        guard let asset = try backgroundContext.fetch(request).first else { return nil }
        guard !asset.objectID.isTemporaryID else { throw FilenFotoError.coreDataContext }
        return typedID(asset)
    }

    nonisolated func insert(for phAsset: PHAsset) throws -> FFObjectID<FotoAsset> {
        try insert(localIdentifier: phAsset.localIdentifier) { dbAsset in
            FFCoreDataManager.set(filenFoto: dbAsset, for: phAsset)
        }
    }

    nonisolated func insert(
        localIdentifier: String,
        afterMiss: (() throws -> Void)? = nil,
        configure: (FotoAsset) -> Void
    ) throws -> FFObjectID<FotoAsset> {
        // A test can inject a competing insertion before the atomic lookup and creation.
        if let afterMiss, try findFotoAsset(for: localIdentifier) == nil {
            try afterMiss()
        }
        return try backgroundContext.performAndWait {
            if let existing = try lookupOnWriter(localIdentifier) { return existing }
            let asset = FotoAsset(context: backgroundContext)
            configure(asset)
            do {
                try backgroundContext.save()
                return typedID(asset)
            } catch {
                backgroundContext.delete(asset)
                throw error
            }
        }
    }

    @MainActor
    var mainContext: NSManagedObjectContext {
        persistentContainer.viewContext
    }
    
    nonisolated var managedObjectModel: NSManagedObjectModel {
        persistentContainer.managedObjectModel
    }
    
    func saveBackgroundChanges() async throws {
        try await backgroundContext.perform { [self] in
            if backgroundContext.hasChanges {
                try backgroundContext.save()
            }
        }
    }

    func saveContextIfNeeded() async {
        do {
            try await saveBackgroundChanges()
        } catch {
            logger.error("Error saving background context: \(error)")
        }
    }

    /// Read an existing object's values on its owning queue. Return only IDs or snapshots.
    nonisolated func backgroundRead<T: NSManagedObject, R: Sendable>(
        _ id: FFObjectID<T>, _ body: (T) throws -> R
    ) throws -> R {
        try backgroundContext.performAndWait {
            guard let object = try backgroundContext.existingObject(with: id.raw) as? T,
                  !object.isDeleted else { throw FilenFotoError.coreDataContext }
            return try body(object)
        }
    }

    /// Resource revisions and provider publication share this transaction boundary.
    /// A fresh context sees the latest committed revision and discards failed saves.
    nonisolated func assetCheckpoint<R: Sendable>(
        _ id: FFObjectID<FotoAsset>, _ body: (FotoAsset, NSManagedObjectContext) throws -> R
    ) throws -> R {
        try assetCheckpoints.withLock {
            let context = newStoreContext()
            return try context.performAndWait {
                guard let asset = try context.existingObject(with: id.raw) as? FotoAsset,
                      !asset.isDeleted else { throw FilenFotoError.coreDataContext }
                let result = try body(asset, context)
                if context.hasChanges { try context.save() }
                return result
            }
        }
    }

    nonisolated func installResourceCache(_ cache: FFResourceCacheManager) {
        cacheOwner.set(cache)
    }

    nonisolated func newStoreContext() -> NSManagedObjectContext {
        let context = persistentContainer.newBackgroundContext()
        context.performAndWait {
            context.userInfo[ResourceCacheOwner.contextKey] = cacheOwner
        }
        return context
    }

    nonisolated func newChildContext() -> NSManagedObjectContext {
        let childContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        childContext.parent = backgroundContext
        
        return childContext
    }
}
