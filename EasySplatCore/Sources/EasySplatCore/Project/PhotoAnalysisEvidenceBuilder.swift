import CoreGraphics
import CryptoKit
import Foundation

struct PhotoAnalysisMeasurements: Equatable, Sendable {
    let spatialDescriptor: [UInt8]
    let qualityBucket: UInt8
    let dHash: UInt64
    let proxyPixelWidth: Int
    let proxyPixelHeight: Int
    let proxyPixelSHA256: String
    let analysisRecipeVersion: Int
    let analysisRecipeSHA256: String

    func evidence(sourceSHA256: String) -> PhotoAnalysisEvidence {
        PhotoAnalysisEvidence(
            sourceSHA256: sourceSHA256,
            spatialDescriptor: spatialDescriptor,
            qualityBucket: qualityBucket,
            dHash: dHash,
            proxyPixelWidth: proxyPixelWidth,
            proxyPixelHeight: proxyPixelHeight,
            proxyPixelSHA256: proxyPixelSHA256,
            analysisRecipeVersion: analysisRecipeVersion,
            analysisRecipeSHA256: analysisRecipeSHA256
        )
    }
}

enum PhotoAnalysisEvidenceBuilder {
    enum Error: Swift.Error, Equatable {
        case invalidSourceSHA256
        case invalidImageDimensions
        case renderFailed
    }

    static let recipeVersion = PhotoAnalysisEvidence.currentRecipeVersion
    static let recipeSHA256 = PhotoAnalysisEvidence.currentRecipeSHA256

    static func build(
        sourceSHA256: String,
        orientedImage: CGImage
    ) throws -> PhotoAnalysisEvidence {
        guard isLowercaseSHA256(sourceSHA256) else { throw Error.invalidSourceSHA256 }
        return try measure(orientedImage: orientedImage).evidence(sourceSHA256: sourceSHA256)
    }

    static func measure(orientedImage: CGImage) throws -> PhotoAnalysisMeasurements {
        guard orientedImage.width > 0, orientedImage.height > 0 else {
            throw Error.invalidImageDimensions
        }

        let maximumDimension = 256
        let sourceMaximum = max(orientedImage.width, orientedImage.height)
        let width = max(
            1,
            Int((Double(orientedImage.width) * Double(maximumDimension)
                / Double(sourceMaximum)).rounded())
        )
        let height = max(
            1,
            Int((Double(orientedImage.height) * Double(maximumDimension)
                / Double(sourceMaximum)).rounded())
        )
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        let madeImage = pixels.withUnsafeMutableBytes { bytes -> CGImage? in
            guard let context = CGContext(
                data: bytes.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
                    | CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return nil
            }
            context.interpolationQuality = .high
            context.draw(
                orientedImage,
                in: CGRect(x: 0, y: 0, width: width, height: height)
            )
            return context.makeImage()
        }
        guard let normalizedImage = madeImage else { throw Error.renderFailed }

        let grid = colorGrid(pixels, width: width, height: height)
        let lumaMean = grid.luma.reduce(0, +) / grid.luma.count
        let lumaMAD = grid.luma.reduce(0) { $0 + abs($1 - lumaMean) } / grid.luma.count
        let normalizationScale = max(8, lumaMAD)
        func normalized(_ value: Int) -> UInt8 {
            quantizedByte(128 + (value - lumaMean) * 64 / normalizationScale)
        }

        let gradients = gradientDescriptor(luma: grid.pixels, width: width, height: height)
        var descriptor = grid.luma.map(normalized)
        descriptor.append(contentsOf: grid.chroma)
        descriptor.append(contentsOf: gradients.bins)
        descriptor.append(contentsOf: grid.coarse.map(normalized))
        descriptor.append(aspectBucket(width: width, height: height))
        descriptor.append(quantizedByte(lumaMAD * 4))
        descriptor.append(grid.saturation)
        descriptor.append(gradients.strength)
        guard descriptor.count == PhotoAnalysisEvidence.spatialDescriptorLength else {
            throw Error.renderFailed
        }

        let grayscale = FrameScoring.lumaPixels(cgImage: normalizedImage, width: 64, height: 64)
        let score = FrameScoring.scoreLumaPixels(grayscale, width: 64, height: 64)
        return PhotoAnalysisMeasurements(
            spatialDescriptor: descriptor,
            qualityBucket: qualityBucket(score),
            dHash: score.dHash,
            proxyPixelWidth: width,
            proxyPixelHeight: height,
            proxyPixelSHA256: pixelDigest(pixels: pixels, width: width, height: height),
            analysisRecipeVersion: recipeVersion,
            analysisRecipeSHA256: recipeSHA256
        )
    }

    private struct Mean {
        var sum = 0
        var count = 0
        var value: Int { sum / max(1, count) }

        mutating func add(_ value: Int) {
            sum += value
            count += 1
        }
    }

