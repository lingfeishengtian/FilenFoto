import Foundation
import UIKit

struct GalleryThumbnailKey: Hashable {
    let id: PhotoIdentifier
    let revision: GalleryThumbnailRevision
    let pixelWidth: Int64
    let pixelHeight: Int64

    init(_ asset: GalleryAssetSnapshot) {
        id = asset.id
        revision = asset.thumbnailRevision
        pixelWidth = asset.pixelWidth
        pixelHeight = asset.pixelHeight
    }
}

@MainActor
final class GalleryThumbnailRequest {
    private var onCancel: (@MainActor () -> Void)?
    private var completion: ((UIImage?) -> Void)?

    init(onCancel: @escaping @MainActor () -> Void, completion: @escaping (UIImage?) -> Void) {
        self.onCancel = onCancel
        self.completion = completion
    }

    func cancel() {
        completion = nil
        onCancel?()
        onCancel = nil
    }

    func finish(with image: UIImage?) {
        let callback = completion
        completion = nil
        onCancel = nil
        callback?(image)
    }

    deinit {
        if let onCancel {
            Task { @MainActor in onCancel() }
        }
    }
}

@MainActor
final class GalleryThumbnailLoader {
    private struct Read {
        let id: UUID
        let operation: BlockOperation
        var subscribers: [UUID: (UIImage?) -> Void] = [:]
    }

    private let queue: OperationQueue
    private let decode: @Sendable (GalleryAssetSnapshot) -> UIImage?
    private let cache = NSCache<CacheKey, UIImage>()
    private var reads: [GalleryThumbnailKey: Read] = [:]

    init(queue: OperationQueue = GalleryThumbnailLoader.makeQueue(), decode: @escaping @Sendable (GalleryAssetSnapshot) -> UIImage?) {
        self.queue = queue
        self.decode = decode
        cache.totalCostLimit = 24 * 1024 * 1024
        cache.countLimit = 256
    }

    nonisolated private static func makeQueue() -> OperationQueue {
        let queue = OperationQueue()
        queue.name = "com.hunterhan.FilenFoto.gallery-thumbnails"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }

    @discardableResult
    func request(_ asset: GalleryAssetSnapshot, completion: @escaping (UIImage?) -> Void) -> GalleryThumbnailRequest? {
        guard asset.thumbnailRevision != .unavailable else {
            completion(nil)
            return nil
        }

        let key = GalleryThumbnailKey(asset)
        if let cached = cache.object(forKey: CacheKey(key)) {
            completion(cached)
            return nil
        }

        let subscriber = UUID()
        let request = GalleryThumbnailRequest(
            onCancel: { [weak self] in self?.cancel(subscriber, for: key) },
            completion: completion
        )
        let deliver: (UIImage?) -> Void = { [weak request] in request?.finish(with: $0) }

        if reads[key] != nil {
            reads[key]?.subscribers[subscriber] = deliver
            return request
        }

        let id = UUID()
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation, decode] in
            guard let operation, !operation.isCancelled else { return }
            let image = decode(asset)
            guard !operation.isCancelled else { return }
            Task { @MainActor [weak self] in
                self?.finish(key, id: id, image: image)
            }
        }
        reads[key] = Read(id: id, operation: operation, subscribers: [subscriber: deliver])
        queue.addOperation(operation)
        return request
    }

    private func finish(_ key: GalleryThumbnailKey, id: UUID, image: UIImage?) {
        guard reads[key]?.id == id, let read = reads.removeValue(forKey: key) else { return }
        if let image {
            let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 1
            cache.setObject(image, forKey: CacheKey(key), cost: cost)
        }
        for deliver in read.subscribers.values { deliver(image) }
    }

    private func cancel(_ subscriber: UUID, for key: GalleryThumbnailKey) {
        reads[key]?.subscribers.removeValue(forKey: subscriber)
        if reads[key]?.subscribers.isEmpty == true {
            reads.removeValue(forKey: key)?.operation.cancel()
        }
    }

    private final class CacheKey: NSObject {
        let value: GalleryThumbnailKey

        init(_ value: GalleryThumbnailKey) { self.value = value }

        override var hash: Int { value.hashValue }

        override func isEqual(_ object: Any?) -> Bool {
            (object as? CacheKey)?.value == value
        }
    }
}

/// Owns a single consumer's request and clears its previous image when the asset changes.
@MainActor
final class GalleryThumbnailBinding {
    private(set) var key: GalleryThumbnailKey?
    private var request: GalleryThumbnailRequest?
    private var hasImage = false

    func update(_ asset: GalleryAssetSnapshot?, using loader: GalleryThumbnailLoader, display: @escaping (UIImage?) -> Void) {
        let nextKey = asset.map(GalleryThumbnailKey.init)
        if key != nextKey {
            cancel()
            key = nextKey
            display(nil)
        }
        guard let asset, request == nil, !hasImage else { return }
        request = loader.request(asset) { [weak self] image in
            guard let self, self.key == nextKey else { return }
            self.request = nil
            if let image {
                self.hasImage = true
                display(image)
            }
        }
    }

    func cancel() {
        request?.cancel()
        request = nil
        hasImage = false
        key = nil
    }
}
