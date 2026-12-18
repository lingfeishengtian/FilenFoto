import CoreData
import Foundation
import Testing
import os
@testable import FilenFoto

@MainActor
struct FFCoreDataConcurrencyTests {
    private nonisolated static func seed(_ dbAsset: FotoAsset, id: String) {
        dbAsset.uuid = UUID()
        dbAsset.localUuid = id
        dbAsset.dateCreated = .distantPast
        dbAsset.dateModified = .distantPast
    }

    private func insert(_ manager: FFCoreDataManager) -> FFObjectID<FotoAsset> {
        typedID(manager.insert(localIdentifier: "photo") { Self.seed($0, id: "photo") })
    }

    private func parentContext(_ manager: FFCoreDataManager) throws -> NSManagedObjectContext {
        let child = manager.newChildContext()
        return try child.performAndWait { try #require(child.parent) }
    }

    @Test(arguments: ["photo", "other"])
    func interleavedInsertions(secondID: String) throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }

        // Suspend the first insertion after lookup. A second caller wins the race
        // before the first resumes. Neither caller needs a real Photos library.
        let manager = store.manager
        _ = manager.insert(localIdentifier: "photo", afterMiss: {
            _ = manager.insert(localIdentifier: secondID) { Self.seed($0, id: secondID) }
        }) { Self.seed($0, id: "photo") }

        let saved = try manager.mainContext.fetch(FotoAsset.fetchRequest())
        #expect(saved.compactMap(\.localUuid).sorted() == Set(["photo", secondID]).sorted())
    }

    @Test func concurrentIndependentInsertions() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let manager = store.manager
        let ids = (0..<16).map { "photo-\($0)" }
        await withTaskGroup(of: Void.self) { group in
            for id in ids {
                group.addTask {
                    _ = manager.insert(localIdentifier: id) { Self.seed($0, id: id) }
                }
            }
        }
        let saved = try manager.mainContext.fetch(FotoAsset.fetchRequest())
        #expect(saved.compactMap(\.localUuid).sorted() == ids.sorted())
    }

    @Test func thrownOperationDoesNotLeakChanges() async throws {
        enum Failure: Error { case interrupted }
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let id = insert(store.manager)
        do {
            try await withTemporaryManagedObjectContext(id, manager: store.manager) { dbAsset in
                dbAsset.pixelWidth = 111
                throw Failure.interrupted
            }
            Issue.record("The interrupted operation returned successfully")
        } catch Failure.interrupted {}
        let parent = try parentContext(store.manager)
        let width = try await parent.perform {
            try #require(parent.existingObject(with: id.raw) as? FotoAsset).pixelWidth
        }
        #expect(width == 0)
    }

    @Test func deletedObjectIsRejectedBeforeBodyRuns() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let id = insert(store.manager)
        let parent = try parentContext(store.manager)
        try await parent.perform {
            parent.delete(try parent.existingObject(with: id.raw))
            try parent.save()
        }
        do {
            try await withTemporaryManagedObjectContext(id, manager: store.manager) { _ in
                // Never fire a missing object's fault, which can raise an Objective-C exception.
                _ = Issue.record("A deleted photo reached the operation body")
            }
            Issue.record("The helper reported success for a missing photo")
        } catch {
            // The failure must occur before entering the body.
        }
    }

    @Test func awaitingSaveWaitsForParentCommit() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let id = insert(store.manager)
        let parent = try parentContext(store.manager)
        let release = DispatchSemaphore(value: 0)
        let finished = OSAllocatedUnfairLock(initialState: false)
        func enqueueEdit() {
            parent.perform {
                let dbAsset = parent.object(with: id.raw) as! FotoAsset
                dbAsset.pixelWidth = 222
                // Bound the wait so even a correctly awaited save can complete.
                _ = release.wait(timeout: .now() + 1)
                finished.withLock { $0 = true }
            }
        }
        enqueueEdit()
        await store.manager.saveContextIfNeeded()
        let returnedBeforeQueueDrained = finished.withLock { !$0 }
        release.signal()
        #expect(!returnedBeforeQueueDrained)
        let saved = try #require(store.manager.mainContext.fetch(FotoAsset.fetchRequest()).first)
        #expect(saved.pixelWidth == 222)
    }

    @Test func galleryReadsCommittedValuesWhileWriterIsEditing() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let manager = store.manager
        let id = insert(manager)
        let gallery = manager.mainContext
        try await withTemporaryManagedObjectContext(id, manager: manager) { dbAsset in
            dbAsset.pixelWidth = 640
            try gallery.performAndWait {
                let displayed = try #require(gallery.fetch(FotoAsset.fetchRequest()).first)
                #expect(displayed.pixelWidth == 0)
                #expect(displayed.pixelHeight == 0)
            }
            dbAsset.pixelHeight = 480
        }
        manager.mainContext.reset()
        let updated = try #require(manager.mainContext.fetch(FotoAsset.fetchRequest()).first)
        #expect(updated.pixelWidth == 640)
        #expect(updated.pixelHeight == 480)
    }

    @Test func overlappingEditsPreserveUnrelatedFields() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let manager = store.manager
        let id = insert(manager)
        // Keep the first edit pending while the second child commits its change.
        let first = manager.newChildContext()
        try await first.perform {
            let dbAsset = try #require(first.existingObject(with: id.raw) as? FotoAsset)
            dbAsset.pixelWidth = 640
        }
        try await withTemporaryManagedObjectContext(id, manager: manager) { second in
            second.pixelHeight = 480
        }
        try await first.perform { try first.save() }
        try await manager.saveBackgroundChanges()
        let saved = try #require(manager.mainContext.fetch(FotoAsset.fetchRequest()).first)
        #expect(saved.pixelWidth == 640)
        #expect(saved.pixelHeight == 480)
    }
}
