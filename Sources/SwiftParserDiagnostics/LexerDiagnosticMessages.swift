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

internal import SwiftBasicFormat
public import SwiftDiagnostics
@_spi(Diagnostics) internal import SwiftParser
@_spi(RawSyntax) public import SwiftSyntax

private let diagnosticDomain: String = "SwiftLexer"

/// An error diagnostic whose ID is determined by the diagnostic's type.
public protocol TokenError: DiagnosticMessage {
}

extension TokenError {
  public static var diagnosticID: MessageID {
    return MessageID(domain: diagnosticDomain, id: "\(self)")
  }

  public var diagnosticID: MessageID {
    return Self.diagnosticID
  }

  public var severity: DiagnosticSeverity {
    return .error
  }
}

/// A warning diagnostic whose ID is determined by the diagnostic's type.
public protocol TokenWarning: DiagnosticMessage {
}

extension TokenWarning {
  public static var diagnosticID: MessageID {
    return MessageID(domain: diagnosticDomain, id: "\(self)")
  }

  public var diagnosticID: MessageID {
    return Self.diagnosticID
  }

  public var severity: DiagnosticSeverity {
    return .warning
  }
}

// MARK: - Errors (please sort alphabetically)

/// Please order the cases in this enum alphabetically by case name.
public enum StaticTokenError: String, DiagnosticMessage {
  case editorPlaceholder = "editor placeholder in source file"
  case equalMustHaveConsistentWhitespaceOnBothSides = "'=' must have consistent whitespace on both sides"
  case expectedBinaryExponentInHexFloatLiteral = "hexadecimal floating point literal must end with an exponent"
  case expectedClosingBraceInUnicodeEscape = #"expected '}' in \u{...} escape sequence"#
  case expectedDigitInFloatLiteral = "expected a digit in floating point exponent"
  case expectedHexCodeInUnicodeEscape = #"expected hexadecimal code in \u{...} escape sequence"#
  case expectedHexDigitInHexLiteral = "expected hexadecimal digit (0-9, A-F) in integer literal"
  case invalidBackslashInRawIdentifier = "a raw identifier cannot contain a backslash"
  case invalidCharacter = "invalid character in source file"
  case invalidEscapeSequenceInStringLiteral = "invalid escape sequence in literal"
  case invalidIdentifierStartCharacter = "an identifier cannot begin with this character"
  case invalidNumberOfHexDigitsInUnicodeEscape = #"\u{...} escape sequence expects between 1 and 8 hex digits"#
  case invalidUtf8 = "invalid UTF-8 found in source file"
  case invalidWhitespaceInRawIdentifier = "invalid whitespace found in raw identifier"
  case postfixIfConfigNotOnNewline = "consecutive statements on a line must be separated by a newline"
  case rawIdentifierCannotBeAllWhitespace = "a raw identifier cannot contain only whitespace characters"
  case rawIdentifierCannotBeEmpty = "a raw identifier cannot be empty"
  case rawIdentifierCannotBeOperator = "a raw identifier cannot contain only operator characters"
  case tokenDiagnosticOffsetOverflow =
    "the lexer discovered an error in this token but was not able to represent its offset due to overflow; please split the token"
  case sourceConflictMarker = "source control conflict marker in source file"
  case unexpectedBlockCommentEnd = "unexpected end of block comment"
  case unicodeCurlyQuote = #"unicode curly quote found; use '"' instead"#
  case spaceAtStartOfRegexLiteral = "bare slash regex literal may not start with space"
  case spaceAtEndOfRegexLiteral = "bare slash regex literal may not end with space"
  case multilineRegexClosingNotOnNewline = "multi-line regex closing delimiter must appear on new line"
  case unprintableAsciiCharacter = "unprintable ASCII character found in source file"
  case unterminatedBlockComment = "unterminated '/*' comment"

  public var message: String { self.rawValue }

  public var diagnosticID: MessageID {
    MessageID(domain: diagnosticDomain, id: "\(type(of: self)).\(self)")
  }

  public var severity: DiagnosticSeverity { .error }
}

