import CoreData
import Foundation
import os.log

actor FFResourceCacheManager {
    static let shared = FFResourceCacheManager()

    let photoCacheMaximumSize: UInt64
    let persistedPhotoCacheFolder: URL
    private let manager: FFCoreDataManager
    private let logger = Logger(subsystem: "com.hunterhan.FilenFoto", category: "AssetManager")
    private(set) var currentSizeOfCache: UInt64

    init(manager: FFCoreDataManager = .shared, directory: URL = FileManager.photoCacheDirectory,
         capacity: UInt64 = 200 * 1024 * 1024) {
        self.manager = manager
        persistedPhotoCacheFolder = directory
        photoCacheMaximumSize = capacity
        currentSizeOfCache = Self.storedSize(manager)
    }

    private static func storedSize(_ manager: FFCoreDataManager) -> UInt64 {
        let context = manager.newStoreContext()
        return context.performAndWait {
            let request = CachedResource.fetchRequest()
            request.fetchBatchSize = 256
            return (try? context.fetch(request).reduce(UInt64(0)) {
                $0 + UInt64(clamping: $1.fileSize)
            }) ?? 0
        }
    }

    // No suspension between lookup, file I/O, metadata commit and accounting.
    // Each transaction sees the last committed store state, including other contexts' saves.
    func insert(remoteResourceId: FFObjectID<RemoteResource>, fileUrl: URL) throws {
        guard let size = FileManager.default.sizeOfFile(at: fileUrl), size > 0 else {
            throw FilenFotoError.invalidFile
        }
        let bytes = UInt64(size)
        guard bytes <= photoCacheMaximumSize else { return }

        let context = manager.newStoreContext()
        let directory = persistedPhotoCacheFolder
        let capacity = photoCacheMaximumSize
        var total = currentSizeOfCache
        let removed = try context.performAndWait { () throws -> [URL] in
            context.userInfo["cacheTransaction"] = true
            guard let resource = try context.existingObject(with: remoteResourceId.raw) as? RemoteResource else {
                throw FilenFotoError.coreDataContext
            }
            var victims: [URL] = []
            func evict(_ entry: CachedResource) {
                if let name = entry.fileName {
                    victims.append(directory.appendingPathComponent(name.uuidString))
                }
                total -= min(total, UInt64(clamping: entry.fileSize))
                context.delete(entry)
            }

            if let entry = resource.cachedResource {
                if let name = entry.fileName,
                   FileManager.default.sizeOfFile(at: directory.appendingPathComponent(name.uuidString)) == entry.fileSize {
                    entry.lastAccessDate = .now
                    try context.save()
                    return []
                }
                evict(entry)
            }
            if total > capacity - bytes {
                let request = CachedResource.fetchRequest()
                request.sortDescriptors = [NSSortDescriptor(keyPath: \CachedResource.lastAccessDate, ascending: true)]
                for entry in try context.fetch(request) {
                    guard total > capacity - bytes else { break }
                    evict(entry)
                }
            }

            let name = UUID()
            let destination = directory.appendingPathComponent(name.uuidString)
            let entry = CachedResource(context: context)
            entry.fileName = name
            entry.fileSize = size
            entry.lastAccessDate = .now
            entry.remoteResource = resource
            do {
                try FileManager.default.copyItem(at: fileUrl, to: destination)
                try context.save()
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
            total += bytes
            return victims
        }
        currentSizeOfCache = total
        for url in removed { removeFile(url) }
    }

    func cacheOut(from remoteResourceId: FFObjectID<RemoteResource>, to destinationURL: URL) -> Bool {
        let context = manager.newStoreContext()
        let directory = persistedPhotoCacheFolder
        do {
            let result = try context.performAndWait { () throws -> (hit: Bool, removed: UInt64, stale: URL?) in
                context.userInfo["cacheTransaction"] = true
                guard let resource = try context.existingObject(with: remoteResourceId.raw) as? RemoteResource,
                      let entry = resource.cachedResource, let name = entry.fileName else {
                    return (false, 0, nil)
                }
                let source = directory.appendingPathComponent(name.uuidString)
                guard FileManager.default.sizeOfFile(at: source) == entry.fileSize else {
                    let bytes = UInt64(clamping: entry.fileSize)
                    context.delete(entry)
                    try context.save()
                    return (false, bytes, source)
                }
                // A destination conflict is a miss for this caller only.
                try FileManager.default.copyItem(at: source, to: destinationURL)
                entry.lastAccessDate = .now
                do {
                    try context.save()
                } catch {
                    try? FileManager.default.removeItem(at: destinationURL)
                    throw error
                }
                return (true, 0, nil)
            }
            currentSizeOfCache -= min(currentSizeOfCache, result.removed)
            if let stale = result.stale { removeFile(stale) }
            return result.hit
        } catch {
            logger.warning("Cache read failed: \(error)")
            return false
        }
    }

    private func removeFile(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            return
        } catch {
            logger.error("Failed to remove cache file: \(error)")
        }
    }

    func handleCascade(_ name: UUID) {
        removeFile(persistedPhotoCacheFolder.appendingPathComponent(name.uuidString))
        currentSizeOfCache = Self.storedSize(manager)
    }
}
