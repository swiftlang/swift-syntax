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

@_spi(RawSyntax) @_spi(ExperimentalLanguageFeatures) internal import SwiftSyntax

extension TokenConsumer {
  mutating func atStartOfExpression() -> Bool {
    if self.isAtModuleSelector() {
      var lookahead = self.lookahead()
      _ = lookahead.consumeModuleSelectorTokensIfPresent()
      // After a module selector, a lexer-classified keyword is a declaration
      // reference: 'parseDeclReferenceBase' remaps it to an identifier, so that
      // e.g. 'Module::as(x)' parses as a function call.
      if lookahead.currentToken.isLexerClassifiedKeyword {
        return true
      }
      return lookahead.atStartOfExpression()
    }

    switch self.at(anyIn: ExpressionStart.self) {
    case (.awaitTryMove, let handle)?:
      var lookahead = self.lookahead()
      lookahead.eat(handle)

      // These can be parsed as expressions with try/await.
      if lookahead.at(anyIn: SingleValueStatementExpression.self) != nil {
        return true
      }
      // Note we currently pass `preferExpr: false` to prefer diagnosing `try then`
      // as needing to be `then try`, rather than parsing `then` as an expression.
      if lookahead.atStartOfDeclaration() || lookahead.atStartOfStatement(preferExpr: false) {
        // If after the 'try' we are at a declaration or statement, it can't be a valid expression.
        // Decide how we want to consume the 'try':
        // If the declaration or statement starts at a new line, the user probably just forgot to write the expression after 'try' -> parse it as a TryExpr
        // If the declaration or statement starts at the same line, the user maybe tried to use 'try' as a modifier -> parse it as unexpected text in front of that decl or stmt.
        return lookahead.atStartOfLine
      } else {
        return true
      }
    case (.primaryExpressionStart(.atSign), _)?:
      break
    case (_, _)?:
      return true
    case nil:
      break
    }
    if self.at(.atSign) && self.peek(isAt: .stringQuote) {
      // Invalid Objective-C-style string literal
      return true
    }

    // 'repeat' is the start of a pack expansion expression.
    if self.at(.keyword(.repeat)) {
      // FIXME: 'repeat' followed by '{' could still be a pack
      // expansion, but we need to do more lookahead to figure out
      // whether the '{' is the start of a closure expression or a
      // brace statement for 'repeat { ... } while'
      let lookahead = self.lookahead()
      return lookahead.peek().rawTokenKind != .leftBrace
    }

    return false
  }
}

extension Parser {
  enum ExprFlavor {
    /// Parsing a normal expression, eg. inside a function calls.
    case basic

    /// Parsing the condition of a `if`/`guard`/`for`/... statement or something
    /// like the `where` clause after a `catch` clause.
    ///
    /// In these cases we need to disambiguate trailing closures from the
    /// statement's body.
    case stmtCondition

    /// Parsing the condition of a `#if` directive.
    ///
    /// We don't allow allow newlines here.
    case poundIfDirective

    /// Parsing an attribute's arguments, which can contain declaration
    /// references like `subscript` or `deinit`.
    case attributeArguments
  }

  enum PatternContext {
    /// There is no ambient pattern context.
    case none

    /// We're parsing a matching pattern that is not introduced via `let` or `var`.
    ///
    /// In this context, identifiers are references to the enclosing scopes, not a variable binding.
    ///
    /// ```
    /// case x.y <- 'x' must refer to some 'x' defined in another scope, it cannot be e.g. an enum type.
    /// ```
    case matching

    /// We're parsing a matching pattern that is introduced via `let`, `var`, or `inout`
    ///
    /// ```
    /// case let x.y <- 'x' must refer to the base of some member access, y must refer to some pattern-compatible identifier
    /// ```
    case bindingIntroducer

    var admitsBinding: Bool {
      switch self {
      case .bindingIntroducer:
        return true
      case .none, .matching:
        return false
      }
    }
  }

  /// Parse an expression.
  mutating func parseExpression(flavor: ExprFlavor, pattern: PatternContext) -> RawExprSyntax {
    // If we are parsing a refutable pattern, check to see if this is the start
    // of a let/var/is pattern.  If so, parse it as an UnresolvedPatternExpr and
    // let pattern type checking determine its final form.
    //
    // Only do this if we're parsing a pattern, to improve QoI on malformed
    // expressions followed by (e.g.) let/var decls.
    if pattern != .none {
      switch self.at(anyIn: MatchingPatternStart.self) {
      case (spec: .rhs(let bindingIntroducer), handle: _)?
      where self.withLookahead { $0.shouldParsePatternBinding(introducer: bindingIntroducer) }:
        fallthrough
      case (spec: .lhs(_), handle: _)?:
        let pattern = self.parseMatchingPattern(context: .matching)
        return RawExprSyntax(RawPatternExprSyntax(pattern: pattern, arena: self.arena))

      // If the token can't start a pattern, or contextually isn't parsed as a
      // binding introducer, handle as the start of a normal expression.
      case (spec: .rhs(_), handle: _)?,
        nil:
        // Not a pattern. Break out to parse as a normal expression below.
        break
      }
    }
    return self.parseSequenceExpression(flavor: flavor, pattern: pattern)
  }
}

extension Parser {
  /// Parse a sequence of expressions.
  mutating func parseSequenceExpression(
    flavor: ExprFlavor,
    pattern: PatternContext = .none
  ) -> RawExprSyntax {
    if flavor == .poundIfDirective && self.atStartOfLine {
      return RawExprSyntax(RawMissingExprSyntax(arena: self.arena))
    }

    // Parsed sequence elements except 'lastElement'.
    var elements = RawSyntaxNodeListBuilder<RawExprSyntax>()

    // The last element parsed. we don't eagerly append to 'elements' because we
    // don't want to populate the 'Array' unless the expression is actually
    // sequenced.
    var lastElement: RawExprSyntax

    lastElement = self.parseSequenceExpressionElement(
      flavor: flavor,
      pattern: pattern
    )

    var loopProgress = LoopProgressCondition()
    while self.hasProgressed(&loopProgress) {
      guard
        !lastElement.is(RawMissingExprSyntax.self),
        !(flavor == .poundIfDirective && self.atStartOfLine)
      else {
        break
      }

      // In a statement condition, `&& let x = y` (or `var`/`case`) is a
      // misspelled comma: leave the `&&` to the condition list.
      if flavor == .stmtCondition, self.atContextualPunctuator("&&"),
        self.peek(isAt: .keyword(.let), .keyword(.var), .keyword(.case))
          || self.peek(isAt: .poundAvailable, .poundUnavailable)
      {
        break
      }

      // Parse the operator.
      guard
        let (operatorExpr, rhsExpr) =
          self.parseSequenceExpressionOperator(flavor: flavor, pattern: pattern)
      else {
        // Not an operator. We're done.
        break
      }

      elements.append(lastElement, allocator: self.nodeListAllocator)
      elements.append(operatorExpr, allocator: self.nodeListAllocator)

      if let rhsExpr {
        // Operator parsing returned the RHS.
        lastElement = rhsExpr
      } else if flavor == .poundIfDirective && self.atStartOfLine {
        // Don't allow RHS at a newline for `#if` conditions.
        lastElement = RawExprSyntax(RawMissingExprSyntax(arena: self.arena))
        break
      } else {
        lastElement = self.parseSequenceExpressionElement(
          flavor: flavor,
          pattern: pattern
        )
      }
    }

    // There was no operators. Return the only element we parsed.
    if elements.isEmpty {
      return lastElement
    }

    precondition(
      elements.count.isMultiple(of: 2),
      "elements must have an even number of elements"
    )

    elements.append(lastElement, allocator: self.nodeListAllocator)

    return RawExprSyntax(
      RawSequenceExprSyntax(
        elements: RawExprListSyntax(elements: elements.build(), arena: self.arena),
        arena: self.arena
      )
    )
  }

  /// Parse an unresolved 'as' expression.
  mutating func parseUnresolvedAsExpr(
    handle: TokenConsumptionHandle
  ) -> (operator: RawExprSyntax, rhs: RawExprSyntax) {
    let asKeyword = self.eat(handle)
    let failable = self.consume(if: .postfixQuestionMark, .exclamationMark)
    let op = RawUnresolvedAsExprSyntax(
      asKeyword: asKeyword,
      questionOrExclamationMark: failable,
      arena: self.arena
    )

    // Parse the right type expression operand as part of the 'as' production.
    let type = self.parseType()
    let rhs = RawTypeExprSyntax(type: type, arena: self.arena)

    return (RawExprSyntax(op), RawExprSyntax(rhs))
  }

  /// Parse an expression sequence operators.
  ///
  /// Returns `nil` if the current token is not at an operator.
  /// Returns a tuple of an operator expression and an optional right operand
  /// expression. The right operand is only returned if it is not a common
  /// sequence element.
  mutating func parseSequenceExpressionOperator(
    flavor: ExprFlavor,
    pattern: PatternContext
  ) -> (operator: RawExprSyntax, rhs: RawExprSyntax?)? {
    enum ExpectedTokenKind: TokenSpecSet {
      case binaryOperator
      case infixQuestionMark
      case equal
      case `is`
      case `as`
      case async
      case arrow
      case `throws`

      init?(lexeme: Lexer.Lexeme, languageFeatures: Parser.LanguageFeatures) {
        func token() -> Self? {
          return switch lexeme.rawTokenKind {
          case .binaryOperator: .binaryOperator
          case .infixQuestionMark: .infixQuestionMark
          case .equal: .equal
          case .arrow: .arrow
          default: nil
          }
        }

        func keyword() -> Self? {
          guard let keyword = lexeme.keyword else {
            return nil
          }
          return switch keyword {
          case .is: .is
          case .as: .as
          case .async: .async
          case .throws: .throws
          default: nil
          }
        }

        guard let match = token() ?? keyword() else {
          return nil
        }
        self = match
      }

      var spec: TokenSpec {
        switch self {
        case .binaryOperator: return .binaryOperator
        case .infixQuestionMark: return .infixQuestionMark
        case .equal: return .equal
        case .is: return .keyword(.is)
        case .as: return .keyword(.as)
        case .async: return .keyword(.async)
        case .arrow: return .arrow
        case .throws: return .keyword(.throws)
        }
      }
    }

    switch self.at(anyIn: ExpectedTokenKind.self) {
    case (.binaryOperator, let handle)?:
      // Parse the operator.
      let operatorToken = self.eat(handle)
      let op = RawBinaryOperatorExprSyntax(operator: operatorToken, arena: arena)
      return (RawExprSyntax(op), nil)

    case (.infixQuestionMark, let handle)?:
      // Save the '?'.
      let question = self.eat(handle)
      let firstChoice = self.parseSequenceExpression(flavor: flavor, pattern: pattern)
      // Make sure there's a matching ':' after the middle expr.
      let (unexpectedBeforeColon, colon) = self.expect(.colon)

      let op = RawUnresolvedTernaryExprSyntax(
        questionMark: question,
        thenExpression: firstChoice,
        unexpectedBeforeColon,
        colon: colon,
        arena: self.arena
      )

      let rhs: RawExprSyntax?
      if colon.isMissing, self.atStartOfLine {
        rhs = RawExprSyntax(RawMissingExprSyntax(arena: self.arena))
      } else {
        rhs = nil
      }
      return (RawExprSyntax(op), rhs)

    case (.equal, let handle)?:
      switch pattern {
      case .matching, .bindingIntroducer:
        return nil
      case .none:
        let eq = self.eat(handle)
        let op = RawAssignmentExprSyntax(
          equal: eq,
          arena: self.arena
        )
        return (RawExprSyntax(op), nil)
      }

    case (.is, let handle)?:
      let isKeyword = self.eat(handle)
      let op = RawUnresolvedIsExprSyntax(
        isKeyword: isKeyword,
        arena: self.arena
      )

      // Parse the right type expression operand as part of the 'is' production.
      let type = self.parseType()
      let rhs = RawTypeExprSyntax(type: type, arena: self.arena)

      return (RawExprSyntax(op), RawExprSyntax(rhs))

    case (.as, let handle)?:
      return parseUnresolvedAsExpr(handle: handle)

    case (.async, _)?:
      if self.peek(isAt: .arrow, .keyword(.throws)) {
        fallthrough
      } else {
        return nil
      }
    case (.arrow, _)?, (.throws, _)?:
      var (effectSpecifiers, yields) = self.parseTypeEffectSpecifiers()

      let (unexpectedBeforeArrow, arrow) = self.expect(.arrow)

      let unexpectedAfterArrow = self.parseMisplacedEffectSpecifiers(&effectSpecifiers)

      let op = RawArrowExprSyntax(
        effectSpecifiers: effectSpecifiers,
        yieldClause: yields,
        unexpectedBeforeArrow,
        arrow: arrow,
        unexpectedAfterArrow,
        arena: self.arena
      )

      return (RawExprSyntax(op), nil)

    case nil:
      // Not an operator.
      return nil
    }
  }

