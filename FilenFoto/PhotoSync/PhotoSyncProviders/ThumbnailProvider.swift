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

struct PreparedThumbnail: Sendable {
    let revision: UUID
    let url: URL
}

actor ThumbnailProvider: PhotoActionProviderDelegate {
    let version: Int16 = 2

    let manager: FFCoreDataManager
    let directory: URL

    init(manager: FFCoreDataManager, directory: URL) {
        self.manager = manager
        self.directory = directory
    }

    func prepare(_ operation: ProviderOperation, for workingAsset: WorkingSetFotoAsset,
                 metadata: PhotoMetadata) async throws -> ProviderOutput {
        switch operation {
        case .generate, .migrate(from: 1):
            break
        case .migrate:
            return .unchanged
        }

        guard metadata.mediaType == .image else { throw FilenFotoError.unsupportedThumbnailMedia }
        guard metadata.width > 0, metadata.height > 0 else { throw FilenFotoError.invalidImage }
        let size = compressedPixelSize(pixelHeight: Int64(metadata.height), pixelWidth: Int64(metadata.width))
        guard size.width > 0, size.height > 0 else { throw FilenFotoError.invalidImage }

        let uuid = try manager.backgroundRead(workingAsset.assetID) { asset in
            guard let uuid = asset.uuid else { throw FilenFotoError.coreDataContext }
            return uuid
        }
        let resource = try await workingAsset.imageResource()
        guard let image = UIImage(contentsOfFile: resource.path()) else { throw FilenFotoError.invalidImage }

        // The revision-specific filename stays invisible to gallery readers until committed.
        let revision = UUID()
        let url = destinationUrl(for: uuid, revision: revision)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try image.exportToRawThumbnail(at: url, targetSize: size)
            return .thumbnail(PreparedThumbnail(revision: revision, url: url))
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
