//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2014 - 2026 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

import SwiftIfConfig
import SwiftParser
@_spi(ExperimentalLanguageFeatures) import SwiftParser
import XCTest

public class ParserLanguageFeaturesTests: XCTestCase {
  /// The experimental feature names recognized by `Parser.LanguageFeatures(name:)`
  /// must match the spelling used by the compiler in `Features.def`, which is
  /// what a static build configuration receives.
  func testFeatureNamesMatchCompilerSpelling() {
    let compilerFeatureNames = [
      "ReferenceBindings",
      "ThenStatements",
      "DoExpressions",
      "NonescapableTypes",
      "TrailingComma",
      "CoroutineAccessors",
      "KeyPathWithMethodMembers",
      "OldOwnershipOperatorSpellings",
      "BorrowAndMutateAccessors",
      "LiteralExpressions",
      "OnceFunctions",
      "CoroutineFunctions",
      "ExtendedSpecializedAttribute",
      "SingleYieldFunctions",
    ]

    for name in compilerFeatureNames {
      let feature = Parser.LanguageFeatures(name: name)
      XCTAssertNotNil(
        feature, "Parser.LanguageFeatures(name:) did not recognize the compiler feature name \(name)")
    }
  }

  /// The compiler spells the feature with a capital 'P' in `KeyPathWithMethodMembers`
  /// (`Features.def`); it must not be silently dropped by the parser.
  func testKeyPathWithMethodMembersIsRecognized() {
    XCTAssertEqual(
      Parser.LanguageFeatures(name: "KeyPathWithMethodMembers"),
      .keypathWithMethodMembers)
  }
}
