//
//  ThumbnailProvider+FileUtilities.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/22/25.
//

import Foundation
import UIKit

extension ThumbnailProvider {
    nonisolated static func filename(for uuid: UUID, revision: UUID?) -> String {
        if let revision { return "\(uuid.uuidString).\(revision.uuidString)" }
        return uuid.uuidString
    }

    nonisolated func destinationUrl(for uuid: UUID, revision: UUID? = nil) -> URL {
        ThumbnailIndex(uuid).directory(rootDirectory: directory)
            .appending(path: Self.filename(for: uuid, revision: revision))
    }

    nonisolated func thumbnail(for asset: GalleryAssetSnapshot) -> UIImage? {
        let revision: UUID?
        switch asset.thumbnailRevision {
        case .unavailable:
            return nil
        case .legacy:
            revision = nil
        case .generated(let value):
            revision = value
        }
        guard asset.pixelHeight > 0, asset.pixelWidth > 0 else { return nil }
        let size = compressedPixelSize(pixelHeight: asset.pixelHeight, pixelWidth: asset.pixelWidth)
        guard size.width > 0, size.height > 0 else { return nil }
        return UIImage.fromRawThumbnail(locatedAt: destinationUrl(for: asset.uuid, revision: revision), targetSize: size)
    }
}
