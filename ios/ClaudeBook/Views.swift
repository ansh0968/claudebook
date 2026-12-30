import PencilKit
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    /// Claude asked to flip to a page in the notebook that's already open. userInfo: notebookId, pageId.
    static let claudeOpenPage = Notification.Name("claudeOpenPage")
    static let pagesDeleted = Notification.Name("pagesDeleted")
    static let localDrawingChanged = Notification.Name("localDrawingChanged")
}

struct NotebookDestination: Hashable {
    var notebookId: String
    var pageId: String? = nil
    var region: PageRegion? = nil
}

@main
struct ClaudeBookApp: App {
    @StateObject private var live = LiveConnection()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("appearance") private var appearance = Appearance.system.rawValue

    init() { Theme.applyUIKitAppearance() }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(live)
                .tint(Theme.accent)
                .onAppear { live.start(); Appearance.apply(appearance) }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { live.start(); Appearance.apply(appearance) } else { live.stop() }
                }
                // Applied here, not in the menu: menu content isn't kept alive, so its onChange may never run.
                .onChange(of: appearance) { _, v in Appearance.apply(v) }
        }
    }
}

struct RootView: View {
    @State private var configured = Credentials.isConfigured

    var body: some View {
        if configured {
            LibraryView(onSignOut: { configured = false })
        } else {
            SetupView(onDone: { configured = true })
        }
    }
}

