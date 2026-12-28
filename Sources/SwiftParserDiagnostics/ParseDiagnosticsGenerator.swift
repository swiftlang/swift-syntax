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
@_spi(ExperimentalLanguageFeatures) public import SwiftSyntax

private func getTokens(between first: TokenSyntax, and second: TokenSyntax) -> [TokenSyntax] {
  var first = first
  if first.presence == .missing {
    let nextPresentToken = first.nextToken(viewMode: .sourceAccurate)
    guard let nextPresentToken else {
      return []
    }
    first = nextPresentToken
  }
  precondition(first.presence == .present)

  var second = second
  if second.presence == .missing {
    let previousPresentToken = second.previousToken(viewMode: .sourceAccurate)
    guard let previousPresentToken else {
      return []
    }
    second = previousPresentToken
  }
  precondition(second.presence == .present)

  var tokens: [TokenSyntax] = []
  var currentToken = first

  while currentToken != second {
    tokens.append(currentToken)
    guard let nextToken = currentToken.nextToken(viewMode: .sourceAccurate) else {
      assertionFailure("second Token must occur after first Token")
      return tokens
    }
    currentToken = nextToken
  }
  tokens.append(second)
  return tokens
}

/// Determines whether a closure refers to its own anonymous parameters
/// (`$0`, `$1`, ...), ignoring any references within nested closures.
private class AnonymousClosureParameterFinder: SyntaxAnyVisitor {
  private let closure: ClosureExprSyntax
  private var found = false

  private init(closure: ClosureExprSyntax) {
    self.closure = closure
    super.init(viewMode: .sourceAccurate)
  }

  static func usesAnonymousParameters(_ closure: ClosureExprSyntax) -> Bool {
    let finder = AnonymousClosureParameterFinder(closure: closure)
    finder.walk(closure)
    return finder.found
  }

  override func visitAny(_ node: Syntax) -> SyntaxVisitorContinueKind {
    if found {
      return .skipChildren
    }
    if node.is(ClosureExprSyntax.self) && node.id != closure.id {
      return .skipChildren
    }
    return .visitChildren
  }

  override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
    if case .dollarIdentifier = token.tokenKind {
      found = true
    }
    return .skipChildren
  }
}

fileprivate extension TokenSyntax {
  /// Assuming this token is a `poundAvailableKeyword` or `poundUnavailableKeyword`
  /// returns the opposite keyword.
  var negatedAvailabilityKeyword: TokenSyntax {
    switch self.tokenKind {
    case .poundAvailable:
      return self.with(\.tokenKind, .poundUnavailable)
    case .poundUnavailable:
      return self.with(\.tokenKind, .poundAvailable)
    default:
      preconditionFailure(
        "The availability token of an AvailabilityConditionSyntax should always be #available or #unavailable"
      )
    }
  }
}

fileprivate extension DiagnosticSeverity {
  func matches(_ lexerErorSeverity: SwiftSyntax.TokenDiagnostic.Severity) -> Bool {
    switch (self, lexerErorSeverity) {
    case (.error, .error):
      return true
    case (.warning, .warning):
      return true
    default:
      return false
    }
  }
}

public class ParseDiagnosticsGenerator: SyntaxAnyVisitor {
  private var diagnostics: [Diagnostic] = []

  /// IDs of nodes for which we already generated diagnostics in a parent's visit
  /// method and that should thus not be visited.
  private var handledNodes: [SyntaxIdentifier] = []

  /// When set to `true`, no more diagnostics will be emitted.
  /// Useful to stop any diagnostics after a maximum nesting level overflow was detected.
  private var suppressRemainingDiagnostics: Bool = false

  private init() {
    super.init(viewMode: .all)
  }

  public static func diagnostics(
    for tree: some SyntaxProtocol
  ) -> [Diagnostic] {
    let diagProducer = ParseDiagnosticsGenerator()
    diagProducer.walk(tree)
    diagProducer.diagnostics.sort {
      if $0.position != $1.position {
        return $0.position < $1.position
      }

      // Emit children diagnostics before parent diagnostics.
      // This makes sure that for missing declarations with attributes, we emit diagnostics on the attribute before we complain about the missing declaration.
      if $0.node.hasParent($1.node) {
        return true
      } else if $1.node.hasParent($0.node) {
        return false
      } else {
        // If multiple tokens are missing at the same location, emit diagnostics about nodes that occur earlier in the tree first.
        return $0.node.id < $1.node.id
      }
    }
    return diagProducer.diagnostics
  }

  // MARK: - Private helper functions

  /// Produce a diagnostic.
  /// If `highlights` is `nil` the `node` will be highlighted.
  func addDiagnostic(
    _ node: some SyntaxProtocol,
    position: AbsolutePosition? = nil,
    _ message: DiagnosticMessage,
    highlights: [Syntax]? = nil,
    notes: [Note] = [],
    fixIts: [FixIt] = [],
    handledNodes: [SyntaxIdentifier] = []
  ) {
    let diagnostic = Diagnostic(
      node: Syntax(node),
      position: position,
      message: message,
      highlights: highlights,
      notes: notes,
      fixIts: fixIts
    )
    addDiagnostic(diagnostic, handledNodes: handledNodes)
  }

  /// Produce a diagnostic.
  func addDiagnostic(
    _ diagnostic: Diagnostic,
    handledNodes: [SyntaxIdentifier] = []
  ) {
    if suppressRemainingDiagnostics {
      return
    }
    diagnostics.removeAll(where: { handledNodes.contains($0.node.id) })
    diagnostics.append(diagnostic)
    self.handledNodes.append(contentsOf: handledNodes)
  }

  /// Whether the node should be skipped for diagnostic emission.
  /// Every visit method must check this at the beginning.
  func shouldSkip(_ node: some SyntaxProtocol) -> Bool {
    if !node.hasError && !node.hasWarning {
      return true
    }
    return handledNodes.contains(node.id)
  }

  /// Utility function to emit a diagnostic that removes a misplaced node and instead inserts an equivalent node at the corrected location.
  ///
  /// If `incorrectContainer` contains some nodes that satisfy `unexpectedNodeCondition`, emit a diagnostic with
  /// message `message` that marks the present tokens in this node as misplaced.
  ///
  /// If `correctNodes` contains missing tokens, also emit a Fix-It with message `fixIt` that marks the present tokens
  /// in unexpected nodes as missing while inserting the missing tokens in `correctNodes`.
  public func exchangeNodes<S: SyntaxProtocol>(
    unexpected: UnexpectedNodesSyntax?,
    unexpectedNodeCondition: (S) -> Bool,
    correctNodes: [S?],
    message: (_ misplacedTokens: [TokenSyntax]) -> some DiagnosticMessage,
    moveFixIt: (_ misplacedTokens: [TokenSyntax]) -> FixItMessage,
    removeRedundantFixIt: (_ misplacedTokens: [TokenSyntax]) -> FixItMessage? = { _ in nil }
  ) {
    guard let incorrectContainer = unexpected else { return }
    let misplacedNodes = incorrectContainer.compactMap { $0.as(S.self) }.filter(unexpectedNodeCondition)
    let misplacedTokens = misplacedNodes.flatMap {
      Array($0.tokens(viewMode: .sourceAccurate))
    }
    guard !misplacedTokens.isEmpty else { return }
    let correctNodes = correctNodes.compactMap { $0 }

    // Ignore `correctNodes` whose tokens are not all missing.
    let correctAndMissingNodes = correctNodes.filter { $0.isMissingAllTokens }
    var changes: [FixIt.MultiNodeChange] = []
    if let misplacedToken = misplacedTokens.only, let correctToken = correctNodes.only?.as(TokenSyntax.self),
      misplacedToken.nextToken(viewMode: .all) == correctToken
        || misplacedToken.previousToken(viewMode: .all) == correctToken,
      correctToken.isMissing
    {
      // We are exchanging two adjacent tokens, transfer the trivia from the incorrect token to the corrected token.
      changes.append(
        FixIt.MultiNodeChange.makePresent(
          correctToken,
          // Transfer any existing trivia. If there is no trivia in the misplaced token, pass `nil` so that `makePresent` can add required trivia, if necessary.
          leadingTrivia: misplacedToken.leadingTrivia.isEmpty ? nil : misplacedToken.leadingTrivia,
          trailingTrivia: misplacedToken.trailingTrivia.isEmpty ? nil : misplacedToken.trailingTrivia
        )
      )
      changes.append(FixIt.MultiNodeChange.makeMissing(misplacedTokens, transferTrivia: false))
    } else {
      let removeSpaces = misplacedTokens.count == 1
      changes += misplacedTokens.map {
        FixIt.MultiNodeChange.makeMissing([Syntax($0)], removeTrailingSpaces: removeSpaces)
      }
      changes += correctAndMissingNodes.map { FixIt.MultiNodeChange.makePresent($0) }
    }
    var fixIts: [FixIt] = []
    if changes.count > 1 {
      // Only emit a Fix-It if we are moving a token, i.e. also making a token present.
      fixIts.append(FixIt(message: moveFixIt(misplacedTokens), changes: changes))
    } else if !correctNodes.isEmpty, let removeFixIt = removeRedundantFixIt(misplacedTokens) {
      fixIts.append(FixIt(message: removeFixIt, changes: changes))
    }

    addDiagnostic(
      incorrectContainer,
      message(misplacedTokens),
      fixIts: fixIts,
      handledNodes: [incorrectContainer.id] + correctAndMissingNodes.map { $0.id }
    )
  }

  /// If `unexpected` only contains a single token that satisfies `predicate`,
  /// emits a diagnostic with `message` that removes this token.
  public func removeToken(
    _ unexpected: UnexpectedNodesSyntax?,
    where predicate: (TokenSyntax) -> Bool,
    message: (TokenSyntax) -> some DiagnosticMessage
  ) {
    guard let unexpected = unexpected,
      let misplacedToken = unexpected.onlyPresentToken(where: predicate)
    else {
      // If there is no unexpected node or the unexpected doesn't have the
      // expected token, don't emit a diagnostic.
      return
    }
    let fixit = FixIt(
      message: RemoveNodesFixIt(unexpected),
      changes: .makeMissing(unexpected.map(Syntax.init), removeTrailingSpaces: unexpected.count == 1)
    )
    addDiagnostic(
      unexpected,
      message(misplacedToken),
      fixIts: [fixit],
      handledNodes: [unexpected.id]
    )
  }

  private func handleMisplacedEffectSpecifiersAfterArrow(
    effectSpecifiers: (some EffectSpecifiersSyntax)?,
    misplacedSpecifiers: UnexpectedNodesSyntax?
  ) {
    exchangeNodes(
      unexpected: misplacedSpecifiers,
      unexpectedNodeCondition: {
        if let token = $0.as(TokenSyntax.self) {
          // throws/rethrows/async, or the parentheses enclosing the thrown type
          return EffectSpecifier(token: token) != nil || token.tokenKind == .leftParen || token.tokenKind == .rightParen
        } else {
          // the thrown type
          return $0.isProtocol(TypeSyntaxProtocol.self)
        }
      },
      correctNodes: [
        effectSpecifiers?.asyncSpecifier.map(Syntax.init), effectSpecifiers?.throwsClause.map(Syntax.init),
      ],
      message: { EffectsSpecifierAfterArrow(effectsSpecifiersAfterArrow: $0) },
      moveFixIt: { MoveNodesInFrontOfFixIt(movedNodes: $0, inFrontOf: .arrow) },
      removeRedundantFixIt: { RemoveRedundantFixIt(removeTokens: $0) }
    )
  }

  private func handleMisplacedEffectSpecifiers(
    effectSpecifiers: (some EffectSpecifiersSyntax)?,
    output: ReturnClauseSyntax?
  ) {
    handleMisplacedEffectSpecifiersAfterArrow(
      effectSpecifiers: effectSpecifiers,
      misplacedSpecifiers: output?.unexpectedBetweenArrowAndType
    )
    handleMisplacedEffectSpecifiersAfterArrow(
      effectSpecifiers: effectSpecifiers,
      misplacedSpecifiers: output?.unexpectedAfterType
    )
  }

