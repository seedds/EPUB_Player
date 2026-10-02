//
//  ReadAloudDecorationTests.swift
//  EPUB PlayerTests
//
//  Drives a real EPUBNavigatorViewController in a window to check how many
//  read-aloud highlights Readium is holding after the app's apply sequence.
//

import XCTest
import ReadiumNavigator
import ReadiumShared
import ReadiumStreamer
import WebKit
@testable import EPUBPlayer

@MainActor
final class ReadAloudDecorationTests: XCTestCase {
    private let group = mediaOverlayDecorationGroup
    private var window: UIWindow?
    private var fixtureDirectory: URL?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        if let fixtureDirectory {
            try? FileManager.default.removeItem(at: fixtureDirectory)
        }
        fixtureDirectory = nil
        try await super.tearDown()
    }

    private final class LocationRecorder: NSObject, EPUBNavigatorDelegate, WKScriptMessageHandler {
        static let spreadLoadedMessage = "testSpreadLoaded"

        var onLocationChange: ((Locator) -> Void)?
        /// Called with the document URL one frame after Readium's own
        /// `spreadLoaded` message, i.e. inside its 0.2 s settle delay.
        var onSpreadLoaded: ((String) -> Void)?

        func navigator(_ navigator: Navigator, locationDidChange locator: Locator) {
            onLocationChange?(locator)
        }

        func navigator(_ navigator: Navigator, presentError error: NavigatorError) {}

        func navigator(_ navigator: EPUBNavigatorViewController, setupUserScripts userContentController: WKUserContentController) {
            // The script the reader installs (EPUBNavigatorHost.Coordinator).
            userContentController.addUserScript(WKUserScript(
                source: EPUBNavigatorHost.decorationAddReplacesExistingScript(group: mediaOverlayDecorationGroup),
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            ))
            userContentController.add(self, name: Self.spreadLoadedMessage)
            userContentController.addUserScript(WKUserScript(
                source: """
                window.addEventListener('load', function () {
                  requestAnimationFrame(function () { requestAnimationFrame(function () {
                    webkit.messageHandlers.\(Self.spreadLoadedMessage).postMessage(location.href);
                  }); });
                });
                """,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            ))
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if let href = message.body as? String {
                onSpreadLoaded?(href)
            }
        }
    }

    /// Readium 3.8 marks a freshly loaded spread as loaded, waits 0.2 s for
    /// layout, and only then re-adds every stored decoration to it. A
    /// highlight applied inside that gap is added twice, and because `update`
    /// removes only the first match, the previous clip then stays highlighted
    /// next to the current one for the rest of the chapter.
    func testApplyWhileSpreadInitializesLeavesOneHighlight() async throws {
        let (navigator, recorder, publication) = try await makeNavigator(chapterCount: 10)
        let target = publication.readingOrder[9]
        let initialLoaded = await waitUntil(timeout: 15) { navigator.currentLocation != nil }
        XCTAssertTrue(initialLoaded, "The navigator never reported an initial location")

        var appliedInGap = false
        recorder.onSpreadLoaded = { [group] href in
            guard !appliedInGap, href.hasSuffix("chapter10.xhtml") else { return }
            appliedInGap = true
            navigator.apply(decorations: [Self.decoration(fragment: "p1", in: target)], in: group)
        }
        _ = await navigator.go(to: Self.locator(fragment: "p1", in: target), options: .animated)
        let applied = await waitUntil(timeout: 15) { appliedInGap }
        XCTAssertTrue(applied, "The target spread never finished loading")

        try await Task.sleep(nanoseconds: 2_000_000_000)
        navigator.apply(decorations: [Self.decoration(fragment: "p2", in: target)], in: group)
        try await Task.sleep(nanoseconds: 700_000_000)

        let fragments = await highlightedFragments(in: navigator)
        XCTAssertEqual(fragments, ["p2"], "Readium holds \(fragments.count) read-aloud highlights")
    }

    // MARK: - Helpers

    private func highlightedFragments(in navigator: EPUBNavigatorViewController) async -> [String] {
        let script = """
        JSON.stringify(readium.getDecorations('\(group)').items.map(i => (i.decoration.locator.locations.fragments || [])[0] || ''))
        """
        guard case .success(let value) = await navigator.evaluateJavaScript(script),
              let json = value as? String,
              let fragments = try? JSONDecoder().decode([String].self, from: Data(json.utf8))
        else {
            XCTFail("Could not read the decoration group")
            return []
        }
        return fragments
    }

    private static func locator(fragment: String, in link: Link) -> Locator {
        Locator(href: link.url(), mediaType: .xhtml, locations: Locator.Locations(fragments: [fragment]))
    }

    private static func decoration(fragment: String, in link: Link) -> Decoration {
        Decoration(
            id: "media-overlay-active",
            locator: locator(fragment: fragment, in: link),
            style: .highlight(tint: .green, isActive: true)
        )
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                return false
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    private func makeNavigator(chapterCount: Int) async throws -> (EPUBNavigatorViewController, LocationRecorder, Publication) {
        let epubURL = try makeEPUB(chapterCount: chapterCount)
        let httpClient = DefaultHTTPClient()
        let assetRetriever = AssetRetriever(httpClient: httpClient)
        let opener = PublicationOpener(
            parser: DefaultPublicationParser(
                httpClient: httpClient,
                assetRetriever: assetRetriever,
                pdfFactory: DefaultPDFDocumentFactory()
            ),
            contentProtections: []
        )
        let fileURL = try XCTUnwrap(FileURL(url: epubURL))
        let asset = try await assetRetriever.retrieve(url: fileURL).get()
        let publication = try await opener.open(asset: asset, allowUserInteraction: false).get()

        let navigator = try EPUBNavigatorViewController(
            publication: publication,
            initialLocation: nil,
            config: .init(
                defaults: EPUBDefaults(scroll: true, spread: .never),
                disablePageTurnsWhileScrolling: true
            )
        )
        let recorder = LocationRecorder()
        navigator.delegate = recorder

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = navigator
        window.makeKeyAndVisible()
        self.window = window
        return (navigator, recorder, publication)
    }

    private func makeEPUB(chapterCount: Int) throws -> URL {
        let paragraph = String(repeating: "The morning of King Joffrey's name day dawned bright and windy. ", count: 8)
        var manifest = ""
        var spine = ""
        var entries: [ZIPFixtureEntry] = []
        for index in 1...chapterCount {
            manifest += "<item id=\"c\(index)\" href=\"chapter\(index).xhtml\" media-type=\"application/xhtml+xml\"/>\n"
            spine += "<itemref idref=\"c\(index)\"/>\n"
            let paragraphs = (1...6).map { "<p id=\"p\($0)\">\($0). \(paragraph)</p>" }.joined(separator: "\n")
            let xhtml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter \(index)</title></head>
            <body><h1>Chapter \(index)</h1>
            \(paragraphs)
            </body></html>
            """
            entries.append(ZIPFixtureEntry(name: "OEBPS/chapter\(index).xhtml", data: Data(xhtml.utf8)))
        }
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>Decoration Fixture</dc:title>
            <dc:identifier id="uid">decoration-fixture</dc:identifier>
            <dc:language>en</dc:language>
          </metadata>
          <manifest>
        \(manifest)  </manifest>
          <spine>
        \(spine)  </spine>
        </package>
        """
        entries.insert(ZIPFixtureEntry(name: "OEBPS/content.opf", data: Data(opf.utf8)), at: 0)
        let url = try ZIPFixtureBuilder.write(ZIPFixtureBuilder.makeEPUB(entries: entries), named: "decorations.epub")
        fixtureDirectory = url.deletingLastPathComponent()
        return url
    }
}
