import CoreData
import Foundation

extension PhotoSyncController {
    func runProviders(for workingAsset: WorkingSetFotoAsset, source: PhotoSource,
                      manager: FFCoreDataManager, providers: PhotoSyncProviders) async {
        let id = workingAsset.assetID
        let sourceRevision: UUID?
        do {
            sourceRevision = try manager.assetCheckpoint(id) { asset, _ in
                source.metadata.matches(asset) ? asset.sourceRevision : nil
            }
        } catch {
            logger.error("Could not read source revision: \(error)")
            advanceProgress(by: AvailableProvider.totalProgressWeight)
            return
        }

        for provider in AvailableProvider.allCases {
            defer { advanceProgress(by: provider.progressWeight) }
            guard let sourceRevision else { continue }
            let delegate = providers[provider]
            do {
                try await runProvider(provider, version: delegate.version, id: id, source: source,
                                      revision: sourceRevision, manager: manager) { operation in
                    try await delegate.prepare(operation, for: workingAsset, metadata: source.metadata)
                }
            } catch {
                logger.error("Could not finish provider \(provider.rawValue): \(error)")
            }
        }
    }
}

private struct ProviderRunState: Equatable, Sendable {
    let sourceRevision: UUID?
    let state: ProviderState
    let version: Int16

    init(_ status: ProviderStatus) {
        sourceRevision = status.sourceRevision
        state = status.state
        version = status.version
    }
}

func runProvider(_ provider: AvailableProvider, version: Int16, id: FFObjectID<FotoAsset>,
                 source: PhotoSource, revision: UUID, manager: FFCoreDataManager,
                 prepare: (ProviderOperation) async throws -> ProviderOutput) async throws {
    while true {
        let (isCurrent, previous) = try manager.assetCheckpoint(id) { asset, _ in
            let isCurrent = asset.sourceRevision == revision && source.metadata.matches(asset)
            return (isCurrent, asset.status(for: provider).map(ProviderRunState.init))
        }
        guard isCurrent else { return }

        let operation: ProviderOperation
        let targetVersion: Int16
        if let status = previous, status.sourceRevision == revision, status.state == .succeded {
            guard status.version < version else { return }
            operation = .migrate(from: status.version)
            targetVersion = status.version + 1
        } else {
            operation = .generate
            targetVersion = version
        }

        try source.checkRevision()
        let output: ProviderOutput
        let failure: String?
        do {
            output = try await prepare(operation)
            failure = nil
        } catch {
            output = .unchanged
            if let message = (error as? FilenFotoError)?.errorDescription {
                failure = String(localized: message)
            } else {
                failure = error.localizedDescription
            }
        }

        var published = false
        defer {
            if !published, case let .thumbnail(thumbnail) = output {
                try? FileManager.default.removeItem(at: thumbnail.url)
            }
        }

        let (committed, obsoleteFile) = try manager.assetCheckpoint(id) { asset, context -> (Bool, URL?) in
            let existing = asset.status(for: provider)
            guard asset.sourceRevision == revision, source.metadata.matches(asset),
                  existing.map(ProviderRunState.init) == previous else { return (false, nil) }
            try source.checkRevision()

            let status = existing ?? ProviderStatus(context: context)
            status.parentAsset = asset
            status.provider = provider
            status.sourceRevision = revision
            status.state = failure == nil ? .succeded : .failed
            status.failureMessage = failure
            if failure == nil { status.version = targetVersion }

            return (true, try output.publish(on: asset, context: context, sourceRevision: revision))
        }
        published = committed
        if let obsoleteFile {
            try? FileManager.default.removeItem(at: obsoleteFile)
        }
        guard published, failure == nil, targetVersion < version else { return }
    }
}

private extension ProviderOutput {
    func publish(on asset: FotoAsset, context: NSManagedObjectContext, sourceRevision: UUID) throws -> URL? {
        switch self {
        case .unchanged:
            return nil
        case .thumbnail(let thumbnail):
            guard let uuid = asset.uuid else { throw FilenFotoError.coreDataContext }
            let oldFilename = ThumbnailProvider.filename(for: uuid, revision: asset.thumbnailRevision)
            asset.thumbnailRevision = thumbnail.revision
            asset.thumbnailSourceRevision = sourceRevision
            return thumbnail.url.deletingLastPathComponent().appending(path: oldFilename)
        case .placemark(let fields):
            if let existing = asset.placemark { context.delete(existing) }
            if let fields {
                let placemark = FotoPlacemark(context: context)
                fields.apply(to: placemark)
                asset.placemark = placemark
            }
            return nil
        }
    }
}

private extension FotoAsset {
    func status(for provider: AvailableProvider) -> ProviderStatus? {
        (providerStatuses as? Set<ProviderStatus>)?.first { $0.providerIDRaw == provider.rawValue }
    }
}
