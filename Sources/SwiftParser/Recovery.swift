//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2014 - 2023 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

@_spi(RawSyntax) internal import SwiftSyntax

// MARK: Lookahead

/// After calling `consume(ifAnyFrom:)` we know which token we are positioned
/// at based on that function's return type. This handle allows consuming that
/// token.
struct RecoveryConsumptionHandle {
  var unexpectedTokens: Int
  var tokenConsumptionHandle: TokenConsumptionHandle

  fileprivate init(unexpectedTokens: Int, tokenConsumptionHandle: TokenConsumptionHandle) {
    self.unexpectedTokens = unexpectedTokens
    self.tokenConsumptionHandle = tokenConsumptionHandle
  }

  /// A `RecoveryConsumptionHandle` that doesn't skip over any unexpected tokens
  /// and consumes a token matching `spec`.
  static func constant(_ spec: TokenSpec) -> RecoveryConsumptionHandle {
    return RecoveryConsumptionHandle(
      unexpectedTokens: 0,
      tokenConsumptionHandle: TokenConsumptionHandle(spec: spec)
    )
  }

  /// A `RecoveryConsumptionHandle` that doesn't skip over any unexpected tokens
  /// and consumes `handle`.
  static func noRecovery(_ handle: TokenConsumptionHandle) -> RecoveryConsumptionHandle {
    return RecoveryConsumptionHandle(
      unexpectedTokens: 0,
      tokenConsumptionHandle: handle
    )
  }

  /// A `RecoveryConsumptionHandle` that will not eat any tokens but instead
  /// synthesize a missing token of kind `token`.
  static func missing(_ spec: TokenSpec) -> RecoveryConsumptionHandle {
    return RecoveryConsumptionHandle(
      unexpectedTokens: 0,
      tokenConsumptionHandle: TokenConsumptionHandle(spec: spec, tokenIsMissing: true)
    )
  }
}

extension Parser.Lookahead {
  /// See `canRecoverTo` that takes 3 specs.
  mutating func canRecoverTo(
    _ spec: TokenSpec,
    recursionDepth: Int = 1
  ) -> RecoveryConsumptionHandle? {
    return canRecoverTo(spec, spec, spec, recursionDepth: recursionDepth)
  }

  /// See `canRecoverTo` that takes 3 specs.
  mutating func canRecoverTo(
    _ spec1: TokenSpec,
    _ spec2: TokenSpec,
    recursionDepth: Int = 1
  ) -> RecoveryConsumptionHandle? {
    return canRecoverTo(spec1, spec2, spec1, recursionDepth: recursionDepth)
  }

  /// Tries eating tokens until it finds a token that matches `spec1`, `spec2` or `spec3`
  /// without skipping tokens that have a precedence that's higher than the
  /// lowest precedence in the expected kinds. If it found a token in this way,
  /// returns `true`, otherwise `false`.
  /// If this method returns `true`, the parser probably wants to consume the
  /// tokens this lookahead skipped over to find `kind` by consuming
  /// `lookahead.tokensConsumed` as unexpected.
  mutating func canRecoverTo(
    _ spec1: TokenSpec,
    _ spec2: TokenSpec,
    _ spec3: TokenSpec,
    recursionDepth: Int = 1
  ) -> RecoveryConsumptionHandle? {
    #if SWIFTPARSER_ENABLE_ALTERNATE_TOKEN_INTROSPECTION
    if shouldRecordAlternativeTokenChoices {
      recordAlternativeTokenChoice(for: self.currentToken, choices: [spec1, spec2, spec3])
    }
    #endif

    let result = canRecoverToImpl(
      recoveryPrecedence: min(spec1.recoveryPrecedence, spec2.recoveryPrecedence, spec3.recoveryPrecedence),
      allowAtStartOfLine: spec1.allowAtStartOfLine && spec2.allowAtStartOfLine && spec3.allowAtStartOfLine,
      recursionDepth: recursionDepth,
      matchesSpec: { lookahead -> (TokenSpec, _)? in
        let match: TokenSpec? =
          switch lookahead.currentToken {
          case spec1:
            spec1
          case spec2:
            spec2
          case spec3:
            spec3
          default:
            nil
          }
        guard let match else { return nil }
        return (match, match)
      }
    )
    return result?.handle
  }

