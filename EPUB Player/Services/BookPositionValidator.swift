//
//  BookPositionValidator.swift
//  EPUB Player
//
//  Created by F2PGOD on 25/4/2026.
//

import Foundation
import ReadiumShared

/// Validates a book's saved reading positions (resume point, bookmarks, and
/// history) against freshly (re)imported content.
///
/// Re-importing an updated file regenerates the EPUB extraction and media
/// overlay clips, so positions saved against the old content can dangle. This
/// helper keeps the positions that still resolve and prunes the ones that do
/// not, applied consistently to the resume point, bookmarks, and history.
///
/// Validation happens in two passes because the new data becomes available at
/// different times:
///   - Resource-href validation runs at import, when the new EPUB's manifest
///     hrefs are already parsed.
///   - Clip validation runs after media overlays finish preparing, when the new
///     clip set exists.
nonisolated enum BookPositionValidator {
    /// A book's saved positions, decoupled from `Book` so the validator stays
    /// pure and testable.
    struct Positions: Equatable {
        var lastLocatorJSON: String?
        var lastPlayedTextResourceHref: String?
        var lastPlayedFragmentID: String?
        var lastPlayedClipBegin: Double?
        var lastPlayedClipEnd: Double?
        var bookmarks: [Bookmark]
        var history: [HistoryEntry]
    }

    /// A package move preserves the chapter's path within the package.
    /// A surviving sibling can have the same filename as a deleted chapter.
    static func validatedAgainstResourceHrefs(
        _ positions: Positions,
        resourceHrefs: [String],
        packageMove: (from: String, to: String)? = nil
    ) -> Positions {
        let paths = Set(resourceHrefs)

        func resolve(_ href: String) -> String? {
            if paths.contains(href) { return href }
            let path = href.components(separatedBy: "#")[0]
            let decoded = path.removingPercentEncoding ?? path
            if paths.contains(decoded) { return decoded }
            guard let move = packageMove, move.from != move.to, decoded.hasPrefix(move.from) else { return nil }
            let moved = move.to + decoded.dropFirst(move.from.count)
            return paths.contains(moved) ? moved : nil
        }

        func updatedLocator(_ json: String) -> String? {
            guard var object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  let href = object["href"] as? String else { return json }
            guard let path = resolve(href) else { return nil }
            guard path != href, path != href.removingPercentEncoding,
                  let url = RelativeURL(path: path) else { return json }
            object["href"] = url.string
            guard let data = try? JSONSerialization.data(withJSONObject: object) else { return json }
            return String(decoding: data, as: UTF8.self)
        }

        func revalidated<Record: SavedPositionRecord>(_ record: Record) -> Record? {
            var updated = record
            updated.textResourceHref = record.textResourceHref.flatMap(resolve)
            updated.resourceHref = record.resourceHref.flatMap(resolve)
            updated.locatorJSON = record.locatorJSON.flatMap(updatedLocator)
            if record.textResourceHref != nil && updated.textResourceHref == nil { return nil }
            if record.resourceHref != nil && updated.resourceHref == nil && updated.textResourceHref == nil { return nil }
            return updated
        }

        var result = positions
        result.lastLocatorJSON = positions.lastLocatorJSON.flatMap(updatedLocator)
        result.lastPlayedTextResourceHref = positions.lastPlayedTextResourceHref.flatMap(resolve)
        if result.lastPlayedTextResourceHref == nil {
            result.lastPlayedFragmentID = nil
            result.lastPlayedClipBegin = nil
            result.lastPlayedClipEnd = nil
        }
        result.bookmarks = positions.bookmarks.compactMap(revalidated)
        result.history = positions.history.compactMap(revalidated)
        return result
    }

    /// Run only after a successful inspection. An empty clip list means the
    /// replacement is text-only. A saved text locator can still be used.
    static func validatedAgainstClips(
        _ positions: Positions,
        clips: [EPUBMediaOverlayClip]
    ) -> Positions {
        // Word-level narration can have a distinct fragment for every word.
        // Only group candidates for the positions we actually need to resolve.
        var savedFragments: Set<String?> = [positions.lastPlayedFragmentID]
        savedFragments.formUnion(positions.bookmarks.lazy.map(\.fragmentID))
        savedFragments.formUnion(positions.history.lazy.map(\.fragmentID))
        let relevantClips = clips.lazy.filter { savedFragments.contains($0.fragmentID) }
        let candidates = Dictionary(grouping: relevantClips) {
            ClipKey(href: $0.textResourceHref, fragmentID: $0.fragmentID)
        }

        func match(href: String, fragmentID: String?, begin: Double, end: Double?) -> EPUBMediaOverlayClip? {
            let key = ClipKey(href: href, fragmentID: fragmentID)
            guard let matches = candidates[key] else { return nil }
            if let exact = matches.first(where: {
                $0.clipBegin == begin && $0.clipEnd == end
            }) {
                return exact
            }
            // Only a named fragment can identify a passage whose timing changed.
            guard let fragmentID, !fragmentID.isEmpty else { return nil }
            return matches.first
        }

        func revalidated<Record: SavedPositionRecord>(_ record: Record) -> Record? {
            guard let href = record.textResourceHref, let begin = record.clipBegin else { return record }
            var updated = record
            if let clip = match(href: href, fragmentID: record.fragmentID, begin: begin, end: record.clipEnd) {
                updated.clipBegin = clip.clipBegin
                updated.clipEnd = clip.clipEnd
            } else {
                guard let json = record.locatorJSON, (try? Locator(jsonString: json)) != nil else { return nil }
                updated.textResourceHref = nil
                updated.fragmentID = nil
                updated.clipBegin = nil
                updated.clipEnd = nil
                updated.clipText = nil
                updated.clipNumberInChapter = nil
                updated.clipCountInChapter = nil
            }
            return updated
        }

        var result = positions
        if let href = positions.lastPlayedTextResourceHref, let begin = positions.lastPlayedClipBegin {
            let clip = match(
                href: href, fragmentID: positions.lastPlayedFragmentID, begin: begin, end: positions.lastPlayedClipEnd
            )
            if clip == nil {
                result.lastPlayedTextResourceHref = nil
                result.lastPlayedFragmentID = nil
            }
            result.lastPlayedClipBegin = clip?.clipBegin
            result.lastPlayedClipEnd = clip?.clipEnd
        }
        result.bookmarks = positions.bookmarks.compactMap(revalidated)
        result.history = positions.history.compactMap(revalidated)
        return result
    }

    private struct ClipKey: Hashable {
        let href: String
        let fragmentID: String?
    }
}

extension BookPositionValidator.Positions {
    /// Snapshots the positions currently held by `book`.
    @MainActor
    init(_ book: Book) {
        self.init(
            lastLocatorJSON: book.lastLocatorJSON,
            lastPlayedTextResourceHref: book.lastPlayedTextResourceHref,
            lastPlayedFragmentID: book.lastPlayedFragmentID,
            lastPlayedClipBegin: book.lastPlayedClipBegin,
            lastPlayedClipEnd: book.lastPlayedClipEnd,
            bookmarks: book.bookmarks,
            history: book.history
        )
    }

    /// Writes these positions back onto `book`.
    @MainActor
    func apply(to book: Book) {
        book.lastLocatorJSON = lastLocatorJSON
        book.lastPlayedTextResourceHref = lastPlayedTextResourceHref
        book.lastPlayedFragmentID = lastPlayedFragmentID
        book.lastPlayedClipBegin = lastPlayedClipBegin
        book.lastPlayedClipEnd = lastPlayedClipEnd
        book.bookmarks = bookmarks
        book.history = history
    }
}