/// Please order the cases in this enum alphabetically by case name.
public enum StaticTokenWarning: String, DiagnosticMessage {
  case nonBreakingSpace = "non-breaking space (U+00A0) used instead of regular space"
  case nulCharacter = "nul character embedded in middle of file"
  case trailingClosureAfterNewlines =
    "braces here form a trailing closure separated from its callee by multiple newlines"

  public var message: String { self.rawValue }

  public var diagnosticID: MessageID {
    MessageID(domain: diagnosticDomain, id: "\(type(of: self)).\(self)")
  }

  public var severity: DiagnosticSeverity { .warning }
}

@_spi(SyntaxText)
public struct ExtraneousLeadingWhitespaceError: TokenError {
  public let tokenText: SyntaxText

  public var message: String {
    return "extraneous whitespace before '\(tokenText)' is not permitted"
  }
}

@_spi(SyntaxText)
public struct ExtraneousTrailingWhitespaceError: TokenError {
  public let tokenText: SyntaxText

  public var message: String {
    return "extraneous whitespace after '\(tokenText)' is not permitted"
  }
}

public struct ExtraTokensFollowingPoundDiagnosticDirective: TokenError {
  /// The name of the directive without the `#`, i.e. `warning` or `error`.
  public let directiveName: String

  public var message: String {
    return "extra tokens following #\(directiveName) directive"
  }
}

public struct InvalidFloatingPointExponentDigit: TokenError {
  public enum Kind: Sendable {
    case digit(Unicode.Scalar)
    case character(Unicode.Scalar)
  }
  public let kind: Self.Kind

  public var message: String {
    switch self.kind {
    case .digit(let digit):
      return "'\(digit)' is not a valid digit in floating point exponent"
    case .character(let char):
      return "'\(char)' is not a valid first character in floating point exponent"
    }
  }
}

public struct InvalidDigitInIntegerLiteral: TokenError {
  public enum Kind: Sendable {
    case binary(Unicode.Scalar)
    case octal(Unicode.Scalar)
    case decimal(Unicode.Scalar)
    case hex(Unicode.Scalar)
  }

  public let kind: Self.Kind

  public var message: String {
    switch self.kind {
    case .binary(let digit):
      return "'\(digit)' is not a valid binary digit (0 or 1) in integer literal"
    case .octal(let digit):
      return "'\(digit)' is not a valid octal digit (0-7) in integer literal"
    case .decimal(let digit):
      return "'\(digit)' is not a valid digit in integer literal"
    case .hex(let digit):
      return "'\(digit)' is not a valid hexadecimal digit (0-9, A-F) in integer literal"
    }
  }
}

/// Downgrades a ``TokenError`` to a ``TokenWarning`` until Swift 6.
public struct ErrorToWarningDowngrade: TokenWarning {
  public let error: TokenError

  public var message: String {
    return "\(error.message); this is an error in Swift 6"
  }
}

// MARK: - Convert TokenDiagnostic from SwiftSyntax to error messages

