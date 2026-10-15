//
//  ReadAloudSentenceSelector.swift
//  EPUB Player
//

import Foundation
import ReadiumShared

/// Finds the element a book highlights around the playing clip: the sentence
/// around the spoken word, in a word-level overlay.
///
/// EPUB media overlays name a class (`media:active-class`) that the reading
/// system puts on the playing element. Books with word-level clips style the
/// surrounding sentence off it, e.g. `.tts-s:has(.-epub-media-overlay-active)`.
/// Thorium and Apple Books render that rule directly. Here it never shows,
/// because Readium CSS forces every author background transparent once a
/// reading background is set. So the reader draws the sentence as a second
/// decoration on the element those rules would have highlighted.
nonisolated enum ReadAloudSentenceSelector {
    /// The `<ancestor>` of every rule in the publication's stylesheets that is
    /// written as `<ancestor>:has(.<active class>)`. Empty when the book
    /// declares no active class or never styles an ancestor from it.
    @MainActor
    static func ancestorSelectors(in publication: Publication) async -> [String] {
        guard let activeClass = publication.metadata.mediaOverlay?.activeClass, !activeClass.isEmpty else {
            return []
        }

        var selectors: [String] = []
        for link in publication.resources where link.mediaType?.matches(.css) == true {
            guard let resource = publication.get(link),
                  case .success(let stylesheet) = await resource.readAsString()
            else {
                continue
            }
            for selector in ancestorSelectors(inStylesheet: stylesheet, activeClass: activeClass)
            where !selectors.contains(selector) {
                selectors.append(selector)
            }
        }
        return selectors
    }

    static func ancestorSelectors(inStylesheet stylesheet: String, activeClass: String) -> [String] {
        let activeSuffix = ":has(.\(activeClass))"
        var selectors: [String] = []
        for prelude in rulePreludes(in: removingComments(from: stylesheet)) {
            for item in topLevelCommaSeparatedItems(in: prelude) {
                let compact = item.replacingOccurrences(of: "( ", with: "(").replacingOccurrences(of: " )", with: ")")
                guard compact.hasSuffix(activeSuffix) else {
                    continue
                }
                let ancestor = String(compact.dropLast(activeSuffix.count))
                // `S :has(...)` styles a descendant of S, not S itself.
                guard let last = ancestor.last, !last.isWhitespace, !selectors.contains(ancestor) else {
                    continue
                }
                selectors.append(ancestor)
            }
        }
        return selectors
    }

    /// A selector for the element to highlight around the clip element
    /// `fragmentID`. When ancestors nest, `querySelector` returns the
    /// outermost one, which covers every ancestor the book's CSS would
    /// highlight.
    static func sentenceSelector(ancestors: [String], fragmentID: String) -> String? {
        guard !ancestors.isEmpty, !fragmentID.isEmpty else {
            return nil
        }
        let escapedID = fragmentID
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return ancestors
            .map { "\($0):has([id=\"\(escapedID)\"])" }
            .joined(separator: ", ")
    }

    private static func removingComments(from stylesheet: String) -> String {
        var result = ""
        var remainder = stylesheet[...]
        while let open = remainder.range(of: "/*") {
            result += remainder[..<open.lowerBound]
            guard let close = remainder[open.upperBound...].range(of: "*/") else {
                return result
            }
            remainder = remainder[close.upperBound...]
        }
        return result + remainder
    }

    /// The text before each `{`: selector lists and at-rule preludes.
    /// Declarations always end at `;` or `}`, so they are dropped.
    private static func rulePreludes(in stylesheet: String) -> [String] {
        var preludes: [String] = []
        var current = ""
        for character in stylesheet {
            switch character {
            case "{":
                preludes.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
            case "}", ";":
                current = ""
            default:
                current.append(character)
            }
        }
        return preludes
    }

    /// Splits a selector list on commas that are not inside `:is(...)` and similar.
    private static func topLevelCommaSeparatedItems(in selectorList: String) -> [String] {
        var items: [String] = []
        var current = ""
        var depth = 0
        for character in selectorList {
            switch character {
            case "(", "[":
                depth += 1
            case ")", "]":
                depth -= 1
            case "," where depth == 0:
                items.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
                continue
            default:
                break
            }
            current.append(character)
        }
        items.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
        return items
    }
}