  private func handleEffectSpecifiers(_ node: some EffectSpecifiersSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    let specifierInfo = [
      (
        node.asyncSpecifier, { AsyncEffectSpecifier(token: $0) != nil || $0.text == "async" },
        StaticParserError.misspelledAsync
      ),
      (
        node.throwsClause?.throwsSpecifier, { ThrowsEffectSpecifier(token: $0) != nil },
        StaticParserError.misspelledThrows
      ),
    ]

    let unexpectedNodes = [
      node.unexpectedBeforeAsyncSpecifier, node.unexpectedBetweenAsyncSpecifierAndThrowsClause,
      node.unexpectedAfterThrowsClause,
    ]

    // Diagnostics that are emitted later silence previous diagnostics, so check
    // for the most contextual (and thus helpful) diagnostics last.

    for (specifier, isOfSameKind, misspelledError) in specifierInfo {
      guard let specifier = specifier else {
        continue
      }
      for unexpected in unexpectedNodes {
        exchangeNodes(
          unexpected: unexpected,
          unexpectedNodeCondition: isOfSameKind,
          correctNodes: [specifier],
          message: { _ in misspelledError },
          moveFixIt: { ReplaceTokensFixIt(replaceTokens: $0, replacements: [specifier]) },
          removeRedundantFixIt: { RemoveRedundantFixIt(removeTokens: $0) }
        )
      }
    }

    if let throwsClause = node.throwsClause {
      exchangeNodes(
        unexpected: node.unexpectedAfterThrowsClause,
        unexpectedNodeCondition: { AsyncEffectSpecifier(token: $0) != nil },
        correctNodes: [node.asyncSpecifier],
        message: { AsyncMustPrecedeThrows(asyncKeywords: $0, throwsKeyword: throwsClause.throwsSpecifier) },
        moveFixIt: { MoveNodesInFrontOfFixIt(movedNodes: $0, inFrontOf: throwsClause.throwsSpecifier.tokenKind) },
        removeRedundantFixIt: { RemoveRedundantFixIt(removeTokens: $0) }
      )
    }

    for (specifier, isOfSameKind, _) in specifierInfo {
      guard let specifier = specifier else {
        continue
      }
      if specifier.isPresent {
        for case .some(let unexpected) in unexpectedNodes {
          for duplicateSpecifier in unexpected.presentTokens(satisfying: isOfSameKind) {
            addDiagnostic(
              duplicateSpecifier,
              DuplicateEffectSpecifiers(correctSpecifier: specifier, unexpectedSpecifier: duplicateSpecifier),
              notes: [Note(node: Syntax(specifier), message: EffectSpecifierDeclaredHere(specifier: specifier))],
              fixIts: [
                FixIt(
                  message: RemoveRedundantFixIt(removeTokens: [duplicateSpecifier]),
                  changes: [.makeMissing(duplicateSpecifier)]
                )
              ],
              handledNodes: [unexpected.id]
            )
          }
        }
      }
    }
    return .visitChildren
  }

  // MARK: - Generic diagnostic generation

  public override func visitAny(_ node: Syntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    return .visitChildren
  }

