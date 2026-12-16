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
internal import SwiftDiagnostics
@_spi(RawSyntax) internal import SwiftSyntax

extension FixIt {
  /// A more complex set of changes that affects multiple syntax nodes and thus
  /// produces multiple `FixIt.Change`s. This allows us to e.g. mark a node as
  /// missing but keep the trivia by transferring it to the previous or next
  /// token.
  struct MultiNodeChange {
    var primitiveChanges: [Change]

    init(primitiveChanges: [Change]) {
      self.primitiveChanges = primitiveChanges
    }

    init(_ primitiveChanges: Change...) {
      self.init(primitiveChanges: primitiveChanges)
    }

    init(combining: [MultiNodeChange]) {
      self.init(primitiveChanges: combining.flatMap(\.primitiveChanges))
    }
  }

  init(message: FixItMessage, changes: [MultiNodeChange]) {
    self.init(message: message, changes: MultiNodeChange(combining: changes))
  }

  init(message: FixItMessage, changes: MultiNodeChange) {
    self.init(message: message, changes: changes.primitiveChanges)
  }
}

// MARK: - Make missing

extension FixIt.MultiNodeChange {
  /// Replaced a present token with a missing node.
  ///
  /// If `transferTrivia` is `true`, the leading and trailing trivia of the
  /// removed node will be transferred to the trailing trivia of the previous token.
  static func makeMissing(_ token: TokenSyntax, transferTrivia: Bool = true) -> Self {
    return makeMissing([token], transferTrivia: transferTrivia)
  }

  /// Replace present tokens with missing tokens.
  ///
  /// If `transferTrivia` is `true`, the leading trivia of the first token and
  /// the trailing trivia of the last token will be transferred to their adjecent
  /// tokens.
  static func makeMissing(_ tokens: [TokenSyntax], transferTrivia: Bool = true) -> Self {
    precondition(tokens.allSatisfy(\.isPresent))
    return .makeMissing(tokens.map(Syntax.init), transferTrivia: transferTrivia)
  }

  /// If `transferTrivia` is `true`, the leading and trailing trivia of the
  /// removed node will be transferred to the trailing trivia of the previous token.
  static func makeMissing(_ node: (some SyntaxProtocol)?, transferTrivia: Bool = true) -> Self {
    guard let node = node else {
      return FixIt.MultiNodeChange(primitiveChanges: [])
    }
    return .makeMissing([Syntax(node)], transferTrivia: transferTrivia)
  }

  /// Transfers the leading and trailing trivia of `nodes` to the previous token
  /// While doing this, it tries to be smart, merging trivia where it makes sense
  /// and refusing to add e.g. a space after punctuation, where it usually
  /// doesn't make sense.
  private static func transferTriviaAtSides(from nodes: [some SyntaxProtocol]) -> Self {
    let removedTriviaAtSides = (nodes.first?.leadingTrivia ?? []).merging(nodes.last?.trailingTrivia ?? [])
    if !removedTriviaAtSides.isEmpty, let previousToken = nodes.first?.previousToken(viewMode: .sourceAccurate) {
      let mergedTrivia = previousToken.trailingTrivia.merging(removedTriviaAtSides)
      if previousToken.tokenKind.isPunctuation, mergedTrivia.allSatisfy({ $0.isSpaceOrTab }) {
        // Punctuation is generally not followed by spaces in Swift.
        // If this action would only add spaces to the punctuation, drop it.
        // This generally yields better results.
        return FixIt.MultiNodeChange()
      }
      return FixIt.MultiNodeChange(.replaceTrailingTrivia(token: previousToken, newTrivia: mergedTrivia))
    } else {
      return FixIt.MultiNodeChange()
    }
  }

