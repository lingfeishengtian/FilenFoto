import CoreData
import Foundation
@testable import FilenFoto

/// Each test owns a real SQLite store, including its WAL and shared-memory files.
@MainActor
struct CoreDataTestStore {
    let directory: URL
    let manager: FFCoreDataManager

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        manager = FFCoreDataManager(storeURL: directory.appendingPathComponent("Test.sqlite"))
    }

    /// Drain pending parent saves before detaching the store and removing its files.
    func close() throws {
        let context = manager.mainContext
        let child = manager.newChildContext()
        let parent = child.performAndWait { child.parent! }
        parent.performAndWait { parent.reset() }
        context.reset()
        let coordinator = context.persistentStoreCoordinator!
        for store in coordinator.persistentStores {
            try coordinator.remove(store)
        }
        try FileManager.default.removeItem(at: directory)
    }
}
