import Foundation

struct MangaTranslationConfiguration: Hashable, Sendable {
  private nonisolated static let inferenceCacheVersion = "inference-6"

  let detectorArchive: ModelArchive
  let recognizerArchive: ModelArchive
  let provider: MangaProviderConfig?
  let allowsCustomProvider: Bool
  let sourceLanguage: String
  let targetLanguage: String
  let metadata: MangaTranslationMetadata?

  nonisolated var hasConfiguredProvider: Bool {
    provider?.isConfigured == true
  }

  nonisolated var usesSystemProvider: Bool {
    !hasConfiguredProvider && SystemTranslationProvider.isAvailable
  }

  /// Why translation cannot run right now, or `nil` when a provider is ready.
  /// A missing provider reports `notConfigured` even in offline mode, because
  /// going online would not make translation available.
  nonisolated var unavailableFailure: MangaTranslationFailure? {
    if hasConfiguredProvider {
      return allowsCustomProvider ? nil : .offline
    }
    return usesSystemProvider ? nil : .notConfigured
  }

  nonisolated var canTranslate: Bool {
    unavailableFailure == nil
  }

  nonisolated var providerSignature: String {
    guard let provider, hasConfiguredProvider else {
      return MangaSignature.make([
        "provider": usesSystemProvider ? "system" : "unconfigured",
        "sourceLanguage": sourceLanguage,
        "targetLanguage": targetLanguage,
      ])
    }
    return provider.signature(
      sourceLanguage: sourceLanguage,
      targetLanguage: targetLanguage,
      metadata: metadata
    )
  }

  nonisolated var modelSignature: String {
    "\(detectorArchive.sha256):\(recognizerArchive.sha256):\(Self.inferenceCacheVersion)"
  }

  nonisolated static func current(
    metadata: MangaTranslationMetadata? = nil,
    database: DatabaseOperator?
  ) async throws -> MangaTranslationConfiguration? {
    guard let detectorArchive = MangaModelLibrary.selectedArchive(for: .detector),
      let recognizerArchive = MangaModelLibrary.selectedArchive(for: .recognizer)
    else { return nil }
    let preferences = AppConfig.mangaTranslation
    let languages = resolvedLanguages(metadata: metadata, preferences: preferences)
    return MangaTranslationConfiguration(
      detectorArchive: detectorArchive,
      recognizerArchive: recognizerArchive,
      provider: try await MangaProviderLibrary.current(database: database),
      allowsCustomProvider: AppConfig.capabilities.canUseCustomTranslationProvider,
      sourceLanguage: languages.sourceLanguage,
      targetLanguage: languages.targetLanguage,
      metadata: preferences.includeMetadata ? metadata : nil
    )
  }

  nonisolated static func resolvedLanguages(
    metadata: MangaTranslationMetadata?,
    preferences: MangaTranslationPreferences
  ) -> (sourceLanguage: String, targetLanguage: String) {
    resolvedLanguages(sourceLanguage: metadata?.sourceLanguage, preferences: preferences)
  }

  nonisolated static func resolvedLanguages(
    sourceLanguage: String?,
    preferences: MangaTranslationPreferences
  ) -> (sourceLanguage: String, targetLanguage: String) {
    let sourceLanguage =
      MangaTranslationLanguage.normalized(sourceLanguage)
      ?? MangaTranslationLanguage.normalized(preferences.sourceLanguage)
      ?? MangaTranslationLanguage.defaultSource
    let targetLanguage =
      MangaTranslationLanguage.normalized(preferences.targetLanguage)
      ?? MangaTranslationLanguage.systemTarget
    return (sourceLanguage, targetLanguage)
  }
}
