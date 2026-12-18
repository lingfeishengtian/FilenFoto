//
//  FFAssetManagerTester.swift
//  FilenFotoTests
//
//  Created by Hunter Han on 9/16/25.
//

import CoreData
import Foundation
import Photos
import Testing

@testable import FilenFoto

@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["FILEN_LIVE_TESTS"] == "1"))
struct FFAssetManagerTester {
    let dependencies = AppDependencies()
    var context: NSManagedObjectContext { dependencies.persistence.mainContext }
    
    var testAsset: PHAsset {
        // TODO: Request permissions first
        PHAsset.fetchAssets(with: nil).object(at: 0)
    }

    var testLivePhotoAsset: PHAsset {
        var finAsset: PHAsset?

        PHAsset.fetchAssets(with: nil).enumerateObjects { (asset, _, _) in
            if asset.mediaSubtypes.contains(.photoLive) {
                finAsset = asset
            }
        }

        if finAsset == nil {
            fatalError("Please add a live photo to the library to test")
        }

        return finAsset!
    }
    
    func ensureEnvironmentIsSetUpForTesting() {
        #expect(dependencies.session.filenClient != nil)
        #expect(dependencies.session.rootPhotoDirectory != nil)
    }

    @Test func testBasicAsset() async throws {
        ensureEnvironmentIsSetUpForTesting()
        let insertedAsset = try await fetchAssetsFromLibrary(testAsset: testAsset)
        try await uploadAssetsAndValidate(insertedFotoAsset: insertedAsset)
    }
    
    @Test func testLivePhotoAsset() async throws {
        ensureEnvironmentIsSetUpForTesting()
        let insertedAsset = try await fetchAssetsFromLibrary(testAsset: testLivePhotoAsset)
        try await uploadAssetsAndValidate(insertedFotoAsset: insertedAsset)
        await dependencies.persistence.saveContextIfNeeded()
    }
    
    @Test func testWorkingSet() async throws {
        let asset = testLivePhotoAsset
        let insertedFotoAsset = try dependencies.persistence.insert(for: asset)
        await dependencies.persistence.saveContextIfNeeded()

        let workingAsset = dependencies.workingSet.requestWorkingSet(for: insertedFotoAsset)
        try await dependencies.resourceManager.synchronize(workingAsset, from: asset)

        let (folder, resources) = try dependencies.persistence.backgroundRead(insertedFotoAsset) { asset in
            (try #require(asset.filenResourceFolderUuid), try asset.remoteResourcesArray.map { resource in try #require(resource.filenUuid) })
        }
        let root = try dependencies.session.unwrappedRootFolderDirectory()
        #expect(try await doesUUIDExistInFilen(fileUuid: folder, parentUuid: root))
        for uuid in resources {
            #expect(try await doesUUIDExistInFilen(fileUuid: uuid, parentUuid: folder))
        }
    }

    func doesUUIDExistInFilen(fileUuid: UUID, parentUuid: UUID) async throws -> Bool {
        let filenClient = try dependencies.session.unwrappedFilenClient()
        let filesInParent = try await filenClient.listDir(dirUuid: parentUuid.uuidString)
        
        for dir in filesInParent.directories {
            if dir.uuid.lowercased() == fileUuid.uuidString.lowercased() {
                return true
            }
        }
        
        for file in filesInParent.files {
            if file.uuid.lowercased() == fileUuid.uuidString.lowercased() {
                return true
            }
        }
        
        return false
    }
    
    @Test func grabLivePhotoAssetFromCoreData() async throws {
        let fetchedAssets = try! context.fetch(FotoAsset.fetchRequest())
        for asset in fetchedAssets {
            if asset.mediaSubtypes.contains(.photoLive) {
                print(asset.filenResourceFolderUuid)
                
                for remoteResource in asset.remoteResourcesArray {
                    print((remoteResource as! RemoteResource).filenUuid)
                }
            }
        }
    }

    func fetchAssetsFromLibrary(testAsset: PHAsset) async throws -> FFObjectID<FotoAsset> {
        let assetsManager = dependencies.resourceManager

        let insertedFotoAsset = try dependencies.persistence.insert(for: testAsset)
        let workingDirectory = try workingDirectory(for: insertedFotoAsset)

        // Create working directory if it doesn't exist
        try? FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true, attributes: nil)

        do {
            _ = try await assetsManager.fetchAssets(for: insertedFotoAsset, from: PhotoSource(testAsset), writeTo: workingDirectory)
        } catch {
            #expect(Bool(false), "\(error)")
        }

        let resources = PHAssetResource.assetResources(for: testAsset)
        let numberOfResourcesInFinalDirectory = try FileManager.default.contentsOfDirectory(atPath: workingDirectory.path).count
        #expect(numberOfResourcesInFinalDirectory == resources.count)

        let remoteIDs = try dependencies.persistence.backgroundRead(insertedFotoAsset) { asset in
            try asset.remoteResourcesArray.map { resource in try #require(resource.uuid) }
        }
        #expect(remoteIDs.count == resources.count)
        for uuid in remoteIDs {
            let file = workingDirectory.appending(path: uuid.uuidString)
            #expect(FileManager.default.fileExists(atPath: file.path))
        }
        return insertedFotoAsset
    }

    func uploadAssetsAndValidate(insertedFotoAsset: FFObjectID<FotoAsset>) async throws {
        let workingDirectory = try workingDirectory(for: insertedFotoAsset)
        try await dependencies.resourceManager.syncResources(in: workingDirectory, for: insertedFotoAsset)

        let resources = try dependencies.persistence.backgroundRead(insertedFotoAsset) { asset in
            try asset.remoteResourcesArray.map { resource in
                (try #require(resource.uuid), try #require(resource.filenUuid), try #require(resource.fileHashBinary))
            }
        }
        let client = try dependencies.session.unwrappedFilenClient()
        for (uuid, filenUUID, expectedHash) in resources {
            let downloadLocation = TestResourceManager.shared.tempDir.appending(path: uuid.uuidString)
            try await client.downloadFileToPath(fileUuid: filenUUID.uuidString, path: downloadLocation.path())
            let hash = Data(try FileManager.getSHA256(forFile: downloadLocation))
            #expect(hash == expectedHash)
        }
    }

    func workingDirectory(for id: FFObjectID<FotoAsset>) throws -> URL {
        let uuid = try dependencies.persistence.backgroundRead(id) { asset in try #require(asset.uuid) }
        return TestResourceManager.shared.tempDir.appending(path: "FFAssetManagerTest").appending(component: uuid.uuidString)
    }
}
