//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2026 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

@_spi(ExperimentalLanguageFeatures) import SwiftIfConfig
@_spi(ExperimentalLanguageFeatures) import SwiftParser
import XCTest

public class StaticBuildConfigurationTests: XCTestCase {
  /// The compiler reports enabled features using the names from its
  /// `Features.def`, so `parserLanguageFeatures` must recognize those names.
  func testParserLanguageFeaturesFromCompilerFeatureNames() {
    let buildConfig = StaticBuildConfiguration(
      features: ["KeyPathWithMethodMembers", "TrailingComma"],
      languageVersion: VersionTuple(6),
      compilerVersion: VersionTuple(6, 2)
    )
    XCTAssertEqual(buildConfig.parserLanguageFeatures, [.keypathWithMethodMembers, .trailingComma])
  }

  func testKeyPathWithMethodMembersFeatureName() {
    XCTAssertEqual(Parser.LanguageFeatures(name: "KeyPathWithMethodMembers"), .keypathWithMethodMembers)
  }
}
