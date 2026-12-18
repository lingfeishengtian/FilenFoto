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
    
    nonisolated func findFotoAsset(for localUuid: String) -> FotoAsset? {
        do {
            return try backgroundContext.performAndWait {
                let fetchRequest = FotoAsset.fetchRequest()
                fetchRequest.predicate = NSPredicate(format: "localUuid == %@", localUuid)
                fetchRequest.fetchLimit = 1
                
                let results = try backgroundContext.fetch(fetchRequest)
                return results.first
            }
        } catch {
            logger.error("Error checking for existing UUID: \(error)")
            return nil
        }
    }
    
    nonisolated func validateIsInBackgroundContext(object: NSManagedObject) -> Bool {
        object.managedObjectContext === backgroundContext
    }
    
    nonisolated func validateIsInMainContext(object: NSManagedObject) -> Bool {
        object.managedObjectContext === persistentContainer.viewContext
    }
    
    nonisolated func insert(for phAsset: PHAsset) -> FotoAsset {
        insert(localIdentifier: phAsset.localIdentifier) { dbAsset in
            FFCoreDataManager.set(filenFoto: dbAsset, for: phAsset)
        }
    }

    nonisolated func insert(
        localIdentifier: String,
        afterMiss: (() -> Void)? = nil,
        configure: (FotoAsset) -> Void
    ) -> FotoAsset {
        // A test can inject a competing insertion before the atomic lookup and creation.
        if let afterMiss, findFotoAsset(for: localIdentifier) == nil {
            afterMiss()
        }
        return backgroundContext.performAndWait { [self] in
            if let existing = findFotoAsset(for: localIdentifier) {
                return existing
            }
            let newFotoAsset = FotoAsset(context: backgroundContext)
            configure(newFotoAsset)
            
            backgroundContext.insert(newFotoAsset)
            
            do {
                try backgroundContext.save()
            } catch {
                assert(false)
                logger.error("\(error)")
            }
            
            return newFotoAsset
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
    nonisolated func backgroundRead<T: NSManagedObject, R>(
        _ id: FFObjectID<T>, _ body: (T) throws -> R
    ) throws -> R {
        try backgroundContext.performAndWait {
            guard let object = try backgroundContext.existingObject(with: id.raw) as? T,
                  !object.isDeleted else { throw FilenFotoError.coreDataContext }
            return try body(object)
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
    
    nonisolated func readOnly<T: NSManagedObject>(from objectId: FFObjectID<T>) -> ReadOnlyNSManagedObject<T>? {
        backgroundContext.performAndWait {
            guard let object = try? backgroundContext.existingObject(with: objectId.raw) as? T,
                  !object.isDeleted else { return nil }
            return .init(object, manager: self)
        }
    }
}
