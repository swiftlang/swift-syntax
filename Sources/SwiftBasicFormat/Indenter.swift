//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2024 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

@_spi(RawSyntax) public import SwiftSyntax

extension SyntaxProtocol {
  /// Indent this node’s lines by the provided amount.
  ///
  /// - Parameter indentFirstLine: Whether the first token of this node should be indented.
  ///   Pass `true` if you know that this node will be placed at the beginning of a line, even if its
  ///   current leading trivia does not start with a newline (such as at the very start of a file).
  public func indented(by indentation: Trivia, indentFirstLine: Bool = false) -> Self {
    Indenter(indentation: indentation, indentFirstLine: indentFirstLine)
      .rewrite(self)
      .cast(Self.self)
  }
}

private class Indenter: SyntaxRewriter {
  private let indentation: Trivia
  @exclusivity(unchecked)
  private var shouldIndent: Bool
  /// Holds the tokens whose trivia changed. Tokens whose trivia doesn't change
  /// are returned as they are, so the rewriter keeps their subtrees.
  private let arena = RawSyntaxArena()

  init(indentation: Trivia, indentFirstLine: Bool) {
    self.indentation = indentation
    self.shouldIndent = indentFirstLine
    super.init(rawAllocationArena: arena)
  }

  private func indentAfterNewlines(_ content: String) -> String {
    content.split(separator: "\n").joined(separator: "\n" + indentation.description)
  }

  /// The indented `trivia`, or `nil` if indenting doesn't change it.
  private func indent(_ trivia: Trivia, skipEmpty: Bool) -> Trivia? {
    if skipEmpty, trivia.isEmpty { return nil }

    // Only allocated once the first piece changes.
    var result: [TriviaPiece]? = nil
    func appendIndentationIfNeeded(before index: Int) {
      guard shouldIndent else { return }
      shouldIndent = false
      if indentation.isEmpty { return }
      if result == nil {
        result = []
        // most times, we won’t have anything to insert so this will
        // reserve enough space
        result!.reserveCapacity(trivia.count + indentation.count)
        result!.append(contentsOf: trivia.pieces[0..<index])
      }
      result!.append(contentsOf: indentation.pieces)
    }
    func append(_ piece: TriviaPiece, original: TriviaPiece, at index: Int) {
      if result == nil, piece != original {
        result = Array(trivia.pieces[0..<index])
      }
      result?.append(piece)
    }

    for (index, piece) in trivia.pieces.enumerated() {
      appendIndentationIfNeeded(before: index)
      switch piece {
      case .newlines, .carriageReturns, .carriageReturnLineFeeds:
        shouldIndent = true
        // style decision: don’t indent totally blank lines
        append(piece, original: piece, at: index)
      case .blockComment(let content) where content.utf8.contains(UInt8(ascii: "\n")):
        append(.blockComment(indentAfterNewlines(content)), original: piece, at: index)
      case .docBlockComment(let content) where content.utf8.contains(UInt8(ascii: "\n")):
        append(.docBlockComment(indentAfterNewlines(content)), original: piece, at: index)
      case .unexpectedText(let content) where content.utf8.contains(UInt8(ascii: "\n")):
        append(.unexpectedText(indentAfterNewlines(content)), original: piece, at: index)
      default:
        append(piece, original: piece, at: index)
      }
    }
    appendIndentationIfNeeded(before: trivia.count)
    return result.map(Trivia.init(pieces:))
  }

  override func visit(_ token: TokenSyntax) -> TokenSyntax {
    let indentedLeadingTrivia = indent(token.leadingTrivia, skipEmpty: false)

    // compute this before indenting the trailing trivia since the
    // newline here is before the start of the trailing trivia (since
    // it is part of the string’s value)
    if token.rawTokenKind == .stringSegment,
      case .stringSegment(let content) = token.tokenKind,
      let last = content.last,
      last.isNewline
    {
      shouldIndent = true
    }

    // source files as parsed can’t have anything requiring indentation
    // here, but it’s easy to do `.with(\.trailingTrivia, .newline)` so
    // we should still check if there’s something to indent.
    let indentedTrailingTrivia = indent(token.trailingTrivia, skipEmpty: true)

    if indentedLeadingTrivia == nil && indentedTrailingTrivia == nil {
      return token
    }
    var raw = token.raw
    if let indentedLeadingTrivia, let replaced = raw.withLeadingTrivia(indentedLeadingTrivia, arena: arena) {
      raw = replaced
    }
    if let indentedTrailingTrivia, let replaced = raw.withTrailingTrivia(indentedTrailingTrivia, arena: arena) {
      raw = replaced
    }
    return Syntax(raw: raw, rawNodeArena: arena).cast(TokenSyntax.self)
  }
}
