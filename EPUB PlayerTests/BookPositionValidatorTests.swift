//
//  BookPositionValidatorTests.swift
//  EPUB PlayerTests
//

import XCTest
@testable import EPUBPlayer

final class BookPositionValidatorTests: XCTestCase {
    private func clip(
        resourceHref: String,
        fragmentID: String?,
        clipBegin: Double,
        clipEnd: Double?,
        audioPath: String = "audio.mp3"
    ) -> EPUBMediaOverlayClip {
        EPUBMediaOverlayClip(
            textResourceHref: resourceHref,
            fragmentID: fragmentID,
            audioPath: audioPath,
            clipBegin: clipBegin,
            clipEnd: clipEnd
        )
    }

    // MARK: - Resource href validation

    func testResourceHrefValidationKeepsPresentResourceAndDropsMissing() {
        let positions = BookPositionValidator.Positions(
            lastLocatorJSON: #"{"href":"chapter1.xhtml","type":"application/xhtml+xml"}"#,
            lastPlayedTextResourceHref: "chapter1.xhtml",
            lastPlayedFragmentID: "p1",
            lastPlayedClipBegin: 1,
            lastPlayedClipEnd: 2,
            bookmarks: [
                Bookmark(textResourceHref: "chapter1.xhtml", fragmentID: "p1"),
                Bookmark(textResourceHref: "removed.xhtml", fragmentID: "p9"),
            ],
            history: [
                HistoryEntry(textResourceHref: "chapter2.xhtml", fragmentID: "p2"),
                HistoryEntry(textResourceHref: "gone.xhtml", fragmentID: "p3"),
            ]
        )

        // The OPF moved from the publication root into OEBPS/Text.
        let result = BookPositionValidator.validatedAgainstResourceHrefs(
            positions,
            resourceHrefs: ["OEBPS/Text/chapter1.xhtml", "OEBPS/Text/chapter2.xhtml"],
            packageMove: (from: "", to: "OEBPS/Text/")
        )

        XCTAssertNotNil(result.lastLocatorJSON)
        XCTAssertEqual(result.lastPlayedTextResourceHref, "OEBPS/Text/chapter1.xhtml")
        XCTAssertEqual(result.bookmarks.count, 1)
        XCTAssertEqual(result.bookmarks.first?.textResourceHref, "OEBPS/Text/chapter1.xhtml")
        XCTAssertEqual(result.history.count, 1)
        XCTAssertEqual(result.history.first?.textResourceHref, "OEBPS/Text/chapter2.xhtml")
    }

    func testResourceHrefValidationDropsResumeWhenResourceMissing() {
        let positions = BookPositionValidator.Positions(
            lastLocatorJSON: #"{"href":"Text/gone.xhtml"}"#,
            lastPlayedTextResourceHref: "gone.xhtml",
            lastPlayedFragmentID: "p1",
            lastPlayedClipBegin: 1,
            lastPlayedClipEnd: 2,
            bookmarks: [],
            history: []
        )

        let result = BookPositionValidator.validatedAgainstResourceHrefs(
            positions,
            resourceHrefs: ["chapter1.xhtml"]
        )

        XCTAssertNil(result.lastLocatorJSON)
        XCTAssertNil(result.lastPlayedTextResourceHref)
        XCTAssertNil(result.lastPlayedClipBegin)
    }

    func testResourceHrefValidationKeepsLocatorWhenJSONUnparseable() {
        let positions = BookPositionValidator.Positions(
            lastLocatorJSON: "not-json",
            lastPlayedTextResourceHref: nil,
            lastPlayedFragmentID: nil,
            lastPlayedClipBegin: nil,
            lastPlayedClipEnd: nil,
            bookmarks: [],
            history: []
        )

        let result = BookPositionValidator.validatedAgainstResourceHrefs(positions, resourceHrefs: [])

        XCTAssertEqual(result.lastLocatorJSON, "not-json")
    }

    // MARK: - Clip validation

