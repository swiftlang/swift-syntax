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

@_spi(RawSyntax) @_spi(ExperimentalLanguageFeatures) import SwiftParser
@_spi(RawSyntax) @_spi(ExperimentalLanguageFeatures) import SwiftSyntax
import XCTest

final class NowaitExpressionTests: ParserTestCase {
  override var languageFeatures: Parser.LanguageFeatures {
    [.onewayCalls]
  }

  func testBasic() {
    assertParse(
      """
      nowait x.f()
      """,
      substructure: NowaitExprSyntax(
        expression: FunctionCallExprSyntax(
          calledExpression: MemberAccessExprSyntax(
            base: DeclReferenceExprSyntax(baseName: .identifier("x")),
            declName: DeclReferenceExprSyntax(baseName: .identifier("f"))
          ),
          leftParen: .leftParenToken(),
          arguments: [],
          rightParen: .rightParenToken()
        )
      )
    )
  }

  func testTryPrecedesNowait() {
    assertParse(
      """
      try nowait x.f()
      """,
      substructure: TryExprSyntax(
        expression: NowaitExprSyntax(
          expression: FunctionCallExprSyntax(
            calledExpression: MemberAccessExprSyntax(
              base: DeclReferenceExprSyntax(baseName: .identifier("x")),
              declName: DeclReferenceExprSyntax(baseName: .identifier("f"))
            ),
            leftParen: .leftParenToken(),
            arguments: [],
            rightParen: .rightParenToken()
          )
        )
      )
    )
  }

  func testNowaitBeforeSelfCall() {
    assertParse(
      """
      nowait self.foo()
      """,
      substructure: NowaitExprSyntax(
        expression: FunctionCallExprSyntax(
          calledExpression: MemberAccessExprSyntax(
            base: DeclReferenceExprSyntax(baseName: .keyword(.self)),
            declName: DeclReferenceExprSyntax(baseName: .identifier("foo"))
          ),
          leftParen: .leftParenToken(),
          arguments: [],
          rightParen: .rightParenToken()
        )
      )
    )
  }

  func testNowaitBeforeIdentifierCall() {
    assertParse(
      """
      nowait foo()
      """,
      substructure: NowaitExprSyntax(
        expression: FunctionCallExprSyntax(
          calledExpression: DeclReferenceExprSyntax(baseName: .identifier("foo")),
          leftParen: .leftParenToken(),
          arguments: [],
          rightParen: .rightParenToken()
        )
      )
    )
  }

  func testNowaitBeforeDollarIdentifierCall() {
    assertParse(
      """
      nowait $0.f()
      """,
      substructure: NowaitExprSyntax(
        expression: FunctionCallExprSyntax(
          calledExpression: MemberAccessExprSyntax(
            base: DeclReferenceExprSyntax(baseName: .dollarIdentifier("$0")),
            declName: DeclReferenceExprSyntax(baseName: .identifier("f"))
          ),
          leftParen: .leftParenToken(),
          arguments: [],
          rightParen: .rightParenToken()
        )
      )
    )
  }

  func testAwaitPrecedesNowait() {
    assertParse(
      """
      await nowait x.f()
      """,
      substructure: AwaitExprSyntax(
        expression: NowaitExprSyntax(
          expression: FunctionCallExprSyntax(
            calledExpression: MemberAccessExprSyntax(
              base: DeclReferenceExprSyntax(baseName: .identifier("x")),
              declName: DeclReferenceExprSyntax(baseName: .identifier("f"))
            ),
            leftParen: .leftParenToken(),
            arguments: [],
            rightParen: .rightParenToken()
          )
        )
      )
    )
  }

  func testNowaitRemainsUsableAsIdentifier() {
    assertParse(
      """
      let nowait = 1
      """
    )

    assertParse(
      """
      func nowait() {}
      """
    )

    assertParse(
      """
      nowait(x)
      """,
      substructure: FunctionCallExprSyntax(
        calledExpression: DeclReferenceExprSyntax(baseName: .identifier("nowait")),
        leftParen: .leftParenToken(),
        arguments: [LabeledExprSyntax(expression: DeclReferenceExprSyntax(baseName: .identifier("x")))],
        rightParen: .rightParenToken()
      )
    )

    assertParse(
      """
      x.nowait
      """
    )

    assertParse(
      """
      nowait = 2
      """
    )
  }

