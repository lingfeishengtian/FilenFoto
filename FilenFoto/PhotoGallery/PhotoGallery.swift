//
//  PhotoGallery.swift
//  FilenFoto
//
//  Created by Hunter Han on 8/31/25.
//

import CoreData
import SwiftUI

struct PhotoDataSource: PhotoDataSourceProtocol {
    let managedObjectContext: NSManagedObjectContext
    let workingSet: FFWorkingSet
    let thumbnailProvider: ThumbnailProvider
    let thumbnailLoader: GalleryThumbnailLoader

    init(managedObjectContext: NSManagedObjectContext, workingSet: FFWorkingSet, thumbnailProvider: ThumbnailProvider) {
        self.managedObjectContext = managedObjectContext
        self.workingSet = workingSet
        self.thumbnailProvider = thumbnailProvider
        self.thumbnailLoader = GalleryThumbnailLoader { thumbnailProvider.thumbnail(for: $0) }
    }

    func fetchRequestController() -> NSFetchedResultsController<FotoAsset> {
        let fetchRequest = FotoAsset.fetchRequest()
        fetchRequest.sortDescriptors = [
            .init(keyPath: \FotoAsset.dateCreated, ascending: false)
        ]

        let controller = NSFetchedResultsController(
            fetchRequest: fetchRequest, managedObjectContext: managedObjectContext, sectionNameKeyPath: nil, cacheName: nil)
        return controller
    }

    func photo(for asset: GalleryAssetSnapshot) -> FFDisplayableImage? {
        let workingSetFotoAsset = workingSet.requestWorkingSet(for: asset.id)
        let displayableImage = FFImage(workingAsset: workingSetFotoAsset)
        displayableImage.updateThumbnail(asset, using: thumbnailLoader)
        return displayableImage
    }
}

let testPath = FileManager.default.documentsDirectory.appendingPathComponent("Test")

struct PhotoGallery: View {
    let photoDataSource: PhotoDataSource
    @ObservedObject var syncController: PhotoSyncController
    var automaticallySync = true

    var body: some View {
        TabView {
            Tab("Gallery", systemImage: "photo.on.rectangle.angled") {
                ZStack {
                    PhotosViewer(
                        photoDataSource: photoDataSource,
                        swiftUIProvider: PhotoViewProvider()
                    )

                    VStack {
                        HStack {
                            Text("Library")
                                .font(.largeTitle)
                                .bold()
                            Spacer()
                            ProgressView(value: syncController.progress.fractionCompleted) {
                                Text("Syncing Photos...")
                            }.padding()
                        }.padding()
                        
                        Spacer()
                    }
                }
                .ignoresSafeArea(edges: .bottom)
                .onAppear {
                    guard automaticallySync else { return }
                    do {
                        try syncController.beginSync()
                    } catch FilenFotoError.noCameraPermissions {
                        syncController.requestPermission { succeeded in
                            if succeeded {
                                print("Permission granted.")
                            }
                        }
                    } catch {
                        print("Unexpected error: \(error).")
                    }
                }
            }

            Tab("Settings", systemImage: "gearshape") {
                Text("Settings View")
            }
        }
    }
}

#Preview {
    let dependencies = AppDependencies.preview()
    PhotoGallery(photoDataSource: dependencies.photoDataSource, syncController: dependencies.syncController, automaticallySync: false)
}

func deepClone<T: NSManagedObject>(
    _ object: T,
    into context: NSManagedObjectContext,
    cache: inout [NSManagedObjectID: NSManagedObject]
) -> T {
    if let cached = cache[object.objectID] as? T {
        return cached
    }

    // Create clone in target context
    let entityName = object.entity.name!
    let clone =
        NSEntityDescription.insertNewObject(
            forEntityName: entityName,
            into: context
        ) as! T

    // Copy attributes only
    for (key, _) in object.entity.attributesByName {
        clone.setValue(object.value(forKey: key), forKey: key)
    }

    // Cache before processing relationships to avoid cycles
    cache[object.objectID] = clone

    // Copy relationships
    for (key, rel) in object.entity.relationshipsByName {
        if rel.isToMany {
            let relatedSet = object.value(forKey: key) as? Set<NSManagedObject> ?? []
            var clonedSet = Set<NSManagedObject>()
            for related in relatedSet {
                let relatedClone = deepClone(related, into: context, cache: &cache)
                clonedSet.insert(relatedClone)
            }
            clone.setValue(clonedSet, forKey: key)
        } else if let related = object.value(forKey: key) as? NSManagedObject {
            let relatedClone = deepClone(related, into: context, cache: &cache)
            clone.setValue(relatedClone, forKey: key)
        }
    }

    return clone
}
