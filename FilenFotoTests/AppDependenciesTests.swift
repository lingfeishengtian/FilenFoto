import CoreData
import Foundation
import Testing
@testable import FilenFoto

@MainActor
struct AppDependenciesTests {
    @Test func independentGraphsKeepGalleryResourcesAndSessionsSeparate() async throws {
        let firstStore = try CoreDataTestStore()
        defer { try? firstStore.close() }
        let secondStore = try CoreDataTestStore()
        defer { try? secondStore.close() }

        let first = AppDependencies(persistence: firstStore.manager, session: PhotoContext(), directory: firstStore.directory)
        let second = AppDependencies(persistence: secondStore.manager, session: PhotoContext(), directory: secondStore.directory)
        let sameAssetUUID = UUID()
        let sameResourceUUID = UUID()
        let firstAsset = try await galleryAsset(in: first, uuid: sameAssetUUID, resourceUUID: sameResourceUUID, bytes: Data([1]))
        let secondAsset = try await galleryAsset(in: second, uuid: sameAssetUUID, resourceUUID: sameResourceUUID, bytes: Data([2, 3]))

        #expect(firstAsset === first.workingSet.requestWorkingSet(for: firstAsset.assetID))
        #expect(secondAsset === second.workingSet.requestWorkingSet(for: secondAsset.assetID))
        #expect(firstAsset !== secondAsset)
        let firstFile = try await firstAsset.resource(for: .photo)
        let secondFile = try await secondAsset.resource(for: .photo)
        #expect(firstFile != secondFile)
        #expect(try Data(contentsOf: firstFile) == Data([1]))
        #expect(try Data(contentsOf: secondFile) == Data([2, 3]))
        #expect(await first.cache.currentSizeOfCache == 1)
        #expect(await second.cache.currentSizeOfCache == 2)

        let firstThumbnail = first.providers.thumbnail.destinationUrl(for: sameAssetUUID)
        let secondThumbnail = second.providers.thumbnail.destinationUrl(for: sameAssetUUID)
        #expect(firstThumbnail != secondThumbnail)
        #expect(first.photoDataSource.thumbnailProvider === first.providers.thumbnail)
        #expect(second.photoDataSource.thumbnailProvider === second.providers.thumbnail)

        let root = UUID()
        first.session.rootPhotoDirectory = root
        #expect(try first.resourceManager.session.unwrappedRootFolderDirectory() == root)
        #expect(second.resourceManager.session.rootPhotoDirectory == nil)

        first.syncController.stopped = true
        #expect(!second.syncController.stopped)
    }

    private func galleryAsset(in dependencies: AppDependencies, uuid: UUID, resourceUUID: UUID, bytes: Data) async throws -> WorkingSetFotoAsset {
        let controller = dependencies.photoDataSource.fetchRequestController()
        let context = controller.managedObjectContext
        let asset = FotoAsset(context: context)
        asset.uuid = uuid
        asset.dateCreated = .now
        asset.dateModified = .now
        asset.pixelHeight = 350
        asset.pixelWidth = 350
        let resource = RemoteResource(context: context)
        resource.parentAsset = asset
        resource.uuid = resourceUUID
        resource.assetResourceType = .photo
        try context.save()

        let cacheFolder = await dependencies.cache.persistedPhotoCacheFolder
        let source = cacheFolder.appending(path: "source")
        defer { try? FileManager.default.removeItem(at: source) }
        try bytes.write(to: source)
        try await dependencies.cache.insert(remoteResourceId: typedID(resource), fileUrl: source)

        try controller.performFetch()
        #expect(controller.fetchedObjects?.count == 1)
        let fetched = try #require(controller.fetchedObjects?.first)
        #expect(fetched.objectID == asset.objectID)
        let snapshot = try #require(GalleryAssetSnapshot(fetched))
        let photo = try #require(dependencies.photoDataSource.photo(for: snapshot))
        return photo.workingAsset
    }
}
