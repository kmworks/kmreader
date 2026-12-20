import Accelerate
import CoreGraphics
import CoreImage
import CoreML
import Foundation

nonisolated enum MangaInferenceUtilities {
  static func prediction(_ model: MLModel, inputs: [String: MLMultiArray]) throws -> MLFeatureProvider {
    let values = inputs.mapValues { MLFeatureValue(multiArray: $0) }
    return try model.prediction(from: try MLDictionaryFeatureProvider(dictionary: values))
  }

  static func flatValues(_ array: MLMultiArray) throws -> [Float] {
    switch array.dataType {
    case .float32:
      let pointer = array.dataPointer.bindMemory(to: Float32.self, capacity: array.count)
      return Array(UnsafeBufferPointer(start: pointer, count: array.count))
    case .float16:
      // Float16 is unavailable on Intel macOS, so convert the raw half data
      // through vImage instead of binding the pointer.
      var values = [Float](repeating: 0, count: array.count)
      let conversionError = values.withUnsafeMutableBytes { destination -> vImage_Error in
        var sourceBuffer = vImage_Buffer(
          data: array.dataPointer,
          height: 1,
          width: vImagePixelCount(array.count),
          rowBytes: array.count * 2
        )
        var destinationBuffer = vImage_Buffer(
          data: destination.baseAddress,
          height: 1,
          width: vImagePixelCount(array.count),
          rowBytes: array.count * MemoryLayout<Float>.stride
        )
        return vImageConvert_Planar16FtoPlanarF(
          &sourceBuffer, &destinationBuffer, vImage_Flags(kvImageNoFlags))
      }
      guard conversionError == kvImageNoError else {
        throw MangaTranslationFailure.inference
      }
      return values
    default:
      throw MangaTranslationFailure.inference
    }
  }

  static func argmax(_ array: MLMultiArray) throws -> (index: Int, nonfinite: Int) {
    let count = array.count
    guard count > 0 else { throw MangaTranslationFailure.inference }
    switch array.dataType {
    case .float32:
      let pointer = array.dataPointer.bindMemory(to: Float32.self, capacity: count)
      return argmax(UnsafeBufferPointer(start: pointer, count: count))
    case .float16:
      let values = try flatValues(array)
      return values.withUnsafeBufferPointer { argmax($0) }
    default:
      throw MangaTranslationFailure.inference
    }
  }

  private static func argmax(_ values: UnsafeBufferPointer<Float>) -> (index: Int, nonfinite: Int) {
    var bestIndex = 0
    var bestValue = -Float.greatestFiniteMagnitude
    var nonfinite = 0
    for index in 0..<values.count {
      let value = values[index]
      if !value.isFinite { nonfinite += 1 }
      if value > bestValue {
        bestValue = value
        bestIndex = index
      }
    }
    return (bestIndex, nonfinite)
  }

  static func detectorDisplaySize(
    for image: CGImage,
    rotation: ReaderRotation,
    cropRect: CGRect?,
    splitMode: PageSplitMode
  ) -> CGSize {
    let imageSize = rotation.rotatedSize(CGSize(width: image.width, height: image.height))
    var displaySize = cropRect?.size ?? imageSize
    if splitMode != .none {
      displaySize.width /= 2
    }
    return displaySize
  }

  static func region(
    id: Int,
    label: Int,
    score: Float,
    sourceBox: CGRect,
    descriptor: ModelPackageLabel,
    image: CGImage,
    splitMode: PageSplitMode,
    rotation: ReaderRotation,
    cropRect: CGRect?,
    displaySize: CGSize
  ) -> MangaTextRegion? {
    let box = PreparedReaderPageGeometry.normalizedRect(
      for: sourceBox,
      in: image,
      splitMode: splitMode,
      rotation: rotation,
      cropRect: cropRect
    )
    guard PreparedReaderPageGeometry.isVisible(box) else { return nil }
    let orientation =
      descriptor.orientation.flatMap { MangaTextOrientation(rawValue: $0) }
      ?? .infer(from: box, displaySize: displaySize)
    return MangaTextRegion(
      id: id,
      label: label,
      score: score,
      sourceBox: sourceBox,
      box: box,
      text: "",
      translatedText: nil,
      orientation: orientation
    )
  }

  static func finalizeDetections(regions: [MangaTextRegion], highestScore: Float) -> [MangaTextRegion] {
    var kept: [MangaTextRegion] = []
    for region in regions.sorted(by: { $0.score > $1.score }) {
      // Suppression stays label-aware so multi-class detectors keep
      // overlapping boxes of different classes; single-class models emit
      // label 0 throughout, which collapses the comparison to always-true.
      if kept.contains(where: {
        $0.label == region.label
          && intersectionOverUnion($0.sourceBox, region.sourceBox) >= suppressionIoU
      }) {
        continue
      }
      kept.append(region)
    }
    let renumbered = kept.enumerated().map {
      MangaTextRegion(
        id: $0.offset,
        label: $0.element.label,
        score: $0.element.score,
        sourceBox: $0.element.sourceBox,
        box: $0.element.box,
        text: $0.element.text,
        translatedText: $0.element.translatedText,
        orientation: $0.element.orientation
      )
    }
    AppLogger(.reader).info(
      "Manga detection: \(renumbered.count) regions, highestScore=\(String(format: "%.3f", highestScore))"
    )
    return renumbered
  }

  private static let suppressionIoU: CGFloat = 0.7

  private static func intersectionOverUnion(_ first: CGRect, _ second: CGRect) -> CGFloat {
    let intersection = first.intersection(second)
    let intersectionArea = intersection.width * intersection.height
    guard intersectionArea > 0 else { return 0 }
    return intersectionArea / (first.width * first.height + second.width * second.height - intersectionArea)
  }

  static func cropImage(_ image: CGImage, normalizedRect: CGRect) throws -> CGImage {
    let width = CGFloat(image.width)
    let height = CGFloat(image.height)
    let left = max(0, floor(normalizedRect.minX * width))
    let top = max(0, floor(normalizedRect.minY * height))
    let right = min(width, ceil(normalizedRect.maxX * width))
    let bottom = min(height, ceil(normalizedRect.maxY * height))
    guard right > left, bottom > top else {
      throw MangaTranslationFailure.inference
    }
    let rect = CGRect(x: left, y: top, width: right - left, height: bottom - top)
    guard let crop = image.cropping(to: rect) else {
      throw MangaTranslationFailure.inference
    }
    return crop
  }

  // Crops are cut from the unrotated source image; bring them into
  // reading orientation first. Vertical columns must stay as-is: the
  // recognizer reads upright vertical text natively, and de-rotating
  // turns every glyph sideways, which it cannot read at all.
  static func readingOrientation(
    _ image: CGImage,
    pageRotation: ReaderRotation,
    context: CIContext
  ) throws -> CGImage {
    let clockwiseDegrees: Int
    switch pageRotation {
    case .none: clockwiseDegrees = 0
    case .degrees90: clockwiseDegrees = 90
    case .degrees180: clockwiseDegrees = 180
    case .degrees270: clockwiseDegrees = 270
    }
    guard clockwiseDegrees != 0 else { return image }
    let exifOrientation: Int32
    switch clockwiseDegrees {
    case 90: exifOrientation = 6
    case 180: exifOrientation = 3
    case 270: exifOrientation = 8
    default: throw MangaTranslationFailure.inference
    }
    let oriented = CIImage(cgImage: image).oriented(forExifOrientation: exifOrientation)
    guard let result = context.createCGImage(oriented, from: oriented.extent) else {
      throw MangaTranslationFailure.inference
    }
    return result
  }

  static func pixelValues(_ image: CGImage, width: Int, height: Int, normalize: Bool) throws -> MLMultiArray {
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
    try bytes.withUnsafeMutableBytes { buffer in
      guard
        let context = CGContext(
          data: buffer.baseAddress,
          width: width,
          height: height,
          bitsPerComponent: 8,
          bytesPerRow: width * 4,
          space: colorSpace,
          bitmapInfo: bitmapInfo
        )
      else {
        throw MangaTranslationFailure.inference
      }
      context.interpolationQuality = .high
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return try chwFloatArray(bytes: bytes, width: width, height: height, normalize: normalize)
  }

  // The mobile OCR model was trained on aspect-preserved crops letterboxed onto
  // a white canvas; stretching would distort glyph proportions it relies on.
  // Resampling is done by hand: CoreGraphics scaling maps pixel centers
  // differently from the bilinear resize the model was trained with, and the
  // sub-pixel shift measurably flips glyphs.
  static func pixelValuesLetterbox(_ image: CGImage, size: Int) throws -> MLMultiArray {
    let sourceBytes = try rasterize(image)
    let scale = min(CGFloat(size) / CGFloat(image.width), CGFloat(size) / CGFloat(image.height))
    let drawnWidth = max(1, Int(CGFloat(image.width) * scale))
    let drawnHeight = max(1, Int(CGFloat(image.height) * scale))
    let resampled = bilinearResample(
      sourceBytes,
      sourceWidth: image.width,
      sourceHeight: image.height,
      targetWidth: drawnWidth,
      targetHeight: drawnHeight
    )
    let originX = (size - drawnWidth) / 2
    let originY = (size - drawnHeight) / 2
    var bytes = [UInt8](repeating: 255, count: size * size * 4)
    for y in 0..<drawnHeight {
      for x in 0..<drawnWidth {
        let sourceIndex = (y * drawnWidth + x) * 4
        let destinationIndex = ((originY + y) * size + originX + x) * 4
        for channel in 0..<3 {
          bytes[destinationIndex + channel] = resampled[sourceIndex + channel]
        }
      }
    }
    return try chwFloatArray(bytes: bytes, width: size, height: size, normalize: false)
  }

  // Koharu's RF-DETR letterbox: LongestMaxSize with round-ties-to-even, then
  // top-left placement on a white square canvas; normalization is baked into the graph.
  // Shrinking uses an area (box) filter to match the model's INTER_AREA training resize.
  static func pixelValuesTopLeftLetterbox(_ image: CGImage, size: Int) throws -> MLMultiArray {
    let sourceBytes = try rasterize(image)
    let scale = Double(size) / Double(max(image.width, image.height))
    let drawnWidth = max(1, Int((Double(image.width) * scale).rounded(.toNearestOrEven)))
    let drawnHeight = max(1, Int((Double(image.height) * scale).rounded(.toNearestOrEven)))
    let resampled: [UInt8]
    if drawnWidth == image.width && drawnHeight == image.height {
      resampled = sourceBytes
    } else {
      resampled = resample(
        sourceBytes,
        sourceWidth: image.width,
        sourceHeight: image.height,
        targetWidth: drawnWidth,
        targetHeight: drawnHeight,
        areaWhenShrinking: true
      )
    }
    var bytes = [UInt8](repeating: 255, count: size * size * 4)
    for y in 0..<drawnHeight {
      for x in 0..<drawnWidth {
        let sourceIndex = (y * drawnWidth + x) * 4
        let destinationIndex = (y * size + x) * 4
        for channel in 0..<3 {
          bytes[destinationIndex + channel] = resampled[sourceIndex + channel]
        }
      }
    }
    return try chwFloatArray(bytes: bytes, width: size, height: size, normalize: false)
  }

  static func rasterize(_ image: CGImage) throws -> [UInt8] {
    var bytes = [UInt8](repeating: 255, count: image.width * image.height * 4)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
    try bytes.withUnsafeMutableBytes { buffer in
      guard
        let context = CGContext(
          data: buffer.baseAddress,
          width: image.width,
          height: image.height,
          bitsPerComponent: 8,
          bytesPerRow: image.width * 4,
          space: colorSpace,
          bitmapInfo: bitmapInfo
        )
      else {
        throw MangaTranslationFailure.inference
      }
      context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return bytes
  }

  // Separable triangle-filter resize with the reference coordinate mapping:
  // source center = (dst + 0.5) * ratio, kernel widened by the ratio when
  // shrinking, weights renormalized after edge clamping.
  static func bilinearResample(
    _ source: [UInt8],
    sourceWidth: Int,
    sourceHeight: Int,
    targetWidth: Int,
    targetHeight: Int
  ) -> [UInt8] {
    resample(
      source,
      sourceWidth: sourceWidth,
      sourceHeight: sourceHeight,
      targetWidth: targetWidth,
      targetHeight: targetHeight,
      areaWhenShrinking: false
    )
  }

  // Separable resize with per-axis weight tables computed once (no per-pixel
  // allocations). With `areaWhenShrinking`, axes with ratio > 1 use exact box
  // overlap (OpenCV INTER_AREA); enlarging axes always use the triangle filter.
  static func resample(
    _ source: [UInt8],
    sourceWidth: Int,
    sourceHeight: Int,
    targetWidth: Int,
    targetHeight: Int,
    areaWhenShrinking: Bool
  ) -> [UInt8] {
    let horizontal = resampleTable(
      sourceExtent: sourceWidth, targetExtent: targetWidth, areaWhenShrinking: areaWhenShrinking)
    let vertical = resampleTable(
      sourceExtent: sourceHeight, targetExtent: targetHeight, areaWhenShrinking: areaWhenShrinking)

    var intermediate = [Double](repeating: 0, count: targetWidth * sourceHeight * 3)
    source.withUnsafeBufferPointer { src in
      intermediate.withUnsafeMutableBufferPointer { dst in
        guard let srcBase = src.baseAddress, let dstBase = dst.baseAddress else { return }
        for x in 0..<targetWidth {
          let start = horizontal.starts[x]
          let end = horizontal.starts[x + 1]
          let dstColumn = x * 3
          for y in 0..<sourceHeight {
            let rowBase = y * sourceWidth * 4
            var red = 0.0
            var green = 0.0
            var blue = 0.0
            for entry in start..<end {
              let index = rowBase + horizontal.indices[entry] * 4
              let weight = horizontal.weights[entry]
              red += Double(srcBase[index]) * weight
              green += Double(srcBase[index + 1]) * weight
              blue += Double(srcBase[index + 2]) * weight
            }
            let target = y * targetWidth * 3 + dstColumn
            dstBase[target] = red
            dstBase[target + 1] = green
            dstBase[target + 2] = blue
          }
        }
      }
    }

    var output = [UInt8](repeating: 255, count: targetWidth * targetHeight * 4)
    intermediate.withUnsafeBufferPointer { mid in
      output.withUnsafeMutableBufferPointer { dst in
        guard let midBase = mid.baseAddress, let dstBase = dst.baseAddress else { return }
        for y in 0..<targetHeight {
          let start = vertical.starts[y]
          let end = vertical.starts[y + 1]
          let outRow = y * targetWidth * 4
          for x in 0..<targetWidth {
            let column = x * 3
            var red = 0.0
            var green = 0.0
            var blue = 0.0
            for entry in start..<end {
              let index = vertical.indices[entry] * targetWidth * 3 + column
              let weight = vertical.weights[entry]
              red += midBase[index] * weight
              green += midBase[index + 1] * weight
              blue += midBase[index + 2] * weight
            }
            let target = outRow + x * 4
            dstBase[target] = UInt8(min(255, max(0, red.rounded())))
            dstBase[target + 1] = UInt8(min(255, max(0, green.rounded())))
            dstBase[target + 2] = UInt8(min(255, max(0, blue.rounded())))
          }
        }
      }
    }
    return output
  }

  private static func resampleTable(
    sourceExtent: Int,
    targetExtent: Int,
    areaWhenShrinking: Bool
  ) -> (starts: [Int], indices: [Int], weights: [Double]) {
    let ratio = Double(sourceExtent) / Double(targetExtent)
    var starts: [Int] = [0]
    starts.reserveCapacity(targetExtent + 1)
    var indices: [Int] = []
    var weights: [Double] = []
    for target in 0..<targetExtent {
      if areaWhenShrinking && ratio > 1 {
        let windowStart = Double(target) * ratio
        let windowEnd = Double(target + 1) * ratio
        let first = max(Int(floor(windowStart)), 0)
        let last = min(Int(ceil(windowEnd)), sourceExtent)
        for index in first..<last {
          let overlap = min(windowEnd, Double(index + 1)) - max(windowStart, Double(index))
          guard overlap > 0 else { continue }
          indices.append(index)
          weights.append(overlap / ratio)
        }
      } else {
        let center = (Double(target) + 0.5) * ratio
        let support = max(ratio, 1)
        let first = max(Int(floor(center - support)), 0)
        let last = min(Int(ceil(center + support)), sourceExtent)
        let entryStart = indices.count
        var total = 0.0
        for index in first..<last {
          let distance = abs((Double(index) + 0.5 - center) / support)
          guard distance < 1 else { continue }
          let weight = 1 - distance
          indices.append(index)
          weights.append(weight)
          total += weight
        }
        if total > 0 {
          for entry in entryStart..<indices.count {
            weights[entry] /= total
          }
        } else {
          indices.append(min(max(Int(center), 0), sourceExtent - 1))
          weights.append(1)
        }
      }
      starts.append(indices.count)
    }
    return (starts, indices, weights)
  }

  static func chwFloatArray(
    bytes: [UInt8],
    width: Int,
    height: Int,
    normalize: Bool
  ) throws -> MLMultiArray {
    let array = try MLMultiArray(shape: [1, 3, NSNumber(value: height), NSNumber(value: width)], dataType: .float32)
    let planeSize = width * height
    let pointer = array.dataPointer.bindMemory(to: Float32.self, capacity: planeSize * 3)
    var divisor: Float32 = 255
    var two: Float32 = 2
    var minusOne: Float32 = -1
    bytes.withUnsafeBufferPointer { buffer in
      guard let base = buffer.baseAddress else { return }
      for channel in 0..<3 {
        let plane = pointer.advanced(by: channel * planeSize)
        vDSP_vfltu8(base.advanced(by: channel), 4, plane, 1, vDSP_Length(planeSize))
        vDSP_vsdiv(plane, 1, &divisor, plane, 1, vDSP_Length(planeSize))
        if normalize {
          vDSP_vsmsa(plane, 1, &two, &minusOne, plane, 1, vDSP_Length(planeSize))
        }
      }
    }
    return array
  }
}
