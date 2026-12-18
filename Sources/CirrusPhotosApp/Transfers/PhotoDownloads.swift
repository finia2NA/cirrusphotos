import AppKit
import Darwin
import PhotoCache
import SwiftUI
import SynologyAPI
import UniformTypeIdentifiers

enum PhotoDownloadSource: Sendable {
    case item(PhotoItem, collection: PhotoCollectionDescriptor)
    /// Already verified items, used to retry a resolved download.
    case items([PhotoItem], collection: PhotoCollectionDescriptor)
    case selection(PhotoSelectionSnapshot)
    case album(Int64)
    case incomingAlbum(PhotoCollectionDescriptor)

    /// The files to download, grouped by stack (shown file first); a file outside a stack is
    /// a group of one.
    func resolve(repository: CachedPhotosRepository) async throws -> [[PhotoItem]] {
        let groups: [[PhotoItem]]?
        switch self {
        case .item(let item, let collection):
            // In a stacked view, the hidden files of the item's stack download too.
            groups = await StackMemberResolver(repository: repository).members(of: item.id, in: collection)
                .map { [[item] + $0.filter(\.hasDisplayableStillImage)] }
        case .items(let resolved, _): groups = resolved.map { [$0] }
        case .selection(let selection): groups = await SelectionDownloadResolver(repository: repository).resolveStacks(selection)
        case .album(let id): groups = await AlbumSelectionResolver(repository: repository).resolve(albumID: id)?.map { [$0] }
        case .incomingAlbum(let collection):
            groups = await AlbumSelectionResolver(repository: repository).resolve(collection: collection)?.map { [$0] }
        }
        try Task.checkCancellation()
        guard let groups else { throw DownloadFailure.message("The photos could not be verified.") }
        guard !groups.isEmpty else { throw DownloadFailure.message("No eligible photos to download.") }
        return groups
    }

    var collection: PhotoCollectionDescriptor {
        switch self {
        case .item(_, let collection), .items(_, let collection): return collection
        case .selection(let selection): return selection.collection
        case .album(let id): return .album(id)
        case .incomingAlbum(let collection): return collection
        }
    }

    var initialName: String {
        switch self {
        case .item(let item, _): return item.filename ?? "Photo"
        case .items(let items, _) where !items.isEmpty: return PhotoDownloadManager.jobName(items)
        default: return "Preparing download…"
        }
    }

    /// A selection snapshot can be resolved only once, so it is retried with its resolved items.
    var isRepeatable: Bool {
        if case .selection = self { return false }
        return true
    }
}

/// Runs one session's downloads, editor handoffs and file promises. Their progress and
/// results are reported to the session's Activity panel. Once ended it refuses new work.
@MainActor
final class PhotoDownloadManager {
    var hasActiveJobs: Bool { !tasks.isEmpty }
    private(set) var isEnded = false
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private let activity: ActivityCenter
    private let editDirectoryProvider: @Sendable () throws -> URL
    private let editorOpener: @MainActor (URL, URL) async throws -> Void

    init(activity: ActivityCenter,
         editDirectoryProvider: @escaping @Sendable () throws -> URL = { try PhotoDownloadManager.editDirectory() },
         editorOpener: @escaping @MainActor (URL, URL) async throws -> Void = { file, application in
             _ = try await NSWorkspace.shared.open([file], withApplicationAt: application,
                                                   configuration: NSWorkspace.OpenConfiguration())
         }) {
        self.activity = activity
        self.editDirectoryProvider = editDirectoryProvider
        self.editorOpener = editorOpener
    }

    static var directory: URL {
        if let path = UserDefaults.standard.string(forKey: AppPreferences.Key.photoDownloadDirectory), !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
    }

    static func chooseDirectory() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = Self.directory
        panel.prompt = "Choose"
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Downloads the files of `source`, only those of `files` when given.
    func start(repository: CachedPhotosRepository, source: PhotoDownloadSource,
               kind: PhotoDownloadKind, choose: Bool, files: PhotoFileKind? = nil) {
        guard !isEnded, let directory = choose ? Self.chooseDirectory() : Self.directory else { return }
        start(repository: repository, source: source, kind: kind, directory: directory, files: files)
    }

