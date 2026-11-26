import Foundation.NSFileManager
import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct ExportRow: Identifiable {
    let media: Media
    var id: String { media.id }
    var state: String = "Waiting"
    var result: URL?
    var retryable = false
}

enum LibraryScope: String, CaseIterable {
    case all = "All Media"
    case photos = "Photos"
    case videos = "Videos"
    case deleted = "Recently Deleted"

    func contains(_ item: Media) -> Bool {
        if self == .deleted { return item.deletedAt != nil }
        guard item.deletedAt == nil else { return false }
        switch self {
        case .photos: return item.kind == .photo
        case .videos: return item.kind == .video
        default: return true
        }
    }
}

@MainActor
final class StudioModel: ObservableObject {
    @Published private(set) var items: [Media] = []
    @Published var selection: Set<String> = []
    @Published var scope: LibraryScope = .all {
        didSet { if oldValue != scope { selection = [] } }
    }
    @Published var search = ""
    @Published private(set) var preview: PreviewContent?
    @Published private(set) var flatImage: NSImage?
    @Published private(set) var flatPlayer: AVPlayer?
    @Published private(set) var previewProgress: Double?
    @Published private(set) var previewError: String?
    @Published private(set) var busy: String?
    @Published private(set) var progress = 0.0
    @Published private(set) var status: String?
    @Published private(set) var importFailures: [String] = []
    @Published private(set) var jobs: [ExportRow] = []
    @Published var showQueue = false
    @Published var showCameraBrowser = false
    @Published private(set) var scanningCamera = false
    @Published private(set) var cameraFiles: [CameraFile] = []
    @Published private(set) var cameraError: String?
    @Published private(set) var available = false
    private var library: Library?
    private var operation: Cancellation?
    private var preparing: Cancellation?
    private var lastFolder: URL?
    private var lastPanorama: PanoramaExport = .jpeg
    private var cameraSession: (connection: CameraConnection, token: Cancellation)?

