//
//  ReadAloudSentenceSelectorTests.swift
//  EPUB PlayerTests
//

import XCTest
@testable import EPUBPlayer

final class ReadAloudSentenceSelectorTests: XCTestCase {
    private let activeClass = "-epub-media-overlay-active"

    // MARK: - ancestorSelectors(inStylesheet:activeClass:)

    func testFindsTheSentenceRuleOfAWordLevelOverlay() {
        // The stylesheet the overlay generator writes: the sentence rule names
        // both the book's active class and Thorium's own.
        let stylesheet = """
        .tts-s:has(.-epub-media-overlay-active), .tts-s:has(.r2-mo-active) { background-color: #e8a33d22; }
        .-epub-media-overlay-active { background-color: #e8a33d; color: #000; }
        """
        XCTAssertEqual(
            ReadAloudSentenceSelector.ancestorSelectors(inStylesheet: stylesheet, activeClass: activeClass),
            [".tts-s"]
        )
    }

    func testIgnoresRulesThatDoNotStyleAnAncestorOfTheActiveElement() {
        let stylesheet = """
        .-epub-media-overlay-active { color: red; }
        p:has(.-epub-media-overlay-active) span { color: blue; }
        .other:has(.r2-mo-active) { color: green; }
        .spaced :has(.-epub-media-overlay-active) { color: gray; }
        """
        XCTAssertEqual(
            ReadAloudSentenceSelector.ancestorSelectors(inStylesheet: stylesheet, activeClass: activeClass),
            [],
            "Only `<ancestor>:has(.<active class>)` names the element to highlight"
        )
    }

    func testReadsRulesInsideAtRulesAndSkipsComments() {
        let stylesheet = """
        /* .commented:has(.-epub-media-overlay-active) { } */
        @media screen {
          p.sentence:has( .-epub-media-overlay-active ) { background: yellow; }
        }
        """
        XCTAssertEqual(
            ReadAloudSentenceSelector.ancestorSelectors(inStylesheet: stylesheet, activeClass: activeClass),
            ["p.sentence"]
        )
    }

    func testKeepsCommasInsideFunctionalPseudoClasses() {
        let stylesheet = ":is(.a, .b):has(.-epub-media-overlay-active), .c { color: red; }"
        XCTAssertEqual(
            ReadAloudSentenceSelector.ancestorSelectors(inStylesheet: stylesheet, activeClass: activeClass),
            [":is(.a, .b)"]
        )
    }

    // MARK: - sentenceSelector(ancestors:fragmentID:)

    func testSelectsTheAncestorContainingTheClipElement() {
        XCTAssertEqual(
            ReadAloudSentenceSelector.sentenceSelector(ancestors: [".tts-s", "p.s"], fragmentID: "tts-w36"),
            #".tts-s:has([id="tts-w36"]), p.s:has([id="tts-w36"])"#
        )
    }

    func testEscapesTheFragmentID() {
        XCTAssertEqual(
            ReadAloudSentenceSelector.sentenceSelector(ancestors: [".tts-s"], fragmentID: #"a"b\c"#),
            #".tts-s:has([id="a\"b\\c"])"#
        )
    }

    func testNoSelectorWithoutAncestorsOrFragment() {
        XCTAssertNil(ReadAloudSentenceSelector.sentenceSelector(ancestors: [], fragmentID: "w1"))
        XCTAssertNil(ReadAloudSentenceSelector.sentenceSelector(ancestors: [".tts-s"], fragmentID: ""))
    }
}
