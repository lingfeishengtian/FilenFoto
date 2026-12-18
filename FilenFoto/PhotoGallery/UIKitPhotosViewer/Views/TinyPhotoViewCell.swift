//
//  PhotoViewCell.swift
//  FilenFoto
//
//  Created by Hunter Han on 8/23/25.
//

import Foundation
import UIKit

class TinyPhotoViewCell: PhotoViewCell {
    override init(frame: CGRect) {
        super.init(frame: frame)
        imageView.layer.cornerRadius = 6
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
