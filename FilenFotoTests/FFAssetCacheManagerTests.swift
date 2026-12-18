//
//  FFAssetCacheManager.swift
//  FilenFotoTests
//
//  Created by Hunter Han on 9/13/25.
//

import CoreData
import Foundation
import Photos
import Testing

@testable import FilenFoto

func generateRandomResourceType() -> PHAssetResourceType {
    let validTypes: [PHAssetResourceType] = [
        .photo,
        .video,
        .audio,
    ]

    return validTypes.randomElement()!
}

@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["FILEN_LIVE_TESTS"] == "1"))
struct FFAssetCacheManagerTests {
    let dependencies = AppDependencies()
    var context: NSManagedObjectContext { dependencies.persistence.mainContext }

    /// This resets every test
    func generateTestRemoteResources(count: Int = 10) -> [RemoteResource] {
        let parentAsset = FotoAsset(context: context)
        parentAsset.dateCreated = Date()
        parentAsset.dateModified = Date()
        parentAsset.uuid = UUID()
        
        let resources = (0..<count).map { i in
            let remoteResource = RemoteResource(context: context)
            remoteResource.assetResourceType = generateRandomResourceType()
            remoteResource.filenUuid = UUID()
            remoteResource.parentAsset = parentAsset

            return remoteResource
        }
        
        try! context.save()
        
        return resources
    }

    var maxNumberInCache: Int { get async {
        Int(
            floor(Double(await dependencies.cache.photoCacheMaximumSize) / Double(TestResourceManager.shared.testImageFileSize))) }
    }

    @Test func testSimpleInsertion() async {
        let testRemoteResources = generateTestRemoteResources(count: 10)

        await insert(remoteResources: testRemoteResources)
        await dependencies.persistence.saveContextIfNeeded()
        await assertCoreDataIntegrity(withOriginal: testRemoteResources)
        await clear(remoteResources: testRemoteResources)
    }

    @Test func testCachePushout() async {
        let testRemoteResources = generateTestRemoteResources(count: await maxNumberInCache + 1)

        await insert(remoteResources: testRemoteResources)
        await dependencies.persistence.saveContextIfNeeded()
        await assertCoreDataIntegrity(withOriginal: testRemoteResources)
        await clear(remoteResources: testRemoteResources)
    }

    func insert(remoteResources: [RemoteResource]) async {
        for resource in remoteResources {
            await #expect(throws: Never.self) {
                try await dependencies.cache.insert(remoteResourceId: typedID(resource), fileUrl: TestResourceManager.shared.testImage)
            }
        }
    }

    func assertCoreDataIntegrity(withOriginal remoteResources: [RemoteResource]) async {
        // Ensure all remote resources are present
        let fetchRequest = RemoteResource.fetchRequest()
        let coreDataResults = try? context.fetch(fetchRequest)

        #expect(coreDataResults?.count == remoteResources.count)

        for (_, coreDataRemoteResource) in coreDataResults?.enumerated() ?? [].enumerated() {
            let correspondingRemoteResource = remoteResources.first { $0.filenUuid == coreDataRemoteResource.filenUuid }

            #expect(correspondingRemoteResource != nil)
        }

        // Ensure cache integrity
        let fetchCacheRequest = CachedResource.fetchRequest()
        let cacheResults = try? context.fetch(fetchCacheRequest)

        let maxNumberInCache = await self.maxNumberInCache
        #expect(cacheResults?.count == min(remoteResources.count, maxNumberInCache))

        for (_, cachedResource) in cacheResults?.enumerated() ?? [].enumerated() {
            let correspondingRemoteResource = remoteResources.first { $0.filenUuid == cachedResource.remoteResource?.filenUuid }

            #expect(correspondingRemoteResource != nil)
        }
        
        // Ensure number of files on disk is correct
        await checkCacheFolder(has: min(remoteResources.count, maxNumberInCache))
    }
    
    func clear(remoteResources: [RemoteResource]) async {
        for resource in remoteResources {
            context.delete(resource)
        }
        
        try? context.save()
        
        await checkCacheFolder(has: 0)
    }
    
    func checkCacheFolder(has expectedCount: Int) async {
        let cacheFolder = await dependencies.cache.persistedPhotoCacheFolder
        let fileManager = FileManager.default
        let filesOnDisk = (try? fileManager.contentsOfDirectory(at: cacheFolder, includingPropertiesForKeys: nil)) ?? []
        #expect(filesOnDisk.count == expectedCount)
    }
}