    func start(repository: CachedPhotosRepository, source: PhotoDownloadSource,
               kind: PhotoDownloadKind, directory: URL, files: PhotoFileKind? = nil) {
        guard !isEnded else { return }
        let id = UUID()
        let handle = activity.begin(.download(name: source.initialName), id: id, cancel: { [weak self] in self?.cancel(id) })
        handle.status("Preparing…")
        func retry(_ source: PhotoDownloadSource) -> ActivityRetry {
            { [weak self] _ in
                guard let self, !isEnded else { return false }
                start(repository: repository, source: source, kind: kind, directory: directory, files: files)
                return true
            }
        }
        if source.isRepeatable { handle.setRetry(retry(source)) }
        tasks[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let mediaCollection = await repository.mediaCollection(for: source.collection)
                let groups = try await source.resolve(repository: repository)
                // A stack's compressed JPEG is one file; originals are every file.
                var items = kind == .compressedJPEG ? groups.compactMap(StackCompressedJPEGSource.file(in:)) : groups.flatMap { $0 }
                if let files {
                    items = items.filter { PhotoFileKind(filename: $0.filename) == files }
                    guard !items.isEmpty else { throw DownloadFailure.message("No \(files.title) files are selected.") }
                }
                handle.rename(.download(name: Self.jobName(items)))
                // The filter may be gone by then; the items belong to its source collection.
                handle.setRetry(retry(.items(items, collection: mediaCollection)))
                handle.status("Downloading…")
                let reusable = mediaCollection.incomingAlbumIdentity == nil && !mediaCollection.isLibraryFilter
                let cached = try await (reusable && items.count == 1 && kind == .original
                    ? repository.cachedOriginalForDownload(items[0], collection: mediaCollection) : nil)
                let result: PhotoDownloadResponse
                if let cached { result = cached }
                else {
                    result = try await repository.downloadPhotos(itemIDs: items.map(\.id), kind: kind, collection: mediaCollection) { progress in
                        Task { @MainActor in handle.progress(fraction: progress.fractionCompleted) }
                    }
                }
                defer { try? FileManager.default.removeItem(at: result.temporaryURL.deletingLastPathComponent()) }
                try Task.checkCancellation()
                handle.status("Saving…")
                let saveTask = Task.detached(priority: .utility) {
                    try Self.save(result.temporaryURL, filename: result.filename, directory: directory)
                }
                let final = try await withTaskCancellationHandler {
                    try await saveTask.value
                } onCancel: { saveTask.cancel() }
                handle.status("Saved to \(final.path)")
                handle.succeed(savedURL: final)
            } catch {
                handle.fail(error, operation: "Download")
            }
            tasks[id] = nil
        }
    }

    /// Opens the item, or the single selected photo, with every file of its stack, or only
    /// those of `files` when given. A retry passes the item's already verified `stackMembers`.
    func edit(repository: CachedPhotosRepository, snapshot: TimelineSnapshot?, selection: BrowserCommandSnapshot?,
              item: PhotoItem?, collection: PhotoCollectionDescriptor, applicationURL: URL, files: PhotoFileKind? = nil,
              stackMembers: [PhotoItem]? = nil) {
        guard !isEnded else { return }
        let capturedSelection = selection?.captureSelection(timeline: snapshot)
        let id = UUID()
        let application = Self.applicationName(applicationURL)
        let handle = activity.begin(.editHandoff(name: item?.filename ?? "Preparing photo…", application: application),
                                    id: id, cancel: { [weak self] in self?.cancel(id) })
        handle.status("Preparing…")
        let source = capturedSelection?.collection ?? collection
        func retry(_ photo: PhotoItem, members: [PhotoItem]?, collection: PhotoCollectionDescriptor) -> ActivityRetry {
            { [weak self] _ in
                guard let self, !isEnded else { return false }
                edit(repository: repository, snapshot: nil, selection: nil, item: photo,
                     collection: collection, applicationURL: applicationURL, files: files, stackMembers: members)
                return true
            }
        }
        if let item { handle.setRetry(retry(item, members: stackMembers, collection: source)) }
        activity.present()
        tasks[id] = Task { [weak self] in
            guard let self else { return }
            var saved: URL?
            do {
                let mediaCollection = await repository.mediaCollection(for: source)
                let photo: PhotoItem
                var members: [PhotoItem] = []
                if let item, let stackMembers {
                    photo = item
                    members = stackMembers
                } else if let item {
                    photo = item
                    // In a stacked view, the hidden files of the item's stack open too.
                    guard let resolved = await StackMemberResolver(repository: repository).members(of: item.id, in: collection) else {
                        throw DownloadFailure.message("The photo's stack could not be verified.")
                    }
                    members = resolved
                } else if let capturedSelection {
                    guard let resolved = await SelectionItemResolver(repository: repository).resolveWithReceipt(capturedSelection),
                          resolved.items.count == 1, let selected = resolved.items.first, selected.hasDisplayableStillImage else {
                        throw DownloadFailure.message("The photo could not be verified.")
                    }
                    photo = selected
                    members = resolved.stackMembers[selected.id] ?? []
                } else { throw DownloadFailure.message("No photo is selected.") }
                var opened = [photo] + members.filter(\.hasDisplayableStillImage)
                if let files {
                    opened = opened.filter { PhotoFileKind(filename: $0.filename) == files }
                    guard !opened.isEmpty else { throw DownloadFailure.message("The stack has no \(files.title) file.") }
                }
                try Task.checkCancellation()
                handle.rename(.editHandoff(name: opened.count == 1 ? opened[0].filename ?? "Photo" : photo.filename ?? "Photo",
                                           application: application))
                // The filter may be gone by then; the verified files belong to its source collection.
                handle.setRetry(retry(photo, members: members, collection: mediaCollection))
                for file in opened {
                    let copy = try await saveEditCopy(file, repository: repository, collection: mediaCollection, handle: handle)
                    saved = copy
                    try Task.checkCancellation()
                    handle.status("Opening…")
                    try await editorOpener(copy, applicationURL)
                }
                if let saved {
                    handle.status(opened.count == 1 ? "Saved to \(saved.path)"
                                  : "Saved \(opened.count) files to \(saved.deletingLastPathComponent().path)")
                    handle.succeed(savedURL: saved)
                }
            } catch {
                handle.fail(error, operation: "Edit With", note: saved.map { "File saved to \($0.path)" })
            }
            tasks[id] = nil
        }
    }

    /// Downloads one photo's original (or Live Photo still) and saves a copy to the edits folder.
    private func saveEditCopy(_ photo: PhotoItem, repository: CachedPhotosRepository, collection: PhotoCollectionDescriptor,
                              handle: ActivityHandle) async throws -> URL {
        let mediaCollection = try await repository.collectionForPhotoEditing(itemID: photo.id, collection: collection)
        handle.status("Downloading…")
        let progress: @Sendable (TransferProgress) -> Void = { value in
            Task { @MainActor in handle.progress(fraction: value.fractionCompleted) }
        }
        let cached = try await repository.cachedOriginalForDownload(photo, includeLivePhoto: true, collection: mediaCollection)
        let response: PhotoDownloadResponse
        if let cached { response = cached }
        else if photo.mediaKind == .livePhoto {
            guard let still = try await repository.livePhotoStillForEditing(photo, collection: mediaCollection, progress: progress) else {
                throw DownloadFailure.message("The Live Photo still is unavailable.")
            }
            response = still
        }
        else {
            response = try await repository.downloadPhotos(itemIDs: [photo.id], kind: .original, collection: mediaCollection,
                                                           progress: progress)
        }
        defer { try? FileManager.default.removeItem(at: response.temporaryURL.deletingLastPathComponent()) }
        try Task.checkCancellation()
        handle.status("Saving…")
        let directoryProvider = editDirectoryProvider
        let saveTask = Task.detached(priority: .utility) {
            let directory = try directoryProvider()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return try Self.save(response.temporaryURL, filename: response.filename, directory: directory)
        }
        return try await withTaskCancellationHandler {
            try await saveTask.value
        } onCancel: { saveTask.cancel() }
    }

    nonisolated static func applicationName(_ url: URL) -> String {
        let name = FileManager.default.displayName(atPath: url.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    nonisolated static func editDirectory() throws -> URL {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw DownloadFailure.message("The Documents folder is unavailable.")
        }
        return documents.appendingPathComponent("Cirrus Photos Edits", isDirectory: true)
    }

    /// Downloads the originals of `items`: one item reuses its cached original or, for a Live
    /// Photo, its still; several items arrive as one ZIP.
    nonisolated static func fetchOriginals(_ items: [PhotoItem], repository: CachedPhotosRepository,
                                           collection: PhotoCollectionDescriptor,
                                           progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> PhotoDownloadResponse {
        if items.count == 1 {
            if let cached = try await repository.cachedOriginalForDownload(items[0], includeLivePhoto: true, collection: collection) {
                return cached
            }
            if items[0].mediaKind == .livePhoto {
                guard let still = try await repository.livePhotoStillForEditing(items[0], collection: collection, progress: progress) else {
                    throw DownloadFailure.message("The Live Photo still is unavailable.")
                }
                return still
            }
        }
        return try await repository.downloadPhotos(itemIDs: items.map(\.id), kind: .original, collection: collection, progress: progress)
    }

    /// Answers one promise of a drag. Finder can ask after the drag ended, so an ended session
    /// fails it here. A placeholder with a progress pie appears at `destination` at once; the
    /// batch's first request starts the shared download and later ones wait for it or take their
    /// file from the finished staging folder. Such a late delivery has its own activity, which
    /// remains only when it fails or is cancelled: the download's entry covers its success.
    func fulfillPromise(_ batch: PhotoPromiseBatch, file: PromisedFile?, destination: URL,
                        completion: @escaping (Error?) -> Void) {
        guard !isEnded else { completion(CancellationError()); return }
        let lateID = UUID()
        let placeholder = PromisePlaceholder(destination: destination, isDirectory: file == nil) { [weak self, weak batch] in
            Task { @MainActor in
                self?.cancel(lateID)
                if let id = batch?.jobID { self?.cancel(id) }
            }
        }
        let request = PhotoPromiseBatch.Request(file: file, placeholder: placeholder, completion: completion)
        switch batch.state {
        case .ready(let staging, let folder, let files):
            let handle = activity.begin(.filePromise(name: file?.filename ?? batch.payload.source.initialName), id: lateID,
                                        cancel: { [weak self] in self?.cancel(lateID) })
            handle.status("Saving…")
            tasks[lateID] = Task { [weak self] in
                if let error = await Self.deliver(request, staging: staging, folder: folder, files: files) {
                    handle.fail(error, operation: "File promise")
                } else {
                    handle.discard()
                }
                self?.tasks[lateID] = nil
            }
        case .failed(let error):
            placeholder.discard()
            completion(error)
        case .running:
            placeholder.update(fraction: batch.fraction)
            batch.requests.append(request)
        case .idle:
            batch.requests.append(request)
            startPromiseBatch(batch)
        }
    }

    private func startPromiseBatch(_ batch: PhotoPromiseBatch) {
        let payload = batch.payload
        let id = UUID()
        batch.state = .running
        batch.jobID = id
        let handle = activity.begin(.filePromise(name: payload.source.initialName), id: id,
                                    cancel: { [weak self] in self?.cancel(id) })
        handle.status("Preparing…")
        tasks[id] = Task { [weak self] in
            do {
                let mediaCollection = await payload.repository.mediaCollection(for: payload.source.collection)
                var items = try await payload.source.resolve(repository: payload.repository).flatMap { $0 }
                if case .files(let promised) = payload.delivery {
                    let ids = Set(promised.map(\.itemID))
                    items = items.filter { ids.contains($0.id) }
                    guard !items.isEmpty else { throw DownloadFailure.message("The promised photos could not be verified.") }
                }
                handle.rename(.filePromise(name: Self.jobName(items)))
                handle.status("Downloading…")
                let response = try await Self.fetchOriginals(items, repository: payload.repository, collection: mediaCollection) { value in
                    Task { @MainActor in
                        handle.progress(fraction: value.fractionCompleted)
                        if let fraction = value.fractionCompleted { batch.report(fraction) }
                    }
                }
                defer { try? FileManager.default.removeItem(at: response.temporaryURL.deletingLastPathComponent()) }
                try Task.checkCancellation()
                handle.status(items.count > 1 ? "Unzipping…" : "Saving…")
                let near = batch.requests.first?.placeholder.url ?? FileManager.default.temporaryDirectory
                let promised: [PromisedFile]
                if case .files(let files) = payload.delivery { promised = files } else { promised = [] }
                let extractTask = Task.detached(priority: .utility) { () throws -> (PromiseStaging, URL, [Int64: URL]) in
                    let root = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                           appropriateFor: near, create: true)
                    let staging = PromiseStaging(root: root)
                    let folder = root.appendingPathComponent("payload", isDirectory: true)
                    try Self.populateFolder(folder, from: response.temporaryURL, filename: response.filename)
                    return (staging, folder, promised.isEmpty ? [:] : try Self.locate(promised, in: folder))
                }
                let (staging, folder, files) = try await withTaskCancellationHandler {
                    try await extractTask.value
                } onCancel: { extractTask.cancel() }
                try Task.checkCancellation()
                batch.state = .ready(staging, folder: folder, files: files)
                let pending = batch.requests
                batch.requests = []
                var firstError: (any Error)?
                for request in pending {
                    if let error = await Self.deliver(request, staging: staging, folder: folder, files: files), firstError == nil {
                        firstError = error
                    }
                }
                // Like a cancelled download, a cancelled delivery refuses the batch's later requests.
                if Task.isCancelled { batch.state = .failed(CancellationError()) }
                if let firstError { throw firstError }
                let saved = pending.map(\.placeholder.url)
                handle.status(saved.count == 1 ? "Saved to \(saved[0].path)" : "Saved \(saved.count) files to \(saved[0].deletingLastPathComponent().path)")
                handle.succeed(savedURL: saved.first)
            } catch {
                if case .running = batch.state { batch.state = .failed(error) }
                let pending = batch.requests
                batch.requests = []
                for request in pending {
                    request.placeholder.discard()
                    request.completion(error)
                }
                handle.fail(error, operation: "File promise")
            }
            self?.tasks[id] = nil
        }
    }

    /// Places one promised item and settles its promise, as cancelled when the calling task is.
    /// Returns the error it reported.
    private static func deliver(_ request: PhotoPromiseBatch.Request, staging: PromiseStaging,
                                folder: URL, files: [Int64: URL]) async -> (any Error)? {
        let placeholder = request.placeholder
        do {
            try Task.checkCancellation()
            let source: URL
            if let file = request.file {
                guard let located = files[file.itemID] else {
                    throw DownloadFailure.message("\(file.filename) was not in the download.")
                }
                source = located
            } else { source = folder }
            let copy = Task.detached(priority: .utility) {
                try withExtendedLifetime(staging) { try placeholder.install(copyOf: source) }
            }
            try await withTaskCancellationHandler {
                try await copy.value
            } onCancel: { copy.cancel() }
        } catch {
            placeholder.discard()
            request.completion(error)
            return error
        }
        request.completion(nil)
        return nil
    }

    /// Fills a new folder with the contents of a ZIP download, or with a single-file response.
    nonisolated static func populateFolder(_ folder: URL, from source: URL, filename: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try Task.checkCancellation()
        if try isZIPArchive(source) {
            try unzip(source, into: folder)
            try tidyExtractedFolder(folder)
        } else {
            let name = URL(fileURLWithPath: filename).lastPathComponent
            try fm.copyItem(at: source, to: folder.appendingPathComponent(name.isEmpty ? "Photo" : name))
        }
        try Task.checkCancellation()
        guard !(try fm.contentsOfDirectory(atPath: folder.path)).isEmpty else {
            throw DownloadFailure.message("The download contained no files.")
        }
    }

    nonisolated static func isZIPArchive(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // Local file header, or the end record of an empty archive.
        let signature = [UInt8](try handle.read(upToCount: 4) ?? Data())
        return signature == [0x50, 0x4b, 0x03, 0x04] || signature == [0x50, 0x4b, 0x05, 0x06]
    }

    private nonisolated static func unzip(_ archive: URL, into folder: URL) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        task.arguments = ["-x", "-k", archive.path, folder.path]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        while task.isRunning {
            if Task.isCancelled { task.terminate(); task.waitUntilExit(); throw CancellationError() }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard task.terminationStatus == 0 else { throw DownloadFailure.message("Could not unzip the download.") }
    }

    /// Drops archive metadata, rejects links that could point outside the folder, and lifts the
    /// contents out of a lone wrapper directory so the promised folder is the container.
    private nonisolated static func tidyExtractedFolder(_ folder: URL) throws {
        let fm = FileManager.default
        for entry in ["__MACOSX", ".DS_Store"] { try? fm.removeItem(at: folder.appendingPathComponent(entry)) }
        if let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            for case let url as URL in walker {
                if try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                    throw DownloadFailure.message("The download contained an unsafe link.")
                }
            }
        }
        let entries = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])
        guard entries.count == 1, let wrapper = entries.first,
              try wrapper.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { return }
        for child in try fm.contentsOfDirectory(at: wrapper, includingPropertiesForKeys: nil) {
            try fm.moveItem(at: child, to: folder.appendingPathComponent(child.lastPathComponent))
        }
        try fm.removeItem(at: wrapper)
    }

    func cancel(_ id: UUID) { tasks[id]?.cancel() }
    /// Cancels every transfer; each settles as cancelled in the Activity panel.
    func cancelAll() {
        for task in tasks.values { task.cancel() }
    }
    /// Cancels every transfer and refuses new ones; used when the session ends.
    func end() {
        isEnded = true
        cancelAll()
    }
    nonisolated static func jobName(_ items: [PhotoItem]) -> String {
        if items.count == 1 { return items[0].filename ?? "Photo" }
        let formatter = DateFormatter.make(.styles(date: .medium, time: .none))
        let times = items.map(\.time)
        let first = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(times.min()!)))
        let last = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(times.max()!)))
        return first == last ? first : "\(first) – \(last)"
    }
    nonisolated static func save(_ source: URL, filename: String, directory: URL) throws -> URL {
        let fm = FileManager.default
        let replacementDirectory = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                              appropriateFor: directory.appendingPathComponent(filename), create: true)
        defer { try? fm.removeItem(at: replacementDirectory) }
        let staging = replacementDirectory.appendingPathComponent(UUID().uuidString)
        try Task.checkCancellation()
        // A ZIP response is a multi-item download; save its files as a folder rather than the archive.
        var unzips = URL(fileURLWithPath: filename).pathExtension.lowercased() == "zip"
        if unzips { unzips = try isZIPArchive(source) }
        if unzips { try populateFolder(staging, from: source, filename: filename) }
        else { try fm.copyItem(at: source, to: staging) }
        try Task.checkCancellation()
        let name = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        let ext = unzips ? "" : URL(fileURLWithPath: filename).pathExtension
        for number in 0..<10000 {
            let suffix = number == 0 ? "" : " \(number)"
            let final = directory.appendingPathComponent(name + suffix + (ext.isEmpty ? "" : "." + ext))
            try Task.checkCancellation()
            if renamex_np(staging.path, final.path, UInt32(RENAME_EXCL)) == 0 { return final }
            if errno == EEXIST { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        throw DownloadFailure.message("Could not find an available filename.")
    }
}

