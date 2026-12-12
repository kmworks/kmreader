//
// ServerFontFileCandidate.swift
//
//

import Foundation

nonisolated struct ServerFontFileCandidate: Equatable, Sendable {
  let fileName: String
  let isBold: Bool
  let isItalic: Bool

  /// Regular upright faces make the best default reading font when a server
  /// family ships multiple weights or styles.
  var sortRank: Int {
    switch (isItalic, isBold) {
    case (false, false): return 0
    case (false, true): return 1
    case (true, false): return 2
    case (true, true): return 3
    }
  }
}
