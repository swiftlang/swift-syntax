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

/// A set that stores its first two elements inline and only allocates memory
/// for further ones. Use it for sets that rarely have more than two elements.
struct SmallSet2<Element: Hashable>: Sequence {
  private var first: Element?
  private var second: Element?
  private var rest: Set<Element> = []

  init() {}

  /// Inserts `element` and returns whether it was not in the set yet.
  mutating func insert(_ element: Element) -> Bool {
    if first == element || second == element {
      return false
    }
    if first == nil {
      first = element
      return true
    }
    if second == nil {
      second = element
      return true
    }
    return rest.insert(element).inserted
  }

  func makeIterator() -> Iterator {
    return Iterator(first: first, second: second, rest: rest.makeIterator())
  }

  struct Iterator: IteratorProtocol {
    fileprivate var first: Element?
    fileprivate var second: Element?
    fileprivate var rest: Set<Element>.Iterator

    mutating func next() -> Element? {
      return first.take() ?? second.take() ?? rest.next()
    }
  }
}