/// First launch: where's the server and what's the secret.
struct SetupView: View {
    var onDone: () -> Void
    @State private var url = Credentials.serverURL
    @State private var secret = ""
    @State private var error: String?
    @State private var checking = false
    @State private var floating = false

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 14) {
                    Image("Clawd")
                        .resizable()
                        .frame(width: 112, height: 112)
                        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .shadow(color: Theme.orange.opacity(0.35), radius: 18, y: 8)
                        .offset(y: floating ? -6 : 4)
                        .animation(.easeInOut(duration: 2.2).repeatForever(autoreverses: true), value: floating)
                        .onAppear { floating = true }
                    Text("ClaudeBook")
                        .font(.system(size: 36, weight: .semibold, design: .serif))
                        .foregroundStyle(Theme.ink)
                    Text("Write on paper, and Claude can see it and write back.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("Server").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    TextField("https://book.clarifiq.in", text: $url)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .padding(12)
                        .themedCard(radius: Theme.Radius.field)
                    SecureField("Secret", text: $secret)
                        .padding(12)
                        .themedCard(radius: Theme.Radius.field)
                        .onSubmit { Task { await connect() } }
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(Theme.danger)
                    }
                }
                Button { Task { await connect() } } label: {
                    HStack(spacing: 10) {
                        if checking { ClaudeSpinner(size: 18) }
                        Text(checking ? "Checking…" : "Connect")
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(Theme.orange)
                .disabled(checking || secret.isEmpty)
            }
            .frame(maxWidth: 420)
            .padding(.horizontal, 24)
            .padding(.vertical, 80)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.background.ignoresSafeArea())
    }

    private func connect() async {
        checking = true
        defer { checking = false }
        guard let base = URL(string: url.trimmingCharacters(in: .whitespaces)) else { error = "That URL looks off"; return }
        do {
            _ = try await API(base: base, secret: secret).notebooks()
            Credentials.serverURL = base.absoluteString
            Credentials.secret = secret
            onDone()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct NotebookEditor: View {
    let notebookId: String
    var initialPageId: String? = nil
    var initialRegion: PageRegion? = nil
    @EnvironmentObject private var live: LiveConnection
    @EnvironmentObject private var library: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("invertPDFs") private var invertPDFs = true
    @State private var notebook: Notebook?
    @State private var index = 0
    @State private var controller = NotebookCanvasController()
    @StateObject private var rough = RoughModel()
    @State private var sync = "synced"
    @State private var showClaude = true
    @State private var pencilOnly = true
    @State private var toolPickerVisible = true
    @AppStorage("snapShapes") private var snapShapes = true
    @AppStorage(PencilSettings.doubleTapUndoKey) private var pencilDoubleTapUndo = false
    @State private var showPages = false
    @State private var showPaperPicker = false
    @State private var exportRequest: PDFExportRequest?
    @State private var showPDFImport = false
    @State private var importingPDF = false
    @State private var notebookLoadGeneration = 0
    @State private var pageCreationTask: Task<Void, Never>?
    @State private var testHooksDone = false
    @State private var askingClaude = false
    @State private var askingRough = false
    @State private var currentPageDoubts: [Doubt] = []
    @State private var notice: String?
    @State private var initialJumpDone = false
    @State private var loadError: String?
    @State private var markingDoubt = false
    /// The page number Claude just wrote on, while the little "Claude is writing" toast shows.
    @State private var claudeWriting: Int?
    @State private var claudeToastTask: Task<Void, Never>?

    var body: some View {
        editorWithStateObservers
            .task { await load() }
            .onAppear(perform: handleAppear)
            .task { await pollWhenDisconnected() }
            .onReceive(NotificationCenter.default.publisher(for: .claudeOpenPage)) { note in
                handleClaudeOpenPage(note)
            }
            .onReceive(NotificationCenter.default.publisher(for: .pagesDeleted)) { note in
                handlePagesDeleted(note)
            }
            .onDisappear(perform: handleDisappear)
    }

    private var canvasWithOverlays: some View {
        NotebookCanvas(controller: controller, dark: colorScheme == .dark, invertPDFs: invertPDFs)
            .ignoresSafeArea(edges: .bottom)
            .overlay { emptyOrLoadingOverlay }
            .overlay(alignment: .trailing) { roughDrawerOverlay }
            .overlay(alignment: .top) { topBannerOverlay }
            .overlay(alignment: .topTrailing) { claudeWritingOverlay }
    }

    private var animatedCanvas: some View {
        canvasWithOverlays
            .animation(Theme.Motion.pop, value: askingClaude)
            .animation(Theme.Motion.pop, value: askingRough)
            .animation(Theme.Motion.pop, value: notice)
            .animation(Theme.Motion.pop, value: claudeWriting)
    }

    private var editorChrome: some View {
        animatedCanvas
            .navigationTitle(editorTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button { controller.flush(); showPages = true } label: { Image(systemName: "square.grid.2x2") }
                        .accessibilityLabel("All pages")
                        .accessibilityIdentifier("editor.pages")
                        .disabled(notebook == nil)
                    Button { Task { await addPage(after: index) } } label: { Image(systemName: "doc.badge.plus") }
                        .disabled(notebook == nil)
                        .accessibilityLabel("Add a page")
                        .accessibilityIdentifier("editor.addPage")
                    Button { rough.isOpen.toggle() } label: {
                        Image(systemName: "pencil.and.scribble")
                            .symbolVariant(rough.isOpen ? .fill : .none)
                    }
                    .disabled(notebook?.pages.isEmpty != false || markingDoubt)
                    .accessibilityLabel(rough.isOpen ? "Hide rough work" : "Rough work for this page")
                    .accessibilityIdentifier("editor.rough")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { controller.toggleToolPicker() } label: {
                        Image(systemName: toolPickerVisible ? "pencil.tip.crop.circle.fill" : "pencil.tip.crop.circle")
                    }
                    .disabled(notebook?.pages.isEmpty != false || askingClaude || askingRough)
                    .accessibilityLabel(toolPickerVisible ? "Hide PencilKit tools" : "Show PencilKit tools")
                    .accessibilityIdentifier("editor.pencilTools")
                    if let notebook, notebook.isScratch {
                        keepScratchButton(notebook)
                    }
                    Image(systemName: syncIcon).foregroundStyle(sync == "offline" ? .red : .secondary)
                        .accessibilityLabel(sync == "synced" ? "All changes saved" : "Sync status: \(sync)")
                    askClaudeToolbarButton
                    editorOptionsMenu
                }
            }
            .overlay(alignment: .topTrailing) {
                Color.clear
                    .frame(width: 1, height: 1)
                    .padding(.trailing, 24)
                    .padding(.top, 4)
                    .allowsHitTesting(false)
                    .popover(item: $exportRequest) { req in
                        ExportPDFPopover(request: req)
                    }
            }
            .fileImporter(isPresented: $showPDFImport, allowedContentTypes: [.pdf]) { result in
                if case .success(let url) = result {
                    Task { await importPDFInEditor(url) }
                }
            }
            .sheet(isPresented: $showPaperPicker) { paperPickerSheet }
            .sheet(isPresented: $showPages) { pageGridSheet }
    }

    private var editorWithStateObservers: some View {
        editorChrome
            .onChange(of: showClaude) { _, v in controller.showClaude = v }
            .onChange(of: pencilOnly) { _, v in controller.pencilOnly = v }
            .onChange(of: snapShapes) { _, v in controller.snapShapes = v }
            .onChange(of: pencilDoubleTapUndo) { _, v in controller.pencilDoubleTapUndo = v }
            .onChange(of: askingRough) { _, selecting in handleAskingRoughChanged(selecting) }
            .onChange(of: scenePhase) { _, phase in
                controller.setViewReportingEnabled(phase == .active)
                if phase != .active { controller.flush(); rough.flush() }
            }
    }

    private var editorTitle: String {
        guard let notebook else { return "" }
        return notebook.pages.isEmpty ? notebook.title : "\(notebook.title) · \(index + 1)/\(notebook.pages.count)"
    }

    @ViewBuilder
    private var emptyOrLoadingOverlay: some View {
        if let notebook, notebook.pages.isEmpty {
            CrabEmptyState(title: "No pages", message: "Add a page to start writing in this notebook.") {
                Button("Add a page") { Task { await addPage(after: -1) } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("editor.emptyAdd")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
        } else if notebook == nil {
            if let loadError {
                ContentUnavailableView {
                    Label("Couldn’t open notebook", systemImage: "wifi.exclamationmark")
                } description: { Text(loadError) } actions: {
                    Button("Try again") { Task { await load() } }.buttonStyle(.borderedProminent)
                }
            } else {
                HStack(spacing: 12) {
                    ClaudeSpinner(size: 22)
                    Text("Opening notebook…").font(.subheadline.weight(.medium)).foregroundStyle(Theme.ink)
                }
                .padding(.horizontal, 20).padding(.vertical, 16)
                .themedCard(radius: 16)
            }
        }
    }

    @ViewBuilder
    private var roughDrawerOverlay: some View {
        // Rough work for the page in the middle of the screen, docked at the right edge.
        if let notebook, !notebook.pages.isEmpty {
            RoughDrawer(
                model: rough,
                controller: controller,
                pageNumber: index + 1,
                doubts: currentPageDoubts,
                isSelecting: $askingRough,
                markingDoubt: markingDoubt,
                onSelectRegion: { sheetNumber, region in
                    submitRoughDoubt(sheetNumber: sheetNumber, region: region)
                },
                onSelectionError: {
                    notice = "Drag a larger rectangle inside this rough sheet, or tap Full sheet."
                }
            )
        }
    }

    @ViewBuilder
    private var topBannerOverlay: some View {
        if askingClaude || askingRough || notice != nil {
            let mood: ClawdView.Mood = (askingClaude || askingRough) ? .thinking : .idle
            HStack(spacing: 12) {
                ClawdView(mood: mood, size: 30)
                Text(bannerMessage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.ink)
                Spacer(minLength: 6)
                Button("Dismiss") {
                    askingClaude = false
                    askingRough = false
                    notice = nil
                    controller.cancelDoubtSelection()
                }
                .font(.subheadline.weight(.semibold))
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .themedCard(radius: 16)
            .padding(.horizontal, 22).padding(.top, 10)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var claudeWritingOverlay: some View {
        if let page = claudeWriting, !askingClaude, !askingRough, notice == nil {
            HStack(spacing: 10) {
                ClawdView(mood: .walking, size: 30)
                Text("Claude is writing on page \(page)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.ink)
            }
            .padding(.leading, 12).padding(.trailing, 16).padding(.vertical, 9)
            .background(Theme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.orange.opacity(0.35), lineWidth: 1))
            .shadow(color: Theme.orange.opacity(0.18), radius: 12, y: 4)
            .padding(.trailing, 22).padding(.top, 10)
            .transition(.scale(scale: 0.6, anchor: .topTrailing).combined(with: .opacity))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("editor.claudeWriting")
        }
    }

    private func keepScratchButton(_ notebook: Notebook) -> some View {
        // Scratch pads delete themselves after a week; one tap files this one as a real notebook.
        Button { controller.flush(); library.ask(.keep(notebook)) } label: {
            // Toolbars drop a Label's title; spell it out so "Keep" can't be missed.
            HStack(spacing: 5) {
                Image(systemName: "tray.and.arrow.down")
                Text("Keep")
            }
            .font(.subheadline.weight(.semibold))
        }
        .buttonStyle(.bordered)
        .tint(Theme.accent)
        .accessibilityLabel("Keep this scratch pad, \(ExpiryBadge.text(notebook.expiryDate)) before it deletes itself")
        .accessibilityIdentifier("editor.keep")
    }

    private var askClaudeToolbarButton: some View {
        let buttonTint: Color = askingClaude ? Theme.secondaryInk : Theme.orange
        return Button {
            askingClaude.toggle()
            notice = nil
            if askingClaude {
                askingRough = false
                controller.beginDoubtSelection()
            } else {
                controller.cancelDoubtSelection()
            }
        } label: {
            // Toolbars drop a Label's title; spell it out so the main Claude action reads as one.
            HStack(spacing: 6) {
                Image(systemName: askingClaude ? "xmark" : "sparkle")
                Text(askingClaude ? "Cancel" : "Ask Claude")
            }
            .font(.subheadline.weight(.semibold))
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .tint(buttonTint)
        .disabled(notebook?.pages.isEmpty != false || markingDoubt)
        .accessibilityLabel(askingClaude ? "Cancel question selection" : "Ask Claude about part of this page")
        .accessibilityIdentifier("editor.askClaude")
    }

    private var editorOptionsMenu: some View {
        Menu {
            if let notebook {
                Section("Notebook") {
                    pdfMenuItems(notebook)
                    Button { controller.flush(); library.ask(.renameNotebook(notebook)) } label: { Label("Rename notebook", systemImage: "pencil") }
                        .accessibilityIdentifier("editor.renameNotebook")
                    Button(role: .destructive) { library.ask(.deleteNotebook(notebook)) } label: { Label("Delete notebook", systemImage: "trash") }
                        .accessibilityIdentifier("editor.deleteNotebook")
                }
            }
            Section {
                Toggle(isOn: $pencilOnly) { Label("Draw with Apple Pencil only", systemImage: "applepencil") }
                    .accessibilityIdentifier("editor.pencilOnly")
                GestureToggles(barrelUndo: $pencilDoubleTapUndo, idPrefix: "editor")
                Toggle(isOn: $snapShapes) { Label("Hold to snap shapes", systemImage: "circle.square") }
                    .accessibilityIdentifier("editor.snapShapes")
            }
            Section("Claude's ink") {
                Toggle(isOn: $showClaude) { Label("Show Claude's ink", systemImage: "eye") }
                Button { undoClaude(count: 1) } label: { Label("Undo Claude's last mark", systemImage: "arrow.uturn.backward") }
                Button(role: .destructive) { undoClaude(count: nil) } label: { Label("Clear Claude's ink on this page", systemImage: "trash") }
            }
            Button("Page type") { controller.flush(); showPaperPicker = true }.disabled(controller.currentPage == nil).accessibilityIdentifier("editor.pageType")
            AppearanceMenu.Options()
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("Notebook options")
    }

    @ViewBuilder
    private func pdfMenuItems(_ notebook: Notebook) -> some View {
        Button {
            controller.flush()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(180))
                showPDFImport = true
            }
        } label: { Label("Import PDF pages…", systemImage: "arrow.down.doc") }
        .disabled(importingPDF)
        .accessibilityIdentifier("editor.importPDF")
        Button {
            let drawings = controller.currentDrawings()
            let current = notebookWithCurrentPages(notebook)
            controller.flush()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(180))
                exportRequest = PDFExportRequest(title: current.title, pages: current.pages, drawingOverrides: drawings)
            }
        } label: { Label("Export PDF…", systemImage: "square.and.arrow.up") }
        .disabled(controller.pages.isEmpty)
        .accessibilityIdentifier("editor.exportPDF")
        if let page = controller.currentPage {
            Button {
                let drawings = controller.currentDrawings()
                controller.flush()
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(180))
                    exportRequest = PDFExportRequest(title: notebook.title, pages: [page], drawingOverrides: drawings)
                }
            } label: { Label("Export current page…", systemImage: "doc.text") }
            .accessibilityIdentifier("editor.exportCurrentPage")
        }
    }

    @ViewBuilder
    private var paperPickerSheet: some View {
        if let notebook, let page = controller.currentPage {
            PaperPicker(notebook: notebook, page: page) { await load() }
        }
    }

    @ViewBuilder
    private var pageGridSheet: some View {
        if let notebook {
            // Layer events update the controller directly; thumbnails should show those changes too.
            PageGrid(notebook: notebookWithCurrentPages(notebook), currentPageId: controller.currentPage?.id,
                     drawingOverrides: { controller.currentDrawings() },
                     beforeMutation: { discarding in
                         if discarding { await controller.pauseUploads() }
                         else { try await controller.flushAndWait() }
                     }, onChanged: { updated in
                         applyNotebook(updated)
                         controller.flush()
                         Task { await library.load() }
                     }, onFailure: { controller.flush() }) { pageId in
                showPages = false
                if let i = controller.pages.firstIndex(where: { $0.id == pageId }) { controller.scrollTo(page: i, animated: false) }
            }
        }
    }

    private func handleAskingRoughChanged(_ selecting: Bool) {
        controller.externalSelectionActive = selecting
        if selecting {
            notice = nil
            if askingClaude {
                askingClaude = false
                controller.cancelDoubtSelection()
            }
        }
    }

    private func handleAppear() {
        library.activeCanvas = controller
        library.prepareNotebookDeletion = { id in if id == notebookId { await controller.pauseUploads() } }
        library.resumeNotebookUploads = { id in if id == notebookId { controller.flush() } }
        controller.snapShapes = snapShapes
        controller.pencilDoubleTapUndo = pencilDoubleTapUndo
        controller.onToolPickerVisibilityChange = { visible in toolPickerVisible = visible }
        toolPickerVisible = controller.toolPicker.isVisible
        controller.setViewReportingEnabled(scenePhase == .active)
        // Only re-render the editor when the state really changes; one pause in writing used to
        // report it four or five times, each re-evaluating the whole editor mid-sentence.
        controller.onSyncState = { s in if sync != s { sync = s } }
        controller.onPageChange = { i in
            index = i
            askingRough = false
            rough.show(pageId: controller.currentPage?.id)
            currentPageDoubts = controller.currentPage?.doubts ?? []
        }
        controller.onDoubtsChange = { pageId, doubts in
            if pageId == controller.currentPage?.id {
                currentPageDoubts = doubts
            }
        }
        controller.onPullToAdd = { Task { await addPage(after: controller.pages.count - 1) } }
        controller.onDoubtRegion = { pageId, region in
            askingClaude = false
            notice = "Saving question…"
            markingDoubt = true
            Task {
                defer { markingDoubt = false }
                do {
                    guard let api = API.current else { return }
                    let doubt = try await api.markDoubt(pageId: pageId, region: region)
                    controller.addDoubt(doubt)
                    let message = "Question marked. In Claude, say “check my doubts.”"
                    notice = message
                    UIAccessibility.post(notification: .announcement, argument: message)
                } catch {
                    notice = "Couldn’t mark this question: \(error.localizedDescription)"
                }
            }
        }
        controller.onSelectionError = { notice = "Drag a larger rectangle, starting inside one page." }
        controller.onHintError = { message in notice = "Couldn’t reveal hint: \(message)" }
        live.onEvent = { e in
            // (Re)connected: catch up on anything Claude did while we weren't listening.
            if e.type == "hello" {
                controller.reportView(immediate: true)
                Task { await load() }
                return
            }
            if let pageId = e.pageId, controller.knowsPage(pageId) {
                if e.type == "claudeLayer" {
                    controller.reloadClaudeLayer(pageId: pageId)
                    // Skip the toast for changes made from this iPad (opening a hint, undoing a mark).
                    if Date().timeIntervalSince(controller.lastLocalLayerChange) > 3,
                       let i = controller.pages.firstIndex(where: { $0.id == pageId }) { showClaudeWriting(page: i + 1) }
                }
                if e.type == "doubts" { controller.reloadDoubts(pageId: pageId) }
            }
            guard e.notebookId == notebookId else { return }
            if e.type == "notebook" { Task { await load() } }
        }
    }

    private func pollWhenDisconnected() async {
        // Fallback for when the live connection is down: check for Claude's changes every few seconds.
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { break }
            if !live.connected { await load() }
        }
    }

    private func handleClaudeOpenPage(_ note: Notification) {
        guard note.userInfo?["notebookId"] as? String == notebookId,
              let pageId = note.userInfo?["pageId"] as? String,
              let generation = note.userInfo?["generation"] as? Int else { return }
        Task {
            // A page Claude just added may not be loaded yet.
            if !controller.knowsPage(pageId) { await load() }
            guard library.pageCommandGeneration == generation, library.activeCanvas === controller else { return }
            controller.performPageCommand { [weak controller, weak library] in
                guard let controller, let library, library.activeCanvas === controller,
                      library.pageCommandGeneration == generation,
                      let i = controller.pages.firstIndex(where: { $0.id == pageId }) else { return }
                controller.scrollTo(page: i, animated: true)
            }
        }
    }

    private func handlePagesDeleted(_ note: Notification) {
        guard let ids = note.userInfo?["pageIds"] as? [String] else { return }
        controller.discardPages(ids)
        RoughStore.remove(ids)
    }

    private func handleDisappear() {
        if library.activeCanvas === controller { library.activeCanvas = nil }
        controller.cancelDeferredPageCommand()
        pageCreationTask?.cancel()
        controller.setViewReportingEnabled(false)
        controller.onToolPickerVisibilityChange = nil
        controller.flush(); controller.cancelDoubtSelection()
        askingRough = false
        controller.externalSelectionActive = false
        rough.isOpen = false; rough.flush()
        library.prepareNotebookDeletion = nil
        library.resumeNotebookUploads = nil
    }

    private var bannerMessage: String {
        if let notice { return notice }
        if askingRough { return "Drag around part of Rough sheet \(rough.selected + 1), or tap Full sheet" }
        if askingClaude { return "Drag around a question on one page" }
        return ""
    }

    private func submitRoughDoubt(sheetNumber: Int, region: PageRegion) {
        guard let pageId = controller.currentPage?.id else { return }
        askingRough = false
        rough.flush()
        let drawing = rough.drawing(forSheet: sheetNumber)
        let isFull = region.x <= 0 && region.y <= 0
            && region.w >= Double(RoughGeometry.width) && region.h >= Double(RoughGeometry.height)
        let clip: CGRect? = isFull ? nil : CGRect(x: region.x, y: region.y, width: region.w, height: region.h)
        notice = "Saving question…"
        markingDoubt = true
        Task {
            defer { markingDoubt = false }
            do {
                guard let api = API.current else { return }
                let png = PageSnapshot.roughPng(drawing: drawing, clip: clip)
                let textBoxes = await PageSnapshot.recognizeText(drawing: drawing, size: RoughGeometry.size, clip: clip)
                let upload = API.RoughSnapshotUpload(png: png, sheetNumber: sheetNumber, region: region, textBoxes: textBoxes)
                let doubt = try await api.markDoubt(pageId: pageId, region: region, rough: upload)
                controller.addDoubt(doubt)
                let message = "Question marked from Rough sheet \(sheetNumber). In Claude, say “check my doubts.”"
                notice = message
                UIAccessibility.post(notification: .announcement, argument: message)
            } catch {
                notice = "Couldn’t mark this question: \(error.localizedDescription)"
            }
        }
    }

    private var syncIcon: String {
        switch sync {
        case "syncing": return "arrow.triangle.2.circlepath"
        case "offline": return "exclamationmark.icloud"
        case "unsynced": return "icloud"
        default: return "checkmark.icloud"
        }
    }

    private func notebookWithCurrentPages(_ notebook: Notebook) -> Notebook {
        var snapshot = notebook
        snapshot.pages = controller.pages
        return snapshot
    }

    private func load() async {
        notebookLoadGeneration += 1
        let generation = notebookLoadGeneration
        if notebook == nil, let local = PendingPageCreations.localNotebook(notebookId) {
            applyNotebook(local)
            sync = "unsynced"
        }
        let nb: Notebook
        do {
            guard let api = API.current else { return }
            nb = try await api.notebook(notebookId)
            guard !Task.isCancelled, generation == notebookLoadGeneration else { return }
            loadError = nil
        } catch {
            guard !Task.isCancelled, generation == notebookLoadGeneration else { return }
            if let apiError = error as? APIError, apiError.status == 404 {
                if let local = PendingPageCreations.localNotebook(notebookId) {
                    applyNotebook(local)
                    notice = "This notebook is unavailable on the server. Your pending pages are saved on this iPad."
                } else {
                    notebook = nil
                    dismiss()
                }
                Task { await library.load() }
            } else if notebook == nil {
                loadError = error.localizedDescription
            }
            syncPendingPageCreations()
            return
        }
        let opening = controller.notebookId != notebookId
        applyNotebook(nb)
        if !initialJumpDone, let initialPageId, let target = notebook?.pages.firstIndex(where: { $0.id == initialPageId }) {
            initialJumpDone = true
            if let initialRegion {
                controller.scrollToRegion(pageIndex: target, region: initialRegion)
            } else {
                controller.scrollTo(page: target, animated: false)
            }
        }
        if opening { controller.reportView(immediate: true) }
        controller.resumePendingUploads()
        syncPendingPageCreations()
        runTestHooks()
    }

    private func applyNotebook(_ incoming: Notebook) {
        let updated = PendingPageCreations.merging(into: incoming)
        let opening = controller.notebookId != updated.id
        let oldIndex = index
        notebook = updated
        controller.setNotebook(updated)
        index = controller.currentIndex
        rough.show(pageId: controller.currentPage?.id)
        currentPageDoubts = controller.currentPage?.doubts ?? []
        // Once open, the controller keeps whatever is on screen in place when pages come or go.
        // Snapping to the top of the current page here is what made the view jump after adding a page.
        if opening, !updated.pages.isEmpty {
            controller.scrollTo(page: min(oldIndex, updated.pages.count - 1), animated: false)
        }
    }

    /// Hooks for the CI smoke test, which can't touch the screen.
    private func runTestHooks() {
        guard !testHooksDone else { return }
        testHooksDone = true
        let env = ProcessInfo.processInfo.environment
        if env["CLAUDEBOOK_TEST_STROKE"] == "1" { controller.addTestStroke() }
        if env["CLAUDEBOOK_TEST_HINT"] == "1" {
            // Open the first hint's pad so CI can screenshot it.
            Task {
                try? await Task.sleep(for: .seconds(2))
                controller.openFirstHintPad()
            }
        }
        if env["CLAUDEBOOK_TEST_SELECT_PAGES"] == "1" {
            Task {
                try? await Task.sleep(for: .seconds(1))
                showPages = true
            }
        }
        if env["CLAUDEBOOK_TEST_CLAUDE_TOAST"] == "1" {
            // Keep it up for the screenshot instead of hiding after a few seconds.
            showClaudeWriting(page: index + 1)
            claudeToastTask?.cancel()
        }
        // UI tests draw with a simulated finger, which PencilKit ignores in pencil-only mode.
        if env["CLAUDEBOOK_TEST_FINGER_INK"] == "1" { pencilOnly = false }
        if env["CLAUDEBOOK_TEST_TOUCH_TARGET"] == "1" { controller.addTouchTarget() }
        if env["CLAUDEBOOK_TEST_SHAPES"] == "1" {
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                controller.addTestShapes()
            }
        }
        if let y = env["CLAUDEBOOK_TEST_SCROLL"].flatMap({ Double($0) }) {
            // Scroll to a notebook y (page units), e.g. between pages 1 and 2.
            Task {
                try? await Task.sleep(for: .seconds(2))
                controller.scroll(toY: y, animated: false)
            }
        }
    }

    /// Insert and persist the local page before the server request so writing can start immediately.
    private func addPage(after i: Int) async {
        guard let nb = notebook else { return }
        let after = nb.pages.isEmpty ? -1 : min(max(-1, i), nb.pages.count - 1)
        let page = Page.blank(background: nb.pages.isEmpty ? .lined : nb.pages[max(0, after)].background,
                              paper: nb.pages.isEmpty ? nil : nb.pages[max(0, after)].paper)
        let anchor = nb.pages.indices.contains(after) ? nb.pages[after].id : nil
        do {
            try PendingPageCreations.add(.init(page: page, afterPageId: anchor, afterIndex: after), to: nb)
            sync = "unsynced"
            applyNotebook(nb)
            controller.reveal(pageId: page.id)
            syncPendingPageCreations()
        } catch {
            notice = "Couldn’t save a new page on this iPad: \(error.localizedDescription)"
        }
        controller.endPullToAdd()
    }

    private func syncPendingPageCreations() {
        guard pageCreationTask == nil, !PendingPageCreations.pending(notebookId).isEmpty else { return }
        pageCreationTask = Task {
            defer { pageCreationTask = nil }
            await replayPendingPageCreations()
        }
    }

    private func replayPendingPageCreations() async {
        var blocked = Set<String>()
        var delay: Double = 2
        while !Task.isCancelled {
            let queued = PendingPageCreations.pending(notebookId).filter { !blocked.contains($0.page.id) }
            guard !queued.isEmpty, let api = API.current else { return }
            var confirmed = false
            var retry = false
            do {
                // A previous request may have succeeded even though its response was lost.
                // Check all notebooks so a moved page is not recreated at its old location.
                let list = try await api.notebooks()
                guard !Task.isCancelled else { return }
                let livePageIds = Set(list.notebooks.flatMap { $0.pages.map(\.id) })
                LocalDrawings.reconcileLegacyDeletions(livePageIds: livePageIds)
                library.confirmDeletedPages(list.deletedPageIds ?? [])
                let deletedPageIds = Set(list.deletedPageIds ?? [])
                var serverPages = list.notebooks.first(where: { $0.id == notebookId })?.pages
                for creation in queued where livePageIds.contains(creation.page.id) && !deletedPageIds.contains(creation.page.id) {
                    let pageId = creation.page.id
                    try confirmPageCreation(pageId, inThisNotebook: serverPages?.contains(where: { $0.id == pageId }) == true)
                    confirmed = true
                }
                for creation in queued where !livePageIds.contains(creation.page.id) || deletedPageIds.contains(creation.page.id) {
                    guard !Task.isCancelled else { return }
                    let page = creation.page
                    guard PendingPageCreations.contains(page.id) else { continue }
                    guard let existing = serverPages, !deletedPageIds.contains(page.id) else {
                        blocked.insert(page.id)
                        notice = "A pending page is unavailable on the server. Its handwriting is saved on this iPad."
                        continue
                    }
                    let index = creation.insertionIndex(in: existing)
                    do {
                        try await api.addPage(page, notebookId: notebookId, afterIndex: index - 1)
                        // Persist an explicit acknowledgment before observing cancellation
                        // or awaiting another refresh.
                        try confirmPageCreation(page.id, inThisNotebook: true)
                        confirmed = true
                        serverPages?.insert(page, at: index)
                    } catch let error as APIError where [400, 401, 403, 404, 410, 422].contains(error.status)
                        && !error.body.contains("already exists") {
                        blocked.insert(page.id)
                        notice = "A pending page couldn’t sync. Its handwriting is saved on this iPad."
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                retry = true
                sync = "offline"
            }
            guard !Task.isCancelled else { return }
            if confirmed {
                controller.resumePendingUploads()
                await load()
            }
            if retry {
                try? await Task.sleep(for: .seconds(delay))
                delay = min(30, delay * 2)
            } else {
                delay = 2
            }
        }
    }

    private func confirmPageCreation(_ pageId: String, inThisNotebook: Bool) throws {
        try PendingPageCreations.confirm(pageId, in: notebookId)
        notebookLoadGeneration += 1
        if !Task.isCancelled, inThisNotebook, controller.currentPage?.id == pageId {
            controller.reportView(immediate: true)
        }
    }

    private func showClaudeWriting(page: Int) {
        claudeWriting = page
        claudeToastTask?.cancel()
        claudeToastTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            claudeWriting = nil
        }
    }

    private func undoClaude(count: Int?) {
        guard let id = controller.currentPage?.id else { return }
        controller.lastLocalLayerChange = Date()
        Task {
            try? await API.current?.undoClaude(pageId: id, count: count)
            controller.reloadClaudeLayer(pageId: id)
        }
    }

    private func importPDFInEditor(_ url: URL) async {
        guard let current = notebook, !importingPDF else { return }
        importingPDF = true
        notice = "Importing PDF…"
        defer { importingPDF = false }
        controller.flush()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard let api = API.current else {
                notice = nil
                return
            }
            let livePages = controller.pages
            let clampedCount = livePages.isEmpty ? 0 : min(max(0, index + 1), livePages.count)
            let afterPage = livePages.prefix(clampedCount).filter { !PendingPageCreations.contains($0.id) }.count
            let previousIds = Set(livePages.map(\.id))
            let updated = try await api.importPDF(
                data,
                title: url.deletingPathExtension().lastPathComponent,
                notebookId: current.id,
                afterPage: afterPage
            )
            // A server without positional import ignores notebookId and makes a separate notebook.
            // Never load that into this editor: it would swap the open notebook out from under the canvas.
            guard updated.id == current.id else {
                notice = "Imported as a separate notebook (the server needs updating to insert pages here)"
                await library.load()
                return
            }
            let imported = updated.pages.filter { !previousIds.contains($0.id) }
            if let file = imported.first?.pdf?.file {
                PDFCache.store(data, file: file)
            }
            notice = nil
            applyNotebook(updated)
            if let firstId = imported.first?.id,
               let target = controller.pages.firstIndex(where: { $0.id == firstId }) {
                controller.scrollTo(page: target, animated: true)
            }
            await library.load()
        } catch {
            notice = "Couldn’t import PDF: \(error.localizedDescription)"
        }
    }
}

enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "Match iPad"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var icon: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    /// Set on the windows directly: SwiftUI's preferredColorScheme doesn't reliably go back to "system".
    @MainActor
    static func apply(_ raw: String) {
        let style: UIUserInterfaceStyle
        switch Appearance(rawValue: raw) ?? .system {
        case .system: style = .unspecified
        case .light: style = .light
        case .dark: style = .dark
        }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { window.overrideUserInterfaceStyle = style }
        }
    }
}

struct AppearanceMenu: View {
    @AppStorage(PencilSettings.doubleTapUndoKey) private var pencilDoubleTapUndo = false

    var body: some View {
        Menu {
            Options()
            Section("Gestures") {
                GestureToggles(barrelUndo: $pencilDoubleTapUndo, idPrefix: "library")
            }
        } label: { Image(systemName: "circle.lefthalf.filled") }
            .accessibilityLabel("Appearance")
    }

    /// The appearance choices, for use inside any menu.
    struct Options: View {
        @AppStorage("appearance") private var appearance = Appearance.system.rawValue
        @AppStorage("invertPDFs") private var invertPDFs = true

        var body: some View {
            Section("Appearance") {
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases) { a in
                        Label(a.label, systemImage: a.icon).tag(a.rawValue)
                    }
                }
                .pickerStyle(.inline)
                Toggle(isOn: $invertPDFs) { Label("Dark PDFs in dark mode", systemImage: "doc.text") }
            }
        }
    }
}