  /// Checks if we can reach a token in `subset` by skipping tokens that have
  /// a precedence that have a lower ``TokenPrecedence`` than the minimum
  /// precedence of a token in that subset.
  /// If so, return the token that we can recover to and a handle that can be
  /// used to consume the unexpected tokens and the token we recovered to.
  mutating func canRecoverTo<SpecSet: TokenSpecSet>(
    anyIn specSet: SpecSet.Type,
    overrideRecoveryPrecedence: TokenPrecedence? = nil
  ) -> (match: SpecSet, handle: RecoveryConsumptionHandle)? {
    // `allCases` builds a fresh array on every call, so fetch it once.
    let allCases = specSet.allCases

    #if SWIFTPARSER_ENABLE_ALTERNATE_TOKEN_INTROSPECTION
    if shouldRecordAlternativeTokenChoices {
      recordAlternativeTokenChoice(for: self.currentToken, choices: allCases.map(\.spec))
    }
    #endif

    if allCases.isEmpty {
      return nil
    }

    let recoveryPrecedence =
      overrideRecoveryPrecedence ?? allCases.lazy.map({
        // FIXME: Use `\.spec.recoveryPrecedence` (rdar://186588859).
        return $0.spec.recoveryPrecedence
      }).min()!

    return self.canRecoverToImpl(
      recoveryPrecedence: recoveryPrecedence,
      // Embedded Swift rejects the key path `\.spec.allowAtStartOfLine` here.
      allowAtStartOfLine: allCases.allSatisfy({ $0.spec.allowAtStartOfLine }),
      recursionDepth: 1,
      matchesSpec: { lookahead in
        guard let (specSet, _) = lookahead.at(anyIn: specSet) else { return nil }
        return (specSet, specSet.spec)
      }
    )
  }

  /// The recovery precedence of the current token, taking contextual keywords
  /// into account.
  private mutating func currentContextualTokenPrecedence() -> TokenPrecedence {
    let precedence = TokenPrecedence(self.currentToken)

    // `actor` is lexed as an identifier, but an `actor` followed
    /// by a name starts a declaration, just like `class`.
    if precedence < .declKeyword, self.at(.keyword(.actor)), self.peek(isAt: .identifier) {
      return TokenPrecedence(.actor)
    }

    return precedence
  }

  @inline(__always)
  private mutating func canRecoverToImpl<Match>(
    recoveryPrecedence: TokenPrecedence,
    allowAtStartOfLine: Bool,
    recursionDepth: Int,
    matchesSpec: (inout Parser.Lookahead) -> (Match, TokenSpec)?
  ) -> (match: Match, handle: RecoveryConsumptionHandle)? {
    if recursionDepth > 10 {
      // `canRecoverToImpl` calls itself recursively if it finds a nested opening token, eg. when calling `canRecoverTo` on
      // `{{{`. To avoid stack overflowing, limit the number of nested `canRecoverTo` calls we make. Since returning a
      // recovery handle from this function only improves error recovery but is not necessary for correctness, bailing
      // from recovery is safe.
      // The value 10 was chosen fairly arbitrarily. It seems unlikely that we get useful recovery if we find more than
      // 10 nested open and closing delimiters.
      return nil
    }
    let initialTokensConsumed = self.tokensConsumed
    let shouldSkipOverNewlines = recoveryPrecedence.shouldSkipOverNewlines && allowAtStartOfLine

    while !self.at(.endOfFile) {
      if !shouldSkipOverNewlines, self.atStartOfLine {
        break
      }
      if let (matchedSpec, tokenSpec) = matchesSpec(&self) {
        let handle = RecoveryConsumptionHandle(
          unexpectedTokens: self.tokensConsumed - initialTokensConsumed,
          tokenConsumptionHandle: TokenConsumptionHandle(spec: tokenSpec)
        )
        return (matchedSpec, handle)
      }
      let currentTokenPrecedence = self.currentContextualTokenPrecedence()
      if currentTokenPrecedence >= recoveryPrecedence {
        break
      }
      if let closingDelimiter = currentTokenPrecedence.closingTokenKind {
        let closingDelimiterSpec = TokenSpec(closingDelimiter)
        let canCloseAtSameLine: Int? = self.withLookahead { lookahead in
          var tokensToSkip = 0
          while !lookahead.at(.endOfFile), !lookahead.currentToken.isAtStartOfLine {
            tokensToSkip += 1
            if lookahead.at(closingDelimiterSpec) {
              return tokensToSkip
            } else {
              lookahead.consumeAnyToken()
            }
          }
          return nil
        }
        if let tokensToSkip = canCloseAtSameLine {
          for _ in 0..<tokensToSkip {
            self.consumeAnyToken()
          }
          continue
        }
        self.consumeAnyToken()
        guard self.canRecoverTo(closingDelimiterSpec, recursionDepth: recursionDepth + 1) != nil else {
          continue
        }
        self.eat(closingDelimiterSpec)
      } else {
        self.consumeAnyToken()
      }
    }

    return nil
  }
}
