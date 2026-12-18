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

class PhotoGalleryTemplateViewController: UIViewController, UICollectionViewDataSourcePrefetching {
    private var prefetchedThumbnails: [IndexPath: (GalleryThumbnailKey, GalleryThumbnailRequest)] = [:]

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

    func configureThumbnail(_ cell: PhotoViewCell, for objectId: NSManagedObjectID) {
        let asset = fetchResultsController.gallerySnapshot(for: objectId)
        cell.thumbnail.update(asset, using: photoDataSource.thumbnailLoader) { [weak cell] in
            cell?.imageView.image = $0
        }
    }

    func refreshThumbnails(in collectionView: UICollectionView, snapshot: NSDiffableDataSourceSnapshotReference) {
        for case let cell as PhotoViewCell in collectionView.visibleCells {
            guard let id = cell.thumbnail.key?.id else { continue }
            configureThumbnail(cell, for: id.raw)
        }

        let snapshot = snapshot as NSDiffableDataSourceSnapshot<Int, NSManagedObjectID>
        let stalePrefetches = prefetchedThumbnails.compactMap { indexPath, entry -> IndexPath? in
            let (key, _) = entry
            guard snapshot.indexOfItem(key.id.raw) == indexPath.item,
                  fetchResultsController.gallerySnapshot(for: key.id.raw).map(GalleryThumbnailKey.init) == key
            else { return indexPath }
            return nil
        }
        cancelPrefetches(at: stalePrefetches)
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard let source = collectionView.dataSource as? UICollectionViewDiffableDataSource<Int, NSManagedObjectID> else { return }
        for indexPath in indexPaths {
            guard prefetchedThumbnails[indexPath] == nil,
                  let id = source.itemIdentifier(for: indexPath),
                  let asset = fetchResultsController.gallerySnapshot(for: id)
            else { continue }
            let key = GalleryThumbnailKey(asset)
            if let request = photoDataSource.thumbnailLoader.request(asset, completion: { [weak self] _ in
                guard self?.prefetchedThumbnails[indexPath]?.0 == key else { return }
                self?.prefetchedThumbnails.removeValue(forKey: indexPath)
            }) {
                prefetchedThumbnails[indexPath] = (key, request)
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        cancelPrefetches(at: Array(prefetchedThumbnails.keys))
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        cancelPrefetches(at: indexPaths)
    }

    private func cancelPrefetches(at indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            prefetchedThumbnails.removeValue(forKey: indexPath)?.1.cancel()
        }
    }

    func thumbnailDidBecomeVisible(_ cell: UICollectionViewCell, at indexPath: IndexPath, in collectionView: UICollectionView) {
        guard let cell = cell as? PhotoViewCell,
              let source = collectionView.dataSource as? UICollectionViewDiffableDataSource<Int, NSManagedObjectID>,
              let id = source.itemIdentifier(for: indexPath) else { return }
        configureThumbnail(cell, for: id)
        cancelPrefetches(at: [indexPath])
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
