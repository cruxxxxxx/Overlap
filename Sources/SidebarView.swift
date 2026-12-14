import SwiftUI
import AppKit
import UniformTypeIdentifiers

extension TagNode {
    var childrenOrNil: [TagNode]? { children.isEmpty ? nil : children }
}

/// The Library sidebar's switch. Discover keeps the Tags list.
enum SidebarTab: Hashable {
    case tags, explore

    static func of(_ mode: LibraryMode) -> SidebarTab {
        mode == .find || mode == .schema ? .explore : .tags
    }
}

/// The Explore tab's two views: the query as Venn diagrams, or the
/// library through a theory (a schema tree, with its own vocabulary).
enum ExplorePane: String {
    case venn, theory

    private static let lastKey = "explorePane"

    /// The one Explore opens on.
    static var last: ExplorePane {
        get { UserDefaults.standard.string(forKey: lastKey).flatMap(ExplorePane.init) ?? .venn }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: lastKey) }
    }
}

extension TagStore {
    func show(_ tab: SidebarTab) {
        switch tab {
        case .tags:
            setTagsAsDiagram(false)
        case .explore:
            show(ExplorePane.last)
        }
    }

    func show(_ pane: ExplorePane) {
        ExplorePane.last = pane
        switch pane {
        case .venn:
            setTagsAsDiagram(true)
        case .theory:
            setMode(.schema)
        }
    }
}

/// Tags | Explore. Choosing Explore opens Venn | Theory beneath it; the row
/// folds away once the pointer leaves the header, and hovering Explore
/// again brings it back.
private struct SidebarTabPicker: View {
    @EnvironmentObject var store: TagStore
    @State private var width: CGFloat = 0
    @State private var panesShown = false
    @State private var hideTask: Task<Void, Never>?

    private var exploring: Bool { SidebarTab.of(store.mode) == .explore }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: Binding(get: { SidebarTab.of(store.mode) }, set: { store.show($0) })) {
                Text("Tags").tag(SidebarTab.tags)
                Text("Explore").tag(SidebarTab.explore)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)
            .help("Pick tags from the list, or explore: the query as Venn diagrams (⌘D), or images through a theory (⇧⌘K)")
            .background(GeometryReader { geo in
                Color.clear
                    .onAppear { width = geo.size.width }
                    .onChange(of: geo.size.width) { width = $0 }
            })
            .onContinuousHover { phase in
                if case .active(let point) = phase, exploring, point.x > width / 2 {
                    setPanes(true)
                }
            }
            if exploring && panesShown {
                panes
                    .padding(.horizontal, 8).padding(.bottom, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .clipped()
        .onHover { inside in
            if !inside {
                setPanes(false)
            }
        }
        .onChange(of: exploring) { now in
            setPanes(now)
        }
        .onAppear { panesShown = exploring }
    }

    private var panes: some View {
        Picker("", selection: Binding(get: { store.mode == .schema ? ExplorePane.theory : .venn },
                                      set: { store.show($0) })) {
            Text("Venn").tag(ExplorePane.venn)
            Text("Theory").tag(ExplorePane.theory)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
    }

    /// Open at once; fold after a beat, so a brief exit doesn't flicker.
    private func setPanes(_ show: Bool) {
        hideTask?.cancel()
        if show {
            withAnimation(.easeOut(duration: 0.15)) { panesShown = true }
            return
        }
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else {
                return
            }
            withAnimation(.easeInOut(duration: 0.15)) { panesShown = false }
        }
    }
}

struct SidebarView: View {
    @EnvironmentObject var store: TagStore
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var renaming: TagNode?
    @State private var renameText = ""
    @State private var creating = false
    @State private var newTagText = ""
    @State private var mergingNode: TagNode?
    @State private var mergeFilter = ""

