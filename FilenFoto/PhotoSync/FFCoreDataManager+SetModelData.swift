//
//  FFCoreDataManager+SyncController.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/7/25.
//

import Foundation
import CoreData
import Photos.PHAsset

struct PhotoMetadata: Equatable, Sendable {
    let localIdentifier: String
    let created: Date
    let modified: Date
    let mediaType: PHAssetMediaType
    let subtypes: PHAssetMediaSubtype
    let width: Int
    let height: Int
    let hasLocation: Bool
    let longitude: Double
    let latitude: Double
    let altitude: Double

    func matches(_ asset: FotoAsset) -> Bool {
        asset.localUuid == localIdentifier && asset.dateCreated == created && asset.dateModified == modified
            && asset.mediaType == mediaType && asset.mediaSubtypes == subtypes
            && asset.pixelWidth == Int64(width) && asset.pixelHeight == Int64(height)
            && asset.hasLocation == hasLocation && asset.longitude == longitude
            && asset.latitude == latitude && asset.altitude == altitude
    }

    func apply(to asset: FotoAsset, resourcesChanged: Bool = false) {
        guard asset.sourceRevision == nil || resourcesChanged || !matches(asset) else { return }
        asset.sourceRevision = UUID()
        if let placemark = asset.placemark {
            asset.managedObjectContext?.delete(placemark)
        }
        if asset.uuid == nil { asset.uuid = UUID() }
        asset.localUuid = localIdentifier
        asset.dateCreated = created
        asset.dateModified = modified
        asset.mediaType = mediaType
        asset.mediaSubtypes = subtypes
        asset.pixelWidth = Int64(width)
        asset.pixelHeight = Int64(height)
        asset.hasLocation = hasLocation
        asset.longitude = longitude
        asset.latitude = latitude
        asset.altitude = altitude
    }
}

extension PhotoMetadata {
    init(_ asset: PHAsset) {
        let location = asset.location
        let created = asset.creationDate ?? asset.modificationDate ?? Date(timeIntervalSince1970: 0)
        self.init(localIdentifier: asset.localIdentifier, created: created, modified: asset.modificationDate ?? created,
                  mediaType: asset.mediaType, subtypes: asset.mediaSubtypes, width: asset.pixelWidth,
                  height: asset.pixelHeight, hasLocation: location != nil, longitude: location?.coordinate.longitude ?? 0,
                  latitude: location?.coordinate.latitude ?? 0, altitude: location?.altitude ?? 0)
    }
}

extension FFCoreDataManager {
    nonisolated static func set(filenFoto: FotoAsset, for asset: PHAsset) {
        PhotoMetadata(asset).apply(to: filenFoto)
    }
}