  public override func visit(_ node: MatchingPatternConditionSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // `let case` is a misspelling of `case let`.
    if let valueBinding = node.pattern.as(ValueBindingPatternSyntax.self) {
      exchangeNodes(
        unexpected: node.unexpectedBeforeCaseKeyword,
        unexpectedNodeCondition: { (token: TokenSyntax) in
          token.tokenKind == .keyword(.let) || token.tokenKind == .keyword(.var)
        },
        correctNodes: [valueBinding.bindingSpecifier],
        message: { _ in .letCaseMisspelled },
        moveFixIt: { MoveTokensAfterFixIt(movedTokens: $0, after: .keyword(.case)) }
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: UnexpectedCodeDeclSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    // The rest of a line that follows an operator with a missing right operand
    // (e.g., `x / ? a : b`) is a consequence of the missing-operand error that
    // is already diagnosed, so don't diagnose it as unexpected code as well.
    if let item = node.parent?.as(CodeBlockItemSyntax.self),
      let list = item.parent?.as(CodeBlockItemListSyntax.self),
      let index = list.index(of: item),
      index != list.startIndex,
      let previous = list[list.index(before: index)].item.as(SequenceExprSyntax.self),
      previous.elements.last?.is(MissingExprSyntax.self) == true,
      let firstToken = node.firstToken(viewMode: .sourceAccurate),
      !firstToken.leadingTrivia.contains(where: { $0.isNewline })
    {
      handledNodes.append(contentsOf: node.unexpectedCode.map(\.id))
    }

    // `case a:` in an enum is a `switch` case label in the wrong place.
    if let colon = node.unexpectedCode.first?.as(TokenSyntax.self), colon.tokenKind == .colon, colon.isPresent,
      let previousToken = colon.previousToken(viewMode: .sourceAccurate),
      let enumCase = previousToken.ancestorOrSelf(mapping: { $0.as(EnumCaseDeclSyntax.self) }),
      enumCase.elements.first?.name.isPresent == true
    {
      addDiagnostic(
        enumCase.caseKeyword,
        .caseLabelOutsideOfSwitch,
        handledNodes: [node.unexpectedCode.id]
          + (node.parent?.as(MemberBlockItemSyntax.self)?.semicolon.map { [$0.id] } ?? [])
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: UnexpectedNodesSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if node.allSatisfy({ handledNodes.contains($0.id) }) {
      return .skipChildren
    }
    if node.hasMaximumNestingLevelOverflow {
      addDiagnostic(node, .maximumNestingLevelOverflow)
      suppressRemainingDiagnostics = true
      return .skipChildren
    }
    if let tryKeyword = node.onlyPresentToken(where: { $0.tokenKind == .keyword(.try) }),
      let nextToken = tryKeyword.nextToken(viewMode: .sourceAccurate),
      nextToken.tokenKind.isLexerClassifiedKeyword,
      !(node.parent?.is(TypeEffectSpecifiersSyntax.self) ?? false)
    {
      addDiagnostic(node, TryCannotBeUsed(nextToken: nextToken))
    } else if let semicolons = node.onlyPresentTokens(satisfying: { $0.tokenKind == .semicolon }) {
      addDiagnostic(
        node,
        .unexpectedSemicolon,
        fixIts: [
          FixIt(
            message: RemoveNodesFixIt(semicolons),
            changes: semicolons.map { FixIt.MultiNodeChange.makeMissing([Syntax($0)], removeTrailingSpaces: true) }
          )
        ]
      )
    } else if let firstToken = node.first?.as(TokenSyntax.self),
      !firstToken.isEditorPlaceholder,
      firstToken.tokenKind.isIdentifier == true,
      firstToken.presence == .present,
      let previousToken = node.previousToken(viewMode: .sourceAccurate),
      previousToken.tokenKind.isIdentifier,
      previousToken.parent?.is(DeclSyntax.self) == true
        || previousToken.parent?.is(IdentifierPatternSyntax.self) == true
    {
      // If multiple identifiers are used for a declaration name, offer to join them together.
      let tokens =
        node
        .prefix(while: {
          guard let token = $0.as(TokenSyntax.self) else {
            return false
          }
          return token.tokenKind.isIdentifier == true && token.presence == .present
        })
        .map({ $0.as(TokenSyntax.self)! })
      let joined = previousToken.text + tokens.map(\.text).joined()
      var fixIts: [FixIt] = [
        FixIt(
          message: .joinIdentifiers,
          changes: [
            FixIt.MultiNodeChange(
              .replace(
                oldNode: Syntax(previousToken),
                newNode: Syntax(
                  TokenSyntax(
                    .identifier(joined),
                    trailingTrivia: tokens.last?.trailingTrivia ?? [],
                    presence: .present
                  )
                )
              )
            ),
            .makeMissing(tokens),
          ]
        )
      ]
      if tokens.contains(where: { $0.text.first?.isUppercase == false }) {
        let joinedUsingCamelCase = previousToken.text + tokens.map({ $0.text.withFirstLetterUppercased() }).joined()
        fixIts.append(
          FixIt(
            message: .joinIdentifiersWithCamelCase,
            changes: [
              FixIt.MultiNodeChange(
                .replace(
                  oldNode: Syntax(previousToken),
                  newNode: Syntax(
                    TokenSyntax(
                      .identifier(joinedUsingCamelCase),
                      trailingTrivia: tokens.last?.trailingTrivia ?? [],
                      presence: .present
                    )
                  )
                )
              ),
              .makeMissing(tokens),
            ]
          )
        )
      }
      addDiagnostic(
        node,
        SpaceSeparatedIdentifiersError(firstToken: previousToken, additionalTokens: tokens),
        fixIts: fixIts
      )
    } else if let parent = node.parent,
      node.firstToken(viewMode: .sourceAccurate)?.tokenKind == .poundIf,
      let otherNode = parent.children(viewMode: .sourceAccurate).last?.as(UnexpectedNodesSyntax.self),
      otherNode.lastToken(viewMode: .sourceAccurate)?.tokenKind == .poundEndif
    {
      let diagnoseOn = parent.parent ?? parent
      if node == otherNode {
        addDiagnostic(
          diagnoseOn,
          IfConfigDeclNotAllowedInContext(context: diagnoseOn),
          highlights: [Syntax(node)],
          fixIts: [
            FixIt(
              message: RemoveNodesFixIt([Syntax(node)]),
              changes: .makeMissing([Syntax(node)], transferTrivia: false)
            )
          ],
          handledNodes: [node.id]
        )
      } else {
        addDiagnostic(
          diagnoseOn,
          IfConfigDeclNotAllowedInContext(context: diagnoseOn),
          highlights: [Syntax(node), Syntax(otherNode)],
          fixIts: [
            FixIt(
              message: RemoveNodesFixIt([Syntax(node), Syntax(otherNode)]),
              changes: [
                .makeMissing([Syntax(node)], transferTrivia: false),
                .makeMissing([Syntax(otherNode)], transferTrivia: false),
              ]
            )
          ],
          handledNodes: [node.id, otherNode.id]
        )
      }
    } else {
      addDiagnostic(node, UnexpectedNodesError(unexpectedNodes: node), highlights: [Syntax(node)])
    }
    return .skipChildren
  }

  public override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(token) {
      return .skipChildren
    }

    if token.isMissing {
      handleMissingToken(token)
    } else {
      if let tokenDiagnostic = token.tokenDiagnostic {
        switch tokenDiagnostic.kind {
        case .extraneousLeadingWhitespaceError, .extraneousLeadingWhitespaceWarning:
          if token.previousToken(viewMode: .fixedUp)?.isMissing ?? false {
            // If the previous token is missing, it doesn't make sense to complain about extraneous whitespace between
            // the previous token and this one.
            return .skipChildren
          }
        case .extraneousTrailingWhitespaceError, .extraneousTrailingWhitespaceWarning:
          if token.nextToken(viewMode: .fixedUp)?.isMissing ?? false {
            // If the next token is missing, it doesn't make sense to complain about extraneous whitespace between
            // this token and the next.
            return .skipChildren
          }
        case .trailingClosureAfterNewlines:
          handleTrailingClosureAfterNewlines(leftBrace: token, tokenDiagnostic: tokenDiagnostic)
          return .skipChildren
        default:
          break
        }
        let message = tokenDiagnostic.diagnosticMessage(in: token)
        precondition(message.severity.matches(tokenDiagnostic.severity))
        self.addDiagnostic(
          token,
          position: tokenDiagnostic.position(in: token),
          message,
          fixIts: tokenDiagnostic.fixIts(in: token)
        )
      }
    }

    return .skipChildren
  }

  /// Warn about a trailing closure whose `{` is separated from its callee by
  /// more than one line, pointing at the callee. A closure that has no
  /// signature and doesn't use anonymous parameters was more likely meant to
  /// be a `do` statement, so suggest that in a note. There is no Fix-It: inserting
  /// `do` changes what the code means.
  private func handleTrailingClosureAfterNewlines(leftBrace: TokenSyntax, tokenDiagnostic: TokenDiagnostic) {
    var notes: [Note] = []
    if let callee = leftBrace.parent?.parent?.firstToken(viewMode: .sourceAccurate) {
      notes.append(Note(node: Syntax(callee), message: .calleeIsHere))
    }
    if let closure = leftBrace.parent?.as(ClosureExprSyntax.self), closure.signature == nil,
      !AnonymousClosureParameterFinder.usesAnonymousParameters(closure)
    {
      notes.append(Note(node: Syntax(leftBrace), message: .meantToUseDoStatement))
    }
    addDiagnostic(
      leftBrace,
      position: tokenDiagnostic.position(in: leftBrace),
      tokenDiagnostic.diagnosticMessage(in: leftBrace),
      notes: notes
    )
  }

  // MARK: - Specialized diagnostic generation

  public override func visit(_ node: ArrowExprSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    handleMisplacedEffectSpecifiersAfterArrow(
      effectSpecifiers: node.effectSpecifiers,
      misplacedSpecifiers: node.unexpectedAfterArrow
    )

    return .visitChildren
  }

  public override func visit(_ node: AccessorEffectSpecifiersSyntax) -> SyntaxVisitorContinueKind {
    return handleEffectSpecifiers(node)
  }

  public override func visit(_ node: AssociatedTypeDeclSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // Emit a custom diagnostic for an unexpected 'each' before an associatedtype
    // name.
    removeToken(
      node.unexpectedBetweenAssociatedtypeKeywordAndName,
      where: { $0.tokenKind == .keyword(.each) },
      message: { _ in .associatedTypeCannotUsePack }
    )
    // Emit a custom diagnostic for an unexpected '...' after an associatedtype
    // name.
    removeToken(
      node.unexpectedBetweenNameAndInheritanceClause,
      where: { $0.tokenKind == .ellipsis },
      message: { _ in .associatedTypeCannotUsePack }
    )
    // Emit a custom diagnostic for generic parameters after an associatedtype
    // name.
    if let unexpected = node.unexpectedBetweenNameAndInheritanceClause,
      let genericParameters = unexpected.compactMap({ $0.as(GenericParameterClauseSyntax.self) }).first
    {
      addDiagnostic(
        genericParameters,
        .associatedTypeCannotHaveGenericParameters,
        fixIts: [
          FixIt(message: RemoveNodesFixIt(genericParameters), changes: .makeMissing(genericParameters))
        ],
        handledNodes: [genericParameters.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: CompositionTypeElementSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // `some` or `any` in the middle of a composition belongs at the start.
    if let unexpected = node.unexpectedBeforeType,
      let keyword = unexpected.onlyPresentToken(where: { $0.text == "some" || $0.text == "any" })
    {
      var fixIts = [
        FixIt(message: RemoveNodesFixIt(unexpected), changes: .makeMissing(unexpected))
      ]
      // Unless the composition already starts with `some` or `any`, move the
      // keyword to the first element.
      if let composition = node.parent?.parent?.as(CompositionTypeSyntax.self),
        composition.parent?.is(SomeOrAnyTypeSyntax.self) != true,
        let first = composition.elements.first,
        first.id != node.id,
        first.unexpectedBeforeType == nil
      {
        let firstType = first.type
        let withKeyword = SomeOrAnyTypeSyntax(
          someOrAnySpecifier: .keyword(keyword.text == "any" ? .any : .some, trailingTrivia: .space),
          constraint: firstType.with(\.leadingTrivia, [])
        ).with(\.leadingTrivia, firstType.leadingTrivia)
        fixIts = [
          FixIt(
            message: MoveToBeginningOfCompositionFixIt(keyword: keyword),
            changes: [
              .replace(oldNode: Syntax(unexpected), newNode: Syntax(UnexpectedNodesSyntax([]))),
              .replace(oldNode: Syntax(firstType), newNode: Syntax(withKeyword)),
            ]
          )
        ]
      }
      addDiagnostic(
        keyword,
        OpaqueMidComposition(keyword: keyword),
        fixIts: fixIts,
        handledNodes: [unexpected.id]
      )
    }
    // `P & inout Q`: a parameter specifier is not part of a composition.
    if let unexpected = node.unexpectedBeforeType,
      let specifier = unexpected.onlyPresentToken(where: {
        SimpleTypeSpecifierSyntax.SpecifierOptions(token: $0) != nil
      })
    {
      addDiagnostic(
        specifier,
        SpecifierOnlyOnParameters(specifier: specifier),
        fixIts: [FixIt(message: RemoveNodesFixIt(unexpected), changes: .makeMissing(unexpected))],
        handledNodes: [unexpected.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: AwaitExprSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // `async f()` where `await f()` was meant.
    if let unexpected = node.unexpectedBeforeAwaitKeyword,
      let asyncKeyword = unexpected.onlyPresentToken(where: { $0.text == "async" }),
      node.awaitKeyword.isMissing
    {
      addDiagnostic(
        asyncKeyword,
        .asyncInExpression,
        fixIts: [
          FixIt(
            message: ReplaceTokensFixIt(replaceTokens: [asyncKeyword], replacements: [node.awaitKeyword]),
            changes: [
              .replace(
                oldNode: Syntax(asyncKeyword),
                newNode: Syntax(
                  TokenSyntax.keyword(
                    .await,
                    leadingTrivia: asyncKeyword.leadingTrivia,
                    trailingTrivia: asyncKeyword.trailingTrivia
                  )
                )
              )
            ]
          )
        ],
        handledNodes: [unexpected.id, node.awaitKeyword.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: PrefixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if node.operator.isMissing,
      let op = node.unexpectedBeforeOperator?.onlyPresentToken(where: {
        if case .binaryOperator = $0.tokenKind { return true } else { return false }
      }),
      !op.trailingTrivia.isEmpty
    {
      addDiagnostic(
        op,
        .unaryOperatorSeparatedFromOperand,
        fixIts: [
          FixIt(
            message: RemoveNodesFixIt([Syntax(op)]),
            changes: [.replaceTrailingTrivia(token: op, newTrivia: [])]
          )
        ],
        handledNodes: [node.unexpectedBeforeOperator!.id, node.operator.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: EnumCaseParameterSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // `case a(Int...)`
    for unexpected in [
      node.unexpectedBetweenTypeAndDefaultValue, node.unexpectedBetweenDefaultValueAndTrailingComma,
      node.unexpectedAfterTrailingComma,
    ] {
      if let unexpected, let ellipsis = unexpected.onlyPresentToken(where: { $0.text == "..." }) {
        addDiagnostic(
          ellipsis,
          .variadicEnumCase,
          fixIts: [FixIt(message: RemoveNodesFixIt([Syntax(ellipsis)]), changes: .makeMissing(ellipsis))],
          handledNodes: [unexpected.id]
        )
      }
    }
    return .visitChildren
  }

  public override func visit(_ node: EnumCaseParameterClauseSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // `case a(Int...)`
    if let unexpected = node.unexpectedBetweenParametersAndRightParen,
      let ellipsis = unexpected.onlyPresentToken(where: { $0.text == "..." })
    {
      addDiagnostic(
        ellipsis,
        .variadicEnumCase,
        fixIts: [FixIt(message: RemoveNodesFixIt([Syntax(ellipsis)]), changes: .makeMissing(ellipsis))],
        handledNodes: [unexpected.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: DoStmtSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // `label: { ... }`
    if node.doKeyword.isMissing, node.unexpectedBeforeDoKeyword == nil, node.parent?.is(LabeledStmtSyntax.self) == true
    {
      addDiagnostic(
        node.body.leftBrace,
        .labeledBlockNeedsDo,
        fixIts: [
          FixIt(
            message: InsertTokenFixIt(missingNodes: [Syntax(node.doKeyword)]),
            changes: [.makePresent(node.doKeyword, leadingTrivia: [], trailingTrivia: .space)]
          )
        ],
        handledNodes: [node.doKeyword.id]
      )
    }
    // `try { ... } catch { ... }`
    if let unexpected = node.unexpectedBeforeDoKeyword,
      let tryKeyword = unexpected.onlyPresentToken(where: { $0.tokenKind == .keyword(.try) }),
      node.doKeyword.isMissing
    {
      addDiagnostic(
        tryKeyword,
        .doKeywordSpecifiesCatchRegion,
        fixIts: [
          FixIt(
            message: ReplaceTokensFixIt(replaceTokens: [tryKeyword], replacements: [node.doKeyword]),
            changes: [
              .replace(
                oldNode: Syntax(tryKeyword),
                newNode: Syntax(
                  TokenSyntax.keyword(
                    .do,
                    leadingTrivia: tryKeyword.leadingTrivia,
                    trailingTrivia: tryKeyword.trailingTrivia
                  )
                )
              )
            ]
          )
        ],
        handledNodes: [unexpected.id, node.doKeyword.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: FileDefaultDeclSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // `@objc default @MainActor`, `private default @MainActor`
    if let unexpected = node.unexpectedBeforeDefaultKeyword,
      let first = unexpected.first, first.is(AttributeSyntax.self) || first.is(DeclModifierSyntax.self)
    {
      addDiagnostic(
        first,
        .fileDefaultRejectsAttributes,
        handledNodes: [unexpected.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: ArrayTypeSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    // `Int[]`: an array type written with the old spelling.
    if node.leftSquare.isMissing, node.rightSquare.isPresent,
      let unexpected = node.unexpectedBetweenElementAndRightSquare,
      let misplacedSquare = unexpected.first?.as(TokenSyntax.self), misplacedSquare.tokenKind == .leftSquare
    {
      let fixIt: FixIt
      if let size = unexpected.dropFirst().first?.as(TokenSyntax.self), size.tokenKind.isIntegerLiteral {
        // `Int[3]` is the old spelling of what is now `[3 of Int]`.
        let inlineArray = InlineArrayTypeSyntax(
          count: GenericArgumentSyntax(
            argument: .expr(
              ExprSyntax(IntegerLiteralExprSyntax(literal: size.with(\.leadingTrivia, []).with(\.trailingTrivia, [])))
            )
          ),
          separator: .keyword(.of, leadingTrivia: .space, trailingTrivia: .space),
          element: GenericArgumentSyntax(
            argument: .type(node.element.with(\.leadingTrivia, []).with(\.trailingTrivia, []))
          )
        )
        .with(\.leadingTrivia, node.leadingTrivia)
        .with(\.trailingTrivia, node.trailingTrivia)
        fixIt = FixIt(
          message: .writeInlineArrayType,
          changes: [.replace(oldNode: Syntax(node), newNode: Syntax(inlineArray))]
        )
      } else {
        fixIt = FixIt(
          message: InsertTokenFixIt(missingNodes: [Syntax(node.leftSquare)]),
          changes: [
            .makePresent(node.leftSquare),
            .makeMissing(unexpected),
          ]
        )
      }
      addDiagnostic(
        misplacedSquare,
        .oldStyleArrayType,
        fixIts: [fixIt],
        handledNodes: [node.leftSquare.id, unexpected.id]
      )
      return .visitChildren
    }

    if node.leftSquare.isMissing && node.rightSquare.isPresent {
      addDiagnostic(
        node.rightSquare,
        .extraRightBracket,
        fixIts: [
          .init(message: InsertFixIt(tokenToBeInserted: node.leftSquare), changes: .makePresent(node.leftSquare))
        ],
        handledNodes: [node.leftSquare.id]
      )
    }

    return .visitChildren
  }

  /// Diagnose malformed '@derivative' and '@transpose' arguments as one
  /// error for the first thing that is wrong, rather than one for each missing
  /// or unexpected piece. Returns true if a diagnostic was emitted.
  private func diagnoseDerivativeAttributeArguments(
    _ arguments: DerivativeAttributeArgumentsSyntax,
    in attribute: AttributeSyntax
  ) -> Bool {
    let attributeName = attribute.attributeName.trimmedDescription
    let unexpected = attribute.unexpectedBetweenArgumentsAndRightParen

    // The nodes a diagnostic covers, so that no other diagnostic is emitted for
    // anything in them.
    func handled(_ nodes: [Syntax?]) -> [SyntaxIdentifier] {
      var result: [SyntaxIdentifier] = []
      func collect(_ node: Syntax) {
        result.append(node.id)
        for child in node.children(viewMode: .all) {
          collect(child)
        }
      }
      for case let node? in nodes {
        collect(node)
      }
      return result
    }

    // `@derivative(of: 3)`: no function name.
    if arguments.originalDeclName.isMissingAllTokens {
      addDiagnostic(
        arguments.originalDeclName,
        .expectedOriginalFunctionName,
        handledNodes: handled([Syntax(arguments.originalDeclName), unexpected.map(Syntax.init)])
      )
      return true
    }

    // `@transpose(of: Swift.Float.+.a)`: what follows the '.' is not an
    // accessor, so the name ends before it.
    if let period = arguments.period, period.isPresent,
      let accessor = arguments.accessorSpecifier, accessor.isMissing
    {
      addDiagnostic(
        period,
        .expectedCommaSeparator,
        handledNodes: handled([Syntax(accessor), unexpected.map(Syntax.init)])
      )
      return true
    }

    if let comma = arguments.comma, comma.isPresent, let wrt = arguments.arguments, wrt.wrtLabel.isMissing {
      if wrt.isMissingAllTokens {
        // `@derivative(of: foo,)`: a separator with nothing after it.
        addDiagnostic(
          comma,
          position: comma.nextToken(viewMode: .sourceAccurate)?.positionAfterSkippingLeadingTrivia,
          .unexpectedComma,
          fixIts: [FixIt(message: RemoveNodesFixIt(comma), changes: .makeMissing(comma))],
          handledNodes: handled([Syntax(wrt), unexpected.map(Syntax.init)])
        )
      } else {
        // `@derivative(of: foo, blah)`: only 'wrt:' may follow the name.
        addDiagnostic(
          wrt,
          ExpectedLabelInAttribute(label: "wrt", attributeName: attributeName),
          handledNodes: handled([Syntax(wrt), unexpected.map(Syntax.init)])
        )
      }
      return true
    }

    guard let unexpected, !arguments.hasError else {
      return false
    }
    if arguments.comma == nil {
      // `@derivative(of: foo wrt: x)`: the separator is missing.
      addDiagnostic(
        unexpected,
        position: arguments.originalDeclName.endPositionBeforeTrailingTrivia,
        .expectedCommaSeparator,
        handledNodes: handled([Syntax(unexpected)])
      )
    } else {
      // `@derivative(of: foo, wrt: x, blah)`: nothing may follow the 'wrt:'
      // clause. Point at the stray separator, if there is one.
      var position = unexpected.positionAfterSkippingLeadingTrivia
      if case .argument(let argument) = arguments.arguments?.arguments, let trailingComma = argument.trailingComma {
        position = trailingComma.positionAfterSkippingLeadingTrivia
      }
      addDiagnostic(
        unexpected,
        position: position,
        ExpectedRightParenInAttribute(attributeName: attributeName),
        handledNodes: handled([Syntax(unexpected)])
      )
    }
    return true
  }

  public override func visit(_ node: AttributeSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // `@differentiable(horse)`: an identifier that is not a differentiability kind.
    if let unexpected = node.unexpectedBetweenArgumentsAndRightParen,
      node.attributeName.trimmedDescription == "differentiable",
      node.arguments?.isMissingAllTokens ?? true,
      let kind = unexpected.first?.as(TokenSyntax.self), kind.tokenKind.isIdentifier,
      kind.text != "wrt", kind.text != "where",
      unexpected.count == 1 || unexpected.dropFirst().first?.as(TokenSyntax.self)?.tokenKind == .comma
    {
      addDiagnostic(
        kind,
        UnknownDifferentiabilityKind(kind: kind),
        fixIts: [
          FixIt(
            message: ReplaceTokensFixIt(replaceTokens: [kind], replacements: [.keyword(.reverse)]),
            changes: [
              .replace(
                oldNode: Syntax(kind),
                newNode: Syntax(
                  TokenSyntax.identifier(
                    "reverse",
                    leadingTrivia: kind.leadingTrivia,
                    trailingTrivia: kind.trailingTrivia
                  )
                )
              )
            ]
          )
        ],
        handledNodes: [unexpected.id]
      )
      return .visitChildren
    }
    // `@differentiable(reverse, 3)`, `@differentiable(reverse, wrt: x, y)`:
    // after the kind and the 'wrt:' clause, only a 'where' clause may follow.
    // If the arguments themselves are incomplete, as in `wrt: -1`, the missing
    // part is what gets diagnosed instead.
    if let unexpected = node.unexpectedBetweenArgumentsAndRightParen,
      node.attributeName.trimmedDescription == "differentiable",
      let arguments = node.arguments, !arguments.isMissingAllTokens, !arguments.hasError,
      let first = unexpected.first(where: { $0.firstToken(viewMode: .sourceAccurate) != nil })?
        .firstToken(viewMode: .sourceAccurate)
    {
      addDiagnostic(
        first,
        .expectedWrtOrWhereInDifferentiableAttribute,
        handledNodes: [unexpected.id]
      )
      return .visitChildren
    }
    if let arguments = node.arguments?.as(DerivativeAttributeArgumentsSyntax.self),
      diagnoseDerivativeAttributeArguments(arguments, in: node)
    {
      return .visitChildren
    }
    if let arguments = node.arguments, arguments.isMissingAllTokens {
      addDiagnostic(
        arguments,
        position: arguments.previousToken(viewMode: .sourceAccurate)?.endPositionBeforeTrailingTrivia,
        MissingAttributeArgument(attributeName: node.attributeName),
        fixIts: [
          FixIt(message: .insertAttributeArguments, changes: .makePresent(arguments))
        ],
        handledNodes: [arguments.id]
      )
      return .visitChildren
    }
    return .visitChildren
  }

  public override func visit(_ node: AvailabilityArgumentSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if let trailingComma = node.trailingComma {
      exchangeNodes(
        unexpected: node.unexpectedBetweenArgumentAndTrailingComma,
        unexpectedNodeCondition: { $0.text == "||" },
        correctNodes: [node.trailingComma],
        message: { _ in .joinPlatformsUsingComma },
        moveFixIt: { ReplaceTokensFixIt(replaceTokens: $0, replacements: [trailingComma]) }
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: AvailabilityConditionSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if let unexpectedAfterRightParen = node.unexpectedAfterRightParen,
      let (_, falseKeyword) = unexpectedAfterRightParen.twoPresentTokens(
        firstSatisfying: { $0.tokenKind == .binaryOperator("==") },
        secondSatisfying: { $0.tokenKind == .keyword(.false) }
      )
    {
      // Diagnose #available used as an expression
      let negatedAvailabilityKeyword = node.availabilityKeyword.negatedAvailabilityKeyword
      let negatedAvailability =
        node
        .with(\.availabilityKeyword, negatedAvailabilityKeyword)
        .with(\.unexpectedAfterRightParen, nil)
      addDiagnostic(
        unexpectedAfterRightParen,
        AvailabilityConditionAsExpression(
          availabilityToken: node.availabilityKeyword,
          negatedAvailabilityToken: negatedAvailabilityKeyword
        ),
        fixIts: [
          FixIt(
            message: ReplaceTokensFixIt(
              replaceTokens: getTokens(between: node.availabilityKeyword, and: falseKeyword),
              replacements: getTokens(
                between: negatedAvailability.availabilityKeyword,
                and: negatedAvailability.rightParen
              )
            ),
            changes: [
              .replace(oldNode: Syntax(node), newNode: Syntax(negatedAvailability))
            ]
          )
        ],
        handledNodes: [unexpectedAfterRightParen.id]
      )
    }

    return .visitChildren
  }

  public override func visit(_ node: PlatformVersionSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if let unexpected = node.unexpectedBetweenPlatformAndVersion,
      unexpected.onlyPresentToken(where: { $0.tokenKind == .binaryOperator(">=") }) != nil
    {
      addDiagnostic(
        unexpected,
        .versionComparisonNotNeeded,
        fixIts: [
          FixIt(message: RemoveNodesFixIt(unexpected), changes: .makeMissing(unexpected))
        ],
        handledNodes: [unexpected.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: ConditionElementSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if let trailingComma = node.trailingComma {
      exchangeNodes(
        unexpected: node.unexpectedBetweenConditionAndTrailingComma,
        unexpectedNodeCondition: { $0.text == "&&" || $0.tokenKind == .keyword(.where) },
        correctNodes: [node.trailingComma],
        message: { _ in .joinConditionsUsingComma },
        moveFixIt: { ReplaceTokensFixIt(replaceTokens: $0, replacements: [trailingComma]) }
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if let item = node.statements.only?.item.as(DeclReferenceExprSyntax.self), item.baseName.isEditorPlaceholder {
      // Only emit a single diagnostic about the editor placeholder and none for the missing '{' and '}'.
      addDiagnostic(item, .editorPlaceholderInSourceFile, handledNodes: [node.id])
      return .skipChildren
    }
    return .visitChildren
  }

  public override func visit(_ node: ClosureSignatureSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    handleMisplacedEffectSpecifiers(effectSpecifiers: node.effectSpecifiers, output: node.returnClause)
    return .visitChildren
  }

  public override func visit(_ node: CodeBlockItemSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if let semicolon = node.semicolon, semicolon.isMissing {
      if !node.item.hasError {
        // Only diagnose the missing semicolon if the item doesn't contain any errors.
        // If the item contains errors, the root cause is most likely something different and not the missing semicolon.
        let position = semicolon.previousToken(viewMode: .sourceAccurate)?.endPositionBeforeTrailingTrivia
        var fixIts: [FixIt] = [
          FixIt(message: .insertSemicolon, changes: .makePresent(semicolon))
        ]
        if let firstToken = node.firstToken(viewMode: .sourceAccurate),
          let lastToken = node.lastToken(viewMode: .sourceAccurate)
        {
          fixIts.insert(
            FixIt(
              message: .insertNewline,
              changes: [
                .replaceTrailingTrivia(
                  token: lastToken,
                  newTrivia: lastToken.trailingTrivia + .newlines(1) + firstToken.indentationOfLine
                )
              ]
            ),
            at: 0
          )
        }

        addDiagnostic(
          semicolon,
          position: position,
          .consecutiveStatementsOnSameLine,
          fixIts: fixIts,
          handledNodes: [semicolon.id]
        )
      } else {
        handledNodes.append(semicolon.id)
      }
    }
    if let semicolon = node.semicolon, semicolon.isPresent, node.item.isMissingAllTokens {
      addDiagnostic(
        node,
        .standaloneSemicolonStatement,
        fixIts: [
          FixIt(
            message: RemoveNodesFixIt(semicolon),
            changes: .makeMissing([Syntax(semicolon)], removeTrailingSpaces: true)
          )
        ],
        handledNodes: [node.item.id]
      )
    }
    if let switchCase = node.unexpectedBeforeItem?.only?.as(SwitchCaseSyntax.self) {
      if switchCase.label.is(SwitchDefaultLabelSyntax.self) {
        addDiagnostic(node, .defaultOutsideOfSwitch)
      } else {
        addDiagnostic(node, .caseOutsideOfSwitchOrEnum)
      }
      return .skipChildren
    }
    return .visitChildren
  }

  public override func visit(_ node: FunctionEffectSpecifiersSyntax) -> SyntaxVisitorContinueKind {
    return handleEffectSpecifiers(node)
  }

  public override func visit(_ node: GenericRequirementSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if let unexpected = node.unexpectedBetweenRequirementAndTrailingComma,
      let token = unexpected.presentTokens(satisfying: { $0.tokenKind == .binaryOperator("&&") }).first,
      let trailingComma = node.trailingComma,
      trailingComma.isMissing
    {
      addDiagnostic(
        unexpected,
        .expectedCommaInWhereClause,
        fixIts: [
          FixIt(
            message: ReplaceTokensFixIt(replaceTokens: [token], replacements: [.commaToken()]),
            changes: [
              .makeMissing(token, transferTrivia: false),
              .makePresent(trailingComma, leadingTrivia: token.leadingTrivia, trailingTrivia: token.trailingTrivia),
            ]
          )
        ],
        handledNodes: [unexpected.id, trailingComma.id]
      )
    }

    return .visitChildren
  }

  public override func visit(_ node: DeinitializerDeclSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    let name: TokenSyntax? = node
      .unexpectedBetweenDeinitKeywordAndEffectSpecifiers?
      .presentTokens(satisfying: \.tokenKind.isIdentifier)
      .only

    let params: FunctionParameterClauseSyntax? = node
      .unexpectedBetweenDeinitKeywordAndEffectSpecifiers?
      .compactMap({ $0.as(FunctionParameterClauseSyntax.self) })
      .only

    let returnType: ReturnClauseSyntax? = node
      .unexpectedBetweenEffectSpecifiersAndBody?
      .compactMap({ $0.as(ReturnClauseSyntax.self) })
      .only

    let nodes = [Syntax(name), Syntax(params), Syntax(returnType)].compactMap { $0 }

    if let firstNode = nodes.first {
      addDiagnostic(
        firstNode,
        DeinitializerSignatureError(name: name, params: params, returnClause: returnType),
        highlights: nodes,
        fixIts: [
          FixIt(
            message: RemoveNodesFixIt(nodes),
            changes: .makeMissing(nodes)
          )
        ],
        handledNodes: nodes.map { $0.id }
      )
    }

    return .visitChildren
  }

  public override func visit(_ node: DeinitializerEffectSpecifiersSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    func asThrowsEffectSpecifier(_ syntax: Syntax) -> TokenSyntax? {
      guard let token = syntax.as(TokenSyntax.self) else { return nil }
      if token.isMissing { return nil }
      if ThrowsEffectSpecifier(token: token) != nil { return token }
      return nil
    }

    let unexpectedThrows =
      (node.unexpectedBeforeAsyncSpecifier?.compactMap(asThrowsEffectSpecifier) ?? [])
      + (node.unexpectedAfterAsyncSpecifier?.compactMap(asThrowsEffectSpecifier) ?? [])
    if let throwsKeyword = unexpectedThrows.first {
      addDiagnostic(
        throwsKeyword,
        .deinitCannotThrow,
        fixIts: [
          FixIt(message: RemoveNodesFixIt(unexpectedThrows), changes: .makeMissing(unexpectedThrows))
        ],
        handledNodes: unexpectedThrows.map(\.id)
      )
    }

    let isAsyncEffectSpecifier = { AsyncEffectSpecifier(token: $0) != nil }
    if let asyncSpecifier = node.asyncSpecifier {
      let unexpectedNodes = [node.unexpectedBeforeAsyncSpecifier, node.unexpectedAfterAsyncSpecifier]
      for unexpected in unexpectedNodes {
        exchangeNodes(
          unexpected: unexpected,
          unexpectedNodeCondition: isAsyncEffectSpecifier,
          correctNodes: [asyncSpecifier],
          message: { _ in StaticParserError.misspelledAsync },
          moveFixIt: { ReplaceTokensFixIt(replaceTokens: $0, replacements: [asyncSpecifier]) },
          removeRedundantFixIt: { RemoveRedundantFixIt(removeTokens: $0) }
        )
      }

      if asyncSpecifier.isPresent {
        for case .some(let unexpected) in unexpectedNodes {
          for duplicateSpecifier in unexpected.presentTokens(satisfying: isAsyncEffectSpecifier) {
            addDiagnostic(
              duplicateSpecifier,
              DuplicateEffectSpecifiers(correctSpecifier: asyncSpecifier, unexpectedSpecifier: duplicateSpecifier),
              notes: [
                Note(node: Syntax(asyncSpecifier), message: EffectSpecifierDeclaredHere(specifier: asyncSpecifier))
              ],
              fixIts: [
                FixIt(
                  message: RemoveRedundantFixIt(removeTokens: [duplicateSpecifier]),
                  changes: [.makeMissing(duplicateSpecifier)]
                )
              ],
              handledNodes: [unexpected.id]
            )
          }
        }
      }
    }

    return .visitChildren
  }

  public override func visit(_ node: FloatLiteralExprSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if node.literal.isMissing,
      let (period, integerLiteral) = node.unexpectedAfterLiteral?.twoPresentTokens(
        firstSatisfying: { $0.tokenKind == .period },
        secondSatisfying: { $0.tokenKind.isIntegerLiteral }
      )
    {
      addDiagnostic(
        node,
        InvalidFloatLiteralMissingLeadingZero(decimalDigits: integerLiteral),
        fixIts: [
          FixIt(
            message: InsertFixIt(tokenToBeInserted: .integerLiteral("0")),
            changes: [
              // Only insert the `0`; the `.` and the digits stay where they are.
              .replace(
                oldNode: Syntax(node.literal),
                newNode: Syntax(
                  TokenSyntax(.integerLiteral("0"), leadingTrivia: period.leadingTrivia, presence: .present)
                )
              ),
              .replace(
                oldNode: Syntax(period),
                newNode: Syntax(period.with(\.leadingTrivia, []))
              ),
            ]
          )
        ],
        handledNodes: [node.literal.id, period.id, integerLiteral.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: ForStmtSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // Detect C-style for loops based on two semicolons which could not be parsed between the 'for' keyword and the '{'
    // This is mostly a proof-of-concept implementation to produce more complex diagnostics.
    if let unexpectedCondition = node.body.unexpectedBeforeLeftBrace,
      unexpectedCondition.presentTokens(withKind: .semicolon).count == 2
    {
      // FIXME: This is awful. We should have a way to either get all children between two cursors in a syntax node or highlight a range from one node to another.
      addDiagnostic(
        node,
        .cStyleForLoop,
        highlights: ([
          Syntax(node.pattern),
          Syntax(node.unexpectedBetweenPatternAndTypeAnnotation),
          Syntax(node.typeAnnotation),
          Syntax(node.unexpectedBetweenTypeAnnotationAndInKeyword),
          Syntax(node.inKeyword),
          Syntax(node.unexpectedBetweenInKeywordAndSequence),
          Syntax(node.sequence),
          Syntax(node.unexpectedBetweenSequenceAndWhereClause),
          Syntax(node.whereClause),
          Syntax(node.unexpectedBetweenWhereClauseAndBody),
          Syntax(unexpectedCondition),
        ] as [Syntax?]).compactMap({ $0 }),
        handledNodes: [node.inKeyword.id, node.sequence.id, unexpectedCondition.id]
      )
    } else {  // If it's not a C-style for loop
      if node.sequence.is(MissingExprSyntax.self) {
        addDiagnostic(
          node.sequence,
          .expectedSequenceExpressionInForEachLoop,
          fixIts: [
            FixIt(
              message: InsertTokenFixIt(missingNodes: [Syntax(node.sequence)]),
              changes: [.makePresent(node.sequence)]
            )
          ],
          handledNodes: [node.sequence.id]
        )
      }
    }

    return .visitChildren
  }

  public override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // `func .<T>(x: T)`
    if node.name.isMissing,
      case .binaryOperator = node.name.tokenKind,
      let unexpected = node.unexpectedBetweenFuncKeywordAndName,
      let reservedToken = unexpected.onlyPresentToken(where: { _ in true })
    {
      addDiagnostic(
        unexpected,
        TokensNotAllowedInOperatorName(tokens: [reservedToken]),
        highlights: [Syntax(unexpected)],
        handledNodes: [unexpected.id, node.name.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: FunctionParameterSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    exchangeNodes(
      unexpected: node.unexpectedBetweenModifiersAndFirstName,
      unexpectedNodeCondition: { SimpleTypeSpecifierSyntax.SpecifierOptions(token: $0) != nil },
      correctNodes: node.type.as(AttributedTypeSyntax.self)?.specifiers.simpleSpecifiers ?? [],
      message: { SpecifierOnParameterName(misplacedSpecifiers: $0) },
      moveFixIt: { MoveTokensInFrontOfTypeFixIt(movedTokens: $0) },
      removeRedundantFixIt: { RemoveRedundantFixIt(removeTokens: $0) }
    )
    return .visitChildren
  }

  public override func visit(_ node: FunctionSignatureSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    handleMisplacedEffectSpecifiers(effectSpecifiers: node.effectSpecifiers, output: node.returnClause)
    // `func f(_ a: Int)(_ b: Int)`
    if let unexpected = node.unexpectedBetweenParameterClauseAndEffectSpecifiers,
      !unexpected.isEmpty,
      unexpected.allSatisfy({ $0.is(FunctionParameterClauseSyntax.self) })
    {
      addDiagnostic(
        node.parameterClause.leftParen,
        .curriedParameterLists,
        handledNodes: [unexpected.id]
      )
    }
    return .visitChildren
  }

  @_spi(ExperimentalLanguageFeatures)
  public override func visit(_ node: FunctionYieldClauseSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // TODO: What do we want to check here?
    return .visitChildren
  }

  public override func visit(_ node: FunctionTypeSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // `Int -> Int`
    if node.leftParen.isMissing, node.rightParen.isMissing, node.unexpectedBeforeLeftParen == nil,
      let parameter = node.parameters.first, node.parameters.count == 1, !parameter.hasError,
      !node.isInsideIncompleteParameterClause
    {
      addDiagnostic(
        parameter,
        .singleArgumentFunctionTypeNeedsParens,
        fixIts: [
          FixIt(
            message: InsertTokenFixIt(missingNodes: [Syntax(node.leftParen), Syntax(node.rightParen)]),
            changes: [
              .makePresent(node.leftParen),
              .makePresent(node.rightParen, leadingTrivia: [], trailingTrivia: .space),
            ]
          )
        ],
        handledNodes: [node.leftParen.id, node.rightParen.id]
      )
    }
    handleMisplacedEffectSpecifiers(effectSpecifiers: node.effectSpecifiers, output: node.returnClause)
    return .visitChildren
  }

  public override func visit(_ node: GuardStmtSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    // A brace after 'guard' starts the body rather than a condition.
    if node.conditions.only?.condition.is(MissingExprSyntax.self) == true,
      node.guardKeyword.nextToken(viewMode: .sourceAccurate)?.tokenKind == .leftBrace
    {
      addDiagnostic(node.conditions, MissingConditionInStatement(node: node), handledNodes: [node.conditions.id])
    }

    return .visitChildren
  }

  public override func visit(_ node: GenericParameterSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // Emit a custom diagnostic for an unexpected '...' after the type name.
    if node.specifier?.isPresent ?? false {
      removeToken(
        node.unexpectedBetweenNameAndColon,
        where: { $0.tokenKind == .ellipsis },
        message: { _ in .typeParameterPackEllipsis }
      )
    } else if let unexpected = node.unexpectedBetweenNameAndColon,
      let unexpectedEllipsis = unexpected.onlyPresentToken(where: { $0.tokenKind == .ellipsis }),
      let specifier = node.specifier,
      specifier.tokenKind == .keyword(.each)
    {
      addDiagnostic(
        unexpected,
        .typeParameterPackEllipsis,
        fixIts: [
          FixIt(
            message: ReplaceTokensFixIt(replaceTokens: [unexpectedEllipsis], replacements: [.keyword(.each)]),
            changes: [
              .makeMissing(unexpected),
              .makePresent(specifier, trailingTrivia: .space),
            ]
          )
        ],
        handledNodes: [unexpected.id, specifier.id]
      )
    }
    if let inheritedTypeName = node.inheritedType?.as(IdentifierTypeSyntax.self)?.name {
      exchangeNodes(
        unexpected: node.unexpectedBetweenColonAndInheritedType,
        unexpectedNodeCondition: { $0.tokenKind == .keyword(.class) },
        correctNodes: [inheritedTypeName],
        message: { _ in StaticParserError.classConstraintCanOnlyBeUsedInProtocol },
        moveFixIt: { ReplaceTokensFixIt(replaceTokens: $0, replacements: [inheritedTypeName]) }
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if node.baseName.isMissing {
      func considerUnexpectedBeforeBaseName(_ unexpected: UnexpectedNodesSyntax) {
        if unexpected.first?.as(TokenSyntax.self)?.tokenKind == .pound {
          addDiagnostic(
            unexpected,
            UnknownDirectiveError(unexpected: unexpected),
            handledNodes: [unexpected.id, node.baseName.id]
          )
        } else if let availability = unexpected.first?.as(AvailabilityConditionSyntax.self) {
          if let prefixOperatorExpr = node.parent?.as(PrefixOperatorExprSyntax.self),
            prefixOperatorExpr.operator.text == "!",
            let conditionElement = prefixOperatorExpr.parent?.as(ConditionElementSyntax.self)
          {
            // Diagnose !#available(...) and !#unavailable(...)

            let negatedAvailabilityKeyword = availability.availabilityKeyword.negatedAvailabilityKeyword
            let negatedConditionElement = ConditionElementSyntax(
              condition: .availability(availability.with(\.availabilityKeyword, negatedAvailabilityKeyword)),
              trailingComma: conditionElement.trailingComma
            )
            addDiagnostic(
              unexpected,
              NegatedAvailabilityCondition(
                availabilityCondition: availability,
                negatedAvailabilityKeyword: negatedAvailabilityKeyword
              ),
              fixIts: [
                FixIt(
                  message: ReplaceTokensFixIt(
                    replaceTokens: [prefixOperatorExpr.operator, availability.availabilityKeyword],
                    replacements: [negatedAvailabilityKeyword]
                  ),
                  changes: [
                    .replace(oldNode: Syntax(conditionElement), newNode: Syntax(negatedConditionElement))
                  ]
                )
              ],
              handledNodes: [unexpected.id, node.baseName.id]
            )
          } else {
            addDiagnostic(
              unexpected,
              AvailabilityConditionInExpression(availabilityCondition: availability),
              handledNodes: [unexpected.id, node.baseName.id]
            )
          }
        }
      }

      // We care more about the first token in the unexpected node before the base name, so favor the module selector's
      // unexpected nodes.
      if node.moduleSelector == nil, let unexpected = node.unexpectedBeforeModuleSelector {
        considerUnexpectedBeforeBaseName(unexpected)
      } else if let unexpected = node.unexpectedBetweenModuleSelectorAndBaseName {
        considerUnexpectedBeforeBaseName(unexpected)
      }
    }

    return .visitChildren
  }

  public override func visit(_ node: EnumCaseElementSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if let unexpectedBetweenNameAndParameterClause = node.unexpectedBetweenNameAndParameterClause,
      let genericParameter = unexpectedBetweenNameAndParameterClause.compactMap({
        $0.as(GenericParameterClauseSyntax.self)
      }).only
    {
      addDiagnostic(
        genericParameter,
        .genericParamCantBeUsedInEnumCaseDecl,
        handledNodes: [unexpectedBetweenNameAndParameterClause.id]
      )
    }

    return .visitChildren
  }

  public override func visit(_ node: IfConfigClauseSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if let unexpectedBetweenConditionAndElements = node.unexpectedBetweenConditionAndElements {
      addDiagnostic(
        unexpectedBetweenConditionAndElements,
        .extraTokensFollowingConditionalCompilationDirective,
        handledNodes: [unexpectedBetweenConditionAndElements.id]
      )
    }

    return .visitChildren
  }

  public override func visit(_ node: IfConfigDeclSyntax) -> SyntaxVisitorContinueKind {
    for clause in node.clauses where clause.hasError {
      if let unexpectedBeforePoundKeyword = clause.unexpectedBeforePoundKeyword,
        clause.poundKeyword.tokenKind == .poundElseif,
        clause.poundKeyword.isMissing
      {
        let unexpectedTokens =
          unexpectedBeforePoundKeyword
          .suffix(2)
          .compactMap { $0.as(TokenSyntax.self) }
        var diagnosticMessage: DiagnosticMessage?

        if unexpectedTokens.map(\.tokenKind) == [.poundElse, .keyword(.if)] {
          diagnosticMessage = StaticParserError.unexpectedPoundElseSpaceIf
        } else if unexpectedTokens.first?.tokenKind == .pound, unexpectedTokens.last?.text == "elif" {
          diagnosticMessage = UnknownDirectiveError(unexpected: unexpectedBeforePoundKeyword)
        }

        if let diagnosticMessage = diagnosticMessage {
          addDiagnostic(
            unexpectedBeforePoundKeyword,
            diagnosticMessage,
            fixIts: [
              FixIt(
                message: ReplaceTokensFixIt(replaceTokens: unexpectedTokens, replacements: [clause.poundKeyword]),
                changes: elseIfChanges(
                  unexpectedTokens: unexpectedTokens,
                  unexpected: unexpectedBeforePoundKeyword,
                  poundKeyword: clause.poundKeyword
                )
              )
            ],
            handledNodes: [unexpectedBeforePoundKeyword.id, clause.poundKeyword.id]
          )
        }
      }
    }

    if let unexpectedAfterPoundEndif = node.unexpectedAfterPoundEndif {
      addDiagnostic(
        unexpectedAfterPoundEndif,
        .extraTokensFollowingConditionalCompilationDirective,
        handledNodes: [unexpectedAfterPoundEndif.id]
      )
    }

    return .visitChildren
  }

  public override func visit(_ node: IfExprSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if node.conditions.only?.condition.is(MissingExprSyntax.self) == true,
      !node.body.leftBrace.isMissingAllTokens
    {
      addDiagnostic(node.conditions, MissingConditionInStatement(node: node), handledNodes: [node.conditions.id])
    }

    if let leftBrace = node.elseBody?.as(CodeBlockSyntax.self)?.leftBrace, leftBrace.isMissing {
      addDiagnostic(leftBrace, .expectedLeftBraceOrIfAfterElse, handledNodes: [leftBrace.id])
    }

    // `else <condition> { ... }`: the condition was meant to follow an `if`.
    if let elseKeyword = node.elseKeyword, elseKeyword.isPresent,
      let elseBlock = node.elseBody?.as(CodeBlockSyntax.self),
      let unexpected = elseBlock.unexpectedBeforeLeftBrace, elseBlock.leftBrace.isPresent
    {
      // Only assume that `if` was forgotten when the `{` is on the same line as the `else`.
      let hasNewline = (Array(unexpected.tokens(viewMode: .sourceAccurate)) + [elseBlock.leftBrace]).contains {
        $0.leadingTrivia.contains(where: { $0.isNewline })
      }
      if hasNewline {
        if let firstUnexpected = unexpected.tokens(viewMode: .sourceAccurate).first(where: { _ in true }) {
          addDiagnostic(
            firstUnexpected,
            .expectedLeftBraceOrIfAfterElse,
            handledNodes: [unexpected.id]
          )
        }
        return .visitChildren
      }
      let elseWithIf = UnexpectedNodesSyntax([
        Syntax(elseKeyword.with(\.trailingTrivia, .space)),
        Syntax(TokenSyntax.keyword(.if, trailingTrivia: elseKeyword.trailingTrivia)),
      ])
      addDiagnostic(
        elseKeyword,
        .expectedLeftBraceOrIfAfterElseDidYouMeanIf,
        fixIts: [
          FixIt(
            message: InsertTokenFixIt(missingNodes: [Syntax(TokenSyntax.keyword(.if))]),
            changes: [.replace(oldNode: Syntax(elseKeyword), newNode: Syntax(elseWithIf))]
          )
        ],
        handledNodes: [unexpected.id]
      )
    }

    return .visitChildren
  }

  public override func visit(_ node: ImportPathComponentSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if let colonColon = node.unexpectedAfterTrailingPeriod?.first?.as(TokenSyntax.self),
      colonColon.tokenKind == .colonColon,
      colonColon.isPresent,
      let trailingPeriod = node.trailingPeriod,
      trailingPeriod.tokenKind == .period,
      trailingPeriod.isMissing
    {
      addDiagnostic(
        colonColon,
        .submoduleCannotBeImportedUsingModuleSelector,
        fixIts: [
          FixIt(
            message: ReplaceTokensFixIt(replaceTokens: [colonColon], replacements: [trailingPeriod]),
            changes: [
              .makeMissing(colonColon),
              .makePresent(trailingPeriod),
            ]
          )
        ],
        handledNodes: [
          colonColon.id,
          trailingPeriod.id,
        ]
      )
    }

    return .visitChildren
  }

  public override func visit(_ node: InitializerClauseSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if let unexpected = node.unexpectedBeforeEqual,
      unexpected.first?.as(TokenSyntax.self)?.tokenKind == .binaryOperator("==")
    {
      addDiagnostic(
        unexpected,
        .expectedAssignmentInsteadOfComparisonOperator,
        fixIts: [
          FixIt(
            message: ReplaceTokensFixIt(replaceTokens: [.binaryOperator("==")], replacements: [node.equal]),
            changes: [.makeMissing(unexpected), .makePresent(node.equal)]
          )
        ],
        handledNodes: [unexpected.id, node.equal.id]
      )
    }

    if node.equal.isMissing {
      exchangeNodes(
        unexpected: node.unexpectedBeforeEqual,
        unexpectedNodeCondition: { $0.tokenKind == .colon },
        correctNodes: [node.equal],
        message: { _ in StaticParserError.initializerInPattern },
        moveFixIt: { ReplaceTokensFixIt(replaceTokens: $0, replacements: [node.equal]) }
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if let unexpectedName = node.signature.parameterClause.unexpectedBeforeLeftParen,
      let previous = unexpectedName.previousToken(viewMode: .sourceAccurate)
    {
      addDiagnostic(
        unexpectedName,
        .initializerCannotHaveName,
        fixIts: [
          FixIt(
            message: RemoveNodesFixIt(unexpectedName),
            changes: [
              .makeMissing(unexpectedName),
              FixIt.MultiNodeChange(.replaceTrailingTrivia(token: previous, newTrivia: [])),
            ]
          )
        ],
        handledNodes: [unexpectedName.id]
      )
    }

    return .visitChildren
  }

  public override func visit(_ node: LabeledSpecializeArgumentSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if let unexpectedIdentifier = node.unexpectedBeforeLabel?.onlyPresentToken(where: { $0.tokenKind.isIdentifier }) {
      addDiagnostic(
        unexpectedIdentifier,
        UnknownParameterError(
          parameter: unexpectedIdentifier,
          validParameters: LabeledSpecializeArgumentSyntax.LabelOptions.allCases.map { $0.tokenSyntax }
        ),
        handledNodes: [unexpectedIdentifier.id, node.label.id]
      )
    }

    // `exported: yes`: say what the value may be, rather than naming the
    // placeholder 'false' the parser inserted.
    if node.label.tokenKind == .keyword(.exported), node.value.isMissing {
      var handledNodes = [node.value.id]
      if let unexpected = node.unexpectedBetweenColonAndValue {
        handledNodes.append(unexpected.id)
      }
      if let attribute = node.ancestorOrSelf(mapping: { $0.as(AttributeSyntax.self) }),
        let unexpected = attribute.unexpectedBetweenArgumentsAndRightParen
      {
        handledNodes.append(unexpected.id)
      }
      addDiagnostic(node.value, .expectedBooleanAfterExported, handledNodes: handledNodes)
    }

    return .visitChildren
  }

  public override func visit(_ node: MemberBlockItemSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if let semicolon = node.semicolon, semicolon.isMissing {
      if !node.decl.hasError {
        // Only diagnose the missing semicolon if the decl doesn't contain any errors.
        // If the decl contains errors, the root cause is most likely something different and not the missing semicolon.
        let position = semicolon.previousToken(viewMode: .sourceAccurate)?.endPositionBeforeTrailingTrivia
        var fixIts: [FixIt] = [
          FixIt(message: .insertSemicolon, changes: .makePresent(semicolon))
        ]
        if let firstToken = node.firstToken(viewMode: .sourceAccurate),
          let lastToken = node.lastToken(viewMode: .sourceAccurate)
        {
          fixIts.insert(
            FixIt(
              message: .insertNewline,
              changes: [
                .replaceTrailingTrivia(
                  token: lastToken,
                  newTrivia: lastToken.trailingTrivia + .newlines(1) + firstToken.indentationOfLine
                )
              ]
            ),
            at: 0
          )
        }

        addDiagnostic(
          semicolon,
          position: position,
          .consecutiveDeclarationsOnSameLine,
          fixIts: fixIts,
          handledNodes: [semicolon.id]
        )
      } else {
        handledNodes.append(semicolon.id)
      }
    }
    return .visitChildren
  }

  public override func visit(_ node: MissingDeclSyntax) -> SyntaxVisitorContinueKind {
    // If the missing decl contains another decl as unexpected syntax, diagnose that decl as syntactically invalid.
    if let invalidDecl = node.unexpectedBeforeAttributes?.only?.as(DeclSyntax.self) {
      addDiagnostic(node, DeclarationNotPermittedInContext(missingDecl: node, invalidDecl: invalidDecl))
      return .skipChildren
    }

    return handleMissingSyntax(node, additionalHandledNodes: [node.placeholder.id])
  }

  public override func visit(_ node: MissingExprSyntax) -> SyntaxVisitorContinueKind {
    return handleMissingSyntax(node, additionalHandledNodes: [node.placeholder.id])
  }

  public override func visit(_ node: MissingPatternSyntax) -> SyntaxVisitorContinueKind {
    return handleMissingSyntax(node, additionalHandledNodes: [node.placeholder.id])
  }

  public override func visit(_ node: MissingStmtSyntax) -> SyntaxVisitorContinueKind {
    return handleMissingSyntax(node, additionalHandledNodes: [node.placeholder.id])
  }

  public override func visit(_ node: MissingSyntax) -> SyntaxVisitorContinueKind {
    return handleMissingSyntax(node, additionalHandledNodes: [node.placeholder.id])
  }

  public override func visit(_ node: IdentifierTypeSyntax) -> SyntaxVisitorContinueKind {
    // The parser reads the removed `protocol<A, B>` composition as a generic
    // type with an unexpected `protocol` keyword.
    if let unexpected = node.unexpectedBetweenModuleSelectorAndName,
      unexpected.only?.as(TokenSyntax.self)?.tokenKind == .keyword(.protocol),
      node.name.isMissing,
      let generics = node.genericArgumentClause,
      !handledNodes.contains(node.id)
    {
      let components = generics.arguments.compactMap { argument -> TypeSyntax? in
        if case .type(let type) = argument.argument, !type.is(MissingTypeSyntax.self) {
          return type
        }
        return nil
      }

      var replacement = components.map { $0.trimmedDescription }.joined(separator: " & ")
      if components.isEmpty {
        replacement = "Any"
      } else if components.count > 1,
        let next = node.lastToken(viewMode: .sourceAccurate)?.nextToken(viewMode: .sourceAccurate),
        next.tokenKind == .postfixQuestionMark || next.tokenKind == .exclamationMark
          ? !next.leadingTrivia.contains(where: { $0.isNewline }) : next.tokenKind == .period
      {
        // A composition followed by a postfix type operator needs parentheses.
        replacement = "(" + replacement + ")"
      }

      addDiagnostic(
        unexpected,
        components.isEmpty
          ? .legacyEmptyProtocolComposition
          : components.count > 1 ? .legacyProtocolComposition : .legacyProtocolCompositionSingle,
        highlights: [Syntax(node)],
        fixIts: [
          FixIt(
            message: .replaceLegacyProtocolComposition,
            changes: [.replaceText(range: node.trimmedRange, with: replacement, in: Syntax(node))]
          )
        ],
        handledNodes: [unexpected.id, node.name.id] + unexpected.children(viewMode: .all).map(\.id)
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: MissingTypeSyntax) -> SyntaxVisitorContinueKind {
    return handleMissingSyntax(node, additionalHandledNodes: [node.placeholder.id])
  }

  public override func visit(_ node: OptionalTypeSyntax) -> SyntaxVisitorContinueKind {
    if handledNodes.contains(node.id) {
      return .skipChildren
    }

    if let someOrAny = node.wrappedType.as(SomeOrAnyTypeSyntax.self),
      let tupleType = someOrAny.constraint.as(TupleTypeSyntax.self),
      tupleType.leftParen.isMissing,
      tupleType.rightParen.isMissing,
      let element = tupleType.elements.only,
      element.type.is(CompositionTypeSyntax.self)
    {
      addDiagnostic(
        node,
        position: node.questionMark.positionAfterSkippingLeadingTrivia,
        .ambiguousOptionalComposition,
        fixIts: [
          FixIt(
            message: .parenthesizeComposition,
            changes: [
              .makePresent(tupleType.leftParen),
              .makePresent(tupleType.rightParen),
            ]
          )
        ],
        handledNodes: [node.id, tupleType.id]
      )
    } else {
      handledNodes.append(node.id)
    }
    return .visitChildren
  }

  public override func visit(_ node: ImplicitlyUnwrappedOptionalTypeSyntax) -> SyntaxVisitorContinueKind {
    if handledNodes.contains(node.id) {
      return .skipChildren
    }

    if let someOrAny = node.wrappedType.as(SomeOrAnyTypeSyntax.self),
      let tupleType = someOrAny.constraint.as(TupleTypeSyntax.self),
      tupleType.leftParen.isMissing,
      tupleType.rightParen.isMissing,
      let element = tupleType.elements.only,
      element.type.is(CompositionTypeSyntax.self)
    {
      addDiagnostic(
        node,
        position: node.exclamationMark.positionAfterSkippingLeadingTrivia,
        .ambiguousOptionalComposition,
        fixIts: [
          FixIt(
            message: .parenthesizeComposition,
            changes: [
              .makePresent(tupleType.leftParen),
              .makePresent(tupleType.rightParen),
            ]
          )
        ],
        handledNodes: [node.id, tupleType.id]
      )
    } else {
      handledNodes.append(node.id)
    }
    return .visitChildren
  }

  override open func visit(_ node: OriginallyDefinedInAttributeArgumentsSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if let token = node.unexpectedBetweenModuleLabelAndColon?.onlyPresentToken(where: { $0.tokenKind.isIdentifier }),
      node.moduleLabel.isMissing
    {
      addDiagnostic(
        node,
        MissingNodesError(missingNodes: [Syntax(node.moduleLabel)]),
        fixIts: [
          FixIt(
            message: ReplaceTokensFixIt(
              replaceTokens: [token],
              replacements: [node.moduleLabel]
            ),
            changes: [
              FixIt.MultiNodeChange.makeMissing(token),
              FixIt.MultiNodeChange.makePresent(node.moduleLabel),
            ]
          )
        ],
        handledNodes: [node.moduleLabel.id, token.id]
      )
    }

    return .visitChildren
  }

  public override func visit(_ node: OperatorDeclSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if node.fixitySpecifier.presence == .missing {
      // Point at the 'operator' keyword: the missing fixity has no width and
      // would otherwise be placed at the end of the preceding token, which may
      // be on an earlier line.
      addDiagnostic(
        node.fixitySpecifier,
        position: node.operatorKeyword.positionAfterSkippingLeadingTrivia,
        .missingFixityInOperatorDeclaration,
        fixIts: [
          FixIt(
            message: InsertFixIt(tokenToBeInserted: .keyword(.prefix)),
            changes: .makePresent(node.fixitySpecifier)
          ),
          FixIt(
            message: InsertFixIt(tokenToBeInserted: .keyword(.infix)),
            changes: [
              FixIt.MultiNodeChange(
                .replace(
                  oldNode: Syntax(node.fixitySpecifier),
                  newNode: Syntax(TokenSyntax(.keyword(.infix), presence: .present))
                )
              )
            ]
          ),
          FixIt(
            message: InsertFixIt(tokenToBeInserted: .keyword(.postfix)),
            changes: [
              FixIt.MultiNodeChange(
                .replace(
                  oldNode: Syntax(node.fixitySpecifier),
                  newNode: Syntax(TokenSyntax(.keyword(.postfix), presence: .present))
                )
              )
            ]
          ),
        ],
        handledNodes: [node.fixitySpecifier.id]
      )
    }

    if let unexpected = node.unexpectedAfterOperatorPrecedenceAndTypes,
      unexpected.contains(where: { $0.is(PrecedenceGroupAttributeListSyntax.self) }) == true
    {
      addDiagnostic(
        unexpected,
        .operatorShouldBeDeclaredWithoutBody,
        fixIts: [
          FixIt(message: .removeOperatorBody, changes: .makeMissing(unexpected))
        ],
        handledNodes: [unexpected.id]
      )
    }

    func diagnoseIdentifierInOperatorName(unexpected: UnexpectedNodesSyntax?, name: TokenSyntax) {
      guard let unexpected = unexpected else {
        return
      }
      let message: DiagnosticMessage?
      if let identifier = unexpected.onlyPresentToken(where: { $0.tokenKind.isIdentifier }) {
        message = IdentifierNotAllowedInOperatorName(identifier: identifier)
      } else if let tokens = unexpected.onlyPresentTokens(satisfying: { _ in true }) {
        message = TokensNotAllowedInOperatorName(tokens: tokens)
      } else {
        message = nil
      }
      if let message {
        let fixIts: [FixIt]
        if node.name.isPresent {
          fixIts = [FixIt(message: RemoveNodesFixIt(unexpected), changes: .makeMissing(unexpected))]
        } else {
          fixIts = []
        }
        addDiagnostic(
          unexpected,
          message,
          highlights: [Syntax(unexpected)],
          fixIts: fixIts,
          handledNodes: [unexpected.id, node.name.id]
        )
      }
    }

    diagnoseIdentifierInOperatorName(unexpected: node.unexpectedBetweenOperatorKeywordAndName, name: node.name)
    diagnoseIdentifierInOperatorName(
      unexpected: node.unexpectedBetweenNameAndOperatorPrecedenceAndTypes,
      name: node.name
    )

    return .visitChildren
  }

  public override func visit(_ node: PoundSourceLocationSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if let unexpectedAfterRightParen = node.unexpectedAfterRightParen {
      addDiagnostic(
        unexpectedAfterRightParen,
        .extraTokensAtTheEndOfSourceLocationDirective,
        handledNodes: [unexpectedAfterRightParen.id]
      )
    }

    return .visitChildren
  }

  public override func visit(_ node: PrecedenceGroupAssignmentSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if let unexpected = node.unexpectedBetweenColonAndValue ?? node.unexpectedAfterValue, node.value.isMissing {
      addDiagnostic(
        unexpected,
        .invalidFlagAfterPrecedenceGroupAssignment,
        handledNodes: [unexpected.id, node.value.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: PrecedenceGroupAssociativitySyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if node.value.isMissing {
      addDiagnostic(
        Syntax(node.unexpectedBetweenColonAndValue) ?? Syntax(node.value),
        .invalidPrecedenceGroupAssociativity,
        handledNodes: [node.unexpectedBetweenColonAndValue?.id, node.value.id].compactMap({ $0 })
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: RepeatStmtSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    // A brace after 'while' starts the next statement rather than a condition.
    if node.condition.is(MissingExprSyntax.self), node.whileKeyword.presence == .present,
      node.whileKeyword.nextToken(viewMode: .sourceAccurate)?.tokenKind == .leftBrace
    {
      addDiagnostic(node.condition, .missingConditionAfterWhileInRepeatStmt, handledNodes: [node.condition.id])
    }

    return .visitChildren
  }

  public override func visit(_ node: ReturnStmtSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if node.expression != nil {
      exchangeNodes(
        unexpected: node.unexpectedBeforeReturnKeyword,
        unexpectedNodeCondition: { $0.tokenKind == .keyword(.try) },
        correctNodes: [node.expression?.as(TryExprSyntax.self)?.tryKeyword],
        message: { _ in .tryMustBePlacedOnReturnedExpr },
        moveFixIt: { MoveTokensAfterFixIt(movedTokens: $0, after: .keyword(.return)) }
      )
    }
    return .visitChildren
  }

  @_spi(ExperimentalLanguageFeatures)
  public override func visit(_ node: ThenStmtSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    exchangeNodes(
      unexpected: node.unexpectedBeforeThenKeyword,
      unexpectedNodeCondition: { $0.tokenKind == .keyword(.try) },
      correctNodes: [node.expression.as(TryExprSyntax.self)?.tryKeyword],
      message: { _ in .tryMustBePlacedOnThenExpr },
      moveFixIt: { MoveTokensAfterFixIt(movedTokens: $0, after: .keyword(.then)) }
    )
    return .visitChildren
  }

  public override func visit(_ node: SameTypeRequirementSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if node.equal.isMissing && node.rightType.isMissingAllTokens {
      addDiagnostic(
        node.equal,
        .missingConformanceRequirement,
        handledNodes: [node.equal.id, node.rightType.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: SimpleStringLiteralExprSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    var rawDelimiters: [TokenSyntax] = []

    if let unexpectedBeforeOpenQuote = node.unexpectedBeforeOpeningQuote?.onlyPresentToken(where: {
      $0.tokenKind.isRawStringDelimiter
    }) {
      rawDelimiters += [unexpectedBeforeOpenQuote]
    }

    if let unexpectedAfterCloseQuote = node.unexpectedAfterClosingQuote?.onlyPresentToken(where: {
      $0.tokenKind.isRawStringDelimiter
    }) {
      rawDelimiters += [unexpectedAfterCloseQuote]
    }

    if !rawDelimiters.isEmpty {
      addDiagnostic(
        node,
        .forbiddenExtendedEscapingString,
        fixIts: [
          FixIt(
            message: RemoveNodesFixIt(rawDelimiters),
            changes: .makeMissing(rawDelimiters)
          )
        ],
        handledNodes: rawDelimiters.map { $0.id }
      )
    }

    return .visitChildren
  }

  public override func visit(_ node: SimpleStringLiteralSegmentListSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    for segment in node {
      if let unexpectedAfterContent = segment.unexpectedAfterContent {
        addDiagnostic(
          node,
          .forbiddenInterpolatedString,
          handledNodes: [unexpectedAfterContent.id]
        )
      }
    }

    return .visitChildren
  }

  public override func visit(_ node: SourceFileSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if let extraneous = node.unexpectedBetweenStatementsAndEndOfFileToken, !extraneous.isEmpty {
      addDiagnostic(extraneous, ExtraneousCodeAtTopLevel(extraneousCode: extraneous), handledNodes: [extraneous.id])
    }
    return .visitChildren
  }

  public override func visit(_ node: StringLiteralExprSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    // recover from Objective-C style literals
    if let atSign = node.unexpectedBetweenOpeningPoundsAndOpeningQuote?.onlyPresentToken(where: {
      $0.tokenKind == .atSign
    }) {
      addDiagnostic(
        node,
        .stringLiteralAtSign,
        fixIts: [
          FixIt(message: RemoveNodesFixIt(atSign), changes: .makeMissing(atSign))
        ],
        handledNodes: [atSign.id]
      )
    }
    if let singleQuote = node.unexpectedBetweenOpeningPoundsAndOpeningQuote?.onlyPresentToken(where: {
      $0.tokenKind == .singleQuote
    }) {
      let fixIt = FixIt(
        message: ReplaceTokensFixIt(replaceTokens: [singleQuote], replacements: [node.openingQuote]),
        changes: [
          .makeMissing(singleQuote, transferTrivia: false),
          .makePresent(node.openingQuote, leadingTrivia: singleQuote.leadingTrivia),
          .makeMissing(node.unexpectedBetweenSegmentsAndClosingQuote, transferTrivia: false),
          .makePresent(
            node.closingQuote,
            trailingTrivia: node.unexpectedBetweenSegmentsAndClosingQuote?.trailingTrivia ?? []
          ),
        ]
      )
      addDiagnostic(
        singleQuote,
        .singleQuoteStringLiteral,
        fixIts: [fixIt],
        handledNodes: [
          node.unexpectedBetweenOpeningPoundsAndOpeningQuote?.id,
          node.openingQuote.id,
          node.unexpectedBetweenSegmentsAndClosingQuote?.id,
          node.closingQuote.id,
        ].compactMap { $0 }
      )
    } else if node.openingQuote.presence == .missing,
      node.unexpectedBetweenOpeningPoundsAndOpeningQuote == nil,
      node.closingQuote.presence == .missing,
      node.unexpectedBetweenClosingQuoteAndClosingPounds == nil,
      !node.segments.isMissingAllTokens
    {
      addDiagnostic(
        node,
        MissingBothStringQuotesOfStringSegments(stringSegments: node.segments),
        fixIts: [
          FixIt(
            message: InsertTokenFixIt(missingNodes: [Syntax(node.openingQuote), Syntax(node.closingQuote)]),
            changes: [
              .makePresent(node.openingQuote),
              .makePresent(node.closingQuote),
            ]
          )
        ],
        handledNodes: [
          node.openingQuote.id,
          node.closingQuote.id,
        ]
      )
    }

    for (diagnostic, handledNodes) in MultiLineStringLiteralIndentationDiagnosticsGenerator.diagnose(node) {
      addDiagnostic(diagnostic, handledNodes: handledNodes)
    }
    if case .stringSegment(let segment) = node.segments.last {
      if let invalidContent = segment.unexpectedBeforeContent?.onlyPresentToken(where: {
        $0.trailingTrivia.contains(where: { $0.isBackslash })
      }) {
        let fixIt = FixIt(
          message: .removeBackslash,
          changes: [
            .makePresent(segment.content),
            .makeMissing(invalidContent, transferTrivia: false),
          ]
        )
        addDiagnostic(
          invalidContent,
          position: invalidContent.endPositionBeforeTrailingTrivia,
          .escapedNewlineAtLastLineOfMultiLineStringLiteralNotAllowed,
          fixIts: [fixIt],
          handledNodes: [segment.id]
        )
      }
    }
    return .visitChildren
  }

  public override func visit(_ node: SubscriptDeclSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if let unexpected = node.unexpectedBetweenSubscriptKeywordAndGenericParameterClause,
      let nameTokens = unexpected.onlyPresentTokens(satisfying: { !$0.tokenKind.isLexerClassifiedKeyword })
    {
      addDiagnostic(
        unexpected,
        .subscriptsCannotHaveNames,
        fixIts: [
          FixIt(message: RemoveNodesFixIt(nameTokens), changes: .makeMissing(nameTokens))
        ],
        handledNodes: [unexpected.id]
      )
    }
    if let unexpected = node.parameterClause.unexpectedBeforeLeftParen,
      let nameTokens = unexpected.onlyPresentTokens(satisfying: { !$0.tokenKind.isLexerClassifiedKeyword })
    {
      addDiagnostic(
        unexpected,
        .subscriptsCannotHaveNames,
        fixIts: [
          FixIt(message: RemoveNodesFixIt(nameTokens), changes: .makeMissing(nameTokens))
        ],
        handledNodes: [unexpected.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: SwitchExprSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if node.subject.is(MissingExprSyntax.self) && !node.cases.isEmpty {
      addDiagnostic(node.subject, MissingExpressionInStatement(node: node), handledNodes: [node.subject.id])
    }

    return .visitChildren
  }

  public override func visit(_ node: SwitchCaseSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if node.attribute?.isMissingAllTokens != false && node.label.isMissingAllTokens {
      addDiagnostic(
        node.statements,
        .allStatementsInSwitchMustBeCoveredByCase,
        fixIts: [
          FixIt(message: InsertTokenFixIt(missingNodes: [Syntax(node.label)]), changes: .makePresent(node.label))
        ],
        handledNodes: [node.label.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: SwitchDefaultLabelSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if let unexpected = node.unexpectedBetweenDefaultKeywordAndColon,
      unexpected.first?.as(TokenSyntax.self)?.tokenKind == .keyword(.where)
    {
      addDiagnostic(unexpected, .defaultCannotBeUsedWithWhere, handledNodes: [unexpected.id])
    }
    return .visitChildren
  }

  public override func visit(_ node: ThrowStmtSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    exchangeNodes(
      unexpected: node.unexpectedBeforeThrowKeyword,
      unexpectedNodeCondition: { $0.tokenKind == .keyword(.try) },
      correctNodes: [node.expression.as(TryExprSyntax.self)?.tryKeyword],
      message: { _ in .tryMustBePlacedOnThrownExpr },
      moveFixIt: { MoveTokensAfterFixIt(movedTokens: $0, after: .keyword(.throw)) }
    )
    return .visitChildren
  }

  public override func visit(_ node: TryExprSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if node.expression.is(MissingExprSyntax.self) {
      addDiagnostic(
        node.expression,
        .expectedExpressionAfterTry,
        fixIts: [
          FixIt(
            message: InsertTokenFixIt(missingNodes: [Syntax(node.expression)]),
            changes: .makePresent(node.expression)
          )
        ],
        handledNodes: [node.expression.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: TupleTypeElementSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    exchangeNodes(
      unexpected: node.unexpectedBetweenInoutKeywordAndFirstName,
      unexpectedNodeCondition: { SimpleTypeSpecifierSyntax.SpecifierOptions(token: $0) != nil },
      correctNodes: node.type.as(AttributedTypeSyntax.self)?.specifiers.simpleSpecifiers ?? [],
      message: { SpecifierOnParameterName(misplacedSpecifiers: $0) },
      moveFixIt: { MoveTokensInFrontOfTypeFixIt(movedTokens: $0) },
      removeRedundantFixIt: { RemoveRedundantFixIt(removeTokens: $0) }
    )

    // A default argument, as in `(Int = 3, Int)`.
    if let unexpected = node.unexpectedBetweenTypeAndEllipsis,
      let equal = unexpected.first?.as(TokenSyntax.self), equal.tokenKind == .equal, unexpected.count >= 2
    {
      addDiagnostic(
        equal,
        .defaultArgumentInTupleType,
        fixIts: [FixIt(message: RemoveNodesFixIt(unexpected), changes: .makeMissing(unexpected))],
        handledNodes: [unexpected.id]
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: TypeEffectSpecifiersSyntax) -> SyntaxVisitorContinueKind {
    return handleEffectSpecifiers(node)
  }

  public override func visit(_ node: InheritanceClauseSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if let unexpected = node.unexpectedBeforeColon,
      let leftParen = unexpected.onlyPresentToken(where: { $0.tokenKind == .leftParen })
    {

      var handledNodes: [SyntaxIdentifier] = [
        leftParen.id,
        node.colon.id,
      ]

      var changes: [FixIt.MultiNodeChange] = [
        .makePresent(node.colon),
        .makeMissing(unexpected),
      ]

      var replaceTokens = [leftParen]

      if let rightParen = node.unexpectedAfterInheritedTypes?.onlyPresentToken(where: { $0.tokenKind == .rightParen }) {
        handledNodes += [rightParen.id]
        changes += [
          .makeMissing(rightParen)
        ]

        replaceTokens += [rightParen]
      }

      addDiagnostic(
        unexpected,
        .expectedColonClass,
        fixIts: [
          FixIt(
            message: ReplaceTokensFixIt(replaceTokens: replaceTokens, replacements: [.colonToken()]),
            changes: changes
          )
        ],
        handledNodes: handledNodes
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: TypeInitializerClauseSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if node.equal.isMissing {
      exchangeNodes(
        unexpected: node.unexpectedBeforeEqual,
        unexpectedNodeCondition: { $0.tokenKind == .colon },
        correctNodes: [node.equal],
        message: { _ in MissingNodesError(missingNodes: [Syntax(node.equal)]) },
        moveFixIt: { ReplaceTokensFixIt(replaceTokens: $0, replacements: [node.equal]) }
      )
    }
    return .visitChildren
  }

  public override func visit(_ node: UnresolvedTernaryExprSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }
    if node.colon.isMissing {
      if let siblings = node.parent?.children(viewMode: .all),
        let nodeIndex = siblings.index(of: node),
        let nextSibling = siblings[siblings.index(after: nodeIndex)...].first,
        nextSibling.is(MissingExprSyntax.self)
      {
        addDiagnostic(
          node.colon,
          .missingColonAndExprInTernaryExpr,
          fixIts: [
            FixIt(
              message: InsertTokenFixIt(missingNodes: [Syntax(node.colon), nextSibling]),
              changes: [
                .makePresent(node.colon),
                .makePresent(nextSibling),
              ]
            )
          ],
          handledNodes: [node.colon.id, nextSibling.id]
        )
      } else {
        addDiagnostic(
          node.colon,
          .missingColonInTernaryExpr,
          fixIts: [
            FixIt(message: InsertTokenFixIt(missingNodes: [Syntax(node.colon)]), changes: .makePresent(node.colon))
          ],
          handledNodes: [node.colon.id]
        )
      }
    }
    return .visitChildren
  }

  public override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if node.modifiers.hasError {
      for modifier in node.modifiers {
        guard let detail = modifier.detail else {
          continue
        }

        let unexpectedTokens: [TokenSyntax] = [
          detail.unexpectedBetweenLeftParenAndDetail, detail.unexpectedBetweenDetailAndRightParen,
        ]
        .compactMap { $0?.tokens(viewMode: .sourceAccurate) }
        .flatMap { $0 }

        // If there is no unexpected tokens it means we miss a paren or set keyword.
        // So we just skip the handling here
        guard let firstUnexpected = unexpectedTokens.first else {
          continue
        }

        let fixItMessage: ParserFixIt

        if detail.detail.presence == .missing {
          fixItMessage = ReplaceTokensFixIt(replaceTokens: unexpectedTokens, replacements: [detail.detail])
        } else {
          fixItMessage = RemoveNodesFixIt(unexpectedTokens)
        }

        addDiagnostic(
          firstUnexpected,
          MissingNodesError(missingNodes: [Syntax(detail.detail)]),
          fixIts: [
            FixIt(
              message: fixItMessage,
              changes: [
                .makePresent(detail.detail),
                .makeMissing(unexpectedTokens),
              ]
            )
          ],
          handledNodes: [detail.id] + unexpectedTokens.map(\.id)
        )
      }
    }

    let missingTries = node.bindings.compactMap({
      return $0.initializer?.value.as(TryExprSyntax.self)?.tryKeyword
    })
    exchangeNodes(
      unexpected: node.unexpectedBetweenModifiersAndBindingSpecifier,
      unexpectedNodeCondition: { $0.tokenKind == .keyword(.try) },
      correctNodes: missingTries,
      message: { _ in .tryOnInitialValueExpression },
      moveFixIt: { MoveTokensAfterFixIt(movedTokens: $0, after: .equal) },
      removeRedundantFixIt: { RemoveRedundantFixIt(removeTokens: $0) }
    )

    if node.attributes.isMissingAllTokens,
      let unexpected = node.bindings.compactMap({ $0.unexpectedBeforePattern }).first,
      unexpected.only?.is(AttributeListSyntax.self) ?? false
    {
      let fixIt = FixIt(
        message: MoveNodesInFrontOfFixIt(movedNodes: [unexpected], inFrontOf: node.bindingSpecifier.tokenKind),
        changes: [
          .makeMissing(unexpected),
          .makePresent(node.attributes, trailingTrivia: .space),
        ]
      )

      addDiagnostic(
        unexpected,
        .misplacedAttributeInVarDecl,
        fixIts: [fixIt],
        handledNodes: [node.attributes.id, unexpected.id]
      )
    }

    return .visitChildren
  }

  public override func visit(_ node: VersionTupleSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if let unexpectedAfterComponents = node.unexpectedAfterComponents {
      if unexpectedAfterComponents.allSatisfy({ $0.is(VersionComponentSyntax.self) }) {
        addDiagnostic(
          unexpectedAfterComponents,
          TrailingVersionAreIgnored(major: node.major, components: node.components),
          handledNodes: [unexpectedAfterComponents.id]
        )
      } else {
        addDiagnostic(
          unexpectedAfterComponents,
          CannotParseVersionTuple(versionTuple: unexpectedAfterComponents),
          handledNodes: [node.major.id, node.components.id, unexpectedAfterComponents.id]
        )
      }
    }

    return .visitChildren
  }

  public override func visit(_ node: WhileStmtSyntax) -> SyntaxVisitorContinueKind {
    if shouldSkip(node) {
      return .skipChildren
    }

    if node.conditions.only?.condition.is(MissingExprSyntax.self) == true,
      !node.body.leftBrace.isMissingAllTokens
    {
      addDiagnostic(node.conditions, MissingConditionInStatement(node: node), handledNodes: [node.conditions.id])
    }

    return .visitChildren
  }

  //==========================================================================//
  // IMPORTANT: If you are tempted to add a `visit` method here, please       //
  // insert it in alphabetical order above                                    //
  //==========================================================================//
}

/// The changes that turn `#else if` or `#elif` into `#elseif`: the first
/// token becomes the directive and the rest are removed, so that the edits
/// together cover just the text of the unexpected tokens.
private func elseIfChanges(
  unexpectedTokens: [TokenSyntax],
  unexpected: UnexpectedNodesSyntax,
  poundKeyword: TokenSyntax
) -> [FixIt.MultiNodeChange] {
  guard let first = unexpectedTokens.first, let last = unexpectedTokens.last, first.id != last.id,
    unexpected.count == unexpectedTokens.count
  else {
    return [
      .makeMissing(unexpected, transferTrivia: false),
      .makePresent(poundKeyword, leadingTrivia: unexpected.leadingTrivia),
    ]
  }
  let directive = TokenSyntax(
    poundKeyword.tokenKind,
    leadingTrivia: first.leadingTrivia,
    trailingTrivia: last.trailingTrivia,
    presence: .present
  )
  var changes: [FixIt.MultiNodeChange] = [
    FixIt.MultiNodeChange(primitiveChanges: [.replace(oldNode: Syntax(first), newNode: Syntax(directive))])
  ]
  for token in unexpectedTokens.dropFirst() {
    changes.append(
      FixIt.MultiNodeChange(primitiveChanges: [
        .replace(oldNode: Syntax(token), newNode: Syntax(TokenSyntax(.identifier(""), presence: .present)))
      ])
    )
  }
  return changes
}

extension FunctionTypeSyntax {
  /// Whether this type is part of a parameter clause that is itself missing a
  /// parenthesis. The missing parentheses of the type are then a consequence of
  /// that.
  fileprivate var isInsideIncompleteParameterClause: Bool {
    var current: Syntax? = Syntax(self).parent
    while let node = current {
      if let clause = node.as(FunctionParameterClauseSyntax.self) {
        return clause.leftParen.isMissing || clause.rightParen.isMissing
      }
      if let clause = node.as(ClosureParameterClauseSyntax.self) {
        return clause.leftParen.isMissing || clause.rightParen.isMissing
      }
      if node.is(CodeBlockItemSyntax.self) || node.is(MemberBlockItemSyntax.self) {
        return false
      }
      current = node.parent
    }
    return false
  }
}
