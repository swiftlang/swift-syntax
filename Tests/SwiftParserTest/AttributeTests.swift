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

import SwiftDiagnostics
@_spi(ExperimentalLanguageFeatures) @_spi(RawSyntax) import SwiftParser
@_spi(ExperimentalLanguageFeatures) @_spi(RawSyntax) import SwiftSyntax
import SwiftSyntaxBuilder
import XCTest

final class AttributeTests: ParserTestCase {
  func testMissingArgumentToAttributeFollowedByComment() {
    // The attribute's name in the message does not include its trailing trivia.
    assertParse(
      """
      @_specialize1️⃣ // comment
      func foo() {
      }
      """,
      diagnostics: [
        DiagnosticSpec(message: "expected '()' in attribute", fixIts: ["insert '()'"]),
        DiagnosticSpec(
          message: "expected argument for '@_specialize' attribute",
          fixIts: ["insert attribute argument"]
        ),
      ],
      applyFixIts: ["insert '()'"],
      fixedSource: """
        @_specialize() // comment
        func foo() {
        }
        """
    )
  }

  func testMissingArgumentToAttribute() {
    assertParse(
      """
      @_specializeℹ️(1️⃣
      func 2️⃣foo() {
      }
      """,
      diagnostics: [
        DiagnosticSpec(
          message: "expected argument for '@_specialize' attribute",
          fixIts: ["insert attribute argument"]
        ),
        DiagnosticSpec(
          message: "expected ')' to end attribute",
          notes: [NoteSpec(message: "to match this opening '('")],
          fixIts: ["insert ')'"]
        ),
      ],
      fixedSource: """
        @_specialize()
        func foo() {
        }
        """
    )

    assertParse(
      """
      @specializedℹ️(1️⃣
      func 2️⃣foo() {
      }
      """,
      diagnostics: [
        DiagnosticSpec(
          message: "expected argument for '@specialized' attribute",
          fixIts: ["insert attribute argument"]
        ),
        DiagnosticSpec(
          message: "expected ')' to end attribute",
          notes: [NoteSpec(message: "to match this opening '('")],
          fixIts: ["insert ')'"]
        ),
      ],
      fixedSource: """
        @specialized(where <#type#> == <#type#>)
        func foo() {
        }
        """
    )
  }

