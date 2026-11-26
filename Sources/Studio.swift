import AppKit
import SwiftUI

@main
struct Gear360Studio: App {
    @StateObject private var model = StudioModel()

    var body: some Scene {
        Window("Gear 360 Studio", id: "studio") {
            StudioWindow(model: model)
                .frame(minWidth: 760, minHeight: 510)
        }
        .defaultSize(width: 1100, height: 725)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Import Files or Folder…", action: model.pickImport)
                    .keyboardShortcut("o")
                    .disabled(!model.available || model.busy != nil)
                Button("Import from USB Camera…", action: model.scanCamera)
                    .disabled(!model.available || model.busy != nil)
                Button("Export Selected…", action: model.pickExport)
                    .keyboardShortcut("e")
                    .disabled(model.originalsForExport.isEmpty || model.busy != nil)
            }
            CommandMenu("Library") {
                Button("Move to Recently Deleted", action: model.deleteSelected)
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(!model.canDelete)
                Button("Restore Selected", action: model.restoreSelected)
                    .disabled(!model.canRestore)
            }
        }
    }
}

struct StudioWindow: View {
    @ObservedObject var model: StudioModel
    @State private var resetID = 0
    @State private var confirmingDual = false
    @State private var dropTargeted = false
    @State private var showImportIssues = false
    @State private var confirmFinderTrash = false

    var body: some View {
        NavigationSplitView {
            sidebar
            .navigationSplitViewColumnWidth(min: 200, ideal: 255, max: 350)
        } detail: {
            VStack(spacing: 0) {
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                if model.showQueue && !model.jobs.isEmpty {
                    Divider()
                    queue
                }
                Divider()
                statusBar
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button("Files or Folder…", action: model.pickImport)
                    Button("USB Camera…", action: model.scanCamera)
                } label: {
                    Label("Import", systemImage: "square.and.arrow.down")
                }.disabled(!model.available || model.busy != nil)
                exportMenu
                if model.scope == .deleted {
                    Button(action: model.restoreSelected) { Label("Restore", systemImage: "arrow.uturn.backward") }
                        .disabled(!model.canRestore)
                } else {
                    Button(action: model.deleteSelected) { Label("Remove", systemImage: "trash") }
                        .disabled(!model.canDelete)
                }
                if !model.jobs.isEmpty {
                    Button { model.showQueue.toggle() } label: { Label("Export Queue", systemImage: "list.bullet") }
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard model.available, model.busy == nil else { return false }
            model.importURLs(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: model.selection) { model.prepareSelection() }
        .onChange(of: model.search) {
            model.selection.formIntersection(Set(model.visibleItems.map(\.id)))
        }
        .confirmationDialog("Move selected copies to Finder Trash?", isPresented: $confirmFinderTrash,
                            titleVisibility: .visible) {
            Button("Move to Finder Trash", role: .destructive, action: model.trashSelected)
        } message: {
            Text("You can recover the imported files from Finder Trash until it is emptied.")
        }
        .sheet(isPresented: $model.showCameraBrowser, onDismiss: model.closeCameraBrowser) {
            CameraPicker(model: model)
        }
        .sheet(isPresented: $showImportIssues) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Operation issues").font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(model.importFailures.enumerated()), id: \.offset) { _, issue in
                            Text(issue).textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(minHeight: 100, maxHeight: 260)
                Button("Done") { showImportIssues = false }.keyboardShortcut(.defaultAction)
            }.padding(20).frame(width: 500)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Picker("Library", selection: $model.scope) {
                    ForEach(LibraryScope.allCases, id: \.self) { scope in
                        Text(scope.rawValue).tag(scope)
                    }
                }
                .labelsHidden()
                .accessibilityLabel("Library view")
                Text("\(model.visibleItems.count)").monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityLabel("\(model.visibleItems.count) items")
            }.padding(12)

            TextField("Search by filename", text: $model.search)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 12).padding(.bottom, 10)

