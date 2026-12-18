//
//  YUV+Reader.swift
//  FilenFoto
//
//  Created by Hunter Han on 9/24/25.
//

import Foundation
import Accelerate


/// Read an I420 (YUV420 planar: Y, Cb, Cr) raw file and convert to CGImage. The contents of the function run an unsafe operation where memory
/// is manually allocated. However, the memory will be automatically freed by the CGImage on deinit.
/// - Parameters:
///   - url: file URL of raw I420 data
///   - width: image width
///   - height: image height
/// - Returns: UIImage (nil on error)
func cgImageFromI420File(url: URL, width: Int, height: Int) -> CGImage? {
    guard width > 0, height > 0, width.isMultiple(of: 2), height.isMultiple(of: 2),
          width <= Int.max / 4 / height,
          let raw = try? Data(contentsOf: url),
          raw.count >= width * height * 3 / 2 else { return nil }

    // Pixel range (full range 0–255)
    var pixelRange = ImageUtilitiesConstants.YUV420P_PIXEL_RANGE

    // Generate conversion info
    var conversionInfo = vImage_YpCbCrToARGB()
    var err = vImageConvert_YpCbCrToARGB_GenerateConversion(
        kvImage_YpCbCrToARGBMatrix_ITU_R_601_4,
        &pixelRange,
        &conversionInfo,
        kvImage420Yp8_Cb8_Cr8,
        kvImageARGB8888,
        vImage_Flags(kvImageNoFlags)
    )

    guard err == kvImageNoError else { return nil }

    // Destination ARGB buffer
    var destARGB: vImage_Buffer = {
        let rowBytes = width * 4
        let data = UnsafeMutableRawPointer.allocate(
            byteCount: rowBytes * height,
            alignment: ImageUtilitiesConstants.ARGB_BYTE_ALIGNMENT
        )
        return vImage_Buffer(
            data: data,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: rowBytes
        )
    }()

    // vImage borrows all three planes only for the duration of withUnsafeBytes.
    err = raw.withUnsafeBytes { bytes in
        let base = UnsafeMutableRawPointer(mutating: bytes.baseAddress!)
        func plane(offset: Int, columns: Int, rows: Int) -> vImage_Buffer {
            vImage_Buffer(data: base.advanced(by: offset), height: vImagePixelCount(rows),
                          width: vImagePixelCount(columns), rowBytes: columns)
        }
        let pixels = width * height
        var y = plane(offset: 0, columns: width, rows: height)
        var cb = plane(offset: pixels, columns: width / 2, rows: height / 2)
        var cr = plane(offset: pixels + pixels / 4, columns: width / 2, rows: height / 2)
        return vImageConvert_420Yp8_Cb8_Cr8ToARGB8888(
            &y, &cb, &cr, &destARGB, &conversionInfo, nil, 255, vImage_Flags(kvImageNoFlags)
        )
    }
    guard err == kvImageNoError else {
        destARGB.data.deallocate()
        return nil
    }
    return makeCGImage(from: destARGB)
}

// Wrap vImage_Buffer directly into a CGImage, skipping the process of re-processing the image as it has already been done during conversion to ARGB
fileprivate func makeCGImage(from buffer: vImage_Buffer) -> CGImage? {
    let width = Int(buffer.width)
    let height = Int(buffer.height)
    let rowBytes = buffer.rowBytes

    guard let data = buffer.data else { return nil }

    guard let provider = CGDataProvider(
        dataInfo: nil,
        data: data,
        size: rowBytes * height,
        releaseData: { _, pointer, _ in
            // Release the memory because CGImage (via CGDataProvider) takes ownership of the buffer
            // and will call this release function when it is deallocated.
            pointer.deallocate()
        }) else {
        data.deallocate()
        return nil
    }

    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: rowBytes,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    )
}
