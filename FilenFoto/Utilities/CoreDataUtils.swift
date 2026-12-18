//
//  CoreDataTypeUtils.swift
//  FilenFoto
//
//  Created by Hunter Han on 11/10/25.
//

import Foundation
import CoreData

struct FFObjectID<T: NSManagedObject>: Hashable, Sendable {
    let raw: NSManagedObjectID

    fileprivate init(_ object: T) {
        precondition(!object.objectID.isTemporaryID, "Save or obtain a permanent ID before sharing an object")
        raw = object.objectID
    }
}

/// Call on the object's context queue.
func typedID<T: NSManagedObject>(_ object: T) -> FFObjectID<T> {
    FFObjectID(object)
}

func withTemporaryManagedObjectContext<T: NSManagedObject, R: Sendable>(
    _ objectID: FFObjectID<T>,
    manager: FFCoreDataManager,
    _ body: @escaping (T, NSManagedObjectContext) throws -> R
) async throws -> R {
    let context = manager.newChildContext()
    let result = try await context.perform {
        guard let object = try context.existingObject(with: objectID.raw) as? T,
              !object.isDeleted else {
            throw FilenFotoError.coreDataContext
        }
        let value = try body(object, context)
        if context.hasChanges {
            try context.save()
        }
        return value
    }
    try await manager.saveBackgroundChanges()
    return result
}

func withTemporaryManagedObjectContext<T: NSManagedObject, R: Sendable>(
    _ objectID: FFObjectID<T>,
    manager: FFCoreDataManager,
    _ body: @escaping (T) throws -> R
) async throws -> R {
    return try await withTemporaryManagedObjectContext(objectID, manager: manager) { object, _ in
        return try body(object)
    }
}
