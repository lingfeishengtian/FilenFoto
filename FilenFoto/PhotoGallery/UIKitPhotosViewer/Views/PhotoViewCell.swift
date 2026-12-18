//
//  PhotoViewCell.swift
//  FilenFoto
//
//  Created by Hunter Han on 8/23/25.
//

import UIKit

class PhotoViewCell: UICollectionViewCell {
    let imageView = UIImageView()
    let thumbnail = GalleryThumbnailBinding()

    override init(frame: CGRect) {
        super.init(frame: frame)

        contentView.addSubview(imageView)

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        resetThumbnail()
    }

    func resetThumbnail() {
        thumbnail.cancel()
        imageView.image = nil
    }
}