struct PageThumbnail: View {
    let page: Page
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("invertPDFs") private var invertPDFs = true
    @State private var image: UIImage?

    /// Rendered covers, so going back to the library or reopening the page grid doesn't redraw every page.
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 300
        return cache
    }()
    /// Bumped when this iPad saves new ink for a page, which the server's snapshotVersion doesn't know yet.
    @MainActor private static var localRevision: [String: Int] = [:]

    private var dark: Bool { colorScheme == .dark }
    private var key: String {
        "\(page.id)-\(page.snapshotVersion)-\(page.background.rawValue)-\(page.paper?.rawValue ?? "legacy")-\(dark)-\(invertPDFs)-\(page.claudeLayer.hashValue)-\(Self.localRevision[page.id, default: 0])"
    }

    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable() } else { Color(uiColor: dark ? PaperView.darkPaper : PaperView.lightPaper) }
        }
        .aspectRatio(PageGeometry.width / PageGeometry.height, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
        .task(id: key) { image = await render(key: key) }
        .onReceive(NotificationCenter.default.publisher(for: .localDrawingChanged)) { note in
            guard note.userInfo?["pageId"] as? String == page.id else { return }
            Self.localRevision[page.id, default: 0] += 1
            let key = key
            Task { image = await render(key: key) }
        }
    }

    private func render(key: String) async -> UIImage {
        if let cached = Self.cache.object(forKey: key as NSString) { return cached }
        for file in Set(page.claudeLayer.filter { $0.type == "image" }.compactMap(\.file)) {
            _ = await ImageCache.load(file)
        }
        var pdf: CGPDFPage?
        if let ref = page.pdf { pdf = await PDFCache.page(ref) }
        let page = page, dark = dark, invertPDFs = invertPDFs
        // Reading the ink file and drawing it are the slow parts; keep them off the main thread
        // so the library scrolls and responds while covers fill in.
        let image = await Task.detached(priority: .userInitiated) {
            PageSnapshot.thumbnail(page: page, pdf: pdf, dark: dark, invertPDFs: invertPDFs)
        }.value
        Self.cache.setObject(image, forKey: key as NSString)
        return image
    }
}