private enum DownloadFailure: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let message) = self { return message }; return nil }
}

final class PhotoDownloadMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    @objc private func invoke() { handler() }
}

let photoDownloadActions: [(String, PhotoDownloadKind, Bool)] = [
    ("Download", .original, false), ("Download to…", .original, true),
    ("Download Compressed JPEG", .compressedJPEG, false), ("Download Compressed JPEG to…", .compressedJPEG, true)
]

/// The download actions. With `fileKinds`, Download and Download to… become submenus of
/// All Files and each kind.
func photoDownloadMenu(fileKinds: [PhotoFileKind] = [],
                       _ action: @escaping (PhotoDownloadKind, Bool, PhotoFileKind?) -> Void) -> NSMenu {
    let menu = NSMenu()
    for (title, kind, choose) in photoDownloadActions {
        guard kind == .original, !fileKinds.isEmpty else {
            menu.addItem(PhotoDownloadMenuItem(title: title) { action(kind, choose, nil) })
            continue
        }
        let ellipsis = choose ? "…" : ""
        let submenu = NSMenu(title: title)
        submenu.addItem(PhotoDownloadMenuItem(title: "All Files" + ellipsis) { action(kind, choose, nil) })
        submenu.addItem(.separator())
        for fileKind in fileKinds {
            submenu.addItem(PhotoDownloadMenuItem(title: fileKind.title + ellipsis) { action(kind, choose, fileKind) })
        }
        let parent = NSMenuItem(title: choose ? "Download To" : title, action: nil, keyEquivalent: "")
        parent.submenu = submenu
        menu.addItem(parent)
    }
    return menu
}