  /// Replace present nodes with their missing equivalents.
  ///
  /// If `transferTrivia` is `true`, the leading trivia of the first node and
  /// the trailing trivia of the last node will be transferred to their adjecent
  /// tokens.
  ///
  /// If `removeTrailingSpaces` is `true`, the spaces after the last node are
  /// removed along with the nodes when there is also whitespace before the
  /// first node, so that removing `x` from `a x b` leaves `a b` but removing
  /// `...` from `T... }` leaves `T }`.
  static func makeMissing(_ nodes: [Syntax], transferTrivia: Bool = true, removeTrailingSpaces: Bool = false) -> Self {
    precondition(!nodes.isEmpty)
    var changes = nodes.map {
      FixIt.Change.replace(
        oldNode: $0,
        newNode: MissingMaker().rewrite($0, detach: true)
      )
    }
    if transferTrivia {
      if removeTrailingSpaces, let first = nodes.first, let last = nodes.last,
        last.trailingTrivia.allSatisfy({ $0.isSpaceOrTab }),
        nodes.allSatisfy({ $0.is(TokenSyntax.self) }),
        Self.isPrecededByWhitespace(first)
      {
        // The spaces after the removed tokens go with them; whatever precedes
        // them (indentation, a newline, a space) stays where it is.
        changes = nodes.enumerated().map { (index, node) in
          let token = node.cast(TokenSyntax.self)
          let emptyToken = TokenSyntax(
            .identifier(""),
            leadingTrivia: index == 0 ? first.leadingTrivia : token.leadingTrivia,
            trailingTrivia: node.id == last.id ? [] : token.trailingTrivia,
            presence: .present
          )
          return FixIt.Change.replace(oldNode: node, newNode: Syntax(emptyToken))
        }
      } else {
        changes += FixIt.MultiNodeChange.transferTriviaAtSides(from: nodes).primitiveChanges
      }
    }
    return FixIt.MultiNodeChange(primitiveChanges: changes)
  }

  /// Whether the character just before `node` is whitespace: the end of its
  /// leading trivia or, if it has none, of the previous token's trailing
  /// trivia. The start of the file doesn't count.
  private static func isPrecededByWhitespace(_ node: Syntax) -> Bool {
    if let piece = node.leadingTrivia.pieces.last {
      return piece.isWhitespace
    }
    guard let previous = node.previousToken(viewMode: .sourceAccurate) else {
      return false
    }
    return previous.trailingTrivia.pieces.last?.isWhitespace ?? false
  }
}

// MARK: - Make present

class PresentMakingFormatter: BasicFormat {
  typealias MovedTrivia = [SyntaxIdentifier: (leading: Trivia?, trailing: Trivia?)]
  private let movedTrivia: MovedTrivia

  init(movedTrivia: MovedTrivia) {
    self.movedTrivia = movedTrivia
    super.init(viewMode: .fixedUp)
  }

  override func visit(_ token: TokenSyntax) -> TokenSyntax {
    var present = super.visit(token)
    if let trivia = movedTrivia[token.id] {
      if let leading = trivia.leading {
        present.leadingTrivia = leading
      }
      if let trailing = trivia.trailing {
        present.trailingTrivia = trailing
      }
    }
    return present
  }

  override func isMutable(_ token: TokenSyntax) -> Bool {
    // Assume that all missing nodes will be made present by the Fix-It.
    return token.isMissing
  }

  /// Change the text of all missing tokens to a placeholder with their
  /// name for diagnostics.
  override func transformTokenText(_ token: TokenSyntax) -> String? {
    guard token.isMissing else {
      return nil
    }

    let (rawKind, text) = token.tokenKind.decomposeToRaw()

    guard let text = text else {
      // The token has a default text that we cannot change.
      return nil
    }

    if text.isEmpty && rawKind != .stringSegment {
      // String segments are allowed to have empty text. Replace all other empty
      // tokens (e.g. missing identifiers) by a placeholder.
      return "<#\(token.tokenKind.nameForDiagnostics)#>"
    }

    return nil
  }

  /// Make all tokens present.
  override func transformTokenPresence(_ token: TokenSyntax) -> SourcePresence? {
    guard token.isMissing else {
      return nil
    }
    return .present
  }
}

