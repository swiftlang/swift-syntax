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

@_spi(ExperimentalLanguageFeatures) @_spi(RawSyntax) internal import SwiftSyntax

extension Parser {
  private mutating func parseAttributeListElement() -> RawAttributeListSyntax.Element {
    if self.at(.poundIf) {
      // 'consumeIfConfigOfAttributes()' check in 'parseAttributeList()' already guarantees
      // that this '#if' only contains attribute list elements. We don't check
      // `consumeIfConfigOfAttributes()` here again because it's not only redundant, but it
      // does *not* work for cases like:
      //
      //    #if COND1
      //       @attr
      //       #if COND2
      //       #endif
      //    #endif
      //    func fn() {}
      //
      // In such cases, the second `#if` is not `consumeIfConfigOfAttributes()`.
      return .ifConfigDecl(
        self.parsePoundIfDirective({ .attributes($0.parseAttributeList()) })
      )
    } else {
      return .attribute(self.parseAttribute())
    }
  }

  mutating func parseAttributeList() -> RawAttributeListSyntax {
    var elements = RawSyntaxNodeListBuilder<RawAttributeListSyntax.Element>()

    func shouldContinue() -> Bool {
      if self.at(.atSign) {
        return true
      }
      if self.at(.poundIf) && self.withLookahead({ $0.consumeIfConfigOfAttributes() }) {
        return true
      }
      return false
    }

    var loopProgress = LoopProgressCondition()
    while self.hasProgressed(&loopProgress) && shouldContinue() {
      let attribute = self.parseAttributeListElement()
      elements.append(attribute, allocator: self.nodeListAllocator)
    }
    if elements.isEmpty {
      return self.emptyCollection(RawAttributeListSyntax.self)
    } else {
      return RawAttributeListSyntax(elements: elements.build(), arena: self.arena)
    }
  }
}

extension Parser {
  /// Compiler-known attributes that take arguments.
  enum DeclarationAttributeWithSpecialSyntax: TokenSpecSet {
    case _backDeploy
    case _documentation
    case _dynamicReplacement
    case _effects
    case _implements
    case _originallyDefinedIn
    case section
    case specialized
    case _specialize
    case _spi_available
    case `rethrows`
    case abi
    case attached
    case available
    case backDeployed
    case derivative
    case differentiable
    case freestanding
    case objc
    case Sendable
    case transpose
    case `yield_once`

    init?(lexeme: Lexer.Lexeme, languageFeatures: Parser.LanguageFeatures) {
      let keyword = lexeme.keyword
      switch keyword {
      case ._backDeploy: self = ._backDeploy
      case ._documentation: self = ._documentation
      case ._dynamicReplacement: self = ._dynamicReplacement
      case ._effects: self = ._effects
      case ._implements: self = ._implements
      case ._originallyDefinedIn: self = ._originallyDefinedIn
      case .section: self = .section
      case .specialized: self = .specialized
      case ._specialize: self = ._specialize
      case ._spi_available: self = ._spi_available
      case .`rethrows`: self = .rethrows
      case .abi: self = .abi
      case .attached: self = .attached
      case .available: self = .available
      case .backDeployed: self = .backDeployed
      case .derivative: self = .derivative
      case .differentiable: self = .differentiable
      case .freestanding: self = .freestanding
      case .objc: self = .objc
      case .Sendable: self = .Sendable
      case .transpose: self = .transpose
      case .`yield_once` where languageFeatures.contains(.coroutineFunctions): self = .yield_once
      default:
        return nil
      }
    }

    var spec: TokenSpec {
      switch self {
      case ._backDeploy: return .keyword(._backDeploy)
      case ._documentation: return .keyword(._documentation)
      case ._dynamicReplacement: return .keyword(._dynamicReplacement)
      case ._effects: return .keyword(._effects)
      case ._implements: return .keyword(._implements)
      case ._originallyDefinedIn: return .keyword(._originallyDefinedIn)
      case .section: return .keyword(.section)
      case .specialized: return .keyword(.specialized)
      case ._specialize: return .keyword(._specialize)
      case ._spi_available: return .keyword(._spi_available)
      case .`rethrows`: return .keyword(.rethrows)
      case .abi: return .keyword(.abi)
      case .attached: return .keyword(.attached)
      case .available: return .keyword(.available)
      case .backDeployed: return .keyword(.backDeployed)
      case .derivative: return .keyword(.derivative)
      case .differentiable: return .keyword(.differentiable)
      case .freestanding: return .keyword(.freestanding)
      case .objc: return .keyword(.objc)
      case .Sendable: return .keyword(.Sendable)
      case .transpose: return .keyword(.transpose)
      case .`yield_once`: return .keyword(.yield_once)
      }
    }
  }
}

extension Parser {
  mutating func parseAttributeWithoutArguments() -> RawAttributeListSyntax.Element {
    var (unexpectedBeforeAtSign, atSign) = self.expect(.atSign)
    if atSign.trailingTriviaByteLength > 0 || self.currentToken.leadingTriviaByteLength > 0 {
      let diagnostic = TokenDiagnostic(
        self.swiftVersion < .v6 ? .extraneousTrailingWhitespaceWarning : .extraneousTrailingWhitespaceError,
        byteOffset: atSign.leadingTriviaByteLength + atSign.tokenText.count
      )
      atSign = atSign.tokenView.withTokenDiagnostic(tokenDiagnostic: diagnostic, arena: self.arena)
    }
    let attributeName = self.parseType()
    return .attribute(
      RawAttributeSyntax(
        unexpectedBeforeAtSign,
        atSign: atSign,
        attributeName: attributeName,
        leftParen: nil,
        arguments: nil,
        rightParen: nil,
        arena: self.arena
      )
    )
  }

  enum AttributeArgumentMode {
    case required
    case customAttribute
    case optional
    case noArgument
    /// Parse arguments only if the given lookahead check, evaluated at the '(', succeeds.
    case conditional((inout Lookahead) -> Bool)
  }

