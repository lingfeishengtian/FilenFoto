//
//  FFCoreDataManager+SyncController.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/7/25.
//

import Foundation
import CoreData
import Photos.PHAsset
import MapKit.MKMapItem

struct PhotoMetadata: Equatable {
    let localIdentifier: String
    let created: Date
    let modified: Date
    let mediaType: PHAssetMediaType
    let subtypes: PHAssetMediaSubtype
    let width: Int
    let height: Int
    let longitude: Double
    let latitude: Double
    let altitude: Double

    func apply(to asset: FotoAsset) {
        if asset.uuid == nil { asset.uuid = UUID() }
        asset.localUuid = localIdentifier
        asset.dateCreated = created
        asset.dateModified = modified
        asset.mediaType = mediaType
        asset.mediaSubtypes = subtypes
        asset.pixelWidth = Int64(width)
        asset.pixelHeight = Int64(height)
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
                  height: asset.pixelHeight, longitude: location?.coordinate.longitude ?? 0,
                  latitude: location?.coordinate.latitude ?? 0, altitude: location?.altitude ?? 0)
    }
}

extension FFCoreDataManager {
    nonisolated static func set(filenFoto: FotoAsset, for asset: PHAsset) {
        PhotoMetadata(asset).apply(to: filenFoto)
    }

    nonisolated static func set(placemark: FotoPlacemark, for mapResult: MKMapItem) {
        placemark.name = mapResult.name
        placemark.fullAddress = mapResult.address?.fullAddress
        placemark.regionRaw = mapResult.addressRepresentations?.region?.identifier
        placemark.cityName = mapResult.addressRepresentations?.cityName
        placemark.cityWithContext = mapResult.addressRepresentations?.cityWithContext
    }
}