    func testClipValidationPrefersExactTimingWhenAFragmentRepeats() {
        let positions = BookPositionValidator.Positions(
            lastLocatorJSON: nil,
            lastPlayedTextResourceHref: "chapter1.xhtml",
            lastPlayedFragmentID: "p1",
            lastPlayedClipBegin: 1.0,
            lastPlayedClipEnd: 2.0,
            bookmarks: [],
            history: []
        )

        let result = BookPositionValidator.validatedAgainstClips(
            positions,
            clips: [
                clip(resourceHref: "chapter1.xhtml", fragmentID: "p1", clipBegin: 0, clipEnd: 1),
                clip(resourceHref: "chapter1.xhtml", fragmentID: "p1", clipBegin: 1, clipEnd: 2),
            ]
        )

        XCTAssertEqual(result.lastPlayedTextResourceHref, "chapter1.xhtml")
        XCTAssertEqual(result.lastPlayedClipBegin, 1.0)
        XCTAssertEqual(result.lastPlayedClipEnd, 2.0)
    }

    func testFragmentlessClipsRequireExactResourceAndTiming() {
        let href = "Text/chapter.xhtml"
        let bookmark = Bookmark(textResourceHref: href, clipBegin: 3, clipEnd: 6)
        let history = HistoryEntry(textResourceHref: href, clipBegin: 3, clipEnd: 6)
        let positions = BookPositionValidator.Positions(
            lastPlayedTextResourceHref: href, lastPlayedClipBegin: 3, lastPlayedClipEnd: 6,
            bookmarks: [bookmark], history: [history]
        )
        let others = [
            clip(resourceHref: href, fragmentID: nil, clipBegin: 0, clipEnd: 3),
            clip(resourceHref: "Other/chapter.xhtml", fragmentID: nil, clipBegin: 3, clipEnd: 6)
        ]
        let exact = clip(resourceHref: href, fragmentID: nil, clipBegin: 3, clipEnd: 6)
        XCTAssertEqual(BookPositionValidator.validatedAgainstClips(positions, clips: others + [exact]), positions)
        let unmatched = BookPositionValidator.validatedAgainstClips(positions, clips: others)
        XCTAssertNil(unmatched.lastPlayedClipBegin)
        XCTAssertTrue(unmatched.bookmarks.isEmpty)
        XCTAssertTrue(unmatched.history.isEmpty)
    }

    func testClipValidationDoesNotBorrowNarrationFromASiblingChapter() {
        let original = "part1/ch.xhtml"
        let locator = #"{"href":"part1/ch.xhtml","type":"application/xhtml+xml"}"#
        let positions = BookPositionValidator.Positions(
            lastPlayedTextResourceHref: original, lastPlayedFragmentID: "p", lastPlayedClipBegin: 1,
            bookmarks: [Bookmark(locatorJSON: locator, resourceHref: original, textResourceHref: original, fragmentID: "p", clipBegin: 1)],
            history: [HistoryEntry(textResourceHref: original, fragmentID: "p", clipBegin: 1)]
        )
        let sibling = clip(resourceHref: "part2/ch.xhtml", fragmentID: "p", clipBegin: 5, clipEnd: 7)
        let resources = BookPositionValidator.validatedAgainstResourceHrefs(
            positions, resourceHrefs: [original, sibling.textResourceHref]
        )
        let result = BookPositionValidator.validatedAgainstClips(resources, clips: [sibling])
        XCTAssertNil(result.lastPlayedClipBegin)
        XCTAssertEqual(result.bookmarks.first?.locatorJSON, locator)
        XCTAssertNil(result.bookmarks.first?.textResourceHref)
        XCTAssertTrue(result.history.isEmpty)
    }

    func testFilenameMatchesAloneDoNotEstablishAPackageMove() {
        let positions = BookPositionValidator.Positions(
            lastPlayedTextResourceHref: "old/ch.xhtml", lastPlayedFragmentID: "p",
            lastPlayedClipBegin: 1, bookmarks: [], history: []
        )
        for chapters in [["second/ch.xhtml"], ["first/ch.xhtml", "second/ch.xhtml"]] {
            let resources = BookPositionValidator.validatedAgainstResourceHrefs(positions, resourceHrefs: chapters)
            XCTAssertNil(resources.lastPlayedTextResourceHref)
            XCTAssertNil(resources.lastPlayedClipBegin)
        }
    }