  /// Parse the argument of an attribute, if it has one.
  ///
  /// - Parameters:
  ///   - argumentMode: Indicates whether the attribute must, may, or may not have an argument.
  ///   - parseArguments: Called to parse the argument list. If there is an opening parenthesis, it will have already been consumed.
  ///   - parseMissingArguments: If provided, called instead of `parseArgument` when an argument list was required but no opening parenthesis was present.
  mutating func parseAttribute(
    argumentMode: AttributeArgumentMode,
    parseArguments: (inout Parser) -> (
      unexpectedBefore: RawUnexpectedNodesSyntax?, arguments: RawAttributeSyntax.Arguments
    ),
    parseMissingArguments: (
      (inout Parser) -> (unexpectedBefore: RawUnexpectedNodesSyntax?, arguments: RawAttributeSyntax.Arguments)
    )? = nil
  ) -> RawAttributeSyntax {
    var (unexpectedBeforeAtSign, atSign) = self.expect(.atSign)
    if atSign.trailingTriviaByteLength > 0 || self.currentToken.leadingTriviaByteLength > 0 {
      let diagnostic = TokenDiagnostic(
        self.swiftVersion < .v6 ? .extraneousTrailingWhitespaceWarning : .extraneousTrailingWhitespaceError,
        byteOffset: atSign.leadingTriviaByteLength + atSign.tokenText.count
      )
      atSign = atSign.tokenView.withTokenDiagnostic(tokenDiagnostic: diagnostic, arena: self.arena)
    }
    let attributeName = self.parseAttributeName()
    let attributeNameHasTrailingSpace = attributeName.raw.trailingTriviaByteLength > 0

    let shouldParseArgument: Bool
    switch argumentMode {
    case .required:
      shouldParseArgument = true
    case .customAttribute:
      shouldParseArgument = self.withLookahead {
        $0.atAttributeOrSpecifierArgument(lastTokenHadSpace: attributeNameHasTrailingSpace, forCustomAttribute: true)
      }
    case .optional:
      shouldParseArgument = self.withLookahead {
        $0.atAttributeOrSpecifierArgument(lastTokenHadSpace: attributeNameHasTrailingSpace, forCustomAttribute: false)
      }
    case .noArgument:
      shouldParseArgument = false
    case .conditional(let atArguments):
      shouldParseArgument = self.withLookahead(atArguments)
    }
    if shouldParseArgument {
      var (unexpectedBeforeLeftParen, leftParen) = self.expect(TokenSpec(.leftParen, allowAtStartOfLine: false))

      // Diagnose spaces between the name and the '('.
      if unexpectedBeforeLeftParen == nil && (attributeNameHasTrailingSpace || leftParen.leadingTriviaByteLength > 0) {
        let diagnostic = TokenDiagnostic(
          self.swiftVersion < .v6 ? .extraneousLeadingWhitespaceWarning : .extraneousLeadingWhitespaceError,
          byteOffset: 0
        )
        leftParen = leftParen.tokenView.withTokenDiagnostic(tokenDiagnostic: diagnostic, arena: self.arena)
      }

      let unexpectedBeforeArguments: RawUnexpectedNodesSyntax?
      var argument: RawAttributeSyntax.Arguments
      if let parseMissingArguments, leftParen.presence == .missing {
        (unexpectedBeforeArguments, argument) = parseMissingArguments(&self)
      } else {
        (unexpectedBeforeArguments, argument) = parseArguments(&self)
      }
      argument = self.diagnoseExtendedEscapingStringLiterals(in: argument, forAttributeNamed: attributeName)
      let (unexpectedBeforeRightParen, rightParen) = self.expect(.rightParen)
      return RawAttributeSyntax(
        unexpectedBeforeAtSign,
        atSign: atSign,
        attributeName: attributeName,
        unexpectedBeforeLeftParen,
        leftParen: leftParen,
        unexpectedBeforeArguments,
        arguments: argument,
        unexpectedBeforeRightParen,
        rightParen: rightParen,
        arena: self.arena
      )
    } else {
      return RawAttributeSyntax(
        unexpectedBeforeAtSign,
        atSign: atSign,
        attributeName: attributeName,
        leftParen: nil,
        arguments: nil,
        rightParen: nil,
        arena: self.arena
      )
    }
  }

  /// Attributes that require a plain string literal argument, mapped to the label of the argument
  /// that must be a plain string literal, or `nil` if the argument is unlabeled. The C++ parser
  /// rejects a raw string literal in these arguments with
  /// "cannot be an extended escaping string literal".
  private static let attributesRequiringPlainStringLiteral: [String: String?] = [
    "_cdecl": nil,
    "_private": "sourceFile",
    "_semantics": nil,
    "_silgen_name": nil,
    "_unavailableFromAsync": "message",
    "convention": "cType",
  ]

  /// If `expression` is a raw string literal, return a copy with an
  /// `extendedEscapingStringLiteral` diagnostic attached to its opening `#` delimiter.
  /// Otherwise, return `nil`.
  func diagnosedRawStringLiteral(_ expression: RawExprSyntax) -> RawExprSyntax? {
    guard let stringLiteral = expression.as(RawStringLiteralExprSyntax.self),
      let openingPounds = stringLiteral.openingPounds
    else {
      return nil
    }
    let diagnosedPounds = openingPounds.tokenView.withTokenDiagnostic(
      tokenDiagnostic: TokenDiagnostic(.extendedEscapingStringLiteral, byteOffset: 0),
      arena: self.arena
    )
    return RawExprSyntax(
      RawStringLiteralExprSyntax(
        stringLiteral.unexpectedBeforeOpeningPounds,
        openingPounds: diagnosedPounds,
        stringLiteral.unexpectedBetweenOpeningPoundsAndOpeningQuote,
        openingQuote: stringLiteral.openingQuote,
        stringLiteral.unexpectedBetweenOpeningQuoteAndSegments,
        segments: stringLiteral.segments,
        stringLiteral.unexpectedBetweenSegmentsAndClosingQuote,
        closingQuote: stringLiteral.closingQuote,
        stringLiteral.unexpectedBetweenClosingQuoteAndClosingPounds,
        closingPounds: stringLiteral.closingPounds,
        stringLiteral.unexpectedAfterClosingPounds,
        arena: self.arena
      )
    )
  }

