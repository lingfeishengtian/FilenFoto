//
//  PhotoSyncController.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/3/25.
//

import Combine
import CoreData
import Foundation
import Photos
import os

let MAX_CONCURRENT_TASKS = 3

class PhotoSyncController: ObservableObject {
    var progress = Progress()
    private var cancellables = Set<AnyCancellable>()

    /// Resolve each asset lazily, keeping Photos and persistence outside the scheduler.
    struct SyncBatch {
        let count: Int
        let job: (Int) -> () async -> Void
        let finish: () async -> Void
    }

    private let authorizationStatus: PHAuthorizationStatus?
    private let makeBatch: (PhotoSyncController) -> SyncBatch

    init(authorizationStatus: PHAuthorizationStatus? = nil,
         makeBatch: @escaping (PhotoSyncController) -> SyncBatch = PhotoSyncController.libraryBatch) {
        self.authorizationStatus = authorizationStatus
        self.makeBatch = makeBatch
        progress.publisher(for: \.fractionCompleted)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    static let shared = PhotoSyncController()
    let logger = Logger(subsystem: "com.hunterhan.filenfoto", category: "PhotoSyncController")

    var stopped = false

    private static func libraryBatch(_ controller: PhotoSyncController) -> SyncBatch {
        let library = PHAsset.fetchAssets(with: PHFetchOptions())
        return SyncBatch(count: library.count) { index in
            let asset = library.object(at: index)
            return { await controller.startProviderActions(for: asset) }
        } finish: {
            await FFCoreDataManager.shared.saveContextIfNeeded()
        }
    }

    @discardableResult
    func beginSync() throws -> Task<Void, Never>? {
        if !(try checkPermissionStatus(status: authorizationStatus)) {
            throw FilenFotoError.noCameraPermissions
        }

        if stopped {
            return nil
        }

        let batch = makeBatch(self)
        logger.info("Starting sync of \(batch.count) photos")

        progress.totalUnitCount = calculateTotalProgressUnits(for: batch.count)

        return Task.detached(priority: .background) {
            await withTaskGroup(of: Void.self) { group in
                var initialTasks = 0

                func addToWorker(task: @escaping () async -> Void) async {
                    if initialTasks < MAX_CONCURRENT_TASKS {
                        initialTasks += 1
                        group.addTask {
                            await task()
                        }
                    } else {
                        if await group.next() != nil {
                            group.addTask {
                                await task()
                            }
                        }
                    }
                }

                for fotoAssetIndex in 0..<batch.count {
                    let job = batch.job(fotoAssetIndex)

                    if self.stopped {
                        break
                    }

                    await addToWorker(task: job)
                }
            }

            await batch.finish()
        }
    }

    func startProviderActions(for asset: PHAsset) async {
        let fotoAsset = FFCoreDataManager.shared.insert(for: asset)
        let workingAsset = FFWorkingSet.default.requestWorkingSet(for: fotoAsset)

        do {
            try await workingAsset.retrieveResources(withSupportingPHAsset: asset)
        } catch {
            logger.error("\(error)")
            PhotoContext.shared.report("An error ocurred while pulling resources for \(asset.localIdentifier)")
            assert(false)
            return
        }

        // TODO: Make working set asset actually report progress
        completeWorkingSetAssetRetrieval()

        await runProviders(for: workingAsset, supportingPHAsset: asset)
    }
}

extension PhotoSyncController {
    func checkPermissionStatus(status: PHAuthorizationStatus? = nil) throws -> Bool {
        let photosAuthorizationStatus = status ?? PHPhotoLibrary.authorizationStatus(for: .readWrite)
        switch photosAuthorizationStatus {
        case .notDetermined:
            return false
        case .restricted:
            throw FilenFotoError.appBundleBroken
        case .denied:
            throw FilenFotoError.cameraPermissionDenied
        case .authorized, .limited:
            return true
        @unknown default:
            return false
        }
    }

    func requestPermission(completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            completion((try? self.checkPermissionStatus(status: status)) ?? false)
        }
    }
}