  /// Make sure that we only accept `nonisolated(nonsending)` as a valid type specifier
  /// in expression context to minimize source compatibility impact.
  mutating func canParseNonisolatedAsSpecifierInExpressionContext() -> Bool {
    // If the token isn't even here, bail out before creating a lookahead.
    guard self.at(.keyword(.nonisolated)) else {
      return false
    }

    return withLookahead {
      $0.consumeAnyToken()

      if $0.currentToken.isAtStartOfLine {
        return false
      }

      guard $0.consume(if: .leftParen) != nil else {
        return false
      }

      guard $0.consume(if: TokenSpec(.nonsending, allowAtStartOfLine: false)) != nil else {
        return false
      }

      return $0.at(TokenSpec(.rightParen, allowAtStartOfLine: false))
    }
  }

  /// Parse an expression sequence element.
  mutating func parseSequenceExpressionElement(
    flavor: ExprFlavor,
    pattern: PatternContext = .none
  ) -> RawExprSyntax {
    // Try to parse '@' sign, 'inout', or 'nonisolated' as an attributed typerepr.
    if let type = parseAttributedTypeExprIfPresent() {
      return RawExprSyntax(type)
    }

    if let prefixExpr = parseSequenceExpressionElementPrefixIfPresent(flavor: flavor, pattern: pattern) {
      return prefixExpr
    }

    return self.parseUnaryExpression(flavor: flavor, pattern: pattern)
  }

  private mutating func parseAttributedTypeExprIfPresent() -> RawTypeExprSyntax? {
    if self.at(.atSign, .keyword(.inout))
      || self.canParseNonisolatedAsSpecifierInExpressionContext()
    {
      var lookahead = self.lookahead()
      if lookahead.canParseType() {
        let type = self.parseType()
        return RawTypeExprSyntax(
          type: type,
          arena: self.arena
        )
      }
    }
    return nil
  }

  private mutating func parseSequenceExpressionElementPrefixIfPresent(
    flavor: ExprFlavor,
    pattern: PatternContext
  ) -> RawExprSyntax? {
    // `async f()` is most likely a misspelling of `await f()`.
    if self.at(.keyword(.async)),
      self.peek(isAt: .identifier, .keyword(.self), .dollarIdentifier),
      !self.peek().isAtStartOfLine
    {
      let asyncTok = self.consumeAnyToken()
      let sub = self.parseSequenceExpressionElement(flavor: flavor, pattern: pattern)
      return RawExprSyntax(
        RawAwaitExprSyntax(
          RawUnexpectedNodesSyntax([asyncTok], arena: self.arena),
          awaitKeyword: self.missingToken(.await),
          expression: sub,
          arena: self.arena
        )
      )
    }

    switch self.at(anyIn: ExpressionModifierKeyword.self) {
    case (.await, let handle)?:
      let awaitTok = self.eat(handle)
      let sub = self.parseSequenceExpressionElement(
        flavor: flavor,
        pattern: pattern
      )
      return RawExprSyntax(
        RawAwaitExprSyntax(
          awaitKeyword: awaitTok,
          expression: sub,
          arena: self.arena
        )
      )

    case (.try, let handle)?:
      let tryKeyword = self.eat(handle)
      let mark = self.consume(if: .exclamationMark, .postfixQuestionMark)

      let expression = self.parseSequenceExpressionElement(
        flavor: flavor,
        pattern: pattern
      )
      return RawExprSyntax(
        RawTryExprSyntax(
          tryKeyword: tryKeyword,
          questionOrExclamationMark: mark,
          expression: expression,
          arena: self.arena
        )
      )
    case (.unsafe, let handle)?:
      if !atContextualKeywordPrefixedSyntax(exprFlavor: flavor, acceptClosure: true, preferPostfixExpr: false) {
        break
      }

      let unsafeTok = self.eat(handle)
      let sub = self.parseSequenceExpressionElement(
        flavor: flavor,
        pattern: pattern
      )
      return RawExprSyntax(
        RawUnsafeExprSyntax(
          unsafeKeyword: unsafeTok,
          expression: sub,
          arena: self.arena
        )
      )

    case (._borrow, let handle)?:
      assert(self.languageFeatures.contains(.oldOwnershipOperatorSpellings))
      fallthrough
    case (.borrow, let handle)?:
      if !atContextualKeywordPrefixedSyntax(exprFlavor: flavor) {
        break
      }
      let borrowTok = self.eat(handle)
      let sub = self.parseSequenceExpressionElement(
        flavor: flavor,
        pattern: pattern
      )
      return RawExprSyntax(
        RawBorrowExprSyntax(
          borrowKeyword: borrowTok,
          expression: sub,
          arena: self.arena
        )
      )

    case (.copy, let handle)?:
      if !atContextualKeywordPrefixedSyntax(exprFlavor: flavor) {
        break
      }

      let copyTok = self.eat(handle)
      let sub = self.parseSequenceExpressionElement(
        flavor: flavor,
        pattern: pattern
      )
      return RawExprSyntax(
        RawCopyExprSyntax(
          copyKeyword: copyTok,
          expression: sub,
          arena: self.arena
        )
      )

    case (._move, let handle)?:
      assert(self.languageFeatures.contains(.oldOwnershipOperatorSpellings))
      fallthrough
    case (.consume, let handle)?:
      if !atContextualKeywordPrefixedSyntax(exprFlavor: flavor) {
        break
      }

      let consumeKeyword = self.eat(handle)
      let sub = self.parseSequenceExpressionElement(
        flavor: flavor,
        pattern: pattern
      )
      return RawExprSyntax(
        RawConsumeExprSyntax(
          consumeKeyword: consumeKeyword,
          expression: sub,
          arena: self.arena
        )
      )

    case (.repeat, let handle)?:
      // 'repeat' is the start of a pack expansion expression.
      return RawExprSyntax(parsePackExpansionExpr(repeatHandle: handle, flavor: flavor, pattern: pattern))

    case (.each, let handle)?:
      if !atContextualKeywordPrefixedSyntax(exprFlavor: flavor) {
        break
      }

      let each = self.eat(handle)
      let pack = self.parseSequenceExpressionElement(flavor: flavor, pattern: pattern)
      return RawExprSyntax(
        RawPackElementExprSyntax(
          eachKeyword: each,
          pack: pack,
          arena: self.arena
        )
      )

    case (.any, _)?, (.some, _)?:
      if !atContextualKeywordPrefixedSyntax(exprFlavor: flavor) && !self.peek().isContextualPunctuator("~") {
        break
      }

      // 'any' and 'some' are parsed as a part of 'type'.
      let type = self.parseType()
      return RawExprSyntax(RawTypeExprSyntax(type: type, arena: self.arena))

    case nil:
      break
    }
    return nil
  }

  /// Parse an optional prefix operator followed by an expression.
  mutating func parseUnaryExpression(
    flavor: ExprFlavor,
    pattern: PatternContext = .none
  ) -> RawExprSyntax {
    // Try parse a single value statement as an expression (e.g do/if/switch).
    // Note we do this here in parseUnaryExpression as we don't allow postfix
    // syntax to be attached to such expressions to avoid ambiguities such as postfix
    // '.member', which can currently be parsed as a static dot member for a
    // result builder.
    switch self.at(anyIn: SingleValueStatementExpression.self) {
    case (.do, let handle)?:
      return RawExprSyntax(self.parseDoExpression(doHandle: .noRecovery(handle)))
    case (.if, let handle)?:
      return RawExprSyntax(self.parseIfExpression(ifHandle: .noRecovery(handle)))
    case (.switch, let handle)?:
      return RawExprSyntax(self.parseSwitchExpression(switchHandle: .noRecovery(handle)))
    default:
      break
    }

    // An operator that is separated from its operand is a prefix operator
    // with a space after it.
    if self.at(.binaryOperator), !self.currentToken.isAtStartOfLine, !self.currentToken.tokenText.hasPrefix("/"),
      self.currentToken.tokenText != "&", !self.peek().tokenText.hasPrefix("/"),
      !self.peek(isAt: .rightParen, .comma, .rightSquare),
      !self.peek(isAt: .rightBrace, .colon, .endOfFile),
      !self.peek(isAt: .semicolon, .equal, .arrow),
      !self.peek().isAtStartOfLine
    {
      let op = self.consumeAnyToken()
      let postfix = self.parseUnaryExpression(flavor: flavor, pattern: pattern)
      return RawExprSyntax(
        RawPrefixOperatorExprSyntax(
          RawUnexpectedNodesSyntax([op], arena: self.arena),
          operator: self.missingToken(.prefixOperator, text: op.tokenText),
          expression: postfix,
          arena: self.arena
        )
      )
    }

    switch self.at(anyIn: ExpressionPrefixOperator.self) {
    case (.prefixAmpersand, let handle)?:
      let amp = self.eat(handle)
      let expr = self.parseUnaryExpression(flavor: flavor, pattern: pattern)
      return RawExprSyntax(
        RawInOutExprSyntax(
          ampersand: amp,
          expression: expr,
          arena: self.arena
        )
      )

    case (.backslash, _)?:
      return RawExprSyntax(self.parseKeyPathExpression(pattern: pattern))

    case (.prefixOperator, let handle)?:
      let op = self.eat(handle)
      let postfix = self.parseUnaryExpression(flavor: flavor, pattern: pattern)
      return RawExprSyntax(
        RawPrefixOperatorExprSyntax(
          operator: op,
          expression: postfix,
          arena: self.arena
        )
      )

    default:
      // If the next token is not an operator, just parse this as expr-postfix.
      return self.parsePostfixExpression(
        flavor: flavor,
        pattern: pattern
      )
    }
  }

  /// Parse a postfix expression applied to another expression.
  mutating func parsePostfixExpression(
    flavor: ExprFlavor,
    pattern: PatternContext
  ) -> RawExprSyntax {
    let head = self.parsePrimaryExpression(pattern: pattern, flavor: flavor)
    guard !head.is(RawMissingExprSyntax.self) else {
      return head
    }
    return self.parsePostfixExpressionSuffix(
      head,
      flavor: flavor,
      pattern: pattern
    )
  }

  mutating func parseDottedExpressionSuffix(
    previousNode: (some RawSyntaxNodeProtocol)?
  ) -> (
    unexpectedPeriod: RawUnexpectedNodesSyntax?,
    period: RawTokenSyntax,
    declName: RawDeclReferenceExprSyntax,
    generics: RawGenericArgumentClauseSyntax?
  ) {
    precondition(self.at(.period))
    let (unexpectedPeriod, period, skipMemberName) = self.consumeMemberPeriod(previousNode: previousNode)
    if skipMemberName {
      let missingIdentifier = missingToken(.identifier)
      let declName = RawDeclReferenceExprSyntax(
        moduleSelector: nil,
        baseName: missingIdentifier,
        argumentNames: nil,
        arena: self.arena
      )
      return (unexpectedPeriod, period, declName, nil)
    }

    // Parse the name portion.
    let declName: RawDeclReferenceExprSyntax
    if !self.isAtModuleSelector(), let indexOrSelf = self.consume(if: .integerLiteral, .keyword(.self)) {
      // Handle "x.42" - a tuple index.
      declName = RawDeclReferenceExprSyntax(
        moduleSelector: nil,
        baseName: indexOrSelf,
        argumentNames: nil,
        arena: self.arena
      )
    } else {
      // Handle an arbitrary declaration name.
      declName = self.parseDeclReferenceExpr([.keywords, .compoundNames])
    }

    // Parse the generic arguments, if any.
    let generics: RawGenericArgumentClauseSyntax?
    if self.withLookahead({ $0.canParseAsGenericArgumentList() }) {
      generics = self.parseGenericArguments()
    } else {
      generics = nil
    }

    return (unexpectedPeriod, period, declName, generics)
  }

  mutating func parseDottedExpressionSuffix(_ start: RawExprSyntax?) -> RawExprSyntax {
    let (unexpectedPeriod, period, declName, generics) = parseDottedExpressionSuffix(previousNode: start)

    let memberAccess = RawMemberAccessExprSyntax(
      base: start,
      unexpectedPeriod,
      period: period,
      declName: declName,
      arena: self.arena
    )

    guard let generics = generics else {
      return RawExprSyntax(memberAccess)
    }

    return RawExprSyntax(
      RawGenericSpecializationExprSyntax(
        expression: memberAccess,
        genericArgumentClause: generics,
        arena: self.arena
      )
    )
  }

  mutating func parseIfConfigExpressionSuffix(
    _ start: RawExprSyntax?,
    flavor: ExprFlavor
  ) -> RawExprSyntax {
    precondition(self.at(.poundIf))

    let config = self.parsePoundIfDirective { parser in
      let head: RawExprSyntax
      if parser.at(.period) {
        head = parser.parseDottedExpressionSuffix(nil)
      } else if parser.at(.poundIf) {
        head = parser.parseIfConfigExpressionSuffix(nil, flavor: flavor)
      } else {
        // TODO: diagnose and skip.
        return nil
      }
      let result = parser.parsePostfixExpressionSuffix(
        head,
        flavor: flavor,
        pattern: .none
      )
      return .postfixExpression(result)
    }

    return RawExprSyntax(
      RawPostfixIfConfigExprSyntax(
        base: start,
        config: config,
        arena: self.arena
      )
    )
  }