  /// If `arguments` is the argument list of an attribute that requires a plain string literal
  /// argument and one of those arguments is a raw string literal, return the argument list with
  /// a diagnostic attached to the raw string's opening `#` delimiter. Otherwise, return the
  /// arguments unchanged.
  func diagnoseExtendedEscapingStringLiterals(
    in arguments: RawAttributeSyntax.Arguments,
    forAttributeNamed attributeName: RawTypeSyntax
  ) -> RawAttributeSyntax.Arguments {
    guard let identifier = attributeName.as(RawIdentifierTypeSyntax.self),
      identifier.moduleSelector == nil,
      let expectedLabel = Self.attributesRequiringPlainStringLiteral[
        String(syntaxText: identifier.name.tokenText)
      ],
      case .argumentList(let argumentList) = arguments
    else {
      return arguments
    }
    var builder = RawSyntaxNodeListBuilder<RawLabeledExprSyntax>()
    var didDiagnose = false
    for element in argumentList.elements {
      let labelText: String? = element.label.map { String(syntaxText: $0.tokenText) }
      guard labelText == expectedLabel,
        let diagnosedExpression = self.diagnosedRawStringLiteral(element.expression)
      else {
        builder.append(element, allocator: self.nodeListAllocator)
        continue
      }
      didDiagnose = true
      builder.append(
        RawLabeledExprSyntax(
          element.unexpectedBeforeLabel,
          label: element.label,
          element.unexpectedBetweenLabelAndColon,
          colon: element.colon,
          element.unexpectedBetweenColonAndExpression,
          expression: diagnosedExpression,
          element.unexpectedBetweenExpressionAndTrailingComma,
          trailingComma: element.trailingComma,
          element.unexpectedAfterTrailingComma,
          arena: self.arena
        ),
        allocator: self.nodeListAllocator
      )
    }
    guard didDiagnose else {
      return arguments
    }
    return .argumentList(RawLabeledExprListSyntax(elements: builder.build(), arena: self.arena))
  }

  mutating func parseAttribute() -> RawAttributeSyntax {
    // An attribute qualified by a module selector is *always* a custom attribute, even if it has the same name (or
    // module name) as a builtin attribute.
    let builtinAttr = self.unlessPeekModuleSelector { $0.peek(isAtAnyIn: DeclarationAttributeWithSpecialSyntax.self) }

    switch builtinAttr {
    case .abi:
      return parseAttribute(argumentMode: .required) { parser in
        return (nil, .abiArguments(parser.parseABIAttributeArguments()))
      } parseMissingArguments: { parser in
        return (nil, .abiArguments(parser.parseABIAttributeArguments(missingLParen: true)))
      }
    case .available, ._spi_available:
      return parseAttribute(argumentMode: .required) { parser in
        return (nil, .availability(parser.parseAvailabilityArgumentSpecList()))
      }
    case .backDeployed, ._backDeploy:
      return parseAttribute(argumentMode: .required) { parser in
        return (nil, .backDeployedArguments(parser.parseBackDeployedAttributeArguments()))
      }
    case .differentiable:
      // A bare `@differentiable` is deprecated but accepted; it means
      // `@differentiable(reverse)`.
      return parseAttribute(argumentMode: .optional) { parser in
        return (nil, .differentiableArguments(parser.parseDifferentiableAttributeArguments()))
      }
    case .derivative, .transpose:
      return parseAttribute(argumentMode: .required) { parser in
        return (nil, .derivativeRegistrationArguments(parser.parseDerivativeAttributeArguments()))
      }
    case .objc:
      return parseAttribute(argumentMode: .optional) { parser in
        return (nil, .objCName(parser.parseObjectiveCSelector()))
      }
    case .specialized:
      return parseAttribute(argumentMode: .required) { parser in
        return (nil, .specializedArguments(parser.parseSpecializedAttributeArgument()))
      }
    case .section:
      return parseAttribute(argumentMode: .required) { parser in
        return (nil, .sectionArguments(parser.parseSectionAttributeArgument()))
      }
    case ._specialize:
      return parseAttribute(argumentMode: .required) { parser in
        return (nil, .specializeArguments(parser.parseSpecializeAttributeArgumentList()))
      }
    case ._dynamicReplacement:
      return parseAttribute(argumentMode: .required) { parser in
        return (nil, .dynamicReplacementArguments(parser.parseDynamicReplacementAttributeArguments()))
      }
    case ._documentation:
      return parseAttribute(argumentMode: .required) { parser in
        return (nil, .documentationArguments(parser.parseDocumentationAttributeArguments()))
      }
    case ._effects:
      return parseAttribute(argumentMode: .required) { parser in
        // The contents of the @_effects attribute are parsed in SIL, we just
        // represent the contents as a list of tokens in SwiftSyntax.
        var tokens = RawSyntaxNodeListBuilder<RawTokenSyntax>()
        while !parser.at(.rightParen, .endOfFile) {
          tokens.append(parser.consumeAnyToken(), allocator: parser.nodeListAllocator)
        }
        return (
          nil, .effectsArguments(RawEffectsAttributeArgumentListSyntax(elements: tokens.build(), arena: parser.arena))
        )
      }
    case ._implements:
      return parseAttribute(argumentMode: .required) { parser in
        return (nil, .implementsArguments(parser.parseImplementsAttributeArguments()))
      }
    case ._originallyDefinedIn:
      return parseAttribute(argumentMode: .required) { parser in
        return (nil, .originallyDefinedInArguments(parser.parseOriginallyDefinedInAttributeArguments()))
      }
    case .attached, .freestanding:
      return parseAttribute(argumentMode: .customAttribute) { parser in
        let arguments = parser.parseMacroRoleArguments()
        return (nil, .argumentList(RawLabeledExprListSyntax(elements: arguments, arena: parser.arena)))
      }
    case .rethrows:
      let (unexpectedBeforeAtSign, atSign) = self.expect(.atSign)
      let (unexpectedBeforeAttributeName, attributeName) = self.expect(TokenSpec(.rethrows, remapping: .identifier))
      return RawAttributeSyntax(
        unexpectedBeforeAtSign,
        atSign: atSign,
        unexpectedBeforeAttributeName,
        attributeName: RawIdentifierTypeSyntax(
          moduleSelector: nil,
          name: attributeName,
          genericArgumentClause: nil,
          arena: self.arena
        ),
        leftParen: nil,
        arguments: nil,
        rightParen: nil,
        arena: self.arena
      )
    case .Sendable:
      return parseAttribute(argumentMode: .noArgument) { parser in
        preconditionFailure("Sendable has no argument")
      }
    case .yield_once:
      return parseAttribute(argumentMode: .noArgument) { parser in
        preconditionFailure("yield_once has no argument")
      }
    case nil:
      return parseAttribute(argumentMode: .customAttribute) { parser in
        let arguments = parser.parseArgumentListElements(
          pattern: .none,
          allowTrailingComma: true
        )
        return (nil, .argumentList(RawLabeledExprListSyntax(elements: arguments, arena: parser.arena)))
      }
    }
  }
}

