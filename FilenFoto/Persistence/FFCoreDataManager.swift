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
    static let shared = FFCoreDataManager()
    
    private let persistentContainer: NSPersistentContainer
    private let backgroundContext: NSManagedObjectContext
    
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
        persistentContainer.viewContext.automaticallyMergesChangesFromParent = true
        
        backgroundContext = persistentContainer.newBackgroundContext()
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
        afterMiss: () -> Void = {},
        configure: (FotoAsset) -> Void
    ) -> FotoAsset {
        if let existingFotoAsset = findFotoAsset(for: localIdentifier) {
            return existingFotoAsset
        }
        
        afterMiss()
        return backgroundContext.performAndWait { [self] in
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
    
    func saveContextIfNeeded() {
        backgroundContext.perform { [self] in
            if backgroundContext.hasChanges {
                do {
                    logger.info("Saving background context with \(self.backgroundContext.insertedObjects.count) inserted objects, \(self.backgroundContext.updatedObjects.count) updated objects, and \(self.backgroundContext.deletedObjects.count) deleted objects.")
                    try backgroundContext.save()
                } catch {
                    // TODO: Handle error
                    assert(false)
                    logger.error("Error saving background context: \(error)")
                }
            }
        }
    }
    
    nonisolated func newChildContext() -> NSManagedObjectContext {
        let childContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        childContext.parent = backgroundContext
        
        return childContext
    }
    
    nonisolated func readOnly<T: NSManagedObject>(from objectId: FFObjectID<T>) -> ReadOnlyNSManagedObject<T>? {
        let object = backgroundContext.object(with: objectId.raw) as? T
        
        guard let object else {
            return nil
        }
        
        return .init(object, manager: self)
    }
}