  /// Parse the suffix of a postfix expression.
  mutating func parsePostfixExpressionSuffix(
    _ start: RawExprSyntax,
    flavor: ExprFlavor,
    pattern: PatternContext
  ) -> RawExprSyntax {
    // Handle suffix expressions.
    var leadingExpr = start
    var loopProgress = LoopProgressCondition()
    while self.hasProgressed(&loopProgress) {
      if flavor == .poundIfDirective && self.atStartOfLine {
        return leadingExpr
      }

      // Check for a .foo suffix.
      if self.at(.period) {
        leadingExpr = self.parseDottedExpressionSuffix(leadingExpr)
        continue
      }

      // If there is an expr-call-suffix, parse it and form a call.
      if let call = self.parsePostfixExpressionCallSuffixIfPresent(
        leadingExpr: leadingExpr,
        flavor: flavor,
        pattern: pattern
      ) {
        leadingExpr = call
        continue
      }

      // Check for a [expr] suffix.
      // Note that this cannot be the start of a new line.
      if let sub = self.parsePostfixExpressionSubscriptSuffixIfPresent(
        leadingExpr: leadingExpr,
        flavor: flavor,
        pattern: pattern
      ) {
        leadingExpr = sub
        continue
      }

      // Check for a trailing closure, if allowed.
      if let implicitCall = self.parsePostfixExpressionTrailingClosureSuffixIfPresent(
        leadingExpr: leadingExpr,
        flavor: flavor
      ) {
        leadingExpr = implicitCall

        // We only allow a single trailing closure on a call.  This could be
        // generalized in the future, but needs further design.
        if self.at(.leftBrace) {
          break
        }
        continue
      }

      // Check for a ?, !, or operator suffix.
      if let postfixOp = self.parsePostfixExpressionOperatorSuffixIfPresent(leadingExpr: leadingExpr) {
        leadingExpr = postfixOp
        continue
      }

      if self.at(.poundIf) {
        guard let ifConfigExpr = self.parsePostfixExpressionIfConfigSuffix(leadingExpr: leadingExpr, flavor: flavor)
        else {
          break
        }
        leadingExpr = ifConfigExpr
        continue
      }

      // Otherwise, we don't know what this token is, it must end the expression.
      break
    }
    return leadingExpr
  }

  private mutating func parsePostfixExpressionCallSuffixIfPresent(
    leadingExpr: RawExprSyntax,
    flavor: ExprFlavor,
    pattern: PatternContext
  ) -> RawExprSyntax? {
    guard let lparen = self.consume(if: TokenSpec(.leftParen, allowAtStartOfLine: false)) else {
      return nil
    }

    let args: RawSyntaxNodeList<RawLabeledExprSyntax>
    if flavor == .poundIfDirective,
      let reference = leadingExpr.as(RawDeclReferenceExprSyntax.self),
      reference.baseName.tokenText == "deploymentTargetAtLeast"
    {
      args = self.parseDeploymentTargetArgumentListElements(
        pattern: pattern,
        flavor: flavor.callArgumentFlavor
      )
    } else {
      args = self.parseArgumentListElements(
        pattern: pattern,
        flavor: flavor.callArgumentFlavor,
        allowTrailingComma: true
      )
    }
    let (unexpectedBeforeRParen, rparen) = self.expect(.rightParen)

    // If we can parse trailing closures, do so.
    let trailingClosure: RawClosureExprSyntax?
    let additionalTrailingClosures: RawMultipleTrailingClosureElementListSyntax
    if case .basic = flavor, self.at(.leftBrace), self.withLookahead({ $0.atValidTrailingClosure(flavor: flavor) }) {
      (trailingClosure, additionalTrailingClosures) = self.parseTrailingClosures(flavor: flavor)
    } else {
      trailingClosure = nil
      additionalTrailingClosures = self.emptyCollection(RawMultipleTrailingClosureElementListSyntax.self)
    }

    return RawExprSyntax(
      RawFunctionCallExprSyntax(
        calledExpression: leadingExpr,
        leftParen: lparen,
        arguments: RawLabeledExprListSyntax(elements: args, arena: self.arena),
        unexpectedBeforeRParen,
        rightParen: rparen,
        trailingClosure: trailingClosure,
        additionalTrailingClosures: additionalTrailingClosures,
        arena: self.arena
      )
    )
  }

  /// Parse the availability-style argument list of
  /// `deploymentTargetAtLeast`, e.g. `macOS 15, iOS 18, *`.
  private mutating func parseDeploymentTargetArgumentListElements(
    pattern: PatternContext,
    flavor: ExprFlavor
  ) -> RawSyntaxNodeList<RawLabeledExprSyntax> {
    guard !self.at(.rightParen) else {
      return .init()
    }

    var result = RawSyntaxNodeListBuilder<RawLabeledExprSyntax>()
    var loopProgress = LoopProgressCondition()
    repeat {
      let label: RawTokenSyntax?
      let expression: RawExprSyntax
      if self.at(.identifier) {
        label = self.consumeAnyToken()
        expression = self.parseExpression(flavor: flavor, pattern: pattern)
      } else {
        label = nil
        if self.atBinaryOperatorArgument() {
          expression = RawExprSyntax(self.parseDeclReferenceExpr(.operators))
        } else {
          expression = self.parseExpression(flavor: flavor, pattern: pattern)
        }
      }

      let trailingComma = self.consume(if: .comma)
      result.append(
        RawLabeledExprSyntax(
          label: label,
          colon: nil,
          expression: expression,
          trailingComma: trailingComma,
          arena: self.arena
        ),
        allocator: self.nodeListAllocator
      )

      if trailingComma == nil || self.at(.rightParen) {
        break
      }
    } while self.hasProgressed(&loopProgress)

    return result.build()
  }

  private mutating func parsePostfixExpressionSubscriptSuffixIfPresent(
    leadingExpr: RawExprSyntax,
    flavor: ExprFlavor,
    pattern: PatternContext
  ) -> RawExprSyntax? {
    guard let lsquare = self.consume(if: TokenSpec(.leftSquare, allowAtStartOfLine: false)) else {
      return nil
    }

    let args: RawSyntaxNodeList<RawLabeledExprSyntax>
    if self.at(.rightSquare) {
      args = .init()
    } else {
      args = self.parseArgumentListElements(
        pattern: pattern,
        allowTrailingComma: true
      )
    }
    let (unexpectedBeforeRSquare, rsquare) = self.expect(.rightSquare)

    // If we can parse trailing closures, do so.
    let trailingClosure: RawClosureExprSyntax?
    let additionalTrailingClosures: RawMultipleTrailingClosureElementListSyntax
    if case .basic = flavor, self.at(.leftBrace), self.withLookahead({ $0.atValidTrailingClosure(flavor: flavor) }) {
      (trailingClosure, additionalTrailingClosures) = self.parseTrailingClosures(flavor: flavor)
    } else {
      trailingClosure = nil
      additionalTrailingClosures = self.emptyCollection(RawMultipleTrailingClosureElementListSyntax.self)
    }

    return RawExprSyntax(
      RawSubscriptCallExprSyntax(
        calledExpression: leadingExpr,
        leftSquare: lsquare,
        arguments: RawLabeledExprListSyntax(elements: args, arena: self.arena),
        unexpectedBeforeRSquare,
        rightSquare: rsquare,
        trailingClosure: trailingClosure,
        additionalTrailingClosures: additionalTrailingClosures,
        arena: self.arena
      )
    )
  }

  private mutating func parsePostfixExpressionTrailingClosureSuffixIfPresent(
    leadingExpr: RawExprSyntax,
    flavor: ExprFlavor
  ) -> RawExprSyntax? {
    guard
      self.at(.leftBrace),
      !leadingExpr.raw.kind.isLiteralWithoutTrailingClosureSupport,
      self.withLookahead({ $0.atValidTrailingClosure(flavor: flavor) })
    else {
      return nil
    }

    // Add dummy blank argument list to the call expression syntax.
    let list = RawLabeledExprListSyntax(elements: .init(), arena: self.arena)
    let (first, rest) = self.parseTrailingClosures(flavor: flavor)

    return RawExprSyntax(
      RawFunctionCallExprSyntax(
        calledExpression: leadingExpr,
        leftParen: nil,
        arguments: list,
        rightParen: nil,
        trailingClosure: first,
        additionalTrailingClosures: rest,
        arena: self.arena
      )
    )
  }

  private mutating func parsePostfixExpressionOperatorSuffixIfPresent(
    leadingExpr: RawExprSyntax
  ) -> RawExprSyntax? {
    // Check for a ? suffix.
    if let question = self.consume(if: .postfixQuestionMark) {
      return RawExprSyntax(
        RawOptionalChainingExprSyntax(
          expression: leadingExpr,
          questionMark: question,
          arena: self.arena
        )
      )
    }

    // Check for a ! suffix.
    if let exlaim = self.consume(if: .exclamationMark) {
      return RawExprSyntax(
        RawForceUnwrapExprSyntax(
          expression: leadingExpr,
          exclamationMark: exlaim,
          arena: self.arena
        )
      )
    }

    // Check for a postfix-operator suffix.
    if let op = self.consume(if: .postfixOperator) {
      return RawExprSyntax(
        RawPostfixOperatorExprSyntax(
          expression: leadingExpr,
          operator: op,
          arena: self.arena
        )
      )
    }

    return nil
  }

  private mutating func parsePostfixExpressionIfConfigSuffix(
    leadingExpr: RawExprSyntax,
    flavor: ExprFlavor
  ) -> RawExprSyntax? {
    // Check if the first '#if' body starts with '.' <identifier>, and parse
    // it as a "postfix ifconfig expression".
    do {
      var lookahead = self.lookahead()
      // Skip to the first body. We may need to skip multiple '#if' directives
      // since we support nested '#if's. e.g.
      //   baseExpr
      //   #if CONDITION_1
      //     #if CONDITION_2
      //       .someMember
      var loopProgress = LoopProgressCondition()
      repeat {
        lookahead.eat(.poundIf)
        while !lookahead.at(.endOfFile) && !lookahead.currentToken.isAtStartOfLine {
          lookahead.skipSingle()
        }
      } while lookahead.at(.poundIf) && lookahead.hasProgressed(&loopProgress)

      guard lookahead.atStartOfPostfixExprSuffix() else {
        return nil
      }
    }

    return self.parseIfConfigExpressionSuffix(
      leadingExpr,
      flavor: flavor
    )
  }
}

extension Parser {
  /// Determine if this is a key path postfix operator like ".?!?".
  private func getNumOptionalKeyPathPostfixComponents(_ tokenText: SyntaxText, mayBeAfterTypeName: Bool) -> Int? {
    var mayBeAfterTypeName = mayBeAfterTypeName
    // Make sure every character is ".", "!", or "?", without two "."s in a row.
    var numComponents = 0
    var lastWasDot = false
    for byte in tokenText {
      if byte == UInt8(ascii: ".") {
        if !mayBeAfterTypeName {
          break
        }
        if lastWasDot {
          return nil
        }

        lastWasDot = true
        continue
      }

      if byte == UInt8(ascii: "!") || byte == UInt8(ascii: "?") {
        mayBeAfterTypeName = false
        lastWasDot = false
        numComponents += 1
        continue
      }

      return nil
    }

    return numComponents
  }

  /// Consume the optional key path postfix ino a set of key path components.
  private mutating func consumeOptionalKeyPathPostfix(
    numComponents: Int,
    mayBeAfterTypeName: inout Bool
  ) -> RawSyntaxNodeList<RawKeyPathComponentSyntax> {
    var components = RawSyntaxNodeListBuilder<RawKeyPathComponentSyntax>()

    for _ in 0..<numComponents {
      // Consume a period, if there is one.
      var unexpectedBeforeComponent: RawUnexpectedNodesSyntax?
      var period = self.consume(ifPrefix: ".", as: .period)
      if !mayBeAfterTypeName {
        // A period is only permitted after the type name. See comment on `mayBeAfterTypeName` in `parseKeyPathExpression`.
        unexpectedBeforeComponent = RawUnexpectedNodesSyntax([period], arena: arena)
        period = nil
      }

      // Consume the '!' or '?'.
      let questionOrExclaim =
        self.consume(ifPrefix: "!", as: .exclamationMark)
        ?? self.expectWithoutRecovery(prefix: "?", as: .postfixQuestionMark)

      mayBeAfterTypeName = false
      components.append(
        RawKeyPathComponentSyntax(
          period: period,
          unexpectedBeforeComponent,
          component: .optional(
            RawKeyPathOptionalComponentSyntax(
              questionOrExclamationMark: questionOrExclaim,
              arena: self.arena
            )
          ),
          arena: self.arena
        ),
        allocator: self.nodeListAllocator
      )
    }

    return components.build()
  }

