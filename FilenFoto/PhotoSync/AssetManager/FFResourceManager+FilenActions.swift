//
//  FFResourceManager+FilenActions.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/21/25.
//

import Foundation

protocol SyncRemote: Sendable {
    func listDir(dirUuid: String) async throws -> ListDir
    func createDirInDir(parentUuid: String, name: String) async throws -> Directory
    func uploadFileFromPath(dirUuid: String, filePath: String, fileName: String) async throws -> RemoteFile
    func downloadFileToPath(fileUuid: String, path: String) async throws
    func deleteFile(fileUuid: String) async throws
}

extension FilenClient: SyncRemote {}

extension FFResourceManager {
    private struct Intent {
        let uuid: UUID
        let file: UUID?
        let hash: Data?
        let deleting: Bool

        init(_ resource: RemoteResource) throws {
            guard let uuid = resource.uuid else { throw FilenFotoError.invalidFile }
            self.uuid = uuid
            file = resource.filenUuid
            hash = resource.fileHashBinary
            deleting = resource.isMarkedForDeletion
        }
    }

    private func resourceFolder(for id: FFObjectID<FotoAsset>, client: any SyncRemote, initial: Bool) async throws -> UUID {
        let (uuid, folder) = try checkpoint(id) { asset, _ in (asset.uuid, asset.filenResourceFolderUuid) }
        if let folder { return folder }
        guard let name = uuid?.uuidString else { throw FilenFotoError.invalidFile }
        let root = try session.unwrappedRootFolderDirectory().uuidString
        let matches = initial ? [] : try await client.listDir(dirUuid: root).directories.filter { $0.name == name }
        guard matches.count <= 1 else { throw SyncError.ambiguousRemote }
        let directory: Directory
        if let match = matches.first {
            directory = match
        } else {
            directory = try await client.createDirInDir(parentUuid: root, name: name)
        }
        guard let folder = UUID(uuidString: directory.uuid), directory.name == name else {
            throw SyncError.ambiguousRemote
        }
        try checkpoint(id) { asset, _ in asset.filenResourceFolderUuid = folder }
        return folder
    }

    // A lost upload reply leaves the local Filen UUID empty. A name alone is
    // insufficient proof of ownership, especially when the next step is deletion.
    private func recover(_ intent: Intent, files: [RemoteFile], client: any SyncRemote, in folder: URL) async throws -> UUID? {
        if let file = intent.file { return file }
        let matches = files.filter { $0.name == intent.uuid.uuidString }
        guard let match = matches.first else { return nil }
        guard matches.count == 1, let uuid = UUID(uuidString: match.uuid), let hash = intent.hash else {
            throw SyncError.ambiguousRemote
        }
        let temporary = folder.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await client.downloadFileToPath(fileUuid: match.uuid, path: temporary.path)
        guard Data(try FileManager.getSHA256(forFile: temporary)) == hash else { throw SyncError.ambiguousRemote }
        return uuid
    }

    func syncResources(in folder: URL, for id: FFObjectID<FotoAsset>, initial: Bool = false,
                       checkRevision: () throws -> Void = {}) async throws {
        let intents = try checkpoint(id) { asset, _ in try asset.remoteResourcesArray.map(Intent.init) }
        let active = intents.filter { !$0.deleting }
        guard !active.isEmpty else { throw FilenFotoError.missingResources }
        try checkRevision()
        let client = try syncClient()
        let parent = try await resourceFolder(for: id, client: client, initial: initial)
        let files = initial ? [] : try await client.listDir(dirUuid: parent.uuidString).files
        let listed = Set(files.compactMap { UUID(uuidString: $0.uuid) })
        let obsolete = intents.filter(\.deleting)
        if !obsolete.isEmpty {
            // A previous pass may have committed some replacements. Never remove
            // the old generation if those confirmed files have since gone missing.
            guard active.compactMap(\.file).allSatisfy(listed.contains) else {
                throw FilenFotoError.remoteResourceNotFoundInFilen
            }
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for intent in active where intent.file == nil {
            try checkRevision()
            let file: UUID
            if let recovered = try await recover(intent, files: files, client: client, in: folder) {
                file = recovered
            } else {
                let url = folder.appending(path: intent.uuid.uuidString)
                guard let size = FileManager.default.sizeOfFile(at: url), size >= 0,
                      Data(try FileManager.getSHA256(forFile: url)) == intent.hash else {
                    throw FilenFotoError.invalidFile
                }
                let uploaded = try await client.uploadFileFromPath(
                    dirUuid: parent.uuidString, filePath: url.path, fileName: intent.uuid.uuidString
                )
                guard let uuid = UUID(uuidString: uploaded.uuid), uploaded.name == intent.uuid.uuidString,
                      uploaded.size == UInt64(size) else { throw SyncError.ambiguousRemote }
                file = uuid
            }
            try checkpoint(id) { asset, _ in
                guard let row = asset.remoteResourcesArray.first(where: { $0.uuid == intent.uuid }),
                      row.fileHashBinary == intent.hash else { throw FilenFotoError.coreDataContext }
                row.filenUuid = file
            }
        }
        for intent in obsolete {
            let file = try await recover(intent, files: files, client: client, in: folder)
            // Bind an ambiguous, superseded upload to its verified Filen ID
            // before deleting it. A retry must target this exact file only.
            try checkpoint(id) { asset, _ in
                let rows = asset.remoteResourcesArray
                let current = rows.filter { !$0.isMarkedForDeletion }
                guard !current.isEmpty, current.allSatisfy({ $0.filenUuid != nil && $0.filenUuid != file }),
                      let row = rows.first(where: { $0.uuid == intent.uuid }),
                      row.isMarkedForDeletion, row.filenUuid == intent.file else {
                    throw FilenFotoError.coreDataContext
                }
                row.filenUuid = file
            }
            try checkRevision()
            if let file, listed.contains(file) {
                try await client.deleteFile(fileUuid: file.uuidString)
            }
            // Absence from a successful listing also acknowledges a prior delete
            // whose reply was lost. Never sweep other entries in the folder.
            try checkpoint(id) { asset, context in
                guard let row = asset.remoteResourcesArray.first(where: { $0.uuid == intent.uuid }),
                      row.isMarkedForDeletion, row.filenUuid == file else {
                    throw FilenFotoError.coreDataContext
                }
                row.filenUuid = nil
                context.delete(row)
            }
            try? FileManager.default.removeItem(at: folder.appending(path: intent.uuid.uuidString))
        }
    }

    func filenDownload(resource: WorkingResource, toLocalFolder workingDirectory: URL, cancellable: Bool) async throws {
        let filenClient = try session.unwrappedFilenClient()

        let destinationFilePath = resource.fileURL(in: workingDirectory)

        guard let filenUuid = resource.filenUuid else {
            throw FilenFotoError.remoteResourceNotFoundInFilen
        }

        if cancellable {
            try await filenClient.cancellableDownloadFileToPath(fileUuid: filenUuid.uuidString, path: destinationFilePath.path())
        } else {
            try await filenClient.downloadFileToPath(fileUuid: filenUuid.uuidString, path: destinationFilePath.path())
        }
    }

    func cancelDownload(resource: WorkingResource) throws {
        let filenClient = try session.unwrappedFilenClient()

        if let filenUuid = resource.filenUuid {
            filenClient.cancelDownload(uuid: filenUuid.uuidString)
        }
    }
}
