import CoreGraphics
import CoreML
import Foundation

/// RF-DETR Seg layout detector (Koharu Layout HighRes): LongestMaxSize top-left white
/// letterbox input, per-query logits + normalized cxcywh boxes, ranked across all
/// query/class pairs with per-class thresholds and one label per query.
nonisolated struct RFDetrSegDetector: MangaTextDetecting {
  private static let defaultScoreThreshold: Float = 0.3

  let boxKind: MangaTextBoxKind = .text
  let models: MangaModelSet
  private let inputResolution: Int
  private let configuration: RFDetrSegConfiguration

  init(models: MangaModelSet) throws {
    self.models = models
    let detector = try models.model(component: "detector", file: "model")
    guard let shape = detector.modelDescription.inputDescriptionsByName["pixel_values"]?.multiArrayConstraint?.shape,
      shape.count == 4, shape[1].intValue == 3, shape[2].intValue == shape[3].intValue, shape[2].intValue > 0
    else {
      throw MangaTranslationFailure.modelPreparation
    }
    inputResolution = shape[2].intValue
    if let configURL = try? models.resource(component: "detector", file: "config") {
      do {
        let decoded = try JSONDecoder().decode(RFDetrSegConfiguration.self, from: Data(contentsOf: configURL))
        guard decoded.numSelect > 0 else { throw MangaTranslationFailure.modelPreparation }
        configuration = decoded
      } catch {
        AppLogger(.reader).warning("RF-DETR Seg config invalid, using defaults: \(error.localizedDescription)")
        configuration = RFDetrSegConfiguration()
      }
    } else {
      configuration = RFDetrSegConfiguration()
    }
  }

  func detect(
    image: CGImage,
    splitMode: PageSplitMode,
    rotation: ReaderRotation,
    borderCropMode: ReaderPageBorderCropMode
  ) throws -> [MangaTextRegion] {
    let cropRect = PreparedReaderPageGeometry.cropRect(
      for: image,
      rotation: rotation,
      borderCropMode: borderCropMode
    )
    let detector = try models.model(component: "detector", file: "model")
    let input = try MangaInferenceUtilities.pixelValuesTopLeftLetterbox(image, size: inputResolution)
    let output = try MangaInferenceUtilities.prediction(detector, inputs: ["pixel_values": input])
    guard let logits = output.featureValue(for: "logits")?.multiArrayValue,
      let boxes = output.featureValue(for: "boxes")?.multiArrayValue
    else {
      throw MangaTranslationFailure.inference
    }
    let logitShape = logits.shape
    let boxShape = boxes.shape
    guard logitShape.count == 3, boxShape.count == 3,
      logitShape[0].intValue == 1, boxShape[0].intValue == 1,
      logitShape[1].intValue == boxShape[1].intValue,
      boxShape[2].intValue == 4
    else {
      throw MangaTranslationFailure.inference
    }
    let queryCount = logitShape[1].intValue
    let classCount = logitShape[2].intValue
    let logitValues = try MangaInferenceUtilities.flatValues(logits)
    let boxValues = try MangaInferenceUtilities.flatValues(boxes)
    guard queryCount > 0, classCount > 0,
      logitValues.count == queryCount * classCount,
      boxValues.count == queryCount * 4
    else {
      throw MangaTranslationFailure.inference
    }
    let labels = models.labels(for: "detector")
    guard !labels.isEmpty else { throw MangaTranslationFailure.modelPreparation }
    let displaySize = MangaInferenceUtilities.detectorDisplaySize(
      for: image,
      rotation: rotation,
      cropRect: cropRect,
      splitMode: splitMode
    )

    // The letterboxed square spans the page's long edge from its top-left corner.
    let square = CGFloat(max(image.width, image.height))
    let scaleX = square / CGFloat(image.width)
    let scaleY = square / CGFloat(image.height)

    let pairCount = queryCount * classCount
    var scores = [Float](repeating: 0, count: pairCount)
    for index in 0..<pairCount {
      let logit = logitValues[index]
      // Non-finite logits would break the strict weak ordering required by sort.
      scores[index] = logit.isFinite ? 1 / (1 + exp(-logit)) : 0
    }
    let highestScore = scores.max() ?? 0
    let ranked = (0..<pairCount).sorted { scores[$0] > scores[$1] }.prefix(configuration.numSelect)

    var regions: [MangaTextRegion] = []
    var seenQueries = Set<Int>()
    for flatIndex in ranked {
      try Task.checkCancellation()
      let query = flatIndex / classCount
      let label = flatIndex % classCount
      guard let descriptor = labels[label] else { continue }
      let score = scores[flatIndex]
      let threshold = descriptor.threshold.map(Float.init) ?? Self.defaultScoreThreshold
      guard score > threshold, !seenQueries.contains(query) else { continue }
      seenQueries.insert(query)
      guard descriptor.recognize else { continue }

      let centerX = CGFloat(boxValues[query * 4]) * scaleX
      let centerY = CGFloat(boxValues[query * 4 + 1]) * scaleY
      let width = CGFloat(boxValues[query * 4 + 2]) * scaleX
      let height = CGFloat(boxValues[query * 4 + 3]) * scaleY
      let sourceBox = CGRect(x: centerX - width / 2, y: centerY - height / 2, width: width, height: height)
      guard
        let region = MangaInferenceUtilities.region(
          id: regions.count,
          label: label,
          score: score,
          sourceBox: sourceBox,
          descriptor: descriptor,
          image: image,
          splitMode: splitMode,
          rotation: rotation,
          cropRect: cropRect,
          displaySize: displaySize
        )
      else { continue }
      regions.append(region)
    }
    return MangaInferenceUtilities.finalizeDetections(regions: regions, highestScore: highestScore)
  }
}