    func testClipValidationRefreshesTimingOnFragmentMatch() {
        let positions = BookPositionValidator.Positions(
            lastLocatorJSON: nil,
            lastPlayedTextResourceHref: "Text/chapter1.xhtml",
            lastPlayedFragmentID: "p1",
            lastPlayedClipBegin: 1.0,
            lastPlayedClipEnd: 2.0,
            bookmarks: [Bookmark(textResourceHref: "Text/chapter1.xhtml", fragmentID: "p1", clipBegin: 1.0, clipEnd: 2.0)],
            history: [HistoryEntry(textResourceHref: "Text/chapter1.xhtml", fragmentID: "p1", clipBegin: 1.0, clipEnd: 2.0)]
        )

        // Rebase against the manifest before matching the retimed fragment.
        let resources = BookPositionValidator.validatedAgainstResourceHrefs(
            positions, resourceHrefs: ["OEBPS/Text/chapter1.xhtml"], packageMove: (from: "", to: "OEBPS/")
        )
        let result = BookPositionValidator.validatedAgainstClips(
            resources,
            clips: [clip(resourceHref: "OEBPS/Text/chapter1.xhtml", fragmentID: "p1", clipBegin: 5.5, clipEnd: 7.0)]
        )

        XCTAssertEqual(result.lastPlayedClipBegin, 5.5)
        XCTAssertEqual(result.lastPlayedClipEnd, 7.0)
        XCTAssertEqual(result.bookmarks.first?.clipBegin, 5.5)
        XCTAssertEqual(result.bookmarks.first?.clipEnd, 7.0)
        XCTAssertEqual(result.history.first?.clipBegin, 5.5)
        XCTAssertEqual(result.history.first?.clipEnd, 7.0)
    }

    func testClipValidationDropsUnmatchedClipPositions() {
        let positions = BookPositionValidator.Positions(
            lastLocatorJSON: nil,
            lastPlayedTextResourceHref: "chapter1.xhtml",
            lastPlayedFragmentID: "missing",
            lastPlayedClipBegin: 1.0,
            lastPlayedClipEnd: 2.0,
            bookmarks: [
                Bookmark(textResourceHref: "chapter1.xhtml", fragmentID: "p1", clipBegin: 1.0, clipEnd: 2.0),
                Bookmark(textResourceHref: "chapter1.xhtml", fragmentID: "gone", clipBegin: 3.0, clipEnd: 4.0),
            ],
            history: []
        )

        let result = BookPositionValidator.validatedAgainstClips(
            positions,
            clips: [clip(resourceHref: "chapter1.xhtml", fragmentID: "p1", clipBegin: 1.0, clipEnd: 2.0)]
        )

        XCTAssertNil(result.lastPlayedTextResourceHref)
        XCTAssertNil(result.lastPlayedClipBegin)
        XCTAssertEqual(result.bookmarks.count, 1)
        XCTAssertEqual(result.bookmarks.first?.fragmentID, "p1")
    }

    func testClipValidationLeavesNonClipRecordsUntouched() {
        let positions = BookPositionValidator.Positions(
            lastLocatorJSON: "keep",
            lastPlayedTextResourceHref: nil,
            lastPlayedFragmentID: nil,
            lastPlayedClipBegin: nil,
            lastPlayedClipEnd: nil,
            bookmarks: [Bookmark(textResourceHref: nil, fragmentID: nil)],
            history: [HistoryEntry(resourceHref: "chapter1.xhtml")]
        )

        let result = BookPositionValidator.validatedAgainstClips(positions, clips: [])

        XCTAssertEqual(result.lastLocatorJSON, "keep")
        XCTAssertEqual(result.bookmarks.count, 1)
        XCTAssertEqual(result.history.count, 1)
    }

    func testTextOnlyReplacementDropsUnusableClipOnlyRecords() {
        let positions = BookPositionValidator.Positions(
            lastLocatorJSON: "keep",
            lastPlayedTextResourceHref: "chapter1.xhtml",
            lastPlayedFragmentID: "p1",
            lastPlayedClipBegin: 1.0,
            lastPlayedClipEnd: 2.0,
            bookmarks: [
                Bookmark(textResourceHref: "chapter1.xhtml", fragmentID: "p1", clipBegin: 1.0, clipEnd: 2.0),
                Bookmark(resourceHref: "chapter1.xhtml"),
            ],
            history: [HistoryEntry(textResourceHref: "chapter1.xhtml", fragmentID: "p1", clipBegin: 1.0, clipEnd: 2.0)]
        )

        let result = BookPositionValidator.validatedAgainstClips(positions, clips: [])

        XCTAssertEqual(result.lastLocatorJSON, "keep")
        XCTAssertNil(result.lastPlayedTextResourceHref)
        XCTAssertNil(result.lastPlayedClipBegin)
        XCTAssertEqual(result.bookmarks.count, 1)
        XCTAssertNil(result.bookmarks.first?.clipBegin)
        XCTAssertTrue(result.history.isEmpty)
    }
}
