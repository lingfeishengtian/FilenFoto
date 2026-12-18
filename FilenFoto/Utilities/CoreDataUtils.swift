//
//  CoreDataTypeUtils.swift
//  FilenFoto
//
//  Created by Hunter Han on 11/10/25.
//

import Foundation
import CoreData

struct FFObjectID<T: NSManagedObject>: Hashable {
    let raw: NSManagedObjectID
    
    func getReadOnlyObject(manager: FFCoreDataManager = .shared) -> ReadOnlyNSManagedObject<T>? {
        manager.readOnly(from: self)
    }
}

@dynamicMemberLookup
public struct ReadOnlyNSManagedObject<RawNSManagedObject: NSManagedObject> {
    private let object: RawNSManagedObject
    private let context: NSManagedObjectContext?
    
    public init(_ object: RawNSManagedObject) {
        self.init(object, manager: .shared)
    }

    init(_ object: RawNSManagedObject, manager: FFCoreDataManager) {
        #if DEBUG
        let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"

        if !isPreview {
            assert(!object.objectID.isTemporaryID)
            assert(manager.validateIsInBackgroundContext(object: object) || manager.validateIsInMainContext(object: object))
        }
        #endif
        self.object = object
        self.context = object.managedObjectContext
    }
    
    public var underlyingObject: RawNSManagedObject {
        get {
            object
        }
    }
    
    /// Exposes only read-only KeyPaths (compile-time safety)
    public subscript<T>(dynamicMember keyPath: KeyPath<RawNSManagedObject, T>) -> T {
        guard let context else { return object[keyPath: keyPath] }
        return context.performAndWait { object[keyPath: keyPath] }
    }
}

func typedID<T: NSManagedObject>(_ object: T) -> FFObjectID<T> {
    FFObjectID(raw: object.objectID)
}

func typedID<T: NSManagedObject>(_ object: ReadOnlyNSManagedObject<T>) -> FFObjectID<T> {
    typedID(object.underlyingObject)
}

func withTemporaryManagedObjectContext<T: NSManagedObject, R>(
    _ objectID: FFObjectID<T>,
    manager: FFCoreDataManager = .shared,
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

func withTemporaryManagedObjectContext<T: NSManagedObject, R>(
    _ objectID: FFObjectID<T>,
    manager: FFCoreDataManager = .shared,
    _ body: @escaping (T) throws -> R
) async throws -> R {
    return try await withTemporaryManagedObjectContext(objectID, manager: manager) { object, _ in
        return try body(object)
    }
}
