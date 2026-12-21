#if os(iOS) || os(macOS)
  import AVFoundation
  import NaturalLanguage

  /// Picks a speech voice for CoreText selections: the publication language when
  /// a matching voice exists, otherwise the selection's dominant language.
  enum CoreTextSpeechVoice {
    static func voice(for text: String, publicationLanguage: String?) -> AVSpeechSynthesisVoice? {
      if let publicationLanguage, let voice = AVSpeechSynthesisVoice(language: publicationLanguage) {
        return voice
      }
      let recognizer = NLLanguageRecognizer()
      recognizer.processString(text)
      guard let language = recognizer.dominantLanguage else { return nil }
      return AVSpeechSynthesisVoice(language: language.rawValue)
    }
  }
#endif
