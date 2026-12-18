import CoreData
import Foundation
import Testing
@testable import FilenFoto

@MainActor
struct FFResourceCacheManagerTests {
    private let store: CoreDataTestStore
    private let cache: FFResourceCacheManager
    private let folder: URL
    private let ids: [FFObjectID<RemoteResource>]

    init() throws {
        let store = try CoreDataTestStore()
        self.store = store
        folder = store.directory.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        cache = FFResourceCacheManager(manager: store.manager, directory: folder, capacity: 8)
        // Core Data can also deliver prepareForDeletion on the parent during save.
        let parentContext = store.manager.newChildContext().parent!
        let owner = cache
        parentContext.performAndWait { parentContext.userInfo["resourceCache"] = owner }
        let context = store.manager.mainContext
        context.userInfo["resourceCache"] = owner
        let parent = FotoAsset(context: context)
        parent.uuid = UUID()
        parent.dateCreated = .now
        parent.dateModified = .now
        let resources = (0..<4).map { _ in
            let resource = RemoteResource(context: context)
            resource.uuid = UUID()
            resource.parentAsset = parent
            return resource
        }
        try context.save()
        ids = resources.map { typedID($0) }
    }

    private func tearDown() {
        let parent = store.manager.newChildContext().parent!
        parent.performAndWait { parent.userInfo.removeObject(forKey: "resourceCache") }
        store.manager.mainContext.userInfo.removeObject(forKey: "resourceCache")
        do { try store.close() } catch { Issue.record(error) }
    }

    private func insert(_ index: Int, bytes: Int) async throws {
        let source = store.directory.appendingPathComponent("source-\(index)")
        try Data(repeating: UInt8(index + 1), count: bytes).write(to: source)
        try await cache.insert(remoteResourceId: ids[index], fileUrl: source)
    }

    private func check(_ expected: [Int: Int], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let context = store.manager.newChildContext()
        let rows = try context.performAndWait {
            try context.fetch(CachedResource.fetchRequest()).map {
                ($0.remoteResource?.objectID, $0.fileName, Int($0.fileSize))
            }
        }
        #expect(rows.count == expected.count, sourceLocation: sourceLocation)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(Set(files) == Set(rows.compactMap { $0.1?.uuidString }), sourceLocation: sourceLocation)
        for (index, size) in expected {
            let row = try #require(rows.first { $0.0 == ids[index].raw }, sourceLocation: sourceLocation)
            #expect(row.2 == size)
            let name = try #require(row.1)
            let bytes = try Data(contentsOf: folder.appendingPathComponent(name.uuidString))
            #expect(bytes == Data(repeating: UInt8(index + 1), count: size))
        }
        let total = await cache.currentSizeOfCache
        #expect(total == UInt64(expected.values.reduce(0, +)), sourceLocation: sourceLocation)
    }

    @Test(arguments: [4, 5, 7, 9])
    func capacity(_ incoming: Int) async throws {
        defer { tearDown() }
        try await insert(0, bytes: 2)
        try await insert(1, bytes: 2)
        try await insert(2, bytes: incoming)
        switch incoming {
        case 4: try await check([0: 2, 1: 2, 2: 4])
        case 5: try await check([1: 2, 2: 5])
        case 7: try await check([2: 7])
        default: try await check([0: 2, 1: 2])
        }
    }

    @Test func recentReadProtectsEntry() async throws {
        defer { tearDown() }
        try await insert(0, bytes: 4)
        try await insert(1, bytes: 4)
        let hit = await cache.cacheOut(from: ids[0], to: store.directory.appendingPathComponent("read"))
        #expect(hit)
        try await insert(2, bytes: 1)
        try await check([0: 4, 2: 1])
    }

    @Test func concurrentInsert() async throws {
        defer { tearDown() }
        let file = store.directory.appendingPathComponent("same")
        try Data([1, 1]).write(to: file)
        let id = ids[0]
        async let a: Void = cache.insert(remoteResourceId: id, fileUrl: file)
        async let b: Void = cache.insert(remoteResourceId: id, fileUrl: file)
        _ = try await (a, b)
        try await check([0: 2])
    }

    @Test func readDuringEviction() async throws {
        defer { tearDown() }
        try await insert(0, bytes: 8)
        let out = store.directory.appendingPathComponent("out")
        async let read = cache.cacheOut(from: ids[0], to: out)
        try await insert(1, bytes: 8)
        if await read {
            #expect(try Data(contentsOf: out) == Data(repeating: 1, count: 8))
        } else {
            #expect(!FileManager.default.fileExists(atPath: out.path))
        }
        try await check([1: 8])
    }

    @Test(arguments: [true, false])
    func copyFailure(missingSource: Bool) async throws {
        defer { tearDown() }
        try await insert(0, bytes: 4)
        let out = store.directory.appendingPathComponent("out")
        if missingSource {
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            try FileManager.default.removeItem(at: #require(files.first))
        } else {
            try Data([42]).write(to: out)
        }
        let hit = await cache.cacheOut(from: ids[0], to: out)
        #expect(!hit)
        if !missingSource { #expect(try Data(contentsOf: out) == Data([42])) }
        try await check(missingSource ? [:] : [0: 4])
    }

    @Test func restart() async throws {
        defer { tearDown() }
        try await insert(0, bytes: 5)
        let parent = store.manager.newChildContext().parent!
        parent.performAndWait {}
        let reopened = FFResourceCacheManager(manager: store.manager, directory: folder, capacity: 8)
        let size = await reopened.currentSizeOfCache
        #expect(size == 5)
        try await check([0: 5])
    }
}
