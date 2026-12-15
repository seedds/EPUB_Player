//
//  UploadServerController.swift
//  EPUB Player
//
//  Created by F2PGOD on 25/4/2026.
//

import Foundation
import Darwin
import Combine

enum LocalLibraryError: LocalizedError {
    case bookNotFound
    case duplicateFilename(String)
    case invalidFilename

    var errorDescription: String? {
        switch self {
        case .bookNotFound:
            "The selected book could not be found."
        case .duplicateFilename(let filename):
            "A book named \(filename) already exists."
        case .invalidFilename:
            "Enter a valid EPUB filename."
        }
    }
}

@MainActor
final class UploadServerController: ObservableObject {
    private struct PendingImport {
        enum Source {
            case upload(UUID)
            case manual
        }

        let sourceURL: URL
        let filename: String
        let kind: UploadFileKind
        let source: Source
        let existingBookStrategy: BookImportService.ExistingBookStrategy
    }

    enum Status: Equatable {
        case stopped
        case running
        case failed(String)

        var title: String {
            switch self {
            case .stopped: "Stopped"
            case .running: "Running"
            case .failed: "Failed"
            }
        }
    }

    struct UploadRecord: Identifiable {
        let id = UUID()
        let filename: String
        let date: Date
    }

    struct ActiveUpload: Identifiable {
        enum Phase {
            case uploading
            case importing
            case failed(String)
        }

        let id: UUID
        var filename: String
        var startedAt: Date
        var receivedBytes: Int64
        var totalBytes: Int64
        var phase: Phase

        var progress: Double {
            guard totalBytes > 0 else { return 0 }
            return min(max(Double(receivedBytes) / Double(totalBytes), 0), 1)
        }

        var speedBytesPerSecond: Double {
            guard isUploading else { return 0 }
            let elapsed = max(Date().timeIntervalSince(startedAt), 0.001)
            return Double(receivedBytes) / elapsed
        }

        var isUploading: Bool {
            if case .uploading = phase {
                return true
            }
            return false
        }

        var isImporting: Bool {
            if case .importing = phase {
                return true
            }
            return false
        }

        var failureMessage: String? {
            if case .failed(let message) = phase {
                return message
            }
            return nil
        }
    }

    @Published private(set) var status: Status = .stopped
    @Published private(set) var activeUploads: [ActiveUpload] = []
    @Published private(set) var recentUploads: [UploadRecord] = []
    @Published var port: UInt16
    @Published private(set) var isImportingBooks = false
    @Published private(set) var importProgress = 0.0
    @Published private(set) var importStatus = ""
    @Published private(set) var currentImportFilename: String?
    @Published private(set) var completedImportCount = 0
    @Published private(set) var totalImportCount = 0
    @Published var manualImportErrorMessage: String?

    private static let maxRecentUploads = 100

    private var server: LocalUploadServer?
    private var pendingImports: [PendingImport] = []
    private var importTask: Task<Void, Never>?

    init(port: UInt16 = ReaderSettings.uploadServerPort(from: ReaderSettings.defaultUploadServerPort)) {
        self.port = port
    }

    var serverURL: URL? {
        guard case .running = status, let ipAddress = Self.localIPAddress() else {
            return nil
        }
        return URL(string: "http://\(ipAddress):\(port)")
    }

