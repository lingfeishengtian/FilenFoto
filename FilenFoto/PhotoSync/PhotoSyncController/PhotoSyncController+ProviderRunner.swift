import CoreData
import Foundation
import Photos

extension PhotoSyncController {
    func runProviders(for workingAsset: WorkingSetFotoAsset, supportingPHAsset: PHAsset,
                      manager: FFCoreDataManager, providers: PhotoSyncProviders) async {
        for provider in AvailableProvider.allCases {
            defer { advanceProgress(by: provider.progressWeight) }
            do {
                try await run(
                    provider, delegate: providers[provider], for: workingAsset, supportingPHAsset: supportingPHAsset,
                    manager: manager
                )
            } catch {
                logger.error("Could not persist provider state for \(provider.rawValue): \(error)")
            }
        }
    }

    private func run(_ provider: AvailableProvider, delegate: any PhotoActionProviderDelegate, for workingAsset: WorkingSetFotoAsset,
                     supportingPHAsset: PHAsset, manager: FFCoreDataManager) async throws {
        let id = workingAsset.assetID
        // Only value snapshots leave the context. Re-fetch after each asynchronous provider operation.
        let (state, version) = try await withTemporaryManagedObjectContext(id, manager: manager) { asset in
            let status = asset.status(for: provider)
            return (status?.state ?? .notStarted, status?.version ?? 0)
        }

        func execute(version: Int16, action: () async throws -> ProviderCompletion?) async throws -> Bool {
            let completion: ProviderCompletion?
            let failure: String?
            do {
                completion = try await action()
                failure = nil
            } catch {
                completion = nil
                if let message = (error as? FilenFotoError)?.errorDescription {
                    failure = String(localized: message)
                } else {
                    failure = error.localizedDescription
                }
            }

            try await withTemporaryManagedObjectContext(id, manager: manager) { asset, context in
                let status = asset.status(for: provider) ?? ProviderStatus(context: context)
                status.parentAsset = asset
                status.provider = provider
                status.state = failure == nil ? .succeded : .failed
                status.failureMessage = failure
                if failure == nil { status.version = version }
            }
            completion?()
            return failure == nil
        }

        switch state {
        case .notStarted:
            _ = try await execute(version: delegate.version) {
                try await delegate.initiateProtocol(for: workingAsset, supportingPHAsset: supportingPHAsset)
            }
        case .failed:
            _ = try await execute(version: delegate.version) {
                try await delegate.retryFailedActions(for: workingAsset, supportingPHAsset: supportingPHAsset)
            }
        case .succeded:
            guard version < delegate.version else { return }
            for previousVersion in version..<delegate.version {
                let migrated = try await execute(version: previousVersion + 1) {
                    try await delegate.incrementlyMigrate(workingAsset, supportingPHAsset: supportingPHAsset, from: previousVersion)
                }
                guard migrated else { break }
            }
        }
    }
}

private extension FotoAsset {
    func status(for provider: AvailableProvider) -> ProviderStatus? {
        (providerStatuses as? Set<ProviderStatus>)?.first { $0.provider == provider }
    }
}
