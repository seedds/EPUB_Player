//
//  BookTests.swift
//  EPUB PlayerTests
//

import XCTest
@testable import EPUBPlayer

@MainActor
final class BookTests: XCTestCase {
    func testRecordHistoryCollapsesConsecutiveDuplicateAndKeepsNewest() {
        let book = makeBook()
        let older = HistoryEntry(resourceHref: "chapter.xhtml", chapterProgress: 0.4, createdAt: Date(timeIntervalSince1970: 1))
        let newer = HistoryEntry(resourceHref: "chapter.xhtml", chapterProgress: 0.405, createdAt: Date(timeIntervalSince1970: 2))

        book.recordHistory(older)
        book.recordHistory(newer)

        XCTAssertEqual(book.history.count, 1)
        XCTAssertEqual(book.history.first?.id, newer.id)
    }

    func testRecordHistoryMatchesClipsByResourceFragmentAndTiming() {
        let book = makeBook()
        func entry(_ fragment: String, begin: Double = 1, end: Double = 2) -> HistoryEntry {
            HistoryEntry(textResourceHref: "chapter.xhtml", fragmentID: fragment, clipBegin: begin, clipEnd: end)
        }

        let newest = entry("a")
        let otherFragment = entry("b")
        let otherBegin = entry("b", begin: 1.5)
        let otherEnd = entry("b", begin: 1.5, end: 3)
        let otherChapter = HistoryEntry(textResourceHref: "other.xhtml", fragmentID: "b", clipBegin: 1.5, clipEnd: 3)
        book.recordHistory(entry("a"))
        book.recordHistory(newest)
        book.recordHistory(otherFragment)
        book.recordHistory(otherBegin)
        book.recordHistory(otherEnd)
        book.recordHistory(otherChapter)

        XCTAssertEqual(book.history.map(\.id), [otherChapter.id, otherEnd.id, otherBegin.id, otherFragment.id, newest.id])
    }

    func testRecordHistoryUsesInclusiveProgressToleranceWithinOneResource() {
        let book = makeBook()
        let atLimit = HistoryEntry(resourceHref: "one.xhtml", chapterProgress: 0.01)
        let beyondLimit = HistoryEntry(resourceHref: "one.xhtml", chapterProgress: 0.021)
        let otherChapter = HistoryEntry(resourceHref: "two.xhtml", chapterProgress: 0.021)
        book.recordHistory(HistoryEntry(resourceHref: "one.xhtml", chapterProgress: 0))
        book.recordHistory(atLimit)
        book.recordHistory(beyondLimit)
        book.recordHistory(otherChapter)

        XCTAssertEqual(book.history.map(\.id), [otherChapter.id, beyondLimit.id, atLimit.id])
    }

    func testRecordHistoryDropsPriorMatchingSameReasonBreadcrumb() {
        let book = makeBook()
        let origin = HistoryEntry(reason: "Jumped from", resourceHref: "chapter.xhtml", chapterProgress: 0.4)
        let destination = HistoryEntry(reason: "Played", resourceHref: "other.xhtml", chapterProgress: 0.9)
        let originAgain = HistoryEntry(reason: "Jumped from", resourceHref: "chapter.xhtml", chapterProgress: 0.4)

        book.recordHistory(origin, dropPriorMatchingSameReason: true)
        book.recordHistory(destination)
        book.recordHistory(originAgain, dropPriorMatchingSameReason: true)

        // The earlier "Jumped from" for the same origin is removed even though a
        // "Played" entry sits between them; the newest breadcrumb remains.
        XCTAssertEqual(book.history.map(\.id), [originAgain.id, destination.id])
    }

    func testRecordHistoryKeepsBreadcrumbsForDifferentOrigins() {
        let book = makeBook()
        let first = HistoryEntry(reason: "Jumped from", resourceHref: "chapter.xhtml", chapterProgress: 0.4)
        let second = HistoryEntry(reason: "Jumped from", resourceHref: "chapter.xhtml", chapterProgress: 0.8)

        book.recordHistory(first, dropPriorMatchingSameReason: true)
        book.recordHistory(second, dropPriorMatchingSameReason: true)

        XCTAssertEqual(book.history.map(\.id), [second.id, first.id])
    }

    func testRecordHistoryCapsEntriesFromTheEnd() {
        let book = makeBook()

        for index in 0..<5 {
            book.recordHistory(
                HistoryEntry(resourceHref: "chapter\(index).xhtml", chapterProgress: Double(index)),
                limit: 3
            )
        }

        XCTAssertEqual(book.history.count, 3)
        XCTAssertEqual(book.history.map(\.resourceHref), ["chapter4.xhtml", "chapter3.xhtml", "chapter2.xhtml"])
    }

    func testBookmarkMutatorsAddAndRemoveByID() {
        let book = makeBook()
        let first = Bookmark(resourceHref: "one.xhtml")
        let second = Bookmark(resourceHref: "two.xhtml")

        book.addBookmark(first)
        book.addBookmark(second)
        book.removeBookmark(id: first.id)

        XCTAssertEqual(book.bookmarks.map(\.id), [second.id])

        book.removeBookmarks(ids: [second.id])
        XCTAssertTrue(book.bookmarks.isEmpty)
    }

    func testUpdateLastPlayedClipSetsFields() {
        let book = makeBook()

        book.updateLastPlayedClip(
            textResourceHref: "chapter.xhtml",
            fragmentID: "p1",
            clipBegin: 1.2,
            clipEnd: 3.4
        )

        XCTAssertEqual(book.lastPlayedTextResourceHref, "chapter.xhtml")
        XCTAssertEqual(book.lastPlayedFragmentID, "p1")
        XCTAssertEqual(book.lastPlayedClipBegin, 1.2)
        XCTAssertEqual(book.lastPlayedClipEnd, 3.4)
    }

    func testRenameStoredFilePreservesCustomTitle() {
        let book = makeBook(title: "Custom title", originalFilename: "Old.epub")

        book.renameStoredFile(
            to: "New.epub",
            storedPath: "Books/New.epub",
            displayTitle: displayTitle
        )

        XCTAssertEqual(book.title, "Custom title")
        XCTAssertEqual(book.originalFilename, "New.epub")
        XCTAssertEqual(book.epubFilePath, "Books/New.epub")
    }

    func testRenameStoredFileUpdatesDerivedTitle() {
        let book = makeBook(title: "Old", originalFilename: "Old.epub")

        book.renameStoredFile(
            to: "New.epub",
            storedPath: "Books/New.epub",
            displayTitle: displayTitle
        )

        XCTAssertEqual(book.title, "New")
    }

    func testContentGenerationRoundTripsThroughPersistence() throws {
        let generation = UUID()
        let book = Book(
            title: "Book",
            originalFilename: "Book.epub",
            epubFilePath: "Books/Book.epub",
            contentGeneration: generation
        )

        let decoded = try JSONDecoder().decode(Book.self, from: JSONEncoder().encode(book))

        XCTAssertEqual(decoded.contentGeneration, generation)
    }

    private func makeBook(
        title: String = "Book",
        originalFilename: String = "Book.epub"
    ) -> Book {
        Book(
            title: title,
            originalFilename: originalFilename,
            epubFilePath: "Books/\(originalFilename)"
        )
    }

    private func displayTitle(for filename: String) -> String {
        NSString(string: filename).deletingPathExtension
    }
}