extension RawLabeledExprSyntax {
  fileprivate init(
    _ unexpectedBeforeModuleSelector: RawUnexpectedNodesSyntax? = nil,
    moduleSelector: RawModuleSelectorSyntax?,
    _ unexpectedBetweenModuleSelectorAndIdentifier: RawUnexpectedNodesSyntax? = nil,
    identifier: RawTokenSyntax,
    _ unexpectedBetweenIdentifierAndTrailingComma: RawUnexpectedNodesSyntax? = nil,
    trailingComma: RawTokenSyntax? = nil,
    arena: __shared RawSyntaxArena
  ) {
    self.init(
      label: nil,
      colon: nil,
      expression: RawDeclReferenceExprSyntax(
        unexpectedBeforeModuleSelector,
        moduleSelector: moduleSelector,
        unexpectedBetweenModuleSelectorAndIdentifier,
        baseName: identifier,
        argumentNames: nil,
        arena: arena
      ),
      unexpectedBetweenIdentifierAndTrailingComma,
      trailingComma: trailingComma,
      arena: arena
    )
  }
}

extension Parser {
  mutating func parseMacroRoleArguments() -> RawSyntaxNodeList<RawLabeledExprSyntax> {
    let (unexpectedBeforeRole, role) = self.expect(
      .identifier,
      TokenSpec(.extension, remapping: .identifier),
      default: .identifier
    )
    let roleTrailingComma = self.consume(if: .comma)

    let roleElement = RawLabeledExprSyntax(
      moduleSelector: nil,
      unexpectedBeforeRole,
      identifier: role,
      trailingComma: roleTrailingComma,
      arena: self.arena
    )
    let additionalArgs = self.parseArgumentListElements(
      pattern: .none,
      flavor: .attributeArguments,
      allowTrailingComma: false
    )
    var resultBuilder = RawSyntaxNodeListBuilder<RawLabeledExprSyntax>(
      initialCapacity: additionalArgs.count + 1
    )
    resultBuilder.append(roleElement, allocator: self.nodeListAllocator)
    resultBuilder.append(contentsOf: additionalArgs.buffer, allocator: self.nodeListAllocator)
    return resultBuilder.build()
  }
}

extension Parser {
  mutating func parseDifferentiableAttribute() -> RawAttributeSyntax {
    return parseAttribute(argumentMode: .conditional({ $0.atDifferentiableAttributeArguments() })) { parser in
      return (nil, .differentiableArguments(parser.parseDifferentiableAttributeArguments()))
    }
  }

  mutating func parseDifferentiableAttributeArguments() -> RawDifferentiableAttributeArgumentsSyntax {
    let kindSpecifier: RawTokenSyntax?
    let kindSpecifierComma: RawTokenSyntax?
    if let (_, handle) = self.at(anyIn: DifferentiableAttributeArgumentsSyntax.KindSpecifierOptions.self) {
      kindSpecifier = self.eat(handle)
      kindSpecifierComma = self.consume(if: .comma)
    } else {
      kindSpecifier = nil
      kindSpecifierComma = nil
    }

    let arguments: RawDifferentiabilityWithRespectToArgumentSyntax?
    let argumentsComma: RawTokenSyntax?
    if self.at(.keyword(.wrt)) {
      arguments = self.parseDifferentiabilityWithRespectToArgument()
      argumentsComma = self.consume(if: .comma)
    } else {
      arguments = nil
      argumentsComma = nil
    }

    let whereClause: RawGenericWhereClauseSyntax?
    if self.at(.keyword(.where)) {
      whereClause = self.parseGenericWhereClause()
    } else {
      whereClause = nil
    }
    return RawDifferentiableAttributeArgumentsSyntax(
      kindSpecifier: kindSpecifier,
      kindSpecifierComma: kindSpecifierComma,
      arguments: arguments,
      argumentsComma: argumentsComma,
      genericWhereClause: whereClause,
      arena: self.arena
    )
  }

  mutating func parseDifferentiabilityWithRespectToArgument() -> RawDifferentiabilityWithRespectToArgumentSyntax {
    let (unexpectedBeforeWrt, wrt) = self.expect(.keyword(.wrt))
    let (unexpectedBeforeColon, colon) = self.expect(.colon)

    guard let leftParen = self.consume(if: .leftParen) else {
      // If no opening '(' for parameter list, parse a single parameter.
      let argument =
        self.parseDifferentiabilityArgument()
        ?? RawDifferentiabilityArgumentSyntax(
          argument: missingToken(.identifier),
          trailingComma: nil,
          arena: self.arena
        )
      return RawDifferentiabilityWithRespectToArgumentSyntax(
        unexpectedBeforeWrt,
        wrtLabel: wrt,
        unexpectedBeforeColon,
        colon: colon,
        arguments: .argument(argument),
        arena: self.arena
      )
    }

    var elements = RawSyntaxNodeListBuilder<RawDifferentiabilityArgumentSyntax>()
    var loopProgress = LoopProgressCondition()
    while !self.at(.endOfFile, .rightParen) && self.hasProgressed(&loopProgress) {
      guard let param = self.parseDifferentiabilityArgument() else {
        break
      }
      elements.append(param, allocator: self.nodeListAllocator)
    }
    let (unexpectedBeforeRightParen, rightParen) = self.expect(.rightParen)

    let arguments = RawDifferentiabilityArgumentListSyntax(elements: elements.build(), arena: self.arena)
    let list = RawDifferentiabilityArgumentsSyntax(
      leftParen: leftParen,
      arguments: arguments,
      unexpectedBeforeRightParen,
      rightParen: rightParen,
      arena: self.arena
    )
    return RawDifferentiabilityWithRespectToArgumentSyntax(
      wrtLabel: wrt,
      unexpectedBeforeColon,
      colon: colon,
      arguments: .argumentList(list),
      arena: self.arena
    )
  }