  /// Parse a keypath expression.
  mutating func parseKeyPathExpression(pattern: PatternContext) -> RawKeyPathExprSyntax {
    // Consume '\'.
    let (unexpectedBeforeBackslash, backslash) = self.expect(.backslash)

    // For uniformity, \.foo is parsed as if it were MAGIC.foo, so we need to
    // make sure the . is there, but parsing the ? in \.? as .? doesn't make
    // sense. This is all made more complicated by .?. being considered an
    // operator token. Since keypath allows '.!' '.?' and '.[', consume '.'
    // the token is an operator starts with '.', or the following token is '['.
    let rootType: RawTypeSyntax?
    if !self.at(prefix: ".") {
      rootType = self.parseSimpleType(allowMemberTypes: false)
    } else {
      rootType = nil
    }

    var components = RawSyntaxNodeListBuilder<RawKeyPathComponentSyntax>()
    var loopProgress = LoopProgressCondition()
    // Whether all components parsed so far are property components and we could thus be after the base type name of the
    // subscript. Syntax like `.[2]` or `.?` is only permitted after the type name. Since we don't know what constitutes
    // a nested type reference and what constitutes a type's member, we can only disallow it in the parser after seeing
    // the first non-property component.
    var mayBeAfterTypeName = true
    while self.hasProgressed(&loopProgress) {
      // Check for a [] or .[] suffix.
      if self.at(TokenSpec(.leftSquare, allowAtStartOfLine: false))
        || (mayBeAfterTypeName && self.at(.period) && self.peek(isAt: .leftSquare))
      {
        // Consume the '.', if it's allowed here.
        let period: RawTokenSyntax?
        if !self.at(.leftSquare) {
          period = self.consumeAnyToken()
        } else {
          period = nil
        }

        precondition(self.at(.leftSquare))
        let lsquare = self.consumeAnyToken()
        let args: RawSyntaxNodeList<RawLabeledExprSyntax>
        if self.at(.rightSquare) {
          args = .init()
        } else {
          args = self.parseArgumentListElements(
            pattern: pattern,
            allowTrailingComma: true
          )
        }
        let (unexpectedBeforeRSquare, rsquare) = self.expect(.rightSquare)

        mayBeAfterTypeName = false
        components.append(
          RawKeyPathComponentSyntax(
            period: period,
            component: .subscript(
              RawKeyPathSubscriptComponentSyntax(
                leftSquare: lsquare,
                arguments: RawLabeledExprListSyntax(elements: args, arena: self.arena),
                unexpectedBeforeRSquare,
                rightSquare: rsquare,
                arena: self.arena
              )
            ),
            arena: self.arena
          ),
          allocator: self.nodeListAllocator
        )
        continue
      }

      // Check for an operator starting with '.' that contains only
      // periods, '?'s, and '!'s. Expand that into key path components.
      if self.at(.prefixOperator, .binaryOperator, .postfixOperator) || self.at(.postfixQuestionMark, .exclamationMark),
        let numComponents = getNumOptionalKeyPathPostfixComponents(
          currentToken.tokenText,
          mayBeAfterTypeName: mayBeAfterTypeName
        ),
        numComponents > 0
      {
        components.append(
          contentsOf: self.consumeOptionalKeyPathPostfix(
            numComponents: numComponents,
            mayBeAfterTypeName: &mayBeAfterTypeName
          ).buffer,
          allocator: self.nodeListAllocator
        )
        continue
      }

      // Check for a .name, .1, .name(), .name("Kiwi"), .name(fruit:),
      // .name(_:), .name(fruit: "Kiwi) suffix.
      if self.at(.period) {
        let (unexpectedPeriod, period, declName, generics) = parseDottedExpressionSuffix(
          previousNode: components.last?.raw ?? rootType?.raw ?? backslash.raw
        )

        // If fully applied method component, parse as a keypath method.
        if self.languageFeatures.contains(.keypathWithMethodMembers)
          && self.at(.leftParen)
        {
          var (unexpectedBeforeLParen, leftParen) = self.expect(.leftParen)
          if let generics = generics {
            unexpectedBeforeLParen = RawUnexpectedNodesSyntax(
              (unexpectedBeforeLParen?.elements ?? []) + [RawSyntax(generics)],
              arena: self.arena
            )
          }
          let args = self.parseArgumentListElements(
            pattern: pattern,
            allowTrailingComma: true
          )
          let (unexpectedBeforeRParen, rightParen) = self.expect(.rightParen)

          components.append(
            RawKeyPathComponentSyntax(
              unexpectedPeriod,
              period: period,
              component: .method(
                RawKeyPathMethodComponentSyntax(
                  declName: declName,
                  unexpectedBeforeLParen,
                  leftParen: leftParen,
                  arguments: RawLabeledExprListSyntax(elements: args, arena: self.arena),
                  unexpectedBeforeRParen,
                  rightParen: rightParen,
                  arena: self.arena
                )
              ),
              arena: self.arena
            ),
            allocator: self.nodeListAllocator
          )
          continue
        }
        // Else, parse as a property.
        components.append(
          RawKeyPathComponentSyntax(
            unexpectedPeriod,
            period: period,
            component: .property(
              RawKeyPathPropertyComponentSyntax(
                declName: declName,
                genericArgumentClause: generics,
                arena: self.arena
              )
            ),
            arena: self.arena
          ),
          allocator: self.nodeListAllocator
        )
        continue
      }

      // No more postfix expressions.
      break
    }
    return RawKeyPathExprSyntax(
      unexpectedBeforeBackslash,
      backslash: backslash,
      root: rootType,
      components: RawKeyPathComponentListSyntax(
        elements: components.build(),
        arena: self.arena
      ),
      arena: self.arena
    )
  }
}

extension Parser {
  /// Parse a "primary expression" - these are the most basic leaves of the
  /// Swift expression grammar.
  mutating func parsePrimaryExpression(
    pattern: PatternContext,
    flavor: ExprFlavor
  ) -> RawExprSyntax {
    switch self.at(anyIn: PrimaryExpressionStart.self) {
    case (.integerLiteral, let handle)?:
      let literal = self.eat(handle)
      return RawExprSyntax(
        RawIntegerLiteralExprSyntax(
          literal: literal,
          arena: self.arena
        )
      )
    case (.floatLiteral, let handle)?:
      let literal = self.eat(handle)
      return RawExprSyntax(
        RawFloatLiteralExprSyntax(
          literal: literal,
          arena: self.arena
        )
      )
    case (.atSign, _)?:
      return RawExprSyntax(self.parseStringLiteral())
    case (.rawStringDelimiter, _)?, (.stringQuote, _)?, (.multilineStringQuote, _)?, (.singleQuote, _)?:
      return RawExprSyntax(self.parseStringLiteral())
    case (.extendedRegexDelimiter, _)?, (.regexSlash, _)?:
      return RawExprSyntax(self.parseRegexLiteral())
    case (.nil, let handle)?:
      let nilKeyword = self.eat(handle)
      return RawExprSyntax(
        RawNilLiteralExprSyntax(
          nilKeyword: nilKeyword,
          arena: self.arena
        )
      )
    case (.true, let handle)?,
      (.false, let handle)?:
      let literal = self.eat(handle)
      return RawExprSyntax(
        RawBooleanLiteralExprSyntax(
          literal: literal,
          arena: self.arena
        )
      )
    case (.colonColon, _)?,  // Module selector with no module name
      (.wildcard, _)? where self.isAtModuleSelector(),  // Module selectors with invalid module names
      (.Any, _)? where self.isAtModuleSelector(),
      (.`self`, _)? where self.isAtModuleSelector(),
      (.`Self`, _)? where self.isAtModuleSelector(),
      (.super, _)? where self.isAtModuleSelector():
      return self.parseIdentifierExpression(flavor: flavor)
    case (.identifier, let handle)?, (.self, let handle)?, (.`init`, let handle)?, (.`deinit`, let handle)?,
      (.`subscript`, let handle)?:
      // If we have "case let x" followed by ".", "(", "[", or a generic
      // argument list, we parse x as a normal name, not a binding, because it
      // is the start of an enum or expr pattern.
      if pattern.admitsBinding && self.lookahead().isInBindingPatternPosition() {
        let identifier = self.eat(handle)
        let patternNode = RawIdentifierPatternSyntax(
          identifier: identifier,
          arena: self.arena
        )
        return RawExprSyntax(RawPatternExprSyntax(pattern: patternNode, arena: self.arena))
      }

      return self.parseIdentifierExpression(flavor: flavor)
    case (.Self, _)?:  // Self
      return self.parseIdentifierExpression(flavor: flavor)
    case (.Any, _)?:  // Any
      return RawExprSyntax(RawTypeExprSyntax(type: self.parseAnyType(), arena: self.arena))
    case (.dollarIdentifier, _)?:
      return RawExprSyntax(self.parseAnonymousClosureArgument())
    case (.wildcard, let handle)?:  // _
      let wild = self.eat(handle)
      return RawExprSyntax(
        RawDiscardAssignmentExprSyntax(
          wildcard: wild,
          arena: self.arena
        )
      )
    case (.pound, _)?:
      return RawExprSyntax(
        self.parseMacroExpansionExpr(pattern: pattern, flavor: flavor)
      )
    case (.poundAvailable, _)?, (.poundUnavailable, _)?:
      let poundAvailable = self.parsePoundAvailableConditionElement()
      return RawExprSyntax(
        RawDeclReferenceExprSyntax(
          moduleSelector: nil,
          RawUnexpectedNodesSyntax([poundAvailable], arena: self.arena),
          baseName: missingToken(.identifier),
          argumentNames: nil,
          arena: self.arena
        )
      )
    case (.leftBrace, _)?:  // expr-closure
      return RawExprSyntax(self.parseClosureExpression())
    case (.period, let handle)?:  // .foo
      let period = self.eat(handle)

      // Special case ".<integer_literal>" like ".4".  This isn't valid, but the
      // developer almost certainly meant to use "0.4".  Diagnose this, and
      // recover as if they wrote that.
      if let integerLiteral = self.consume(if: .integerLiteral) {
        let text = arena.intern(
          "0" + String(syntaxText: period.tokenText) + String(syntaxText: integerLiteral.tokenText)
        )
        return RawExprSyntax(
          RawFloatLiteralExprSyntax(
            literal: RawTokenSyntax(
              missing: .floatLiteral,
              text: text,
              arena: self.arena
            ),
            RawUnexpectedNodesSyntax(
              [
                period,
                integerLiteral,
              ],
              arena: self.arena
            ),
            arena: self.arena
          )
        )
      }

      let declName = self.parseDeclReferenceExpr([.keywords, .compoundNames])
      return RawExprSyntax(
        RawMemberAccessExprSyntax(
          base: nil,
          period: period,
          declName: declName,
          arena: self.arena
        )
      )
    case (.super, _)?:  // 'super'
      return RawExprSyntax(self.parseSuperExpression())

    case (.leftParen, _)?:
      // Build a tuple expression syntax node.
      // AST differentiates paren and tuple expression where the former allows
      // only one element without label. However, libSyntax tree doesn't have this
      // differentiation. A tuple expression node in libSyntax can have a single
      // element without label.
      return RawExprSyntax(self.parseTupleExpression(pattern: pattern))

    case (.leftSquare, _)?:
      return self.parseCollectionLiteral()

    case nil:
      return RawExprSyntax(RawMissingExprSyntax(arena: self.arena))
    }
  }
}

extension Parser {
  /// Parse an identifier as an expression.
  mutating func parseIdentifierExpression(flavor: ExprFlavor) -> RawExprSyntax {
    var options: DeclNameOptions = .compoundNames
    switch flavor {
    case .basic, .poundIfDirective, .stmtCondition: break
    case .attributeArguments: options.insert(.keywordsUsingSpecialNames)
    }

    let declName = self.parseDeclReferenceExpr(options)
    guard self.withLookahead({ $0.canParseAsGenericArgumentList() }) else {
      return RawExprSyntax(declName)
    }

    let generics = self.parseGenericArguments()
    return RawExprSyntax(
      RawGenericSpecializationExprSyntax(
        expression: declName,
        genericArgumentClause: generics,
        arena: self.arena
      )
    )
  }
}

