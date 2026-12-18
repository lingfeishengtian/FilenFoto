import CoreData
import Foundation
import Photos
import Testing
import os

@testable import FilenFoto

enum RecoveryInterruption: Error, Equatable {
    case create, upload(Int), delete
}

private actor OfflineFilen: SyncRemote {
    nonisolated let root = UUID()
    private(set) var directories: [Directory] = []
    private(set) var files: [RemoteFile] = []
    private(set) var uploads = 0
    private(set) var deletes = 0
    private var contents: [String: Data] = [:]
    private var interruption: RecoveryInterruption?
    private var onUpload: (@Sendable () -> Void)?

    func interrupt(_ point: RecoveryInterruption) { interruption = point }
    func editDuringUpload(_ edit: @escaping @Sendable () -> Void) { onUpload = edit }

    private func didCommit(_ point: RecoveryInterruption) throws {
        if interruption == point {
            interruption = nil
            throw point
        }
    }

    func listDir(dirUuid: String) -> ListDir {
        ListDir(directories: directories.filter { $0.parentUuid == dirUuid }, files: files.filter { $0.parent == dirUuid })
    }

    func createDirInDir(parentUuid: String, name: String) throws -> Directory {
        let directory = Directory(uuid: UUID().uuidString, name: name, parentUuid: parentUuid,
                                  favorited: false, color: nil, createdAt: nil)
        directories.append(directory)
        try didCommit(.create)
        return directory
    }

    @discardableResult
    func addFile(parent: String, name: String, data: Data) -> RemoteFile {
        let file = RemoteFile(uuid: UUID().uuidString, name: name, mime: "", lastModified: 0, created: 0,
                              parent: parent, size: UInt64(data.count), favorited: false, region: "", bucket: "", chunks: 1)
        files.append(file)
        contents[file.uuid] = data
        return file
    }

    func uploadFileFromPath(dirUuid: String, filePath: String, fileName: String) throws -> RemoteFile {
        let file = addFile(parent: dirUuid, name: fileName, data: try Data(contentsOf: URL(fileURLWithPath: filePath)))
        uploads += 1
        onUpload?()
        onUpload = nil
        try didCommit(.upload(uploads))
        return file
    }

    func downloadFileToPath(fileUuid: String, path: String) throws {
        guard let data = contents[fileUuid] else { throw FilenFotoError.invalidFile }
        try data.write(to: URL(fileURLWithPath: path))
    }

    func deleteFile(fileUuid: String) throws {
        guard contents.removeValue(forKey: fileUuid) != nil else { throw FilenFotoError.invalidFile }
        files.removeAll { $0.uuid == fileUuid }
        deletes += 1
        try didCommit(.delete)
    }
}

@MainActor
@Suite(.serialized)
struct FFSyncRecoveryTests {
    private func source(_ version: Int, count: Int = 1, current: @escaping () -> Bool = { true }) -> PhotoSource {
        let metadata = PhotoMetadata(localIdentifier: "photo", created: Date(timeIntervalSince1970: 100),
                                     modified: Date(timeIntervalSince1970: TimeInterval(100 + version)),
                                     mediaType: .image, subtypes: [], width: version * 100, height: version * 50,
                                     hasLocation: version == 1, longitude: version == 1 ? 10 : 0, latitude: version == 1 ? 20 : 0, altitude: 0)
        let resources = (0..<count).map { index in
            PhotoSource.Resource(type: .photo, name: "image.heic") { url in
                try Data("v\(version) item \(index)".utf8).write(to: url)
            }
        }
        return PhotoSource(metadata: metadata, resources: resources, isCurrent: current)
    }

    private func run(_ source: PhotoSource, _ store: CoreDataTestStore, _ remote: OfflineFilen) async throws {
        // Each pass opens a new coordinator on the same SQLite store and loses
        // all in-memory state and local exports from the previous attempt.
        let manager = FFCoreDataManager(storeURL: store.directory.appending(path: "Test.sqlite"))
        let session = PhotoContext()
        session.rootPhotoDirectory = remote.root
        let sync = FFResourceManager(manager: manager, session: session, remote: remote)
        let id = try manager.insert(localIdentifier: "photo") { source.metadata.apply(to: $0) }
        let folder = store.directory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await sync.synchronize(id, from: source, in: folder)
    }

    private func snapshot(_ store: CoreDataTestStore) throws -> (UUID, Int, Int) {
        let context = store.manager.mainContext
        context.reset()
        let asset = try #require(try context.fetch(FotoAsset.fetchRequest()).first)
        let uuid = try #require(asset.uuid)
        let rows = asset.remoteResourcesArray
        return (uuid, rows.filter { $0.filenUuid != nil }.count, rows.filter(\.isMarkedForDeletion).count)
    }

