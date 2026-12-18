//
//  FFResourceManager+FilenActions.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/21/25.
//

import Foundation

extension FFResourceManager {
    func filenUpload(resource: FFObjectID<RemoteResource>, inCloudFolder filenResourceFolderUuid: String, inLocalFolder workingDirectory: URL) async throws {
        let client = try PhotoContext.shared.unwrappedFilenClient()
        let url = try await withTemporaryManagedObjectContext(resource) { dbResource in
            guard let url = dbResource.fileURL(in: workingDirectory) else { throw FilenFotoError.invalidFile }
            return url
        }
        let file = try await client.uploadFileFromPath(
            dirUuid: filenResourceFolderUuid, filePath: url.path(), fileName: UUID().uuidString
        )
        guard let uuid = UUID(uuidString: file.uuid) else { throw FilenFotoError.invalidFile }
        try await withTemporaryManagedObjectContext(resource) { $0.filenUuid = uuid }
    }

    func filenDelete(resource: FFObjectID<RemoteResource>, inLocalFolder workingDirectory: URL) async throws {
        let (fileID, url) = try await withTemporaryManagedObjectContext(resource) { dbResource in
            (dbResource.filenUuid, dbResource.fileURL(in: workingDirectory))
        }
        if let fileID {
            let client = try PhotoContext.shared.unwrappedFilenClient()
            try await client.deleteFile(fileUuid: fileID.uuidString)
        }
        try await withTemporaryManagedObjectContext(resource) { dbResource, context in
            guard dbResource.filenUuid == fileID, dbResource.isMarkedForDeletion else {
                throw FilenFotoError.coreDataContext
            }
            dbResource.filenUuid = nil
            context.delete(dbResource)
        }
        if let url {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func filenDownload(resource: ReadOnlyNSManagedObject<RemoteResource>, toLocalFolder workingDirectory: URL, cancellable: Bool) async throws {
        let filenClient = try PhotoContext.shared.unwrappedFilenClient()
        
        let destinationFilePath = resource.underlyingObject.fileURL(in: workingDirectory)
        
        guard let destinationFilePath else {
            throw FilenFotoError.invalidFile
        }
        
        guard let filenUuid = resource.filenUuid else {
            throw FilenFotoError.remoteResourceNotFoundInFilen
        }
        
        if cancellable {
            try await filenClient.cancellableDownloadFileToPath(fileUuid: filenUuid.uuidString, path: destinationFilePath.path())
        } else {
            try await filenClient.downloadFileToPath(fileUuid: filenUuid.uuidString, path: destinationFilePath.path())
        }
    }
    
    func cancelDownload(resource: ReadOnlyNSManagedObject<RemoteResource>) throws {
        let filenClient = try PhotoContext.shared.unwrappedFilenClient()
        
        if let filenUuid = resource.filenUuid {
            filenClient.cancelDownload(uuid: filenUuid.uuidString)
        }
    }
}