            if model.visibleItems.isEmpty {
                Spacer()
                Text(model.search.isEmpty ? "No items in this view." : "No matching filenames.")
                    .font(.callout).foregroundStyle(.secondary).padding(16)
                Spacer()
            } else {
                List(model.visibleItems, selection: $model.selection) { media in
                    HStack(spacing: 10) {
                        Image(systemName: media.kind == .photo ? "photo" : "film")
                            .foregroundStyle(.secondary).frame(width: 19)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(media.name).lineLimit(1).truncationMode(.middle)
                            Text(media.layout.rawValue).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 5)
                    .tag(media.id)
                    .help(media.name)
                }
                .listStyle(.sidebar)
            }
        }
    }

    private var exportMenu: some View {
        Menu {
            Button("Original Files…") { model.pickExport(.original) }
            Divider()
            Button("360° JPEG or MP4…") { model.pickExport(.jpeg) }
                .disabled(model.exportable.isEmpty)
            Group {
                Button("360° PNG…") { model.pickExport(.png, photosOnly: true) }
                Button("360° TIFF…") { model.pickExport(.tiff, photosOnly: true) }
                Button("180° Wide Panorama…") {
                    model.pickExport(.wide(yaw: model.preview?.pose.yaw ?? 0), photosOnly: true)
                }
            }.disabled(model.photosForExport.isEmpty)
            Button("Current View as JPEG…") {
                if let pose = model.preview?.pose { model.pickExport(.currentView(pose), photosOnly: true) }
            }.disabled(model.focused?.kind != .photo || model.preview?.photo == nil)
        } label: {
            Label("Export", systemImage: "square.and.arrow.up")
        }
        .disabled(model.originalsForExport.isEmpty || model.busy != nil)
    }

    @ViewBuilder private var detail: some View {
        if model.scope == .deleted {
            ContentUnavailableView {
                Label("Recently Deleted", systemImage: "trash")
            } description: {
                Text(model.selected.isEmpty
                     ? "Select items to restore them or move their imported copies to Finder Trash."
                     : "\(model.selected.count) selected")
            } actions: {
                Button("Restore", action: model.restoreSelected).disabled(!model.canRestore)
                Button("Move to Finder Trash…") { confirmFinderTrash = true }.disabled(!model.canRestore)
            }
        } else if let media = model.focused {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(media.name).font(.title2.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        Text("\(media.width) × \(media.height)  ·  \(media.layout.rawValue)")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                    Spacer()
                    if model.preview != nil {
                        Button { resetID += 1 } label: { Label("Reset View", systemImage: "arrow.counterclockwise") }
                    }
                }.padding(16)
                preview(media)
            }.id(media.id)
        } else if !model.selected.isEmpty {
            ContentUnavailableView("\(model.selected.count) items selected", systemImage: "square.stack",
                                   description: Text("\(model.exportable.count) available for 360° export"))
        } else if !model.items.contains(where: { $0.deletedAt == nil }) {
            ContentUnavailableView {
                Label("Import Gear 360 media", systemImage: "camera.aperture")
            } description: {
                Text("Choose a microSD card, a folder, photos, or MP4 files.")
            } actions: {
                HStack {
                    Button("Import Files…", action: model.pickImport)
                        .buttonStyle(.borderedProminent)
                    Button("USB Camera…", action: model.scanCamera)
                }.disabled(!model.available || model.busy != nil)
            }
        } else {
            ContentUnavailableView("Select a photo or video", systemImage: "viewfinder")
        }
    }

    @ViewBuilder private func preview(_ media: Media) -> some View {
        if model.flatImage != nil || model.flatPlayer != nil {
            if let image = model.flatImage {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel(media.name)
            } else if let player = model.flatPlayer {
                FlatVideoViewport(player: player).id(ObjectIdentifier(player))
                if let duration = media.duration {
                    PlaybackControls(player: player, duration: duration)
                        .id(ObjectIdentifier(player))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                }
            }
            if media.layout == .unknown && media.profile != nil {
                Button("Use SM-R210 Profile…") { confirmingDual = true }
                    .disabled(model.busy != nil)
                    .padding(.bottom, 8)
                    .confirmationDialog("Apply the SM-R210 dual-fisheye profile?", isPresented: $confirmingDual,
                                        titleVisibility: .visible) {
                        Button("Apply Profile") { model.markDual(media) }
                    }
            }
        } else if let content = model.preview {
            PanoramaViewport(content: content, resetID: resetID)
                .id(ObjectIdentifier(content))
                .accessibilityHint("Drag or use the arrow keys to look around. Scroll or pinch to zoom.")
            if let player = content.player, let duration = media.duration {
                PlaybackControls(player: player, duration: duration)
                    .id(ObjectIdentifier(player))
                    .padding(.horizontal, 16).padding(.vertical, 10)
            }
            Text("Drag to look around · Scroll or pinch to zoom")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).padding(.vertical, 8)
        } else if let error = model.previewError {
            ContentUnavailableView {
                Label("Preview unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Retry", action: model.prepareSelection)
            }
        } else if let progress = model.previewProgress {
            VStack(spacing: 12) {
                Text("Preparing preview")
                ProgressView(value: progress).frame(width: 220)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var queue: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Export Queue").font(.headline)
                Spacer()
                Button("Retry Unfinished", action: model.retryExports).disabled(!model.canRetry)
                Button { model.showQueue = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).accessibilityLabel("Hide export queue")
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(model.jobs) { task in
                        HStack(spacing: 8) {
                            Image(systemName: task.result != nil ? "checkmark.circle" :
                                    task.retryable ? "exclamationmark.circle" : "circle.dotted")
                                .foregroundStyle(task.result != nil ? Color.green : Color.secondary)
                            Text(task.media.name).lineLimit(1)
                            Spacer()
                            Text(task.state).font(.callout).foregroundStyle(.secondary)
                            if let result = task.result {
                                Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([result]) }
                                    .buttonStyle(.link)
                            }
                        }.help(task.state)
                    }
                }.padding(.vertical, 3)
            }.frame(maxHeight: 125)
        }.padding(12)
    }

    private var statusBar: some View {
        HStack(spacing: 10) {
            if let busy = model.busy {
                Text(busy).lineLimit(1).truncationMode(.middle)
                ProgressView(value: model.progress).frame(width: 120)
                Spacer()
                if model.canCancel { Button("Cancel", action: model.cancel) }
            } else {
                Text(model.status ?? "Ready").foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if !model.importFailures.isEmpty { Button("Show Issues") { showImportIssues = true } }
            }
        }
        .font(.callout)
        .padding(.horizontal, 14).frame(minHeight: 34)
    }
}