extension Parser {
  /// Parse a macro expansion as an expression.
  mutating func parseMacroExpansionExpr(
    pattern: PatternContext,
    flavor: ExprFlavor
  ) -> RawMacroExpansionExprSyntax {
    var (unexpectedBeforePound, pound) = self.expect(.pound)
    if pound.trailingTriviaByteLength > 0 || currentToken.leadingTriviaByteLength > 0 {
      // If there are whitespaces after '#' diagnose.
      let diagnostic = TokenDiagnostic(
        .extraneousTrailingWhitespaceError,
        byteOffset: pound.leadingTriviaByteLength + pound.tokenText.count
      )
      pound = pound.tokenView.withTokenDiagnostic(tokenDiagnostic: diagnostic, arena: self.arena)
    }

    let moduleSelector: RawModuleSelectorSyntax?
    if !self.atStartOfLine {
      (moduleSelector, _) = self.parseModuleSelectorIfPresent()
    } else {
      moduleSelector = nil
    }

    let unexpectedBeforeMacroName: RawUnexpectedNodesSyntax?
    let macroName: RawTokenSyntax
    if !self.atStartOfLine {
      (unexpectedBeforeMacroName, macroName) = self.expectIdentifier(allowKeywordsAsIdentifier: true)
    } else {
      unexpectedBeforeMacroName = nil
      macroName = self.missingToken(.identifier)
    }

    // Parse the optional generic argument list.
    let generics: RawGenericArgumentClauseSyntax?
    if self.withLookahead({ $0.canParseAsGenericArgumentList() }) {
      generics = self.parseGenericArguments()
    } else {
      generics = nil
    }

    // Parse the optional parenthesized argument list.
    // Built-in '#selector', '#keyPath', and object literal ('#colorLiteral',
    // '#imageLiteral', '#fileLiteral') expressions always require a
    // parenthesized argument list, and the C++ parser permits a newline before
    // the opening '(' for them.
    let allowAtStartOfLine: Bool
    if moduleSelector == nil && generics == nil {
      switch macroName.tokenText {
      case "selector", "keyPath", "colorLiteral", "imageLiteral", "fileLiteral":
        allowAtStartOfLine = true
      default:
        allowAtStartOfLine = false
      }
    } else {
      allowAtStartOfLine = false
    }
    let leftParen = self.consume(if: TokenSpec(.leftParen, allowAtStartOfLine: allowAtStartOfLine))
    let args: RawSyntaxNodeList<RawLabeledExprSyntax>
    let unexpectedBeforeRightParen: RawUnexpectedNodesSyntax?
    let rightParen: RawTokenSyntax?
    if leftParen != nil {
      args = parseArgumentListElements(
        pattern: pattern,
        allowTrailingComma: true
      )
      (unexpectedBeforeRightParen, rightParen) = self.expect(.rightParen)
    } else {
      args = .init()
      unexpectedBeforeRightParen = nil
      rightParen = nil
    }

    // Parse the optional trailing closures.
    let trailingClosure: RawClosureExprSyntax?
    let additionalTrailingClosures: RawMultipleTrailingClosureElementListSyntax
    if case .basic = flavor, self.at(.leftBrace), self.withLookahead({ $0.atValidTrailingClosure(flavor: flavor) }) {
      (trailingClosure, additionalTrailingClosures) = self.parseTrailingClosures(flavor: flavor)
    } else {
      trailingClosure = nil
      additionalTrailingClosures = self.emptyCollection(RawMultipleTrailingClosureElementListSyntax.self)
    }

    return RawMacroExpansionExprSyntax(
      unexpectedBeforePound,
      pound: pound,
      moduleSelector: moduleSelector,
      unexpectedBeforeMacroName,
      macroName: macroName,
      genericArgumentClause: generics,
      leftParen: leftParen,
      arguments: RawLabeledExprListSyntax(elements: args, arena: self.arena),
      unexpectedBeforeRightParen,
      rightParen: rightParen,
      trailingClosure: trailingClosure,
      additionalTrailingClosures: additionalTrailingClosures,
      arena: self.arena
    )
  }
}

extension Parser {
  /// Parse a pack expansion as an expression.
  mutating func parsePackExpansionExpr(
    repeatHandle: TokenConsumptionHandle,
    flavor: ExprFlavor,
    pattern: PatternContext
  ) -> RawPackExpansionExprSyntax {
    let repeatKeyword = self.eat(repeatHandle)
    let repetitionPattern = self.parseExpression(flavor: flavor, pattern: pattern)

    return RawPackExpansionExprSyntax(
      repeatKeyword: repeatKeyword,
      repetitionPattern: repetitionPattern,
      arena: self.arena
    )
  }
}

extension Parser {
  /// Parse a regular expression literal.
  ///
  /// The broad structure of the regular expression is validated by the lexer.
  mutating func parseRegexLiteral() -> RawRegexLiteralExprSyntax {
    // See if we have an opening set of pounds.
    let openingPounds = self.consume(if: .regexPoundDelimiter)

    // Parse the opening slash.
    let (unexpectedBeforeSlash, openingSlash) = self.expect(.regexSlash)

    // If we had opening pounds, there should be no trivia for the slash.
    if let openingPounds {
      precondition(openingPounds.trailingTriviaByteLength == 0 && openingSlash.leadingTriviaByteLength == 0)
    }

    // Parse the pattern and closing slash, avoiding recovery or leading trivia
    // as the lexer should provide the tokens exactly in order without trivia,
    // otherwise they should be treated as missing.
    let regex = self.expectWithoutRecoveryOrLeadingTrivia(.regexLiteralPattern)
    let closingSlash = self.expectWithoutRecoveryOrLeadingTrivia(.regexSlash)

    // Finally, parse a closing set of pounds.
    let (unexpectedBeforeClosePounds, closingPounds) = parsePoundDelimiter(
      .regexPoundDelimiter,
      matching: openingPounds
    )

    return RawRegexLiteralExprSyntax(
      openingPounds: openingPounds,
      unexpectedBeforeSlash,
      openingSlash: openingSlash,
      regex: regex,
      closingSlash: closingSlash,
      unexpectedBeforeClosePounds,
      closingPounds: closingPounds,
      arena: self.arena
    )
  }
}

extension Parser {
  /// Parse a 'super' reference to the superclass instance of a class.
  mutating func parseSuperExpression() -> RawSuperExprSyntax {
    // Parse the 'super' reference.
    let (unexpectedBeforeSuperKeyword, superKeyword) = self.expect(.keyword(.super))
    return RawSuperExprSyntax(
      unexpectedBeforeSuperKeyword,
      superKeyword: superKeyword,
      arena: self.arena
    )
  }
}

extension Parser {
  /// Parse a tuple expression.
  mutating func parseTupleExpression(pattern: PatternContext) -> RawTupleExprSyntax {
    let (unexpectedBeforeLParen, lparen) = self.expect(.leftParen)
    let elements = self.parseArgumentListElements(
      pattern: pattern,
      allowTrailingComma: true
    )
    let (unexpectedBeforeRParen, rparen) = self.expect(.rightParen)
    return RawTupleExprSyntax(
      unexpectedBeforeLParen,
      leftParen: lparen,
      elements: RawLabeledExprListSyntax(elements: elements, arena: self.arena),
      unexpectedBeforeRParen,
      rightParen: rparen,
      arena: self.arena
    )
  }
}

extension Parser {
  enum CollectionKind {
    case dictionary(
      key: RawExprSyntax,
      unexpectedBeforeColon: RawUnexpectedNodesSyntax?,
      colon: RawTokenSyntax,
      value: RawExprSyntax
    )
    case array(RawExprSyntax)

    /// The elements of a collection literal, gathered as whichever kind of
    /// element its first one decided.
    fileprivate struct Elements {
      var array = RawSyntaxNodeListBuilder<RawArrayElementSyntax>()
      var dictionary = RawSyntaxNodeListBuilder<RawDictionaryElementSyntax>()
    }

    /// Append the element this describes to `elements`, unless it is empty.
    ///
    /// Returns `false` if it is empty.
    fileprivate func appendElement(
      trailingComma: RawTokenSyntax?,
      to elements: inout Elements,
      allocator: RawSyntaxNodeListAllocator,
      arena: RawSyntaxArena
    ) -> Bool {
      switch self {
      case .array(let el):
        let element = RawArrayElementSyntax(
          expression: el,
          trailingComma: trailingComma,
          arena: arena
        )
        if element.isEmpty {
          return false
        }
        elements.array.append(element, allocator: allocator)
      case .dictionary(let key, let unexpectedBeforeColon, let colon, let value):
        let element = RawDictionaryElementSyntax(
          key: key,
          unexpectedBeforeColon,
          colon: colon,
          value: value,
          trailingComma: trailingComma,
          arena: arena
        )
        if element.isEmpty {
          return false
        }
        elements.dictionary.append(element, allocator: allocator)
      }
      return true
    }

    fileprivate func makeCollection(
      _ unexpectedBeforeLSquare: RawUnexpectedNodesSyntax?,
      lsquare: RawTokenSyntax,
      elements: Elements,
      _ unexpectedBeforeRSquare: RawUnexpectedNodesSyntax?,
      rsquare: RawTokenSyntax,
      arena: RawSyntaxArena
    ) -> RawExprSyntax {
      switch self {
      case .dictionary:
        return RawExprSyntax(
          RawDictionaryExprSyntax(
            unexpectedBeforeLSquare,
            leftSquare: lsquare,
            content: .elements(RawDictionaryElementListSyntax(elements: elements.dictionary.build(), arena: arena)),
            unexpectedBeforeRSquare,
            rightSquare: rsquare,
            arena: arena
          )
        )
      case .array:
        return RawExprSyntax(
          RawArrayExprSyntax(
            unexpectedBeforeLSquare,
            leftSquare: lsquare,
            elements: RawArrayElementListSyntax(elements: elements.array.build(), arena: arena),
            unexpectedBeforeRSquare,
            rightSquare: rsquare,
            arena: arena
          )
        )
      }
    }
  }

  /// Parse an element of an array or dictionary literal.
  mutating func parseCollectionElement(_ existing: CollectionKind?) -> CollectionKind {
    let key = self.parseExpression(flavor: .basic, pattern: .none)
    switch existing {
    case .array(_):
      return .array(key)
    case nil:
      guard self.at(.colon) else {
        return .array(key)
      }
      fallthrough
    case .dictionary:
      let (unexpectedBeforeColon, colon) = self.expect(.colon)
      let value = self.parseExpression(flavor: .basic, pattern: .none)
      return .dictionary(key: key, unexpectedBeforeColon: unexpectedBeforeColon, colon: colon, value: value)
    }
  }

  /// Parse an array or dictionary literal.
  mutating func parseCollectionLiteral() -> RawExprSyntax {
    if let remainingTokens = remainingTokensIfMaximumNestingLevelReached() {
      return RawExprSyntax(
        RawArrayExprSyntax(
          remainingTokens,
          leftSquare: missingToken(.leftSquare),
          elements: RawArrayElementListSyntax(elements: .init(), arena: self.arena),
          rightSquare: missingToken(.rightSquare),
          arena: self.arena
        )
      )
    }

    let (unexpectedBeforeLSquare, lsquare) = self.expect(.leftSquare)

    if let specialLiteral = parseSpecialCollectionLiteral(
      unexpectedBeforeLSquare: unexpectedBeforeLSquare,
      lsquare: lsquare
    ) {
      return specialLiteral
    }

    var elementKind: CollectionKind? = nil
    var elements = CollectionKind.Elements()
    do {
      var collectionProgress = LoopProgressCondition()
      var keepGoing: RawTokenSyntax?
      repeat {
        elementKind = self.parseCollectionElement(elementKind)

        /// Whether expression of an array element or the value of a dictionary
        /// element is missing. If this is the case, we shouldn't recover from
        /// a missing comma since most likely the closing `]` is missing.
        var elementIsMissingExpression: Bool {
          switch elementKind! {
          case .dictionary(_, _, _, let value):
            return value.is(RawMissingExprSyntax.self)
          case .array(let rawExprSyntax):
            return rawExprSyntax.is(RawMissingExprSyntax.self)
          }
        }

        // Parse the ',' if exists.
        if let token = self.consume(if: .comma) {
          keepGoing = token
        } else if !self.at(.rightSquare, .endOfFile) && !self.atStartOfLine && !elementIsMissingExpression
          && !self.atStartOfDeclaration() && !self.atStartOfStatement(preferExpr: false)
        {
          keepGoing = missingToken(.comma)
        } else {
          keepGoing = nil
        }

        let appended = elementKind!.appendElement(
          trailingComma: keepGoing,
          to: &elements,
          allocator: self.nodeListAllocator,
          arena: self.arena
        )
        if !appended {
          break
        }
      } while keepGoing != nil && self.hasProgressed(&collectionProgress)
    }

    let (unexpectedBeforeRSquare, rsquare) = self.expect(.rightSquare)
    return elementKind!.makeCollection(
      unexpectedBeforeLSquare,
      lsquare: lsquare,
      elements: elements,
      unexpectedBeforeRSquare,
      rsquare: rsquare,
      arena: self.arena
    )
  }