  mutating func parseDifferentiabilityArgument() -> RawDifferentiabilityArgumentSyntax? {
    switch self.at(anyIn: DifferentiabilityArgumentSyntax.ArgumentOptions.self) {
    case (.identifier, let handle)?:
      let token = self.eat(handle)
      let comma = self.consume(if: .comma)
      return RawDifferentiabilityArgumentSyntax(
        argument: token,
        trailingComma: comma,
        arena: self.arena
      )
    case (.integerLiteral, let handle)?:
      let token = self.eat(handle)
      let comma = self.consume(if: .comma)
      return RawDifferentiabilityArgumentSyntax(
        argument: token,
        trailingComma: comma,
        arena: self.arena
      )
    case (.self, let handle)?:
      let token = self.eat(handle)
      let comma = self.consume(if: .comma)
      return RawDifferentiabilityArgumentSyntax(
        argument: token,
        trailingComma: comma,
        arena: self.arena
      )
    case nil:
      return nil
    }
  }
}

extension Parser {
  mutating func parseDerivativeAttributeArguments() -> RawDerivativeAttributeArgumentsSyntax {
    let (unexpectedBeforeOfLabel, ofLabel) = self.expect(.keyword(.of))
    let (unexpectedBetweenOfLabelAndColon, colon) = self.expect(.colon)
    let originalDeclName = self.parseQualifiedDeclarationName()
    let period = self.consume(if: .period)
    let unexpectedBeforeAccessor: RawUnexpectedNodesSyntax?
    let accessor: RawTokenSyntax?
    if period != nil {
      (unexpectedBeforeAccessor, accessor) = self.expect(
        .keyword(.get),
        .keyword(.set),
        .keyword(._modify),
        default: .keyword(.get)
      )
    } else {
      (unexpectedBeforeAccessor, accessor) = (nil, nil)
    }
    let comma = self.consume(if: .comma)
    let arguments: RawDifferentiabilityWithRespectToArgumentSyntax?
    if comma != nil {
      arguments = self.parseDifferentiabilityWithRespectToArgument()
    } else {
      arguments = nil
    }
    return RawDerivativeAttributeArgumentsSyntax(
      unexpectedBeforeOfLabel,
      ofLabel: ofLabel,
      unexpectedBetweenOfLabelAndColon,
      colon: colon,
      originalDeclName: originalDeclName,
      period: period,
      unexpectedBeforeAccessor,
      accessorSpecifier: accessor,
      comma: comma,
      arguments: arguments,
      arena: self.arena
    )
  }
}

extension Parser {
  mutating func parseObjectiveCSelector() -> RawObjCSelectorPieceListSyntax {
    var elements = RawSyntaxNodeListBuilder<RawObjCSelectorPieceSyntax>()
    var loopProgress = LoopProgressCondition()
    while self.hasProgressed(&loopProgress) {
      // Empty selector piece, splitting `::` into two colons.
      if let colon = self.consume(ifPrefix: ":", as: .colon) {
        elements.append(
          RawObjCSelectorPieceSyntax(
            name: nil,
            colon: colon,
            arena: self.arena
          ),
          allocator: self.nodeListAllocator
        )
        continue
      } else if self.at(.identifier, .wildcard) || self.currentToken.isLexerClassifiedKeyword {
        let name = self.consumeAnyToken(remapping: .identifier)

        // If we hit a ')' we may have a zero-argument selector.
        if self.at(.rightParen) && elements.isEmpty {
          elements.append(
            RawObjCSelectorPieceSyntax(
              name: name,
              colon: nil,
              arena: self.arena
            ),
            allocator: self.nodeListAllocator
          )
          break
        }

        // Match ending colon, spliting `::` into two colons.
        let (unexpectedBeforeColon, colon) = self.expect(prefix: ":", as: .colon)
        elements.append(
          RawObjCSelectorPieceSyntax(
            name: name,
            unexpectedBeforeColon,
            colon: colon,
            arena: self.arena
          ),
          allocator: self.nodeListAllocator
        )
      } else {
        break
      }
    }
    return RawObjCSelectorPieceListSyntax(elements: elements.build(), arena: self.arena)
  }
}

extension Parser {
  mutating func parseSpecializedAttributeArgument() -> RawSpecializedAttributeArgumentSyntax {
    var exportedArgument: RawLabeledSpecializeArgumentSyntax? = nil
    if self.languageFeatures.contains(.extendedSpecializedAttribute),
      let label = self.consume(if: .keyword(.exported))
    {
      let (unexpectedBeforeColon, colon) = self.expect(.colon)
      let (unexpectedBeforeValue, value) = self.expect(.keyword(.true), .keyword(.false), default: .keyword(.false))
      let (unexpectedBeforeComma, comma) = self.expect(.comma)
      exportedArgument = RawLabeledSpecializeArgumentSyntax(
        label: label,
        unexpectedBeforeColon,
        colon: colon,
        unexpectedBeforeValue,
        value: value,
        unexpectedBeforeComma,
        trailingComma: comma,
        arena: self.arena
      )
    }
    let whereClause = self.parseGenericWhereClause()
    return RawSpecializedAttributeArgumentSyntax(
      exportedArgument: exportedArgument,
      genericWhereClause: whereClause,
      arena: self.arena
    )
  }

