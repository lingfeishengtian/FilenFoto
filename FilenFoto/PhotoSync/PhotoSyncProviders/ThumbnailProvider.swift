//
//  ThumbnailProvider.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/6/25.
//

import CoreData
import Foundation
import UIKit
import Photos

actor ThumbnailProvider: PhotoActionProviderDelegate {
    let version: Int16 = 2

    let manager: FFCoreDataManager
    let directory: URL

    init(manager: FFCoreDataManager, directory: URL) {
        self.manager = manager
        self.directory = directory
    }

    static let audioThumbnail = UIImage()  // TODO: Load the default audio image from assets (maybe later generate thumbnail from soundwave???)

    func initiateProtocol(for workingSetAsset: WorkingSetFotoAsset, supportingPHAsset: PHAsset) async throws -> ProviderCompletion? {
        let (uuid, mediaType, size) = try await withTemporaryManagedObjectContext(workingSetAsset.assetID, manager: manager) { asset in
            guard let uuid = asset.uuid else { throw FilenFotoError.coreDataContext }
            let size = self.compressedPixelSize(pixelHeight: asset.pixelHeight, pixelWidth: asset.pixelWidth)
            return (uuid, asset.mediaType, size)
        }

        let image = try await imageResource(for: workingSetAsset, mediaType: mediaType)
        try image.exportToRawThumbnail(at: destinationUrl(for: uuid), targetSize: size)

        return nil
    }
    
    func incrementlyMigrate(_ workingSetAsset: WorkingSetFotoAsset, supportingPHAsset: PHAsset, from currentVersion: Int16) async throws
        -> ProviderCompletion?
    {
        switch currentVersion {
        case 1:
            return try await initiateProtocol(for: workingSetAsset, supportingPHAsset: supportingPHAsset)
        default:
            return nil
        }
    }

    func retryFailedActions(for workingSetAsset: WorkingSetFotoAsset, supportingPHAsset: PHAsset) async throws -> ProviderCompletion? {
        try await initiateProtocol(for: workingSetAsset, supportingPHAsset: supportingPHAsset)
    }
}
