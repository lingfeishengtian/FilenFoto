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
         makeBatch: @escaping (PhotoSyncController) -> SyncBatch) {
        self.authorizationStatus = authorizationStatus
        self.makeBatch = makeBatch
        progress.publisher(for: \.fractionCompleted)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    convenience init(resourceManager: FFResourceManager, workingSet: FFWorkingSet,
                     providers: PhotoSyncProviders) {
        self.init { controller in
            controller.libraryBatch(resourceManager: resourceManager, workingSet: workingSet, providers: providers)
        }
    }

    let logger = Logger(subsystem: "com.hunterhan.filenfoto", category: "PhotoSyncController")

    private struct RunState {
        var active: Task<Void, Never>?
        var stopped = false
    }

    private let runState = OSAllocatedUnfairLock(initialState: RunState())
    private let completedUnits = OSAllocatedUnfairLock(initialState: Int64(0))

    var stopped: Bool {
        get { runState.withLock { $0.stopped } }
        set { runState.withLock { $0.stopped = newValue } }
    }

    // Progress is thread-safe, but incrementing its property is a separate read and write.
    func advanceProgress(by units: Int64) {
        completedUnits.withLock { completed in
            completed += units
            progress.completedUnitCount = completed
        }
    }

    private func libraryBatch(resourceManager: FFResourceManager, workingSet: FFWorkingSet,
                              providers: PhotoSyncProviders) -> SyncBatch {
        let library = PHAsset.fetchAssets(with: PHFetchOptions())
        return SyncBatch(count: library.count) { index in
            let asset = library.object(at: index)
            return {
                await self.startProviderActions(
                    for: asset, resourceManager: resourceManager, workingSet: workingSet, providers: providers
                )
            }
        } finish: {
            await resourceManager.manager.saveContextIfNeeded()
        }
    }

    @discardableResult
    func beginSync() throws -> Task<Void, Never>? {
        if !(try checkPermissionStatus(status: authorizationStatus)) {
            throw FilenFotoError.noCameraPermissions
        }

        return runState.withLock { state in
            guard !state.stopped else { return nil }
            if let active = state.active { return active }

            let batch = makeBatch(self)
            logger.info("Starting sync of \(batch.count) photos")
            completedUnits.withLock { completed in
                completed = 0
                progress.completedUnitCount = 0
                progress.totalUnitCount = calculateTotalProgressUnits(for: batch.count)
            }

            // Register the task before even an empty run can clear it.
            let task = Task.detached(priority: .background) { [self] in
                defer { runState.withLock { $0.active = nil } }
                await withTaskGroup(of: Void.self) { group in
                    for index in 0..<batch.count {
                        if index >= MAX_CONCURRENT_TASKS { _ = await group.next() }
                        guard !stopped, !Task.isCancelled else { break }
                        let job = batch.job(index)
                        group.addTask { await job() }
                    }
                }
                await batch.finish()
            }
            state.active = task
            return task
        }
    }

    private func startProviderActions(for asset: PHAsset, resourceManager: FFResourceManager,
                                      workingSet: FFWorkingSet, providers: PhotoSyncProviders) async {
        let manager = resourceManager.manager
        let source = PhotoSource(asset)
        let workingAsset: WorkingSetFotoAsset
        do {
            let id = try manager.insert(for: asset)
            workingAsset = workingSet.requestWorkingSet(for: id)
            try await resourceManager.synchronize(workingAsset, from: source)
        } catch {
            logger.error("\(error)")
            resourceManager.session.report("An error ocurred while pulling resources for \(asset.localIdentifier)")
            advanceProgress(by: calculateTotalProgressUnits(for: 1))
            return
        }

        // TODO: Make working set asset actually report progress
        completeWorkingSetAssetRetrieval()

        await runProviders(for: workingAsset, source: source, manager: manager, providers: providers)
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