  mutating func parseSpecializeAttributeArgumentList() -> RawSpecializeAttributeArgumentListSyntax {
    var elements = RawSyntaxNodeListBuilder<RawSpecializeAttributeArgumentListSyntax.Element>()
    // Parse optional "exported" and "kind" labeled parameters.
    var loopProgress = LoopProgressCondition()
    LOOP: while !self.at(.endOfFile, .rightParen, .keyword(.where)) && self.hasProgressed(&loopProgress) {
      switch self.at(anyIn: LabeledSpecializeArgumentSyntax.LabelOptions.self) {
      case (.target, let handle)?:
        let label = self.eat(handle)
        let (unexpectedBeforeColon, colon) = self.expect(.colon)
        let declName = self.parseDeclReferenceExpr([.zeroArgCompoundNames, .keywordsUsingSpecialNames, .operators])
        let comma = self.consume(if: .comma)
        elements.append(
          .specializeTargetFunctionArgument(
            RawSpecializeTargetFunctionArgumentSyntax(
              targetLabel: label,
              unexpectedBeforeColon,
              colon: colon,
              declName: declName,
              trailingComma: comma,
              arena: self.arena
            )
          ),
          allocator: self.nodeListAllocator
        )
      case (.availability, let handle)?:
        let label = self.eat(handle)
        let (unexpectedBeforeColon, colon) = self.expect(.colon)
        let availability = self.parseAvailabilityArgumentSpecList()
        let (unexpectedBeforeSemi, semi) = self.expect(.semicolon)
        elements.append(
          .specializeAvailabilityArgument(
            RawSpecializeAvailabilityArgumentSyntax(
              availabilityLabel: label,
              unexpectedBeforeColon,
              colon: colon,
              availabilityArguments: availability,
              unexpectedBeforeSemi,
              semicolon: semi,
              arena: self.arena
            )
          ),
          allocator: self.nodeListAllocator
        )
      case (.exported, let handle)?:
        let label = self.eat(handle)
        let (unexpectedBeforeColon, colon) = self.expect(.colon)
        let (unexpectedBeforeValue, value) = self.expect(.keyword(.true), .keyword(.false), default: .keyword(.false))
        let comma = self.consume(if: .comma)
        elements.append(
          .labeledSpecializeArgument(
            RawLabeledSpecializeArgumentSyntax(
              label: label,
              unexpectedBeforeColon,
              colon: colon,
              unexpectedBeforeValue,
              value: value,
              trailingComma: comma,
              arena: self.arena
            )
          ),
          allocator: self.nodeListAllocator
        )
      case (.kind, let handle)?:
        let label = self.eat(handle)
        let (unexpectedBeforeColon, colon) = self.expect(.colon)
        let valueLabel = self.parseAnyIdentifier()
        let comma = self.consume(if: .comma)
        elements.append(
          .labeledSpecializeArgument(
            RawLabeledSpecializeArgumentSyntax(
              label: label,
              unexpectedBeforeColon,
              colon: colon,
              value: valueLabel,
              trailingComma: comma,
              arena: self.arena
            )
          ),
          allocator: self.nodeListAllocator
        )
      case (.spiModule, let handle)?,
        (.spi, let handle)?:
        let label = self.eat(handle)
        let (unexpectedBeforeColon, colon) = self.expect(.colon)
        let valueLabel = self.consumeAnyToken()
        let comma = self.consume(if: .comma)
        elements.append(
          .labeledSpecializeArgument(
            RawLabeledSpecializeArgumentSyntax(
              label: label,
              unexpectedBeforeColon,
              colon: colon,
              value: valueLabel,
              trailingComma: comma,
              arena: self.arena
            )
          ),
          allocator: self.nodeListAllocator
        )
      case nil:
        break LOOP
      }
    }

    // Parse the where clause.
    if self.at(.keyword(.where)) {
      let whereClause = self.parseGenericWhereClause()
      elements.append(.genericWhereClause(whereClause), allocator: self.nodeListAllocator)
    }
    return RawSpecializeAttributeArgumentListSyntax(elements: elements.build(), arena: self.arena)
  }
}

extension Parser {
  mutating func parseImplementsAttributeArguments() -> RawImplementsAttributeArgumentsSyntax {
    let type = self.parseType()
    let (unexpectedBeforeComma, comma) = self.expect(.comma)
    let declName = self.parseDeclReferenceExpr([
      .zeroArgCompoundNames,
      .operators,
    ])
    return RawImplementsAttributeArgumentsSyntax(
      type: type,
      unexpectedBeforeComma,
      comma: comma,
      declName: declName,
      arena: self.arena
    )
  }
}

extension Parser {
  /// Parse the argument of a `@section` attribute, which is either the
  /// `default` keyword or an expression describing the name of the section.
  mutating func parseSectionAttributeArgument() -> RawSectionAttributeArgumentSyntax {
    let section: RawSectionAttributeArgumentSyntax.Section
    if let defaultKeyword = self.consume(if: .keyword(.default)) {
      section = .defaultKeyword(defaultKeyword)
    } else {
      let expression = self.parseExpression(flavor: .attributeArguments, pattern: .none)
      section = .expression(self.diagnosedRawStringLiteral(expression) ?? expression)
    }
    return RawSectionAttributeArgumentSyntax(section: section, arena: self.arena)
  }
}

extension Parser {
  mutating func parseIsolatedAttributeArguments() -> RawLabeledExprListSyntax {
    let (unexpectedBeforeIsolationKind, isolationKind) =
      self.expectIdentifier(allowKeywordsAsIdentifier: true)
    let isolationKindElement = RawLabeledExprSyntax(
      moduleSelector: nil,
      unexpectedBeforeIsolationKind,
      identifier: isolationKind,
      arena: self.arena
    )

    return RawLabeledExprListSyntax(elements: self.nodeListAllocator.listOfOne(isolationKindElement), arena: self.arena)
  }
}