    private static func colorGrid(_ pixels: [UInt8], width: Int, height: Int)
        -> (pixels: [UInt8], luma: [Int], chroma: [UInt8], coarse: [Int], saturation: UInt8) {
        var luma = [UInt8](repeating: 0, count: width * height)
        var fine = [Mean](repeating: Mean(), count: 8 * 4)
        var chroma = [Mean](repeating: Mean(), count: 4 * 2 * 2)
        var coarse = [Mean](repeating: Mean(), count: 2 * 2)
        var saturation = Mean()

        // All three grids share boundaries. Accumulate pixels directly so partially
        // filled cells keep their original weight and integer rounding.
        for y in 0..<height {
            let row = y * 4 / height
            for x in 0..<width {
                let column = x * 8 / width
                let index = y * width + x
                let offset = index * 4
                let r = pixels[offset], g = pixels[offset + 1], b = pixels[offset + 2]
                let value = lumaChannel(r, g, b)
                luma[index] = quantizedByte(value)
                fine[row * 8 + column].add(value)
                coarse[(row / 2) * 2 + column / 4].add(value)
                let color = chromaChannels(r, g, b)
                let cell = ((row / 2) * 4 + column / 2) * 2
                chroma[cell].add(color.cb)
                chroma[cell + 1].add(color.cr)
                saturation.add(Int(max(r, g, b) - min(r, g, b)))
            }
        }
        return (luma, fine.map(\.value), chroma.map { quantizedByte($0.value) },
                coarse.map(\.value), quantizedByte(saturation.value))
    }

    private static func lumaChannel(_ red: UInt8, _ green: UInt8, _ blue: UInt8) -> Int {
        (77 * Int(red) + 150 * Int(green) + 29 * Int(blue) + 128) >> 8
    }

    private static func chromaChannels(
        _ red: UInt8,
        _ green: UInt8,
        _ blue: UInt8
    ) -> (cb: Int, cr: Int) {
        let r = Int(red)
        let g = Int(green)
        let b = Int(blue)
        return (
            128 + ((-43 * r - 85 * g + 128 * b + 128) >> 8),
            128 + ((128 * r - 107 * g - 21 * b + 128) >> 8)
        )
    }

    private static func gradientDescriptor(
        luma: [UInt8],
        width: Int,
        height: Int
    ) -> (bins: [UInt8], strength: UInt8) {
        guard width > 2, height > 2 else { return ([UInt8](repeating: 0, count: 8), 0) }
        var bins = [Int64](repeating: 0, count: 8)
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let dx = Int(luma[y * width + x + 1]) - Int(luma[y * width + x - 1])
                let dy = Int(luma[(y + 1) * width + x]) - Int(luma[(y - 1) * width + x])
                let absoluteX = abs(dx)
                let absoluteY = abs(dy)
                let direction: Int
                if absoluteX > absoluteY * 2 {
                    direction = 0
                } else if absoluteY > absoluteX * 2 {
                    direction = 1
                } else {
                    direction = (dx >= 0) == (dy >= 0) ? 2 : 3
                }
                let region = x < width / 2 ? 0 : 1
                bins[region * 4 + direction] += Int64(absoluteX + absoluteY)
            }
        }
        var output: [UInt8] = []
        output.reserveCapacity(8)
        for region in 0..<2 {
            let start = region * 4
            let total = max(1, bins[start..<(start + 4)].reduce(0, +))
            for direction in 0..<4 {
                output.append(quantizedByte(Int(bins[start + direction] * 255 / total)))
            }
        }
        let sampleCount = (width - 2) * (height - 2)
        return (output, quantizedByte(Int(bins.reduce(0, +)) / sampleCount))
    }

    private static func aspectBucket(width: Int, height: Int) -> UInt8 {
        let extent = max(width, height)
        return quantizedByte(128 + (width - height) * 127 / max(1, extent))
    }


    private static func qualityBucket(_ score: FrameScore) -> UInt8 {
        let sharpness = min(180, Int(log2(max(0, score.laplacianScore) + 1) * 18))
        let localContrast = min(50, Int(max(0, score.blurScore) * 2))
        let exposurePenalty = Int(abs(score.brightness - 0.45) * 120)
        let clippingPenalty = Int(max(0, score.clippedFraction) * 150)
        let darknessPenalty = score.brightness < 0.05 ? 40 : 0
        return quantizedByte(
            40 + sharpness + localContrast - exposurePenalty - clippingPenalty - darknessPenalty
        )
    }

    private static func pixelDigest(
        pixels: [UInt8],
        width: Int,
        height: Int
    ) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("EasySplat oriented photo proxy pixels v1".utf8))
        for value in [width, height] {
            var encoded = UInt64(value).bigEndian
            withUnsafeBytes(of: &encoded) { hasher.update(bufferPointer: $0) }
        }
        pixels.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func quantizedByte(_ value: Int) -> UInt8 {
        UInt8(clamping: value)
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.count == 64
            && value == value.lowercased()
            && value.allSatisfy { $0.isHexDigit }
    }
}
