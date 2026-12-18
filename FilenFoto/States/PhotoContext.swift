//
//  PhotoContext.swift
//  FilenFoto
//
//  Created by Hunter Han on 8/31/25.
//

import Foundation
import UIKit
import os

class PhotoContext: ObservableObject {
    private let defaults: FFDefaults?
    private static let logger = Logger(subsystem: "com.hunterhan.FilenFoto", category: "PhotoContext")
    
    @Published var filenClient: FilenClient? = nil {
        didSet {
            if let client = filenClient {
                defaults?.filenAuthData = client.exportCredentials()
            }
        }
    }
    
    @Published var rootPhotoDirectory: UUID? = nil {
        didSet {
            if let directory = rootPhotoDirectory {
                defaults?.rootFolderUUID = directory.uuidString
            }
        }
    }
    
    @Published var errorMessages: [String] = []

    init(defaults: FFDefaults? = nil) {
        self.defaults = defaults
        rootPhotoDirectory = defaults?.rootFolderUUID.flatMap(UUID.init(uuidString:))
        if let authData = defaults?.filenAuthData {
            do {
                filenClient = try clientFromCredentials(clientCredentials: authData)
            } catch {
                Self.logger.warning("Failed to create FilenClient from stored credentials: \(error.localizedDescription)")
            }
        }
    }
    
    func report(error: FilenClientError) {
        self.report(error.errorDescription ?? "Unknown error")
    }
    
    func report(_ errorString: String) {
        DispatchQueue.main.async {
            self.errorMessages.append(errorString)
        }
    }
}
