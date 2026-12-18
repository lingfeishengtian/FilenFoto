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

    private func insert(_ manager: FFCoreDataManager) throws -> FFObjectID<FotoAsset> {
        try manager.insert(localIdentifier: "photo") { Self.seed($0, id: "photo") }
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
        _ = try manager.insert(localIdentifier: "photo", afterMiss: {
            _ = try manager.insert(localIdentifier: secondID) { Self.seed($0, id: secondID) }
        }) { Self.seed($0, id: "photo") }

        let saved = try manager.mainContext.fetch(FotoAsset.fetchRequest())
        #expect(saved.compactMap(\.localUuid).sorted() == Set(["photo", secondID]).sorted())
    }

    @Test func concurrentIndependentInsertions() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let manager = store.manager
        let ids = (0..<16).map { "photo-\($0)" }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for id in ids {
                group.addTask {
                    _ = try manager.insert(localIdentifier: id) { Self.seed($0, id: id) }
                }
            }
            try await group.waitForAll()
        }
        let saved = try manager.mainContext.fetch(FotoAsset.fetchRequest())
        #expect(saved.compactMap(\.localUuid).sorted() == ids.sorted())
    }

    @Test func concurrentInsertAndFindReturnOnePermanentID() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let manager = store.manager
        let ids = try await withThrowingTaskGroup(of: FFObjectID<FotoAsset>.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    try manager.insert(localIdentifier: "photo") { Self.seed($0, id: "photo") }
                }
            }
            var results = Set<FFObjectID<FotoAsset>>()
            for try await id in group { results.insert(id) }
            return results
        }
        let found = try #require(try manager.findFotoAsset(for: "photo"))
        #expect(!found.raw.isTemporaryID)
        #expect(ids == [found])
        #expect(try manager.mainContext.count(for: FotoAsset.fetchRequest()) == 1)
    }

    @Test func gallerySnapshotsSurviveEditsAndRejectStaleIDs() throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let manager = store.manager
        let context = manager.mainContext
        let request = FotoAsset.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(keyPath: \FotoAsset.dateCreated, ascending: false)]
        let controller = NSFetchedResultsController(fetchRequest: request,
            managedObjectContext: context, sectionNameKeyPath: nil, cacheName: nil)
        let id = try insert(manager)
        let original = try #require(controller.gallerySnapshot(for: id.raw))
        let asset = try #require(context.existingObject(with: id.raw) as? FotoAsset)
        asset.pixelWidth = 640
        asset.dateModified = .distantFuture
        try context.save()
        let updated = try #require(controller.gallerySnapshot(for: id.raw))
        #expect(updated.id == id)
        #expect(updated.pixelWidth == 640)
        #expect(updated.dateModified == .distantFuture)
        context.delete(asset)
        #expect(controller.gallerySnapshot(for: id.raw) == nil)
        try context.save()
        context.reset()
        #expect(controller.gallerySnapshot(for: id.raw) == nil)
        #expect(original.id == id)
        #expect(original.uuid == updated.uuid)
        #expect(original.pixelWidth == 0)
        #expect(original.dateModified == .distantPast)
    }

    @Test func thrownOperationDoesNotLeakChanges() async throws {
        enum Failure: Error { case interrupted }
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let id = try insert(store.manager)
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
        let id = try insert(store.manager)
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
        let id = try insert(store.manager)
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
        let id = try insert(manager)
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
        let id = try insert(manager)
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