    func start(store: AppStateStore) {
        guard server == nil else { return }

        guard let authConfig = UploadServerAuthConfig(
            requiresPassword: store.uploadServerRequiresPassword,
            password: store.uploadServerPassword
        ) else {
            status = .failed("Enter a password before starting the server.")
            return
        }
        let server = LocalUploadServer(port: port, authConfig: authConfig)
        server.onUploadStarted = { [weak self] snapshot in
            Task { @MainActor in
                self?.upsertActiveUpload(from: snapshot, phase: .uploading)
            }
        }
        server.onUploadProgress = { [weak self] snapshot in
            Task { @MainActor in
                self?.upsertActiveUpload(from: snapshot, phase: .uploading)
            }
        }
        server.onUploadFinished = { [weak self] uploadID, fileURL, filename in
            Task { @MainActor in
                guard let self else {
                    return
                }

                // The server already rejects unsupported extensions with 415;
                // this guard keeps the two checks from drifting apart.
                guard let kind = UploadFileKind(filename: filename) else {
                    self.markUploadFailed(id: uploadID, filename: filename, message: "Unsupported file type")
                    return
                }

                self.setPhase(.importing, forUploadID: uploadID)
                self.enqueueImports(
                    [PendingImport(
                        sourceURL: fileURL,
                        filename: filename,
                        kind: kind,
                        source: .upload(uploadID),
                        existingBookStrategy: .overwrite
                    )],
                    store: store
                )
            }
        }
        server.onUploadFailed = { [weak self] uploadID, filename, message in
            Task { @MainActor in
                self?.markUploadFailed(id: uploadID, filename: filename, message: message)
            }
        }
        server.onBooksRequested = { [weak self] completion in
            Task { @MainActor in
                do {
                    guard let self else { throw LocalLibraryError.bookNotFound }
                    completion(.success(try self.booksJSON(store: store)))
                } catch {
                    completion(.failure(error))
                }
            }
        }
        server.onRenameRequested = { [weak self] bookId, filename, completion in
            Task { @MainActor in
                do {
                    guard let self else { throw LocalLibraryError.bookNotFound }
                    try self.renameBook(id: bookId, to: filename, store: store)
                    completion(.success(try self.booksJSON(store: store)))
                } catch {
                    completion(.failure(error))
                }
            }
        }
        server.onDeleteRequested = { [weak self] bookId, completion in
            Task { @MainActor in
                do {
                    guard let self else { throw LocalLibraryError.bookNotFound }
                    try self.deleteBook(id: bookId, store: store)
                    completion(.success(try self.booksJSON(store: store)))
                } catch {
                    completion(.failure(error))
                }
            }
        }
        server.onError = { [weak self, weak server] message in
            Task { @MainActor in
                self?.handleServerFailure(message, from: server)
            }
        }

        do {
            try server.start()
            self.server = server
            status = .running
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func stop() {
        server?.stop()
        server = nil
        // Cancel any in-flight import and drop the queue so an import started
        // by the server does not keep running and mutating state after stop.
        // The current item bails cooperatively; partial files are reclaimed by
        // the stale-partial sweep on the next start. Clear the handle too:
        // `startImportProcessing` treats a non-nil task as "already running",
        // and a cancelled task can take seconds to unwind (mid-copy of a large
        // EPUB), during which a fresh upload would otherwise be queued but
        // never picked up.
        importTask?.cancel()
        importTask = nil
        // Queued uploads that finished transferring but never imported have a
        // file sitting in Uploads/. Dropping the queue without deleting them
        // leaks the file: it has an un-prefixed name so the `.upload-` stale
        // sweep never reclaims it. Only upload-sourced files are ours to delete;
        // manual imports point at caller-owned URLs.
        for pendingImport in pendingImports {
            if case .upload = pendingImport.source {
                try? FileManager.default.removeItem(at: pendingImport.sourceURL)
            }
        }
        pendingImports = []
        // The cancelled task's trailing reset is identity-guarded against the
        // handle cleared above, so it no longer runs. Without resetting here,
        // `isImportingBooks` stayed true and the Books tab's import overlay
        // blocked the library until relaunch.
        resetImportProgress()
        activeUploads = []
        status = .stopped
    }

    func importBooks(from urls: [URL], store: AppStateStore) {
        let imports = urls.map {
            PendingImport(
                sourceURL: $0,
                filename: AppStorage.sanitizedFilename($0.lastPathComponent),
                kind: .book,
                source: .manual,
                existingBookStrategy: .skip
            )
        }

        manualImportErrorMessage = nil
        enqueueImports(imports, store: store)
    }

    func clearManualImportError() {
        manualImportErrorMessage = nil
    }

    var currentImportCountText: String? {
        guard totalImportCount > 0, isImportingBooks else {
            return nil
        }
        return "File \(min(completedImportCount + 1, totalImportCount)) of \(totalImportCount)"
    }

    private func enqueueImports(_ imports: [PendingImport], store: AppStateStore) {
        guard !imports.isEmpty else {
            return
        }

        if !isImportingBooks, pendingImports.isEmpty {
            resetImportProgress()
        }

        pendingImports.append(contentsOf: imports)
        totalImportCount += imports.count
        startImportProcessing(store: store)
    }

    private func startImportProcessing(store: AppStateStore) {
        guard importTask == nil else {
            return
        }

        // Capture the task so the trailing reset only runs when this task is
        // still the tracked one. A task cancelled by `stop()` and superseded by
        // a new `start()` + upload must not nil the newer task's handle or
        // zero its progress state while it is mid-import.
        var thisTask: Task<Void, Never>?
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.processPendingImports(store: store)
            guard self.importTask == thisTask else { return }
            self.importTask = nil
            self.resetImportProgress()
        }
        thisTask = task
        importTask = task
    }

    private func resetImportProgress() {
        isImportingBooks = false
        importProgress = 0
        importStatus = ""
        currentImportFilename = nil
        completedImportCount = 0
        totalImportCount = 0
    }

    private func processPendingImports(store: AppStateStore) async {
        while !pendingImports.isEmpty {
            if Task.isCancelled {
                break
            }

            let pendingImport = pendingImports.removeFirst()
            isImportingBooks = true
            currentImportFilename = pendingImport.filename
            importProgress = overallImportProgress(for: 0)
            importStatus = "Preparing import..."

            do {
                switch pendingImport.kind {
                case .book:
                    _ = try await BookImportService.importBook(
                        from: pendingImport.sourceURL,
                        filename: pendingImport.filename,
                        store: store,
                        existingBookStrategy: pendingImport.existingBookStrategy
                    ) { [weak self] progress in
                        guard let self, !Task.isCancelled else { return }
                        self.importProgress = self.overallImportProgress(for: progress.fractionCompleted)
                        self.importStatus = progress.message
                    }

                case .customFont:
                    importStatus = "Importing font..."
                    _ = try CustomFontStore.importFonts(from: [pendingImport.sourceURL], store: store)
                    importProgress = overallImportProgress(for: 1)
                    importStatus = "Import complete"
                }

                if case .upload(let uploadID) = pendingImport.source {
                    removeActiveUpload(id: uploadID)
                    recentUploads.insert(UploadRecord(filename: pendingImport.filename, date: Date()), at: 0)
                    // Bound the history so a long-lived server session can't grow
                    // it without limit.
                    if recentUploads.count > Self.maxRecentUploads {
                        recentUploads.removeLast(recentUploads.count - Self.maxRecentUploads)
                    }
                }
            } catch _ where Task.isCancelled {
                // Only `stop()` cancels this task. That is not a failure to
                // surface: `stop()` cleared the upload rows, and a
                // "CancellationError" alert would only confuse.
            } catch {
                if case .upload(let uploadID) = pendingImport.source {
                    markUploadFailed(id: uploadID, filename: pendingImport.filename, message: error.localizedDescription)
                } else if manualImportErrorMessage == nil {
                    manualImportErrorMessage = error.localizedDescription
                }
            }

            if case .upload = pendingImport.source {
                try? FileManager.default.removeItem(at: pendingImport.sourceURL)
            }

            // `stop()` has already reset the shared progress state, and a newer
            // task may own it by now; a cancelled task must not touch it.
            if Task.isCancelled {
                break
            }

            completedImportCount += 1
            importProgress = overallImportProgress(for: 0)
        }
    }

    private func overallImportProgress(for currentBookProgress: Double) -> Double {
        guard totalImportCount > 0 else {
            return currentBookProgress
        }

        let completed = Double(completedImportCount)
        return min(max((completed + currentBookProgress) / Double(totalImportCount), 0), 1)
    }

    private func upsertActiveUpload(from snapshot: LocalUploadServer.UploadTransferSnapshot, phase: ActiveUpload.Phase) {
        let upload = ActiveUpload(
            id: snapshot.id,
            filename: snapshot.filename,
            startedAt: snapshot.startedAt,
            receivedBytes: snapshot.receivedBytes,
            totalBytes: snapshot.totalBytes,
            phase: phase
        )

        if let index = activeUploads.firstIndex(where: { $0.id == snapshot.id }) {
            activeUploads[index] = upload
        } else {
            activeUploads.insert(upload, at: 0)
        }
    }

    private func setPhase(_ phase: ActiveUpload.Phase, forUploadID uploadID: UUID) {
        guard let index = activeUploads.firstIndex(where: { $0.id == uploadID }) else {
            return
        }

        activeUploads[index].phase = phase
        if case .importing = phase {
            activeUploads[index].receivedBytes = activeUploads[index].totalBytes
        }
    }

    private func markUploadFailed(id: UUID, filename: String, message: String) {
        if let index = activeUploads.firstIndex(where: { $0.id == id }) {
            activeUploads[index].phase = .failed(message)
            activeUploads[index].filename = filename
            return
        }

        activeUploads.insert(
            ActiveUpload(
                id: id,
                filename: filename,
                startedAt: Date(),
                receivedBytes: 0,
                totalBytes: 0,
                phase: .failed(message)
            ),
            at: 0
        )
    }

    private func removeActiveUpload(id: UUID) {
        activeUploads.removeAll { $0.id == id }
    }

    private func handleServerFailure(_ message: String, from failedServer: LocalUploadServer?) {
        if let failedServer, let server, server !== failedServer {
            return
        }

        server = nil
        activeUploads = []
        status = .failed(message)
    }

    private func booksJSON(store: AppStateStore) throws -> Data {
        // The web list follows the in-app sort.
        let books = store.sortedBooks
        let fileManager = FileManager.default
        let dateFormatter = ISO8601DateFormatter()

        let payload = books.map { book -> [String: Any] in
            let attributes = (try? book.resolvedEPUBFileURL()).flatMap {
                try? fileManager.attributesOfItem(atPath: $0.path)
            }
            let fileSize = attributes?[.size] as? Int64 ?? 0
            return [
                "id": book.id.uuidString,
                "title": book.title,
                "author": book.author,
                "filename": book.originalFilename,
                "importedAt": dateFormatter.string(from: book.importedAt),
                "fileSize": fileSize,
                "hasMediaOverlay": (book.mediaOverlayClipCount ?? 0) > 0,
                "mediaOverlayClipCount": book.mediaOverlayClipCount ?? 0,
            ]
        }

        return try JSONSerialization.data(withJSONObject: ["books": payload], options: [])
    }

    private func renameBook(id: UUID, to requestedFilename: String, store: AppStateStore) throws {
        let book = try findBook(id: id, store: store)
        let filename = try epubFilename(from: requestedFilename)

        let fileManager = FileManager.default
        let libraryDirectory = try AppStorage.booksDirectory(create: false)
        let destinationURL = libraryDirectory.appendingPathComponent(filename, isDirectory: false)
        let sourceURL = try book.resolvedEPUBFileURL()

        if destinationURL.path != sourceURL.path, fileManager.fileExists(atPath: destinationURL.path) {
            throw LocalLibraryError.duplicateFilename(filename)
        }

        // Another book record may hold this filename even if its file is gone
        // from disk; two records with one filename crashes the next refresh.
        if store.books.contains(where: { $0.id != book.id && $0.originalFilename == filename }) {
            throw LocalLibraryError.duplicateFilename(filename)
        }

        if destinationURL.path != sourceURL.path {
            try fileManager.moveItem(at: sourceURL, to: destinationURL)
        }

        book.renameStoredFile(
            to: filename,
            storedPath: AppStorage.storedBookPath(for: filename),
            displayTitle: BookImportService.displayTitle(for:)
        )
        store.persistNow()
    }

    private func deleteBook(id: UUID, store: AppStateStore) throws {
        let book = try findBook(id: id, store: store)
        BookImportService.deleteBook(book, store: store)
        store.persistNow()
    }

    private func findBook(id: UUID, store: AppStateStore) throws -> Book {
        guard let book = store.book(withID: id) else {
            throw LocalLibraryError.bookNotFound
        }
        return book
    }

    private func epubFilename(from filename: String) throws -> String {
        let trimmedFilename = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFilename.isEmpty,
              !trimmedFilename.hasPrefix("."),
              !trimmedFilename.contains("/"),
              !trimmedFilename.contains("\\"),
              let sanitized = AppStorage.sanitizedFilenameOrNil(trimmedFilename),
              // Sanitisation can't reintroduce a leading dot, but guard the
              // result too: a dot-prefixed name is hidden by the library scan
              // (`.skipsHiddenFiles`) and then deleted as a stale `.import-*`.
              !sanitized.hasPrefix(".")
        else {
            throw LocalLibraryError.invalidFilename
        }

        if UploadFileKind.isEPUB(sanitized) {
            return sanitized
        }
        return "\(sanitized).epub"
    }

    private static func localIPAddress() -> String? {
        var address: String?
        var interfaces: UnsafeMutablePointer<ifaddrs>?

        guard getifaddrs(&interfaces) == 0, let firstInterface = interfaces else {
            return nil
        }
        defer { freeifaddrs(interfaces) }

        for interface in sequence(first: firstInterface, next: { $0.pointee.ifa_next }) {
            let flags = Int32(interface.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) == IFF_UP
            let isLoopback = (flags & IFF_LOOPBACK) == IFF_LOOPBACK
            guard isUp, !isLoopback else { continue }

            // getifaddrs can return entries with no address (e.g. interfaces
            // mid-configuration); ifa_addr is NULL for those.
            guard let interfaceAddress = interface.pointee.ifa_addr else { continue }
            let addr = interfaceAddress.pointee
            guard addr.sa_family == UInt8(AF_INET) else { continue }

            let name = String(cString: interface.pointee.ifa_name)
            guard name == "en0" || name.hasPrefix("en") else { continue }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            var socketAddress = addr
            let result = getnameinfo(
                &socketAddress,
                socklen_t(socketAddress.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            if result == 0 {
                address = String(cString: hostname)
                break
            }
        }

        return address
    }
}

#if DEBUG
extension UploadServerController {
    /// Whether an import task is currently tracked. Lets tests verify that
    /// `stop()` releases the handle so a later enqueue can start processing.
    var test_hasImportTask: Bool { importTask != nil }
}
#endif
