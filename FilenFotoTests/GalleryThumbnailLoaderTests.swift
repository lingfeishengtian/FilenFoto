import CoreData
import Foundation
import Testing
import UIKit
@testable import FilenFoto

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct GalleryThumbnailLoaderTests {
    private func makeAsset(in store: CoreDataTestStore) throws -> FotoAsset {
        let context = store.manager.mainContext
        let asset = FotoAsset(context: context)
        asset.uuid = UUID()
        asset.pixelWidth = 350
        asset.pixelHeight = 350
        try context.obtainPermanentIDs(for: [asset])
        return asset
    }

    @Test func requestsShareAReadAndCancelIndependently() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let asset = try #require(GalleryAssetSnapshot(makeAsset(in: store)))
        let queue = OperationQueue()
        queue.isSuspended = true
        let loader = GalleryThumbnailLoader(queue: queue) { _ in
            #expect(!Thread.isMainThread)
            return UIImage()
        }

        let prefetch = loader.request(asset) { _ in Issue.record("Cancelled prefetch was delivered") }
        let visible = GalleryThumbnailBinding()
        await withCheckedContinuation { continuation in
            visible.update(asset, using: loader) { image in
                guard image != nil else { return }
                continuation.resume()
            }
            #expect(queue.operationCount == 1)
            prefetch?.cancel()
            queue.isSuspended = false
        }

        var replay: UIImage?
        let cachedRequest = loader.request(asset) { replay = $0 }
        #expect(replay != nil)
        #expect(cachedRequest == nil)
    }

    @Test func cancellingTheLastRequestCancelsQueuedWork() throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let asset = try #require(GalleryAssetSnapshot(makeAsset(in: store)))
        let queue = OperationQueue()
        queue.isSuspended = true
        defer { queue.isSuspended = false }
        let loader = GalleryThumbnailLoader(queue: queue) { _ in
            Issue.record("Cancelled queued thumbnail was decoded")
            return UIImage()
        }

        let request = loader.request(asset) { _ in Issue.record("Cancelled thumbnail was delivered") }
        let operation = try #require(queue.operations.first)
        request?.cancel()
        #expect(operation.isCancelled)
    }

    @Test func aMissingThumbnailCanBeRetried() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let asset = try #require(GalleryAssetSnapshot(makeAsset(in: store)))
        let file = store.directory.appending(path: "thumbnail")
        let loader = GalleryThumbnailLoader { _ in
            FileManager.default.fileExists(atPath: file.path) ? UIImage() : nil
        }
        let binding = GalleryThumbnailBinding()
        var initialRequest: GalleryThumbnailRequest?

        await withCheckedContinuation { continuation in
            binding.update(asset, using: loader) { #expect($0 == nil) }
            initialRequest = loader.request(asset) { image in
                #expect(image == nil)
                continuation.resume()
            }
        }
        withExtendedLifetime(initialRequest) {}
        try Data().write(to: file)

        await withCheckedContinuation { continuation in
            binding.update(asset, using: loader) { image in
                #expect(image != nil)
                continuation.resume()
            }
        }
        #expect(binding.key == GalleryThumbnailKey(asset))
    }

    @Test func unavailableRevisionClearsTheImageBeforeANewRead() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let asset = try makeAsset(in: store)
        asset.thumbnailRevision = UUID()
        let original = try #require(GalleryAssetSnapshot(asset))
        let queue = OperationQueue()
        let loader = GalleryThumbnailLoader(queue: queue) { _ in UIImage() }
        let binding = GalleryThumbnailBinding()

        await withCheckedContinuation { continuation in
            binding.update(original, using: loader) { image in
                if image != nil { continuation.resume() }
            }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.addBarrierBlock { continuation.resume() }
        }
        queue.isSuspended = true
        defer { queue.isSuspended = false }

        asset.sourceRevision = UUID()
        let unavailable = try #require(GalleryAssetSnapshot(asset))
        #expect(unavailable.thumbnailRevision == .unavailable)
        var cleared = false
        binding.update(unavailable, using: loader) { image in
            #expect(image == nil)
            cleared = true
        }
        #expect(cleared)
        #expect(queue.operations.allSatisfy { $0.isFinished || $0.isExecuting })

        asset.thumbnailSourceRevision = asset.sourceRevision
        asset.thumbnailRevision = UUID()
        let generated = try #require(GalleryAssetSnapshot(asset))
        await withCheckedContinuation { continuation in
            binding.update(generated, using: loader) { image in
                if image != nil { continuation.resume() }
            }
            #expect(queue.operations.filter { !$0.isFinished && !$0.isExecuting }.count == 1)
            queue.isSuspended = false
        }
        #expect(binding.key == GalleryThumbnailKey(generated))
    }

    @Test func reuseAndRevisionChangeRejectOlderResults() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let firstAsset = try makeAsset(in: store)
        let first = try #require(GalleryAssetSnapshot(firstAsset))
        let other = try #require(GalleryAssetSnapshot(makeAsset(in: store)))
        firstAsset.thumbnailRevision = UUID()
        let revised = try #require(GalleryAssetSnapshot(firstAsset))

        let queue = OperationQueue()
        queue.isSuspended = true
        let loader = GalleryThumbnailLoader(queue: queue) { _ in UIImage() }
        let binding = GalleryThumbnailBinding()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var completions = 0
            // Keep both old reads alive so their completions exercise the stale bindings.
            var olderRequests: [GalleryThumbnailRequest?] = []
            func didFinish() {
                completions += 1
                if completions == 3 {
                    olderRequests.removeAll()
                    continuation.resume()
                }
            }
            olderRequests.append(loader.request(first) { _ in didFinish() })
            olderRequests.append(loader.request(other) { _ in didFinish() })

            binding.update(other, using: loader) { image in
                #expect(image == nil)
            }
            binding.update(first, using: loader) { image in
                #expect(image == nil)
            }
            binding.update(revised, using: loader) { image in
                guard image != nil else { return }
                didFinish()
            }
            #expect(queue.operationCount == 3)
            queue.isSuspended = false
        }
        #expect(binding.key == GalleryThumbnailKey(revised))
    }
}
