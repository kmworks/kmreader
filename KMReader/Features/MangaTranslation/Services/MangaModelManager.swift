import CoreML
import CryptoKit
import Foundation

nonisolated struct MangaModelManager {
  static func prepare(
    archive: ModelArchive,
    storage: ModelStorage,
    onProgress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }
  ) async throws -> MangaModelSet {
    let paths = try await preparePaths(archive: archive, storage: storage, onProgress: onProgress)
    return try load(paths: paths)
  }

  static func preparePaths(
    archive: ModelArchive,
    storage: ModelStorage,
    onProgress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }
  ) async throws -> MangaModelPaths {
    try validateSupport(archive: archive)
    return try await prepareSupportedPaths(archive: archive, storage: storage, onProgress: onProgress)
  }

  static func prepareSupportedPaths(
    archive: ModelArchive,
    storage: ModelStorage,
    onProgress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }
  ) async throws -> MangaModelPaths {
    let fileManager = FileManager.default
    try fileManager.createDirectory(at: storage.rootDirectory, withIntermediateDirectories: true)

    let installedManifest: ModelPackageManifest?
    do {
      installedManifest = try validatePackage(at: storage.packagesDirectory, archive: archive)
    } catch {
      if fileManager.fileExists(atPath: storage.packagesDirectory.path) {
        try fileManager.removeItem(at: storage.packagesDirectory)
      }
      if fileManager.fileExists(atPath: storage.compiledDirectory.path) {
        try fileManager.removeItem(at: storage.compiledDirectory)
      }
      installedManifest = nil
    }

    if installedManifest == nil {
      let downloadedArchive = try await download(archive: archive, storage: storage, onProgress: onProgress)
      let temporaryPackage = storage.rootDirectory.appendingPathComponent("Models.next")
      if fileManager.fileExists(atPath: temporaryPackage.path) {
        try fileManager.removeItem(at: temporaryPackage)
      }
      do {
        try MangaTARArchive.extract(downloadedArchive, to: temporaryPackage)
        _ = try validatePackage(at: temporaryPackage, archive: archive)
        if fileManager.fileExists(atPath: storage.packagesDirectory.path) {
          try fileManager.removeItem(at: storage.packagesDirectory)
        }
        try fileManager.moveItem(at: temporaryPackage, to: storage.packagesDirectory)
      } catch {
        if fileManager.fileExists(atPath: temporaryPackage.path) {
          try? fileManager.removeItem(at: temporaryPackage)
        }
        throw error
      }
    }

    guard let manifest = try validatePackage(at: storage.packagesDirectory, archive: archive) else {
      throw MangaTranslationFailure.modelPreparation
    }
    try fileManager.createDirectory(at: storage.compiledDirectory, withIntermediateDirectories: true)
    for (componentName, component) in manifest.components {
      for fileName in component.coreMLFileNames {
        guard let relativePath = component.files[fileName] else {
          throw MangaTranslationFailure.modelPreparation
        }
        let packageURL = storage.packagesDirectory.appendingPathComponent(relativePath)
        let compiledURL = storage.compiledDirectory.appendingPathComponent("\(componentName)-\(fileName).mlmodelc")
        if !fileManager.fileExists(atPath: compiledURL.path) {
          let temporaryURL = try await MLModel.compileModel(at: packageURL)
          if fileManager.fileExists(atPath: compiledURL.path) {
            try fileManager.removeItem(at: compiledURL)
          }
          try fileManager.moveItem(at: temporaryURL, to: compiledURL)
        }
      }
    }
    return MangaModelPaths(
      packagesDirectory: storage.packagesDirectory,
      compiledDirectory: storage.compiledDirectory,
      manifest: manifest
    )
  }

  static func validateSupport(archive: ModelArchive) throws {
    guard archive.isValid, archive.purpose == .mangaOCR else {
      throw MangaTranslationFailure.modelPreparation
    }
    guard MangaModelSet.supports(archive) else {
      throw MangaTranslationFailure.unsupportedModel
    }
  }

  nonisolated static func load(paths: MangaModelPaths) throws -> MangaModelSet {
    var models: [String: MLModel] = [:]
    var resources: [String: URL] = [:]
    for (componentName, component) in paths.manifest.components {
      let configuration = MLModelConfiguration()
      #if targetEnvironment(simulator)
        // Simulator GPU inference can corrupt detection and OCR outputs.
        configuration.computeUnits = .cpuOnly
      #else
        configuration.computeUnits = computeUnits(componentName: componentName, component: component)
      #endif
      for (fileName, relativePath) in component.files {
        let key = "\(componentName).\(fileName)"
        if relativePath.hasSuffix(".mlpackage") {
          let compiledURL = paths.compiledModelURL(component: componentName, file: fileName)
          do {
            models[key] = try loadCompiledModel(
              at: compiledURL,
              configuration: configuration,
              allowsCPUFallback: componentName == "detector"
            )
          } catch let error as NSError {
            if error.domain == MLModelErrorDomain && error.code == MLModelError.io.rawValue {
              try? FileManager.default.removeItem(at: compiledURL)
            }
            throw error
          }
        } else {
          guard let resourceURL = paths.packageURL(component: componentName, file: fileName) else {
            throw MangaTranslationFailure.modelPreparation
          }
          resources[key] = resourceURL
        }
      }
    }
    return MangaModelSet(manifest: paths.manifest, models: models, resources: resources)
  }

  // Older GPUs/ANEs can reject detector graphs at load time (e.g. RF-DETR on A12);
  // falling back to CPU keeps detection working instead of failing every page.
  nonisolated private static func loadCompiledModel(
    at compiledURL: URL,
    configuration: MLModelConfiguration,
    allowsCPUFallback: Bool
  ) throws -> MLModel {
    do {
      return try MLModel(contentsOf: compiledURL, configuration: configuration)
    } catch {
      guard allowsCPUFallback, configuration.computeUnits != .cpuOnly else { throw error }
      AppLogger(.reader).warning(
        "Core ML load failed with computeUnits=\(configuration.computeUnits.rawValue), retrying on CPU: \(error.localizedDescription)"
      )
      let cpuConfiguration = MLModelConfiguration()
      cpuConfiguration.computeUnits = .cpuOnly
      return try MLModel(contentsOf: compiledURL, configuration: cpuConfiguration)
    }
  }

  nonisolated private static func computeUnits(
    componentName: String,
    component: ModelPackageComponent
  ) -> MLComputeUnits {
    guard componentName == "detector" else {
      // GPU/ANE specialize decoder graphs per sequence bucket (or dynamic
      // shape) and each specialization adds gigabytes of compile state, which
      // kills memory-constrained devices on long decodes; the CPU runs the
      // recognizers at the same speed with flat memory.
      return .cpuOnly
    }
    switch component.engine {
    case .yolo11nSeg:
      // The MPSGraph GPU backend aborts the process with a Metal assertion
      // while specializing this graph on first prediction (iOS 26). The ANE
      // compiles at load time, where failures surface as errors and
      // unsupported ops fall back to the CPU. Intel Macs have no ANE, so they
      // keep the GPU instead of dropping to CPU-only.
      #if os(macOS) && arch(x86_64)
        return .cpuAndGPU
      #else
        return .cpuAndNeuralEngine
      #endif
    default:
      return .cpuAndGPU
    }
  }

  nonisolated static func status(storage: ModelStorage, archive: ModelArchive) -> MangaModelStorageStatus {
    let manifest = try? validatePackage(at: storage.packagesDirectory, archive: archive)
    let compiledExists =
      manifest?.components.allSatisfy { componentName, component in
        component.coreMLFileNames.allSatisfy { fileName in
          FileManager.default.fileExists(
            atPath: storage.compiledDirectory.appendingPathComponent("\(componentName)-\(fileName).mlmodelc").path
          )
        }
      } ?? false
    return MangaModelStorageStatus(
      packageExists: manifest != nil,
      compiledExists: compiledExists,
      packageBytes: directoryBytes(storage.packagesDirectory),
      compiledBytes: directoryBytes(storage.compiledDirectory),
      downloadBytes: directoryBytes(storage.downloadsDirectory)
    )
  }

  nonisolated static func clear(storage: ModelStorage) throws {
    for directory in [storage.packagesDirectory, storage.compiledDirectory, storage.downloadsDirectory] {
      if FileManager.default.fileExists(atPath: directory.path) {
        try FileManager.default.removeItem(at: directory)
      }
    }
  }

  private static func download(
    archive: ModelArchive,
    storage: ModelStorage,
    onProgress: @escaping @MainActor @Sendable (Double) -> Void
  ) async throws -> URL {
    let fileManager = FileManager.default
    try fileManager.createDirectory(at: storage.downloadsDirectory, withIntermediateDirectories: true)
    let destination = storage.downloadsDirectory.appendingPathComponent("models.tar")
    let partial = storage.downloadsDirectory.appendingPathComponent("models.tar.part")
    if fileManager.fileExists(atPath: partial.path) {
      try fileManager.removeItem(at: partial)
    }
    defer { try? fileManager.removeItem(at: partial) }

    if archive.url.isFileURL {
      try fileManager.copyItem(at: archive.url, to: partial)
    } else {
      var request = URLRequest(url: archive.url)
      request.setValue(AppConfig.userAgent, forHTTPHeaderField: "User-Agent")
      let statusCode = try await MangaModelDownloader.download(
        with: request,
        destination: partial,
        expectedBytes: archive.bytes.map(Int64.init),
        onProgress: onProgress
      )
      guard statusCode == 200 else {
        throw MangaTranslationFailure.modelPreparation
      }
    }

    let attributes = try fileManager.attributesOfItem(atPath: partial.path)
    let byteCount = (attributes[.size] as? NSNumber)?.int64Value ?? 0
    guard byteCount > 0 else { throw MangaTranslationFailure.modelPreparation }
    if let expectedBytes = archive.bytes, Int64(expectedBytes) != byteCount {
      throw MangaTranslationFailure.modelPreparation
    }
    let input = try FileHandle(forReadingFrom: partial)
    defer { try? input.close() }
    var hash = SHA256()
    while true {
      let chunk = input.readData(ofLength: 1024 * 1024)
      if chunk.isEmpty { break }
      hash.update(data: chunk)
    }
    let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
    guard digest == archive.sha256.lowercased() else {
      throw MangaTranslationFailure.modelPreparation
    }
    if fileManager.fileExists(atPath: destination.path) {
      try fileManager.removeItem(at: destination)
    }
    try fileManager.moveItem(at: partial, to: destination)
    return destination
  }

  nonisolated private static func validatePackage(
    at directory: URL,
    archive: ModelArchive
  ) throws -> ModelPackageManifest? {
    let manifestURL = directory.appendingPathComponent("manifest.json")
    guard FileManager.default.fileExists(atPath: manifestURL.path) else { return nil }
    let data = try Data(contentsOf: manifestURL)
    guard data.count <= 1024 * 1024,
      let manifest = try? JSONDecoder().decode(ModelPackageManifest.self, from: data),
      manifest.isValid, manifest.matches(archive)
    else {
      throw MangaTranslationFailure.modelPreparation
    }
    for component in manifest.components.values {
      for relativePath in component.files.values {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(relativePath).path) else {
          throw MangaTranslationFailure.modelPreparation
        }
      }
    }
    return manifest
  }

  nonisolated private static func directoryBytes(_ directory: URL) -> Int64 {
    guard let enumerator = FileManager.default.enumerator(atPath: directory.path) else { return 0 }
    var total: Int64 = 0
    for case let file as String in enumerator {
      let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(file).path)
      total += (attributes?[.size] as? Int64) ?? 0
    }
    return total
  }
}