extension SwiftSyntax.TokenDiagnostic {
  /// `tokenText` is the entire text of the token in which the ``TokenDiagnostic``
  /// occurred, including trivia.
  @_spi(RawSyntax)
  public func diagnosticMessage(in token: TokenSyntax) -> DiagnosticMessage {
    var scalarAtErrorOffset: UnicodeScalar {
      // Fall back to the Unicode replacement character U+FFFD in case we can't
      // lex the unicode character at `byteOffset`. It's the best we can do
      Unicode.Scalar.lexing(from: token.syntaxTextBytes[Int(self.byteOffset)...]) ?? UnicodeScalar("�")
    }

    switch self.kind {
    case .editorPlaceholder: return StaticTokenError.editorPlaceholder
    case .equalMustHaveConsistentWhitespaceOnBothSides:
      return StaticTokenError.equalMustHaveConsistentWhitespaceOnBothSides
    case .expectedBinaryExponentInHexFloatLiteral: return StaticTokenError.expectedBinaryExponentInHexFloatLiteral
    case .expectedClosingBraceInUnicodeEscape: return StaticTokenError.expectedClosingBraceInUnicodeEscape
    case .expectedDigitInFloatLiteral: return StaticTokenError.expectedDigitInFloatLiteral
    case .expectedHexCodeInUnicodeEscape: return StaticTokenError.expectedHexCodeInUnicodeEscape
    case .expectedHexDigitInHexLiteral: return StaticTokenError.expectedHexDigitInHexLiteral
    case .extraneousLeadingWhitespaceError: return ExtraneousLeadingWhitespaceError(tokenText: token.rawText)
    case .extraneousLeadingWhitespaceWarning:
      return ErrorToWarningDowngrade(error: ExtraneousLeadingWhitespaceError(tokenText: token.rawText))
    case .extraneousTrailingWhitespaceError: return ExtraneousTrailingWhitespaceError(tokenText: token.rawText)
    case .extraneousTrailingWhitespaceWarning:
      return ErrorToWarningDowngrade(error: ExtraneousTrailingWhitespaceError(tokenText: token.rawText))
    case .extraTokensFollowingPoundDiagnosticDirective:
      let macroName =
        token.parent?.as(MacroExpansionDeclSyntax.self)?.macroName
        ?? token.parent?.as(MacroExpansionExprSyntax.self)?.macroName
      // Only a token that was detached from its directive has no macro name.
      return ExtraTokensFollowingPoundDiagnosticDirective(directiveName: macroName?.text ?? "warning")
    case .insufficientIndentationInMultilineStringLiteral:
      // This should be diagnosed when visiting the `StringLiteralExprSyntax`
      // inside `ParseDiagnosticsGenerator` but fall back to an error message
      // here in case the error is not diagnosed.
      return InvalidIndentationInMultiLineStringLiteralError(kind: .insufficientIndentation, lines: 1)
    case .invalidBackslashInRawIdentifier: return StaticTokenError.invalidBackslashInRawIdentifier
    case .invalidBinaryDigitInIntegerLiteral: return InvalidDigitInIntegerLiteral(kind: .binary(scalarAtErrorOffset))
    case .invalidCharacter: return StaticTokenError.invalidCharacter
    case .invalidDecimalDigitInIntegerLiteral: return InvalidDigitInIntegerLiteral(kind: .decimal(scalarAtErrorOffset))
    case .invalidEscapeSequenceInStringLiteral: return StaticTokenError.invalidEscapeSequenceInStringLiteral
    case .invalidFloatingPointExponentCharacter:
      return InvalidFloatingPointExponentDigit(kind: .character(scalarAtErrorOffset))
    case .invalidFloatingPointExponentDigit: return InvalidFloatingPointExponentDigit(kind: .digit(scalarAtErrorOffset))
    case .invalidHexDigitInIntegerLiteral: return InvalidDigitInIntegerLiteral(kind: .hex(scalarAtErrorOffset))
    case .invalidIdentifierStartCharacter: return StaticTokenError.invalidIdentifierStartCharacter
    case .invalidNumberOfHexDigitsInUnicodeEscape: return StaticTokenError.invalidNumberOfHexDigitsInUnicodeEscape
    case .invalidOctalDigitInIntegerLiteral: return InvalidDigitInIntegerLiteral(kind: .octal(scalarAtErrorOffset))
    case .invalidUtf8: return StaticTokenError.invalidUtf8
    case .invalidWhitespaceInRawIdentifier: return StaticTokenError.invalidWhitespaceInRawIdentifier
    case .multilineRegexClosingNotOnNewline: return StaticTokenError.multilineRegexClosingNotOnNewline
    case .nonBreakingSpace: return StaticTokenWarning.nonBreakingSpace
    case .nulCharacter: return StaticTokenWarning.nulCharacter
    case .postfixIfConfigNotOnNewline: return StaticTokenError.postfixIfConfigNotOnNewline
    case .rawIdentifierCannotBeAllWhitespace: return StaticTokenError.rawIdentifierCannotBeAllWhitespace
    case .rawIdentifierCannotBeEmpty: return StaticTokenError.rawIdentifierCannotBeEmpty
    case .rawIdentifierCannotBeOperator:
      return StaticTokenError.rawIdentifierCannotBeOperator
    case .sourceConflictMarker: return StaticTokenError.sourceConflictMarker
    case .spaceAtEndOfRegexLiteral: return StaticTokenError.spaceAtEndOfRegexLiteral
    case .spaceAtStartOfRegexLiteral: return StaticTokenError.spaceAtStartOfRegexLiteral
    case .tokenDiagnosticOffsetOverflow: return StaticTokenError.tokenDiagnosticOffsetOverflow
    case .trailingClosureAfterNewlines: return StaticTokenWarning.trailingClosureAfterNewlines
    case .unexpectedBlockCommentEnd: return StaticTokenError.unexpectedBlockCommentEnd
    case .unicodeCurlyQuote: return StaticTokenError.unicodeCurlyQuote
    case .unprintableAsciiCharacter: return StaticTokenError.unprintableAsciiCharacter
    case .unterminatedBlockComment: return StaticTokenError.unterminatedBlockComment
    #if RESILIENT_LIBRARIES
    @unknown default:
      fatalError()
    #endif
    }
  }