extension FixIt.MultiNodeChange {
  /// Make a node present. If `leadingTrivia` or `trailingTrivia` is specified,
  /// override the default leading/trailing trivia inferred from `BasicFormat`.
  /// If `tokenKind` is specified and the node is a token, it gets that kind.
  static func makePresent(
    _ node: some SyntaxProtocol,
    leadingTrivia: Trivia? = nil,
    trailingTrivia: Trivia? = nil,
    tokenKind: TokenKind? = nil,
    carriesPreviousComment: Bool = true,
    movedTrivia: PresentMakingFormatter.MovedTrivia = [:]
  ) -> Self {
    var presentNode = PresentMakingFormatter(movedTrivia: movedTrivia).rewrite(node, detach: true)

    // Spell a token differently from its missing placeholder.
    if let tokenKind, let token = presentNode.as(TokenSyntax.self) {
      presentNode = Syntax(token.with(\.tokenKind, tokenKind))
    }

    if let leadingTrivia {
      presentNode = presentNode.with(\.leadingTrivia, leadingTrivia)
    }
    if let trailingTrivia {
      presentNode = presentNode.with(\.trailingTrivia, trailingTrivia)
    }

    var changes: [FixIt.Change] = []

    if node.shouldBeInsertedAfterNextTokenTrivia,
      let nextToken = node.nextToken(viewMode: .sourceAccurate),
      leadingTrivia == nil
    {
      // Move the next token's leading trivia to this node's leading trivia.
      changes.append(.replaceLeadingTrivia(token: nextToken, newTrivia: []))
      presentNode = presentNode.with(\.leadingTrivia, nextToken.leadingTrivia)

      // If this node and the next token need to be separated, insert a space.
      if let lastToken = node.lastToken(viewMode: .all),
        lastToken.trailingTrivia.isEmpty,
        BasicFormat().requiresWhitespace(between: lastToken, and: nextToken)
      {
        presentNode = presentNode.with(\.trailingTrivia, .space)
      }
    }

    if node.shouldBeInsertedBeforePreviousTokenTrivia,
      let previousToken = node.previousToken(viewMode: .fixedUp)
    {
      // If the previous token and this node don't need to be separated, remove
      // the separation. A comment that follows the previous token stays after
      // the inserted node, instead of ending up in front of it.
      changes.append(.replaceTrailingTrivia(token: previousToken, newTrivia: []))
      if carriesPreviousComment, previousToken.trailingTrivia.contains(where: { $0.isComment }) {
        presentNode = presentNode.with(\.trailingTrivia, previousToken.trailingTrivia)
      }
    }

    changes.append(
      .replace(
        oldNode: Syntax(node),
        newNode: presentNode
      )
    )

    return FixIt.MultiNodeChange(primitiveChanges: changes)
  }
}

extension FixIt.MultiNodeChange {
  /// Move a run of tokens without reformatting its interior. If either side
  /// isn't a single matching run, keep the independent insertion/removal edits.
  static func moveConsecutiveTokens(_ source: [TokenSyntax], to destinations: [some SyntaxProtocol]) -> [Self]? {
    guard source.count > 1 else { return nil }
    let target = destinations.flatMap { $0.tokens(viewMode: .fixedUp) }
    guard source.elementsEqual(target, by: { $0.tokenKind == $1.tokenKind }),
      zip(source, source.dropFirst()).allSatisfy({ $0.nextToken(viewMode: .sourceAccurate) == $1 }),
      zip(target, target.dropFirst()).allSatisfy({ $0.nextToken(viewMode: .fixedUp) == $1 })
    else {
      return nil
    }

    // Only the trivia between moved tokens belongs to the run. Let makeMissing
    // and makePresent handle its outer edges in their respective contexts.
    var movedTrivia = PresentMakingFormatter.MovedTrivia()
    for i in source.indices {
      movedTrivia[target[i].id] = (
        leading: i == source.startIndex ? nil : source[i].leadingTrivia,
        trailing: i == source.count - 1 ? nil : source[i].trailingTrivia
      )
    }
    return [.makeMissing(source)] + destinations.map { .makePresent($0, movedTrivia: movedTrivia) }
  }
}