extension Parser {
  /// Parse the arguments inside an `@abi(...)` attribute.
  ///
  /// - Parameter missingLParen: `true` if the opening paren for the argument list was missing.
  mutating func parseABIAttributeArguments(
    missingLParen: Bool = false
  ) -> RawABIAttributeArgumentsSyntax {
    func makeMissingProviderArguments(unexpectedBefore: [RawSyntax]) -> RawABIAttributeArgumentsSyntax {
      return RawABIAttributeArgumentsSyntax(
        provider: .missing(
          RawMissingDeclSyntax(
            RawUnexpectedNodesSyntax(unexpectedBefore, arena: self.arena),
            attributes: self.emptyCollection(RawAttributeListSyntax.self),
            modifiers: self.emptyCollection(RawDeclModifierListSyntax.self),
            placeholder: self.missingToken(.identifier, text: "<#declaration#>"),
            arena: arena
          )
        ),
        arena: self.arena
      )
    }

    // Consider the three kinds of mistakes we might see here:
    //
    //   1. The user forgot the argument: `@abi(<<here>>) var x: Int`
    //   2. The user forgot the left paren: `@abi<<here>> var x_abi: Int) var x: Int`
    //   3. The user forgot the whole argument list: `@abi<<here>> var x: Int`
    //
    // It's difficult to write code that recovers from both #2 and #3. The problem is that in both cases, what comes
    // next looks like a declaration, so a simple lookahead cannot distinguish between them--you'd have to parse all
    // the way to the closing paren. (And what if *that's* also missing?)
    //
    // In lieu of that, we judge that recovering gracefully from #3 is more important than #2 and therefore do not even
    // attempt to parse the argument unless we've seen a left paren.
    guard !missingLParen && !self.at(.rightParen) else {
      return makeMissingProviderArguments(unexpectedBefore: [])
    }

    let decl: RawDeclSyntax
    if self.at(.poundIf) {
      // '#if' is not accepted in '@abi' attribute, but for recovery, parse it
      // and wrap the first decl in it with unexpected nodes.
      let ifConfig = self.parsePoundIfDirective({ parser in
        let decl = parser.parseDeclaration(in: .argumentList)
        let member = RawMemberBlockItemSyntax(decl: decl, semicolon: nil, arena: parser.arena)
        return .decls(
          RawMemberBlockItemListSyntax(elements: parser.nodeListAllocator.listOfOne(member), arena: parser.arena)
        )
      })
      decl = ifConfig.makeUnexpectedKeepingFirstNode(
        of: RawDeclSyntax.self,
        arena: self.arena,
        where: { !$0.is(RawIfConfigDeclSyntax.self) },
        makeMissing: {
          RawDeclSyntax(
            RawMissingDeclSyntax(
              attributes: self.emptyCollection(RawAttributeListSyntax.self),
              modifiers: self.emptyCollection(RawDeclModifierListSyntax.self),
              arena: self.arena
            )
          )
        }
      )
    } else {
      decl = self.parseDeclaration(in: .argumentList)
    }

    guard let provider = RawABIAttributeArgumentsSyntax.Provider(decl) else {
      return makeMissingProviderArguments(unexpectedBefore: [decl.raw])
    }

    return RawABIAttributeArgumentsSyntax(provider: provider, arena: self.arena)
  }
}

extension Parser {
  mutating func parseBackDeployedAttributeArguments() -> RawBackDeployedAttributeArgumentsSyntax {
    let (unexpectedBeforeLabel, label) = self.expect(.keyword(.before))
    let (unexpectedBeforeColon, colon) = self.expect(.colon)
    var elements = RawSyntaxNodeListBuilder<RawPlatformVersionItemSyntax>()
    var keepGoing: RawTokenSyntax? = nil
    repeat {
      // The compiler accepts `*` in place of a platform name, with a warning
      // that it has no effect, so parse it the way `@_originallyDefinedIn` does.
      let versionRestriction = self.parsePlatformVersion(allowStarAsVersionNumber: true)
      keepGoing = self.consume(if: .comma)
      elements.append(
        RawPlatformVersionItemSyntax(
          platformVersion: versionRestriction,
          trailingComma: keepGoing,
          arena: self.arena
        ),
        allocator: self.nodeListAllocator
      )
    } while keepGoing != nil
    return RawBackDeployedAttributeArgumentsSyntax(
      unexpectedBeforeLabel,
      beforeLabel: label,
      unexpectedBeforeColon,
      colon: colon,
      platforms: RawPlatformVersionItemListSyntax(elements: elements.build(), arena: self.arena),
      arena: self.arena
    )
  }
}

extension Parser {
  mutating func parseOriginallyDefinedInAttributeArguments() -> RawOriginallyDefinedInAttributeArgumentsSyntax {
    let (unexpectedBeforeModuleLabel, moduleLabel) = self.expect(.keyword(.module))
    let (unexpectedBeforeColon, colon) = self.expect(.colon)
    let moduleName = self.parseStringLiteral()
    let (unexpectedBeforeComma, comma) = self.expect(.comma)

    var platforms = RawSyntaxNodeListBuilder<RawPlatformVersionItemSyntax>()
    var keepGoing: RawTokenSyntax?
    repeat {
      let restriction = self.parsePlatformVersion(allowStarAsVersionNumber: true)
      keepGoing = self.consume(if: .comma)
      platforms.append(
        RawPlatformVersionItemSyntax(
          platformVersion: restriction,
          trailingComma: keepGoing,
          arena: self.arena
        ),
        allocator: self.nodeListAllocator
      )
    } while keepGoing != nil

    return RawOriginallyDefinedInAttributeArgumentsSyntax(
      unexpectedBeforeModuleLabel,
      moduleLabel: moduleLabel,
      unexpectedBeforeColon,
      colon: colon,
      moduleName: moduleName,
      unexpectedBeforeComma,
      comma: comma,
      platforms: RawPlatformVersionItemListSyntax(elements: platforms.build(), arena: self.arena),
      arena: self.arena
    )
  }
}

