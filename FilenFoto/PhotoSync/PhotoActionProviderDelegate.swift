//
//  PhotoActionProviderDelegate.swift
//  FilenFoto
//

enum ProviderOperation: Equatable, Sendable {
    case generate
    case migrate(from: Int16)
}

enum ProviderOutput: Sendable {
    case unchanged
    case thumbnail(PreparedThumbnail)
    case placemark(PlacemarkFields?)
}

protocol PhotoActionProviderDelegate: Actor {
    nonisolated var version: Int16 { get }

    /// Prepare a new output or migrate one implementation version.
    /// The runner publishes the output only if its source revision is still current.
    func prepare(_ operation: ProviderOperation, for workingAsset: WorkingSetFotoAsset,
                 metadata: PhotoMetadata) async throws -> ProviderOutput
}
