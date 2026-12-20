import CoreML
import Foundation

nonisolated struct HayaiPreparedInput {
  let pixelValues: MLMultiArray
  let posEmbeds: MLMultiArray
  let unshuffleIndex: MLMultiArray
  let depthwiseIndex: MLMultiArray
  let causalFlowMask: MLMultiArray
  let cosVision: MLMultiArray
  let sinVision: MLMultiArray
  let cosBOS: MLMultiArray
  let sinBOS: MLMultiArray
  let bosIDs: MLMultiArray
  let pastTokenCount: Int
  let patchTier: Int
}