extension Parser {
  mutating func parseDynamicReplacementAttributeArguments() -> RawDynamicReplacementAttributeArgumentsSyntax {
    let (unexpectedBeforeLabel, label) = self.expect(.keyword(.for))
    let (unexpectedBeforeColon, colon) = self.expect(.colon)
    let declName: RawDeclReferenceExprSyntax
    if label.isMissing && colon.isMissing && self.atStartOfLine {
      declName = RawDeclReferenceExprSyntax(
        moduleSelector: nil,
        baseName: RawTokenSyntax(missing: .identifier, arena: self.arena),
        argumentNames: nil,
        arena: self.arena
      )
    } else {
      declName = self.parseDeclReferenceExpr([
        .zeroArgCompoundNames, .keywordsUsingSpecialNames, .operators,
      ])
    }
    return RawDynamicReplacementAttributeArgumentsSyntax(
      unexpectedBeforeLabel,
      forLabel: label,
      unexpectedBeforeColon,
      colon: colon,
      declName: declName,
      arena: self.arena
    )
  }
}

extension Parser {
  mutating func parseDocumentationAttributeArguments() -> RawDocumentationAttributeArgumentListSyntax {
    var arguments = RawSyntaxNodeListBuilder<RawDocumentationAttributeArgumentSyntax>()

    var keepGoing: RawTokenSyntax? = nil
    repeat {
      let (unexpectedBeforeLabel, label) = self.expect(
        .keyword(.visibility),
        .keyword(.metadata),
        default: .keyword(.visibility)
      )
      let (unexpectedBeforeColon, colon) = self.expect(.colon)
      let unexpectedBeforeValue: RawUnexpectedNodesSyntax?
      let value: RawDocumentationAttributeArgumentSyntax.Value
      switch label.tokenText {
      case "visibility":
        enum AccessLevelModifier: TokenSpecSet {
          case `private`
          case `fileprivate`
          case `internal`
          case `package`
          case `public`
          case `open`

          var spec: TokenSpec {
            switch self {
            case .private: return .keyword(.private)
            case .fileprivate: return .keyword(.fileprivate)
            case .internal: return .keyword(.internal)
            case .package: return .keyword(.package)
            case .public: return .keyword(.public)
            case .open: return .keyword(.open)
            }
          }

          init?(lexeme: Lexer.Lexeme, languageFeatures: Parser.LanguageFeatures) {
            let keyword = lexeme.keyword
            switch keyword {
            case .private: self = .private
            case .fileprivate: self = .fileprivate
            case .internal: self = .internal
            case .package: self = .package
            case .public: self = .public
            case .open: self = .open
            default: return nil
            }
          }
        }

        let (unexpected, token) = self.expect(anyIn: AccessLevelModifier.self, default: .internal)
        unexpectedBeforeValue = unexpected
        value = .token(token)
      case "metadata":
        unexpectedBeforeValue = nil
        if let identifier = self.consume(if: .identifier) {
          value = .token(identifier)
        } else {
          value = .string(self.parseStringLiteral())
        }
      default:
        unexpectedBeforeValue = nil
        value = .token(missingToken(.identifier))
      }
      keepGoing = self.consume(if: .comma)
      arguments.append(
        RawDocumentationAttributeArgumentSyntax(
          unexpectedBeforeLabel,
          label: label,
          unexpectedBeforeColon,
          colon: colon,
          unexpectedBeforeValue,
          value: value,
          trailingComma: keepGoing,
          arena: self.arena
        ),
        allocator: self.nodeListAllocator
      )
    } while keepGoing != nil

    return RawDocumentationAttributeArgumentListSyntax(elements: arguments.build(), arena: self.arena)
  }
}

// MARK: Lookahead

extension Parser.Lookahead {
  /// Whether '(' starts the arguments of '@differentiable' rather than the
  /// function type's parameters. Like the C++ parser, this is '( id )' followed
  /// by a type, or '( id ('.
  mutating func atDifferentiableAttributeArguments() -> Bool {
    guard self.consume(if: .leftParen) != nil else { return false }

    guard self.consume(if: .identifier) != nil else { return false }
    if self.at(.leftParen) {
      return true
    }
    guard self.consume(if: .rightParen) != nil else {
      return false
    }
    return self.at(.leftParen) || self.at(.atSign) || self.at(.identifier)
  }

  mutating func atAttributeOrSpecifierArgument(
    lastTokenHadSpace: Bool,
    forCustomAttribute: Bool = false
  ) -> Bool {
    if !self.at(TokenSpec(.leftParen, allowAtStartOfLine: false)) {
      return false
    }

    if self.swiftVersion >= .v6 {
      if !lastTokenHadSpace && currentToken.leadingTriviaByteLength == 0 {
        return true
      }

      return withLookahead({
        $0.skipSingle()
        return $0.at(.atSign) || $0.atStartOfDeclaration()
      })
    } else {
      if !forCustomAttribute {
        return true
      }
      var lookahead = self.lookahead()
      lookahead.skipSingle()

      // If we have any keyword, identifier, or token that follows a function
      // type's parameter list, this is a parameter list and not an attribute.
      // Alternatively, we might have a token that illustrates we're not going to
      // get anything following the attribute, which means the parentheses describe
      // what follows the attribute.
      switch lookahead.currentToken {
      case TokenSpec(.arrow),
        TokenSpec(.throw),
        TokenSpec(.throws),
        TokenSpec(.rethrows),
        TokenSpec(.rightParen),
        TokenSpec(.rightBrace),
        TokenSpec(.rightSquare),
        TokenSpec(.rightAngle):
        return false
      case TokenSpec(.yields) where languageFeatures.contains(.coroutineFunctions):
        return false
      case _ where lookahead.at(.keyword(.async)):
        return false
      case _ where lookahead.at(.keyword(.reasync)):
        return false
      default:
        return true
      }
    }
  }

  mutating func canParseCustomAttribute() -> Bool {
    guard
      let numTypeTokens = self.withLookahead({ $0.canParseSimpleType() ? $0.tokensConsumed : nil }),
      numTypeTokens >= 1
    else {
      return false
    }
    // Check if the last token had trailing white spaces.
    for _ in 0..<numTypeTokens - 1 {
      self.consumeAnyToken()
    }
    let hasSpace = self.currentToken.trailingTriviaByteLength > 0
    self.consumeAnyToken()

    if self.atAttributeOrSpecifierArgument(lastTokenHadSpace: hasSpace, forCustomAttribute: true) {
      self.skipSingle()
    }

    return true
  }
}