  private mutating func parseSpecialCollectionLiteral(
    unexpectedBeforeLSquare: RawUnexpectedNodesSyntax?,
    lsquare: RawTokenSyntax
  ) -> RawExprSyntax? {
    // Check to see if we have an InlineArray type in expression position.
    if self.isAtStartOfInlineArrayTypeBody() {
      let type = self.parseInlineArrayType(
        unexpectedBeforeLSquare: unexpectedBeforeLSquare,
        leftSquare: lsquare
      )
      return RawExprSyntax(RawTypeExprSyntax(type: type, arena: self.arena))
    }

    if let rsquare = self.consume(if: .rightSquare) {
      return RawExprSyntax(
        RawArrayExprSyntax(
          unexpectedBeforeLSquare,
          leftSquare: lsquare,
          elements: RawArrayElementListSyntax(elements: .init(), arena: self.arena),
          rightSquare: rsquare,
          arena: self.arena
        )
      )
    }

    if let (colon, rsquare) = self.consume(if: .colon, followedBy: .rightSquare) {
      return RawExprSyntax(
        RawDictionaryExprSyntax(
          unexpectedBeforeLSquare,
          leftSquare: lsquare,
          content: .colon(colon),
          rightSquare: rsquare,
          arena: self.arena
        )
      )
    }

    return nil
  }
}

extension Parser {
  mutating func parseInitializerClause() -> RawInitializerClauseSyntax {
    let unexpectedBeforeEq: RawUnexpectedNodesSyntax?
    let eq: RawTokenSyntax
    if let comparison = self.consumeIfContextualPunctuator("==") {
      unexpectedBeforeEq = RawUnexpectedNodesSyntax(
        [comparison],
        arena: self.arena
      )
      eq = missingToken(.equal)
    } else {
      (unexpectedBeforeEq, eq) = self.expect(.equal)
    }

    let expr = self.parseExpression(flavor: .basic, pattern: .none)
    return RawInitializerClauseSyntax(
      unexpectedBeforeEq,
      equal: eq,
      value: expr,
      arena: self.arena
    )
  }
}

extension Parser {
  mutating func parseAnonymousClosureArgument() -> RawDeclReferenceExprSyntax {
    let (unexpectedBeforeBaseName, baseName) = self.expect(.dollarIdentifier)
    return RawDeclReferenceExprSyntax(
      moduleSelector: nil,
      unexpectedBeforeBaseName,
      baseName: baseName,
      argumentNames: nil,
      arena: self.arena
    )
  }
}

extension Parser {
  /// Parse a closure expression.
  /// - Parameter leftBraceDiagnostic: A diagnostic to attach to the opening
  ///   brace.
  mutating func parseClosureExpression(
    leftBraceDiagnostic: TokenDiagnostic.Kind? = nil
  ) -> RawClosureExprSyntax {
    if let remainingTokens = self.remainingTokensIfMaximumNestingLevelReached() {
      return RawClosureExprSyntax(
        remainingTokens,
        leftBrace: missingToken(.leftBrace),
        signature: nil,
        statements: RawCodeBlockItemListSyntax(elements: .init(), arena: self.arena),
        rightBrace: missingToken(.rightBrace),
        arena: self.arena
      )
    }

    // Parse the opening left brace.
    var (unexpectedBeforeLBrace, lbrace) = self.expect(.leftBrace)
    if let leftBraceDiagnostic, !lbrace.isMissing {
      lbrace = lbrace.tokenView.withTokenDiagnostic(
        tokenDiagnostic: TokenDiagnostic(leftBraceDiagnostic, byteOffset: lbrace.leadingTriviaByteLength),
        arena: self.arena
      )
    }

    // An editor placeholder stands in for the whole closure, braces included:
    // don't let it swallow the statements that follow it.
    if lbrace.isMissing && self.currentToken.isEditorPlaceholder {
      let placeholder = self.parseExpression(flavor: .basic, pattern: .none)
      let item = RawCodeBlockItemSyntax(
        item: .init(expr: placeholder),
        semicolon: nil,
        arena: self.arena
      )
      return RawClosureExprSyntax(
        unexpectedBeforeLBrace,
        leftBrace: lbrace,
        signature: nil,
        statements: RawCodeBlockItemListSyntax(elements: self.nodeListAllocator.listOfOne(item), arena: self.arena),
        rightBrace: self.missingToken(.rightBrace),
        arena: self.arena
      )
    }

    // Parse the closure-signature, if present.
    let signature = self.parseClosureSignatureIfPresent()

    // Parse the body.
    let elements = parseCodeBlockItemList()

    // Parse the closing '}'.
    let (unexpectedBeforeRBrace, rbrace) = self.expect(.rightBrace)
    return RawClosureExprSyntax(
      unexpectedBeforeLBrace,
      leftBrace: lbrace,
      signature: signature,
      statements: elements,
      unexpectedBeforeRBrace,
      rightBrace: rbrace,
      arena: self.arena
    )
  }
}

extension Parser {
  /// Parse the signature of a closure, if one is present.
  mutating func parseClosureSignatureIfPresent() -> RawClosureSignatureSyntax? {
    // If we have a leading token that may be part of the closure signature, do a
    // speculative parse to validate it and look for 'in'.
    guard self.at(.atSign, .leftParen, .leftSquare) || self.at(.wildcard, .identifier) else {
      // No closure signature.
      return nil
    }

    guard self.withLookahead({ $0.canParseClosureSignature() }) else {
      return nil
    }

    let attrs = self.parseAttributeList()

    let captures: RawClosureCaptureClauseSyntax?
    if let lsquare = self.consume(if: .leftSquare) {
      // At this point, we know we have a closure signature. Parse the capture list
      // and parameters.
      var elements = RawSyntaxNodeListBuilder<RawClosureCaptureSyntax>()
      if !self.at(.rightSquare) {
        var keepGoing: RawTokenSyntax? = nil
        var loopProgress = LoopProgressCondition()
        repeat {
          // Parse any specifiers on the capture like `weak` or `unowned`
          let specifier = self.parseClosureCaptureSpecifiers()

          // The thing being capture specified is an identifier, or as an identifier
          // followed by an initializer clause.
          let (unexpectedBeforeName, name) = self.expect(
            .identifier,
            TokenSpec(.self),
            default: .identifier
          )

          let initializer: RawInitializerClauseSyntax?
          if self.at(.equal) {
            // The name is a new declaration with
            // initializer clause.
            initializer = self.parseInitializerClause()
          } else {
            // This is the simple case - the identifier is the name and
            // the initializer clause is empty.
            initializer = nil
          }

          keepGoing = self.consume(if: .comma)
          elements.append(
            RawClosureCaptureSyntax(
              specifier: specifier,
              unexpectedBeforeName,
              name: name,
              initializer: initializer,
              trailingComma: keepGoing,
              arena: arena
            ),
            allocator: self.nodeListAllocator
          )
        } while keepGoing != nil && !self.atCaptureListTerminator() && self.hasProgressed(&loopProgress)
      }
      // We were promised a right square bracket, so we're going to get it.
      var unexpectedNodes = [RawSyntax]()
      while !self.at(.endOfFile) && !self.at(.rightSquare) && !self.at(.keyword(.in)) {
        unexpectedNodes.append(RawSyntax(self.consumeAnyToken()))
      }
      let (unexpectedBeforeRSquare, rsquare) = self.expect(.rightSquare)
      unexpectedNodes.append(contentsOf: unexpectedBeforeRSquare?.elements ?? [])

      captures = RawClosureCaptureClauseSyntax(
        leftSquare: lsquare,
        items: RawClosureCaptureListSyntax(elements: elements.build(), arena: self.arena),
        RawUnexpectedNodesSyntax(unexpectedNodes, arena: self.arena),
        rightSquare: rsquare,
        arena: self.arena
      )
    } else {
      captures = nil
    }

    var parameterClause: RawClosureSignatureSyntax.ParameterClause?
    var effectSpecifiers: RawTypeEffectSpecifiersSyntax?
    var yields: RawFunctionYieldClauseSyntax? = nil
    var returnClause: RawReturnClauseSyntax? = nil
    if !self.at(.keyword(.in)) {
      // If the next token is ':', then it looks like the code contained a non-shorthand closure parameter with a type annotation.
      // These need to be wrapped in parentheses.
      if self.at(.leftParen) || self.peek(isAt: .colon) {
        // Parse the closure arguments.
        let params = self.parseParameterClause(RawClosureParameterClauseSyntax.self) { parser in
          parser.parseClosureParameter()
        }
        parameterClause = .parameterClause(params)
      } else {
        var params = RawSyntaxNodeListBuilder<RawClosureShorthandParameterSyntax>()
        var loopProgress = LoopProgressCondition()
        do {
          // Parse identifier (',' identifier)*
          var keepGoing: RawTokenSyntax? = nil
          repeat {
            let unexpected: RawUnexpectedNodesSyntax?
            let name: RawTokenSyntax
            if let identifier = self.consume(if: .identifier) {
              unexpected = nil
              name = identifier
            } else {
              (unexpected, name) = self.expect(.wildcard)
            }
            keepGoing = consume(if: .comma)
            params.append(
              RawClosureShorthandParameterSyntax(
                unexpected,
                name: name,
                trailingComma: keepGoing,
                arena: self.arena
              ),
              allocator: self.nodeListAllocator
            )
          } while keepGoing != nil && self.hasProgressed(&loopProgress)
        }

        parameterClause = .simpleInput(
          RawClosureShorthandParameterListSyntax(elements: params.build(), arena: self.arena)
        )
      }

      (effectSpecifiers, yields) = self.parseTypeEffectSpecifiers()

      if self.at(.arrow) {
        returnClause = self.parseFunctionReturnClause(
          effectSpecifiers: &effectSpecifiers,
          isDeclarationContext: false
        )
      }
    }

    // Parse the 'in'.
    let (unexpectedBeforeInKeyword, inKeyword) = self.expect(.keyword(.in))
    return RawClosureSignatureSyntax(
      attributes: attrs,
      capture: captures,
      parameterClause: parameterClause,
      effectSpecifiers: effectSpecifiers,
      yieldClause: yields,
      returnClause: returnClause,
      unexpectedBeforeInKeyword,
      inKeyword: inKeyword,
      arena: self.arena
    )
  }

  mutating func atCaptureListTerminator() -> Bool {
    return self.at(.rightSquare)
  }

  mutating func parseClosureCaptureSpecifiers() -> RawClosureCaptureSpecifierSyntax? {
    // Check for the strength specifier: "weak", "unowned", or
    // "unowned(safe/unsafe)".
    if let weakContextualKeyword = self.consume(if: .keyword(.weak)) {
      return RawClosureCaptureSpecifierSyntax(
        specifier: weakContextualKeyword,
        leftParen: nil,
        detail: nil,
        rightParen: nil,
        arena: self.arena
      )
    } else if let unownedContextualKeyword = self.consume(if: .keyword(.unowned)) {
      if let lparen = self.consume(if: .leftParen) {
        let (unexpectedBeforeDetail, detail) = self.expect(.keyword(.safe), .keyword(.unsafe), default: .keyword(.safe))
        let (unexpectedBeforeRParen, rparen) = self.expect(.rightParen)
        return RawClosureCaptureSpecifierSyntax(
          specifier: unownedContextualKeyword,
          leftParen: lparen,
          unexpectedBeforeDetail,
          detail: detail,
          unexpectedBeforeRParen,
          rightParen: rparen,
          arena: self.arena
        )
      } else {
        return RawClosureCaptureSpecifierSyntax(
          specifier: unownedContextualKeyword,
          leftParen: nil,
          detail: nil,
          rightParen: nil,
          arena: self.arena
        )
      }
    } else if self.languageFeatures.contains(.onceFunctions),
      self.at(.keyword(.sending)),
      self.peek(isAt: .identifier, .keyword(.`self`))
    {
      // "sending" is only a capture specifier if it's followed by an
      // identifier or `self`; otherwise it's the name of the captured value itself.
      let sendingContextualKeyword = self.eat(.keyword(.sending))
      return RawClosureCaptureSpecifierSyntax(
        specifier: sendingContextualKeyword,
        leftParen: nil,
        detail: nil,
        rightParen: nil,
        arena: self.arena
      )
    } else {
      return nil
    }
  }
}

extension TokenConsumer {
  mutating func atBinaryOperatorArgument() -> Bool {
    var lookahead = self.lookahead()
    _ = lookahead.consumeModuleSelectorTokensIfPresent()
    return lookahead.at(.binaryOperator) && lookahead.peek(isAt: .comma, .rightParen, .rightSquare)
  }
}

