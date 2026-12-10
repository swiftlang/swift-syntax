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

// This test file has been translated from swift/test/Parse/operator_decl_designated_types.swift

import XCTest

// Designated types are no longer part of the language, so an operator
// declaration ends before the comma that would have introduced them.

final class OperatorDeclDesignatedTypesTests: ParserTestCase {
  func testOperatorDeclDesignatedTypes1() {
    assertParse(
      """
      precedencegroup LowPrecedence {
        associativity: right
      }
      """
    )
  }

  func testOperatorDeclDesignatedTypes2() {
    assertParse(
      """
      precedencegroup MediumPrecedence {
        associativity: left
        higherThan: LowPrecedence
      }
      """
    )
  }

  func testOperatorDeclDesignatedTypes3() {
    assertParse(
      """
      protocol PrefixMagicOperatorProtocol {
      }
      """
    )
  }

  func testOperatorDeclDesignatedTypes4() {
    assertParse(
      """
      protocol PostfixMagicOperatorProtocol {
      }
      """
    )
  }

  func testOperatorDeclDesignatedTypes5() {
    assertParse(
      """
      protocol InfixMagicOperatorProtocol {
      }
      """
    )
  }

  func testOperatorDeclDesignatedTypes6() {
    assertParse(
      """
      prefix operator ^^ : PrefixMagicOperatorProtocol
      infix operator  <*< : MediumPrecedence1️⃣, InfixMagicOperatorProtocol
      postfix operator ^^ : PostfixMagicOperatorProtocol
      """,
      diagnostics: [
        DiagnosticSpec(message: "unexpected code ', InfixMagicOperatorProtocol' in source file")
      ]
    )
  }

  func testOperatorDeclDesignatedTypes7() {
    assertParse(
      """
      infix operator ^*^
      prefix operator *^^
      postfix operator ^^*
      """
    )
  }

  func testOperatorDeclDesignatedTypes8() {
    assertParse(
      """
      infix operator **>> : UndeclaredPrecedence
      """
    )
  }

  func testOperatorDeclDesignatedTypes9() {
    assertParse(
      """
      infix operator **+> : MediumPrecedence1️⃣, UndeclaredProtocol
      """,
      diagnostics: [
        DiagnosticSpec(message: "unexpected code ', UndeclaredProtocol' in source file")
      ]
    )
  }

  func testOperatorDeclDesignatedTypes10() {
    assertParse(
      """
      prefix operator *+*> : MediumPrecedence
      """
    )
  }

  func testOperatorDeclDesignatedTypes11() {
    assertParse(
      """
      postfix operator ++*> : MediumPrecedence
      """
    )
  }

  func testOperatorDeclDesignatedTypes12() {
    assertParse(
      """
      prefix operator *++> : UndeclaredProtocol
      postfix operator +*+> : UndeclaredProtocol
      """
    )
  }

  func testOperatorDeclDesignatedTypes13() {
    assertParse(
      """
      struct Struct {}
      class Class {}
      infix operator *>*> : Struct
      infix operator >**> : Class
      """
    )
  }

  func testOperatorDeclDesignatedTypes14() {
    assertParse(
      """
      prefix operator **>> : Struct
      prefix operator *>*> : Class
      """
    )
  }

  func testOperatorDeclDesignatedTypes15() {
    assertParse(
      """
      postfix operator >*>* : Struct
      postfix operator >>** : Class
      """
    )
  }

  func testOperatorDeclDesignatedTypes16() {
    assertParse(
      """
      infix operator  <*<<< : MediumPrecedence1️⃣, &
      """,
      diagnostics: [
        DiagnosticSpec(message: "unexpected code ', &' in source file")
      ]
    )
  }

  func testOperatorDeclDesignatedTypes17() {
    assertParse(
      """
      infix operator **^^ : MediumPrecedence
      infix operator **^^ : InfixMagicOperatorProtocol
      """
    )
  }

  func testOperatorDeclDesignatedTypes18() {
    assertParse(
      """
      infix operator ^%*%^ : MediumPrecedence1️⃣, Struct, Class
      infix operator ^%*%% : Struct2️⃣, Class
      prefix operator %^*^^ : Struct3️⃣, Class
      postfix operator ^^*^% : Struct4️⃣, Class
      prefix operator %%*^^ : LowPrecedence5️⃣, Class
      postfix operator ^^*%% : MediumPrecedence6️⃣, Class
      """,
      diagnostics: [
        DiagnosticSpec(locationMarker: "1️⃣", message: "unexpected code ', Struct, Class' in source file"),
        DiagnosticSpec(locationMarker: "2️⃣", message: "unexpected code ', Class' in source file"),
        DiagnosticSpec(locationMarker: "3️⃣", message: "unexpected code ', Class' in source file"),
        DiagnosticSpec(locationMarker: "4️⃣", message: "unexpected code ', Class' in source file"),
        DiagnosticSpec(locationMarker: "5️⃣", message: "unexpected code ', Class' in source file"),
        DiagnosticSpec(locationMarker: "6️⃣", message: "unexpected code ', Class' in source file"),
      ]
    )
  }

  func testOperatorDeclDesignatedTypes19() {
    assertParse(
      """
      infix operator <*<>*> : AdditionPrecedence1️⃣,
      """,
      diagnostics: [
        DiagnosticSpec(message: "unexpected code ',' in source file")
      ]
    )
  }

}
