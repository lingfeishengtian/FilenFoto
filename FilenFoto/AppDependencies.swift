import Foundation

/// The gallery, sync controller, and session share one set of app services.
@MainActor
struct AppDependencies {
    let persistence: FFCoreDataManager
    let session: PhotoContext
    let resourceManager: FFResourceManager
    let cache: FFResourceCacheManager
    let workingSet: FFWorkingSet
    let providers: PhotoSyncProviders
    let syncController: PhotoSyncController
    let photoDataSource: PhotoDataSource

    init() {
        self.init(
            persistence: FFCoreDataManager(),
            session: PhotoContext(defaults: FFDefaults()),
            directory: FileManager.default.documentsDirectory
        )
    }

    init(persistence: FFCoreDataManager, session: PhotoContext, directory: URL) {
        self.persistence = persistence
        self.session = session

        let cacheDirectory = directory.appending(path: PHOTO_CACHE_FOLDER_ROOT, directoryHint: .isDirectory)
        do {
            try FileManager.default.createFolderIfNeeded(at: cacheDirectory)
        } catch {
            fatalError("Failed to create the photo cache directory: \(error)")
        }
        cache = FFResourceCacheManager(manager: persistence, directory: cacheDirectory)
        persistence.installResourceCache(cache)

        resourceManager = FFResourceManager(manager: persistence, session: session)
        workingSet = FFWorkingSet(
            assetManager: resourceManager,
            cache: cache,
            directory: directory.appending(path: WORKING_SET_FOLDER_ROOT, directoryHint: .isDirectory)
        )
        providers = PhotoSyncProviders(
            thumbnail: ThumbnailProvider(
                manager: persistence,
                directory: directory.appending(path: THUMBNAIL_FOLDER_ROOT, directoryHint: .isDirectory)
            ),
            placemark: PlacemarkProvider(manager: persistence)
        )
        syncController = PhotoSyncController(manager: persistence, workingSet: workingSet, providers: providers, session: session)
        photoDataSource = PhotoDataSource(
            manager: persistence, managedObjectContext: persistence.mainContext,
            workingSet: workingSet, thumbnailProvider: providers.thumbnail
        )
    }

#if DEBUG
    static func preview() -> Self {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        return Self(
            persistence: FFCoreDataManager(storeURL: URL(fileURLWithPath: "/dev/null")),
            session: PhotoContext(),
            directory: directory
        )
    }
#endif
}
