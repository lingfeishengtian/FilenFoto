//
//  FFDisplayableImage.swift
//  FilenFoto
//
//  Created by Hunter Han on 10/5/25.
//

import Foundation
import UIKit
import os

protocol ViewWithImage: UIView {
    var image: UIImage? { get }
}

extension UIImageView: ViewWithImage {}

protocol FFDisplayableImage: ViewWithImage {
    var workingAsset: WorkingSetFotoAsset { get }
    var onImageChanged: (() -> Void)? { get set }
    func updateThumbnail(_ asset: GalleryAssetSnapshot?, using loader: GalleryThumbnailLoader)
}

class FFImage: UIImageView, FFDisplayableImage {
    var workingAsset: WorkingSetFotoAsset
    private var loadTask: Task<Void, Never>?
    private let thumbnail = GalleryThumbnailBinding()
    private var hasFullImage = false
    var onImageChanged: (() -> Void)?
    let logger = Logger(subsystem: "com.hunterhan.FilenFoto", category: "FFImage")
    
    init(workingAsset: WorkingSetFotoAsset) {
        self.workingAsset = workingAsset
        super.init(image: nil)
        
        loadTask = Task.detached(priority: .background) { [weak self] in
            guard let imageResource = try? await workingAsset.imageResource(cancellable: true), let uiImage = UIImage(contentsOfFile: imageResource.path()) else {
                return
            }
            
            // Load full size image contents from background thread so main thread doesnt freeze
            uiImage.prepareForDisplay { [weak self] loadedImage in
                Task { @MainActor in
                    guard let self, let loadedImage else { return }
                    self.hasFullImage = true
                    self.thumbnail.cancel()
                    self.image = loadedImage
                    self.onImageChanged?()
                }
            }
        }
    }
    
    func updateThumbnail(_ asset: GalleryAssetSnapshot?, using loader: GalleryThumbnailLoader) {
        guard !hasFullImage else { return }
        thumbnail.update(asset, using: loader) { [weak self] in
            self?.image = $0
            self?.onImageChanged?()
        }
    }

    deinit { loadTask?.cancel() }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