  func testNowaitLookaheadStaysSourceCompatible() {
    assertParse(
      "nowait(x)",
      substructure: FunctionCallExprSyntax(
        calledExpression: DeclReferenceExprSyntax(baseName: .identifier("nowait")),
        leftParen: .leftParenToken(),
        arguments: [LabeledExprSyntax(expression: DeclReferenceExprSyntax(baseName: .identifier("x")))],
        rightParen: .rightParenToken()
      )
    )
    assertParse("x.nowait(y)")
    assertParse(
      "nowait { }",
      substructure: FunctionCallExprSyntax(
        calledExpression: DeclReferenceExprSyntax(baseName: .identifier("nowait")),
        arguments: [],
        trailingClosure: ClosureExprSyntax(statements: [])
      )
    )
    assertParse("{ nowait in nowait }")
    assertParse("let nowait = 1")
    assertParse("nowait = 2")
    assertParse("foo(nowait)")
    assertParse(
      """
      nowait
      foo()
      """
    )
    assertParse("nowait.foo()")
    assertParse("nowait?.foo()")
    assertParse("nowait[0]")
    assertParse("nowait + 1")
    assertParse("nowait as Int")
  }

  func testNowaitFollowedByIdentifierOnNextLineIsNotAKeyword() {
    // Matches the C++ parser: 'nowait' followed by an identifier on the next
    // line is a reference to 'nowait' followed by a separate statement
    assertParse(
      """
      nowait
      logger.log()
      """,
      substructure: CodeBlockItemListSyntax([
        CodeBlockItemSyntax(item: .expr(ExprSyntax(DeclReferenceExprSyntax(baseName: .identifier("nowait"))))),
        CodeBlockItemSyntax(
          item: .expr(
            ExprSyntax(
              FunctionCallExprSyntax(
                calledExpression: MemberAccessExprSyntax(
                  base: DeclReferenceExprSyntax(baseName: .identifier("logger")),
                  declName: DeclReferenceExprSyntax(baseName: .identifier("log"))
                ),
                leftParen: .leftParenToken(),
                arguments: [],
                rightParen: .rightParenToken()
              )
            )
          )
        ),
      ])
    )
  }

  func testVariableNamedNowait() {
    assertParse(
      """
      var nowait = 1
      nowait = 2
      print(nowait)
      let value = nowait
      """
    )
  }

  func testNowaitBeforeTry() {
    // 'nowait' uses the standard contextual keyword disambiguation, so it is a
    // keyword before anything that can start an expression, e.g. 'try'
    assertParse(
      """
      nowait try x.f()
      """,
      substructure: NowaitExprSyntax(
        expression: TryExprSyntax(
          expression: FunctionCallExprSyntax(
            calledExpression: MemberAccessExprSyntax(
              base: DeclReferenceExprSyntax(baseName: .identifier("x")),
              declName: DeclReferenceExprSyntax(baseName: .identifier("f"))
            ),
            leftParen: .leftParenToken(),
            arguments: [],
            rightParen: .rightParenToken()
          )
        )
      )
    )
  }

  func testNowaitBeforeSuperAndSelfAndParenReceivers() {
    assertParse(
      """
      nowait super.foo()
      """,
      substructure: NowaitExprSyntax(
        expression: FunctionCallExprSyntax(
          calledExpression: MemberAccessExprSyntax(
            base: SuperExprSyntax(),
            declName: DeclReferenceExprSyntax(baseName: .identifier("foo"))
          ),
          leftParen: .leftParenToken(),
          arguments: [],
          rightParen: .rightParenToken()
        )
      )
    )

    assertParse(
      """
      nowait Self.bar()
      """,
      substructure: NowaitExprSyntax(
        expression: FunctionCallExprSyntax(
          calledExpression: MemberAccessExprSyntax(
            base: DeclReferenceExprSyntax(baseName: .keyword(.Self)),
            declName: DeclReferenceExprSyntax(baseName: .identifier("bar"))
          ),
          leftParen: .leftParenToken(),
          arguments: [],
          rightParen: .rightParenToken()
        )
      )
    )

    assertParse(
      """
      nowait (a ?? b).foo()
      """,
      substructure: NowaitExprSyntax(
        expression: FunctionCallExprSyntax(
          calledExpression: MemberAccessExprSyntax(
            base: TupleExprSyntax(
              leftParen: .leftParenToken(),
              elements: LabeledExprListSyntax([
                LabeledExprSyntax(
                  expression: SequenceExprSyntax(
                    elements: ExprListSyntax([
                      ExprSyntax(DeclReferenceExprSyntax(baseName: .identifier("a"))),
                      ExprSyntax(BinaryOperatorExprSyntax(operator: .binaryOperator("??"))),
                      ExprSyntax(DeclReferenceExprSyntax(baseName: .identifier("b"))),
                    ])
                  )
                )
              ]),
              rightParen: .rightParenToken()
            ),
            declName: DeclReferenceExprSyntax(baseName: .identifier("foo"))
          ),
          leftParen: .leftParenToken(),
          arguments: [],
          rightParen: .rightParenToken()
        )
      )
    )
  }

  func testFeatureDisabled() {
    assertParse(
      """
      nowait1️⃣ x.f()
      """,
      diagnostics: [
        DiagnosticSpec(
          message: "consecutive statements on a line must be separated by newline or ';'",
          fixIts: ["insert newline", "insert ';'"]
        )
      ],
      fixedSource: """
        nowait
        x.f()
        """,
      languageFeatures: []
    )
  }
}