extension Parser {
  /// Parse the elements of an argument list.
  ///
  /// This is currently the same as parsing a tuple expression. In the future,
  /// this will be a dedicated argument list type.
  mutating func parseArgumentListElements(
    pattern: PatternContext,
    flavor: ExprFlavor = .basic,
    allowTrailingComma: Bool
  ) -> RawSyntaxNodeList<RawLabeledExprSyntax> {
    if let remainingTokens = remainingTokensIfMaximumNestingLevelReached() {
      return self.nodeListAllocator.listOfOne(
        RawLabeledExprSyntax(
          remainingTokens,
          label: nil,
          colon: nil,
          expression: RawMissingExprSyntax(arena: self.arena),
          trailingComma: nil,
          arena: self.arena
        )
      )
    }

    var result = RawSyntaxNodeListBuilder<RawLabeledExprSyntax>()

    guard !self.at(.rightParen) else {
      return result.build()
    }

    var keepGoing: RawTokenSyntax? = nil
    var loopProgress = LoopProgressCondition()
    repeat {
      let unexpectedBeforeLabel: RawUnexpectedNodesSyntax?
      let label: RawTokenSyntax?
      let colon: RawTokenSyntax?
      if self.atArgumentLabel(allowDollarIdentifier: true) && self.peek(isAt: .colon) {
        (unexpectedBeforeLabel, label) = parseArgumentLabel()
        colon = consumeAnyToken()
      } else if let _colon = self.consume(if: .colon) {
        unexpectedBeforeLabel = nil
        label = RawTokenSyntax(missing: .identifier, arena: self.arena)
        colon = _colon
      } else {
        unexpectedBeforeLabel = nil
        label = nil
        colon = nil
      }

      // See if we have an operator decl ref '(<op>)'. The operator token in
      // this case lexes as a binary operator because it neither leads nor
      // follows a proper subexpression.
      let expr: RawExprSyntax
      if self.atBinaryOperatorArgument() {
        expr = RawExprSyntax(self.parseDeclReferenceExpr(.operators))
      } else {
        expr = self.parseExpression(flavor: flavor, pattern: pattern)
      }
      keepGoing = self.consume(if: .comma)
      result.append(
        RawLabeledExprSyntax(
          unexpectedBeforeLabel,
          label: label,
          colon: colon,
          expression: expr,
          trailingComma: keepGoing,
          arena: self.arena
        ),
        allocator: self.nodeListAllocator
      )
    } while keepGoing != nil && !atArgumentListTerminator(allowTrailingComma) && self.hasProgressed(&loopProgress)
    return result.build()
  }

  mutating func atArgumentListTerminator(_ allowTrailingComma: Bool) -> Bool {
    return allowTrailingComma && (self.at(.rightParen) || self.at(.rightSquare))
  }
}

extension Parser {
  /// Parse the trailing closure(s) following a call expression.
  mutating func parseTrailingClosures(
    flavor: ExprFlavor
  ) -> (RawClosureExprSyntax, RawMultipleTrailingClosureElementListSyntax) {
    // Warn about a trailing closure that is separated from its callee by more
    // than one line: the braces are more likely meant to start a block.
    var lineBreaks = 0
    let trivia = self.currentToken.leadingTriviaText
    for (index, byte) in trivia.enumerated() {
      if byte == UInt8(ascii: "\n")
        || (byte == UInt8(ascii: "\r") && (index + 1 == trivia.count || trivia[index + 1] != UInt8(ascii: "\n")))
      {
        lineBreaks += 1
      }
    }

    // Parse the closure.
    let closure = self.parseClosureExpression(
      leftBraceDiagnostic: lineBreaks > 1 ? .trailingClosureAfterNewlines : nil
    )

    // Parse labeled trailing closures.
    var elements = RawSyntaxNodeListBuilder<RawMultipleTrailingClosureElementSyntax>()
    var loopProgress = LoopProgressCondition()
    while self.withLookahead({ $0.atStartOfLabelledTrailingClosure() }) && self.hasProgressed(&loopProgress) {
      let (unexpectedBeforeLabel, label) = self.parseArgumentLabel()
      let (unexpectedBeforeColon, colon) = self.expect(.colon)
      let closure = self.parseClosureExpression()
      elements.append(
        RawMultipleTrailingClosureElementSyntax(
          unexpectedBeforeLabel,
          label: label,
          unexpectedBeforeColon,
          colon: colon,
          closure: closure,
          arena: self.arena
        ),
        allocator: self.nodeListAllocator
      )
    }

    let trailing =
      elements.isEmpty
      ? self.emptyCollection(RawMultipleTrailingClosureElementListSyntax.self)
      : RawMultipleTrailingClosureElementListSyntax(elements: elements.build(), arena: self.arena)
    return (closure, trailing)
  }
}

extension Parser.Lookahead {
  mutating func atStartOfLabelledTrailingClosure() -> Bool {
    // Fast path: the next two tokens must be a label and a colon.
    // But 'default:' is ambiguous with switch cases and we disallow it
    // (unless escaped) even outside of switches.
    if !self.atArgumentLabel()
      || self.at(.keyword(.default))
      || self.peek().rawTokenKind != .colon
    {
      return false
    }

    // Do some tentative parsing to distinguish `label: { ... }` and
    // `label: switch x { ... }`.
    var lookahead = self.lookahead()
    lookahead.consumeAnyToken()
    if lookahead.peek().rawTokenKind == .leftBrace {
      return true
    }
    if lookahead.peek().isEditorPlaceholder {
      // Editor placeholder can represent entire closures
      return true
    }

    return false
  }

  /// Recover invalid uses of trailing closures in a situation
  /// where the parser requires an expr-basic (which does not allow them).  We
  /// handle this by doing some lookahead in common situations. And later, Sema
  /// will emit a diagnostic with a fixit to add wrapping parens.
  mutating func atValidTrailingClosure(flavor: Parser.ExprFlavor) -> Bool {
    precondition(self.at(.leftBrace), "Couldn't be a trailing closure")

    // If this is the start of a get/set accessor, then it isn't a trailing
    // closure.
    guard !self.withLookahead({ $0.atStartOfGetSetAccessor() }) else {
      return false
    }

    // If this is the start of a switch body, this isn't a trailing closure.
    if TokenSpec(.case) ~= self.peek() {
      return false
    }

    // If this is a normal expression (not an expr-basic) then trailing closures
    // are allowed, so this is obviously one.
    // TODO: We could handle try to disambiguate cases like:
    //   let x = foo
    //   {...}()
    // by looking ahead for the ()'s, but this has been replaced by do{}, so this
    // probably isn't worthwhile.
    guard case .stmtCondition = flavor else {
      return true
    }

    // If this is an expr-basic, then a trailing closure is not allowed.  However,
    // it is very common for someone to write something like:
    //
    //    for _ in numbers.filter {$0 > 4} {
    //
    // and we want to recover from this very well.   We need to perform arbitrary
    // look-ahead to disambiguate this case, so we only do this in the case where
    // the token after the { is on the same line as the {.
    guard !self.peek().isAtStartOfLine else {
      return false
    }

    // Determine if the {} goes with the expression by eating it, and looking
    // to see if it is immediately followed by a token which indicates we should
    // consider it part of the preceding expression
    var lookahead = self.lookahead()
    lookahead.eat(.leftBrace)
    var loopProgress = LoopProgressCondition()
    while !lookahead.at(.endOfFile, .rightBrace)
      && !lookahead.at(.poundEndif, .poundElse, .poundElseif)
      && lookahead.hasProgressed(&loopProgress)
    {
      lookahead.skipSingle()
    }

    guard lookahead.consume(if: .rightBrace) != nil else {
      return false
    }

    switch lookahead.currentToken {
    case TokenSpec(.leftBrace),
      TokenSpec(.where),
      TokenSpec(.comma):
      return true
    case TokenSpec(.leftSquare),
      TokenSpec(.leftParen),
      TokenSpec(.period),
      TokenSpec(.is),
      TokenSpec(.as),
      TokenSpec(.postfixQuestionMark),
      TokenSpec(.infixQuestionMark),
      TokenSpec(.exclamationMark),
      TokenSpec(.colon),
      TokenSpec(.equal),
      TokenSpec(.postfixOperator),
      TokenSpec(.binaryOperator):
      return !lookahead.atStartOfLine
    default:
      return false
    }
  }
}

// MARK: Do-Catch Expressions

extension Parser {
  /// Parse a do expression.
  mutating func parseDoExpression(doHandle: RecoveryConsumptionHandle) -> RawDoExprSyntax {
    precondition(languageFeatures.contains(.doExpressions))
    let (unexpectedBeforeDoKeyword, doKeyword) = self.eat(doHandle)
    let body = self.parseCodeBlock(introducer: doKeyword)

    // If the next token is 'catch', this is a 'do'/'catch'.
    var elements = RawSyntaxNodeListBuilder<RawCatchClauseSyntax>()
    var loopProgress = LoopProgressCondition()
    while self.at(.keyword(.catch)) && self.hasProgressed(&loopProgress) {
      // Parse 'catch' clauses
      elements.append(self.parseCatchClause(), allocator: self.nodeListAllocator)
    }

    return RawDoExprSyntax(
      unexpectedBeforeDoKeyword,
      doKeyword: doKeyword,
      body: body,
      catchClauses: RawCatchClauseListSyntax(elements: elements.build(), arena: self.arena),
      arena: self.arena
    )
  }
}

// MARK: Conditional Expressions

extension Parser {
  /// Parse an if statement/expression.
  mutating func parseIfExpression(ifHandle: RecoveryConsumptionHandle) -> RawIfExprSyntax {
    let (unexpectedBeforeIfKeyword, ifKeyword) = self.eat(ifHandle)

    let conditions: RawConditionElementListSyntax

    if self.at(.leftBrace) {
      conditions = RawConditionElementListSyntax(
        elements: self.nodeListAllocator.listOfOne(
          RawConditionElementSyntax(
            condition: .init(expression: RawMissingExprSyntax(arena: self.arena)),
            trailingComma: nil,
            arena: self.arena
          )
        ),
        arena: self.arena
      )
    } else {
      conditions = self.parseConditionList(isGuardStatement: false)
    }

    let body = self.parseCodeBlock(introducer: ifKeyword)

    // The else branch, if any, is outside of the scope of the condition.
    let elseKeyword = self.consume(if: .keyword(.else))
    let elseBody: RawIfExprSyntax.ElseBody?
    if elseKeyword != nil {
      if self.at(.keyword(.if)) {
        elseBody = .ifExpr(
          self.parseIfExpression(ifHandle: .constant(.keyword(.if)))
        )
      } else {
        elseBody = .codeBlock(self.parseCodeBlock(introducer: ifKeyword))
      }
    } else {
      elseBody = nil
    }

    return RawIfExprSyntax(
      unexpectedBeforeIfKeyword,
      ifKeyword: ifKeyword,
      conditions: conditions,
      body: body,
      elseKeyword: elseKeyword,
      elseBody: elseBody,
      arena: self.arena
    )
  }
}

// MARK: Switch Statements/Expressions

extension Parser {
  /// Parse a switch statement/expression.
  mutating func parseSwitchExpression(
    switchHandle: RecoveryConsumptionHandle
  ) -> RawSwitchExprSyntax {
    let (unexpectedBeforeSwitchKeyword, switchKeyword) = self.eat(switchHandle)

    // If there is no expression, like `switch { default: return false }` then left brace would parsed as
    // a ``RawClosureExprSyntax`` in the condition, which is most likely not what the user meant.
    // Create a missing condition instead and use the `{` for the start of the body.
    let subject: RawExprSyntax
    if self.at(.leftBrace) {
      subject = RawExprSyntax(RawMissingExprSyntax(arena: self.arena))
    } else {
      subject = self.parseExpression(flavor: .stmtCondition, pattern: .none)
    }

    let (unexpectedBeforeLBrace, lbrace) = self.expect(.leftBrace)

    let cases = self.parseSwitchCases(allowStandaloneStmtRecovery: !lbrace.isMissing)

    let (unexpectedBeforeRBrace, rbrace) = self.expectRightBrace(leftBrace: lbrace, introducer: switchKeyword)
    return RawSwitchExprSyntax(
      unexpectedBeforeSwitchKeyword,
      switchKeyword: switchKeyword,
      subject: subject,
      unexpectedBeforeLBrace,
      leftBrace: lbrace,
      cases: cases,
      unexpectedBeforeRBrace,
      rightBrace: rbrace,
      arena: self.arena
    )
  }

