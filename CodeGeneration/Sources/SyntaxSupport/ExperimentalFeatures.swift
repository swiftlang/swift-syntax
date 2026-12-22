//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2023 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

import SwiftSyntax

public enum ExperimentalFeature: String, CaseIterable {
  case referenceBindings
  case thenStatements
  case doExpressions
  case nonescapableTypes
  case trailingComma
  case coroutineAccessors
  case keypathWithMethodMembers
  case oldOwnershipOperatorSpellings
  case borrowAndMutateAccessors
  case literalExpressions
  case onceFunctions
  case _test_EverythingUnexpected
  case coroutineFunctions
  case extendedSpecializedAttribute
  case singleYieldFunctions
  case onewayCalls

  /// The name of the feature as it is written in the compiler's `Features.def` file.
  public var featureName: String {
    switch self {
    case .referenceBindings:
      return "ReferenceBindings"
    case .thenStatements:
      return "ThenStatements"
    case .doExpressions:
      return "DoExpressions"
    case .nonescapableTypes:
      return "NonescapableTypes"
    case .trailingComma:
      return "TrailingComma"
    case .coroutineAccessors:
      return "CoroutineAccessors"
    case .keypathWithMethodMembers:
      return "KeypathWithMethodMembers"
    case .oldOwnershipOperatorSpellings:
      return "OldOwnershipOperatorSpellings"
    case .borrowAndMutateAccessors:
      return "BorrowAndMutateAccessors"
    case .literalExpressions:
      return "LiteralExpressions"
    case .onceFunctions:
      return "OnceFunctions"
    case ._test_EverythingUnexpected:
      return "_test_EverythingUnexpected"
    case .coroutineFunctions:
      return "CoroutineFunctions"
    case .extendedSpecializedAttribute:
      return "ExtendedSpecializedAttribute"
    case .singleYieldFunctions:
      return "SingleYieldFunctions"
    case .onewayCalls:
      return "OnewayCalls"
    }
  }

  /// A brief description of the feature that is used in the doc comment.
  public var documentationDescription: String {
    switch self {
    case .referenceBindings:
      return "reference bindings"
    case .thenStatements:
      return "'then' statements"
    case .doExpressions:
      return "'do' expressions"
    case .nonescapableTypes:
      return "non-escapable types"
    case .trailingComma:
      return "trailing commas"
    case .coroutineAccessors:
      return "coroutine accessors"
    case .keypathWithMethodMembers:
      return "keypaths with method members"
    case .oldOwnershipOperatorSpellings:
      return "`_move` and `_borrow` as ownership operators"
    case .borrowAndMutateAccessors:
      return "borrow and mutate accessors"
    case .literalExpressions:
      return "constant-foldable literal expressions"
    case .onceFunctions:
      return "`@once` and `@callable(once)` function types"
    case ._test_EverythingUnexpected:
      return "a test feature that parses everything as unexpected"
    case .coroutineFunctions:
      return "functions as coroutines"
    case .extendedSpecializedAttribute:
      return "`exported:` argument of the `@specialized` attribute"
    case .singleYieldFunctions:
      return "single-yield functions, declared with `-> yield T`"
    case .onewayCalls:
      return "the `nowait` call expression"
    }
  }

  /// The token that represents the experimental feature case name.
  public var token: TokenSyntax {
    .identifier(rawValue)
  }
}

/// Parser language features that the compiler sets for its own use. They are
/// `@_spi(Compiler)`, are not part of the feature names the compiler knows, and
/// change the parser's defaults for clients of the compiler's parser only.
public enum CompilerOnlyLanguageFeature: String, CaseIterable {
  case disableBareSlashRegexLiterals

  /// A brief description of the feature that is used in the doc comment.
  public var documentationDescription: String {
    switch self {
    case .disableBareSlashRegexLiterals:
      return "bare slash regex literals; `#/.../#` literals are still parsed"
    }
  }

  /// The token that represents the feature case name.
  public var token: TokenSyntax {
    .identifier(rawValue)
  }
}