@MainActor
func makeEditorMenu(applications: [URL], onChoose: @escaping (URL) -> Void,
                    onOther: @escaping () -> Void) -> NSMenu {
    let submenu = NSMenu(title: "Edit With")
    for application in applications {
        let item = PhotoDownloadMenuItem(title: PhotoDownloadManager.applicationName(application)) { onChoose(application) }
        let icon = (NSWorkspace.shared.icon(forFile: application.path).copy() as? NSImage)
        icon?.size = NSSize(width: 16, height: 16)
        icon?.isTemplate = false
        item.image = icon
        item.preferredImageVisibility = .visible
        submenu.addItem(item)
    }
    if !applications.isEmpty { submenu.addItem(.separator()) }
    submenu.addItem(PhotoDownloadMenuItem(title: "Other…", handler: onOther))
    return submenu
}

/// Adds Edit With for `filename`. With `stackFileExtensions` holding two kinds of file, it
/// offers All Files and each kind, each with its own applications.
@MainActor
func addEditMenu(to menu: NSMenu, filename: String?, stackFileExtensions: [String] = [],
                 onChoose: @escaping (URL, PhotoFileKind?) -> Void) {
    let choices = PhotoFileKind.offered(stacks: [stackFileExtensions])
    let submenu: NSMenu
    if choices.isEmpty {
        submenu = editorMenu(fileExtension: filename.map { URL(fileURLWithPath: $0).pathExtension } ?? "") { onChoose($0, nil) }
    } else {
        submenu = NSMenu(title: "Edit With")
        let all = NSMenuItem(title: "All Files", action: nil, keyEquivalent: "")
        all.submenu = editorMenu(fileExtension: filename.map { URL(fileURLWithPath: $0).pathExtension } ?? "") { onChoose($0, nil) }
        submenu.addItem(all)
        submenu.addItem(.separator())
        for choice in choices {
            let item = NSMenuItem(title: choice.kind.title, action: nil, keyEquivalent: "")
            item.submenu = editorMenu(fileExtension: choice.fileExtension) { onChoose($0, choice.kind) }
            submenu.addItem(item)
        }
    }
    menu.addItem(.separator())
    let parent = NSMenuItem(title: "Edit With", action: nil, keyEquivalent: "")
    parent.submenu = submenu
    menu.addItem(parent)
}

