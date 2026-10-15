//
//  ReaderView.swift
//  EPUB Player
//
//  Created by F2PGOD on 25/4/2026.
//

import ReadiumNavigator
import ReadiumShared
import SwiftUI
import UIKit
import WebKit

struct ReaderView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var store: AppStateStore
    @StateObject private var playback = MediaOverlayPlaybackController()

    @ObservedObject var book: Book

    @State private var state: ReaderState = .loading
    @State private var chapterItems: [ChapterListItem] = []
    @State private var isChapterListPresented = false
    // Cached rather than sorted inline in `body`. `.navigationDestination`'s
    // content closure re-evaluates on every body pass regardless of whether
    // `isChapterListPresented` changed (confirmed empirically), so sorting
    // here ran on every font-size drag and every scroll tick during playback.
    @State private var sortedBookmarks: [Bookmark] = []
    @State private var sortedHistory: [HistoryEntry] = []
    // Cached for the same reason: computing this in `body` scanned the whole
    // TOC, calling the URL-parsing `normalizedReference` up to twice per item,
    // on every unrelated body evaluation.
    @State private var cachedActiveChapterItemID: ChapterListItem.ID?
    @State private var currentLocationReference: EPUBReference?
    @State private var currentChapterProgress: Double?
    // Reading-order hrefs indexed for O(1) position lookups, and the clips'
    // resource hrefs normalized once. Both feed `ClipLocationMatcher`, which ran
    // on every location change; normalizing per clip per lookup there was hot-
    // path string work.
    @State private var readingOrderIndex: [String: Int] = [:]
    @State private var normalizedClipResourceHrefs: [String] = []
    /// Elements the book's CSS highlights around the playing clip (its
    /// sentences); see `ReadAloudSentenceSelector`. Empty for most books.
    @State private var sentenceAncestorSelectors: [String] = []
    @State private var isPlaybackSpeedControlPresented = false
    @State private var isReaderSettingsControlPresented = false
    @State private var customFontFamilies: [CustomFontStore.ImportedFontFamily] = []
    @State private var layoutPreferenceTransitionID = 0
    @State private var suppressedLocationPersistenceDepth = 0
    @State private var navigatorFrame: CGRect = .zero
    @State private var playbackBarFrame: CGRect = .zero
    @State private var lastHandledPlaybackStartClipKey: String?
    @State private var pendingDecorationClipKey: String?
    @State private var pendingChapterEntryPlaybackStartClipKey: String?
    @State private var backgroundEnteredAt: Date?
    @State private var openingStatusMessage = "Opening EPUB..."
    @State private var openingSecondaryMessage: String?
    @State private var openingProgress: Double?
    @State private var hasRestoredPlaybackState = false
    /// Number of media-overlay reloads in flight. A reload transiently nils
    /// `currentClipIndex`, which must NOT be mistaken for the user clearing
    /// playback — otherwise a background re-import/cache refresh wipes the
    /// saved resume point mid-session. Greater than zero means any such nil is
    /// a reload artifact, not a user stop.
    @State private var overlayReloadDepth = 0

    var body: some View {
        Group {
            switch state {
            case .loading:
                loadingView

            case .ready(_, let navigator):
                readyReaderView(for: navigator)

            case .failed(let message):
                ContentUnavailableView(
                    "Couldn’t Open EPUB",
                    systemImage: "exclamationmark.triangle",
                    description: Text(message)
                )
            }
        }
        .navigationTitle(book.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            if case .ready = state {
                ToolbarItem(placement: .topBarTrailing) {
                    let isBookmarked = isCurrentLocationBookmarked
                    Button {
                        toggleBookmarkAtCurrentLocation()
                    } label: {
                        Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
                    }
                    .accessibilityLabel(isBookmarked ? "Remove Bookmark" : "Add Bookmark")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismissBottomControls()
                        isChapterListPresented = true
                    } label: {
                        Image(systemName: "list.bullet")
                    }
                    .accessibilityLabel("Chapters & Bookmarks")
                }
            }
        }
        .navigationDestination(isPresented: $isChapterListPresented) {
            ChapterAndBookmarkScreen(
                items: chapterItems,
                selectedItemID: cachedActiveChapterItemID,
                bookmarks: sortedBookmarks,
                history: sortedHistory,
                onSelectChapter: { item in
                    guard case .ready(_, let navigator) = state else {
                        return
                    }
                    isChapterListPresented = false
                    Task {
                        await selectChapter(item, navigator: navigator)
                    }
                },
                onSelectBookmark: { bookmark in
                    guard case .ready(_, let navigator) = state else {
                        return
                    }
                    isChapterListPresented = false
                    Task {
                        await goToSavedPosition(bookmark, navigator: navigator)
                    }
                },
                onDeleteBookmarks: { ids in
                    book.removeBookmarks(ids: ids)
                },
                onSelectHistory: { entry in
                    guard case .ready(_, let navigator) = state else {
                        return
                    }
                    isChapterListPresented = false
                    Task {
                        await goToSavedPosition(entry, navigator: navigator)
                    }
                },
                onDeleteHistory: { ids in
                    book.removeHistoryEntries(ids: ids)
                }
            )
        }
        .task(id: book.id) {
            await openBook()
        }
        .onDisappear {
            isPlaybackSpeedControlPresented = false
            isReaderSettingsControlPresented = false
            // Don't tear down playback when disappearing because we pushed the
            // chapters/bookmarks screen on top of the reader; only stop when the
            // reader is actually being closed. Auto-lock is owned by the
            // playback controller (keyed off its state, reset in its deinit), so
            // nothing here has to restore it — including the two-level pop with
            // the chapter list on top while still playing.
            guard !isChapterListPresented else {
                return
            }
            // Below the guard on purpose: pushing the chapter list is not a
            // reason for a synchronous full-state write; the debounced save from
            // the last clip change already covers it.
            persistLastPlayedClip(immediately: true)
            lastHandledPlaybackStartClipKey = nil
            pendingDecorationClipKey = nil
            backgroundEnteredAt = nil
            playback.stop(reason: "readerView.onDisappear")
        }
        .onChange(of: scenePhase) { _, newPhase in
            Task {
                await handleScenePhaseChange(newPhase)
            }
        }
        .withChapterAndBookmarkCacheInvalidation(
            bookmarks: book.bookmarks,
            history: book.history,
            currentLocationReference: currentLocationReference,
            chapterItems: chapterItems,
            sortedBookmarks: $sortedBookmarks,
            sortedHistory: $sortedHistory,
            refreshActiveChapterItemID: refreshActiveChapterItemID
        )
    }

    @MainActor
    private func openBook() async {
        guard case .loading = state else {
            return
        }

        book.markOpened()
        playback.setPlaybackRate(store.playbackSpeed)
        playback.setJumpInterval(store.playbackJumpInterval)

        if shouldWaitForMediaOverlayPreparationBeforeOpening {
            openingStatusMessage = "Preparing read-aloud..."
            openingSecondaryMessage = "Checking media overlays..."
            openingProgress = 0
            await MediaOverlayPreparationCoordinator.shared.ensurePreparedForPlayback(bookID: book.id, store: store) { progress in
                openingStatusMessage = "Preparing read-aloud..."
                openingSecondaryMessage = progress.message
                openingProgress = progress.fractionCompleted
            }
        }

        openingStatusMessage = "Opening EPUB..."
        openingSecondaryMessage = nil
        openingProgress = nil
        sortedBookmarks = book.bookmarks.sorted { $0.createdAt > $1.createdAt }
        sortedHistory = book.history.sorted { $0.createdAt > $1.createdAt }
        await loadMediaOverlaysIfAvailable()
        customFontFamilies = CustomFontStore.allFamilies(store: store)

        do {
            let publication = try await ReadiumBookService.shared.openPublication(for: book)
            let initialLocation = savedLocation()
            let chapterItems = await loadChapterItems(from: publication)
            sentenceAncestorSelectors = await ReadAloudSentenceSelector.ancestorSelectors(in: publication)
            let preferences = readerPreferences()
            let navigator = try EPUBNavigatorViewController(
                publication: publication,
                initialLocation: initialLocation,
                config: .init(
                    preferences: preferences,
                    defaults: EPUBDefaults(scroll: true, spread: .never),
                    disablePageTurnsWhileScrolling: true,
                    decorationTemplates: readerDecorationTemplates(),
                    fontFamilyDeclarations: fontFamilyDeclarations()
                )
            )
            navigator.submitPreferences(preferences)
            self.chapterItems = chapterItems
            let orderHrefs = publication.readingOrder.map { normalizedResourceHref(for: $0.href) }
            self.readingOrderIndex = Dictionary(orderHrefs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            state = .ready(publication: publication, navigator: navigator)
            normalizedClipResourceHrefs = playback.clips.map { normalizedResourceHref(for: $0.textResourceHref) }
            await restoreLastPlayedClipSelectionIfAvailable(with: navigator)
            refreshActiveChapterItemID()
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    @MainActor
    private func handleScenePhaseChange(_ newPhase: ScenePhase) async {
        switch newPhase {
        case .background:
            backgroundEnteredAt = Date()
            if playback.currentClip != nil {
                persistLastPlayedClip(immediately: true)
            }
            playback.applicationDidEnterBackground()
        case .active:
            // colorScheme changes are ignored while inactive (see the observer
            // in readerSettingsObservers). Re-sync now that the scheme has
            // settled so a system-appearance change made while backgrounded is
            // applied, and any previously-corrupted background self-heals.
            if case .ready(_, let navigator) = state,
               ReaderSettings.appTheme(from: store.themeRawValue) == .system {
                applyThemeBackground(isThemeChange: false)
                applyReaderPreferences(to: navigator)
            }
            if let backgroundEnteredAt {
                self.backgroundEnteredAt = nil
                let requiredMinutes = ReaderSettings.normalizedAutoRewindAfterBackgroundMinutes(
                    store.autoRewindAfterBackgroundMinutes
                )
                let didRewind = await playback.applicationWillEnterForeground(
                    backgroundedFor: Date().timeIntervalSince(backgroundEnteredAt),
                    rewindThresholdMinutes: requiredMinutes,
                    rewindSeconds: 10
                )
                // Auto-rewind runs while paused, so the clip-change handler does
                // not auto-scroll. Bring the rewound highlight back on screen if
                // it ended up outside the visible area.
                if didRewind, case .ready(_, let navigator) = state {
                    await repositionCurrentClipIntoViewIfOffscreen(
                        with: navigator,
                        visibleBottomFraction: navigatorVisibleBottomFraction
                    )
                }
            }
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    @ViewBuilder
    private var loadingView: some View {
        VStack(spacing: 14) {
            if let openingProgress {
                ProgressView(value: openingProgress)
                    .tint(.accentColor)

                Text(openingStatusMessage)
                    .font(.headline)
                    .multilineTextAlignment(.center)

                if let openingSecondaryMessage, !openingSecondaryMessage.isEmpty {
                    Text(openingSecondaryMessage)
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }

                Text("\(Int((openingProgress * 100).rounded()))%")
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else {
                ProgressView(openingStatusMessage)

                if let openingSecondaryMessage, !openingSecondaryMessage.isEmpty {
                    Text(openingSecondaryMessage)
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: 320)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var shouldWaitForMediaOverlayPreparationBeforeOpening: Bool {
        switch book.mediaOverlayPreparationState {
        case .failed:
            return false
        case .pending, .processing:
            return true
        case .ready:
            return !BookAssetCacheService.hasOverlayManifest(for: book)
        }
    }

    private func readerPreferences() -> EPUBPreferences {
        let background = ReaderSettings.readingBackground(from: store.readingBackgroundRawValue)
        let backgroundColor = ReadiumNavigator.Color(hex: background.backgroundHex)
        let textColor = ReadiumNavigator.Color(hex: background.textHex)
        return EPUBPreferences(
            backgroundColor: backgroundColor,
            fontFamily: ReaderSettings.fontFamily(from: store.fontFamilyRawValue),
            fontSize: ReaderSettings.normalizedFontSize(store.fontSize),
            lineHeight: ReaderSettings.normalizedLineHeight(store.lineHeight),
            publisherStyles: false,
            scroll: true,
            textColor: textColor,
            theme: ReaderSettings.appTheme(from: store.themeRawValue).readiumTheme(for: colorScheme)
        )
    }

    /// Re-syncs the reading background with the theme. See
    /// `themeSyncedBackground` for when this is allowed to overwrite a
    /// user-chosen background.
    @MainActor
    private func applyThemeBackground(isThemeChange: Bool) {
        let background = Self.themeSyncedBackground(
            current: ReaderSettings.readingBackground(from: store.readingBackgroundRawValue),
            theme: ReaderSettings.appTheme(from: store.themeRawValue),
            colorScheme: colorScheme,
            isThemeChange: isThemeChange
        )
        if store.readingBackgroundRawValue != background.rawValue {
            store.readingBackgroundRawValue = background.rawValue
        }
    }

    /// The background to apply when the theme or colour scheme settles. An
    /// explicit theme change always resets to the theme default (White/Black,
    /// as Settings promises). Any other trigger — scene activation, a
    /// colour-scheme flip — only re-syncs a background that already *is* a theme
    /// default, so a deliberately chosen Sepia/Gray/Dark Gray survives
    /// backgrounding the app. Previously every foreground under the System
    /// theme silently reset it to White.
    nonisolated static func themeSyncedBackground(
        current: ReadingBackgroundOption,
        theme: AppThemeOption,
        colorScheme: ColorScheme,
        isThemeChange: Bool
    ) -> ReadingBackgroundOption {
        guard isThemeChange || current == .white || current == .black else {
            return current
        }
        return ReaderSettings.defaultBackground(forTheme: theme, colorScheme: colorScheme)
    }

    @ViewBuilder
    private func readyReaderView(for navigator: EPUBNavigatorViewController) -> some View {
        readerSettingsObservers(for: navigator) {
            navigatorHost(for: navigator)
            .onChange(of: playback.clips) { _, newClips in
                normalizedClipResourceHrefs = newClips.map { normalizedResourceHref(for: $0.textResourceHref) }
            }
            .onChange(of: playback.currentClipIndex) { oldIndex, newIndex in
                handleCurrentClipChange(oldIndex: oldIndex, newIndex: newIndex, navigator: navigator)
            }
            .onChange(of: playback.state) { oldValue, newValue in
                if oldValue.isPlaying && !newValue.isPlaying {
                    lastHandledPlaybackStartClipKey = nil
                    // Defer history off the immediate state change so the
                    // synchronous locator read does not block the tap repaint.
                    Task { @MainActor in
                        recordHistory(reason: .paused)
                    }
                    return
                }

                guard !oldValue.isPlaying, newValue.isPlaying else {
                    return
                }

                recordHistory(reason: .played)
                Task {
                    await handleClipPlaybackStartIfNeeded(with: navigator)
                }
            }
            .onChange(of: book.mediaOverlayPreparationState) { _, _ in
                Task {
                    await loadMediaOverlaysIfAvailable()
                }
            }
            .onChange(of: book.mediaOverlayJSONPath) { _, _ in
                Task {
                    await loadMediaOverlaysIfAvailable()
                }
            }
            .onPreferenceChange(NavigatorFramePreferenceKey.self) { navigatorFrame = $0 }
            .onPreferenceChange(PlaybackBarFramePreferenceKey.self) { playbackBarFrame = $0 }
        }
    }

    @ViewBuilder
    private func readerSettingsObservers<Content: View>(
        for navigator: EPUBNavigatorViewController,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .onChange(of: store.fontSize) { _, _ in
                Task {
                    await applyReaderPreferencesPreservingViewportAnchor(to: navigator)
                }
            }
            .onChange(of: store.lineHeight) { _, _ in
                Task {
                    await applyReaderPreferencesPreservingViewportAnchor(to: navigator)
                }
            }
            .onChange(of: store.fontFamilyRawValue) { _, _ in
                Task {
                    await applyReaderPreferencesPreservingViewportAnchor(to: navigator)
                }
            }
            .onChange(of: store.themeRawValue) { _, _ in
                applyThemeBackground(isThemeChange: true)
                applyReaderPreferences(to: navigator)
            }
            .onChange(of: store.readingBackgroundRawValue) { _, _ in
                applyReaderPreferences(to: navigator)
            }
            .onChange(of: store.readAloudColorRawValue) { _, _ in
                applyCurrentClipDecoration(with: navigator)
            }
            .onChange(of: store.playbackSpeed) { _, newValue in
                playback.setPlaybackRate(newValue)
            }
            .onChange(of: store.playbackJumpInterval) { _, newValue in
                playback.setJumpInterval(newValue)
            }
            .onChange(of: colorScheme) { _, _ in
                // iOS reports transient colorScheme values during app-switcher
                // snapshotting / scene transitions. Only react while the scene is
                // active so a spurious flip can't persist a black background.
                guard scenePhase == .active else {
                    return
                }
                if ReaderSettings.appTheme(from: store.themeRawValue) == .system {
                    applyThemeBackground(isThemeChange: false)
                    applyReaderPreferences(to: navigator)
                }
            }
    }

    @ViewBuilder
    private func navigatorHost(for navigator: EPUBNavigatorViewController) -> some View {
        EPUBNavigatorHost(
            navigator: navigator,
            onLocationDidChange: { locator in
                handleLocationDidChange(locator, navigator: navigator)
            },
            onAudioTap: { resourceHref, point in
                Task {
                    await playFromTappedPoint(resourceHref: resourceHref, point: point, navigator: navigator)
                }
            }
        )
        .background {
            GeometryReader { proxy in
                Color.clear
                    .preference(key: NavigatorFramePreferenceKey.self, value: proxy.frame(in: .global))
            }
        }
        .overlay {
            if isBottomControlPresented {
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        dismissBottomControls()
                    }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomInset(for: navigator)
        }
    }

    @ViewBuilder
    private func bottomInset(for navigator: EPUBNavigatorViewController) -> some View {
        if !playback.clips.isEmpty {
            MediaOverlayPlaybackBar(
                playback: playback,
                playbackSpeed: $store.playbackSpeed,
                playbackJumpInterval: store.playbackJumpInterval,
                fontSize: $store.fontSize,
                lineHeight: $store.lineHeight,
                fontFamilyRawValue: $store.fontFamilyRawValue,
                readingBackgroundRawValue: $store.readingBackgroundRawValue,
                customFontFamilies: customFontFamilies,
                isSpeedControlPresented: $isPlaybackSpeedControlPresented,
                isReaderSettingsControlPresented: $isReaderSettingsControlPresented,
                toggleSpeedControl: togglePlaybackSpeedControl,
                toggleReaderSettingsControl: toggleReaderSettingsControl,
                playPause: {
                    if playback.state.isPlaying {
                        playback.pause(reason: "playPauseButton.pause")
                    } else if playback.currentClipIndex != nil {
                        playback.play(reason: "playPauseButton.resumeCurrentClip")
                    } else {
                        Task {
                            await startPlaybackFromVisibleOrForwardPosition(with: navigator)
                        }
                    }
                },
                previous: {
                    Task {
                        await playback.jump(
                            by: -ReaderSettings.normalizedPlaybackJumpInterval(store.playbackJumpInterval),
                            reason: "playbackBar.previousButton"
                        )
                    }
                },
                next: {
                    Task {
                        await playback.jump(
                            by: ReaderSettings.normalizedPlaybackJumpInterval(store.playbackJumpInterval),
                            reason: "playbackBar.nextButton"
                        )
                    }
                }
            )
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .preference(key: PlaybackBarFramePreferenceKey.self, value: proxy.frame(in: .global))
                }
            }
        } else if let readAloudStatusMessage {
            ReadAloudStatusView(message: readAloudStatusMessage)
        }
    }

    @MainActor
    private func loadMediaOverlaysIfAvailable() async {
        // Guard the resume point: `playback.load` nils `currentClipIndex`, which
        // fires `handleCurrentClipChange` -> `persistLastPlayedClip`. Without
        // this guard a mid-session reload would clear the saved clip.
        //
        // This is a depth counter rather than a flag, for two reasons. A flag
        // had to be cleared on a trailing main-actor hop to outlive SwiftUI's
        // delivery of `.onChange`, which is a race: nothing guarantees the
        // reset loses to the change notification, and when it won, the saved
        // position was destroyed mid-session. And two reload triggers
        // (`mediaOverlayPreparationState` and `mediaOverlayJSONPath`) both fire
        // on a re-import, so a flag cleared by the first overlapping reload
        // unguarded the second. Counting keeps the guard up until the last
        // in-flight reload finishes, with no dependency on delivery timing.
        overlayReloadDepth += 1
        defer { overlayReloadDepth -= 1 }
        await playback.load(for: book, from: try? book.resolvedMediaOverlayJSONURL())
    }

    private var readAloudStatusMessage: String? {
        guard playback.clips.isEmpty else {
            return nil
        }

        switch book.mediaOverlayPreparationState {
        case .pending, .processing:
            return "Preparing read-aloud..."
        case .failed:
            if let reason = book.mediaOverlayPreparationError, !reason.isEmpty {
                return "Read-aloud is unavailable: \(reason) Return to Books and tap Refresh to retry."
            }
            return "Read-aloud is unavailable for this book. Return to Books and tap Refresh to retry."
        case .ready:
            // The book is marked ready, but the playback controller is the source
            // of truth for the cached manifest. A corrupt or stale cache surfaces
            // here as a load failure even though preparation state says ready.
            if case .failed = playback.state {
                return "Read-aloud is unavailable for this book. Return to Books and tap Refresh to retry."
            }
            return nil
        }
    }

    private func fontFamilyDeclarations() -> [AnyHTMLFontFamilyDeclaration] {
        bundledFontFamilyDeclarations() + CustomFontStore.fontFamilyDeclarations(customFontFamilies: customFontFamilies)
    }

    private func bundledFontFamilyDeclarations() -> [AnyHTMLFontFamilyDeclaration] {
        guard let regularFont = bundledFontURL(named: "Literata-VariableFont_opsz-wght.ttf"),
              let italicFont = bundledFontURL(named: "Literata-Italic-VariableFont_opsz-wght.ttf")
        else {
            return []
        }

        return [
            CSSFontFamilyDeclaration(
                fontFamily: "Literata",
                fontFaces: [
                    CSSFontFace(
                        file: regularFont,
                        style: .normal,
                        weight: .variable(200 ... 900)
                    ),
                    CSSFontFace(
                        file: italicFont,
                        style: .italic,
                        weight: .variable(200 ... 900)
                    ),
                ]
            )
            .eraseToAnyHTMLFontFamilyDeclaration(),
        ]
    }

    private func bundledFontURL(named filename: String) -> FileURL? {
        guard let url = Bundle.main.url(forResource: filename, withExtension: nil) else {
            return nil
        }
        return FileURL(url: url)
    }

    @MainActor
    private func applyReaderPreferences(to navigator: EPUBNavigatorViewController) {
        navigator.submitPreferences(readerPreferences())
    }

    @MainActor
    private func applyReaderPreferencesPreservingViewportAnchor(to navigator: EPUBNavigatorViewController) async {
        layoutPreferenceTransitionID += 1
        let transitionID = layoutPreferenceTransitionID

        // Coalesce rapid slider and font taps so only the latest reflow runs.
        try? await Task.sleep(nanoseconds: 50_000_000)
        guard transitionID == layoutPreferenceTransitionID else {
            return
        }

        let anchor = await currentViewportAnchor(with: navigator) ?? currentLocationReference
        beginSuppressingLocationPersistence()
        defer { endSuppressingLocationPersistence() }

        navigator.submitPreferences(readerPreferences())

        // Give Readium a brief moment to finish the internal reflow before restoring.
        try? await Task.sleep(nanoseconds: 80_000_000)
        guard transitionID == layoutPreferenceTransitionID,
              let anchor
        else {
            return
        }

        await restoreViewportAnchor(anchor, with: navigator)
        try? await Task.sleep(nanoseconds: 80_000_000)
    }

    @MainActor
    private func beginSuppressingLocationPersistence() {
        suppressedLocationPersistenceDepth += 1
    }

    @MainActor
    private func endSuppressingLocationPersistence() {
        suppressedLocationPersistenceDepth = max(0, suppressedLocationPersistenceDepth - 1)
    }

    private var isSuppressingLocationPersistence: Bool {
        suppressedLocationPersistenceDepth > 0
    }

    private var isBottomControlPresented: Bool {
        isPlaybackSpeedControlPresented || isReaderSettingsControlPresented
    }

    private func dismissBottomControls() {
        withAnimation(.easeInOut(duration: 0.2)) {
            isPlaybackSpeedControlPresented = false
            isReaderSettingsControlPresented = false
        }
    }

    private func togglePlaybackSpeedControl() {
        withAnimation(.easeInOut(duration: 0.2)) {
            let shouldPresent = !isPlaybackSpeedControlPresented
            isPlaybackSpeedControlPresented = shouldPresent
            if shouldPresent {
                isReaderSettingsControlPresented = false
            }
        }
    }

    private func toggleReaderSettingsControl() {
        withAnimation(.easeInOut(duration: 0.2)) {
            let shouldPresent = !isReaderSettingsControlPresented
            isReaderSettingsControlPresented = shouldPresent
            if shouldPresent {
                isPlaybackSpeedControlPresented = false
            }
        }
    }

    private func loadChapterItems(from publication: Publication) async -> [ChapterListItem] {
        let links = (try? await publication.tableOfContents().get()) ?? publication.readingOrder
        return flattenChapterLinks(links)
    }

    private func savedLocation() -> Locator? {
        guard let lastLocatorJSON = book.lastLocatorJSON else {
            return nil
        }
        return (try? Locator(jsonString: lastLocatorJSON)) ?? nil
    }

    @MainActor
    private func saveLocation(_ locator: Locator) {
        // Mutating the book already schedules a debounced save; a synchronous
        // full-state write per scroll tick would hitch the main thread.
        book.updateLastLocation(locator.jsonString)
    }

    @MainActor
    private func persistLastPlayedClip(immediately: Bool = false) {
        defer {
            if immediately {
                store.persistNow()
            }
        }

        guard let clip = playback.currentClip else {
            if ReaderView.shouldClearSavedClip(
                hasRestoredPlaybackState: hasRestoredPlaybackState,
                isReloadingOverlays: overlayReloadDepth > 0,
                hasLoadedClips: !playback.clips.isEmpty
            ) {
                book.clearLastPlayedClip()
            }
            return
        }

        book.updateLastPlayedClip(
            textResourceHref: normalizedResourceHref(for: clip.textResourceHref),
            fragmentID: clip.fragmentID,
            clipBegin: clip.clipBegin,
            clipEnd: clip.clipEnd
        )
    }

    /// Whether a nil current clip should clear the saved resume point.
    ///
    /// Only a genuine user stop should clear it. Three cases must NOT:
    /// - Before playback state has been restored (the book is still opening).
    /// - During a mid-session overlay reload, which transiently nils the clip
    ///   index while clips are rebuilt (e.g. a background re-import or cache
    ///   refresh). Clearing here wiped the saved position and stopped playback.
    /// - Whenever there are no clips loaded. Stopping playback leaves the clips
    ///   in place, so an empty clip list means they were torn down rather than
    ///   stopped. This is the load-bearing check: unlike the reload flag, it
    ///   reads observable state instead of inferring from timing, so it holds
    ///   even if SwiftUI delivers the clip-index change after the reload that
    ///   caused it has already returned.
    nonisolated static func shouldClearSavedClip(
        hasRestoredPlaybackState: Bool,
        isReloadingOverlays: Bool,
        hasLoadedClips: Bool
    ) -> Bool {
        hasRestoredPlaybackState && !isReloadingOverlays && hasLoadedClips
    }

    /// Whether the currently-playing clip should be attached to a
    /// bookmark/history snapshot taken at `visibleResourceHref`. It should only
    /// be attached when the clip narrates the resource the user is actually
    /// looking at; otherwise the snapshot mixes the visible page's chapter with
    /// a clip from a different chapter and later resolves to the wrong place.
    nonisolated static func shouldAttachClip(
        clipResourceHref: String,
        visibleResourceHref: String
    ) -> Bool {
        clipResourceHref == visibleResourceHref
    }

    @MainActor
    private func restoreLastPlayedClipSelectionIfAvailable(with navigator: EPUBNavigatorViewController) async {
        hasRestoredPlaybackState = true
        guard let restoredIndex = restoredLastPlayedClipIndex() else {
            navigator.apply(decorations: [], in: mediaOverlayDecorationGroup)
            return
        }

        playback.selectClip(at: restoredIndex, autoplay: false, reason: "restoreLastPlayedClip")
        await navigateToCurrentClip(with: navigator)
        if let clip = playback.currentClip {
            currentLocationReference = normalizedReference(for: clip.textResourceHref)
        }
        applyCurrentClipDecoration(with: navigator)
    }

    private func restoredLastPlayedClipIndex() -> Int? {
        guard book.lastPlayedClipBegin != nil else {
            return nil
        }

        return ClipLocationMatcher.savedPositionIndex(
            textResourceHref: book.lastPlayedTextResourceHref,
            fragmentID: book.lastPlayedFragmentID,
            clipBegin: book.lastPlayedClipBegin,
            clipEnd: book.lastPlayedClipEnd,
            clips: playback.clips,
            clipResourceHrefs: normalizedClipResourceHrefs,
            normalize: normalizedResourceHref(for:)
        )
    }

    @MainActor
    private func handleLocationDidChange(_ locator: Locator, navigator: EPUBNavigatorViewController) {
        currentLocationReference = normalizedReference(for: locator.href.string)
        currentChapterProgress = locator.locations.progression
        DebugLog.shared.log("[highlight] handleLocationDidChange currentLocation=\(currentLocationReference?.resourceHref ?? "nil") pending=\(String(describing: pendingDecorationClipKey))")
        applyDeferredCurrentClipDecorationIfNeeded(with: navigator)
        guard !isSuppressingLocationPersistence else {
            return
        }

        saveLocation(locator)
    }

    @MainActor
    private func navigateToCurrentClip(with navigator: EPUBNavigatorViewController) async {
        guard let clip = playback.currentClip,
              let locator = playbackLocator(for: clip)
        else {
            return
        }

        _ = await navigator.go(to: locator, options: .animated)
    }

    @MainActor
    private func navigateToClipResourceTop(_ clip: EPUBMediaOverlayClip, with navigator: EPUBNavigatorViewController) async {
        let reference = EPUBReference(
            resourceHref: normalizedResourceHref(for: clip.textResourceHref),
            fragmentID: nil
        )
        guard let locator = locator(for: reference) else {
            return
        }

        _ = await navigator.go(to: locator, options: .animated)
    }

    private var isCurrentLocationBookmarked: Bool {
        matchingBookmark() != nil
    }

    /// The bookmark representing the current reading position, if one exists.
    /// When a clip is active, matches on the clip's identity; otherwise matches
    /// a location bookmark in the same resource within a small progress window.
    private func matchingBookmark() -> Bookmark? {
        if let clip = playback.currentClip {
            let clipResourceHref = normalizedResourceHref(for: clip.textResourceHref)
            return book.bookmarks.first { bookmark in
                guard let bookmarkResourceHref = bookmark.textResourceHref else {
                    return false
                }
                return normalizedResourceHref(for: bookmarkResourceHref) == clipResourceHref &&
                    bookmark.fragmentID == clip.fragmentID &&
                    bookmark.clipBegin == clip.clipBegin &&
                    bookmark.clipEnd == clip.clipEnd
            }
        }

        guard let currentLocationReference else {
            return nil
        }

        return book.bookmarks.first { bookmark in
            guard bookmark.textResourceHref == nil,
                  let bookmarkResourceHref = bookmark.resourceHref,
                  normalizedResourceHref(for: bookmarkResourceHref) == currentLocationReference.resourceHref
            else {
                return false
            }

            let current = currentChapterProgress ?? 0
            let saved = bookmark.chapterProgress ?? 0
            return abs(current - saved) <= 0.01
        }
    }

    @MainActor
    private func toggleBookmarkAtCurrentLocation() {
        guard case .ready(_, let navigator) = state,
              let locator = navigator.currentLocation
        else {
            return
        }

        if let existing = matchingBookmark() {
            book.removeBookmark(id: existing.id)
            return
        }

        let snapshot = currentPositionSnapshot(for: locator)
        Task { @MainActor in
            let clipText = await readClipText(for: snapshot.clip, with: navigator)
            book.addBookmark(
                Bookmark(
                    chapterTitle: snapshot.chapterTitle,
                    locatorJSON: snapshot.locatorJSON,
                    resourceHref: snapshot.resourceHref,
                    chapterProgress: snapshot.chapterProgress,
                    clipText: clipText,
                    textResourceHref: snapshot.textResourceHref,
                    fragmentID: snapshot.fragmentID,
                    clipBegin: snapshot.clipBegin,
                    clipEnd: snapshot.clipEnd,
                    clipNumberInChapter: snapshot.clipNumberInChapter,
                    clipCountInChapter: snapshot.clipCountInChapter
                )
            )
        }
    }

    /// Snapshot of the current reading position shared by bookmark and history
    /// recording. Captures the locator and, when a clip is active, its identity
    /// and per-resource ordinal. The active `clip` is captured here so the
    /// asynchronous clip-text read reflects this exact position rather than
    /// whatever clip becomes current later (e.g. after a jump).
    private struct PositionSnapshot {
        var chapterTitle: String?
        var locatorJSON: String?
        var resourceHref: String?
        var chapterProgress: Double?
        var clip: EPUBMediaOverlayClip?
        var textResourceHref: String?
        var fragmentID: String?
        var clipBegin: Double?
        var clipEnd: Double?
        var clipNumberInChapter: Int?
        var clipCountInChapter: Int?
    }

    private func currentPositionSnapshot(for locator: Locator) -> PositionSnapshot {
        let reference = normalizedReference(for: locator.href.string)
        let chapterTitle = chapterItems.last { item in
            normalizedResourceHref(for: item.link.href) == reference.resourceHref
        }?.title

        var snapshot = PositionSnapshot(
            chapterTitle: chapterTitle,
            locatorJSON: locator.jsonString,
            resourceHref: reference.resourceHref,
            chapterProgress: locator.locations.progression
        )

        if let clipIndex = playback.currentClipIndex,
           playback.clips.indices.contains(clipIndex) {
            let clip = playback.clips[clipIndex]
            let clipResourceHref = normalizedResourceHref(for: clip.textResourceHref)

            // Only attach the playing clip when it belongs to the resource the
            // user is actually looking at. If they scrolled to another chapter
            // while a clip narrates, mixing the visible page's chapter/locator
            // with a mismatched clip records a position that later resolves to
            // the wrong place. In that case snapshot the visual position only.
            if Self.shouldAttachClip(clipResourceHref: clipResourceHref, visibleResourceHref: reference.resourceHref) {
                snapshot.clip = clip
                snapshot.textResourceHref = clip.textResourceHref
                snapshot.fragmentID = clip.fragmentID
                snapshot.clipBegin = clip.clipBegin
                snapshot.clipEnd = clip.clipEnd

                let chapterClipIndices = playback.clips.indices.filter { index in
                    normalizedResourceHref(for: playback.clips[index].textResourceHref) == clipResourceHref
                }
                snapshot.clipCountInChapter = chapterClipIndices.count
                snapshot.clipNumberInChapter = chapterClipIndices.firstIndex(of: clipIndex).map { $0 + 1 }
            }
        }

        return snapshot
    }

    @MainActor
    private func recordHistory(reason: HistoryEventReason) {
        guard case .ready(_, let navigator) = state,
              let locator = navigator.currentLocation
        else {
            return
        }

        // A "jumped from" breadcrumb is only meaningful when there is a settled
        // clip to return to. During transient moments (e.g. a chapter-boundary
        // auto-advance) the index can momentarily be unset, which would record a
        // misleading position; skip those.
        if reason == .jumpedFrom, playback.currentClipIndex == nil {
            return
        }

        let snapshot = currentPositionSnapshot(for: locator)
        Task { @MainActor in
            let clipText = await readClipText(for: snapshot.clip, with: navigator)
            let entry = HistoryEntry(
                reason: reason.label,
                chapterTitle: snapshot.chapterTitle,
                locatorJSON: snapshot.locatorJSON,
                resourceHref: snapshot.resourceHref,
                chapterProgress: snapshot.chapterProgress,
                clipText: clipText,
                textResourceHref: snapshot.textResourceHref,
                fragmentID: snapshot.fragmentID,
                clipBegin: snapshot.clipBegin,
                clipEnd: snapshot.clipEnd,
                clipNumberInChapter: snapshot.clipNumberInChapter,
                clipCountInChapter: snapshot.clipCountInChapter
            )

            book.recordHistory(
                entry,
                isSamePosition: isSameHistoryPosition,
                dropPriorMatchingSameReason: reason == .jumpedFrom
            )
        }
    }

    private func isSameHistoryPosition(_ lhs: HistoryEntry, _ rhs: HistoryEntry) -> Bool {
        if lhs.textResourceHref != nil || rhs.textResourceHref != nil {
            return lhs.textResourceHref == rhs.textResourceHref &&
                lhs.fragmentID == rhs.fragmentID &&
                lhs.clipBegin == rhs.clipBegin &&
                lhs.clipEnd == rhs.clipEnd
        }

        return lhs.resourceHref == rhs.resourceHref &&
            abs((lhs.chapterProgress ?? 0) - (rhs.chapterProgress ?? 0)) <= 0.01
    }

    @MainActor
    private func readClipText(for clip: EPUBMediaOverlayClip?, with navigator: EPUBNavigatorViewController) async -> String? {
        guard let clip,
              let fragmentID = clip.fragmentID,
              !fragmentID.isEmpty
        else {
            return nil
        }

        let fragmentIDLiteral = javaScriptStringLiteral(fragmentID)
        let script = """
        (() => {
          const element = document.getElementById(\(fragmentIDLiteral));
          if (!element) {
            return "";
          }
          return (element.textContent || "").replace(/\\s+/g, " ").trim();
        })();
        """

        let result = await navigator.evaluateJavaScript(script)
        guard case .success(let value) = result,
              let text = value as? String,
              !text.isEmpty
        else {
            return nil
        }
        return text
    }

    /// Records a "jumped from" breadcrumb, then navigates to a bookmark or
    /// history entry — preferring its clip when one still resolves, else its
    /// saved locator.
    @MainActor
    private func goToSavedPosition(
        _ record: some SavedPositionRecord,
        navigator: EPUBNavigatorViewController
    ) async {
        recordHistory(reason: .jumpedFrom)

        if let clipIndex = savedPositionClipIndex(
            textResourceHref: record.textResourceHref,
            fragmentID: record.fragmentID,
            clipBegin: record.clipBegin,
            clipEnd: record.clipEnd
        ) {
            let wasPlaying = playback.state.isPlaying
            let clip = playback.clips[clipIndex]
            pendingChapterEntryPlaybackStartClipKey = clip.identityKey
            if let locator = playbackLocator(for: clip) {
                _ = await navigator.go(to: locator, options: .animated)
            }
            playback.selectClip(at: clipIndex, autoplay: wasPlaying, reason: "savedPositionSelect")
            applyCurrentClipDecoration(with: navigator)
            return
        }

        guard let locatorJSON = record.locatorJSON,
              let locator = (try? Locator(jsonString: locatorJSON)) ?? nil
        else {
            return
        }
        _ = await navigator.go(to: locator, options: .animated)
    }

    private func savedPositionClipIndex(
        textResourceHref: String?,
        fragmentID: String?,
        clipBegin: Double?,
        clipEnd: Double?
    ) -> Int? {
        ClipLocationMatcher.savedPositionIndex(
            textResourceHref: textResourceHref,
            fragmentID: fragmentID,
            clipBegin: clipBegin,
            clipEnd: clipEnd,
            clips: playback.clips,
            clipResourceHrefs: normalizedClipResourceHrefs,
            normalize: normalizedResourceHref(for:)
        )
    }

    @MainActor
    private func selectChapter(_ item: ChapterListItem, navigator: EPUBNavigatorViewController) async {
        recordHistory(reason: .jumpedFrom)
        let wasPlaying = playback.state.isPlaying
        if let clipIndex = firstClipIndex(for: item.link) {
            let clip = playback.clips[clipIndex]
            pendingChapterEntryPlaybackStartClipKey = clip.identityKey
            _ = await navigator.go(to: item.link, options: .animated)
            playback.selectClip(at: clipIndex, autoplay: wasPlaying, reason: "chapterSelect")
            applyCurrentClipDecoration(with: navigator)
            return
        }

        if wasPlaying {
            playback.pause(reason: "chapterSelect.noClipMatch")
        }

        _ = await navigator.go(to: item.link, options: .animated)

        guard wasPlaying else {
            return
        }

        await startPlaybackFromVisibleOrForwardPosition(with: navigator)
    }

    @MainActor
    private func startPlaybackFromVisibleOrForwardPosition(with navigator: EPUBNavigatorViewController) async {
        let targetClipIndex = await resolvedPlaybackStartClipIndex(with: navigator)
        if let targetClipIndex,
           playback.currentClipIndex != targetClipIndex {
            playback.selectClip(at: targetClipIndex, autoplay: true, reason: "startPlaybackFromVisibleOrForwardPosition")
        } else if playback.currentClipIndex != nil {
            playback.play(reason: "startPlaybackFromVisibleOrForwardPosition.resumeCurrentClip")
        }
    }

    @MainActor
    private func handleClipPlaybackStartIfNeeded(with navigator: EPUBNavigatorViewController) async {
        guard playback.state.isPlaying,
              let currentClip = playback.currentClip
        else {
            return
        }

        let clipKey = currentClip.identityKey
        let usesChapterEntryScrollBehavior = pendingChapterEntryPlaybackStartClipKey == clipKey
        guard lastHandledPlaybackStartClipKey != clipKey else {
            return
        }
        lastHandledPlaybackStartClipKey = clipKey
        if usesChapterEntryScrollBehavior {
            pendingChapterEntryPlaybackStartClipKey = nil
        }

        if currentClip.fragmentID?.isEmpty != false {
            if !(await isCurrentClipResourceVisible(with: navigator, clip: currentClip)) {
                if usesChapterEntryScrollBehavior {
                    await navigateToClipResourceTop(currentClip, with: navigator)
                } else {
                    await navigateToCurrentClip(with: navigator)
                }
            }
            return
        }

        if !(await isCurrentClipResourceVisible(with: navigator, clip: currentClip)) {
            if usesChapterEntryScrollBehavior {
                await navigateToClipResourceTop(currentClip, with: navigator)
            } else {
                await navigateToCurrentClip(with: navigator)
            }
        }

        _ = await repositionCurrentClipForPlaybackIfNeeded(
            with: navigator,
            visibleBottomFraction: navigatorVisibleBottomFraction,
            pinCurrentClipToPreferredTop: !usesChapterEntryScrollBehavior
        )
    }

    @MainActor
    private func playFromTappedPoint(resourceHref: String, point: CGPoint, navigator: EPUBNavigatorViewController) async {
        let normalizedResource = normalizedResourceHref(for: resourceHref)
        guard let clipIndex = await resolvedTappedClipIndex(
            resourceHref: normalizedResource,
            point: point,
            navigator: navigator
        ) else {
            DebugLog.shared.log("[highlight] playFromTappedPoint tapped=\(normalizedResource) resolvedClip=nil (ignored)")
            return
        }

        DebugLog.shared.log("[highlight] playFromTappedPoint tapped=\(normalizedResource) resolvedClip=\(clipIndex) key=\(playback.clips[clipIndex].identityKey)")
        recordHistory(reason: .jumpedFrom)
        playback.selectClip(at: clipIndex, autoplay: true, reason: "audioTap")
        applyCurrentClipDecoration(with: navigator)
    }

    @MainActor
    private func resolvedTappedClipIndex(
        resourceHref: String,
        point: CGPoint,
        navigator: EPUBNavigatorViewController
    ) async -> Int? {
        let playableIDs = playableFragmentIDs(for: resourceHref)
        if !playableIDs.isEmpty,
           let fragmentID = await playableFragmentID(at: point, fragmentIDs: playableIDs, navigator: navigator),
           let clipIndex = exactClipIndex(for: EPUBReference(resourceHref: resourceHref, fragmentID: fragmentID)) {
            return clipIndex
        }

        // A tap that doesn't land on (or near) a narrated word is intentionally
        // ignored rather than snapping to the resource's first clip, which used
        // to yank the reader to the chapter start on off-target taps.
        return nil
    }

    @MainActor
    private func playableFragmentID(
        at point: CGPoint,
        fragmentIDs: [String],
        navigator: EPUBNavigatorViewController
    ) async -> String? {
        let fragmentIDsLiteral = javaScriptArrayLiteral(fragmentIDs)
        let script = """
        (() => {
          const fragmentIDs = \(fragmentIDsLiteral);
          const x = \(String(Double(point.x)));
          const y = \(String(Double(point.y)));

          // Hit-test against per-line rectangles (getClientRects), which hug the
          // rendered glyphs the same way Readium draws its highlight. The single
          // getBoundingClientRect() box is avoided because a multi-line inline
          // phrase collapses into one full-width rectangle that includes the
          // empty space before a mid-line start and after a mid-line end.

          // Distance from point (x, y) to a rectangle (0 when inside).
          function pointRectDistance(rect) {
            const dx = Math.max(rect.left - x, 0, x - rect.right);
            const dy = Math.max(rect.top - y, 0, y - rect.bottom);
            return Math.sqrt(dx * dx + dy * dy);
          }

          var containing = null;
          var containingScore = Infinity; // distance from tap to containing line's center
          var nearest = null;
          var nearestDistance = Infinity;
          var nearestLineHeight = 0; // line height of the nearest fragment's closest line

          for (const fragmentID of fragmentIDs) {
            const element = document.getElementById(fragmentID);
            if (!element) {
              continue;
            }

            const style = window.getComputedStyle(element);
            if (style.display === 'none' || style.visibility === 'hidden') {
              continue;
            }

            const lineRects = Array.from(element.getClientRects())
              .filter(r => r.width > 0 || r.height > 0);
            if (lineRects.length === 0) {
              continue;
            }

            var minDistance = Infinity;
            var minDistanceLineHeight = 0;
            for (const r of lineRects) {
              const distance = pointRectDistance(r);
              if (distance < minDistance) {
                minDistance = distance;
                minDistanceLineHeight = r.height;
              }
              if (y >= r.top && y <= r.bottom && x >= r.left && x <= r.right) {
                // Disambiguate overlapping containers by preferring the line
                // whose center is closest to the tap.
                const cx = (r.left + r.right) / 2;
                const cy = (r.top + r.bottom) / 2;
                const score = Math.sqrt((cx - x) * (cx - x) + (cy - y) * (cy - y));
                if (score < containingScore) {
                  containingScore = score;
                  containing = fragmentID;
                }
              }
            }

            // Nearest by point-to-rect distance (considers both X and Y).
            if (minDistance < nearestDistance) {
              nearestDistance = minDistance;
              nearest = fragmentID;
              nearestLineHeight = minDistanceLineHeight;
            }
          }

          // A tap inside a word's line rect always resolves. Otherwise only
          // accept the nearest word when the tap is within about one line
          // height of it, so taps in blank margins/gaps (e.g. the whitespace
          // around a chapter heading) resolve to nothing instead of snapping
          // to the closest — often the chapter's first — clip.
          const nearestPad = nearestLineHeight > 0 ? nearestLineHeight : 24;
          const resolved = containing ?? (nearestDistance <= nearestPad ? nearest : null);
          return JSON.stringify({ fragmentID: resolved });
        })();
        """

        let result = await navigator.evaluateJavaScript(script)
        guard case .success(let value) = result,
              let json = value as? String,
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let fragmentID = object["fragmentID"] as? String,
              !fragmentID.isEmpty
        else {
            return nil
        }
        return fragmentID
    }

    private func exactClipIndex(for reference: EPUBReference) -> Int? {
        ClipLocationMatcher.exactIndex(
            resourceHref: reference.resourceHref,
            fragmentID: reference.fragmentID,
            clips: playback.clips,
            clipResourceHrefs: normalizedClipResourceHrefs
        )
    }

    private func firstClipIndex(for link: ReadiumShared.Link) -> Int? {
        firstClipIndex(for: normalizedReference(for: link.href))
    }

    private func firstClipIndex(for reference: EPUBReference) -> Int? {
        ClipLocationMatcher.firstIndex(
            resourceHref: reference.resourceHref,
            fragmentID: reference.fragmentID,
            clips: playback.clips,
            clipResourceHrefs: normalizedClipResourceHrefs
        )
    }

    private func firstClipIndex(forResourceHref resourceHref: String) -> Int? {
        ClipLocationMatcher.firstIndex(
            resourceHref: resourceHref,
            clipResourceHrefs: normalizedClipResourceHrefs
        )
    }

    private func firstClipIndex(afterResourceHref resourceHref: String) -> Int? {
        ClipLocationMatcher.firstIndexAfterResource(
            resourceHref,
            readingOrderIndex: readingOrderIndex,
            clipResourceHrefs: normalizedClipResourceHrefs
        )
    }

    private func normalizedReference(for href: String) -> EPUBReference {
        let normalized = (AnyURL(string: href)?.normalized.string ?? href)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parts = normalized.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let rawResourceHref = parts.first.map(String.init) ?? ""
        let rawFragmentID = parts.count > 1 ? String(parts[1]) : nil
        // Navigator locators arrive percent-encoded while SMIL-derived clip
        // hrefs are already decoded; compare both in decoded form.
        let resourceHref = rawResourceHref.removingPercentEncoding ?? rawResourceHref
        let fragmentID = rawFragmentID.map { $0.removingPercentEncoding ?? $0 }
        return EPUBReference(resourceHref: resourceHref, fragmentID: fragmentID)
    }

    private func normalizedResourceHref(for href: String) -> String {
        normalizedReference(for: href).resourceHref
    }

    private var navigatorVisibleBottom: CGFloat {
        guard !navigatorFrame.isNull,
              !navigatorFrame.isEmpty
        else {
            return .greatestFiniteMagnitude
        }

        guard !playbackBarFrame.isNull,
              !playbackBarFrame.isEmpty
        else {
            return navigatorFrame.height
        }

        let visibleBottom = playbackBarFrame.minY - navigatorFrame.minY
        return min(max(visibleBottom, 0), navigatorFrame.height)
    }

    private var navigatorVisibleBottomFraction: CGFloat {
        guard !navigatorFrame.isNull,
              !navigatorFrame.isEmpty,
              navigatorFrame.height > 0
        else {
            return 1
        }

        return min(max(navigatorVisibleBottom / navigatorFrame.height, 0), 1)
    }

    /// Reference used to highlight the active chapter. Prefers the current
    /// clip's location so the chapters list tracks read-aloud playback even when
    /// the user has scrolled away; falls back to the visible reading position.
    private var activeChapterReference: EPUBReference? {
        if let clip = playback.currentClip {
            return normalizedReference(for: clip.textResourceHref)
        }
        return currentLocationReference
    }

    /// Recomputes `cachedActiveChapterItemID`. Deliberately not a computed
    /// property: it scans the whole TOC calling the URL-parsing
    /// `normalizedReference` up to twice per item, and `body` re-evaluates on
    /// every unrelated state change (font size, scroll position, playback
    /// tick), so as a computed property this ran hundreds of times a second
    /// during read-aloud. Called explicitly from the few places that can
    /// actually change the answer.
    @MainActor
    private func refreshActiveChapterItemID() {
        guard let activeChapterReference else {
            cachedActiveChapterItemID = nil
            return
        }

        if let exactMatch = chapterItems.last(where: { item in
            normalizedReference(for: item.link.href) == activeChapterReference
        }) {
            cachedActiveChapterItemID = exactMatch.id
            return
        }

        cachedActiveChapterItemID = chapterItems.last(where: { item in
            normalizedResourceHref(for: item.link.href) == activeChapterReference.resourceHref
        })?.id
    }

    @MainActor
    private func handleCurrentClipChange(oldIndex: Int?, newIndex: Int?, navigator: EPUBNavigatorViewController) {
        let logOldClipKey = oldIndex.flatMap { playback.clips.indices.contains($0) ? playback.clips[$0].identityKey : nil }
        let logNewClipKey = newIndex.flatMap { playback.clips.indices.contains($0) ? playback.clips[$0].identityKey : nil }
        let logOldResource = oldIndex.flatMap { playback.clips.indices.contains($0) ? normalizedResourceHref(for: playback.clips[$0].textResourceHref) : nil }
        let logNewResource = newIndex.flatMap { playback.clips.indices.contains($0) ? normalizedResourceHref(for: playback.clips[$0].textResourceHref) : nil }
        DebugLog.shared.log("[highlight] handleCurrentClipChange \(String(describing: oldIndex)) -> \(String(describing: newIndex)) | oldRes=\(String(describing: logOldResource)) newRes=\(String(describing: logNewResource)) | currentLocation=\(String(describing: currentLocationReference?.resourceHref)) | oldKey=\(String(describing: logOldClipKey)) newKey=\(String(describing: logNewClipKey))")
        applyCurrentClipDecoration(with: navigator)
        persistLastPlayedClip()
        refreshActiveChapterItemID()

        guard let newIndex,
              playback.clips.indices.contains(newIndex)
        else {
            return
        }

        let newClip = playback.clips[newIndex]
        let newClipKey = newClip.identityKey
        var markedChapterEntryPlaybackStart = false
        if let oldIndex,
           playback.clips.indices.contains(oldIndex) {
            let oldResourceHref = normalizedResourceHref(for: playback.clips[oldIndex].textResourceHref)
            let newResourceHref = normalizedResourceHref(for: newClip.textResourceHref)
            if oldResourceHref != newResourceHref,
               firstClipIndex(forResourceHref: newResourceHref) == newIndex {
                pendingChapterEntryPlaybackStartClipKey = newClipKey
                markedChapterEntryPlaybackStart = true
            }
        }

        if !markedChapterEntryPlaybackStart,
           pendingChapterEntryPlaybackStartClipKey != nil,
           pendingChapterEntryPlaybackStartClipKey != newClipKey {
            pendingChapterEntryPlaybackStartClipKey = nil
        }

        if playback.state.isPlaying,
           oldIndex != newIndex {
            Task {
                await handleClipPlaybackStartIfNeeded(with: navigator)
            }
        }
    }

    private func playbackLocator(for clip: EPUBMediaOverlayClip) -> Locator? {
        locator(for: EPUBReference(resourceHref: clip.textResourceHref, fragmentID: clip.fragmentID))
    }

    private func locator(for reference: EPUBReference) -> Locator? {
        guard let href = RelativeURL(epubHREF: reference.resourceHref) else {
            return nil
        }

        return Locator(
            href: href,
            mediaType: .xhtml,
            locations: Locator.Locations(
                fragments: reference.fragmentID.map { [$0] } ?? []
            )
        )
    }

    @MainActor
    private func isCurrentClipResourceVisible(with navigator: EPUBNavigatorViewController, clip: EPUBMediaOverlayClip) async -> Bool {
        guard let visibleLocator = await navigator.firstVisibleElementLocator() else {
            return false
        }

        return normalizedResourceHref(for: visibleLocator.href.string) == normalizedResourceHref(for: clip.textResourceHref)
    }

    @MainActor
    private func repositionCurrentClipForPlaybackIfNeeded(
        with navigator: EPUBNavigatorViewController,
        visibleBottomFraction: CGFloat,
        pinCurrentClipToPreferredTop: Bool
    ) async {
        guard let currentClip = playback.currentClip,
              let fragmentID = currentClip.fragmentID,
              !fragmentID.isEmpty
        else {
            return
        }

        let fragmentIDLiteral = javaScriptStringLiteral(fragmentID)
        let visibleBottomFractionLiteral = String(Double(min(max(visibleBottomFraction, 0), 1)))
        let pinCurrentClipToPreferredTopLiteral = pinCurrentClipToPreferredTop ? "true" : "false"
        let script = """
        (() => {
          const visibleBottomFraction = Math.min(Math.max(\(visibleBottomFractionLiteral), 0), 1);
          const pinCurrentClipToPreferredTop = \(pinCurrentClipToPreferredTopLiteral);
          const visibleBottom = window.innerHeight * visibleBottomFraction;
          const visibleHeight = Math.max(visibleBottom, 1);
          const preferredTop = visibleHeight * 0.05;
          const nextTextPartThreshold = visibleBottom * 0.90;

          const startElement = document.getElementById(\(fragmentIDLiteral));
          if (!startElement) {
            return;
          }

          const startStyle = window.getComputedStyle(startElement);
          if (startStyle.display === 'none' || startStyle.visibility === 'hidden') {
            return;
          }

          const isVisible = element => {
            if (!element) {
              return false;
            }

            const style = window.getComputedStyle(element);
            if (style.display === 'none' || style.visibility === 'hidden') {
              return false;
            }

            const rect = element.getBoundingClientRect();
            return rect.width > 0 || rect.height > 0;
          };

          const currentRect = startElement.getBoundingClientRect();

          // Find the next on-screen text part that follows the current clip, so we
          // can scroll ahead before the current clip's tail slides off the bottom.
          //
          // querySelectorAll('[id]') returns every id-bearing element in DOM order,
          // NOT just sibling text parts. Around startElement that list also contains its
          // OWN descendants (Kobo wraps each sentence in nested <span id="kobo.x.y">
          // children) and its ancestor wrappers. Both share the current clip's bounding
          // box, so measuring them would compare the bottom threshold against the CURRENT
          // clip's own geometry and conclude nothing needed scrolling.
          //
          // To get a genuinely-following part we skip any candidate that is:
          //   1. not visible,
          //   2. a descendant of the current clip (startElement.contains), or
          //   3. an ancestor/wrapper of the current clip (candidate.contains).
          // A following sibling sentence that continues on the SAME visual line shares
          // currentRect.top, so we accept candidates at or below it (>=), not only the
          // ones that start strictly lower — otherwise same-line next sentences get
          // skipped and a later, off-screen part is measured instead.
          const nextTextPartElement = (() => {
            const identifiedElements = Array.from(document.querySelectorAll('[id]'));
            const currentIndex = identifiedElements.indexOf(startElement);
            if (currentIndex < 0) {
              return null;
            }

            for (let index = currentIndex + 1; index < identifiedElements.length; index += 1) {
              const candidate = identifiedElements[index];
              if (isVisible(candidate)
                  && !startElement.contains(candidate)
                  && !candidate.contains(startElement)
                  && candidate.getBoundingClientRect().top >= currentRect.top) {
                return candidate;
              }
            }

            return null;
          })();
          const nextTextPartRect = nextTextPartElement?.getBoundingClientRect() ?? null;
          const nextTextPartTooCloseToBottom = nextTextPartRect !== null && nextTextPartRect.top >= nextTextPartThreshold;
          const currentStartBeforePreferredTop = currentRect.top < preferredTop;
          const currentStartPastVisibleBottom = currentRect.top >= visibleBottom;

          if (!nextTextPartTooCloseToBottom && (!pinCurrentClipToPreferredTop || !currentStartBeforePreferredTop && !currentStartPastVisibleBottom)) {
            return;
          }

          const targetTop = pinCurrentClipToPreferredTop ? preferredTop : Math.max(0, Math.min(currentRect.top, preferredTop));
          const delta = currentRect.top - targetTop;
          if (Math.abs(delta) <= 2) {
            return;
          }

          window.scrollBy({ top: delta, behavior: 'smooth' });
        })();
        """

        _ = await navigator.evaluateJavaScript(script)
    }

    /// Scrolls the current clip to near the top only when it is currently
    /// off screen. Used after a paused auto-rewind moves the highlight to an
    /// earlier sentence that may have scrolled out of view; unlike
    /// `repositionCurrentClipForPlaybackIfNeeded` it never scrolls ahead based
    /// on the following text part.
    @MainActor
    private func repositionCurrentClipIntoViewIfOffscreen(
        with navigator: EPUBNavigatorViewController,
        visibleBottomFraction: CGFloat
    ) async {
        guard let currentClip = playback.currentClip,
              let fragmentID = currentClip.fragmentID,
              !fragmentID.isEmpty
        else {
            return
        }

        // Cross-resource rewinds need the target chapter rendered before the
        // fragment can be measured; navigating also repaints the deferred
        // highlight via handleLocationDidChange.
        if !(await isCurrentClipResourceVisible(with: navigator, clip: currentClip)) {
            await navigateToCurrentClip(with: navigator)
        }

        let fragmentIDLiteral = javaScriptStringLiteral(fragmentID)
        let visibleBottomFractionLiteral = String(Double(min(max(visibleBottomFraction, 0), 1)))
        let script = """
        (() => {
          const visibleBottomFraction = Math.min(Math.max(\(visibleBottomFractionLiteral), 0), 1);
          const visibleBottom = window.innerHeight * visibleBottomFraction;
          const visibleHeight = Math.max(visibleBottom, 1);
          const preferredTop = visibleHeight * 0.05;

          const startElement = document.getElementById(\(fragmentIDLiteral));
          if (!startElement) {
            return;
          }

          const startStyle = window.getComputedStyle(startElement);
          if (startStyle.display === 'none' || startStyle.visibility === 'hidden') {
            return;
          }

          const currentRect = startElement.getBoundingClientRect();
          const isOffscreen = currentRect.top < 0 || currentRect.top >= visibleBottom;
          if (!isOffscreen) {
            return;
          }

          const delta = currentRect.top - preferredTop;
          if (Math.abs(delta) <= 2) {
            return;
          }

          window.scrollBy({ top: delta, behavior: 'smooth' });
        })();
        """

        _ = await navigator.evaluateJavaScript(script)
    }

    @MainActor
    private func currentViewportAnchor(with navigator: EPUBNavigatorViewController) async -> EPUBReference? {
        let visibleBottomFractionLiteral = String(Double(min(max(navigatorVisibleBottomFraction, 0), 1)))
        let script = """
        (() => {
          const href = window.location.pathname.replace(/^\\//, '');
          if (!href) {
            return null;
          }

          const visibleBottomFraction = Math.min(Math.max(\(visibleBottomFractionLiteral), 0), 1);
          const visibleBottom = Math.max(window.innerHeight * visibleBottomFraction, 1);
          const sampleRatios = [0.08, 0.12, 0.18, 0.24, 0.32];
          const centerX = Math.min(Math.max(window.innerWidth * 0.5, 1), Math.max(window.innerWidth - 1, 1));

          const nearestIdentifiedElement = element => {
            let node = element;
            while (node) {
              if (node.id) {
                return node;
              }
              node = node.parentElement;
            }
            return null;
          };

          for (const ratio of sampleRatios) {
            const y = Math.min(Math.max(visibleBottom * ratio, 1), Math.max(visibleBottom - 1, 1));
            const element = nearestIdentifiedElement(document.elementFromPoint(centerX, y));
            if (element) {
              return { href, fragmentID: element.id };
            }
          }

          const candidates = Array.from(document.querySelectorAll('[id]'));
          let firstVisible = null;
          for (const element of candidates) {
            const style = window.getComputedStyle(element);
            if (style.display === 'none' || style.visibility === 'hidden') {
              continue;
            }

            const rect = element.getBoundingClientRect();
            if (!(rect.bottom > 0 && rect.top < visibleBottom)) {
              continue;
            }

            if (!firstVisible || rect.top < firstVisible.top) {
              firstVisible = { top: rect.top, fragmentID: element.id };
            }
          }

          return firstVisible ? { href, fragmentID: firstVisible.fragmentID } : { href, fragmentID: null };
        })();
        """

        let result = await navigator.evaluateJavaScript(script)
        guard case .success(let value) = result,
              let payload = value as? [String: Any],
              let href = payload["href"] as? String
        else {
            return nil
        }

        let fragmentID = (payload["fragmentID"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return EPUBReference(resourceHref: normalizedResourceHref(for: href), fragmentID: fragmentID)
    }

    @MainActor
    private func restoreViewportAnchor(_ anchor: EPUBReference, with navigator: EPUBNavigatorViewController) async {
        if let fragmentID = anchor.fragmentID,
           await scrollFragmentIntoPreferredPosition(fragmentID, with: navigator) {
            return
        }

        guard let locator = locator(for: anchor) else {
            return
        }

        _ = await navigator.go(to: locator, options: .animated)
    }

    @MainActor
    private func scrollFragmentIntoPreferredPosition(_ fragmentID: String, with navigator: EPUBNavigatorViewController) async -> Bool {
        let fragmentIDLiteral = javaScriptStringLiteral(fragmentID)
        let visibleBottomFractionLiteral = String(Double(min(max(navigatorVisibleBottomFraction, 0), 1)))
        let script = """
        (() => {
          const element = document.getElementById(
            \(fragmentIDLiteral)
          );
          if (!element) {
            return false;
          }

          const style = window.getComputedStyle(element);
          if (style.display === 'none' || style.visibility === 'hidden') {
            return false;
          }

          const visibleBottomFraction = Math.min(Math.max(\(visibleBottomFractionLiteral), 0), 1);
          const visibleBottom = Math.max(window.innerHeight * visibleBottomFraction, 1);
          const targetTop = visibleBottom * 0.08;
          const rect = element.getBoundingClientRect();
          window.scrollTo({ top: window.scrollY + rect.top - targetTop, behavior: 'auto' });
          return true;
        })();
        """

        let result = await navigator.evaluateJavaScript(script)
        guard case .success(let value) = result,
              let didScroll = value as? Bool
        else {
            return false
        }

        return didScroll
    }

    private func playableFragmentIDs(for resourceHref: String) -> [String] {
        var fragmentIDs: [String] = []
        var seen = Set<String>()

        for clip in playback.clips {
            guard normalizedResourceHref(for: clip.textResourceHref) == resourceHref,
                  let fragmentID = clip.fragmentID,
                  !fragmentID.isEmpty,
                  seen.insert(fragmentID).inserted
            else {
                continue
            }

            fragmentIDs.append(fragmentID)
        }

        return fragmentIDs
    }

    private enum PlayableViewportPosition: String, CaseIterable {
        // Declaration order is the playback-start preference: a visible
        // fragment first, then the nearest one above, then the next one below.
        case inViewport
        case before
        case after
    }

    @MainActor
    private func resolvedPlaybackStartClipIndex(with navigator: EPUBNavigatorViewController) async -> Int? {
        guard let visibleLocator = await navigator.firstVisibleElementLocator() else {
            return nil
        }

        let visibleResourceHref = normalizedResourceHref(for: visibleLocator.href.string)
        let playableIDs = playableFragmentIDs(for: visibleResourceHref)

        if !playableIDs.isEmpty {
            let positionedFragmentIDs = await playableFragmentIDsByViewportPosition(
                fragmentIDs: playableIDs,
                navigator: navigator
            )

            for position in PlayableViewportPosition.allCases {
                if let fragmentID = positionedFragmentIDs[position],
                   let clipIndex = exactClipIndex(for: EPUBReference(
                       resourceHref: visibleResourceHref,
                       fragmentID: fragmentID
                   )) {
                    return clipIndex
                }
            }
        }

        if let laterClipIndex = firstClipIndex(afterResourceHref: visibleResourceHref) {
            return laterClipIndex
        }

        return nil
    }

    @MainActor
    private func playableFragmentIDsByViewportPosition(
        fragmentIDs: [String],
        navigator: EPUBNavigatorViewController
    ) async -> [PlayableViewportPosition: String] {
        let fragmentIDsLiteral = javaScriptArrayLiteral(fragmentIDs)
        let visibleBottomFractionLiteral = String(Double(min(max(navigatorVisibleBottomFraction, 0), 1)))
        let script = """
        (() => {
          const fragmentIDs = \(fragmentIDsLiteral);
          const visibleBottomFraction = Math.min(Math.max(\(visibleBottomFractionLiteral), 0), 1);
          const visibleBottom = Math.max(window.innerHeight * visibleBottomFraction, 1);

          var firstVisible = null;
          var nearestBefore = null;
          var firstForward = null;

          for (const fragmentID of fragmentIDs) {
            const element = document.getElementById(fragmentID);
            if (!element) {
              continue;
            }

            const style = window.getComputedStyle(element);
            if (style.display === 'none' || style.visibility === 'hidden') {
              continue;
            }

            const rect = element.getBoundingClientRect();
            if (rect.bottom > 0 && rect.top < visibleBottom) {
              if (!firstVisible || rect.top < firstVisible.top) {
                firstVisible = { top: rect.top, fragmentID };
              }
            } else if (rect.bottom <= 0) {
              if (!nearestBefore || rect.bottom > nearestBefore.bottom) {
                nearestBefore = { bottom: rect.bottom, fragmentID };
              }
            } else if (rect.top >= visibleBottom) {
              if (!firstForward || rect.top < firstForward.top) {
                firstForward = { top: rect.top, fragmentID };
              }
            }
          }

          return JSON.stringify({
            inViewport: firstVisible?.fragmentID ?? null,
            before: nearestBefore?.fragmentID ?? null,
            after: firstForward?.fragmentID ?? null
          });
        })();
        """

        let result = await navigator.evaluateJavaScript(script)
        guard case .success(let value) = result,
              let json = value as? String,
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        else {
            return [:]
        }

        var positionedFragmentIDs: [PlayableViewportPosition: String] = [:]
        for position in PlayableViewportPosition.allCases {
            if let fragmentID = object[position.rawValue] as? String, !fragmentID.isEmpty {
                positionedFragmentIDs[position] = fragmentID
            }
        }
        return positionedFragmentIDs
    }

    /// Decoration templates for the navigator.
    ///
    /// Overrides the active highlight to be background-only (`lineWeight: 0`).
    /// Readium fragments a single visual line into multiple overlay boxes with
    /// inconsistent bottoms, so a per-box `border-bottom` underline renders
    /// unevenly (left higher than right). The contiguous background fill does
    /// not have this problem. Other values mirror `defaultTemplates()`.
    ///
    /// `.readAloudSentence` is the same fill at a lower alpha, drawn under the
    /// word for books that highlight the sentence around it.
    private func readerDecorationTemplates() -> [Decoration.Style.Id: HTMLDecorationTemplate] {
        var templates = HTMLDecorationTemplate.defaultTemplates()
        let padding = UIEdgeInsets(top: 0, left: 1, bottom: 0, right: 1)
        templates[.highlight] = .highlight(
            defaultTint: .yellow,
            padding: padding,
            lineWeight: 0,
            cornerRadius: 0,
            alpha: 0.3
        )
        templates[.readAloudSentence] = .highlight(
            defaultTint: .yellow,
            padding: padding,
            lineWeight: 0,
            cornerRadius: 0,
            alpha: 0.12
        )
        return templates
    }

    @MainActor
    private func applyCurrentClipDecoration(with navigator: EPUBNavigatorViewController) {
        guard let clip = playback.currentClip,
              let locator = playbackLocator(for: clip)
        else {
            DebugLog.shared.log("[highlight] applyCurrentClipDecoration branch=cleared-no-clip")
            pendingDecorationClipKey = nil
            navigator.apply(decorations: [], in: mediaOverlayDecorationGroup)
            return
        }

        let clipKey = clip.identityKey
        let clipResourceHref = normalizedResourceHref(for: clip.textResourceHref)
        guard currentLocationReference?.resourceHref == clipResourceHref else {
            DebugLog.shared.log("[highlight] applyCurrentClipDecoration branch=DEFERRED (resource mismatch: clipRes=\(clipResourceHref) currentLocation=\(String(describing: currentLocationReference?.resourceHref))) clip=\(clipKey)")
            pendingDecorationClipKey = clipKey
            navigator.apply(decorations: [], in: mediaOverlayDecorationGroup)
            return
        }

        DebugLog.shared.log("[highlight] applyCurrentClipDecoration branch=APPLIED res=\(clipResourceHref) fragment=\(String(describing: clip.fragmentID)) clip=\(clipKey)")
        pendingDecorationClipKey = nil

        let tint = ReadAloudColor.uiColor(from: store.readAloudColorRawValue)
        var decorations: [Decoration] = []
        if let fragmentID = clip.fragmentID,
           let sentenceSelector = ReadAloudSentenceSelector.sentenceSelector(
               ancestors: sentenceAncestorSelectors,
               fragmentID: fragmentID
           ) {
            decorations.append(
                Decoration(
                    id: "media-overlay-active-sentence",
                    locator: Locator(
                        href: locator.href,
                        mediaType: .xhtml,
                        locations: Locator.Locations(otherLocations: ["cssSelector": sentenceSelector])
                    ),
                    style: Decoration.Style(
                        id: .readAloudSentence,
                        config: Decoration.Style.HighlightConfig(tint: tint)
                    )
                )
            )
        }
        decorations.append(
            Decoration(
                id: "media-overlay-active",
                locator: locator,
                style: .highlight(tint: tint, isActive: true)
            )
        )
        navigator.apply(decorations: decorations, in: mediaOverlayDecorationGroup)
    }

    @MainActor
    private func applyDeferredCurrentClipDecorationIfNeeded(with navigator: EPUBNavigatorViewController) {
        guard let pendingDecorationClipKey,
              let currentClip = playback.currentClip,
              currentClip.identityKey == pendingDecorationClipKey,
              currentLocationReference?.resourceHref == normalizedResourceHref(for: currentClip.textResourceHref)
        else {
            DebugLog.shared.log("[highlight] applyDeferredCurrentClipDecorationIfNeeded SKIP pending=\(String(describing: pendingDecorationClipKey)) currentClip=\(String(describing: playback.currentClip?.identityKey)) currentLocation=\(String(describing: currentLocationReference?.resourceHref))")
            return
        }

        DebugLog.shared.log("[highlight] applyDeferredCurrentClipDecorationIfNeeded FIRE pending=\(pendingDecorationClipKey) currentLocation=\(String(describing: currentLocationReference?.resourceHref))")
        applyCurrentClipDecoration(with: navigator)
    }
}

let mediaOverlayDecorationGroup = "media-overlay"

extension Decoration.Style.Id {
    /// The sentence around the playing word; see `ReadAloudSentenceSelector`.
    static let readAloudSentence: Self = "read-aloud-sentence"
}

private func javaScriptStringLiteral(_ value: String) -> String {
    let escaped = value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\r", with: "\\r")
    return "\"\(escaped)\""
}

private func javaScriptArrayLiteral(_ values: [String]) -> String {
    "[\(values.map(javaScriptStringLiteral).joined(separator: ", "))]"
}

private struct ReadAloudStatusView: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.footnote)
            .multilineTextAlignment(.center)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.thinMaterial)
    }
}

private enum ReaderState {
    case loading
    case ready(publication: Publication, navigator: EPUBNavigatorViewController)
    case failed(String)
}

private struct EPUBReference: Equatable {
    let resourceHref: String
    let fragmentID: String?
}

private extension View {
    /// Splits the chapter/bookmark cache-invalidation `.onChange` handlers out
    /// of `ReaderView.body`. Folding them directly into the main modifier
    /// chain grew it past what the type-checker can solve in one expression.
    @MainActor
    func withChapterAndBookmarkCacheInvalidation(
        bookmarks: [Bookmark],
        history: [HistoryEntry],
        currentLocationReference: EPUBReference?,
        chapterItems: [ChapterListItem],
        sortedBookmarks: Binding<[Bookmark]>,
        sortedHistory: Binding<[HistoryEntry]>,
        refreshActiveChapterItemID: @escaping () -> Void
    ) -> some View {
        self
            .onChange(of: bookmarks) { _, newValue in
                sortedBookmarks.wrappedValue = newValue.sorted { $0.createdAt > $1.createdAt }
            }
            .onChange(of: history) { _, newValue in
                sortedHistory.wrappedValue = newValue.sorted { $0.createdAt > $1.createdAt }
            }
            .onChange(of: currentLocationReference) { _, _ in
                refreshActiveChapterItemID()
            }
            .onChange(of: chapterItems) { _, _ in
                refreshActiveChapterItemID()
            }
    }
}

private enum HistoryEventReason {
    case played
    case paused
    case jumpedFrom

    var label: String {
        switch self {
        case .played:
            return "Played"
        case .paused:
            return "Paused"
        case .jumpedFrom:
            return "Jumped from"
        }
    }
}

private func flattenChapterLinks(_ links: [ReadiumShared.Link], level: Int = 0) -> [ChapterListItem] {
    links.flatMap { [ChapterListItem(level: level, link: $0)] + flattenChapterLinks($0.children, level: level + 1) }
}