    var body: some View {
        VStack(spacing: 0) {
            if store.mode == .tags || store.mode == .find || store.mode == .explore || store.mode == .schema {
                SidebarTabPicker()
                Divider()
            }

            if store.mode == .find {
                FindView()
            } else if store.mode == .schema {
                SchemaSidebar()
            } else {
                if store.mode == .queue {
                    queueControls
                    Divider()
                }
                searchHeader
                Divider()
                List {
                    if store.mode == .queue {
                        Text("Select files, then click a tag to apply")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                    if store.mode == .explore && search.isEmpty {
                        TasteSections()
                    }
                    if store.mode != .queue && search.isEmpty {
                        SavedQueriesSection()
                        BoardsSection()
                        Section("Tags") {
                            if store.mode == .explore {
                                allTagsRow
                            }
                            tagRows
                        }
                        ConnectedServicesSection()
                    } else {
                        tagRows
                    }
                }
                .listStyle(.sidebar)
                .tutorialAnchor(.sidebar)
            }
            if store.mode == .tags || store.mode == .remote || store.mode == .explore {
                ServicesMenuBar()
            }
            if store.mode == .explore {
                TasteFooter()
            }
        }
        // Explore's keys are bare letters: the filter field must let go of
        // them once you're back looking at images.
        .onChange(of: store.mode) { mode in
            if mode == .explore {
                searchFocused = false
            }
        }
        .onChange(of: store.selection) { _ in
            if store.mode == .explore {
                searchFocused = false
            }
        }
        .sheet(item: $renaming) { node in renameSheet(node) }
        .sheet(item: $mergingNode) { node in mergeSheet(node) }
        .sheet(isPresented: $creating) { createSheet }
        .onReceive(NotificationCenter.default.publisher(for: .tvRenameTag)) { note in
            if let n = note.object as? TagNode {
                renameText = n.fullPath
                renaming = n
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .tvNewSubtag)) { note in
            if let n = note.object as? TagNode {
                newTagText = n.fullPath + "/"
                creating = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .tvMergeTag)) { note in
            if let n = note.object as? TagNode { mergeFilter = ""; mergingNode = n }
        }
    }

    /// Explore from the whole library: clears every tag and type filter.
    private var allTagsRow: some View {
        let all = store.exploreFilterSignature.isEmpty
        return Button { store.clearQueryEntirely() } label: {
            HStack {
                Label("All Tags", systemImage: "square.grid.2x2")
                Spacer()
                if all {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Discover from the whole library")
    }

    private var tagRows: some View {
        ForEach(orderedTree) { top in
            topNode(top)
        }
        .onMove { offsets, dest in
            guard search.isEmpty else { return }
            store.reorderTopTags(orderedTree.map(\.name), from: offsets, to: dest)
        }
    }

    private func mergeSheet(_ node: TagNode) -> some View {
        let targets = store.tagCounts.keys
            .filter { $0 != node.fullPath }
            .filter { mergeFilter.isEmpty || $0.localizedCaseInsensitiveContains(mergeFilter) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return VStack(alignment: .leading, spacing: 10) {
            Text("Merge “\(node.fullPath)” into…").font(.headline)
            Text("All files tagged “\(node.fullPath)” get the chosen tag instead.")
                .font(.caption).foregroundStyle(.secondary)
            TextField("Filter tags", text: $mergeFilter).frame(width: 300)
            List(targets, id: \.self) { tag in
                Button {
                    store.mergeTag(node.fullPath, into: tag)
                    mergingNode = nil
                } label: {
                    HStack {
                        Text(tag)
                        Spacer()
                        Text("\(store.tagCounts[tag] ?? 0)").foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .frame(width: 300, height: 240)
            HStack { Spacer(); Button("Cancel") { mergingNode = nil } }
        }
        .padding(20)
    }

    private var createSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New tag").font(.headline)
            Text("Use “/” for subtags, e.g. cat/Fashion or type/Cover.")
                .font(.caption).foregroundStyle(.secondary)
            TextField("cat/Fashion", text: $newTagText).frame(width: 280)
            HStack {
                Spacer()
                Button("Cancel") { creating = false }
                Button("Create") {
                    store.addKnownTag(newTagText)
                    creating = false
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }

    // MARK: Queue controls

    private var queueControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Watched Folders").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { addFolder() } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless).help("Add a folder to watch")
            }
            ForEach(store.queueFolders, id: \.self) { folder in
                HStack(spacing: 4) {
                    Image(systemName: "folder").foregroundStyle(.secondary)
                    Text(folder.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button { store.removeQueueFolder(folder) } label: {
                        Image(systemName: "minus.circle")
                    }.buttonStyle(.borderless)
                }
                .font(.caption)
            }
            HStack(spacing: 6) {
                Text("Subfolders").font(.caption).foregroundStyle(.secondary)
                Menu(depthLabel(store.queueDepth)) {
                    Button("Immediate only") { store.setQueueDepth(1) }
                    Button("1 level deep") { store.setQueueDepth(2) }
                    Button("2 levels deep") { store.setQueueDepth(3) }
                    Button("4 levels deep") { store.setQueueDepth(5) }
                    Button("Unlimited") { store.setQueueDepth(Int.max) }
                }
                .menuStyle(.borderlessButton).fixedSize()
                .font(.caption)
            }
            HStack {
                Button("Rescan") { store.scanQueue() }
                Spacer()
                if store.isScanning {
                    ProgressView().controlSize(.small)
                    Text("scanning…").font(.caption2).foregroundStyle(.tertiary)
                } else {
                    Text("\(store.queueItems.count) untagged")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
            Button {
                store.applyQueue()
            } label: {
                Text("Apply \(store.taggedQueueCount) → Library")
                    .frame(maxWidth: .infinity)
            }
            .disabled(store.taggedQueueCount == 0)
            .help("Move tagged items into the library folder")
            .tutorialAnchor(.applyButton)
        }
        .padding(8)
        .tutorialAnchor(.watchedFolders)
    }

    private func depthLabel(_ d: Int) -> String {
        switch d {
        case ..<2: return "Immediate only"
        case Int.max: return "Unlimited"
        default: return "\(d - 1) level\(d - 1 == 1 ? "" : "s") deep"
        }
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            store.addQueueFolder(url)
        }
    }

    // MARK: Tag tree

    private var searchHeader: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Filter tags", text: $search)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onExitCommand { searchFocused = false }
            if store.isIndexing { ProgressView().controlSize(.mini) }
            Button { newTagText = ""; creating = true } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .help("New tag")
        }
        .padding(8)
    }

    private var filteredTree: [TagNode] {
        guard !search.isEmpty else { return store.tagTree }
        return store.tagTree.compactMap { prune($0, query: search.lowercased()) }
    }

    /// Top-level nodes ordered by the user's custom order, then A→Z.
    private var orderedTree: [TagNode] {
        let idx = Dictionary(uniqueKeysWithValues: store.tagOrder.enumerated().map { ($1, $0) })
        return filteredTree.sorted {
            let a = idx[$0.name] ?? Int.max
            let b = idx[$1.name] ?? Int.max
            return a != b ? a < b
                : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    @ViewBuilder
    private func topNode(_ top: TagNode) -> some View {
        if top.children.isEmpty {
            TagRow(node: top)
        } else {
            DisclosureGroup {
                OutlineGroup(top.children, children: \.childrenOrNil) { node in
                    TagRow(node: node)
                }
            } label: {
                TagRow(node: top)
            }
        }
    }

    private func prune(_ node: TagNode, query: String) -> TagNode? {
        let keptChildren = node.children.compactMap { prune($0, query: query) }
        let selfMatch = node.name.lowercased().contains(query)
        if selfMatch || !keptChildren.isEmpty {
            let copy = TagNode(fullPath: node.fullPath, name: node.name, count: node.count)
            copy.children = keptChildren
            return copy
        }
        return nil
    }

    private func renameSheet(_ node: TagNode) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename “\(node.fullPath)”").font(.headline)
            TextField("New name", text: $renameText).frame(width: 260)
            HStack {
                Spacer()
                Button("Cancel") { renaming = nil }
                Button("Rename") {
                    let new = renameText.trimmingCharacters(in: .whitespaces)
                    if !new.isEmpty { store.renameTagEverywhere(node.fullPath, to: new) }
                    renaming = nil
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }
}

struct TagRow: View {
    @EnvironmentObject var store: TagStore
    let node: TagNode
    @State private var dropTargeted = false

    private var state: TriState { store.effectiveState(for: node.fullPath) }

    private var dotColor: Color {
        if store.mode == .queue || store.mode == .remote { return Color(nsColor: .tertiaryLabelColor) }
        switch state {
        case .off: return Color(nsColor: .tertiaryLabelColor)
        case .include: return .green
        case .exclude: return .red
        }
    }

    var body: some View {
        Button {
            if store.mode == .queue {
                store.addTag(node.fullPath, to: store.selectedURLs())
            } else if store.mode == .remote && !store.selection.isEmpty {
                store.addTag(node.fullPath, to: store.selectedURLs())
            } else {
                if store.mode == .remote {
                    store.showTagsTab()
                }
                store.cycle(node.fullPath)
            }
        } label: {
            HStack(spacing: 6) {
                Circle().fill(dotColor).frame(width: 8, height: 8)
                Text(node.name)
                    .strikethrough((store.mode == .tags || store.mode == .explore) && state == .exclude)
                Spacer()
                TagColorDot(tag: node.fullPath)
                Text("\(node.count)")
                    .font(.caption).monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 1)
        .background(dropTargeted ? Color.accentColor.opacity(0.25) : .clear)
        .onDrop(of: HiddenDrag.dropTypes, isTargeted: $dropTargeted) { providers in
            applyTagToDropped(providers)
            return true
        }
        .contextMenu {
            if store.mode == .tags || store.mode == .explore {
                Button("Include") { store.set(node.fullPath, to: .include) }
                Button("Exclude") { store.set(node.fullPath, to: .exclude) }
                Button("Off") { store.set(node.fullPath, to: .off) }
            } else {
                Button("Apply to Selection") {
                    store.addTag(node.fullPath, to: store.selectedURLs())
                }
            }
            Divider()
            Menu("Default in Queries") {
                let cur = store.defaultStance(node.fullPath)
                Button(cur == .off ? "✓ None" : "None") {
                    store.setDefault(node.fullPath, .off)
                }
                Button(cur == .include ? "✓ Always Include" : "Always Include") {
                    store.setDefault(node.fullPath, .include)
                }
                Button(cur == .exclude ? "✓ Always Exclude" : "Always Exclude") {
                    store.setDefault(node.fullPath, .exclude)
                }
            }
            if store.isHiddenTag(node.fullPath) {
                Button("Unhide Tag") { store.setHidden(node.fullPath, false) }
            } else {
                Button("Hide Tag") { store.setHidden(node.fullPath, true) }
            }
            Menu("Color") {
                let current = store.color(of: node.fullPath)
                ForEach(TagColor.choices) { color in
                    Button {
                        store.setColor(color, for: node.fullPath)
                    } label: {
                        Label {
                            Text(color.name)
                        } icon: {
                            Image(nsImage: TagColorSwatch.image(color, selected: color == current))
                        }
                    }
                }
                Divider()
                Button(current == .none ? "✓ None" : "None") {
                    store.setColor(.none, for: node.fullPath)
                }
            }
            Divider()
            Button("New Subtag…") {
                NotificationCenter.default.post(name: .tvNewSubtag, object: node)
            }
            Button("Rename Tag…") {
                NotificationCenter.default.post(name: .tvRenameTag, object: node)
            }
            Button("Merge Into…") {
                NotificationCenter.default.post(name: .tvMergeTag, object: node)
            }
            Button("Delete Tag Everywhere", role: .destructive) {
                store.deleteTagEverywhere(node.fullPath)
            }
        }
    }

    private func applyTagToDropped(_ providers: [NSItemProvider]) {
        let tag = node.fullPath
        Task { @MainActor in
            let urls = await HiddenDrag.urls(from: providers)
            guard !urls.isEmpty else { return }
            // If the dragged image is part of the current selection, tag the
            // whole selection (SwiftUI drag only carries the one grabbed item).
            let inSelection = urls.contains { store.selection.contains($0.path) }
            let targets = inSelection ? store.selectedURLs() : urls
            store.addTag(tag, to: targets.isEmpty ? urls : targets)
        }
    }
}

/// A tag's Finder color as a small dot; nothing when the tag has no color.
struct TagColorDot: View {
    @EnvironmentObject var store: TagStore
    let tag: String
    var size: CGFloat = 7

    var body: some View {
        if let tint = store.color(of: tag).nsColor {
            Circle().fill(Color(nsColor: tint)).frame(width: size, height: size)
        }
    }
}

/// Menu icons are rendered by AppKit, so SwiftUI shapes don't show there;
/// draw the swatch as an image instead.
enum TagColorSwatch {
    static func image(_ color: TagColor, selected: Bool) -> NSImage {
        let size = NSSize(width: 12, height: 12)
        let image = NSImage(size: size, flipped: false) { rect in
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
            (color.nsColor ?? .clear).setFill()
            circle.fill()
            if selected {
                NSColor.labelColor.setStroke()
                circle.lineWidth = 1.5
                circle.stroke()
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}

extension Notification.Name {
    static let tvRenameTag = Notification.Name("tvRenameTag")
    static let tvNewSubtag = Notification.Name("tvNewSubtag")
    static let tvMergeTag = Notification.Name("tvMergeTag")
}
