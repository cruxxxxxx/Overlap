import SwiftUI
import AppKit
import Quartz

struct ResultsGridView: View {
    @EnvironmentObject var store: TagStore
    @EnvironmentObject var remote: RemoteBrowseModel
    @EnvironmentObject var explore: ExploreModel
    @State private var thumbSize: CGFloat = 150
    @State private var showNewTag = false
    @State private var newTagName = ""
    @State private var pendingURLs: [URL] = []
    @State private var keyMonitor: Any?
    @State private var tagInput = ""
    @State private var keepSuggestionsOnSelectionChange = false
    @State private var showSuggestionSources = false
    @State private var carouselIndex = 0
    @FocusState private var tagFieldFocused: Bool

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: thumbSize + 12), spacing: 10)]
    }

    var body: some View {
        VStack(spacing: 0) {
            // Warm-up strip: plain row, no transition/safeAreaInset — inserting
            // animated content into the NavigationSplitView's safe area crashed
            // AppKit's constraint pass (NSHostingView display-cycle exception).
            if store.warmingUp || store.searchIndexing || store.vaultWarmingUp || store.exportProgress != nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(store.exportProgress ?? store.warmupProgress ?? store.searchProgress ?? store.vaultIndexProgress
                         ?? (store.warmingUp ? "Preparing suggestions…" : "Indexing images for search…"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 12).padding(.vertical, 4)
                Divider()
            }
            if store.mode == .queue {
                queueBar
            } else if store.mode == .remote {
                RemoteBar(thumbSize: $thumbSize)
            } else if store.mode == .explore {
                ExploreBar(thumbSize: $thumbSize)
            } else if store.mode == .schema {
                SchemaBar(thumbSize: $thumbSize)
            } else {
                QueryBar(thumbSize: $thumbSize)
            }
            Divider()
            if store.results.isEmpty {
                emptyState
            } else if store.showPreview && store.carouselLayout {
                carousel
            } else if store.showPreview {
                HSplitView {
                    currentGrid.frame(minWidth: 220)
                    PreviewPane(item: primarySelected).frame(minWidth: 260)
                }
            } else {
                currentGrid
            }
            tagFooter
            quickTagBar
        }
        .sheet(isPresented: $showNewTag) { newTagSheet }
        .onAppear { installKeyMonitor() }
        .onDisappear {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
        .onChange(of: store.tagFocusRequest) { _ in
            if !store.selection.isEmpty { tagFieldFocused = true }
        }
    }

    // MARK: Quick-tag bar

    private var trimmedInput: String { tagInput.trimmingCharacters(in: .whitespaces) }

    private var suggestions: [String] {
        let q = trimmedInput.lowercased()
        guard !q.isEmpty else { return [] }
        let matched = store.tagCounts.keys
            .filter { $0.lowercased().contains(q) }
            .sorted { (store.tagCounts[$0] ?? 0) > (store.tagCounts[$1] ?? 0) }
        return Array(matched.prefix(8))
    }

    private var canCreate: Bool {
        !trimmedInput.isEmpty && !store.tagCounts.keys.contains(trimmedInput)
    }

    private var quickTagBar: some View {
        VStack(spacing: 0) {
            // Always shown in queue mode so the Group control is reachable
            // before any selection; elsewhere only when there's chip content.
            if store.mode == .queue || store.suggesting || !store.suggestions.isEmpty {
                Divider()
                suggestedRow
            }
            if tagFieldFocused && (!suggestions.isEmpty || canCreate) {
                Divider()
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(suggestions, id: \.self) { tag in
                        suggestionRow(label: tag, count: store.tagCounts[tag], system: "tag") {
                            applyTag(tag)
                        }
                    }
                    if canCreate {
                        suggestionRow(label: "Create “\(trimmedInput)”", count: nil,
                                      system: "plus.circle") {
                            applyTag(trimmedInput)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            Divider()
            HStack(spacing: 8) {
                Image(systemName: "tag").foregroundStyle(.secondary)
                Image(systemName: "sparkles")
                    .foregroundStyle(store.autoSuggestEnabled ? Color.accentColor : Color.secondary)
                    .contentShape(Rectangle())
                    .onTapGesture { toggleAutoSuggest() }
                    .help("Auto-suggest tags — tap to toggle")
                TextField(tagFieldPlaceholder, text: $tagInput)
                    .textFieldStyle(.plain)
                    .focused($tagFieldFocused)
                    .onSubmit { submitTag() }
                    .onExitCommand { tagInput = ""; tagFieldFocused = false }
                if !store.selection.isEmpty {
                    Text("\(store.selection.count) selected")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
        }
        .tutorialAnchor(.tagBar)
        .onChange(of: store.selection) { _ in
            if keepSuggestionsOnSelectionChange { return }
            store.autoSuggestSelection()
        }
    }

    /// The plugin-suggested tag chips (shown after the user hits Suggest).
    private var suggestedRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button { showSuggestionSources.toggle() } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "sparkles").font(.caption2)
                        Text("Suggested").font(.caption)
                        Image(systemName: "chevron.down").font(.system(size: 7))
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Suggestion sources — click to enable/disable plugins")
                .popover(isPresented: $showSuggestionSources, arrowEdge: .top) {
                    suggestionSourcesPopover
                }
                if store.mode == .queue {
                    groupMenu
                    if store.queueSuggesting {
                        ProgressView().controlSize(.small)
                        if let p = store.queueSuggestProgress {
                            Text(p).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                if store.suggesting {
                    ProgressView().controlSize(.small)
                    if let progress = store.suggestProgress, !progress.isEmpty {
                        Text(progress).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                ForEach(store.suggestions) { s in
                    Button { chipTapped(s) } label: {
                        HStack(spacing: 4) {
                            if s.isGroup {
                                Image(systemName: "person.crop.circle.badge.questionmark").font(.caption2)
                            }
                            Text(s.tag).font(.caption)
                            if s.paths.count != store.selection.count {
                                Text("\(s.paths.count)")
                                    .font(.caption2).fontWeight(.medium)
                                    .padding(.horizontal, 4)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.25)))
                            }
                            if s.isGroup {
                                Text("name…").font(.caption2).foregroundStyle(.secondary)
                            } else {
                                Text("\(Int(s.confidence * 100))%")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Color.accentColor.opacity(s.isGroup ? 0.08 : 0.15)))
                        .overlay(Capsule().stroke(Color.accentColor.opacity(s.isGroup ? 0.3 : 0.4),
                                                  style: StrokeStyle(lineWidth: 1, dash: s.isGroup ? [3] : [])))
                    }
                    .buttonStyle(.plain)
                    .help(s.isGroup
                          ? "\(s.source) · \(s.paths.count) photos of one unnamed person · click to select them and name"
                          : "\(s.source) · applies to \(s.paths.count) of \(store.selection.count) selected · ⌥-click selects those files")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
        }
        // Constant height: the spinner/progress text and chips appear the moment
        // a click kicks off auto-suggest. Letting this row grow/shrink resized
        // the grid's viewport, drifting the lazy scroll on every selection.
        .frame(height: 34)
    }

    /// Tap ✨: master on/off. On → suggestions repopulate for the current
    /// selection; off → row collapses and no plugin runs until re-enabled.
    private func toggleAutoSuggest() {
        store.autoSuggestEnabled.toggle()
        store.autoSuggestSelection()
    }

    /// The ✨ hold-popover: toggle individual suggestion sources (plugins).
    /// Suggestions themselves populate automatically on selection change.
    /// Queue-mode "Group by" control: pick ONE plugin whose suggestions section
    /// the queue (mixing sources would interleave unrelated groups), or Off.
    private var groupMenu: some View {
        Menu {
            Button {
                store.setGroupPlugin(nil)
            } label: {
                if !store.queueGrouping { Image(systemName: "checkmark") }
                Text("Off")
            }
            Divider()
            ForEach(PluginRegistry.discover().filter {
                $0.supports("suggest") && !store.disabledPluginIDs.contains($0.id)
            }, id: \.id) { p in
                Button {
                    store.setGroupPlugin(p.id)
                } label: {
                    if store.queueGrouping && store.groupPluginID == p.id {
                        Image(systemName: "checkmark")
                    }
                    Text(p.manifest.name)
                }
            }
            if store.queueGrouping {
                Divider()
                Button("Refresh") { store.suggestQueue() }
                    .disabled(store.queueSuggesting)
            }
        } label: {
            Label(store.queueGrouping ? "Grouped" : "Group",
                  systemImage: "sparkles.rectangle.stack")
                .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .foregroundStyle(store.queueGrouping ? Color.accentColor : Color.secondary)
        .help("Group the queue by one plugin's suggestions")
    }

    private var suggestionSourcesPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Suggestion sources").font(.caption).foregroundStyle(.secondary)
            let plugins = PluginRegistry.discover().filter { $0.supports("suggest") }
            if plugins.isEmpty {
                Text("No suggestion plugins installed").font(.caption).foregroundStyle(.tertiary)
            }
            ForEach(plugins, id: \.id) { p in
                Toggle(isOn: sourceEnabledBinding(p.id)) {
                    Text(p.manifest.name)
                }
                .toggleStyle(.checkbox)
            }
        }
        .padding(12)
        .frame(minWidth: 180, alignment: .leading)
    }

    private func sourceEnabledBinding(_ id: String) -> Binding<Bool> {
        Binding {
            !store.disabledPluginIDs.contains(id)
        } set: { on in
            if on {
                store.disabledPluginIDs.remove(id)
            } else {
                store.disabledPluginIDs.insert(id)
            }
            store.autoSuggestSelection()
        }
    }

    private var tagFieldPlaceholder: String {
        store.selection.isEmpty
            ? "Select files, press T to tag"
            : "Add tag to \(store.selection.count) selected — ⏎ applies, Esc closes"
    }

    private func suggestionRow(label: String, count: Int?, system: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: system).foregroundStyle(.secondary).font(.caption)
                Text(label)
                Spacer()
                if let count { Text("\(count)").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 10).padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func submitTag() {
        let t = trimmedInput
        guard !t.isEmpty else { tagFieldFocused = false; return }
        applyTag(suggestions.first ?? t)
    }

    private func applyTag(_ tag: String) {
        let urls = store.selectedURLs()
        guard !urls.isEmpty else { return }
        store.addTag(tag, to: urls)
        tagInput = ""
        tagFieldFocused = true   // stay ready for the next tag
    }

    // MARK: Suggestion chips (cluster-aware)

    /// Normal suggestion: click applies it to its member files; ⌥-click selects the
    /// members first. Group handle (e.g. a face cluster): click selects the members
    /// so they're visible and focuses the tag field pre-filled with the `person/`
    /// namespace — you name the group instead of applying a placeholder tag.
    private func chipTapped(_ s: TagSuggestion) {
        if s.isGroup {
            previewSuggestion(s)
            tagInput = "person/"
            tagFieldFocused = true
            return
        }
        if NSEvent.modifierFlags.contains(.option) {
            previewSuggestion(s)
        } else {
            applySuggestion(s)
        }
    }

    /// Tag exactly the files the suggestion covers (`s.paths`), not the whole
    /// selection — a clustering plugin's groups each cover a subset. The applied
    /// chip is consumed; the rest stay so groups can be worked through in turn.
    private func applySuggestion(_ s: TagSuggestion) {
        guard !s.isGroup else { return }   // group handles are named, never applied literally
        let urls = store.results.filter { s.paths.contains($0.id) }.map(\.url)
        guard !urls.isEmpty else { return }
        withSuggestionsKept {
            store.addTag(s.tag, to: urls)
            store.consumeSuggestion(s.tag)
        }
    }

    /// Select the suggestion's member files so the user can eyeball the group
    /// (and rename via the tag field) before committing.
    private func previewSuggestion(_ s: TagSuggestion) {
        let ids = Set(store.results.map(\.id)).intersection(s.paths)
        guard !ids.isEmpty else { return }
        withSuggestionsKept { store.selection = ids }
    }

    /// Run a store mutation without the selection-change handler wiping the
    /// suggestion chips; the flag resets on the next runloop turn, after any
    /// resulting `onChange` has fired.
    private func withSuggestionsKept(_ mutate: () -> Void) {
        keepSuggestionsOnSelectionChange = true
        mutate()
        DispatchQueue.main.async { keepSuggestionsOnSelectionChange = false }
    }

    /// Space bar opens Quick Look — but only when the user isn't typing in a
    /// text field and Quick Look isn't already up (so its own arrow-key paging
    /// keeps working).
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { handleKey(event) }
        }
    }

    /// Returns nil to swallow the event, or the event to let it pass through.
    private func handleKey(_ event: NSEvent) -> NSEvent? {
        // Only the main window (and Quick Look over it): other windows, like
        // Duplicates or a board, must never trash or retag the grid selection.
        if let window = event.window, let main = MainWindowRef.window, window !== main,
           !(window is QLPreviewPanel) {
            return event
        }
        // ⌘F focuses the semantic search field — even from another text field
        // (the sidebar filter is first responder at launch), so it goes before
        // the text-field pass-through. Handled here, not as a menu shortcut, so
        // it can't collide with Edit ▸ Find.
        if event.keyCode == 3, event.modifierFlags.contains(.command),
           !event.modifierFlags.contains(.shift), store.searchAvailable, store.mode != .queue, store.mode != .remote, store.mode != .explore, store.mode != .schema {
            store.requestSearchFocus()
            return nil
        }

        let responder = NSApp.keyWindow?.firstResponder
        if responder is NSText || responder is NSTextView { return event }

        // ⌘Z undo, ⌘⇧Z redo.
        if event.keyCode == 6, event.modifierFlags.contains(.command) {
            if event.modifierFlags.contains(.shift) { store.performRedo() }
            else { store.performUndo() }
            return nil
        }

        // Explore's keys work over Quick Look too: page with the arrows, press L.
        if store.mode == .explore, let handled = handleExploreKey(event) {
            return handled ? nil : event
        }

        // Quick Look up: it pages with ←/→ itself; we add ↑/↓ = jump one row.
        if QLPreviewPanel.sharedPreviewPanelExists(),
           let panel = QLPreviewPanel.shared(), panel.isVisible {
            let count = store.results.count
            guard count > 0 else { return event }
            let step = max(1, store.columnsHint)
            switch event.keyCode {
            case 125: // down
                panel.currentPreviewItemIndex =
                    min(panel.currentPreviewItemIndex + step, count - 1)
                return nil
            case 126: // up
                panel.currentPreviewItemIndex =
                    max(panel.currentPreviewItemIndex - step, 0)
                return nil
            default:
                return event
            }
        }

        // ⌘S saves remote previews to the library.
        if store.mode == .remote, event.keyCode == 1, event.modifierFlags.contains(.command) {
            remote.save(store.selectedURLs())
            return nil
        }

        // ⌘L: Find Similar to the selection (from remote too: searches the library).
        if event.keyCode == 37, event.modifierFlags.contains(.command), store.similarAvailable,
           store.mode != .queue, !store.selection.isEmpty {
            store.findSimilar(store.selectedURLs())
            return nil
        }

        // ⌘⌫ moves the selection to the Trash.
        if event.keyCode == 51, event.modifierFlags.contains(.command) {
            store.trash(store.selectedURLs())
            return nil
        }

        switch event.keyCode {
        case 17: store.requestTagFocus(); return nil // T — focus quick-tag bar
        case 49: quickLook(); return nil            // space
        case 123: store.moveSelection(dx: -1, dy: 0); return nil  // left
        case 124: store.moveSelection(dx: 1, dy: 0); return nil   // right
        case 125: store.moveSelection(dx: 0, dy: 1); return nil   // down
        case 126: store.moveSelection(dx: 0, dy: -1); return nil  // up
        default: return event
        }
    }

    /// The keys from Settings. A new batch never draws over Quick Look, which
    /// would be left showing the old one. nil = not Explore's key.
    private func handleExploreKey(_ event: NSEvent) -> Bool? {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let action = ExploreKeyBindings.shared.keymap.action(forKeyCode: event.keyCode) else {
            return nil
        }
        let panel = QLPreviewPanel.sharedPreviewPanelExists() ? QLPreviewPanel.shared() : nil
        let openPanel = panel?.isVisible == true ? panel : nil
        switch action {
        case .like:
            explore.toggleLike(store.selectedURLs())
        case .less:
            explore.lessLikeThis(store.selectedURLs())
        case .nextImage:
            if let openPanel {
                openPanel.currentPreviewItemIndex = min(openPanel.currentPreviewItemIndex + 1, max(store.results.count - 1, 0))
            } else {
                explore.advance()
            }
        case .nextBatch:
            if openPanel != nil {
                return nil
            }
            explore.next()
        case .quickLook:
            if let openPanel {
                openPanel.orderOut(nil)
            } else {
                quickLook()
            }
        }
        return true
    }

    private var primarySelected: FileItem? {
        store.results.first { store.selection.contains($0.id) }
    }

    @ViewBuilder private var tagFooter: some View {
        if let item = primarySelected {
            Divider()
            HStack(spacing: 6) {
                Text(item.name)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                if store.mode == .remote {
                    Text(remote.isSaved(item.url) ? "in your library" : "not saved")
                        .font(.caption).foregroundStyle(.tertiary)
                } else if item.tags.isEmpty {
                    Text("no tags").font(.caption).foregroundStyle(.tertiary)
                }
                Spacer()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(item.tags, id: \.self) { tag in
                            Button {
                                store.removeTag(tag, from: [item.url])
                            } label: {
                                HStack(spacing: 3) {
                                    TagColorDot(tag: tag)
                                    Text(tag).font(.caption)
                                    Image(systemName: "xmark").font(.system(size: 7, weight: .bold))
                                }
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.18), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("Remove “\(tag)”")
                        }
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxHeight: 32)
        }
    }

    /// Open Quick Look over ALL current results so the arrow keys page through
    /// them, starting at `item` (or the current selection). As the user pages in
    /// Quick Look, the grid selection follows.
    private func quickLook(_ item: FileItem? = nil) {
        let all = store.results
        guard !all.isEmpty else { return }
        if store.mode == .explore {
            explore.noteOpened(item.map { [$0.url] } ?? store.selectedURLs())
        }
        let ids = all.map(\.id)
        let startID = item?.id ?? primarySelected?.id
        let idx = all.firstIndex { $0.id == startID } ?? 0
        QuickLookOpener.open(all.map(\.url), startAt: idx) { i in
            guard ids.indices.contains(i) else { return }
            store.selection = [ids[i]]
            store.scrollTarget = ids[i]
        }
    }

    // MARK: Grid

    /// Flat grid normally; the sectioned "group by suggestions" grid when it's
    /// active in queue mode and has sections. A cold first run (still indexing)
    /// falls through to the flat grid so the queue never disappears.
    @ViewBuilder private var currentGrid: some View {
        if store.mode == .queue && store.queueGrouping && !store.queueSections.isEmpty {
            groupedGrid
        } else {
            grid
        }
    }

    private var grid: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        if store.mode == .explore && !explore.showingLiked {
                            ForEach(Array(exploreBatchSections.enumerated()), id: \.offset) { index, items in
                                Section {
                                    ForEach(items) { item in
                                        resultCell(item, size: thumbSize)
                                    }
                                } header: {
                                    if index > 0 {
                                        BatchDivider(number: index + 1)
                                    }
                                }
                            }
                        } else {
                            ForEach(store.results) { item in
                                resultCell(item, size: thumbSize)
                            }
                        }
                    }
                    .padding(12)
                }
                .id(explorePageKey)
                .onChange(of: store.scrollTarget) { target in
                    if let target {
                        withAnimation(.easeInOut(duration: 0.12)) {
                            proxy.scrollTo(target, anchor: .center)
                        }
                    }
                }
            }
            .onAppear { store.columnsHint = computeColumns(geo.size.width) }
            .onChange(of: geo.size.width) { store.columnsHint = computeColumns($0) }
            .onChange(of: thumbSize) { _ in store.columnsHint = computeColumns(geo.size.width) }
        }
        .tutorialAnchor(.grid)
    }

    /// The feed's results split back into the batches they came in, so each
    /// batch can start under a divider.
    private var exploreBatchSections: [[FileItem]] {
        var batchOf: [String: Int] = [:]
        for (index, batch) in explore.batches.enumerated() {
            for url in batch {
                batchOf[url.path] = index
            }
        }
        var sections = explore.batches.map { _ in [FileItem]() }
        for item in store.results {
            if let index = batchOf[item.id] {
                sections[index].append(item)
            }
        }
        return sections.filter { !$0.isEmpty }
    }

    /// A new Explore feed gets a fresh scroll view: scrollTo can't reach lazy
    /// cells that arrive in the same update, so it wouldn't reliably jump back.
    private var explorePageKey: String {
        store.mode == .explore ? "\(explore.feedID)-\(explore.showingLiked)" : ""
    }

    private func resultCell(_ item: FileItem, size: CGFloat) -> some View {
        ThumbnailCell(item: item, size: size, selected: store.selection.contains(item.id))
            .overlay(alignment: .topTrailing) { savedBadge(item) }
            .overlay(alignment: .topTrailing) {
                if store.mode == .explore { ExploreLikeButton(url: item.url) }
            }
            .overlay(alignment: .bottom) {
                if store.mode == .schema { SchemaSuggestionBadge(path: item.id) }
            }
            .id(item.id)
            .onTapGesture(count: 2) { handleOpen(item) }
            .onTapGesture { handleClick(item) }
            .onDrag { HiddenDrag.provider(for: item.url) }
            .contextMenu { contextMenu(for: item) }
            .onAppear { loadMoreIfLast(item) }
    }

    // MARK: Carousel

    /// The strip's thumbnails run smaller than the grid's: the slider still
    /// sizes them, and the image on top keeps most of the height.
    private var carouselThumbSize: CGFloat { thumbSize * 0.7 }

    private var carousel: some View {
        VStack(spacing: 0) {
            PreviewPane(item: primarySelected, compact: true)
                .overlay(alignment: .topTrailing) {
                    if store.mode == .explore, let item = primarySelected {
                        ExploreLikeButton(url: item.url).font(.title2).padding(6)
                    }
                }
                .overlay(alignment: .top) {
                    if store.mode == .schema, let item = primarySelected {
                        SchemaSuggestionBadge(path: item.id, large: true).padding(10)
                    }
                }
                .frame(maxHeight: .infinity)
            Divider()
            carouselStrip
        }
        .onAppear {
            store.columnsHint = 1   // ↑/↓ step one image, like ←/→
            selectFirstIfNothingShowing()
        }
        .onChange(of: store.results.first?.id) { _ in selectFirstResult() }
        .onChange(of: store.selection) { selection in
            if selection.isEmpty {
                // Wait a turn: new results empty the selection too, and then
                // selectFirstResult wins over the old position.
                DispatchQueue.main.async {
                    if store.selection.isEmpty {
                        selectResult(at: carouselIndex)
                    }
                }
            } else if let index = store.results.firstIndex(where: { selection.contains($0.id) }) {
                carouselIndex = index
            }
        }
    }

    private var carouselStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 10) {
                    ForEach(store.results) { item in
                        resultCell(item, size: carouselThumbSize)
                    }
                }
                .padding(10)
            }
            .id(store.results.first?.id)
            .onChange(of: store.scrollTarget) { target in
                if let target {
                    withAnimation(.easeInOut(duration: 0.12)) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
            }
        }
        .frame(height: carouselThumbSize + 44)
        .tutorialAnchor(.grid)
    }

    /// The top half is never blank while there's something to show.
    private func selectFirstIfNothingShowing() {
        if primarySelected == nil {
            selectFirstResult()
        }
    }

    /// New results start at the beginning; removing the first image lands here too.
    private func selectFirstResult() {
        selectResult(at: 0)
    }

    private func selectResult(at index: Int) {
        guard !store.results.isEmpty else {
            return
        }
        let id = store.results[min(index, store.results.count - 1)].id
        store.selection = [id]
        store.selectionAnchor = id
        store.scrollTarget = id
    }

    /// Remote previews already saved to the library get a check.
    @ViewBuilder
    private func savedBadge(_ item: FileItem) -> some View {
        if store.mode == .remote && remote.isSaved(item.url) {
            Image(systemName: "checkmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .green)
                .padding(5)
                .help("In your library")
        }
    }

    private func loadMoreIfLast(_ item: FileItem) {
        guard item.id == store.results.last?.id else {
            return
        }
        if store.mode == .remote {
            remote.loadMore()
        } else if store.mode == .explore {
            explore.loadMore()
        }
    }

    private func computeColumns(_ width: CGFloat) -> Int {
        max(1, Int((width - 14) / (thumbSize + 22)))
    }

    // MARK: Grouped-by-suggestions grid (queue)

    @State private var collapsedSections: Set<String> = []
    @State private var groupFilter = ""

    /// Sections narrowed by the group-filter field (matches the suggested tag,
    /// case-insensitive; leftover section matches "no suggestions").
    private var filteredSections: [SuggestionSection] {
        let q = groupFilter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return store.queueSections }
        return store.queueSections.filter { sec in
            (sec.suggestion?.tag ?? "no suggestions").lowercased().contains(q)
        }
    }

    /// Photos-style sections: one per suggested tag, its member thumbnails
    /// together under a pinned header. A file suggested for several tags appears
    /// in each section (selection is by file id, so every copy highlights).
    private var groupedGrid: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                TextField("Filter groups (e.g. a name or tag)", text: $groupFilter)
                    .textFieldStyle(.plain).font(.caption)
                if !groupFilter.isEmpty {
                    Button { groupFilter = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
                Text("\(filteredSections.count) group\(filteredSections.count == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            Divider()
            ScrollView {
                // Headers scroll inline (NOT pinned): a pinned-header LazyVStack
                // drops its offscreen row-height estimates on every store
                // republish (e.g. a selection change) and drifts the scroll
                // position — clicking a tile while scrolled down made the list
                // jump. Inline headers reflow-free.
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(filteredSections) { section in
                        Section(header: sectionHeader(section)) {
                            if !collapsedSections.contains(section.id) {
                                LazyVGrid(columns: columns, spacing: 12) {
                                    ForEach(section.items) { item in
                                        // Exclusive membership: each file lives in exactly
                                        // one section, so plain ids are unique and selection
                                        // highlights exactly one cell.
                                        ThumbnailCell(item: item, size: thumbSize,
                                                      selected: store.selection.contains(item.id))
                                            .id(item.id)
                                            .onTapGesture(count: 2) { handleOpen(item) }
                                            .onTapGesture { handleClick(item, within: section.items) }
                                            .onDrag { HiddenDrag.provider(for: item.url) }
                                            .contextMenu { contextMenu(for: item) }
                                    }
                                }
                                .padding(.horizontal, 12).padding(.bottom, 16)
                            }
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
        .tutorialAnchor(.grid)
    }

    private func sectionHeader(_ section: SuggestionSection) -> some View {
        HStack(spacing: 8) {
            Button {
                if collapsedSections.contains(section.id) { collapsedSections.remove(section.id) }
                else { collapsedSections.insert(section.id) }
            } label: {
                Image(systemName: collapsedSections.contains(section.id) ? "chevron.right" : "chevron.down")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            if let s = section.suggestion {
                if s.isGroup {
                    Image(systemName: "person.crop.circle").foregroundStyle(.secondary)
                }
                Text(s.tag).fontWeight(.semibold)
                Text("\(section.items.count)").foregroundStyle(.secondary)
                Text("\(Int(s.confidence * 100))% · \(s.source)")
                    .font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Button("Select All") { selectSection(section) }
                    .buttonStyle(.borderless).font(.caption)
                if s.isGroup {
                    Button("Name…") { nameSection(section) }
                        .buttonStyle(.borderless).font(.caption)
                        .help("Select these photos and type the person's name")
                } else {
                    Button("Apply All") { applySection(section) }
                        .buttonStyle(.borderless).font(.caption)
                        .help("Tag every photo in this group “\(s.tag)”")
                }
            } else {
                Image(systemName: "questionmark.square.dashed").foregroundStyle(.tertiary)
                Text("No suggestions").fontWeight(.semibold).foregroundStyle(.secondary)
                Text("\(section.items.count)").foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.bar)
    }

    private func selectSection(_ section: SuggestionSection) {
        store.selection = Set(section.items.map(\.id))
        store.selectionAnchor = section.items.first?.id
    }

    private func applySection(_ section: SuggestionSection) {
        guard let s = section.suggestion, !s.isGroup else { return }
        let urls = section.items.map(\.url)
        guard !urls.isEmpty else { return }
        store.addTag(s.tag, to: urls)
        store.consumeQueueSuggestion(s.tag)
    }

    /// Face groups aren't applied literally — select the members so the user can
    /// see who they are, and focus the tag field prefilled with the person
    /// namespace. Applying `person/<name>` is what teaches the face plugin.
    private func nameSection(_ section: SuggestionSection) {
        selectSection(section)
        tagInput = "person/"
        tagFieldFocused = true
    }

    private var queueBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "tray.and.arrow.down")
            if store.queueDrill.isEmpty {
                Text("Queue").font(.headline)
            } else {
                queueBreadcrumb
            }
            Text("\(store.results.count) untagged").foregroundStyle(.secondary)
            TypeFilterMenu(queue: true)
            TypeFilterChips()
            Spacer()
            SortMenu()
            Slider(value: $thumbSize, in: 90...280).frame(width: 120)
            Button { store.applyQueue() } label: {
                Label("Apply \(store.taggedQueueCount)", systemImage: "arrow.right.circle")
            }
            .disabled(store.taggedQueueCount == 0)
            .help("Move tagged items into the library")
        }
        .padding(8)
    }

    /// Home + drilled folder names; click any crumb to pop back to it.
    private var queueBreadcrumb: some View {
        HStack(spacing: 4) {
            Button { store.popQueueDrill(to: 0) } label: {
                Image(systemName: "house.fill")
            }
            .buttonStyle(.plain).help("Back to watched folders")
            ForEach(Array(store.queueDrill.enumerated()), id: \.offset) { i, url in
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                Button(url.lastPathComponent) { store.popQueueDrill(to: i + 1) }
                    .buttonStyle(.plain)
                    .fontWeight(i == store.queueDrill.count - 1 ? .semibold : .regular)
            }
        }
        .font(.headline)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            if store.mode == .remote {
                remoteEmptyState
            } else if store.mode == .explore {
                ExploreEmptyState()
            } else if store.mode == .schema {
                SchemaEmptyState()
            } else if store.mode == .queue {
                Image(systemName: "tray").font(.system(size: 40)).foregroundStyle(.tertiary)
                Text("Queue empty")
                    .foregroundStyle(.secondary)
                Text("Add a watched folder, or all found files are already tagged")
                    .font(.caption).foregroundStyle(.tertiary)
            } else if store.similarTo != nil, store.searchStatus == .ok {
                Image(systemName: "photo.stack").font(.system(size: 40)).foregroundStyle(.tertiary)
                Text(store.searching ? "Finding similar images…" : "Nothing similar enough")
                    .foregroundStyle(.secondary)
                if !store.searching {
                    Text("Lower Find Similar cutoff in Plugin Settings, or loosen the tag query")
                        .font(.caption).foregroundStyle(.tertiary)
                }
            } else if let q = store.searchQuery ?? store.similarTo.map({ _ in "these images" }) {
                Image(systemName: "sparkle.magnifyingglass").font(.system(size: 40)).foregroundStyle(.tertiary)
                switch store.searchStatus {
                case .noPlugin:
                    Text("No search plugin enabled").foregroundStyle(.secondary)
                    Text("Enable Overlap CLIP Search in the Plugins menu")
                        .font(.caption).foregroundStyle(.tertiary)
                case .noIndex:
                    Text("Search index not built yet").foregroundStyle(.secondary)
                    Text(store.searchIndexing ? (store.searchProgress ?? "Indexing images for search…")
                                              : "Plugins ▸ Rebuild Search Index")
                        .font(.caption).foregroundStyle(.tertiary)
                case .ok:
                    Text("No matches for “\(q)”").foregroundStyle(.secondary)
                    Text(store.searching ? "Searching…" : "Try different words, or lower Minimum similarity in Plugin Settings")
                        .font(.caption).foregroundStyle(.tertiary)
                }
            } else {
                Image(systemName: "tag").font(.system(size: 40)).foregroundStyle(.tertiary)
                Text("Click tags in the sidebar to filter")
                    .foregroundStyle(.secondary)
                Text("Click cycles: include → exclude → off")
                    .font(.caption).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var remoteEmptyState: some View {
        let name = remote.info?.displayName ?? "the service"
        if remote.loading || remote.stillLoadingPreviews {
            ProgressView()
        } else if remote.signedOut {
            Image(systemName: "person.crop.circle.badge.questionmark").font(.system(size: 40)).foregroundStyle(.tertiary)
            Text("Not signed in to \(name)").foregroundStyle(.secondary)
            Text("Sources ▸ Connected Services…").font(.caption).foregroundStyle(.tertiary)
        } else if let error = remote.error {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 40)).foregroundStyle(.tertiary)
            Text(error).foregroundStyle(.secondary).multilineTextAlignment(.center)
        } else if case .scope(let scope, let query)? = remote.location, scope.takesQuery == true, query.isEmpty {
            Image(systemName: "magnifyingglass").font(.system(size: 40)).foregroundStyle(.tertiary)
            Text("Search \(name)").foregroundStyle(.secondary)
        } else {
            Image(systemName: "square.grid.2x2").font(.system(size: 40)).foregroundStyle(.tertiary)
            Text("Nothing here").foregroundStyle(.secondary)
        }
    }

    // MARK: Interaction

    /// `within` scopes shift-click ranges (e.g. to one suggestion section);
    /// defaults to the flat results order.
    private func handleClick(_ item: FileItem, within scope: [FileItem]? = nil) {
        // Drop focus from the sidebar search field so Space/arrows target the grid.
        NSApp.keyWindow?.makeFirstResponder(nil)
        let flags = NSEvent.modifierFlags
        let items = scope ?? store.results
        guard let clicked = items.firstIndex(where: { $0.id == item.id }) else { return }

        if flags.contains(.shift),
           let anchorID = store.selectionAnchor,
           let anchor = items.firstIndex(where: { $0.id == anchorID }) {
            let range = anchor <= clicked ? anchor...clicked : clicked...anchor
            store.selection = Set(items[range].map(\.id))
            // keep the anchor so further shift-clicks re-range from it
        } else if flags.contains(.command) {
            if store.selection.contains(item.id) { store.selection.remove(item.id) }
            else { store.selection.insert(item.id) }
            store.selectionAnchor = item.id
        } else {
            store.selection = [item.id]
            store.selectionAnchor = item.id
        }
    }

    /// Double-click: in the queue, step into a folder; otherwise Quick Look.
    private func handleOpen(_ item: FileItem) {
        if store.mode == .remote && remote.open(item.url) {
            return
        }
        if store.mode == .explore {
            explore.noteOpened(targetURLs(for: item))
        }
        if let media = FileOrigin.media(of: item.url), media.opensSource, let link = media.sourceLink {
            NSWorkspace.shared.open(link)
            return
        }
        if store.mode == .queue && item.kind == .folder {
            store.enterQueueFolder(item.url)
        } else {
            QuickLookOpener.open(targetURLs(for: item))
        }
    }

    private func exportURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Export Here"
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        // Selection-sized, so synchronous is fine; clone = APFS copy-on-write.
        _ = QueryExporter.materialize(urls, into: dir, mode: .clone, manifest: nil)
    }

    private func targetURLs(for item: FileItem) -> [URL] {
        if store.selection.contains(item.id) {
            let urls = store.selectedURLs()
            return urls.isEmpty ? [item.url] : urls
        }
        return [item.url]
    }

    @ViewBuilder
    private func contextMenu(for item: FileItem) -> some View {
        if store.mode == .remote {
            RemoteItemMenu(url: item.url, targets: targetURLs(for: item))
        } else {
            libraryMenu(for: item)
        }
    }

    @ViewBuilder
    private func libraryMenu(for item: FileItem) -> some View {
        if store.mode == .schema {
            SchemaContextItems(path: item.id)
        }
        if store.mode == .explore {
            let targets = targetURLs(for: item)
            Button(explore.isLiked(item.url) ? "Unlike" : "Like") { explore.toggleLike(targets) }
            Button("Less Like This") { explore.lessLikeThis(targets) }
            Divider()
        }
        if let media = FileOrigin.media(of: item.url), let link = media.sourceLink {
            Button(media.openLabel) { NSWorkspace.shared.open(link) }
        }
        Button("Quick Look") {
            store.selection = store.selection.contains(item.id) ? store.selection : [item.id]
            QuickLookOpener.open(targetURLs(for: item))
        }
        Button("Open") { NSWorkspace.shared.open(item.url) }
        if item.kind == .image, store.similarAvailable {
            Button("Find Similar") { store.findSimilar(targetURLs(for: item)) }
                .keyboardShortcut("l", modifiers: .command)
        }
        Button("Reveal in Finder") {
            let urls = targetURLs(for: item)
            if HiddenExposure.confirm(urls, question: "Reveal %@ in Finder?", button: "Reveal") {
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            }
        }
        Button("Copy Path") {
            let urls = targetURLs(for: item)
            guard HiddenExposure.confirm(urls, question: "Copy the path of %@?", button: "Copy Path") else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
        }
        Button("Export…") { exportURLs(targetURLs(for: item)) }
        if item.kind == .image {
            Button("Fix Extension") { store.fixExtension(targetURLs(for: item)) }
        }
        Divider()
        Button("Move to Trash", role: .destructive) {
            store.trash(targetURLs(for: item))
        }
        Divider()
        Menu("Add Tag") {
            ForEach(store.tagCounts.keys.sorted(), id: \.self) { tag in
                Button(tag) { store.addTag(tag, to: targetURLs(for: item)) }
            }
            Divider()
            Button("New Tag…") {
                pendingURLs = targetURLs(for: item)
                newTagName = ""
                showNewTag = true
            }
        }
        if !item.tags.isEmpty {
            Menu("Remove Tag") {
                ForEach(item.tags, id: \.self) { tag in
                    Button(tag) { store.removeTag(tag, from: targetURLs(for: item)) }
                }
            }
        }
    }

    private var newTagSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New tag").font(.headline)
            Text("Use “cat/Name” or “type/Name” for subtags.")
                .font(.caption).foregroundStyle(.secondary)
            TextField("cat/Fashion", text: $newTagName)
                .frame(width: 260)
            HStack {
                Spacer()
                Button("Cancel") { showNewTag = false }
                Button("Add") {
                    let t = newTagName.trimmingCharacters(in: .whitespaces)
                    if !t.isEmpty { store.addTag(t, to: pendingURLs) }
                    showNewTag = false
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }
}

/// Opens Quick Look for an explicit set of URLs and reports index changes so
/// the grid selection can follow the user paging inside Quick Look.
enum QuickLookOpener {
    static func open(_ urls: [URL], startAt index: Int = 0,
                     onIndexChange: ((Int) -> Void)? = nil) {
        Holder.shared.urls = urls
        Holder.shared.onIndexChange = onIndexChange
        if let panel = QLPreviewPanel.shared() {
            panel.dataSource = Holder.shared
            panel.makeKeyAndOrderFront(nil)
            panel.reloadData()
            panel.currentPreviewItemIndex = max(0, min(index, urls.count - 1))
            Holder.shared.observe(panel)   // after setting index, so no initial fire
        }
    }

    final class Holder: NSObject, QLPreviewPanelDataSource {
        static let shared = Holder()
        var urls: [URL] = []
        var onIndexChange: ((Int) -> Void)?
        private var observation: NSKeyValueObservation?

        func observe(_ panel: QLPreviewPanel) {
            observation = panel.observe(\.currentPreviewItemIndex, options: [.new]) { panel, _ in
                let i = panel.currentPreviewItemIndex
                MainActor.assumeIsolated { Holder.shared.onIndexChange?(i) }
            }
        }

        func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { urls.count }
        func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
            QuickLookCache.noteHandoff(urls[index])
            return urls[index] as NSURL
        }
    }
}

/// A thin rule where one Explore batch ends and the next begins.
private struct BatchDivider: View {
    let number: Int

    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
            Text("Batch \(number)").font(.caption2).foregroundStyle(.tertiary).fixedSize()
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
        }
        .padding(.vertical, 6)
    }
}
