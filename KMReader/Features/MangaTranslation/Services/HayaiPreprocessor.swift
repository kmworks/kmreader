import Accelerate
import CoreGraphics
import CoreML
import Foundation

/// Host-side NaFlex preprocessing for Hayai OCR: patch routing, bilinear resize,
/// patchify, antialiased SigLIP2 position interpolation, and the index/mask/RoPE
/// tables consumed by the exported prefill graph.
nonisolated struct HayaiPreprocessor: Sendable {
  private static let autoPatchTiers = [128, 192, 256, 384, 512]
  private static let visionDimension = HayaiOCRConfiguration.visionDimension
  private static let ropeDimension = 32
  private static let causalFlowHeads = 8

  let configuration: HayaiOCRConfiguration
  private let positionGrid: [Float]
  private let positionSide: Int
  private let ropeFrequencies: [Float]

  init(configuration: HayaiOCRConfiguration, positionEmbeddingURL: URL) throws {
    guard configuration.isValid else { throw MangaTranslationFailure.modelPreparation }
    let data = try Data(contentsOf: positionEmbeddingURL)
    let stride = MemoryLayout<Float>.stride
    guard data.count > 0, data.count % (Self.visionDimension * stride) == 0 else {
      throw MangaTranslationFailure.modelPreparation
    }
    let table: [Float] = data.withUnsafeBytes { buffer in
      Array(buffer.bindMemory(to: Float.self))
    }
    let rows = table.count / Self.visionDimension
    let side = Int(Double(rows).squareRoot().rounded())
    guard side * side == rows else { throw MangaTranslationFailure.modelPreparation }
    self.configuration = configuration
    positionGrid = table
    positionSide = side
    ropeFrequencies = (0..<(Self.ropeDimension / 2)).map { index in
      Float(1.0 / pow(10000.0, Double(2 * index) / Double(Self.ropeDimension)))
    }
  }

  func prepare(_ image: CGImage) throws -> HayaiPreparedInput {
    let patchSize = configuration.patchSize
    let tier = selectPatchTier(height: image.height, width: image.width)
    let target = targetSize(height: image.height, width: image.width, maxPatches: tier)
    let sourceBytes = try MangaInferenceUtilities.rasterize(image)
    let resized: [UInt8]
    if target.width == image.width && target.height == image.height {
      resized = sourceBytes
    } else {
      resized = MangaInferenceUtilities.bilinearResample(
        sourceBytes,
        sourceWidth: image.width,
        sourceHeight: image.height,
        targetWidth: target.width,
        targetHeight: target.height
      )
    }

    let patchCount = target.gridHeight * target.gridWidth
    let patchArea = patchSize * patchSize
    let pixelValues = try MLMultiArray(
      shape: [1, NSNumber(value: patchCount), NSNumber(value: patchArea * 3)],
      dataType: .float32
    )
    let pixels = pixelValues.dataPointer.bindMemory(to: Float32.self, capacity: patchCount * patchArea * 3)
    let scale = Float32(2.0 / 255.0)
    for gridY in 0..<target.gridHeight {
      for gridX in 0..<target.gridWidth {
        let patchBase = (gridY * target.gridWidth + gridX) * patchArea * 3
        for dy in 0..<patchSize {
          let row = (gridY * patchSize + dy) * target.width + gridX * patchSize
          for dx in 0..<patchSize {
            let sourceIndex = (row + dx) * 4
            let destinationIndex = patchBase + (dy * patchSize + dx) * 3
            pixels[destinationIndex] = Float32(resized[sourceIndex]) * scale - 1
            pixels[destinationIndex + 1] = Float32(resized[sourceIndex + 1]) * scale - 1
            pixels[destinationIndex + 2] = Float32(resized[sourceIndex + 2]) * scale - 1
          }
        }
      }
    }

    let posEmbeds = try positionEmbeds(gridHeight: target.gridHeight, gridWidth: target.gridWidth)
    let geometry = try prefillGeometry(gridHeight: target.gridHeight, gridWidth: target.gridWidth)
    let bosIDs = try MLMultiArray(shape: [1, 1], dataType: .int32)
    bosIDs.dataPointer.bindMemory(to: Int32.self, capacity: 1)[0] = configuration.bosTokenID
    return HayaiPreparedInput(
      pixelValues: pixelValues,
      posEmbeds: posEmbeds,
      unshuffleIndex: geometry.unshuffleIndex,
      depthwiseIndex: geometry.depthwiseIndex,
      causalFlowMask: geometry.causalFlowMask,
      cosVision: geometry.cosVision,
      sinVision: geometry.sinVision,
      cosBOS: geometry.cosBOS,
      sinBOS: geometry.sinBOS,
      bosIDs: bosIDs,
      // Prefill caches the vision tokens plus BOS.
      pastTokenCount: geometry.visionTokenCount + 1,
      patchTier: tier
    )
  }

  func decodeRopeStep(_ step: Int) throws -> (cos: MLMultiArray, sin: MLMultiArray) {
    let cos = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.ropeDimension)], dataType: .float32)
    let sin = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.ropeDimension)], dataType: .float32)
    let cosPointer = cos.dataPointer.bindMemory(to: Float32.self, capacity: Self.ropeDimension)
    let sinPointer = sin.dataPointer.bindMemory(to: Float32.self, capacity: Self.ropeDimension)
    let position = Float32(step) + Float32(configuration.textRopeOffset)
    let half = Self.ropeDimension / 2
    for index in 0..<half {
      let angle = position * ropeFrequencies[index]
      let c = cosf(angle)
      let s = sinf(angle)
      cosPointer[index] = c
      cosPointer[index + half] = c
      sinPointer[index] = s
      sinPointer[index + half] = s
    }
    return (cos, sin)
  }

  // MARK: - NaFlex geometry

  func selectPatchTier(height: Int, width: Int) -> Int {
    var info: [Int: (patches: Int, scale: Double)] = [:]
    for tier in Self.autoPatchTiers {
      let capped = min(tier, configuration.maxPatches)
      let target = targetSize(height: height, width: width, maxPatches: capped)
      let scale = min(
        Double(target.height) / Double(max(1, height)),
        Double(target.width) / Double(max(1, width))
      )
      info[tier] = (target.gridHeight * target.gridWidth, scale)
    }
    guard
      let t128 = info[128], let t192 = info[192], let t256 = info[256],
      let t384 = info[384], let t512 = info[512]
    else {
      return min(256, configuration.maxPatches)
    }

    // Mirrors the reference routing thresholds so crops land in the same tier.
    if t128.patches == t512.patches { return 128 }

    let safeHeight = max(1, height)
    let safeWidth = max(1, width)
    let aspect = Double(max(safeHeight, safeWidth)) / Double(min(safeHeight, safeWidth))
    let widthOverHeight = Double(safeWidth) / Double(safeHeight)
    let isSquare = (0.77...1.30).contains(widthOverHeight)
    let isHorizontal = widthOverHeight > 1.30

    if !isSquare {
      if !isHorizontal && t128.scale >= 1.65 && aspect < 3.8 { return 128 }
      if isHorizontal && t128.scale >= 2.35 && aspect < 3.2 { return 128 }
      if t384.scale < 1.05 || (aspect >= 5.5 && t384.scale < 1.55) || (aspect >= 7.5 && t384.scale < 2.00) {
        return 512
      }
    }

    if t384.patches > t256.patches {
      if t256.scale < 1.28
        || (isSquare && t256.scale < 2.20)
        || (isHorizontal && t256.scale < 1.45)
        || (aspect >= 3.8 && t256.scale < 1.75)
        || (aspect >= 5.0 && t256.scale < 2.20)
      {
        return 384
      }
    }

    if t192.patches == t128.patches { return 128 }
    if t256.patches == t192.patches { return 192 }
    if !isSquare {
      if !isHorizontal && t192.scale >= 1.55 && aspect < 3.6 { return 192 }
      if isHorizontal && t192.scale >= 1.85 && aspect < 3.0 { return 192 }
    }
    return 256
  }

  func targetSize(height: Int, width: Int, maxPatches: Int) -> (
    width: Int, height: Int, gridWidth: Int, gridHeight: Int
  ) {
    let patchSize = configuration.patchSize
    func grid(_ scale: Double) -> (Int, Int) {
      let th = max(patchSize, Int((Double(height) * scale / Double(patchSize)).rounded(.up)) * patchSize)
      let tw = max(patchSize, Int((Double(width) * scale / Double(patchSize)).rounded(.up)) * patchSize)
      return (th / patchSize, tw / patchSize)
    }

    var scaleMin = 1e-5
    var scaleMax = configuration.maxScale
    while scaleMax - scaleMin >= 1e-5 {
      let scale = 0.5 * (scaleMin + scaleMax)
      let (nh, nw) = grid(scale)
      if nh * nw <= maxPatches {
        scaleMin = scale
      } else {
        scaleMax = scale
      }
    }
    var (nh, nw) = grid(scaleMin)

    if nh * nw < configuration.minPatches {
      var sMin = scaleMin
      var sMax = 100.0
      let targetMin = min(configuration.minPatches, maxPatches)
      while sMax - sMin >= 1e-5 {
        let scale = 0.5 * (sMin + sMax)
        let (gh, gw) = grid(scale)
        if gh * gw <= targetMin {
          sMin = scale
        } else {
          sMax = scale
        }
      }
      (nh, nw) = grid(sMin)
    }
    return (nw * patchSize, nh * patchSize, nw, nh)
  }

  // MARK: - Host tables

  private func positionEmbeds(gridHeight: Int, gridWidth: Int) throws -> MLMultiArray {
    let side = positionSide
    let dim = Self.visionDimension
    let rowWeights = antialiasedWeights(output: gridHeight, input: side)
    let columnWeights = antialiasedWeights(output: gridWidth, input: side)

    // pe[i, j, :] = sum_h wh[i, h] * (sum_w ww[j, w] * grid[h, w, :])
    var rowMixed = [Float](repeating: 0, count: gridHeight * side * dim)
    rowWeights.withUnsafeBufferPointer { wh in
      positionGrid.withUnsafeBufferPointer { grid in
        rowMixed.withUnsafeMutableBufferPointer { out in
          guard let whBase = wh.baseAddress, let gridBase = grid.baseAddress, let outBase = out.baseAddress else {
            return
          }
          vDSP_mmul(
            whBase, 1,
            gridBase, 1,
            outBase, 1,
            vDSP_Length(gridHeight), vDSP_Length(side * dim), vDSP_Length(side)
          )
        }
      }
    }

    let array = try MLMultiArray(
      shape: [1, NSNumber(value: gridHeight * gridWidth), NSNumber(value: dim)],
      dataType: .float32
    )
    let output = array.dataPointer.bindMemory(to: Float.self, capacity: gridHeight * gridWidth * dim)
    columnWeights.withUnsafeBufferPointer { ww in
      rowMixed.withUnsafeBufferPointer { mixed in
        guard let wwBase = ww.baseAddress, let mixedBase = mixed.baseAddress else { return }
        for row in 0..<gridHeight {
          vDSP_mmul(
            wwBase, 1,
            mixedBase.advanced(by: row * side * dim), 1,
            output.advanced(by: row * gridWidth * dim), 1,
            vDSP_Length(gridWidth), vDSP_Length(dim), vDSP_Length(side)
          )
        }
      }
    }
    return array
  }

  private func antialiasedWeights(output: Int, input: Int) -> [Float] {
    let scale = Float(input) / Float(output)
    let inverseScale: Float = scale > 1 ? 1 / scale : 1
    var weights = [Float](repeating: 0, count: output * input)
    for outIndex in 0..<output {
      let center = scale * (Float(outIndex) + 0.5)
      var total: Float = 0
      for inIndex in 0..<input {
        let distance = abs((Float(inIndex) + 0.5) - center) * inverseScale
        let weight = max(0, 1 - distance)
        weights[outIndex * input + inIndex] = weight
        total += weight
      }
      let divisor = max(total, 1e-12)
      for inIndex in 0..<input {
        weights[outIndex * input + inIndex] /= divisor
      }
    }
    return weights
  }

  private func prefillGeometry(
    gridHeight: Int,
    gridWidth: Int
  ) throws -> (
    unshuffleIndex: MLMultiArray,
    depthwiseIndex: MLMultiArray,
    causalFlowMask: MLMultiArray,
    cosVision: MLMultiArray,
    sinVision: MLMultiArray,
    cosBOS: MLMultiArray,
    sinBOS: MLMultiArray,
    visionTokenCount: Int
  ) {
    let outHeight = (gridHeight + 1) / 2
    let outWidth = (gridWidth + 1) / 2
    let length = outHeight * outWidth
    guard length > 0 else { throw MangaTranslationFailure.inference }

    let unshuffle = try MLMultiArray(shape: [1, NSNumber(value: length), 4], dataType: .int32)
    let unshufflePointer = unshuffle.dataPointer.bindMemory(to: Int32.self, capacity: length * 4)
    let depthwise = try MLMultiArray(shape: [1, NSNumber(value: length), 9], dataType: .int32)
    let depthwisePointer = depthwise.dataPointer.bindMemory(to: Int32.self, capacity: length * 9)
    let mask = try MLMultiArray(
      shape: [1, NSNumber(value: Self.causalFlowHeads), NSNumber(value: length), NSNumber(value: length)],
      dataType: .float32
    )
    let maskPointer = mask.dataPointer.bindMemory(to: Float32.self, capacity: Self.causalFlowHeads * length * length)
    let cosVision = try MLMultiArray(
      shape: [1, NSNumber(value: length), NSNumber(value: Self.ropeDimension)], dataType: .float32)
    let sinVision = try MLMultiArray(
      shape: [1, NSNumber(value: length), NSNumber(value: Self.ropeDimension)], dataType: .float32)
    let cosPointer = cosVision.dataPointer.bindMemory(to: Float32.self, capacity: length * Self.ropeDimension)
    let sinPointer = sinVision.dataPointer.bindMemory(to: Float32.self, capacity: length * Self.ropeDimension)

    var verticalRank = [Int](repeating: 0, count: length)
    let half = Self.ropeDimension / 2
    for index in 0..<length {
      let oy = index / outWidth
      let ox = index % outWidth
      let y0 = min(oy * 2, gridHeight - 1)
      let y1 = min(oy * 2 + 1, gridHeight - 1)
      let x0 = min(ox * 2, gridWidth - 1)
      let x1 = min(ox * 2 + 1, gridWidth - 1)
      unshufflePointer[index * 4] = Int32(y0 * gridWidth + x0)
      unshufflePointer[index * 4 + 1] = Int32(y0 * gridWidth + x1)
      unshufflePointer[index * 4 + 2] = Int32(y1 * gridWidth + x0)
      unshufflePointer[index * 4 + 3] = Int32(y1 * gridWidth + x1)

      let rows = [max(oy - 1, 0), min(oy, outHeight - 1), min(oy + 1, outHeight - 1)]
      let columns = [max(ox - 1, 0), min(ox, outWidth - 1), min(ox + 1, outWidth - 1)]
      var neighbor = 0
      for row in rows {
        for column in columns {
          depthwisePointer[index * 9 + neighbor] = Int32(row * outWidth + column)
          neighbor += 1
        }
      }

      verticalRank[index] = (outWidth - 1 - ox) * outHeight + oy
      for freq in 0..<half {
        let rowAngle = Float32(oy) * ropeFrequencies[freq]
        let columnAngle = Float32(ox) * ropeFrequencies[freq]
        let base = index * Self.ropeDimension
        cosPointer[base + freq] = cosf(rowAngle)
        cosPointer[base + freq + half] = cosf(columnAngle)
        sinPointer[base + freq] = sinf(rowAngle)
        sinPointer[base + freq + half] = sinf(columnAngle)
      }
    }

    let plane = length * length
    for query in 0..<length {
      for key in 0..<length {
        let offset = query * length + key
        let horizontal: Float32 = query >= key ? 0 : -10000
        let vertical: Float32 = verticalRank[query] >= verticalRank[key] ? 0 : -10000
        for head in 0..<(Self.causalFlowHeads / 2) {
          maskPointer[head * plane + offset] = horizontal
        }
        for head in (Self.causalFlowHeads / 2)..<Self.causalFlowHeads {
          maskPointer[head * plane + offset] = vertical
        }
      }
    }

    let cosBOS = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.ropeDimension)], dataType: .float32)
    let sinBOS = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.ropeDimension)], dataType: .float32)
    let bos = try decodeRopeStep(0)
    memcpy(cosBOS.dataPointer, bos.cos.dataPointer, Self.ropeDimension * MemoryLayout<Float32>.stride)
    memcpy(sinBOS.dataPointer, bos.sin.dataPointer, Self.ropeDimension * MemoryLayout<Float32>.stride)

    return (unshuffle, depthwise, mask, cosVision, sinVision, cosBOS, sinBOS, length)
  }
}