    @Test(arguments: [RecoveryInterruption.create, .upload(2)])
    func lostReplyAndMissingWorkingFolder(_ point: RecoveryInterruption) async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let remote = OfflineFilen()
        await remote.interrupt(point)
        let photo = source(1, count: 3)
        do {
            try await run(photo, store, remote)
            Issue.record("Expected interruption")
        } catch let error as RecoveryInterruption { #expect(error == point) }

        let (uuid, uploaded, _) = try snapshot(store)
        #expect(uploaded == (point == .create ? 0 : 1))
        #expect(await remote.directories.map(\.name) == [uuid.uuidString])
        try await run(photo, store, remote)
        try await run(photo, store, remote)
        #expect(await remote.directories.count == 1)
        #expect(await remote.uploads == 3)
        #expect(await remote.deletes == 0)
        #expect(try snapshot(store).1 == 3)
    }

    @Test func editedPhotoAndLostDeleteReply() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let remote = OfflineFilen()
        try await run(source(1), store, remote)
        let original = try snapshot(store).0
        let originalFile = try #require(await remote.files.first)
        let unrelated = await remote.addFile(parent: originalFile.parent, name: "keep", data: Data([1]))
        await remote.interrupt(.upload(2))
        do {
            try await run(source(2), store, remote)
            Issue.record("Expected interruption")
        } catch RecoveryInterruption.upload(2) {}
        #expect(await remote.files.contains(originalFile))
        #expect(await remote.deletes == 0)
        #expect(try snapshot(store).2 == 1)
        await remote.interrupt(.delete)
        do {
            try await run(source(2), store, remote)
            Issue.record("Expected interruption")
        } catch RecoveryInterruption.delete {}
        #expect(try snapshot(store).1 == 2)
        try await run(source(2), store, remote)
        #expect(await remote.files.contains(unrelated))
        #expect(await remote.uploads == 2)
        #expect(await remote.deletes == 1)
        let (uuid, uploaded, deleting) = try snapshot(store)
        #expect(uuid == original)
        #expect(uploaded == 1)
        #expect(deleting == 0)
        let asset = try #require(try store.manager.mainContext.fetch(FotoAsset.fetchRequest()).first)
        #expect(asset.dateModified == source(2).metadata.modified)
        #expect(asset.pixelWidth == 200 && asset.pixelHeight == 100)
        #expect(asset.latitude == 0 && asset.longitude == 0)
    }

    @Test func editDuringUploadDefersCleanup() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let remote = OfflineFilen()
        try await run(source(1), store, remote)
        let current = OSAllocatedUnfairLock(initialState: true)
        await remote.editDuringUpload { current.withLock { $0 = false } }
        do {
            try await run(source(2, current: { current.withLock { $0 } }), store, remote)
            Issue.record("Expected a stale revision")
        } catch SyncError.sourceChanged {}
        #expect(await remote.deletes == 0)
        #expect(try snapshot(store).1 == 2)
        try await run(source(3), store, remote)
        #expect(await remote.deletes == 2)
        #expect(await remote.files.count == 1)
        #expect(try snapshot(store).2 == 0)
    }

    @Test func legacyRandomNamesRetainTheirExistingIDs() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let remote = OfflineFilen()
        let folder = try await remote.createDirInDir(parentUuid: remote.root.uuidString, name: UUID().uuidString)
        let file = await remote.addFile(parent: folder.uuid, name: UUID().uuidString, data: Data("v1 item 0".utf8))
        let context = store.manager.mainContext
        let asset = FotoAsset(context: context)
        let photo = source(1)
        photo.metadata.apply(to: asset)
        let uuid = try #require(asset.uuid)
        asset.filenResourceFolderUuid = UUID(uuidString: folder.uuid)
        let resource = RemoteResource(context: context)
        resource.parentAsset = asset
        resource.uuid = UUID()
        resource.filenUuid = UUID(uuidString: file.uuid)
        resource.assetResourceType = .photo
        resource.originalFilename = "image.heic"
        try context.save()

        try await run(photo, store, remote)
        #expect(try snapshot(store).0 == uuid)
        #expect(await remote.uploads == 0)
        #expect(await remote.deletes == 0)
        try await run(source(2), store, remote)
        #expect(await remote.directories.count == 1)
        #expect(await remote.uploads == 1)
        #expect(await remote.deletes == 1)
        #expect(try snapshot(store).0 == uuid)
    }

    @Test func wrongBytesUnderPendingNameCannotAuthorizeDeletion() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let remote = OfflineFilen()
        await remote.interrupt(.create)
        do {
            try await run(source(1), store, remote)
            Issue.record("Expected interruption")
        } catch RecoveryInterruption.create {}
        let context = store.manager.mainContext
        let asset = try #require(try context.fetch(FotoAsset.fetchRequest()).first)
        let pendingName = try #require(asset.remoteResourcesArray.first?.uuid?.uuidString)
        let parent = try #require(await remote.directories.first?.uuid)
        let collision = await remote.addFile(parent: parent, name: pendingName, data: Data("v0 item 0".utf8))
        do {
            try await run(source(2), store, remote)
            Issue.record("Expected an ambiguous match")
        } catch SyncError.ambiguousRemote {}
        #expect(await remote.files.contains(collision))
        #expect(await remote.deletes == 0)
        #expect(try snapshot(store).2 == 1)
    }
}