  /// Parse a list of switch case clauses.
  ///
  /// If `allowStandaloneStmtRecovery` is `true` and we discover a statement that
  /// isn't covered by a case, we assume that the developer forgot to wrote the
  /// `case` and synthesize it. If `allowStandaloneStmtOrDeclRecovery` is `false`,
  /// this recovery is disabled.
  mutating func parseSwitchCases(allowStandaloneStmtRecovery: Bool) -> RawSwitchCaseListSyntax {
    var elements = RawSyntaxNodeListBuilder<RawSwitchCaseListSyntax.Element>(initialCapacity: 8)
    var elementsProgress = LoopProgressCondition()
    while !self.at(.endOfFile, .rightBrace), !self.atEndOfIfConfigClauseBody(), self.hasProgressed(&elementsProgress) {
      if self.withLookahead({ $0.atStartOfSwitchCase() }) {
        elements.append(.switchCase(self.parseSwitchCase()), allocator: self.nodeListAllocator)
      } else if self.at(.pound), self.peek().tokenText == "warning" || self.peek().tokenText == "error" {
        // Check for '#warning'/'#error' before '#if' recovery, otherwise a
        // later '#if' in the source would cause the directive to be consumed as
        // unexpected code before that '#if'.
        elements.append(
          .macroExpansionDecl(
            self.parseMacroExpansionDeclaration(
              DeclAttributes(
                attributes: self.emptyCollection(RawAttributeListSyntax.self),
                modifiers: self.emptyCollection(RawDeclModifierListSyntax.self)
              ),
              .constant(.pound)
            )
          ),
          allocator: self.nodeListAllocator
        )
      } else if self.canRecoverTo(.poundIf) != nil && !self.withLookahead({ $0.endsSwitchCaseBodyBeforePoundIf() }) {
        // '#if' in 'case' position can enclose zero or more 'case' or 'default'
        // clauses. Recover to one further on only if no case is skipped.
        elements.append(
          .ifConfigDecl(
            self.parsePoundIfDirective({ parser in
              .switchCases(parser.parseSwitchCases(allowStandaloneStmtRecovery: allowStandaloneStmtRecovery))
            })
          ),
          allocator: self.nodeListAllocator
        )
      } else if allowStandaloneStmtRecovery {
        // Synthesize a label for the statement or declaration that isn't covered by a case right now.
        let statements = parseSwitchCaseBody()
        if statements.isEmpty {
          break
        }
        elements.append(
          .switchCase(
            RawSwitchCaseSyntax(
              attribute: nil,
              label: .case(
                RawSwitchCaseLabelSyntax(
                  caseKeyword: missingToken(.case),
                  caseItems: RawSwitchCaseItemListSyntax(
                    elements: self.nodeListAllocator.listOfOne(
                      RawSwitchCaseItemSyntax(
                        pattern: RawIdentifierPatternSyntax(
                          identifier: missingToken(.identifier),
                          arena: self.arena
                        ),
                        whereClause: nil,
                        trailingComma: nil,
                        arena: self.arena
                      )
                    ),
                    arena: self.arena
                  ),
                  colon: missingToken(.colon),
                  arena: self.arena
                )
              ),
              statements: statements,
              arena: self.arena
            )
          ),
          allocator: self.nodeListAllocator
        )
      } else {
        break
      }
    }
    return RawSwitchCaseListSyntax(elements: elements.build(), arena: self.arena)
  }

  mutating func parseSwitchCaseBody() -> RawCodeBlockItemListSyntax {
    parseCodeBlockItemList {
      $0.atEndOfIfConfigClauseBody() || $0.withLookahead { $0.atEndOfSwitchCaseBody() }
    }
  }

  /// Parse a single switch case clause.
  mutating func parseSwitchCase() -> RawSwitchCaseSyntax {
    var unknownAttr: RawAttributeSyntax?
    if let at = self.consume(if: .atSign) {
      let (unexpectedBeforeIdent, ident) = self.expectIdentifier()

      unknownAttr = RawAttributeSyntax(
        atSign: at,
        attributeName: RawIdentifierTypeSyntax(
          moduleSelector: nil,
          unexpectedBeforeIdent,
          name: ident,
          genericArgumentClause: nil,
          arena: self.arena
        ),
        leftParen: nil,
        arguments: nil,
        rightParen: nil,
        arena: self.arena
      )
    } else {
      unknownAttr = nil
    }

    let label: RawSwitchCaseSyntax.Label
    switch self.canRecoverTo(anyIn: SwitchCaseStart.self) {
    case (.case, let handle)?:
      label = .case(self.parseSwitchCaseLabel(handle))
    case (.default, let handle)?:
      label = .default(self.parseSwitchDefaultLabel(handle))
    case nil:
      label = .case(
        RawSwitchCaseLabelSyntax(
          caseKeyword: missingToken(.keyword(.case)),
          caseItems: RawSwitchCaseItemListSyntax(
            elements: self.nodeListAllocator.listOfOne(
              RawSwitchCaseItemSyntax(
                pattern: RawIdentifierPatternSyntax(identifier: missingToken(.identifier), arena: self.arena),
                whereClause: nil,
                trailingComma: nil,
                arena: self.arena
              )
            ),
            arena: self.arena
          ),
          colon: missingToken(.colon),
          arena: self.arena
        )
      )
    }

    // Parse the body.
    let statements = parseSwitchCaseBody()

    return RawSwitchCaseSyntax(
      attribute: unknownAttr,
      label: label,
      statements: statements,
      arena: self.arena
    )
  }

  /// Parse a switch case with a 'case' label.
  mutating func parseSwitchCaseLabel(
    _ handle: RecoveryConsumptionHandle
  ) -> RawSwitchCaseLabelSyntax {
    let (unexpectedBeforeCaseKeyword, caseKeyword) = self.eat(handle)
    var caseItems = RawSyntaxNodeListBuilder<RawSwitchCaseItemSyntax>()
    do {
      var keepGoing: RawTokenSyntax? = nil
      var loopProgress = LoopProgressCondition()
      var unexpectedPrePatternCase: RawUnexpectedNodesSyntax? = nil
      repeat {
        let (pattern, whereClause) = self.parseGuardedCasePattern()
        keepGoing = self.consume(if: .comma)
        caseItems.append(
          RawSwitchCaseItemSyntax(
            unexpectedPrePatternCase,
            pattern: pattern,
            whereClause: whereClause,
            trailingComma: keepGoing,
            arena: self.arena
          ),
          allocator: self.nodeListAllocator
        )

        if keepGoing != nil, let caseToken = self.consume(if: .keyword(.case)) {
          unexpectedPrePatternCase = RawUnexpectedNodesSyntax(
            [caseToken],
            arena: self.arena
          )
        } else {
          unexpectedPrePatternCase = nil
        }
      } while keepGoing != nil && !self.atSwitchCaseListTerminator() && self.hasProgressed(&loopProgress)
    }
    let (unexpectedBeforeColon, colon) = self.expect(.colon)
    return RawSwitchCaseLabelSyntax(
      unexpectedBeforeCaseKeyword,
      caseKeyword: caseKeyword,
      caseItems: RawSwitchCaseItemListSyntax(elements: caseItems.build(), arena: self.arena),
      unexpectedBeforeColon,
      colon: colon,
      arena: self.arena
    )
  }

  mutating func atSwitchCaseListTerminator() -> Bool {
    return self.languageFeatures.contains(.trailingComma) && self.at(.colon)
  }

  /// Parse a switch case with a 'default' label.
  mutating func parseSwitchDefaultLabel(
    _ handle: RecoveryConsumptionHandle
  ) -> RawSwitchDefaultLabelSyntax {
    let (unexpectedBeforeDefaultKeyword, defaultKeyword) = self.eat(handle)
    let (unexpectedBeforeColon, colon) = self.expect(.colon)
    return RawSwitchDefaultLabelSyntax(
      unexpectedBeforeDefaultKeyword,
      defaultKeyword: defaultKeyword,
      unexpectedBeforeColon,
      colon: colon,
      arena: self.arena
    )
  }

  /// Parse a pattern-matching clause for a case statement,
  /// including the guard expression.
  mutating func parseGuardedCasePattern() -> (RawPatternSyntax, RawWhereClauseSyntax?) {
    let pattern = self.parseMatchingPattern(context: .matching)

    // Parse the optional 'where' guard, with this particular pattern's bound
    // vars in scope.
    let whereClause: RawWhereClauseSyntax?
    if let whereKeyword = self.consume(if: .keyword(.where)) {
      let condition = self.parseExpression(flavor: .basic, pattern: .none)
      whereClause = RawWhereClauseSyntax(
        whereKeyword: whereKeyword,
        condition: condition,
        arena: self.arena
      )
    } else {
      whereClause = nil
    }
    return (pattern, whereClause)
  }
}

// MARK: Lookahead

extension Parser.Lookahead {
  // Consume 'async', 'throws', and 'rethrows', but in any order.
  mutating func consumeEffectsSpecifiers() {
    var loopProgress = LoopProgressCondition()
    while let (spec, handle) = self.at(anyIn: EffectSpecifier.self),
      self.hasProgressed(&loopProgress)
    {
      self.eat(handle)

      if spec.isThrowsSpecifier, self.consume(if: .leftParen) != nil {
        _ = self.canParseSimpleOrCompositionType()
        self.consume(if: .rightParen)
      }
    }
  }

  // Consume 'yields'
  mutating func consumeYields() {
    if self.consume(if: .keyword(.yields)) != nil, self.consume(if: .leftParen) != nil {
      _ = self.canParseTypeAttributeList()
      _ = self.canParseSimpleOrCompositionType()
      self.consume(if: .rightParen)
    }
  }

  mutating func canParseClosureSignature() -> Bool {
    // Consume attributes.
    var lookahead = self.lookahead()
    var sawTopLevelArrowInLookahead = false
    var attributesProgress = LoopProgressCondition()
    while lookahead.consume(if: .atSign) != nil, lookahead.hasProgressed(&attributesProgress) {
      guard lookahead.at(.identifier) else {
        break
      }
      _ = lookahead.canParseCustomAttribute()
    }

    // Skip by a closure capture list if present.
    if lookahead.consume(if: .leftSquare) != nil {
      lookahead.skipUntil(.rightSquare, .rightSquare)
      if lookahead.consume(if: .rightSquare) == nil {
        return false
      }
    }

    // Parse pattern-tuple func-signature-result? 'in'.
    if lookahead.at(.leftParen) {  // Consume the '('.
      // While we don't have '->' or ')', eat balanced tokens.
      var skipProgress = LoopProgressCondition()
      while !lookahead.at(.endOfFile, .rightBrace, .keyword(.in)) && !lookahead.at(.arrow)
        && lookahead.hasProgressed(&skipProgress)
      {
        lookahead.skipSingle()
      }
    } else if lookahead.at(.identifier) || lookahead.at(.wildcard) {
      // Parse identifier (',' identifier)*
      lookahead.consumeAnyToken()

      /// If the next token is a colon, interpret is as a type annotation and consume a type after it.
      /// While type annotations aren’t allowed in shorthand closure parameters, we consume them to improve recovery.
      func consumeOptionalTypeAnnotation() -> Bool {
        if lookahead.consume(if: .colon) != nil {
          return lookahead.canParseType()
        } else {
          return true
        }
      }

      var parametersProgress = LoopProgressCondition()
      while consumeOptionalTypeAnnotation() && lookahead.consume(if: .comma) != nil
        && lookahead.hasProgressed(&parametersProgress)
      {
        if lookahead.at(.identifier) || lookahead.at(.wildcard) {
          lookahead.consumeAnyToken()
          continue
        }

        return false
      }
    }

    // Consume the ')', if it's there.
    lookahead.consume(if: .rightParen)

    lookahead.consumeEffectsSpecifiers()

    // Parse the func-signature-result, if present.
    if lookahead.consume(if: .arrow) != nil {
      guard lookahead.canParseType() else {
        return false
      }

      sawTopLevelArrowInLookahead = true

      lookahead.consumeEffectsSpecifiers()
    }

    // Parse the 'in' at the end.
    if lookahead.at(.keyword(.in)) {
      // Okay, we have a closure signature.
      return true
    }

    // Even if 'in' is missing, the presence of a top-level '->' makes this look like a
    // closure signature. There's no other valid syntax that could legally
    // contain '->' at this position.
    return sawTopLevelArrowInLookahead
  }
}

extension Parser.Lookahead {
  // Helper function to see if we can parse member reference like suffixes
  // inside '#if'.
  fileprivate mutating func atStartOfPostfixExprSuffix() -> Bool {
    guard self.at(.period) else {
      return false
    }

    if self.at(.integerLiteral) {
      return true
    }

    return self.peek().isLexerClassifiedKeyword || TokenSpec(.identifier) ~= self.peek()
  }

  fileprivate func isInBindingPatternPosition() -> Bool {
    // Cannot form a binding pattern if a generic argument list follows, this
    // is something like 'case let E<Int>.foo(x)'.
    if self.peek().isContextualPunctuator("<") {
      var lookahead = self.lookahead()
      lookahead.consumeAnyToken()
      return !lookahead.canParseAsGenericArgumentList()
    }
    switch self.peek().rawTokenKind {
    // A '.' indicates a member access, '(' and '[' indicate a function call or
    // subscript. We can't form a binding pattern as the base of these.
    case .period, .leftParen, .leftSquare:
      return false
    default:
      return true
    }
  }
}

extension SyntaxKind {
  /// Whether or not this is a literal syntax that doesn't support being followed
  /// by a trailing closure. Array and dictionary literals support trailing closures
  /// since this can mean `[Element].init { }` or `[Key: Value].init { }`.
  fileprivate var isLiteralWithoutTrailingClosureSupport: Bool {
    switch self {
    case .booleanLiteralExpr, .floatLiteralExpr, .integerLiteralExpr, .nilLiteralExpr,
      .regexLiteralExpr, .stringLiteralExpr:
      return true
    default:
      return false
    }
  }
}

private extension Parser.ExprFlavor {
  /// The expression flavor used for the argument of a call that occurs
  /// within a particularly-flavored expression.
  var callArgumentFlavor: Parser.ExprFlavor {
    switch self {
    case .basic, .poundIfDirective, .stmtCondition: return .basic
    case .attributeArguments: return .attributeArguments
    }
  }
}
