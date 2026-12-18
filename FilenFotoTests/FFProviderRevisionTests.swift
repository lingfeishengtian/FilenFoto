import CoreData
import Foundation
import Photos
import Testing
import UIKit
@testable import FilenFoto

@MainActor
struct FFProviderRevisionTests {
    private func source(_ number: Int = 1, hasLocation: Bool = true, isCurrent: @escaping () -> Bool = { true }) -> PhotoSource {
        PhotoSource(
            metadata: PhotoMetadata(
                localIdentifier: "photo", created: Date(timeIntervalSince1970: 1),
                modified: Date(timeIntervalSince1970: TimeInterval(number)),
                mediaType: .image, subtypes: [], width: 350, height: 350,
                hasLocation: hasLocation, longitude: 0, latitude: 0, altitude: 0
            ),
            resources: [], isCurrent: isCurrent
        )
    }

    private func insert(_ source: PhotoSource, manager: FFCoreDataManager) throws -> (FFObjectID<FotoAsset>, UUID) {
        let id = try manager.insert(localIdentifier: source.metadata.localIdentifier) { source.metadata.apply(to: $0) }
        return (id, try #require(try manager.assetCheckpoint(id) { asset, _ in asset.sourceRevision }))
    }

    private func update(_ source: PhotoSource, id: FFObjectID<FotoAsset>, manager: FFCoreDataManager) throws -> UUID {
        try #require(manager.assetCheckpoint(id) { asset, _ in
            source.metadata.apply(to: asset)
            return asset.sourceRevision
        })
    }

    private func status(_ provider: AvailableProvider, id: FFObjectID<FotoAsset>,
                        manager: FFCoreDataManager) throws -> (ProviderState, Int16, UUID?, String?) {
        try #require(manager.assetCheckpoint(id) { asset, _ in
            (asset.providerStatuses as? Set<ProviderStatus>)?.first(where: { $0.provider == provider })
                .map { ($0.state, $0.version, $0.sourceRevision, $0.failureMessage) }
        })
    }

    private func snapshot(_ id: FFObjectID<FotoAsset>, manager: FFCoreDataManager) throws -> GalleryAssetSnapshot {
        let context = manager.mainContext
        context.reset()
        let asset = try #require(try context.existingObject(with: id.raw) as? FotoAsset)
        return try #require(GalleryAssetSnapshot(asset))
    }

    private func thumbnail(_ provider: ThumbnailProvider, asset: UUID, byte: UInt8) throws -> PreparedThumbnail {
        let revision = UUID()
        let url = provider.destinationUrl(for: asset, revision: revision)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: byte, count: 350 * 350 * 3 / 2).write(to: url)
        return PreparedThumbnail(revision: revision, url: url)
    }

    @Test func unchangedProvidersSkipAndLocationRemovalInvalidates() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let manager = store.manager
        let initial = source()
        let (id, revision) = try insert(initial, manager: manager)
        let provider = ThumbnailProvider(manager: manager, directory: store.directory)
        let first = try thumbnail(provider, asset: snapshot(id, manager: manager).uuid, byte: 128)
        try await runProvider(.thumbnailProvider, version: 2, id: id, source: initial, revision: revision, manager: manager) {
            #expect($0 == .generate)
            return .thumbnail(first)
        }
        try await runProvider(.placemarkProvider, version: 1, id: id, source: initial, revision: revision, manager: manager) {
            #expect($0 == .generate)
            return .placemark(PlacemarkFields(name: "Null Island", fullAddress: nil, regionRaw: nil, cityName: nil, cityWithContext: nil))
        }
        let ready = try snapshot(id, manager: manager)
        #expect(ready.thumbnailRevision == .generated(first.revision))
        #expect(provider.thumbnail(for: ready) != nil)
        #expect(try manager.assetCheckpoint(id) { asset, _ in asset.placemark?.name } == "Null Island")
        #expect(try update(initial, id: id, manager: manager) == revision)
        for provider in AvailableProvider.allCases {
            let version: Int16 = provider == .thumbnailProvider ? 2 : 1
            try await runProvider(provider, version: version, id: id, source: initial, revision: revision, manager: manager) { _ in
                Issue.record("Unchanged provider ran")
                return .unchanged
            }
        }

        // Removing a real (0, 0) location changes the revision even if Photos keeps the timestamp.
        let edited = source(hasLocation: false)
        let editedRevision = try update(edited, id: id, manager: manager)
        #expect(editedRevision != revision)
        let pending = try snapshot(id, manager: manager)
        #expect(pending.thumbnailRevision == .unavailable)
        #expect(provider.thumbnail(for: pending) == nil)
        #expect(try manager.assetCheckpoint(id) { asset, _ in asset.placemark?.name } == nil)

        let second = try thumbnail(provider, asset: ready.uuid, byte: 200)
        try await runProvider(.thumbnailProvider, version: 2, id: id, source: edited, revision: editedRevision, manager: manager) {
            #expect($0 == .generate)
            return .thumbnail(second)
        }
        try await runProvider(.placemarkProvider, version: 1, id: id, source: edited, revision: editedRevision, manager: manager) { _ in
            .placemark(nil)
        }
        #expect(try snapshot(id, manager: manager).thumbnailRevision == .generated(second.revision))
        #expect(!FileManager.default.fileExists(atPath: first.url.path()))
        #expect(FileManager.default.fileExists(atPath: second.url.path()))
        #expect(try status(.thumbnailProvider, id: id, manager: manager).2 == editedRevision)
        #expect(try status(.placemarkProvider, id: id, manager: manager).2 == editedRevision)
    }

    @Test func failedProviderRetriesAndExistingSuccessMigratesByImplementationVersion() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let manager = store.manager
        let source = source()
        let (id, revision) = try insert(source, manager: manager)
        try await runProvider(.thumbnailProvider, version: 1, id: id, source: source, revision: revision, manager: manager) { _ in
            throw FilenFotoError.invalidImage
        }
        let failed = try status(.thumbnailProvider, id: id, manager: manager)
        #expect(failed.0 == .failed)
        #expect(failed.1 == 0)
        #expect(failed.2 == revision)
        #expect(failed.3 != nil)
        #expect(try snapshot(id, manager: manager).thumbnailRevision == .unavailable)
        try await runProvider(.thumbnailProvider, version: 1, id: id, source: source, revision: revision, manager: manager) {
            #expect($0 == .generate)
            return .unchanged
        }

        var migrations: [ProviderOperation] = []
        try await runProvider(.thumbnailProvider, version: 3, id: id, source: source, revision: revision, manager: manager) {
            migrations.append($0)
            return .unchanged
        }
        #expect(migrations == [.migrate(from: 1), .migrate(from: 2)])
        let success = try status(.thumbnailProvider, id: id, manager: manager)
        #expect(success.0 == .succeded)
        #expect(success.1 == 3)
        #expect(success.2 == revision)
        #expect(success.3 == nil)
    }

    @Test func stalePreparationCannotReplaceCurrentThumbnailOrPlacemark() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let manager = store.manager
        let initial = source()
        let edited = source(2)
        let (id, revision) = try insert(initial, manager: manager)
        let provider = ThumbnailProvider(manager: manager, directory: store.directory)
        let uuid = try snapshot(id, manager: manager).uuid
        let stale = try thumbnail(provider, asset: uuid, byte: 128)
        let newest = try thumbnail(provider, asset: uuid, byte: 200)
        try await runProvider(.thumbnailProvider, version: 2, id: id, source: initial, revision: revision, manager: manager) { _ in
            let next = try update(edited, id: id, manager: manager)
            try await runProvider(.thumbnailProvider, version: 2, id: id, source: edited, revision: next, manager: manager) { _ in
                .thumbnail(newest)
            }
            return .thumbnail(stale)
        }
        #expect(try snapshot(id, manager: manager).thumbnailRevision == .generated(newest.revision))
        #expect(!FileManager.default.fileExists(atPath: stale.url.path()))
        #expect(FileManager.default.fileExists(atPath: newest.url.path()))

        var stillCurrent = true
        let liveSource = source(2, isCurrent: { stillCurrent })
        let editedRevision = try update(liveSource, id: id, manager: manager)
        do {
            try await runProvider(.placemarkProvider, version: 1, id: id, source: liveSource, revision: editedRevision,
                                  manager: manager) { _ in
                stillCurrent = false
                return .placemark(PlacemarkFields(name: "Stale", fullAddress: nil, regionRaw: nil, cityName: nil, cityWithContext: nil))
            }
            Issue.record("Expected provider completion to detect a Photos edit")
        } catch SyncError.sourceChanged {}
        #expect(try manager.assetCheckpoint(id) { asset, _ in asset.placemark?.name } == nil)
        #expect(try manager.assetCheckpoint(id) { asset, _ in asset.providerStatuses?.count } == 1)
    }

    @Test func thumbnailUsesTheSameEditedResourceAsTheDetailImage() async throws {
        let store = try CoreDataTestStore()
        defer { try? store.close() }
        let manager = store.manager
        let source = source()
        let (id, revision) = try insert(source, manager: manager)
        let originalID = UUID()
        let editedID = UUID()
        try manager.assetCheckpoint(id) { asset, context in
            for (uuid, type) in [(originalID, PHAssetResourceType.photo), (editedID, .fullSizePhoto)] {
                let resource = RemoteResource(context: context)
                resource.uuid = uuid
                resource.assetResourceType = type
                resource.parentAsset = asset
            }
        }
        let workingAsset = WorkingSetFotoAsset(asset: id, manager: manager, directory: store.directory, io: WorkingSetIO(
            cacheOut: { _, _ in false },
            insert: { _, _ in },
            download: { _, _, _ in Issue.record("Expected a local image resource") },
            cancel: { _ in }
        ))
        let preview = ThumbnailProvider(manager: manager, directory: store.directory.appending(path: "thumbnails"))
        let directory = workingAsset.workingSetRootFolder
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The original cannot decode. A successful render therefore used the edited image.
        let original = directory.appending(path: originalID.uuidString)
        let edited = directory.appending(path: editedID.uuidString)
        try Data([1]).write(to: original)
        let size = CGSize(width: 350, height: 350)
        let png = UIGraphicsImageRenderer(size: size).pngData { render in
            UIColor.blue.setFill()
            render.fill(CGRect(origin: .zero, size: size))
        }
        try png.write(to: edited)

        #expect(try await workingAsset.imageResource() == edited)
        try await runProvider(.thumbnailProvider, version: preview.version, id: id, source: source, revision: revision,
                              manager: manager) { operation in
            try await preview.prepare(operation, for: workingAsset, metadata: source.metadata)
        }
        #expect(try preview.thumbnail(for: snapshot(id, manager: manager)) != nil)
        try manager.assetCheckpoint(id) { asset, _ in
            asset.remoteResourcesArray.first { $0.uuid == editedID }?.isMarkedForDeletion = true
        }
        #expect(try await workingAsset.imageResource() == original)
    }

    @Test func legacySQLiteRowsAndThumbnailSurviveMigrationAndRefreshOnce() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let url = directory.appending(path: "Legacy.sqlite")
        let bundle = Bundle(for: FotoAsset.self)
        let modelDirectory = try #require(bundle.url(forResource: "FilenFotoModel", withExtension: "momd"))
        let legacyModelURL = modelDirectory.appending(path: "FilenFotoModel.mom")
        let metadata = source(hasLocation: false).metadata
        let uuid = UUID()
        let filenUUID = UUID()
        let remoteUUID = UUID()

        try autoreleasepool {
            let legacyModel = try #require(NSManagedObjectModel(contentsOf: legacyModelURL))
            let legacyHashes = legacyModel.entityVersionHashesByName
            // Use the v1 schema without registering today's managed object classes twice.
            for entity in legacyModel.entities {
                entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
            }
            #expect(legacyModel.entityVersionHashesByName == legacyHashes)
            let coordinator = NSPersistentStoreCoordinator(managedObjectModel: legacyModel)
            let legacyStore = try coordinator.addPersistentStore(type: .sqlite, at: url)
            let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
            context.persistentStoreCoordinator = coordinator
            let legacy = NSEntityDescription.insertNewObject(forEntityName: "FotoAsset", into: context)
            legacy.setValuesForKeys([
                "uuid": uuid, "localUuid": metadata.localIdentifier, "dateCreated": metadata.created,
                "dateModified": metadata.modified, "pixelWidth": Int64(metadata.width), "pixelHeight": Int64(metadata.height),
                "mediaTypeRaw": PHAssetMediaType.image.rawValue, "filenResourceFolderUuid": filenUUID
            ])
            let remote = NSEntityDescription.insertNewObject(forEntityName: "RemoteResource", into: context)
            remote.setValuesForKeys(["uuid": remoteUUID, "parentAsset": legacy])
            let status = NSEntityDescription.insertNewObject(forEntityName: "ProviderStatus", into: context)
            status.setValuesForKeys([
                "parentAsset": legacy, "providerIDRaw": AvailableProvider.thumbnailProvider.rawValue,
                "stateRaw": ProviderState.succeded.rawValue, "version": 2
            ])
            let placemark = NSEntityDescription.insertNewObject(forEntityName: "FotoPlacemark", into: context)
            placemark.setValuesForKeys(["parentAsset": legacy, "name": "Saved location"])
            try context.save()
            context.reset()
            try coordinator.remove(legacyStore)
        }

        let manager = FFCoreDataManager(storeURL: url)
        let provider = ThumbnailProvider(manager: manager, directory: directory)
        let legacyThumbnail = provider.destinationUrl(for: uuid)
        try files.createDirectory(at: legacyThumbnail.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 128, count: 350 * 350 * 3 / 2).write(to: legacyThumbnail)
        let context = manager.mainContext
        let asset = try #require(try context.fetch(FotoAsset.fetchRequest()).first)
        let id = typedID(asset)
        #expect(asset.uuid == uuid)
        #expect(asset.filenResourceFolderUuid == filenUUID)
        #expect(asset.remoteResourcesArray.first?.uuid == remoteUUID)
        #expect(asset.sourceRevision == nil)
        #expect(asset.placemark?.name == "Saved location")
        #expect(try status(.thumbnailProvider, id: id, manager: manager).1 == 2)

        let migrated = try snapshot(id, manager: manager)
        #expect(migrated.thumbnailRevision == .legacy)
        #expect(provider.thumbnail(for: migrated) != nil)
        let current = source(hasLocation: false)
        let revision = try update(current, id: id, manager: manager)
        #expect(try manager.assetCheckpoint(id) { asset, _ in asset.placemark?.name } == nil)
        let newThumbnail = try thumbnail(provider, asset: uuid, byte: 200)
        var operations: [ProviderOperation] = []
        for _ in 0..<2 {
            try await runProvider(.thumbnailProvider, version: 2, id: id, source: current, revision: revision, manager: manager) {
                operations.append($0)
                return .thumbnail(newThumbnail)
            }
        }
        #expect(operations == [.generate])
        #expect(try snapshot(id, manager: manager).thumbnailRevision == .generated(newThumbnail.revision))
        #expect(!files.fileExists(atPath: legacyThumbnail.path()))
    }
}