/// Undo and erase gestures, each switchable on its own. Shown in the notebook's ⋯ menu and the Library's appearance menu.
struct GestureToggles: View {
    @Binding var barrelUndo: Bool
    let idPrefix: String
    @AppStorage(PencilSettings.twoFingerUndoKey) private var twoFingerUndo = true
    @AppStorage(PencilSettings.threeFingerRedoKey) private var threeFingerRedo = true
    @AppStorage(TouchUndoGestures.lastReportKey) private var lastTouch = ""
    @AppStorage(PencilSettings.scribbleEraseKey) private var scribbleErase = false

    var body: some View {
        Toggle(isOn: $twoFingerUndo) { Label("Two-finger tap to undo, hold to keep undoing", systemImage: "hand.tap") }
            .accessibilityIdentifier("\(idPrefix).twoFingerUndo")
        Toggle(isOn: $threeFingerRedo) { Label("Three-finger tap to redo, hold to keep redoing", systemImage: "hand.raised") }
            .accessibilityIdentifier("\(idPrefix).threeFingerRedo")
        if !lastTouch.isEmpty { Text("Last touch: \(lastTouch)") }
        Toggle(isOn: $barrelUndo) { Label("Double-tap Pencil barrel to undo", systemImage: "applepencil") }
            .accessibilityIdentifier("\(idPrefix).pencilDoubleTapUndo")
        Toggle(isOn: $scribbleErase) { Label("Scribble to erase", systemImage: "scribble") }
            .accessibilityIdentifier("\(idPrefix).scribbleErase")
    }
}
