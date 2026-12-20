import CoreGraphics
import CoreImage
import CoreML
import Foundation

nonisolated struct HayaiOCRRecognizer: MangaTextRecognizing {
  private let models: MangaModelSet
  private let configuration: HayaiOCRConfiguration
  private let maxPastTokens: Int?
  private let preprocessor: HayaiPreprocessor
  private let tokenizer: HayaiTokenizer
  private let logger = AppLogger(.reader)

  init(models: MangaModelSet) throws {
    self.models = models
    let prefill = try models.model(component: "recognizer", file: "prefill")
    let decode = try models.model(component: "recognizer", file: "decode")
    let configURL = try models.resource(component: "recognizer", file: "config")
    let decoded = try JSONDecoder().decode(HayaiOCRConfiguration.self, from: Data(contentsOf: configURL))
    configuration = decoded.clamped(
      maxPatches: Self.upperBound(of: "pixel_values", dimension: 1, in: prefill),
      maxNewTokens: Self.upperBound(of: "k_cache_in", dimension: 3, in: decode)
    )
    maxPastTokens = Self.upperBound(of: "k_cache_in", dimension: 3, in: decode)
    if let cacheType = decode.modelDescription.inputDescriptionsByName["k_cache_in"]?.multiArrayConstraint?.dataType,
      cacheType != .float16
    {
      logger.warning("Hayai decode expects \(cacheType.rawValue) KV cache input; Core ML will convert each step")
    }
    preprocessor = try HayaiPreprocessor(
      configuration: configuration,
      positionEmbeddingURL: models.resource(component: "recognizer", file: "pos_embedding")
    )
    tokenizer = try HayaiTokenizer(url: models.resource(component: "recognizer", file: "vocab"))
  }

  func recognize(crops regions: [MangaTextRegion], image: CGImage, rotation: ReaderRotation) throws
    -> [MangaTextRegion]
  {
    let prefill = try models.model(component: "recognizer", file: "prefill")
    let decode = try models.model(component: "recognizer", file: "decode")
    let ciContext = CIContext()
    var recognized: [MangaTextRegion] = []
    for region in regions {
      try Task.checkCancellation()
      let text: String?
      do {
        text = try autoreleasepool { () throws -> String? in
          let crop = try MangaInferenceUtilities.cropImage(image, normalizedRect: region.sourceBox)
          let readingCrop = try MangaInferenceUtilities.readingOrientation(
            crop, pageRotation: rotation, context: ciContext)
          let input = try preprocessor.prepare(readingCrop)
          return try transcribe(input: input, prefill: prefill, decode: decode)
        }
      } catch let error as CancellationError {
        throw error
      } catch {
        if Task.isCancelled { throw CancellationError() }
        logger.warning("Hayai OCR skipped region \(region.id): \(error.localizedDescription)")
        continue
      }
      guard let text else { continue }
      recognized.append(
        MangaTextRegion(
          id: recognized.count,
          label: region.label,
          score: region.score,
          sourceBox: region.sourceBox,
          box: region.box,
          text: text,
          translatedText: nil,
          orientation: region.orientation
        )
      )
    }
    logger.info("Hayai OCR: recognized \(recognized.count) of \(regions.count) regions")
    return recognized
  }

  private func transcribe(input: HayaiPreparedInput, prefill: MLModel, decode: MLModel) throws -> String? {
    let prefillOutput = try MangaInferenceUtilities.prediction(
      prefill,
      inputs: [
        "pixel_values": input.pixelValues,
        "pos_embeds": input.posEmbeds,
        "unshuffle_idx": input.unshuffleIndex,
        "dw_idx9": input.depthwiseIndex,
        "cf_mask": input.causalFlowMask,
        "cos_vis": input.cosVision,
        "sin_vis": input.sinVision,
        "cos_bos": input.cosBOS,
        "sin_bos": input.sinBOS,
        "bos_ids": input.bosIDs,
      ]
    )
    guard let firstLogits = prefillOutput.featureValue(for: "logits")?.multiArrayValue,
      var kCache = prefillOutput.featureValue(for: "k_cache")?.multiArrayValue,
      var vCache = prefillOutput.featureValue(for: "v_cache")?.multiArrayValue
    else {
      throw MangaTranslationFailure.inference
    }
    var next = try MangaInferenceUtilities.argmax(firstLogits)
    guard next.nonfinite == 0 else { return nil }

    // Each decode step appends one token to the cache; stop before exceeding the graph's range.
    let stepLimit: Int
    if let maxPastTokens {
      stepLimit = min(configuration.maxNewTokens, max(1, maxPastTokens - input.pastTokenCount + 2))
    } else {
      stepLimit = configuration.maxNewTokens
    }

    var generated: [Int] = []
    generated.reserveCapacity(stepLimit)
    for step in 1..<stepLimit {
      try Task.checkCancellation()
      let tokenID = Int32(next.index)
      if tokenID == configuration.eosTokenID || tokenID == configuration.padTokenID { break }
      generated.append(next.index)
      let result = try autoreleasepool { () throws -> (index: Int, nonfinite: Int, k: MLMultiArray, v: MLMultiArray) in
        let inputIDs = try MLMultiArray(shape: [1, 1], dataType: .int32)
        inputIDs.dataPointer.bindMemory(to: Int32.self, capacity: 1)[0] = tokenID
        let rope = try preprocessor.decodeRopeStep(step)
        let decoded = try MangaInferenceUtilities.prediction(
          decode,
          inputs: [
            "input_ids": inputIDs,
            "cos_step": rope.cos,
            "sin_step": rope.sin,
            "k_cache_in": kCache,
            "v_cache_in": vCache,
          ]
        )
        guard let logits = decoded.featureValue(for: "logits")?.multiArrayValue,
          let nextK = decoded.featureValue(for: "k_cache_out")?.multiArrayValue,
          let nextV = decoded.featureValue(for: "v_cache_out")?.multiArrayValue
        else {
          throw MangaTranslationFailure.inference
        }
        let best = try MangaInferenceUtilities.argmax(logits)
        return (best.index, best.nonfinite, nextK, nextV)
      }
      if result.nonfinite > 0 { return nil }
      kCache = result.k
      vCache = result.v
      next = (result.index, 0)
    }

    var text = tokenizer.decode(generated)
    while text.last == "\u{FFFD}" {
      text.removeLast()
    }
    text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : text
  }

  private static func upperBound(of input: String, dimension: Int, in model: MLModel) -> Int? {
    guard let constraint = model.modelDescription.inputDescriptionsByName[input]?.multiArrayConstraint,
      constraint.shapeConstraint.type == .range
    else { return nil }
    let ranges = constraint.shapeConstraint.sizeRangeForDimension
    guard dimension < ranges.count else { return nil }
    let range = ranges[dimension].rangeValue
    guard range.length > 1 else { return nil }
    return range.location + range.length - 1
  }
}