  func testMissingGenericTypeToAttribute() {
    assertParse(
      """
      @differentiableℹ️(reverse wrt1️⃣,where T2️⃣
      func podcastPlaybackSpeed() {
      }
      """,
      diagnostics: [
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "expected ':' and arguments in differentiability argument",
          fixIts: ["insert ':' and arguments"]
        ),
        DiagnosticSpec(
          locationMarker: "2️⃣",
          message: "expected ':' or '==' to indicate a conformance or same-type requirement"
        ),
        DiagnosticSpec(
          locationMarker: "2️⃣",
          message: "expected ')' to end attribute",
          notes: [NoteSpec(message: "to match this opening '('")],
          fixIts: ["insert ')'"]
        ),
      ],
      fixedSource: """
        @differentiable(reverse wrt: <#identifier#>,where T)
        func podcastPlaybackSpeed() {
        }
        """
    )
  }

  func testSpecializeAttribute() {
    assertParse(
      """
      @_specialize(where @_noMetdata T : _BridgeObject)
      func foo(_ t: T) {}
      """
    )

    assertParse(
      """
      @_specialize(where @_noMetdata T : _TrivialStride(64))
      func foo(_ t: T) {}
      """
    )
    assertParse(
      """
      @specialized(where T : Int)
      func foo(_ t: T) {}
      """
    )
    assertParse(
      """
      @specialized(exported: true, where T == Int)
      func foo(_ t: T) {}
      """,
      languageFeatures: [.extendedSpecializedAttribute]
    )
    // Only the 'exported' label is accepted before the 'where' clause.
    assertParse(
      """
      @specialized(1️⃣kind: full, 2️⃣where T == Int)
      func foo(_ t: T) {}
      """,
      diagnostics: [
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "expected 'where' in 'where' clause",
          fixIts: ["insert 'where'"]
        ),
        DiagnosticSpec(
          locationMarker: "2️⃣",
          message: "expected left-hand type, '==', and right-hand type in same type requirement",
          fixIts: ["insert left-hand type, '==', and right-hand type"]
        ),
        DiagnosticSpec(
          locationMarker: "2️⃣",
          message: "unexpected code 'where T == Int' in attribute"
        ),
      ],
      fixedSource: """
        @specialized(where kind: full, <#type#> == <#type#>where T == Int)
        func foo(_ t: T) {}
        """,
      languageFeatures: [.extendedSpecializedAttribute]
    )
  }

  func testMissingClosingParenToAttribute() {
    assertParse(
      """
      @_specializeℹ️(1️⃣e
      func foo() {}
      """,
      diagnostics: [
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "expected argument for '@_specialize' attribute",
          fixIts: ["insert attribute argument"]
        ),
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "expected ')' to end attribute",
          notes: [NoteSpec(message: "to match this opening '('")],
          fixIts: ["insert ')'"]
        ),
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "unexpected code 'e' in function"
        ),
      ],
      fixedSource: """
        @_specialize()e
        func foo() {}
        """
    )
  }

  func testMultipleInvalidSpecializeParams() {
    assertParse(
      """
      @_specialize(1️⃣e, exported)2️⃣
      func foo() {}
      """,
      diagnostics: [
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "expected argument for '@_specialize' attribute",
          fixIts: ["insert attribute argument"]
        ),
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "unexpected code 'e, exported' in attribute"
        ),
      ],
      fixedSource: """
        @_specialize(e, exported)
        func foo() {}
        """
    )
  }

  func testSpecializeExportedNotBoolean() {
    assertParse(
      """
      @_specialize(exported: 1️⃣yes, where T == Int)
      func foo<T>(_ t: T) {}
      """,
      diagnostics: [
        DiagnosticSpec(message: "expected 'true' or 'false' after 'exported:'")
      ]
    )
  }

  func testSpecializeWithAvailability() {
    assertParse(
      """
      @_specialize(exported: true, kind: full, availability: iOS, introduced: 15.4; where T == Swift.Int)
      public func specializeWithAvailability<T>(_ t: T) { }
      """
    )
  }

  func testObjCAttribute() {
    assertParse(
      """
      @objc(zeroArg)
      class A { }

      @objc(:::x::)
      func f(_: Int, _: Int, _: Int, _: Int, _: Int) { }
      """
    )

    assertParse(
      """
      @objc(_:)
      func f(_: Int)
      """
    )
  }

  func testObjCAttributeNewlineParen() {
    assertParse(
      """
      @objc
      1️⃣(foo) func foo()
      """,
      diagnostics: [
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "unexpected code '(foo)' in function"
        )
      ]
    )
  }

  func testRethrowsAttribute() {
    assertParse(
      """
      @1️⃣rethrows
      protocol P { }
      """,
      substructure: TokenSyntax.identifier("rethrows"),
      substructureAfterMarker: "1️⃣"
    )
  }

  func testAutoclosureAttribute() {
    assertParse(
      """
      func f(in: @autoclosure () -> Int) { }
      func g(in: @autoclosure @escaping () -> Int) { }
      """
    )
  }

  func testDifferentiableAttribute() {
    assertParse(
      """
      func f(in: @differentiable(reverse) (Int) -> Int) { }
      """
    )
  }

  func testMalformedDerivativeAttributeArguments() {
    // Like the C++ parser, one error for the first thing that is wrong.
    assertParse(
      """
      @derivative(of: 1️⃣3)
      func f() {}
      """,
      diagnostics: [DiagnosticSpec(message: "expected an original function name")]
    )
    assertParse(
      """
      @derivative(of: foo,1️⃣)
      func f() {}
      """,
      diagnostics: [DiagnosticSpec(message: "unexpected ',' separator", fixIts: ["remove ','"])],
      fixedSource: """
        @derivative(of: foo)
        func f() {}
        """
    )
    assertParse(
      """
      @transpose(of: foo, 1️⃣blah)
      func f() {}
      """,
      diagnostics: [DiagnosticSpec(message: "expected label 'wrt:' in '@transpose' attribute")]
    )
    assertParse(
      """
      @derivative(of: foo1️⃣ wrt: x)
      func f() {}
      """,
      diagnostics: [DiagnosticSpec(message: "expected ',' separator")]
    )
    assertParse(
      """
      @transpose(of: Swift.Float.+1️⃣.a)
      func f() {}
      """,
      diagnostics: [DiagnosticSpec(message: "expected ',' separator")]
    )
    assertParse(
      """
      @derivative(of: foo, wrt: x1️⃣, blah)
      func f() {}
      """,
      diagnostics: [DiagnosticSpec(message: "expected ')' in 'derivative' attribute")]
    )
  }

  func testBareDifferentiableDeclAttribute() {
    // Deprecated, but accepted: it means '@differentiable(reverse)'.
    assertParse(
      """
      @differentiable
      func f(_ x: Float) -> Float { x }
      """
    )
  }

  func testDifferentiableAttributeExpectedWrtOrWhere() {
    assertParse(
      """
      @differentiable(reverse, 1️⃣3)
      func f(_ x: Float) -> Float { x }
      """,
      diagnostics: [
        DiagnosticSpec(message: "expected 'wrt:' or 'where' in '@differentiable' attribute")
      ]
    )
    assertParse(
      """
      @differentiable(reverse, wrt: x, 1️⃣y)
      func f(_ x: Float, _ y: Float) -> Float { x }
      """,
      diagnostics: [
        DiagnosticSpec(message: "expected 'wrt:' or 'where' in '@differentiable' attribute")
      ]
    )
    // A missing 'wrt:' argument is what is wrong here, not what follows it.
    assertParse(
      """
      @differentiable(reverse, wrt: 1️⃣2️⃣-1)
      func f(_ x: Float) -> Float { x }
      """,
      diagnostics: [
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "expected arguments in differentiability argument",
          fixIts: ["insert arguments"]
        ),
        DiagnosticSpec(locationMarker: "2️⃣", message: "unexpected code '-1' in attribute"),
      ],
      fixedSource: """
        @differentiable(reverse, wrt: <#identifier#>-1)
        func f(_ x: Float) -> Float { x }
        """
    )
    assertParse(
      """
      @differentiable(reverse, 1️⃣jvp: foo, vjp: foo)
      func f(_ x: Float) -> Float { x }
      """,
      diagnostics: [
        DiagnosticSpec(message: "expected 'wrt:' or 'where' in '@differentiable' attribute")
      ]
    )
  }

  func testBareDifferentiableTypeAttribute() {
    assertParse(
      """
      let a: @differentiable (Int) -> Int
      func f(in: @differentiable (Int) -> Int) { }
      let b: @differentiable(reverse) (Int) -> Int
      let h: @differentiable (Float, Float) -> Float
      """
    )
  }

  func testDifferentiableTypeAttributeWithWrt() {
    // Like the C++ parser, '(reverse, wrt: a)' is not parsed as the arguments of
    // a '@differentiable' type attribute; it is the parameter list of a function type.
    assertParse(
      """
      func f3️⃣(in: @differentiable(reverse, wrt: a)1️⃣ 2️⃣(Int) -> Int) { }
      """,
      diagnostics: [
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "expected ')' to end parameter clause",
          notes: [NoteSpec(locationMarker: "3️⃣", message: "to match this opening '('")],
          fixIts: ["insert ')'"]
        ),
        DiagnosticSpec(locationMarker: "2️⃣", message: "unexpected code '(Int) -> Int)' in function"),
      ],
      fixedSource: "func f(in: @differentiable(reverse, wrt: a)) (Int) -> Int) { }"
    )
  }

  func testQualifiedAttribute() {
    assertParse(
      """
      @_Concurrency.MainActor(unsafe) public struct Image : SwiftUI.View {}
      """
    )
  }

  func testDerivativeAttribute() {
    assertParse(
      """
      @inlinable
      @differentiable(reverse, wrt: self)
      public func differentiableMap<Result: Differentiable>(
        _ body: @differentiable(reverse) (Element) -> Result
      ) -> [Result] {
        map(body)
      }
      """
    )

    assertParse(
      """
      @inlinable
      @differentiable(reverse, wrt: (self, initialResult))
      public func differentiableReduce<Result: Differentiable>(
        _ initialResult: Result,
        _ nextPartialResult: @differentiable(reverse) (Result, Element) -> Result
      ) -> Result {
        reduce(initialResult, nextPartialResult)
      }
      """
    )

    assertParse(
      """
      @inlinable
      @derivative(of: differentiableReduce)
      internal func _vjpDifferentiableReduce<Result: Differentiable>(
        _ initialResult: Result,
        _ nextPartialResult: @differentiable(reverse) (Result, Element) -> Result
      ) -> (
        value: Result,
        pullback: (Result.TangentVector)
          -> (Array.TangentVector, Result.TangentVector)
      ) {}
      """
    )

    assertParse(
      """
      @derivative(of: 1️⃣Self.other)
      func foo() {}
      """,
      substructure: Syntax(TokenSyntax.keyword(.Self)),
      substructureAfterMarker: "1️⃣"
    )

    assertParse(
      """
      @derivative(of: Foo.1️⃣Self.other)
      func foo() {}
      """,
      substructure: Syntax(TokenSyntax.identifier("Self")),
      substructureAfterMarker: "1️⃣"
    )
  }

  func testTransposeAttribute() {
    assertParse(
      """
      @transpose(of: S.instanceMethod, wrt: self)
      static func transposeInstanceMethodWrtSelf(_ other: S, t: S) -> S {
        other + t
      }
      """
    )

    assertParse(
      """
      @transpose(of: +)
      func addTranspose(_ v: Float) -> (Float, Float) {
        return (v, v)
      }
      """
    )

    assertParse(
      """
      @transpose(of: -, wrt: (0, 1))
      func subtractTranspose(_ v: Float) -> (Float, Float) {
        return (v, -v)
      }
      """
    )

    assertParse(
      """
      @transpose(of: Float.-, wrt: (0, 1))
      func subtractTranspose(_ v: Float) -> (Float, Float) {
        return (v, -v)
      }
      """
    )
  }

  func testImplementsAttribute() {
    assertParse(
      """
      @_implements(P, f0())
      func g0() -> Int {
        return 10
      }

      @_implements(P, f(x:y:))
      func g(x:Int, y:Int) -> Int {
        return 5
      }

      @_implements(Q, f(x:y:))
      func h(x:Int, y:Int) -> Int {
        return 6
      }

      @_implements(Equatable, ==(_:_:))
      public static func isEqual(_ lhs: S, _ rhs: S) -> Bool {
        return false
      }
      """
    )
  }

  func testImplementsAttributeBaseType() {
    let cases: [UInt: String] = [
      // Identifiers and member types
      #line: "X<T>",
      #line: "X.Y",
      #line: "X.Y<T>",

      // Metatypes
      #line: "X.Type",
      #line: "X.Protocol",

      // Sugared optionals
      #line: "X?",
      #line: "X!",

      // Sugared collections
      #line: "[X]",
      #line: "[X : Y]",

      // Tuples and paren type
      #line: "()",
      #line: "(X)",
      #line: "(X, X)",

      // Keywords
      #line: "Any",
      #line: "Self",

      // Protocol compositions
      #line: "X & Y",
      #line: "any X & Y",

      // Functions
      #line: "(X) -> Y",
    ]

    for (line, baseType) in cases {
      var parser = Parser(baseType)

      assertParse(
        "@_implements(1️⃣\(baseType), f())",
        { AttributeSyntax.parse(from: &$0) },
        substructure: TypeSyntax.parse(from: &parser),
        substructureAfterMarker: "1️⃣",
        line: line
      )
    }
  }

  func testSemanticsAttribute() {
    assertParse(
      """
      @_semantics("constant_evaluable")
      func testRecursion(_ a: Int) -> Int {
        return a <= 0 ? 0 : testRecursion(a-1)
      }

      @_semantics("test_driver")
      internal func interpretRecursion() -> Int {
        return testRecursion(10)
      }
      """
    )
  }

  func testMissingDeclarationAfterAttributes() {
    assertParse(
      "@resultBuilder1️⃣",
      diagnostics: [DiagnosticSpec(message: "expected declaration after attribute", fixIts: ["insert declaration"])],
      fixedSource: """
        @resultBuilder <#declaration#>
        """
    )
  }

  func testObjcImplementationAttribute() {
    assertParse(
      """
      @_objcImplementation extension MyClass {
        func fn() {}
      }
      @_objcImplementation(Category) extension MyClass {
        func fn2() {}
      }
      """
    )
  }

  func testSpiAttributeWithoutParameter() {
    assertParse(
      "@_spi() class Foo {}"
    )
  }

  func testSpiAttributeWithUnderscore() {
    assertParse(
      "@_spi(_) class Foo {}"
    )
    assertParse(
      "@_spi(_) import Foo"
    )
  }

  func testSilgenName() {
    assertParse(
      """
      @_silgen_name("testExclusivityBogusPC")
      private static func _testExclusivityBogusPC()
      """
    )

    assertParse(
      """
      @_silgen_name("") func foo() {}
      """
    )

    assertParse(
      """
      @_silgen_name("foo") var global: Int
      """
    )

    assertParse(
      """
      @_silgen_name(raw: "foo") var global: Int
      """
    )
  }

  func testBackDeployed() {
    assertParse(
      """
      @backDeployed(before: macOS 12.0)
      struct Foo {}
      """
    )

    assertParse(
      """
      @backDeployed(before: macos 12.0, iOS 15.0)
      struct Foo {}
      """
    )

    assertParse(
      """
      @available(macOS 11.0, *)
      @backDeployed(before: _macOS12_1)
      public func backDeployTopLevelFunc2() -> Int { return 48 }
      """
    )

    // The compiler accepts '*' in place of a platform name, with or without a
    // version, and warns that it has no effect.
    assertParse(
      """
      @backDeployed(before: macOS 12.0, *)
      struct Foo {}
      """
    )

    assertParse(
      """
      @backDeployed(before: macOS 12.0, * 9.0)
      struct Foo {}
      """
    )

    assertParse(
      """
      @backDeployed(before: *, iOS 15.0)
      struct Foo {}
      """
    )

    // Legacy spelling @_backDeploy(before:)
    assertParse(
      """
      @_backDeploy(before: macOS 12.0)
      struct Foo {}
      """
    )

    assertParse(
      """
      @_backDeploy(before: macOS 12.0, *)
      struct Foo {}
      """
    )

    assertParse(
      """
      @_backDeploy(before: macos 12.0, iOS 15.0)
      struct Foo {}
      """
    )

    assertParse(
      """
      @available(macOS 11.0, *)
      @_backDeploy(before: _macOS12_1)
      public func backDeployTopLevelFunc2() -> Int { return 48 }
      """
    )
  }

  func testExpose() {
    assertParse(
      """
      @_expose(Cxx) func foo() {}
      """
    )

    assertParse(
      """
      @_expose(Cplusplus) func foo() {}
      """
    )

    assertParse(
      """
      @_expose(!Cxx) func foo() {}
      """
    )

    assertParse(
      """
      @_expose(Cxx, "baz") func foo() {}
      """
    )
  }

  func testOriginallyDefinedIn() {
    assertParse(
      """
      @_originallyDefinedIn(module: "ToasterKit", macOS 10.15)
      struct Vehicle {}
      """
    )

    assertParse(
      """
      @_originallyDefinedIn(module: "ToasterKit", macOS 10.15, iOS 13)
      struct Vehicle {}
      """
    )

    assertParse(
      """
      @_originallyDefinedIn(module: "ToasterKit", _iOS13Aligned)
      struct Vehicle {}
      """
    )
  }

  func testUnavailableFromAsync() {
    assertParse(
      """
      @_unavailableFromAsync
      func foo() {}
      """
    )

    assertParse(
      """
      @_unavailableFromAsync(message: "abc")
      func foo() {}
      """
    )

    assertParse(
      """
      @_unavailableFromAsync(nope: "abc")
      func foo() {}
      """
    )

    assertParse(
      """
      @_unavailableFromAsync(message1️⃣= "abc")
      func foo() {}
      """,
      diagnostics: [
        DiagnosticSpec(message: "'=' must have consistent whitespace on both sides", fixIts: ["insert whitespace"])
      ],
      fixedSource: """
        @_unavailableFromAsync(message = "abc")
        func foo() {}
        """
    )

    assertParse(
      """
      @_unavailableFromAsync(message: abc)
      func foo() {}
      """
    )
  }

  func testEffects() {
    assertParse(
      """
      @_effects(notEscaping self.value**)
      func foo() {}
      """
    )

    assertParse(
      """
      @_effects(escaping self.value**.class*.value** => return.value**)
      func foo() {}
      """
    )
  }

  func testEscapingOnClosureType() {
    assertParse(
      "func foo(closure: @escaping () -> Void) {}"
    )
  }

  func testNonSendable() {
    assertParse(
      """
      @_nonSendable
      class NonSendableType {
      }
      """
    )
  }

  func testDocumentationAttribute() {
    assertParse("@_documentation(visibility: internal) @_exported import A")
    assertParse("@_documentation(visibility: package) @objc final public class Klass {}")
    assertParse("@_documentation(metadata: cool_stuff) public class SomeClass {}")
    assertParse(#"@_documentation(metadata: "this is a longer string") public class OtherClass {}"#)
    assertParse(
      #"@_documentation(visibility: internal, metadata: "this is a longer string") public class OtherClass {}"#
    )
  }

  func testSendable() {
    assertParse("func takeRepeater(_ f: @MainActor @Sendable @escaping () -> Int) {}")
    assertParse("takeRepesater { @MainActor @Sendable () -> Int in 0 }")
  }

  func testLexicalLifetimes() {
    assertParse(
      """
      @_lexicalLifetimes
      func lexy(_ c: C) {}
      """
    )
  }

  func testImportAttributes() {
    assertParse(
      """
      import A
      @_implementationOnly import B
      public import C
      package import D
      internal import E
      fileprivate import F
      private import G
      """
    )
  }

  func testMacroRoleNames() {
    assertParse(
      """
      @attached(member, names: named(1️⃣deinit))
      macro m()
      """,
      substructure: DeclReferenceExprSyntax(baseName: .keyword(.`deinit`)),
      substructureAfterMarker: "1️⃣"
    )

    assertParse(
      """
      @attached(member, names: named(1️⃣init))
      macro m()
      """,
      substructure: DeclReferenceExprSyntax(baseName: .keyword(.`init`)),
      substructureAfterMarker: "1️⃣"
    )

    assertParse(
      """
      @attached(member, names: named(1️⃣init(a:b:)))
      macro m()
      """,
      substructure: DeclReferenceExprSyntax(
        baseName: .keyword(.`init`),
        argumentNames: DeclNameArgumentsSyntax(
          arguments: [
            DeclNameArgumentSyntax(name: .identifier("a")),
            DeclNameArgumentSyntax(name: .identifier("b")),
          ]
        )
      ),
      substructureAfterMarker: "1️⃣"
    )

    assertParse(
      """
      @attached(member, names: named(1️⃣subscript))
      macro m()
      """,
      substructure: DeclReferenceExprSyntax(baseName: .keyword(.`subscript`)),
      substructureAfterMarker: "1️⃣"
    )

    assertParse(
      """
      @attached(declaration, names: named(1️⃣subscript(a:b:)))
      macro m()
      """,
      substructure: DeclReferenceExprSyntax(
        baseName: .keyword(.`subscript`),
        argumentNames: DeclNameArgumentsSyntax(
          arguments: [
            DeclNameArgumentSyntax(name: .identifier("a")),
            DeclNameArgumentSyntax(name: .identifier("b")),
          ]
        )
      ),
      substructureAfterMarker: "1️⃣"
    )

    assertParse(
      """
      @freestanding(declaration, names: named(1️⃣deinit))
      macro m()
      """,
      substructure: DeclReferenceExprSyntax(baseName: .keyword(.`deinit`)),
      substructureAfterMarker: "1️⃣"
    )

    assertParse(
      """
      @freestanding(declaration, names: named(1️⃣init))
      macro m()
      """,
      substructure: DeclReferenceExprSyntax(baseName: .keyword(.`init`)),
      substructureAfterMarker: "1️⃣"
    )

    assertParse(
      """
      @freestanding(declaration, names: named(1️⃣init(a:b:)))
      macro m()
      """,
      substructure: DeclReferenceExprSyntax(
        baseName: .keyword(.`init`),
        argumentNames: DeclNameArgumentsSyntax(
          arguments: [
            DeclNameArgumentSyntax(name: .identifier("a")),
            DeclNameArgumentSyntax(name: .identifier("b")),
          ]
        )
      ),
      substructureAfterMarker: "1️⃣"
    )

    assertParse(
      """
      @freestanding(member, names: named(1️⃣subscript))
      macro m()
      """,
      substructure: DeclReferenceExprSyntax(baseName: .keyword(.`subscript`)),
      substructureAfterMarker: "1️⃣"
    )

    assertParse(
      """
      @freestanding(member, names: named(1️⃣subscript(a:b:)))
      macro m()
      """,
      substructure: DeclReferenceExprSyntax(
        baseName: .keyword(.`subscript`),
        argumentNames: DeclNameArgumentsSyntax(
          arguments: [
            DeclNameArgumentSyntax(name: .identifier("a")),
            DeclNameArgumentSyntax(name: .identifier("b")),
          ]
        )
      ),
      substructureAfterMarker: "1️⃣"
    )

    assertParse(
      """
      @attached(member, names: named(1️⃣`class`))
      macro m()
      """,
      substructure: DeclReferenceExprSyntax(baseName: .identifier("`class`")),
      substructureAfterMarker: "1️⃣"
    )

    assertParse(
      """
      @attached4️⃣(member, names: named(1️⃣class2️⃣))
      macro m()3️⃣
      """,
      diagnostics: [
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "expected value and ')' to end function call",
          fixIts: ["insert value and ')'"]
        ),
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "expected ')' to end attribute",
          notes: [
            NoteSpec(
              locationMarker: "4️⃣",
              message: "to match this opening '('"
            )
          ],
          fixIts: ["insert ')'"]
        ),
        DiagnosticSpec(
          locationMarker: "2️⃣",
          message: "expected identifier and member block in class",
          fixIts: ["insert identifier and member block"]
        ),
        DiagnosticSpec(
          locationMarker: "2️⃣",
          message: "unexpected code '))' in source file"
        ),
      ],
      fixedSource: """
        @attached(member, names: named(<#expression#>)) class <#identifier#> {
        }))
        macro m()
        """
    )
  }

  func testAttachedExtensionAttribute() {
    assertParse(
      """
      @attached(extension)
      macro m()
      """
    )

    assertParse(
      """
      @attached(extension, names: named(test))
      macro m()
      """
    )
  }

  func testConventionAttributeInArrayType() {
    assertParse(
      """
      _ = [@convention(c, cType: "int (*)(int)") (Int32) -> Int32]()
      """,
      substructure: LabeledExprListSyntax([
        LabeledExprSyntax(
          expression: DeclReferenceExprSyntax(baseName: .identifier("c")),
          trailingComma: .commaToken()
        ),
        LabeledExprSyntax(label: "cType", expression: StringLiteralExprSyntax(content: "int (*)(int)")),
      ])
    )
  }

  func testIsolatedTypeAttribute() {
    assertParse(
      """
      var fn: @isolated(any) () -> ()
      """
    )

    // We don't validate the kind in the parser
    assertParse(
      """
      var fn: @isolated(sdfhsdfi) () -> ()
      """
    )

    // Check that this combines correctly with other attributs.
    // This is not a valid combination, but we don't validate that here.
    assertParse(
      """
      var fn: @isolated(any) @convention(swift) () -> ()
      """
    )
    assertParse(
      """
      var fn: @convention(swift) @isolated(any) () -> ()
      """
    )

    // Test that lookahead correctly skips the argument clause.
    assertParse(
      """
      var array = [@isolated(any) @convention(swift) () -> ()]()
      """
    )
    assertParse(
      """
      var array = [@convention(swift) @isolated(any) () -> ()]()
      """
    )
  }

  func testABIAttribute() {
    func abiAttr(_ provider: ABIAttributeArgumentsSyntax.Provider) -> AttributeListSyntax.Element {
      return .attribute(
        AttributeSyntax(
          attributeName: TypeSyntax("abi"),
          leftParen: .leftParenToken(),
          arguments: .abiArguments(
            ABIAttributeArgumentsSyntax(
              provider: provider
            )
          ),
          rightParen: .rightParenToken()
        )
      )
    }

    assertParse(
      """
      @abi(func fn() -> Int)
      func fn1() -> Int { }
      """,
      substructure: FunctionDeclSyntax(
        attributes: [
          abiAttr(
            .function(
              FunctionDeclSyntax(
                name: "fn",
                signature: FunctionSignatureSyntax(
                  parameterClause: FunctionParameterClauseSyntax {},
                  returnClause: ReturnClauseSyntax(type: TypeSyntax("Int"))
                ),
                body: nil
              )
            )
          )
        ],
        name: "fn1",
        signature: FunctionSignatureSyntax(
          parameterClause: FunctionParameterClauseSyntax {},
          returnClause: ReturnClauseSyntax(type: TypeSyntax("Int"))
        )
      ) {}
    )

    assertParse(
      """
      @abi(associatedtype AssocTy)
      associatedtype AssocTy
      """
    )
    assertParse(
      """
      @abi(deinit)
      deinit {}
      """
    )
    assertParse(
      """
      enum EnumCaseDeclNotParsedAtTopLevel {
        @abi(case someCase)
        case someCase
      }
      """
    )
    assertParse(
      """
      @abi(func fn())
      func fn()
      """
    )
    assertParse(
      """
      @abi(init())
      init() {}
      """
    )
    assertParse(
      """
      @abi(subscript(i: Int) -> Element)
      subscript(i: Int) -> Element {}
      """
    )
    assertParse(
      """
      @abi(typealias Typealias = @escaping () -> Void)
      typealias Typealias = () -> Void
      """
    )
    assertParse(
      """
      @abi(let c1, c2)
      let c1, c2
      """
    )
    assertParse(
      """
      @abi(var v1, v2)
      var v1, v2
      """
    )

    assertParse(
      """
      @abi(1️⃣<#fnord#>)
      func placeholder() {}
      """,
      substructure: abiAttr(
        .missing(
          MissingDeclSyntax(placeholder: .identifier("<#fnord#>"))
        )
      ),
      diagnostics: [
        DiagnosticSpec(locationMarker: "1️⃣", message: "editor placeholder in source file")
      ]
    )

    assertParse(
      """
      @abi(1️⃣import Fnord)
      func invalidDecl() {}
      """,
      substructure: abiAttr(
        .missing(
          MissingDeclSyntax(
            [
              Syntax(
                ImportDeclSyntax(
                  path: [ImportPathComponentSyntax(name: "Fnord")]
                )
              )
            ],
            placeholder: .identifier("<#declaration#>", presence: .missing)
          )
        )
      ),
      diagnostics: [
        DiagnosticSpec(locationMarker: "1️⃣", message: "import is not permitted as ABI-providing declaration")
      ]
    )

    //
    // Invalid, but diagnosed in the compiler
    //

    assertParse(
      """
      @abi(associatedtype AssocTy = T)
      associatedtype AssocTy
      """
    )
    assertParse(
      """
      @abi(deinit {})
      deinit {}
      """
    )
    assertParse(
      """
      enum EnumCaseDeclNotParsedAtTopLevel {
        @abi(case someCase = 42)
        case someCase
      }
      """
    )
    assertParse(
      """
      @abi(func fn() {})
      func fn()
      """
    )
    assertParse(
      """
      @abi(init() {})
      init() {}
      """
    )
    assertParse(
      """
      @abi(subscript(i: Int) -> Element { get {} set {} })
      subscript(i: Int) -> Element {}
      """
    )
    assertParse(
      """
      @abi(let c1 = 1, c2 = 2)
      let c1, c2
      """
    )
    assertParse(
      """
      @abi(var v1 = 1, v2 = 2)
      var v1, v2
      """
    )
    assertParse(
      """
      @abi(var v3 { get {} set {} })
      var v3
      """
    )

    //
    // Invalid and diagnosed here
    //

    assertParse(
      """
      @abi(var 1️⃣)
      var v1
      """,
      diagnostics: [
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "expected pattern in variable",
          fixIts: ["insert pattern"]
        )
      ],
      fixedSource: """
        @abi(var <#pattern#>)
        var v1
        """
    )
    assertParse(
      """
      @abi3️⃣(var v22️⃣
      var v2
      """,
      diagnostics: [
        DiagnosticSpec(
          locationMarker: "2️⃣",
          message: "expected ')' to end attribute",
          notes: [
            NoteSpec(
              locationMarker: "3️⃣",
              message: "to match this opening '('"
            )
          ],
          fixIts: ["insert ')'"]
        )
      ],
      fixedSource: """
        @abi(var v2)
        var v2
        """
    )
    assertParse(
      """
      @abi(4️⃣)
      func fn2() {}
      """,
      diagnostics: [
        DiagnosticSpec(
          locationMarker: "4️⃣",
          message: "expected argument for '@abi' attribute",
          fixIts: ["insert attribute argument"]
        )
      ],
      // It'd be better to have a custom fix-it with a copy of the declaration it's attached to.
      fixedSource: """
        @abi(<#declaration#>)
        func fn2() {}
        """
    )
    assertParse(
      """
      @abi5️⃣
      func fn3() {}
      """,
      diagnostics: [
        DiagnosticSpec(
          locationMarker: "5️⃣",
          message: "expected '(', ABI-providing declaration, and ')' in attribute",
          fixIts: ["insert '(', ABI-providing declaration, and ')'"]
        )
      ],
      fixedSource: """
        @abi(<#declaration#>)
        func fn3() {}
        """
    )
    assertParse(
      """
      @abi6️⃣ func fn4_abi()7️⃣)
      func fn4() {}
      """,
      diagnostics: [
        // Suboptimal diagnostics, but we'd need to be able to scan past an entire decl in lookahead to do better.
        DiagnosticSpec(
          locationMarker: "6️⃣",
          message: "expected '(', ABI-providing declaration, and ')' in attribute",
          fixIts: ["insert '(', ABI-providing declaration, and ')'"]
        ),
        DiagnosticSpec(
          locationMarker: "7️⃣",
          message: "unexpected code ')' in source file"
        ),
      ],
      fixedSource: """
        @abi(<#declaration#>) func fn4_abi())
        func fn4() {}
        """
    )

    // `#if` is banned inside an `@abi` attribute.
    // The code that generates feature checks in module interfaces could easily fail in ways that would generate this
    // syntax, so we want to make sure we give a good diagnostic.

    assertParse(
      """
      @abi(
        1️⃣#if $TypedThrows
        func _fn<E: Error>() throws(E)
        #endif
      )
      func fn<E: Error>() throws(E) {}
      """,
      diagnostics: [
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "conditional compilation not permitted in ABI-providing declaration",
          highlight: """

              #if $TypedThrows
              #endif
            """,
          fixIts: ["remove '#if $TypedThrows' and '#endif'"]
        )
      ],
      fixedSource: """
        @abi(
          func _fn<E: Error>() throws(E)
        )
        func fn<E: Error>() throws(E) {}
        """
    )
  }

  func testSectionAttribute() {
    func sectionAttr(_ section: SectionAttributeArgumentSyntax.Section) -> AttributeListSyntax.Element {
      return .attribute(
        AttributeSyntax(
          attributeName: TypeSyntax("section"),
          leftParen: .leftParenToken(),
          arguments: .sectionArguments(
            SectionAttributeArgumentSyntax(section: section)
          ),
          rightParen: .rightParenToken()
        )
      )
    }

    assertParse(
      """
      @section(default)
      let x = 42
      """,
      substructure: sectionAttr(.defaultKeyword(.keyword(.default)))
    )

    assertParse(
      """
      @section("__DATA,__mysection")
      let x = 42
      """,
      substructure: sectionAttr(
        .expression(ExprSyntax(StringLiteralExprSyntax(content: "__DATA,__mysection")))
      )
    )

    assertParse(
      """
      @section(sectionName)
      let x = 42
      """,
      substructure: sectionAttr(.expression(ExprSyntax(DeclReferenceExprSyntax(baseName: "sectionName"))))
    )

    // An arbitrary expression is accepted in the syntax tree; whether it is a
    // valid section is diagnosed in the compiler.
    assertParse(
      """
      @section(1 + 2)
      let x = 42
      """
    )

    assertParse(
      """
      @section(default)
      func f() {}
      """
    )

    assertParse(
      """
      struct S {
        @section(default)
        var x = 42
      }
      """
    )

    assertParse(
      """
      func f(@section(default) x: Int) {}
      """
    )

    // 'default' is only recognized as the keyword if it is the entire argument.
    assertParse(
      """
      @section(defaultSection)
      let x = 42
      """,
      substructure: sectionAttr(.expression(ExprSyntax(DeclReferenceExprSyntax(baseName: "defaultSection"))))
    )

    // A module selector makes this a custom attribute, not the builtin one.
    assertParse(
      """
      @MyModule::section("__DATA,__mysection")
      let x = 42
      """,
      substructure: AttributeSyntax(
        attributeName: TypeSyntax(
          IdentifierTypeSyntax(
            moduleSelector: ModuleSelectorSyntax(moduleName: "MyModule"),
            name: "section"
          )
        ),
        leftParen: .leftParenToken(),
        arguments: .argumentList([
          LabeledExprSyntax(expression: StringLiteralExprSyntax(content: "__DATA,__mysection"))
        ]),
        rightParen: .rightParenToken()
      )
    )
  }

  func testSectionAttributeRecovery() {
    assertParse(
      """
      @section1️⃣
      let x = 42
      """,
      diagnostics: [
        DiagnosticSpec(
          message: "expected '(', '@section' argument, and ')' in attribute",
          fixIts: ["insert '(', '@section' argument, and ')'"]
        )
      ],
      fixedSource: """
        @section(<#expression#>)
        let x = 42
        """
    )

    assertParse(
      """
      @section(1️⃣)
      let x = 42
      """,
      diagnostics: [
        DiagnosticSpec(message: "expected argument for '@section' attribute", fixIts: ["insert attribute argument"])
      ],
      fixedSource: """
        @section(<#expression#>)
        let x = 42
        """
    )

    assertParse(
      """
      @sectionℹ️(default1️⃣
      let x = 42
      """,
      diagnostics: [
        DiagnosticSpec(
          message: "expected ')' to end attribute",
          notes: [NoteSpec(message: "to match this opening '('")],
          fixIts: ["insert ')'"]
        )
      ],
      fixedSource: """
        @section(default)
        let x = 42
        """
    )
  }

  func testSpaceBetweenAtAndAttribute() {
    assertParse(
      "@1️⃣ custom func foo() {}",
      diagnostics: [
        DiagnosticSpec(message: "extraneous whitespace after '@' is not permitted", fixIts: ["remove whitespace"])
      ],
      fixedSource: "@custom func foo() {}"
    )

    assertParse(
      "@1️⃣ custom func foo() {}",
      diagnostics: [
        DiagnosticSpec(
          message: "extraneous whitespace after '@' is not permitted; this is an error in Swift 6",
          severity: .warning,
          fixIts: ["remove whitespace"]
        )
      ],
      fixedSource: "@custom func foo() {}",
      swiftVersion: .v5
    )

    assertParse(
      """
      @1️⃣
      custom func foo() {}
      """,
      diagnostics: [
        DiagnosticSpec(message: "extraneous whitespace after '@' is not permitted", fixIts: ["remove whitespace"])
      ],
      fixedSource: "@custom func foo() {}"
    )
  }

  func testSpaceBetweenAtAndTypeAttribute() {
    assertParse(
      "let x: @1️⃣ escaping () -> Void = {}",
      diagnostics: [
        DiagnosticSpec(
          message: "extraneous whitespace after '@' is not permitted; this is an error in Swift 6",
          severity: .warning,
          fixIts: ["remove whitespace"]
        )
      ],
      fixedSource: "let x: @escaping () -> Void = {}",
      swiftVersion: .v5
    )
  }

  func testSpaceBetweenAttributeNameAndLeftParen() {
    assertParse(
      "@custom1️⃣ (1) func foo() {}",
      diagnostics: [
        DiagnosticSpec(message: "extraneous whitespace before '(' is not permitted", fixIts: ["remove whitespace"])
      ],
      fixedSource: "@custom(1) func foo() {}"
    )

    assertParse(
      "@custom1️⃣ (1) func foo() {}",
      diagnostics: [
        DiagnosticSpec(
          message: "extraneous whitespace before '(' is not permitted; this is an error in Swift 6",
          severity: .warning,
          fixIts: ["remove whitespace"]
        )
      ],
      fixedSource: "@custom(1) func foo() {}",
      swiftVersion: .v5
    )

    assertParse(
      """
      @custom
      1️⃣(1) func foo() {}
      """,
      diagnostics: [
        DiagnosticSpec(message: "unexpected code '(1)' in function")
      ]
    )
  }

  func testMisplacedAttributeInVariableDecl() {
    assertParse(
      """
      struct A {
        var 1️⃣@State name: String
      }
      """,
      diagnostics: [
        DiagnosticSpec(
          message: "misplaced attribute in variable declaration",
          fixIts: ["move attributes in front of 'var'"]
        )
      ],
      fixedSource:
        """
        struct A {
          @State var name: String
        }
        """
    )
  }

  func testLifetimeAttribute() {
    assertParse(
      """
      struct NE: ~Escapable {}

      @lifetime(ne)
      func derive1(ne: NE) -> NE { ne }

      @lifetime(borrow ne)
      func derive2(ne: borrowing NE) -> NE { ne }

      @lifetime(ne1, n2)
      func derive3(ne1: NE, ne2: NE) -> NE { ne1 }

      @lifetime(borrow ne1, n2)
      func derive4(ne1: NE, ne2: NE) -> NE { ne1 }

      @lifetime(neOut: ne)
      func derive5(ne: NE, neOut: inout NE) -> NE { neOut = ne }

      @lifetime(neOut: borrow ne)
      func derive6(ne: borrowing NE, neOut: inout NE) -> NE { neOut = ne }
      """
    )
  }

  func testAttributeParsable() {
    assertParse(
      """
      1️⃣#if true
      @discardableResult
      #endif
      """,
      { AttributeSyntax.parse(from: &$0) },
      substructure: AttributeSyntax(
        atSign: .atSignToken(presence: .missing),
        attributeName: TypeSyntax(MissingTypeSyntax(placeholder: .identifier("<#type#>", presence: .missing))),
        UnexpectedNodesSyntax([
          TokenSyntax.poundIfToken(),
          TokenSyntax.keyword(.true),
          TokenSyntax.atSignToken(),
          TokenSyntax.identifier("discardableResult"),
          TokenSyntax.poundEndifToken(),
        ])
      ),
      diagnostics: [
        DiagnosticSpec(message: "expected '@' and name in attribute", fixIts: ["insert '@' and name"]),
        DiagnosticSpec(
          message: "conditional compilation not permitted in attribute",
          fixIts: [
            """
            remove '#if true
            @discardableResult
            #endif'
            """
          ]
        ),
      ],
      fixedSource: """
        @<#type#>
        """
    )
  }

  func testAttributeWithSpace() {
    assertParse(
      """
      @1️⃣ FooBar2️⃣ (arg) func foo() {}
      """,
      diagnostics: [
        DiagnosticSpec(
          locationMarker: "1️⃣",
          message: "extraneous whitespace after '@' is not permitted",
          fixIts: ["remove whitespace"]
        ),
        DiagnosticSpec(
          locationMarker: "2️⃣",
          message: "extraneous whitespace before '(' is not permitted",
          fixIts: ["remove whitespace"]
        ),
      ],
      fixedSource: """
        @FooBar(arg) func foo() {}
        """
    )
  }

  func testAttributeMainActorClosure() {
    assertParse(
      """
      { @MainActor (arg) in }
      """,
      substructure: ClosureExprSyntax(
        leftBrace: .leftBraceToken(),
        signature: ClosureSignatureSyntax(
          attributes: AttributeListSyntax([
            .attribute(
              AttributeSyntax(
                atSign: .atSignToken(),
                attributeName: TypeSyntax(IdentifierTypeSyntax(name: .identifier("MainActor")))
              )
            )
          ]),
          parameterClause: ClosureSignatureSyntax.ParameterClause(
            ClosureParameterClauseSyntax(
              leftParen: .leftParenToken(),
              parameters: ClosureParameterListSyntax([
                ClosureParameterSyntax(
                  attributes: [],
                  modifiers: [],
                  firstName: .identifier("arg")
                )
              ]),
              rightParen: .rightParenToken()
            )
          ),
          inKeyword: .keyword(.in)
        ),
        statements: [],
        rightBrace: .rightBraceToken()
      )
    )
  }

  func testTypeAttributeInExprContext() {
    assertParse(
      """
      var _ = [@Sendable () -> Void]()
      """,
      swiftVersion: .v5
    )
  }

  func testUnknownDifferentiabilityKind() {
    assertParse(
      """
      @differentiable(1️⃣horse)
      func f(_ x: Float) -> Float { x }
      """,
      diagnostics: [
        DiagnosticSpec(
          message: "unknown differentiability kind 'horse'; only 'reverse' is supported",
          fixIts: ["replace 'horse' with 'reverse'"]
        )
      ],
      fixedSource: """
        @differentiable(reverse)
        func f(_ x: Float) -> Float { x }
        """
    )
  }

  func testUnknownAttributeOnDeclaration() {
    // `@unknown` is only valid on `case` labels in a `switch` statement.
    assertParse(
      """
      @1️⃣unknown func f() {}
      """,
      diagnostics: [
        DiagnosticSpec(message: "unknown attribute 'unknown'")
      ]
    )

    assertParse(
      """
      func g(@1️⃣unknown x: Int) {}
      """,
      diagnostics: [
        DiagnosticSpec(message: "unknown attribute 'unknown'")
      ]
    )
  }

  func testTypeAttributeOnDeclaration() {
    assertParse(
      """
      func g(@1️⃣noescape x: () -> ()) {}
      """,
      diagnostics: [
        DiagnosticSpec(message: "attribute can only be applied to types, not declarations")
      ]
    )

    assertParse(
      """
      @1️⃣escaping func f() {}
      """,
      diagnostics: [
        DiagnosticSpec(message: "attribute can only be applied to types, not declarations")
      ]
    )

    assertParse(
      """
      func g(@1️⃣autoclosure x: () -> ()) {}
      """,
      diagnostics: [
        DiagnosticSpec(message: "attribute can only be applied to types, not declarations")
      ]
    )

    assertParse(
      """
      @1️⃣convention(c) func f() {}
      """,
      diagnostics: [
        DiagnosticSpec(message: "attribute can only be applied to types, not declarations")
      ]
    )

    assertParse(
      """
      @1️⃣retroactive func f() {}
      """,
      diagnostics: [
        DiagnosticSpec(message: "attribute can only be applied to types, not declarations")
      ]
    )

    assertParse(
      """
      @1️⃣unchecked func f() {}
      """,
      diagnostics: [
        DiagnosticSpec(message: "attribute can only be applied to types, not declarations")
      ]
    )

    assertParse(
      """
      @1️⃣_opaqueReturnTypeOf(String) func f() {}
      """,
      diagnostics: [
        DiagnosticSpec(message: "attribute can only be applied to types, not declarations")
      ]
    )
  }

  func testTypeAttributeOnDeclarationAcceptedInTypePosition() {
    // The same attributes are valid in type position.
    assertParse(
      """
      func g(_ x: @noescape () -> ()) {}
      """
    )

    assertParse(
      """
      let f: @Sendable () -> Void
      """
    )

    // `@unknown` is accepted in type position; the C++ parser does not reject it there.
    assertParse(
      """
      let f: @unknown Int
      """
    )
  }

  func testAttributeOnDeclarationAccepted() {
    // Declaration attributes, including custom attributes, are unaffected.
    assertParse(
      """
      @Sendable func f() {}
      """
    )

    assertParse(
      """
      @MainActor func f() {}
      """
    )

    assertParse(
      """
      @MyWrapper func f() {}
      """
    )

    // An attribute qualified by a module selector is always a custom attribute.
    assertParse(
      """
      @Foo.noescape func f() {}
      """
    )

    // Type attributes that are also valid declaration attributes are unaffected.
    assertParse(
      """
      @noDerivative func f() {}
      """
    )

    assertParse(
      """
      @preconcurrency func f() {}
      """
    )

    // `@unknown` is valid on a `default` case label.
    assertParse(
      """
      switch x {
      @unknown default:
        break
      }
      """
    )
  }
}
