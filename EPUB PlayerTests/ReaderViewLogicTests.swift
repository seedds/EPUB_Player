//
//  ReaderViewLogicTests.swift
//  EPUB PlayerTests
//

import SwiftUI
import XCTest
@testable import EPUBPlayer

final class ReaderViewLogicTests: XCTestCase {
    @MainActor
    func testClosingAfterReloadKeepsSavedClipWithoutAutoplay() async throws {
        let root = try TestDocumentsDirectory.activate()
        defer { TestDocumentsDirectory.deactivate(rootURL: root) }
        let store = AppStateStore()
        let book = Book(title: "Test", originalFilename: "test.epub", epubFilePath: "Books/test.epub")
        store.addBook(book)
        let reader = ReaderView(book: book)
        let playback = MediaOverlayPlaybackController()
        defer { playback.test_teardown() }
        let clips = ["first", "second"].map {
            EPUBMediaOverlayClip(textResourceHref: "ch.xhtml", fragmentID: $0, audioPath: "a.mp3", clipBegin: 0, clipEnd: 1)
        }
        let manifest = EPUBMediaOverlayManifest(documents: [.init(clips: clips)])
        let url = try AppStorage.mediaOverlayManifestURL(for: book.id)
        try JSONEncoder().encode(manifest).write(to: url)
        await playback.load(for: book, from: url)
        playback.selectClip(at: 1, autoplay: false)
        reader.saveLastPlayedClip(playback.currentClip)

        await playback.load(for: book, from: url)
        XCTAssertNil(playback.currentClip)
        XCTAssertEqual(playback.state, .ready)
        reader.saveLastPlayedClip(playback.currentClip)
        store.persistNow()

        let saved = try XCTUnwrap(AppStateStore().book(withID: book.id))
        let index = ClipLocationMatcher.savedPositionIndex(
            textResourceHref: saved.lastPlayedTextResourceHref, fragmentID: saved.lastPlayedFragmentID,
            clipBegin: saved.lastPlayedClipBegin, clipEnd: saved.lastPlayedClipEnd,
            clips: playback.clips, clipResourceHrefs: playback.clips.map(\.textResourceHref), normalize: { $0 }
        )
        XCTAssertEqual(index, 1)
    }

    // MARK: - themeSyncedBackground

    func testForegroundKeepsUserChosenBackgroundUnderSystemTheme() {
        // Returning to the app is not a theme change: a deliberately chosen
        // Sepia must survive. Previously every foreground reset it to White.
        XCTAssertEqual(
            ReaderView.themeSyncedBackground(current: .sepia, theme: .system, colorScheme: .light, isThemeChange: false),
            .sepia
        )
        XCTAssertEqual(
            ReaderView.themeSyncedBackground(current: .darkGray, theme: .system, colorScheme: .dark, isThemeChange: false),
            .darkGray
        )
    }

    func testForegroundResyncsThemeDefaultBackgroundToNewScheme() {
        // White is the light default; the device went dark while backgrounded,
        // so the default background follows it to Black.
        XCTAssertEqual(
            ReaderView.themeSyncedBackground(current: .white, theme: .system, colorScheme: .dark, isThemeChange: false),
            .black
        )
        XCTAssertEqual(
            ReaderView.themeSyncedBackground(current: .black, theme: .system, colorScheme: .light, isThemeChange: false),
            .white
        )
    }

    func testThemeChangeResetsAnyBackground() {
        XCTAssertEqual(
            ReaderView.themeSyncedBackground(current: .sepia, theme: .system, colorScheme: .dark, isThemeChange: true),
            .black
        )
        XCTAssertEqual(
            ReaderView.themeSyncedBackground(current: .gray, theme: .light, colorScheme: .dark, isThemeChange: true),
            .white
        )
    }

    func testFixedThemeIgnoresDeviceScheme() {
        XCTAssertEqual(
            ReaderView.themeSyncedBackground(current: .white, theme: .light, colorScheme: .dark, isThemeChange: false),
            .white
        )
        XCTAssertEqual(
            ReaderView.themeSyncedBackground(current: .black, theme: .dark, colorScheme: .light, isThemeChange: false),
            .black
        )
    }

    @MainActor
    func testBookmarkToggleTargetsVisibleChapterWhileAnotherClipIsPaused() throws {
        let book = Book(title: "Test", originalFilename: "test.epub", epubFilePath: "Books/test.epub")
        let reader = ReaderView(book: book)
        let clip = EPUBMediaOverlayClip(
            textResourceHref: "A.xhtml", fragmentID: "p", audioPath: "a.mp3", clipBegin: 0, clipEnd: 3
        )
        let a = Bookmark(textResourceHref: "A.xhtml", fragmentID: "p", clipBegin: 0, clipEnd: 3)
        let b = Bookmark(resourceHref: "B.xhtml", chapterProgress: 0.3)
        book.addBookmark(a)
        XCTAssertNil(reader.matchingBookmark(visibleResourceHref: "B.xhtml", chapterProgress: 0.3, clip: clip))
        book.addBookmark(b)
        XCTAssertNil(reader.matchingBookmark(visibleResourceHref: "B.xhtml", chapterProgress: 0.5, clip: clip))
        let match = try XCTUnwrap(reader.matchingBookmark(
            visibleResourceHref: "B.xhtml", chapterProgress: 0.305, clip: clip
        ))
        XCTAssertEqual(match.id, b.id)
        book.removeBookmark(id: match.id)
        XCTAssertEqual(book.bookmarks, [a])
        XCTAssertEqual(reader.matchingBookmark(visibleResourceHref: "A.xhtml", chapterProgress: nil, clip: clip), a)
    }

    // MARK: - shouldAttachClip

    func testAttachesClipWhenClipNarratesVisibleResource() {
        // The user is looking at the chapter that is narrating: the clip belongs
        // on the snapshot.
        XCTAssertTrue(
            ReaderView.shouldAttachClip(
                clipResourceHref: "OEBPS/chapter3.xhtml",
                visibleResourceHref: "OEBPS/chapter3.xhtml"
            )
        )
    }

    func testDoesNotAttachClipWhenScrolledToDifferentResource() {
        // Scrolled to chapter 8 while chapter 3 narrates: attaching the clip
        // would record a position that resolves back to chapter 3.
        XCTAssertFalse(
            ReaderView.shouldAttachClip(
                clipResourceHref: "OEBPS/chapter3.xhtml",
                visibleResourceHref: "OEBPS/chapter8.xhtml"
            )
        )
    }
}
