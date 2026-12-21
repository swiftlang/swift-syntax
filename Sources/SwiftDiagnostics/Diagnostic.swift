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

public import SwiftSyntax

public struct Diagnostic: CustomDebugStringConvertible, Sendable {
  /// The message that should be displayed to the user
  public let diagMessage: DiagnosticMessage

  /// The node at whose start location the message should be displayed.
  public let node: Syntax

  /// The position at which the location should be anchored.
  /// By default, this is the start location of `node`.
  public let position: AbsolutePosition

  /// Nodes that should be highlighted in the source code.
  public let highlights: [Syntax]

  /// Notes that point to additional locations which are relevant for this diagnostic.
  public let notes: [Note]

  /// Suppressions that prevent this diagnostic from being emitted.
  /// Each suppression records the location and kind of the syntax that introduced
  /// the suppression (e.g., `@diagnose(Group, as: ignored)`, or `unsafe`.
  public let suppressions: [Suppression]

  /// Fix-Its that can be applied to resolve this diagnostic.
  /// Each Fix-It offers a different way to resolve the diagnostic. Usually, there's only one.
  public let fixIts: [FixIt]

  public init(
    node: some SyntaxProtocol,
    position: AbsolutePosition? = nil,
    message: DiagnosticMessage,
    highlights: [Syntax]? = nil,
    notes: [Note] = [],
    fixIts: [FixIt] = []
  ) {
    self.init(
      node: node,
      position: position,
      message: message,
      highlights: highlights,
      notes: notes,
      suppressions: [],
      fixIts: fixIts
    )
  }

  /// If `highlights` is `nil` then `node` will be highlighted. This is a
  /// reasonable default for almost all diagnostics.
  public init(
    node: some SyntaxProtocol,
    position: AbsolutePosition? = nil,
    message: DiagnosticMessage,
    highlights: [Syntax]? = nil,
    notes: [Note] = [],
    suppressions: [Suppression] = [],
    fixIts: [FixIt] = []
  ) {
    self.node = Syntax(node)
    self.position = position ?? node.positionAfterSkippingLeadingTrivia
    self.diagMessage = message
    self.highlights = highlights ?? [Syntax(node)]
    self.notes = notes
    self.suppressions = suppressions
    self.fixIts = fixIts
  }

  /// The message that should be displayed to the user.
  public var message: String {
    return diagMessage.message
  }

  /// An ID that identifies the diagnostic's message.
  /// See ``MessageID``.
  public var diagnosticID: MessageID {
    return diagMessage.diagnosticID
  }

  /// The location at which the diagnostic should be displayed.
  public func location(converter: SourceLocationConverter) -> SourceLocation {
    return converter.location(for: position)
  }

  public var debugDescription: String {
    let locationConverter = SourceLocationConverter(fileName: "", tree: node.root)
    let location = location(converter: locationConverter)
    return "\(location.line):\(location.column): \(message)"
  }
}

public struct DiagnosticsError: Error, Sendable {
  public var diagnostics: [Diagnostic]

  /// The diagnostics must contain at least one with severity == `.error`.
  /// Asserts if this condition is not satisfied.
  public init(diagnostics: [Diagnostic]) {
    self.diagnostics = diagnostics

    precondition(
      diagnostics.contains(where: { $0.diagMessage.severity == .error }),
      "at least one diagnostic must have severity == .error"
    )
  }
}

/// Diagnostic message used for thrown errors.
private struct DiagnosticFromError: DiagnosticMessage {
  let error: Error
  let severity: DiagnosticSeverity = .error

  #if hasFeature(Embedded)
  var message: String {
    return "an error was thrown, error description is unavailable in Embedded Swift"
  }

  var diagnosticID: MessageID {
    .init(domain: "SwiftDiagnostics", id: "Error")
  }
  #else
  var message: String {
    return String(describing: error)
  }

  var diagnosticID: MessageID {
    .init(domain: "SwiftDiagnostics", id: "\(type(of: error))")
  }
  #endif
}

extension Error {
  /// Given an error, produce an array of diagnostics reporting the error,
  /// using the given syntax node as the location if it wasn't otherwise known.
  ///
  /// This operation will look for diagnostics of known type, such as
  /// `DiagnosticsError` and `DiagnosticMessage` to retain information. If
  /// none of those apply, it will produce an `error` diagnostic whose message
  /// comes from rendering the error as a string. Embedded Swift recognizes
  /// only `DiagnosticsError` and cannot render other errors as strings.
  public func asDiagnostics(at node: some SyntaxProtocol) -> [Diagnostic] {
    if let diagnosticsError = self as? DiagnosticsError {
      return diagnosticsError.diagnostics
    }

    #if !hasFeature(Embedded)
    if let message = self as? DiagnosticMessage {
      return [Diagnostic(node: Syntax(node), message: message)]
    }
    #endif

    return [Diagnostic(node: Syntax(node), message: DiagnosticFromError(error: self))]
  }
}
