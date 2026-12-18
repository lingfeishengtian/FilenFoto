//
//  PhotoGalleryTemplateViewController.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/1/25.
//

import Foundation
import UIKit
import Combine
import os
import CoreData

class PhotoGalleryTemplateViewController: UIViewController {
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FilenFoto", category: "PhotoGalleryTemplateViewController")

    var photoGalleryContext: PhotoGalleryContext
    var fetchResultsController: NSFetchedResultsController<FotoAsset>
    
    var cancellable: AnyCancellable?
    private var localSelectedPhotoId: PhotoIdentifier? = nil
    
    /// Called just before the selected thumbnail index is updated from the context.
    /// *Note:* The new Index will be different from the current selected index since this function is called before the update occurs.
    func willUpdateSelectedPhotoId(_ newId: PhotoIdentifier?) { }
    
    init (photoGalleryContext: PhotoGalleryContext) {
        self.photoGalleryContext = photoGalleryContext
        self.fetchResultsController = photoGalleryContext.photoDataSource.fetchRequestController()
        
        super.init(nibName: nil, bundle: nil)
        
        self.cancellable = self.photoGalleryContext.$selectedPhotoId
            .removeDuplicates()
            .sink { [weak self] newId in
                guard let self, self.isViewLoaded, localSelectedPhotoId != newId else { return }

                self.willUpdateSelectedPhotoId(newId)
        }
    }
    
    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    var countOfPhotos: Int {
        fetchResultsController.sections?.first?.numberOfObjects ?? 0
    }
    
    var photoDataSource: PhotoDataSourceProtocol {
        photoGalleryContext.photoDataSource
    }
    
    var swiftUIProvider: SwiftUIViewFactoryProtocol {
        photoGalleryContext.swiftUIProvider
    }
    
    var selectedPhotoId: PhotoIdentifier? {
        photoGalleryContext.selectedPhotoId
    }
    
    func photo(for objectId: PhotoIdentifier) -> FFDisplayableImage? {
        guard let asset = fetchResultsController.gallerySnapshot(for: objectId.raw) else { return nil }
        return photoDataSource.photo(for: asset)
    }

    func thumbnail(for objectId: PhotoIdentifier) -> UIImage? {
        thumbnail(for: objectId.raw)
    }

    func thumbnail(for objectId: NSManagedObjectID) -> UIImage? {
        guard let asset = fetchResultsController.gallerySnapshot(for: objectId) else { return nil }
        return photoDataSource.thumbnail(for: asset)
    }

    func photoID(at indexPath: IndexPath) -> PhotoIdentifier? {
        guard indexPath.section == 0, (0..<countOfPhotos).contains(indexPath.item) else { return nil }
        let asset = fetchResultsController.object(at: indexPath)
        guard !asset.isDeleted, !asset.objectID.isTemporaryID else { return nil }
        return typedID(asset)
    }

    func indexPath(for objectId: PhotoIdentifier) -> IndexPath? {
        guard let asset = fetchResultsController.existingAsset(for: objectId.raw) else { return nil }
        return fetchResultsController.indexPath(forObject: asset)
    }

    var selectedIndexPath: IndexPath? {
        guard let selectedPhotoId = photoGalleryContext.selectedPhotoId else {
            return nil
        }
        
        return self.indexPath(for: selectedPhotoId)
    }
    
    /// Sets the local selected photo without committing it to the context.
    /// This allows for temporary changes that can be committed later to prevent animation jumps within the current view
    /// Every change **must** be committed before the view is dismissed or a new view is presented to prevent inconsistencies
    func setSelectedPhotoIndex(_ index: Int) {
        guard index >= 0 && index < countOfPhotos else {
            return
        }
        
        localSelectedPhotoId = photoID(at: IndexPath(row: index, section: 0))
    }
    
    /// Sets the local selected photo without committing it to the context.
    /// This allows for temporary changes that can be committed later to prevent animation jumps within the current view
    /// Every change **must** be committed before the view is dismissed or a new view is presented to prevent inconsistencies
    func setSelectedPhotoId(_ id: PhotoIdentifier) {
        localSelectedPhotoId = id
    }
    
    /// Commits any local selected photo index changes to the context and calls `willUpdateSelectedPhotoId` on all subscribers
    func commitLocalSelectedPhotoIndex() {
        if let localPhotoId = localSelectedPhotoId {
            photoGalleryContext.selectedPhotoId = localPhotoId
            localSelectedPhotoId = nil
        }
    }
}

@MainActor
extension NSFetchedResultsController where ResultType == FotoAsset {
    fileprivate func existingAsset(for id: NSManagedObjectID) -> FotoAsset? {
        guard !id.isTemporaryID,
              let asset = try? managedObjectContext.existingObject(with: id) as? FotoAsset,
              !asset.isDeleted else { return nil }
        return asset
    }

    func gallerySnapshot(for id: NSManagedObjectID) -> GalleryAssetSnapshot? {
        guard let asset = existingAsset(for: id) else { return nil }
        return GalleryAssetSnapshot(asset)
    }
}