  public func position(in token: TokenSyntax) -> AbsolutePosition {
    switch kind {
    case .extraneousLeadingWhitespaceError, .extraneousLeadingWhitespaceWarning:
      if let previousToken = token.previousToken(viewMode: .all) {
        return previousToken.endPositionBeforeTrailingTrivia
      }
    case .extraTokensFollowingPoundDiagnosticDirective:
      if let nextToken = token.nextToken(viewMode: .sourceAccurate) {
        return nextToken.positionAfterSkippingLeadingTrivia
      }
    default:
      break
    }
    return token.position.advanced(by: Int(byteOffset))
  }

  public func fixIts(in token: TokenSyntax) -> [FixIt] {
    switch self.kind {
    case .nonBreakingSpace:
      let replaceNonBreakingSpace = { (piece: TriviaPiece) -> TriviaPiece in
        if case .unexpectedText(let text) = piece, !text.isEmpty, text.unicodeScalars.allSatisfy({ $0 == "\u{a0}" }) {
          return .spaces(text.unicodeScalars.count)
        } else {
          return piece
        }
      }
      // Replace only the trivia that contains the non-breaking space, so that
      // the edit does not touch the token's text.
      var changes: [FixIt.Change] = []
      let leadingTrivia = Trivia(pieces: token.leadingTrivia.map(replaceNonBreakingSpace))
      if leadingTrivia != token.leadingTrivia {
        changes.append(.replaceLeadingTrivia(token: token, newTrivia: leadingTrivia))
      }
      let trailingTrivia = Trivia(pieces: token.trailingTrivia.map(replaceNonBreakingSpace))
      if trailingTrivia != token.trailingTrivia {
        changes.append(.replaceTrailingTrivia(token: token, newTrivia: trailingTrivia))
      }
      if changes.isEmpty {
        return []
      }
      return [FixIt(message: .replaceNonBreakingSpaceBySpace, changes: changes)]
    case .unicodeCurlyQuote:
      let (rawKind, text) = token.tokenKind.decomposeToRaw()
      guard let text = text else {
        return []
      }
      let replacedText =
        text
        .replacingFirstOccurrence(of: "“", with: #"""#)
        .replacingLastOccurrence(of: "”", with: #"""#)

      let fixedToken = token.with(\.tokenKind, TokenKind.fromRaw(kind: rawKind, text: replacedText))
      return [
        FixIt(
          message: .replaceCurlyQuoteByNormalQuote,
          changes: [.replace(oldNode: Syntax(token), newNode: Syntax(fixedToken))]
        )
      ]
    case .equalMustHaveConsistentWhitespaceOnBothSides:
      let hasLeadingSpace =
        token.previousToken(viewMode: .all)?.trailingTrivia.contains(where: { $0.isSpaceOrTab }) ?? false
      let hasTrailingSpace = token.trailingTrivia.contains { $0.isSpaceOrTab }
      var changes: [FixIt.Change] = []

      if !hasLeadingSpace {
        changes += [
          .replaceLeadingTrivia(token: token, newTrivia: .space)
        ]
      }

      if !hasTrailingSpace {
        changes += [
          .replaceTrailingTrivia(token: token, newTrivia: .space)
        ]
      }

      return [
        FixIt(message: .insertWhitespace, changes: changes)
      ]
    case .extraneousLeadingWhitespaceError, .extraneousLeadingWhitespaceWarning:
      var changes: [FixIt.Change] = []
      changes.append(.replaceLeadingTrivia(token: token, newTrivia: []))
      if let previousToken = token.previousToken(viewMode: .sourceAccurate) {
        changes.append(.replaceTrailingTrivia(token: previousToken, newTrivia: []))
      }
      return [FixIt(message: .removeExtraneousWhitespace, changes: changes)]
    case .extraneousTrailingWhitespaceError, .extraneousTrailingWhitespaceWarning:
      var changes: [FixIt.Change] = []
      changes.append(.replaceTrailingTrivia(token: token, newTrivia: []))
      if let nextToken = token.nextToken(viewMode: .sourceAccurate) {
        changes.append(.replaceLeadingTrivia(token: nextToken, newTrivia: []))
      }
      return [FixIt(message: .removeExtraneousWhitespace, changes: changes)]
    case .postfixIfConfigNotOnNewline:
      guard let previousToken = token.previousToken(viewMode: .sourceAccurate) else {
        return []
      }
      return [
        FixIt(
          message: .insertNewline,
          changes: [
            .replaceTrailingTrivia(
              token: previousToken,
              newTrivia: previousToken.trailingTrivia + .newlines(1) + previousToken.indentationOfLine
            )
          ]
        )
      ]
    case .spaceAtEndOfRegexLiteral:
      if let regexLiteral = token.regexParent {
        // wouldn't suggest `insertBackslash` because the potential presence of (?x) somewhere preceding the trailing
        // space could mean the trailing space has no semantic meaning. Escaping the space could change the semantics.
        return [regexLiteral.convertToExtendedRegexLiteralFixIt]
      } else {
        return []
      }
    case .spaceAtStartOfRegexLiteral:
      guard let regexLiteral = token.regexParent else {
        return []
      }

      let regexText = regexLiteral.regex.text
      let lastIndex = regexText.index(before: regexText.endIndex)
      if regexText.startIndex != lastIndex && regexText[lastIndex].isWhitespace {
        // if the regex has a distinct trailing space, same as the handling at `case .spaceAtEndOfRegexLiteral`
        return [regexLiteral.convertToExtendedRegexLiteralFixIt]
      } else {
        let escapedRegexText = #"\\#(regexText)"#
        return [
          regexLiteral.convertToExtendedRegexLiteralFixIt,
          FixIt(
            message: .insertBackslash,
            changes: [
              .replace(
                oldNode: Syntax(regexLiteral),
                newNode: Syntax(
                  regexLiteral
                    .with(\.regex, .regexLiteralPattern(escapedRegexText))
                )
              )
            ]
          ),
        ]
      }
    default:
      return []
    }
  }
}

private extension TokenSyntax {
  var regexParent: RegexLiteralExprSyntax? {
    var parent = Syntax(self)
    while parent.kind != .regexLiteralExpr, let upper = parent.parent {
      parent = upper
    }
    return parent.as(RegexLiteralExprSyntax.self)
  }
}

private extension RegexLiteralExprSyntax {
  /// Creates a Fix-it that suggests converting to extended regex literal
  ///
  /// Covers the following cases:
  /// ```swift
  /// let leadingSpaceRegex = / ,/
  /// // converts to
  /// let leadingSpaceExtendedRegex = #/ ,/#
  ///
  /// let leadingAndTrailingSpaceRegex = / , /
  /// // converts to
  /// let leadingAndTrailingSpaceExtendedRegex = #/ , /#
  ///
  /// let trailingSpaceRegex = /, /
  /// // converts to
  /// let trailingSpaceExtendedRegex = #/ ,/#
  ///
  /// let trailingSpaceMissingClosingSlashRegex = /,
  /// // converts to
  /// let trailingSpaceExtendedRegex = #/, /#
  /// ```
  var convertToExtendedRegexLiteralFixIt: FixIt {
    FixIt(
      message: .convertToExtendedRegexLiteral,
      changes: [
        .replace(
          oldNode: Syntax(self),
          newNode: Syntax(
            with(\.openingSlash, .regexSlashToken())
              .with(\.openingPounds, .regexPoundDelimiter("#", leadingTrivia: leadingTrivia))
              .with(\.closingPounds, .regexPoundDelimiter("#", trailingTrivia: trailingTrivia))
              .with(\.closingSlash, .regexSlashToken())
          )
        )
      ]
    )
  }
}
