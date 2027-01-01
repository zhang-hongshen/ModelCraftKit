//
//  StableDiffusionImage.swift
//  Cedar
//
//  Created by Hongshen on 18/4/26.
//

import CoreGraphics
import Foundation
import MLX

/// Conversion utilities for moving between `MLXArray` and `CGImage`.
struct StableDiffusionImage {

    let data: MLXArray

    /// Create an Image from a MLXArray with ndim == 3
    init(_ data: MLXArray) {
        precondition(data.ndim == 3)
        self.data = data
    }

    /// Convert the image data to a CGImage
    func asCGImage() -> CGImage {
        var raster = data

        // we need 4 bytes per pixel
        if data.dim(-1) == 3 {
            raster = padded(raster, widths: [0, 0, [0, 1]])
        }

        class DataHolder {
            var data: Data
            init(_ data: Data) {
                self.data = data
            }
        }

        let holder = DataHolder(raster.asData(access: .copy).data)

        let payload = Unmanaged.passRetained(holder).toOpaque()
        func release(payload: UnsafeMutableRawPointer?, data: UnsafeMutableRawPointer?) {
            Unmanaged<DataHolder>.fromOpaque(payload!).release()
        }

        return holder.data.withUnsafeMutableBytes { ptr in
            let (H, W, C) = raster.shape3
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!

            let context = CGContext(
                data: ptr.baseAddress, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * C,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                    | CGBitmapInfo.byteOrder32Big.rawValue, releaseCallback: release,
                releaseInfo: payload)!
            return context.makeImage()!
        }
    }

}
