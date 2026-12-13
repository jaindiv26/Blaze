import CoreGraphics
import Foundation
import libavif
import Nuke
import UIKit

/// Decodes AVIF image payloads via `libavif` (`aom`) directly into 8-bit `CGImage` bitmaps
/// (`rgb.depth = 8`), ensuring 8/10/12-bit AVIF assets render as standard 8-bit images.
internal struct BlazeAVIFImageDecoder: ImageDecoding, Sendable {
    private let scale: CGFloat

    init?(context: ImageDecodingContext) {
        guard context.isCompleted, Self.isAVIFData(context.data) else {
            return nil
        }
        self.scale = CGFloat(context.request.scale)
    }

    init(scale: CGFloat = 1.0) {
        self.scale = scale
    }

    static func isAVIFData(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        return data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return false
            }
            var roData = avifROData(data: baseAddress, size: data.count)
            return avifPeekCompatibleFileType(&roData) == AVIF_TRUE
        }
    }

    static func inspectMetadata(_ data: Data) -> (width: UInt32, height: UInt32, depth: UInt32)? {
        guard !data.isEmpty, let decoder = avifDecoderCreate() else { return nil }
        defer { avifDecoderDestroy(decoder) }

        return data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return nil
            }
            guard avifDecoderSetIOMemory(decoder, baseAddress, data.count) == AVIF_RESULT_OK,
                  avifDecoderParse(decoder) == AVIF_RESULT_OK,
                  avifDecoderNextImage(decoder) == AVIF_RESULT_OK,
                  let avifImagePtr = decoder.pointee.image else {
                return nil
            }
            let img = avifImagePtr.pointee
            return (img.width, img.height, img.depth)
        }
    }

    func decode(_ data: Data) throws -> ImageContainer {
        guard !data.isEmpty else {
            throw ImageDecodingError.unknown
        }

        let (cgImage, orientation) = try Self.decodeTo8BitCGImage(data: data)
        let image = UIImage(cgImage: cgImage, scale: scale, orientation: orientation)
        return ImageContainer(
            image: image,
            type: AssetType("public.avif"),
            isPreview: false
        )
    }

    private static func decodeTo8BitCGImage(data: Data) throws -> (CGImage, UIImage.Orientation) {
        guard let decoder = avifDecoderCreate() else {
            throw ImageDecodingError.unknown
        }
        defer { avifDecoderDestroy(decoder) }

        return try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                throw ImageDecodingError.unknown
            }
            guard avifDecoderSetIOMemory(decoder, baseAddress, data.count) == AVIF_RESULT_OK,
                  avifDecoderParse(decoder) == AVIF_RESULT_OK,
                  avifDecoderNextImage(decoder) == AVIF_RESULT_OK,
                  let avifImagePtr = decoder.pointee.image else {
                throw ImageDecodingError.unknown
            }

            let decodedImage = avifImagePtr.pointee
            guard decodedImage.width > 0, decodedImage.height > 0 else {
                throw ImageDecodingError.unknown
            }

            let hasAlpha = decodedImage.alphaPlane != nil
            var rgb = avifRGBImage()
            avifRGBImageSetDefaults(&rgb, avifImagePtr)
            // Always convert 8/10/12-bit YUV planes down to 8-bit per component RGBA.
            rgb.depth = 8
            rgb.format = AVIF_RGB_FORMAT_RGBA
            rgb.alphaPremultiplied = hasAlpha ? AVIF_TRUE : AVIF_FALSE
            guard avifRGBImageAllocatePixels(&rgb) == AVIF_RESULT_OK else {
                throw ImageDecodingError.unknown
            }
            defer { avifRGBImageFreePixels(&rgb) }

            guard avifImageYUVToRGB(avifImagePtr, &rgb) == AVIF_RESULT_OK,
                  let pixels = rgb.pixels else {
                throw ImageDecodingError.unknown
            }

            let width = Int(rgb.width)
            let height = Int(rgb.height)
            let rowBytes = Int(rgb.rowBytes)
            let byteCount = rowBytes * height
            guard byteCount > 0 else {
                throw ImageDecodingError.unknown
            }

            let pixelData = Data(bytes: pixels, count: byteCount)
            guard let provider = CGDataProvider(data: pixelData as CFData) else {
                throw ImageDecodingError.unknown
            }

            let colorSpace = resolveColorSpace(for: decodedImage)
            let alphaInfo: CGImageAlphaInfo = hasAlpha ? .premultipliedLast : .noneSkipLast
            let bitmapInfo = CGBitmapInfo(rawValue: alphaInfo.rawValue)

            guard let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: rowBytes,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            ) else {
                throw ImageDecodingError.unknown
            }

            return (cgImage, resolveOrientation(for: decodedImage))
        }
    }

    private static func resolveColorSpace(for image: avifImage) -> CGColorSpace {
        if let iccBytes = image.icc.data, image.icc.size > 0 {
            let iccData = Data(bytes: iccBytes, count: image.icc.size)
            if let iccSpace = CGColorSpace(iccData: iccData as CFData) {
                return iccSpace
            }
        }

        switch (Int(image.colorPrimaries), Int(image.transferCharacteristics)) {
        case (AVIF_COLOR_PRIMARIES_SMPTE432, _):
            return CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        case (AVIF_COLOR_PRIMARIES_BT2020, _):
            return CGColorSpace(name: CGColorSpace.itur_2020) ?? CGColorSpaceCreateDeviceRGB()
        case (AVIF_COLOR_PRIMARIES_BT709, AVIF_TRANSFER_CHARACTERISTICS_BT709):
            return CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
        default:
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }
    }

    private static func resolveOrientation(for image: avifImage) -> UIImage.Orientation {
        let hasRotation = (image.transformFlags & UInt32(AVIF_TRANSFORM_IROT.rawValue)) != 0
        let hasMirror = (image.transformFlags & UInt32(AVIF_TRANSFORM_IMIR.rawValue)) != 0
        let angle = hasRotation ? (image.irot.angle % 4) : 0

        if !hasMirror {
            switch angle {
            case 1: return .left
            case 2: return .down
            case 3: return .right
            default: return .up
            }
        }

        // ISO/IEC 23008-12: irot (angle * 90 CCW) is applied before imir (axis 0 = vertical axis / top-bottom flip, axis 1 = horizontal axis / left-right flip).
        let isVerticalAxisMirror = image.imir.axis == 0
        switch (angle, isVerticalAxisMirror) {
        case (0, true): return .upMirrored
        case (0, false): return .downMirrored
        case (1, true): return .rightMirrored
        case (1, false): return .leftMirrored
        case (2, true): return .downMirrored
        case (2, false): return .upMirrored
        case (3, true): return .leftMirrored
        case (3, false): return .rightMirrored
        default: return .upMirrored
        }
    }
}
