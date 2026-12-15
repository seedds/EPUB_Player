//
//  ClipLocationMatcherTests.swift
//  EPUB PlayerTests
//

import XCTest
@testable import EPUBPlayer

final class ClipLocationMatcherTests: XCTestCase {
    func testChapterLookupDeduplicatesFragmentsButCountsEveryClip() {
        let clips = [
            clip(resource: "Text/Part%201.xhtml", fragmentID: "b"),
            clip(resource: "Text/other.xhtml", fragmentID: "a"),
            clip(resource: "Text/Part 1.xhtml", fragmentID: nil),
            clip(resource: "Text/Part 1.xhtml", fragmentID: "b"),
            clip(resource: "Text/Part 1.xhtml", fragmentID: ""),
            clip(resource: "Text/Part 1.xhtml", fragmentID: "a")
        ]
        let hrefs = clips.map { $0.textResourceHref.removingPercentEncoding ?? $0.textResourceHref }

        XCTAssertEqual(ClipLocationMatcher.playableFragmentIDs(
            for: "Text/Part 1.xhtml", clips: clips, clipResourceHrefs: hrefs
        ), ["b", "a"])
        let position = ClipLocationMatcher.chapterPosition(of: 3, clipResourceHrefs: hrefs)
        XCTAssertEqual(position.number, 3)
        XCTAssertEqual(position.count, 5)
    }

    func testSavedPositionPrefersExactClipTiming() {
        let clips = [
            clip(resource: "Text/chapter.xhtml", fragmentID: "p1", begin: 1, end: 2),
            clip(resource: "Text/chapter.xhtml", fragmentID: "p1", begin: 3, end: 4),
        ]

        let index = ClipLocationMatcher.savedPositionIndex(
            textResourceHref: "chapter.xhtml",
            fragmentID: "p1",
            clipBegin: 3,
            clipEnd: 4,
            clips: clips,
            clipResourceHrefs: normalized(clips),
            normalize: filename
        )

        XCTAssertEqual(index, 1)
    }

    func testSavedPositionWithoutAFragmentRequiresExactTiming() {
        for fragment in [nil, ""] {
            let clips = [
                clip(resource: "ch.xhtml", fragmentID: fragment, begin: 0, end: 5),
                clip(resource: "ch.xhtml", fragmentID: fragment, begin: 6, end: 11)
            ]
            func match(begin: Double) -> Int? {
                ClipLocationMatcher.savedPositionIndex(
                    textResourceHref: "ch.xhtml", fragmentID: fragment,
                    clipBegin: begin, clipEnd: begin + 5,
                    clips: clips, clipResourceHrefs: normalized(clips), normalize: filename
                )
            }
            XCTAssertEqual(match(begin: 6), 1)
            XCTAssertNil(match(begin: 5))
        }
    }

    func testSavedPositionFallsBackToFragmentWhenTimingChanges() {
        let clips = [
            clip(resource: "Text/chapter.xhtml", fragmentID: "p1", begin: 10, end: 12),
        ]

        let index = ClipLocationMatcher.savedPositionIndex(
            textResourceHref: "chapter.xhtml",
            fragmentID: "p1",
            clipBegin: 3,
            clipEnd: 4,
            clips: clips,
            clipResourceHrefs: normalized(clips),
            normalize: filename
        )

        XCTAssertEqual(index, 0)
    }

    func testExactIndexRequiresFragment() {
        let clips = [clip(resource: "chapter.xhtml", fragmentID: "p1")]

        XCTAssertNil(ClipLocationMatcher.exactIndex(
            resourceHref: "chapter.xhtml",
            fragmentID: nil,
            clips: clips,
            clipResourceHrefs: normalized(clips)
        ))
        XCTAssertEqual(ClipLocationMatcher.exactIndex(
            resourceHref: "chapter.xhtml",
            fragmentID: "p1",
            clips: clips,
            clipResourceHrefs: normalized(clips)
        ), 0)
    }

    func testFirstIndexUsesFragmentBeforeResourceFallback() {
        let clips = [
            clip(resource: "chapter.xhtml", fragmentID: "p1"),
            clip(resource: "chapter.xhtml", fragmentID: "p2"),
        ]

        XCTAssertEqual(ClipLocationMatcher.firstIndex(
            resourceHref: "chapter.xhtml",
            fragmentID: "p2",
            clips: clips,
            clipResourceHrefs: normalized(clips)
        ), 1)
        XCTAssertEqual(ClipLocationMatcher.firstIndex(
            resourceHref: "chapter.xhtml",
            fragmentID: "missing",
            clips: clips,
            clipResourceHrefs: normalized(clips)
        ), 0)
    }

    func testFirstIndexAfterResourceUsesReadingOrder() {
        let clips = [
            clip(resource: "intro.xhtml", fragmentID: "p1"),
            clip(resource: "chapter2.xhtml", fragmentID: "p1"),
        ]

        let index = ClipLocationMatcher.firstIndexAfterResource(
            "chapter1.xhtml",
            readingOrderIndex: ["intro.xhtml": 0, "chapter1.xhtml": 1, "chapter2.xhtml": 2],
            clipResourceHrefs: normalized(clips)
        )

        XCTAssertEqual(index, 1)
    }

    private func clip(
        resource: String,
        fragmentID: String?,
        begin: Double = 0,
        end: Double? = 1
    ) -> EPUBMediaOverlayClip {
        EPUBMediaOverlayClip(
            textResourceHref: resource,
            fragmentID: fragmentID,
            audioPath: "audio.mp3",
            clipBegin: begin,
            clipEnd: end
        )
    }

    private func normalized(_ clips: [EPUBMediaOverlayClip]) -> [String] {
        clips.map { filename($0.textResourceHref) }
    }

    private func filename(_ href: String) -> String {
        URL(fileURLWithPath: href).lastPathComponent
    }
}
