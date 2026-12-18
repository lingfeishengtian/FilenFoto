//
//  ThumbnailProvider+FileUtilities.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/22/25.
//

import Foundation
import Photos
import UIKit

extension ThumbnailProvider {
    nonisolated func destinationUrl(for uuid: UUID) -> URL {
        let thumbnailIndex = ThumbnailIndex(uuid)
        let directory = thumbnailIndex.directory(rootDirectory: self.directory)

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        return directory.appending(path: uuid.uuidString)
    }

    nonisolated func thumbnail(for asset: GalleryAssetSnapshot) -> UIImage? {
        guard asset.pixelHeight > 0, asset.pixelWidth > 0 else { return nil }
        let size = compressedPixelSize(pixelHeight: asset.pixelHeight, pixelWidth: asset.pixelWidth)
        return UIImage.fromRawThumbnail(locatedAt: destinationUrl(for: asset.uuid), targetSize: size)
    }

    func imageResource(for workingSetAsset: WorkingSetFotoAsset, mediaType: PHAssetMediaType) async throws -> UIImage {
        switch mediaType {
        case .unknown:
            fatalError("Not supported for now")
        case .image:
            let resource = try await workingSetAsset.resource(for: .photo)
            let image = UIImage(contentsOfFile: resource.path())

            guard let image else {
                throw FilenFotoError.invalidImage
            }

            return image
        case .video:
            fatalError("Not supported for now")
        case .audio:
            fatalError("Not supported for now")
        @unknown default:
            fatalError("TODO: Fix this")
        }
    }
}