private struct CameraPicker: View {
    @ObservedObject var model: StudioModel
    @State private var selected: Set<UInt32> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Import from Gear 360").font(.title2.weight(.semibold))
            if model.scanningCamera {
                ProgressView("Scanning the camera…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = model.cameraError {
                ContentUnavailableView("Camera unavailable", systemImage: "cable.connector",
                                       description: Text(error))
            } else if model.cameraFiles.isEmpty {
                ContentUnavailableView("No media on camera", systemImage: "sdcard",
                                       description: Text("Check that the camera’s microSD card is inserted."))
            } else {
                List(model.cameraFiles, selection: $selected) { file in
                    HStack {
                        Text(file.name)
                        Spacer()
                        Text(Int64(clamping: file.size).formatted(.byteCount(style: .file)))
                            .foregroundStyle(.secondary).monospacedDigit()
                    }.tag(file.id)
                }
            }
            HStack {
                Button("Close") { model.showCameraBrowser = false }.keyboardShortcut(.cancelAction)
                Button("Scan Again") {
                    selected = []
                    model.scanCamera()
                }.disabled(model.scanningCamera)
                Spacer()
                if !model.cameraFiles.isEmpty {
                    Button("Select All") { selected = Set(model.cameraFiles.map(\.id)) }
                }
                Button("Import Selected") { model.importCameraFiles(selected) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected.isEmpty || model.scanningCamera)
            }
        }.padding(20).frame(width: 535, height: 435)
    }
}