/// The applications that open `fileExtension`, then Other….
@MainActor
private func editorMenu(fileExtension: String, onChoose: @escaping (URL) -> Void) -> NSMenu {
    let applications = UTType(filenameExtension: fileExtension).map {
        NSWorkspace.shared.urlsForApplications(toOpen: $0)
    } ?? []
    return makeEditorMenu(applications: applications, onChoose: onChoose) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let application = panel.url { onChoose(application) }
    }
}

@MainActor
func confirmStoppingDownloads(_ session: AppSession?) -> Bool {
    guard let session, session.hasActiveTransfers else { return true }
    guard runModalAlert(
        "Transfers Are Running",
        informativeText: "Closing the app will cancel active uploads and downloads. Check upload destinations before retrying.",
        buttons: ["Close and Cancel Transfers", "Keep Open"]
    ) else { return false }
    session.cancelTransfers()
    return true
}

struct DownloadCloseGuard: NSViewRepresentable {
    let session: AppSession
    func makeNSView(context: Context) -> DownloadCloseGuardView { DownloadCloseGuardView() }
    func updateNSView(_ view: DownloadCloseGuardView, context: Context) { view.session = session }
}

final class DownloadCloseGuardView: NSView {
    weak var session: AppSession? { didSet { proxy?.session = session } }
    private var proxy: DownloadWindowDelegate?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, proxy == nil else { return }
        let delegate = DownloadWindowDelegate(original: window.delegate)
        delegate.session = session
        proxy = delegate
        window.delegate = delegate
    }
}

final class DownloadWindowDelegate: NSObject, NSWindowDelegate {
    weak var original: (any NSWindowDelegate)?
    weak var session: AppSession?
    init(original: (any NSWindowDelegate)?) { self.original = original }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard original?.windowShouldClose?(sender) ?? true else { return false }
        return confirmStoppingDownloads(session)
    }
    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (original?.responds(to: selector) ?? false)
    }
    override func forwardingTarget(for selector: Selector!) -> Any? {
        if original?.responds(to: selector) == true { return original }
        return super.forwardingTarget(for: selector)
    }
}
