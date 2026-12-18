//
//  FFMockDataGenerator.swift
//  FilenFoto
//
//  Created by Hunter Han on 11/16/25.
//

import Foundation
import CoreData
import Photos

#if DEBUG
class FFMockDataGenerator {
    private static func generateFotoAsset(manager: FFCoreDataManager) throws -> FFObjectID<FotoAsset> {
        let localIdentifier = UUID().uuidString
        return try manager.insert(localIdentifier: localIdentifier) { fotoAsset in
            fotoAsset.uuid = UUID()
            fotoAsset.localUuid = localIdentifier
            fotoAsset.dateCreated = .now
            fotoAsset.dateModified = .now
            fotoAsset.mediaType = .image
            fotoAsset.mediaSubtypes = [.photoHDR]
            fotoAsset.pixelHeight = 1000
            fotoAsset.pixelWidth = 1000
        }
    }
    
    @MainActor
    static func generateWorkingSetFotoAsset() -> WorkingSetFotoAsset {
        let dependencies = AppDependencies.preview()
        do {
            return try dependencies.workingSet.requestWorkingSet(for: generateFotoAsset(manager: dependencies.persistence))
        } catch {
            fatalError("Unable to seed preview photo: \(error)")
        }
    }
}
#endif
