//
//  PhotoDataSourceProtocol.swift
//  FilenFoto
//
//  Created by Hunter Han on 8/23/25.
//

import Foundation
import UIKit
import CoreData

enum GalleryThumbnailRevision: Hashable, Sendable {
    case unavailable
    case legacy
    case generated(UUID)
}

/// All fields are copied together on the gallery's main context.
struct GalleryAssetSnapshot: Sendable {
    let id: PhotoIdentifier
    let uuid: UUID
    let dateModified: Date?
    let thumbnailRevision: GalleryThumbnailRevision
    let pixelHeight: Int64
    let pixelWidth: Int64

    @MainActor
    init?(_ asset: FotoAsset) {
        guard asset.managedObjectContext?.concurrencyType == .mainQueueConcurrencyType,
              !asset.isDeleted, !asset.objectID.isTemporaryID, let uuid = asset.uuid else { return nil }
        id = typedID(asset)
        self.uuid = uuid
        dateModified = asset.dateModified
        if asset.sourceRevision == asset.thumbnailSourceRevision {
            thumbnailRevision = asset.thumbnailRevision.map(GalleryThumbnailRevision.generated) ?? .legacy
        } else {
            thumbnailRevision = .unavailable
        }
        pixelHeight = asset.pixelHeight
        pixelWidth = asset.pixelWidth
    }
}

@MainActor
protocol PhotoDataSourceProtocol {
    func thumbnail(for asset: GalleryAssetSnapshot) -> UIImage?
    func photo(for asset: GalleryAssetSnapshot) -> FFDisplayableImage?
    func fetchRequestController() -> NSFetchedResultsController<FotoAsset>
}