    init() {
        do {
            let root: URL
            if let path = ProcessInfo.processInfo.environment["GEAR360_LIBRARY_PATH"], path.hasPrefix("/") {
                root = URL(fileURLWithPath: path, isDirectory: true)
            } else {
                let base = try Foundation.FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                                  appropriateFor: nil, create: true)
                root = base.appendingPathComponent("Gear 360 Studio", isDirectory: true)
            }
            let store = try Library(root: root)
            items = try store.load()
            library = store
            available = true
            refreshVideoLayouts(in: store)
        } catch {
            status = "The library could not be opened. \(error.localizedDescription)"
        }
    }

    private func refreshVideoLayouts(in library: Library) {
        guard items.contains(where: { $0.deletedAt == nil && $0.needsVideoLayoutCheck }) else { return }
        let existing = items
        let token = Cancellation()
        busy = "Checking previously imported videos"
        operation = token
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let updated = try library.refreshVideoLayouts(existing, cancellation: token)
                await self?.finishVideoLayoutCheck(updated)
            } catch is CancellationError {
                await self?.finishVideoLayoutCheck(existing)
            } catch {
                await self?.finishVideoLayoutCheck(existing, error: error.localizedDescription)
            }
        }
    }

    private func finishVideoLayoutCheck(_ updated: [Media], error: String? = nil) {
        let oldLayout = focused?.layout
        items = updated
        busy = nil
        operation = nil
        if let error { status = "Video layouts could not be saved. \(error)" }
        if oldLayout != focused?.layout { prepareSelection() }
    }

    var visibleItems: [Media] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.filter { scope.contains($0) && (query.isEmpty || $0.name.localizedStandardContains(query)) }
    }
    var selected: [Media] { visibleItems.filter { selection.contains($0.id) } }
    var focused: Media? { selected.count == 1 ? selected.first : nil }
    var originalsForExport: [Media] { selected.filter { $0.deletedAt == nil } }
    var exportable: [Media] { originalsForExport.filter(\.canProcess) }
    var photosForExport: [Media] { exportable.filter { $0.kind == .photo } }
    var canRetry: Bool { busy == nil && jobs.contains(where: \.retryable) }
    var canDelete: Bool { busy == nil && scope != .deleted && !selected.isEmpty }
    var canRestore: Bool { busy == nil && scope == .deleted && !selected.isEmpty }

    func deleteSelected() { setDeleted(true) }
    func restoreSelected() { setDeleted(false) }

    private func setDeleted(_ deleted: Bool) {
        guard deleted ? canDelete : canRestore, let library else { return }
        let ids = Set(selected.map(\.id))
        do {
            items = try library.setDeleted(ids, in: items, at: deleted ? Date() : nil)
            if deleted { jobs.removeAll { ids.contains($0.id) && $0.result == nil } }
            selection.subtract(ids)
            prepareSelection()
            status = deleted ? "Moved \(ids.count) to Recently Deleted" : "Restored \(ids.count) to the library"
        } catch {
            status = error.localizedDescription
        }
    }

    func trashSelected() {
        guard canRestore, let library else { return }
        let targets = selected
        let existing = items
        busy = "Moving copies to Finder Trash"
        progress = 0
        importFailures = []
        Task.detached(priority: .userInitiated) { [weak self] in
            var removed: Set<String> = []
            var errors: [String] = []
            for item in targets {
                do {
                    try library.moveToFinderTrash(item)
                    removed.insert(item.id)
                } catch {
                    errors.append("\(item.name): \(error.localizedDescription)")
                }
            }
            var updated = existing.filter { !removed.contains($0.id) }
            do { try library.save(updated) }
            catch {
                updated = existing
                errors.append(error.localizedDescription)
            }
            await self?.finishTrash(updated, moved: removed.count, errors: errors)
        }
    }

    private func finishTrash(_ updated: [Media], moved: Int, errors: [String]) {
        items = updated
        selection.formIntersection(Set(visibleItems.map(\.id)))
        importFailures = errors
        busy = nil
        status = "Moved \(moved) to Finder Trash" + (errors.isEmpty ? "" : " · \(errors.count) issues")
    }

    func scanCamera() {
        guard busy == nil, available else { return }
        showCameraBrowser = true
        scanningCamera = true
        cameraFiles = []
        cameraError = nil
        let previous = cameraSession
        cameraSession = nil
        let token = Cancellation()
        operation = token
        busy = "Scanning the USB camera"
        progress = 0
        Task.detached(priority: .userInitiated) { [weak self] in
            previous?.connection.close()
            do {
                let camera = try CameraConnection(cancellation: token)
                try camera.open()
                let files = try camera.files()
                try token.check()
                let retained = await self?.finishCameraScan(files: files, session: (camera, token))
                if retained != true { camera.close() }
            } catch is CancellationError {
                await self?.finishCameraScan(files: [], message: "Scan cancelled.")
            } catch {
                await self?.finishCameraScan(files: [], message: error.localizedDescription)
            }
        }
    }

    @discardableResult
    private func finishCameraScan(files: [CameraFile], message: String? = nil,
                                  session: (CameraConnection, Cancellation)? = nil) -> Bool {
        cameraFiles = files
        cameraError = message
        scanningCamera = false
        busy = nil
        operation = nil
        if showCameraBrowser, let session {
            cameraSession = session
            return true
        }
        return false
    }

    func closeCameraBrowser() {
        if scanningCamera { cancel() }
        if let session = cameraSession {
            cameraSession = nil
            Task.detached { session.connection.close() }
        }
    }

    func importCameraFiles(_ ids: Set<UInt32>) {
        let files = cameraFiles.filter { ids.contains($0.id) }
        guard let library, let session = cameraSession, busy == nil, !files.isEmpty else { return }
        cameraSession = nil
        showCameraBrowser = false
        let token = session.token
        let existing = items
        operation = token
        busy = "Connecting to the USB camera"
        progress = 0
        importFailures = []
        Task.detached(priority: .userInitiated) { [weak self] in
            let manager = Foundation.FileManager.default
            let staging = manager.temporaryDirectory.appendingPathComponent("Gear360-\(UUID().uuidString)", isDirectory: true)
            defer {
                session.connection.close()
                try? manager.removeItem(at: staging)
            }
            var items = existing
            var hashes = Set(existing.map(\.id))
            var imported: [String] = []
            var duplicates = 0
            var issues: [String] = []
            var cancelled = false
            do {
                try manager.createDirectory(at: staging, withIntermediateDirectories: false)
                let camera = session.connection
                for (index, file) in files.enumerated() {
                    try token.check()
                    let message = "Copying \(file.name) from camera"
                    await self?.updateOperation(message, progress: Double(index) / Double(files.count))
                    let temporary = staging.appendingPathComponent(file.name)
                    defer { try? manager.removeItem(at: temporary) }
                    let update = self
                    try camera.download(file, to: temporary) { fraction in
                        Task { @MainActor in
                            guard update?.operation === token else { return }
                            update?.progress = max(update?.progress ?? 0, (Double(index) + fraction) / Double(files.count))
                        }
                    }
                    do {
                        if let media = try library.ingest(temporary, known: hashes, cancellation: token) {
                            try library.save(items + [media])
                            items.append(media)
                            hashes.insert(media.id)
                            imported.append(media.id)
                        } else {
                            duplicates += 1
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        issues.append("\(file.name): \(error.localizedDescription)")
                    }
                }
            } catch is CancellationError {
                cancelled = true
            } catch {
                issues.append(error.localizedDescription)
            }
            await self?.finishImport(items, added: imported, duplicates: duplicates, errors: issues, cancelled: cancelled)
        }
    }

    func pickImport() {
        guard busy == nil, available else { return }
        let panel = NSOpenPanel()
        panel.title = "Import Gear 360 media"
        panel.prompt = "Import"
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.jpeg, .png, .tiff, .mpeg4Movie]
        panel.begin { [weak self] answer in
            if answer == .OK { self?.importURLs(panel.urls) }
        }
    }

    func importURLs(_ urls: [URL]) {
        guard busy == nil, let library, !urls.isEmpty else { return }
        let token = Cancellation()
        let existing = items
        operation = token
        busy = "Scanning for photos and videos"
        progress = 0
        importFailures = []
        Task.detached(priority: .userInitiated) { [weak self] in
            var items = existing
            var known = Set(existing.map(\.id))
            var newIDs: [String] = []
            var duplicates = 0
            var errors: [String] = []
            var cancelled = false
            do {
                let candidates = try Library.candidates(urls, cancellation: token)
                for (index, file) in candidates.enumerated() {
                    try token.check()
                    await self?.updateOperation("Importing \(file.lastPathComponent)", progress: Double(index) / Double(candidates.count))
                    do {
                        if let media = try library.ingest(file, known: known, cancellation: token) {
                            try library.save(items + [media])
                            items.append(media)
                            known.insert(media.id)
                            newIDs.append(media.id)
                        } else {
                            duplicates += 1
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        errors.append("\(file.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                if candidates.isEmpty { errors.append("The selection contained no supported photos or MP4 files.") }
            } catch is CancellationError {
                cancelled = true
            } catch {
                errors.append(error.localizedDescription)
            }
            await self?.finishImport(items, added: newIDs, duplicates: duplicates, errors: errors, cancelled: cancelled)
        }
    }

    private func updateOperation(_ name: String, progress: Double) {
        busy = name
        self.progress = progress
    }

    private func finishImport(_ media: [Media], added: [String], duplicates: Int, errors: [String], cancelled: Bool) {
        items = media
        importFailures = errors
        busy = nil
        operation = nil
        let count = added.count
        var parts = [cancelled ? "Import cancelled" : "Imported \(count) \(count == 1 ? "item" : "items")"]
        if cancelled && count > 0 { parts.append("\(count) saved") }
        if duplicates > 0 { parts.append("\(duplicates) already in library") }
        if !errors.isEmpty { parts.append("\(errors.count) issue\(errors.count == 1 ? "" : "s")") }
        status = parts.joined(separator: " · ")
        if selection.isEmpty, let first = visibleItems.first(where: { added.contains($0.id) }) {
            selection = [first.id]
        }
    }

    func prepareSelection() {
        preparing?.cancel()
        preparing = nil
        preview?.player?.pause()
        flatPlayer?.pause()
        preview = nil
        flatPlayer = nil
        flatImage = nil
        previewError = nil
        previewProgress = nil
        guard let media = focused, media.deletedAt == nil, let library else { return }
        let token = Cancellation()
        preparing = token
        previewProgress = 0
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let update = self
                let url = try Processing.preview(media, library: library, cancellation: token) { fraction in
                    Task { @MainActor in update?.updatePreview(fraction, token: token) }
                }
                try token.check()
                if !media.canProcess {
                    let image = media.kind == .photo ? NSImage(contentsOf: url) : nil
                    if media.kind == .photo && image == nil { throw AppError("The image could not be decoded.") }
                    await self?.finishFlatPreview(url: url, image: image, token: token)
                    return
                }
                let photo = try media.kind == .photo ? PixelFrames.from(Inspector.image(url)) : nil
                await self?.finishPreview(url: url, photo: photo, token: token)
            } catch is CancellationError {
                return
            } catch {
                await self?.failPreview(error.localizedDescription, token: token)
            }
        }
    }

    private func finishFlatPreview(url: URL, image: NSImage?, token: Cancellation) {
        guard preparing === token else { return }
        preparing = nil
        previewProgress = nil
        if let image { flatImage = image }
        else { flatPlayer = AVPlayer(url: url) }
    }

    private func updatePreview(_ fraction: Double, token: Cancellation) {
        if preparing === token { previewProgress = fraction }
    }

    private func finishPreview(url: URL, photo: CVPixelBuffer?, token: Cancellation) {
        guard preparing === token else { return }
        preparing = nil
        previewProgress = nil
        preview = photo.map(PreviewContent.init(photo:)) ?? PreviewContent(video: url)
    }

    private func failPreview(_ message: String, token: Cancellation) {
        guard preparing === token else { return }
        preparing = nil
        previewProgress = nil
        previewError = message
    }

    func markDual(_ media: Media) {
        guard busy == nil, media.layout == .unknown, media.profile != nil, let library,
              let index = items.firstIndex(where: { $0.id == media.id }) else { return }
        var updated = items
        updated[index].layout = .dual
        do {
            try library.save(updated)
            items = updated
            prepareSelection()
        } catch {
            status = error.localizedDescription
        }
    }

    func pickExport() { pickExport(exportable.count == originalsForExport.count ? .jpeg : .original) }

    func pickExport(_ panorama: PanoramaExport, photosOnly: Bool = false) {
        let media = if case .original = panorama { originalsForExport }
        else { photosOnly ? photosForExport : exportable }
        guard !media.isEmpty, busy == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose an export folder"
        panel.prompt = "Export"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = lastFolder
        panel.begin { [weak self] answer in
            if answer == .OK, let folder = panel.url { self?.startExport(media, to: folder, panorama: panorama, retry: false) }
        }
    }

    func retryExports() {
        guard canRetry, let lastFolder else { return }
        startExport(jobs.filter(\.retryable).map(\.media), to: lastFolder, panorama: lastPanorama, retry: true)
    }

    private func startExport(_ media: [Media], to folder: URL, panorama: PanoramaExport, retry: Bool) {
        guard let library, busy == nil, !media.isEmpty else { return }
        if !retry { jobs = media.map { ExportRow(media: $0) } }
        lastFolder = folder
        lastPanorama = panorama
        showQueue = true
        let token = Cancellation()
        operation = token
        busy = "Preparing export"
        progress = 0
        importFailures = []
        Task.detached(priority: .userInitiated) { [weak self] in
            var done = 0
            var failed = 0
            var cancelled = 0
            for (index, item) in media.enumerated() {
                do {
                    try token.check()
                    await self?.exporting(item, progress: Double(index) / Double(media.count))
                    let update = self
                    let output = try Processing.export(item, library: library, folder: folder, panorama: panorama, cancellation: token) { fraction in
                        Task { @MainActor in
                            update?.updateExportProgress((Double(index) + fraction) / Double(media.count), id: item.id, token: token)
                        }
                    }
                    await self?.updateJob(item.id, state: "Exported", url: output, retry: false)
                    done += 1
                } catch is CancellationError {
                    await self?.updateJob(item.id, state: "Cancelled", url: nil, retry: true)
                    cancelled += 1
                } catch {
                    await self?.updateJob(item.id, state: error.localizedDescription, url: nil, retry: true)
                    failed += 1
                }
            }
            await self?.finishExport(done: done, failed: failed, cancelled: cancelled)
        }
    }

    private func exporting(_ item: Media, progress: Double) {
        updateJob(item.id, state: "Exporting", url: nil, retry: false)
        updateOperation("Exporting \(item.name)", progress: progress)
    }

    private func updateExportProgress(_ fraction: Double, id: String, token: Cancellation) {
        if operation === token, jobs.first(where: { $0.id == id })?.state == "Exporting" {
            progress = max(progress, fraction)
        }
    }

    private func updateJob(_ id: String, state: String, url: URL?, retry: Bool) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].state = state
        jobs[index].result = url
        jobs[index].retryable = retry
    }

    private func finishExport(done: Int, failed: Int, cancelled: Int) {
        busy = nil
        operation = nil
        var parts = ["Exported \(done) \(done == 1 ? "item" : "items")"]
        if failed > 0 { parts.append("\(failed) failed") }
        if cancelled > 0 { parts.append("\(cancelled) cancelled") }
        status = parts.joined(separator: " · ")
    }

    var canCancel: Bool { operation != nil }
    func cancel() { operation?.cancel() }
}
