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

@_spi(ExperimentalLanguageFeatures) import SwiftParser
@_spi(ExperimentalLanguageFeatures) import SwiftSyntax
import XCTest

final class SingleYieldFunctionTests: ParserTestCase {
  override var languageFeatures: Parser.LanguageFeatures {
    [.singleYieldFunctions]
  }

  func testOwnedYield() {
    assertParse(
      """
      func owned() -> yield Klass { yield Klass() }
      """,
      substructure: YieldTypeSyntax(
        type: IdentifierTypeSyntax(name: .identifier("Klass"))
      )
    )
  }

  func testBorrowYield() {
    assertParse(
      """
      func borrowed() -> yield borrow Klass { yield k }
      """,
      substructure: YieldTypeSyntax(
        specifier: .keyword(.borrow),
        type: IdentifierTypeSyntax(name: .identifier("Klass"))
      )
    )
  }

  func testInoutYield() {
    assertParse(
      """
      mutating func mutable() -> yield inout Klass { yield &k }
      """,
      substructure: YieldTypeSyntax(
        specifier: .keyword(.inout),
        type: IdentifierTypeSyntax(name: .identifier("Klass"))
      )
    )
  }

  func testEffectsBeforeYield() {
    assertParse(
      """
      func asyncThrowing() async throws -> yield Klass { yield Klass() }
      """,
      substructure: YieldTypeSyntax(
        type: IdentifierTypeSyntax(name: .identifier("Klass"))
      )
    )
  }

  // With the feature enabled, `yield` in a type position always starts a yield
  // type, so a missing yielded type is a parse error.
  func testYieldMissingType() {
    assertParse(
      """
      func f() -> yield 1️⃣{}
      """,
      diagnostics: [
        DiagnosticSpec(message: "expected yielded type in yield type", fixIts: ["insert yielded type"])
      ],
      fixedSource: """
        func f() -> yield <#type#> {}
        """
    )
    assertParse(
      """
      let x: [yield1️⃣] = []
      """,
      diagnostics: [
        DiagnosticSpec(message: "expected yielded type in yield type", fixIts: ["insert yielded type"])
      ],
      fixedSource: """
        let x: [yield <#type#>] = []
        """
    )
  }

  // A type named `yield` must be escaped with backticks.
  func testEscapedYieldTypeName() {
    assertParse(
      """
      func returnsYieldType() -> `yield` { return `yield`() }
      """,
      substructure: ReturnClauseSyntax(
        type: IdentifierTypeSyntax(name: .identifier("`yield`"))
      )
    )
  }

  func testFunctionTypeYield() {
    assertParse(
      """
      let f: () -> yield borrow Klass
      """,
      substructure: FunctionTypeSyntax(
        parameters: [],
        returnClause: ReturnClauseSyntax(
          type: YieldTypeSyntax(
            specifier: .keyword(.borrow),
            type: IdentifierTypeSyntax(name: .identifier("Klass"))
          )
        )
      )
    )
  }

  // `yield T` is parsed in any type position. The type checker diagnoses it
  // outside the result of a function.
  func testYieldOutsideFunctionResult() {
    let yieldKlass = YieldTypeSyntax(
      type: IdentifierTypeSyntax(name: .identifier("Klass"))
    )
    assertParse(
      """
      let x: yield Klass
      """,
      substructure: yieldKlass
    )
    assertParse(
      """
      func f(x: yield Klass) {}
      """,
      substructure: yieldKlass
    )
    assertParse(
      """
      subscript(i: Int) -> yield Klass { yield k }
      """,
      substructure: yieldKlass
    )
    assertParse(
      """
      let c = { () -> yield Klass in k }
      """,
      substructure: yieldKlass
    )
    assertParse(
      """
      let a = Array<yield Klass>()
      """,
      substructure: yieldKlass
    )
  }

  func testYieldTypeRequiresFeature() {
    assertParse(
      """
      func owned() -> yield 1️⃣Klass { yield Klass() }
      """,
      diagnostics: [
        DiagnosticSpec(message: "unexpected code 'Klass' in function")
      ],
      languageFeatures: []
    )
  }
}
