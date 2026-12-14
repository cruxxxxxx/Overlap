import Foundation
import AppKit
import Combine
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import Security

/// One reversible action: an inverse (`undo`) and a re-do closure.
private struct UndoStep {
    let name: String
    let undo: () -> Void
    let redo: () -> Void
}

/// Why a search came back empty, for the empty-state copy.
enum SearchStatus { case ok, noPlugin, noIndex }
/// Hits kept per search — enough to scroll, few enough to resolve on demand.
private let maxSearchHits = 300

/// Central model. One live Spotlight query gathers every tagged file under the
/// scope (with its tags) into memory; the tag tree, counts, and boolean
/// filtering all run client-side. Every mutation records an inverse so it can
/// be undone/redone.
@MainActor
final class TagStore: ObservableObject {

    // Scope
    @Published var scopeURL: URL

    // Catalog
    @Published var tagTree: [TagNode] = []
    @Published var tagCounts: [String: Int] = [:]
    /// Each tag's Finder color, read from the files themselves (never stored by
    /// Overlap). Tags without a color are absent.
    @Published private(set) var tagColors: [String: TagColor] = [:]
    @Published var isIndexing = false
    @Published var isScanning = false   // queue scan running off-main

    // THE query — single source of truth for every query-building UI.
    // One or more Venn diagrams (groups) that AND together, plus global
    // excludes. Every surface (query bar, sidebar tri-state, diagrams, map)
    // is a different visual method of constructing this same state.
    @Published private(set) var groups: [VennGroup] = { [VennGroup()] }()
    @Published private(set) var activeGroupID = UUID()
    @Published private(set) var queryExcludes: Set<String> = []

    /// Named, persisted query snapshots (diagrams + excludes).
    @Published private(set) var savedQueries: [SavedQuery] = []
    /// Type filter, orthogonal to the tag query. Empty = all pass. A result
    /// must match the kind filter (if any) AND the extension filter (if any).
    @Published var kindFilter: Set<FileKind> = []
    @Published var extFilter: Set<String> = []
    /// User-created tags kept in the tree even when no file carries them yet.
    @Published var knownTags: Set<String> = []

    /// Plugin-generated tag suggestions for the current selection (via the
    /// out-of-process suggestion plugins). Auto-populated on selection change
    /// (debounced) by `autoSuggestSelection`.
    @Published private(set) var suggestions: [TagSuggestion] = []
    @Published private(set) var suggesting = false
    /// Latest progress line a running plugin emitted on stderr (e.g. "Building
    /// suggestion index… 300/4000"). Shown in the suggestion bar; nil when idle
    /// or when no plugin reports progress.
    @Published private(set) var suggestProgress: String?
    private var suggestToken = UUID()
    private var autoSuggestTask: Task<Void, Never>?

    // Semantic search — `capabilities: ["search"]` plugins (overlap-clip).
    /// The submitted query; nil = inactive, results come from the tag query.
    @Published private(set) var searchQuery: String?
    /// Find Similar: the images the results are ranked against; nil = inactive.
    /// Shares the search's hits and relevance order; one or the other is set.
    @Published private(set) var similarTo: [URL]?
    /// A plugin with the `similar` capability is installed + enabled.
    @Published private(set) var similarAvailable = false
    /// A plugin with the `explore` capability is installed + enabled.
    @Published private(set) var exploreAvailable = false
    /// The Explore page's current files, in display order.
    private var exploreURLs: [URL] = []
    /// The Schema tab's results, in its own order (tagged, then suggested).
    private var schemaURLs: [URL] = []
    /// Runs before the vault reconciles: the taste profile drops hidden files.
    var onPrivacyChange: (() -> Void)?
    @Published private(set) var searching = false {
        didSet { resumeSearchWarmUpWhenIdle() }
    }
    @Published private(set) var searchStatus: SearchStatus = .ok
    /// A search plugin is installed + enabled (cached; discovery hits disk).
    @Published private(set) var searchAvailable = false
    /// The search plugin is (re)building its index. Its own flag, not
    /// `warmingUp`: CLIP indexing can run for minutes and must not freeze
    /// suggestions; the two plugins keep separate caches.
    @Published private(set) var searchIndexing = false {
        didSet { resumeSearchWarmUpWhenIdle() }
    }
    @Published private(set) var searchProgress: String?
    @Published var searchFocusRequest = 0   // bump to focus the search field
    /// Last search's hits, score-descending. nil = inactive.
    private var searchHits: [SearchHit]?
    /// Items for hits outside the tagged catalog (untagged files), loaded on demand.
    private var searchExtras: [String: FileItem] = [:]
    private var searchToken = UUID()
    private var searchWarmupToken = UUID()
    private var lastSearchWarmedSig = ""
    /// A query submitted while the index was building; runs when it finishes.
    private var pendingSearchQuery: String?
    private var pendingSimilar: [URL]?
    /// Members of plugin-backed circles (`@search:`, `@similar:`), by set.
    /// Recomputed on demand; nothing is persisted.
    @Published private(set) var setHits: [String: Set<String>] = [:]
    private var setHitsInFlight: Set<String> = []

    /// Query export in flight ("Exporting 120/292…"); nil when idle.
    @Published private(set) var exportProgress: String?

    /// Queue-wide suggestions for the "group by suggestions" browse mode.
    /// Deliberately separate from `suggestions`: the debounced selection
    /// auto-suggest and this whole-queue run have independent lifetimes.
    @Published private(set) var queueSuggestions: [TagSuggestion] = []
    @Published private(set) var queueSuggesting = false
    @Published private(set) var queueSuggestProgress: String?
    private var queueSuggestToken = UUID()
    /// The sectioned view of `results` derived from `queueSuggestions`.
    /// Precomputed (not a computed property) — rebuilding is O(files × sections).
    @Published private(set) var queueSections: [SuggestionSection] = []
    /// "Group by suggestions" toggle for queue mode. Persisted.
    @Published private(set) var queueGrouping =
        UserDefaults.standard.bool(forKey: "queueGrouping")
    /// The single plugin whose suggestions drive the grouped view (one source at
    /// a time keeps sections coherent — faces OR visual neighbors, not a mix).
    /// Persisted; nil with grouping on falls back to all enabled plugins.
    @Published private(set) var groupPluginID: String? =
        UserDefaults.standard.string(forKey: "groupPluginID")

    /// User-tuned plugin settings: pluginID -> key -> value, persisted as JSON.
    /// Merged over each plugin's declared defaults and injected into requests.
    @Published private(set) var pluginSettings: [String: [String: SettingValue]] = {
        guard let data = UserDefaults.standard.data(forKey: "pluginSettings"),
              let map = try? JSONDecoder().decode([String: [String: SettingValue]].self, from: data)
        else { return [:] }
        return map
    }()

    /// Background plugin index warm-up: after the catalog loads, the similarity
    /// plugins are fed the full library with NO target files, so they build/refresh
    /// their persistent indexes off the user's critical path. A thin progress
    /// strip at the top of the window is the only visible surface.
    @Published private(set) var warmingUp = false
    @Published private(set) var warmupProgress: String?
    private var lastWarmedSig = ""
    /// Suggestion sources the user has switched off (plugin ids). Persisted.
    @Published var disabledPluginIDs: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: "disabledPluginIDs") ?? []) {
        didSet {
            UserDefaults.standard.set(Array(disabledPluginIDs), forKey: "disabledPluginIDs")
            refreshSearchAvailability()
        }
    }
    /// Master switch for auto-suggest. Off = no plugin runs, suggestion row
    /// stays collapsed. Persisted; toggled by tapping ✨ in the tag bar.
    @Published var autoSuggestEnabled: Bool =
        UserDefaults.standard.object(forKey: "autoSuggestEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoSuggestEnabled, forKey: "autoSuggestEnabled") }
    }
    /// Custom order for top-level tags (names). Unlisted ones fall back to A→Z.
    @Published var tagOrder: [String] = []

    // Hidden tags & default query stance.
    /// Tags whose files vanish from every surface while locked. Applies to the
    /// exact tag and anything beneath it (a hidden `secret` also hides
    /// `secret/…`). Persisted; the reveal state itself is session-only.
    @Published var hiddenTags: Set<String> = []
    /// Whether hidden tags are currently revealed. Always false at launch.
    @Published private(set) var revealed = false
    /// Per-tag default query stance, seeded into every fresh query. A hidden
    /// NSFW tag typically defaults to `.exclude` so it never shows unopted.
    @Published var tagDefaults: [String: TriState] = [:]

    // Encrypted vault (optional). Hidden-tagged files live inside an AES-256
    // disk image that is attached only while revealed; see `VaultDisk`.
    @Published private(set) var vaultEnabled = VaultDisk.exists
    /// Vault work in flight ("Securing 3/40…"); nil when idle.
    @Published private(set) var vaultStatus: String?
    @Published var vaultError: String?
    /// The keychain has no vault key; only the recovery key can open it.
    @Published private(set) var vaultKeyMissing = false
    /// Reveal with Touch ID / the login password instead of (or besides) the passcode.
    @Published var useDeviceAuth = UserDefaults.standard.bool(forKey: "useDeviceAuth") {
        didSet { UserDefaults.standard.set(useDeviceAuth, forKey: "useDeviceAuth") }
    }
    /// Lock after the app sits in the background this long. 0 = never.
    @Published var autoLockMinutes = UserDefaults.standard.integer(forKey: "autoLockMinutes") {
        didSet {
            UserDefaults.standard.set(autoLockMinutes, forKey: "autoLockMinutes")
            autoLock?.idleMinutes = autoLockMinutes
        }
    }
    /// On lock, empty every thumbnail cache (Overlap's and the system QuickLook
    /// cache) instead of only what the vault touched. Thorough, but the whole
    /// grid and Finder re-render thumbnails from source afterwards.
    @Published var purgeAllThumbnailsOnLock = UserDefaults.standard.bool(forKey: "purgeAllThumbnailsOnLock") {
        didSet { UserDefaults.standard.set(purgeAllThumbnailsOnLock, forKey: "purgeAllThumbnailsOnLock") }
    }
    /// Let the local ML plugins learn hidden files too, in their own index
    /// inside the vault (see `vaultPartition`). Source plugins never see them.
    @Published private(set) var pluginsInVault = UserDefaults.standard.bool(forKey: "pluginsInVault")
    /// Explore draws from, and learns a taste for, the hidden files only.
    /// Explore hears of a switch after the value changed (a Combine sink would
    /// fire before, while `explorePaths` still answered for the old context).
    @Published private(set) var exploreInVault = false {
        didSet {
            if oldValue != exploreInVault {
                onExploreContextChange?(exploreInVault)
            }
        }
    }
    var onExploreContextChange: ((Bool) -> Void)?
    /// Reclaim Space is copying the vault; writes into it would be lost.
    @Published private(set) var vaultRebuilding = false
    /// The vault partition's indexes are syncing ("Indexing hidden… 3/40").
    @Published private(set) var vaultIndexProgress: String?
    @Published private(set) var vaultWarmingUp = false
    /// The suggest half of a vault warm-up; selection suggestions wait for it.
    private var vaultSuggestWarming = false
    /// Bumped by every lock and every switch of `pluginsInVault`: vault work
    /// started under an older value lands nowhere.
    private var vaultGeneration = 0
    /// Bumped whenever plugin circles are re-asked, so a run from before can't land.
    private var setHitsGeneration = 0
    private var lastVaultWarmedSig = ""
    /// A library warm-up was asked for while one ran; see `warmUpPlugins`.
    private var warmUpAgain = false
    /// A search-index warm-up was asked for during a search or index run;
    /// it runs once both are idle.
    private var searchWarmUpPending = false
    private var searchWarmUpForced = false

    private func resumeSearchWarmUpWhenIdle() {
        guard searchWarmUpPending, !searching, !searchIndexing else { return }
        // After the completion handler that cleared the flag has finished.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.searchWarmUpPending, !self.searching, !self.searchIndexing else { return }
            let force = self.searchWarmUpForced
            self.searchWarmUpPending = false
            self.searchWarmUpForced = false
            self.warmUpSearchIndex(force: force)
        }
    }
    private var lastVaultSentCorpusSig = ""
    /// The attached vault's files; also merged into `allItems` while revealed.
    private var vaultItems: [FileItem] = []
    private var vaultBusy = false
    private var vaultNeedsReconcile = false
    /// Paths that failed to move this session, so a stuck file can't make
    /// every catalog update re-attach the vault.
    private var vaultFailedPaths: Set<String> = []
    private var autoLock: AutoLock?
    /// Bumped by every lock, so a reveal still attaching when the Mac sleeps
    /// can't complete afterwards.
    private(set) var lockEpoch = 0

    // Results
    @Published var results: [FileItem] = []
    @Published var sortKey: SortKey = .name
    @Published var sortAscending = true
    @Published var selection: Set<String> = []
    @Published var selectionAnchor: String?   // for shift-click range selection
    @Published var scrollTarget: String?
    @Published var tagFocusRequest = 0   // bump to focus the quick-tag field
    @Published var showPreview = false {
        didSet { UserDefaults.standard.set(showPreview, forKey: "showPreview") }
    }
    /// The preview sits above a one-row strip instead of beside the grid.
    private var lastLibraryMode: LibraryMode = .tags
    @Published private(set) var tagsAsDiagram: Bool = UserDefaults.standard.bool(forKey: "tagsAsDiagram") {
        didSet { UserDefaults.standard.set(tagsAsDiagram, forKey: "tagsAsDiagram") }
    }
    /// Off, beside the grid, or on top (carousel). Carousel is remembered
    /// while the preview is off.
    var previewLayout: PreviewLayout {
        get {
            showPreview ? (carouselLayout ? .top : .side) : .off
        }
        set {
            showPreview = newValue != .off
            if newValue != .off {
                carouselLayout = newValue == .top
            }
        }
    }
    @Published var carouselLayout: Bool = UserDefaults.standard.bool(forKey: "carouselLayout") {
        didSet { UserDefaults.standard.set(carouselLayout, forKey: "carouselLayout") }
    }
    var columnsHint = 1

    func requestTagFocus() { tagFocusRequest &+= 1 }

    /// Filter to a single tag and jump to the grid.
    func focusTag(_ tag: String) {
        clearQuery()
        include(tag)
        mode = .tags
    }

    // Queue
    @Published var mode: LibraryMode = .tags
    @Published var queueFolders: [URL] = []
    @Published var queueItems: [FileItem] = []
    /// Max subfolder levels the queue scan descends. 1 = immediate contents
    /// only; Int.max = unlimited. Caps runaway recursion over huge trees.
    @Published var queueDepth = 1
    /// Finder-style drill path. Empty = the watched folders; otherwise the queue
    /// shows the immediate contents of the last URL (so you can step deeper).
    @Published var queueDrill: [URL] = []
    /// Remote mode's results, in the service's order. The files are previews
    /// in a cache; `remoteHandler` turns them into library files on demand.
    private var remoteItems: [FileItem] = []
    weak var remoteHandler: RemoteResultsHandler?
    /// Folders the connected services fill and keep tagged themselves; the
    /// queue never lists them or anything inside. Asked at scan time so it
    /// follows the current library scope.
    var queueExclusions: () -> [URL] = { [] }

    // Undo
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    private var undoStack: [UndoStep] = []
    private var redoStack: [UndoStep] = []
    private var recordingPaused = false

    private var allItems: [FileItem] = []
    /// allItems minus hidden-tagged files while locked; the pool every surface
    /// (results, counts, tree, Venn, stats) actually reads from.
    private var visibleItems: [FileItem] = []
    private let catalogQuery = NSMetadataQuery()
    private var observers: [NSObjectProtocol] = []
    private let tagAttr = "kMDItemUserTags"
    private let foldersDefaultsKey = "queueFolders"
    private let queueDepthKey = "queueDepth"
    private let hiddenTagsKey = "hiddenTags"
    private let tagDefaultsKey = "tagDefaults"
    private let passSaltKey = "hiddenPassSalt"
    private let passHashKey = "hiddenPassHash"
    private let savedQueriesKey = "savedQueries"

    init(scope: URL) {
        self.scopeURL = scope
        activeGroupID = groups[0].id
        loadSavedQueries()
        loadQueueFolders()
        loadPrivateSettings()
        startAutoLock()
        applyQueryDefaults()   // seed the query from per-tag default stances
        loadCache()            // instant tags from disk; Spotlight reconciles async
        wireQueries()
        start()

        // Debug: auto-apply a saved query so the headless validator has data.
        // The empty first refresh dumps nothing; the catalog-load refresh
        // rewrites the dump with real region counts.
        if let name = ProcessInfo.processInfo.environment["OVERLAP_VENN_QUERY"],
           let q = savedQueries.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            applySavedQuery(q.id)
        }
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: - Query setup

    private func wireQueries() {
        catalogQuery.searchScopes = [scopeURL]
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .NSMetadataQueryDidFinishGathering, object: catalogQuery,
            queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.rebuildCatalog() } })
        observers.append(center.addObserver(
            forName: .NSMetadataQueryDidUpdate, object: catalogQuery,
            queue: .main) { [weak self] note in MainActor.assumeIsolated { self?.catalogUpdate(note) } })
    }

    func start() {
        isIndexing = true
        refreshSearchAvailability()
        catalogQuery.predicate = NSPredicate(format: "%K LIKE %@", tagAttr, "*")
        catalogQuery.start()
    }

    func setScope(_ url: URL) {
        scopeURL = url
        clearSearch(refresh: false)   // hits were paths in the old scope
        catalogQuery.stop()
        catalogQuery.searchScopes = [url]
        allItems = []
        loadCache()            // seed the new scope from its cache immediately
        start()
    }

    // MARK: - Catalog

    /// Spotlight can report the same file under either the `/Users/…` firmlink
    /// or its `/System/Volumes/Data/Users/…` backing path. Collapse to one form.
    /// Pure string work — `resolvingSymlinksInPath()` hits the filesystem, and
    /// doing that per item (thousands) on the main thread beachballs launch.
    private static let dataFirmlink = "/System/Volumes/Data"
    nonisolated private static func canon(_ path: String) -> URL {
        if path.hasPrefix(dataFirmlink + "/") {
            return URL(fileURLWithPath: String(path.dropFirst(dataFirmlink.count)))
        }
        return URL(fileURLWithPath: path)
    }

    private func rebuildCatalog() {
        // Reading each NSMetadataItem attribute is a synchronous XPC call to the
        // metadata daemon; doing thousands on the main thread beachballs launch.
        // Snapshot the item refs on main (updates paused), extract off-main, then
        // publish back. Updates stay disabled until we've republished.
        catalogQuery.disableUpdates()
        let tagAttr = self.tagAttr
        let items = (0..<catalogQuery.resultCount).compactMap {
            catalogQuery.result(at: $0) as? NSMetadataItem
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            var built: [FileItem] = []
            built.reserveCapacity(items.count)
            for item in items {
                guard let path = item.value(forAttribute: NSMetadataItemPathKey) as? String,
                      let tags = item.value(forAttribute: tagAttr) as? [String] else { continue }
                let mod = item.value(forAttribute: "kMDItemContentModificationDate") as? Date
                let created = item.value(forAttribute: "kMDItemContentCreationDate") as? Date
                let size = (item.value(forAttribute: "kMDItemFSSize") as? NSNumber)?.int64Value
                // Content type distinguishes folders (empty ext → otherwise
                // misclassified as .other) and gives an accurate kind cheaply.
                let ctype = (item.value(forAttribute: "kMDItemContentType") as? String)
                    .flatMap { UTType($0) }
                built.append(FileItem(url: TagStore.canon(path), tags: tags,
                                      modDate: mod, createdDate: created, size: size,
                                      contentType: ctype))
            }
            let deduped = TagStore.deduped(built)
            await MainActor.run {
                guard let self else { return }
                self.allItems = deduped + self.vaultItems   // vault isn't in Spotlight
                self.recomputeCounts()   // rebuilds the visible pool + counts + tree
                self.isIndexing = false
                self.refreshVisible()
                self.catalogQuery.enableUpdates()
                self.saveCache()
                self.reconcileVault()
                self.refreshTagColors()
                // Catalog is loaded — build/refresh the plugins' persistent indexes
                // in the background so the first Suggest isn't the slow one.
                self.warmUpPlugins()
            }
        }
    }

    /// Incremental update: apply only the items Spotlight reports as
    /// added/changed/removed, instead of rescanning the whole catalog.
    private func catalogUpdate(_ note: Notification) {
        catalogQuery.disableUpdates()
        defer { catalogQuery.enableUpdates() }

        func items(_ key: String) -> [NSMetadataItem] {
            (note.userInfo?[key] as? [NSMetadataItem]) ?? []
        }
        let added = items(NSMetadataQueryUpdateAddedItemsKey)
        let changed = items(NSMetadataQueryUpdateChangedItemsKey)
        let removed = items(NSMetadataQueryUpdateRemovedItemsKey)
        guard !added.isEmpty || !changed.isEmpty || !removed.isEmpty else { return }

        for item in added + changed {
            guard let path = item.value(forAttribute: NSMetadataItemPathKey) as? String
            else { continue }
            // Read from disk, not Spotlight's (briefly stale) index — avoids the
            // count flickering up/down right after an edit.
            let fi = FileItem.load(Self.canon(path))
            if let idx = allItems.firstIndex(where: { $0.id == fi.id }) {
                allItems[idx] = fi
            } else {
                allItems.append(fi)
            }
        }
        for item in removed {
            if let path = item.value(forAttribute: NSMetadataItemPathKey) as? String {
                let key = Self.canon(path).path
                allItems.removeAll { $0.id == key }
            }
        }
        // Enforce the one-entry-per-path invariant on every catalog change.
        allItems = Self.deduped(allItems)
        if !added.isEmpty || !removed.isEmpty {
            allItems.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        recomputeCounts()
        refreshVisible()
        saveCache()
        reconcileVault()   // a file tagged hidden in Finder goes into the vault
        refreshTagColors()
    }

    // MARK: - Tag colors

    func color(of tag: String) -> TagColor {
        tagColors[tag] ?? .none
    }

    /// Read each tag's color from one file that carries it. One xattr read per
    /// tag, off the main thread.
    private func refreshTagColors() {
        var sample: [String: URL] = [:]
        for item in allItems {
            for tag in item.tags where sample[tag] == nil {
                sample[tag] = item.url
            }
        }
        Task.detached(priority: .utility) { [weak self] in
            var colors: [String: TagColor] = [:]
            for (tag, url) in sample {
                if let color = TagIO.color(of: tag, on: url), color != .none {
                    colors[tag] = color
                }
            }
            let found = colors
            await MainActor.run {
                guard let self else {
                    return
                }
                if self.tagColors != found {
                    self.tagColors = found
                }
                TagIO.rememberColors(found)
            }
        }
    }

    /// Recolor a tag on every file that has it, so Finder shows the same color.
    func setColor(_ color: TagColor, for tag: String) {
        let urls = allURLs(withTag: tag)
        let before = tagColors[tag] ?? .none
        guard color != before || urls.contains(where: { TagIO.color(of: tag, on: $0) != color }) else {
            return
        }
        let previous = TagIO.setColor(color, of: tag, on: urls)
        applyColor(color, to: tag)
        push("Color “\(tag)”",
             undo: { [weak self] in
                 for (url, old) in previous {
                     TagIO.setColor(old, of: tag, on: [url])
                 }
                 self?.applyColor(before, to: tag)
             },
             redo: { [weak self] in
                 TagIO.setColor(color, of: tag, on: urls)
                 self?.applyColor(color, to: tag)
             })
    }

    private func applyColor(_ color: TagColor, to tag: String) {
        tagColors[tag] = color == .none ? nil : color
        TagIO.rememberColors(tagColors)
    }

    // MARK: - Catalog cache (instant launch)

    /// Snapshot of the catalog persisted to disk so the tag tree appears
    /// immediately on the next launch, before Spotlight finishes gathering.
    private struct CatalogCache: Codable {
        struct Item: Codable {
            let path: String; let tags: [String]
            let mod: Date?; let created: Date?; let size: Int64?; let kind: String
        }
        let items: [Item]
    }

    private func cacheURL(for scope: URL) -> URL? {
        let fm = FileManager.default
        guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = base.appendingPathComponent("Overlap", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // Stable per-scope filename (djb2 of the path — hashValue isn't stable).
        var h: UInt64 = 5381
        for b in scope.standardizedFileURL.path.utf8 { h = (h &* 33) &+ UInt64(b) }
        return dir.appendingPathComponent("catalog-\(String(h, radix: 16)).json")
    }

    /// Seed `allItems` from the on-disk cache. Decoding + building thousands of
    /// items happens off the main thread so the window paints immediately; the
    /// tags then appear a frame later. Skipped if Spotlight already filled in.
    private func loadCache() {
        guard let url = cacheURL(for: scopeURL) else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let data = try? Data(contentsOf: url),
                  let cache = try? JSONDecoder().decode(CatalogCache.self, from: data) else { return }
            let items = cache.items.map {
                FileItem(url: URL(fileURLWithPath: $0.path), tags: $0.tags,
                         modDate: $0.mod, createdDate: $0.created, size: $0.size,
                         kind: FileKind(rawValue: $0.kind) ?? .other)
            }
            await MainActor.run {
                guard let self, self.allItems.isEmpty else { return }
                self.allItems = Self.deduped(items)
                self.recomputeCounts()
                self.refreshResults()
            }
        }
    }

    /// Write the current catalog to disk off the main thread. Hidden files
    /// (and so every hidden tag name) are left out: the cache is plaintext.
    private func saveCache() {
        guard let url = cacheURL(for: scopeURL) else { return }
        let shareable = allItems.filter { !itemHidden($0) && !VaultDisk.contains($0.id) }
        let snapshot = CatalogCache(items: shareable.map {
            .init(path: $0.url.path, tags: $0.tags,
                  mod: $0.modDate, created: $0.createdDate, size: $0.size, kind: $0.kind.rawValue)
        })
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private func applyCounts(_ counts: [String: Int]) {
        var merged = counts
        for t in knownTags where merged[t] == nil { merged[t] = 0 }
        // While locked, hidden tags are stripped from the tree entirely so they
        // can't be seen, counted, or added to a query.
        if !revealed {
            merged = merged.filter { !isHiddenTag($0.key) }
        }
        tagCounts = merged
        tagTree = TagNode.buildTree(from: merged)
    }

    // MARK: - Hidden-tag pool

    /// A tag is hidden if it's marked hidden or lives beneath one that is.
    func isHiddenTag(_ tag: String) -> Bool {
        if tag.hasPrefix("@similar:") {
            return QuerySet(tag).similarPaths.contains(where: VaultDisk.contains)
        }
        return hiddenTags.contains(tag) || hiddenTags.contains { tag.hasPrefix($0 + "/") }
    }

    private func itemHidden(_ item: FileItem) -> Bool {
        item.tagSet.contains { isHiddenTag($0) }
    }

    /// Enforce one entry per path. Spotlight can occasionally surface the same
    /// path twice during a rescan, and stale entries can linger after files
    /// move; either would render a file twice in the grid.
    nonisolated private static func deduped(_ items: [FileItem]) -> [FileItem] {
        var seen = Set<String>()
        var out: [FileItem] = []
        out.reserveCapacity(items.count)
        for it in items where seen.insert(it.id).inserted {
            out.append(it)
        }
        return out
    }

    /// Recompute the visible pool: everything when revealed (or nothing hidden),
    /// otherwise allItems with hidden-tagged files removed.
    private func rebuildPool() {
        if revealed || hiddenTags.isEmpty {
            visibleItems = allItems
        } else {
            visibleItems = allItems.filter { !itemHidden($0) }
        }
    }

    /// Re-derive everything after the lock state or hidden set changes.
    private func applyVisibility() {
        recomputeCounts()   // rebuilds pool + counts + tree
        reconcileHiddenInQuery()
        refreshResults()
    }

    /// Keep hidden tags out of the visible query while locked (so their names
    /// never surface as chips) and re-seed their opt-in default when revealed.
    private func reconcileHiddenInQuery() {
        if revealed {
            for (tag, stance) in tagDefaults where isHiddenTag(tag) {
                if stance == .exclude, owningGroupIndex(of: tag) == nil {
                    queryExcludes.insert(tag)
                }
            }
        } else {
            for tag in Array(queryExcludes) where isHiddenTag(tag) {
                queryExcludes.remove(tag)
            }
            for gi in groups.indices where groups[gi].sets.contains(where: { isHiddenTag($0) }) {
                let old = groups[gi].sets
                groups[gi].sets = old.filter { !isHiddenTag($0) }
                groups[gi].regions = Self.remapRegions(groups[gi].regions, from: old, to: groups[gi].sets)
            }
        }
    }

    /// Create a tag (or subtag) in the taxonomy without needing a file yet.
    func reorderTopTags(_ names: [String], from: IndexSet, to: Int) {
        var order = names
        order.move(fromOffsets: from, toOffset: to)
        tagOrder = order
        persistPrivacySensitive()
    }

    func addKnownTag(_ raw: String) {
        let t = raw.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !t.isEmpty else { return }
        knownTags.insert(t)
        saveKnownTags()
        recomputeCounts()
    }

    private func saveKnownTags() {
        persistPrivacySensitive()
    }

    private func recomputeCounts() {
        rebuildPool()
        var counts: [String: Int] = [:]
        for item in visibleItems { for tag in item.tags { counts[tag, default: 0] += 1 } }
        applyCounts(counts)
    }

    // MARK: - Find (co-occurrence)

    /// Tags that co-occur with the current include set (AND). Counts = how many
    /// of the current matching images also carry that tag. Linear in the subset.
    func coOccurring() -> [(tag: String, count: Int)] {
        let active = Set(activeIncludes)
        // An empty diagram offers the whole catalog, not the other diagrams'
        // intersection: under AND a pick may match nothing, and the badge flips
        // it to OR.
        let base = (active.isEmpty || activeGroup.sets.isEmpty) ? visibleItems : results
        var counts: [String: Int] = [:]
        for item in base {
            for t in item.tags where !active.contains(t) { counts[t, default: 0] += 1 }
        }
        return counts.sorted {
            $0.value != $1.value ? $0.value > $1.value
                : $0.key.localizedStandardCompare($1.key) == .orderedAscending
        }.map { ($0.key, $0.value) }
    }

    // MARK: - Query mutation (the only way any UI edits the query)

    /// Flat, ordered union of every diagram's sets (sidebar dots, co-occurrence).
    var querySets: [String] {
        var seen = Set<String>()
        return groups.flatMap(\.sets).filter { seen.insert($0).inserted }
    }
    var activeIncludes: [String] { querySets }
    var activeExcludes: [String] { queryExcludes.sorted() }

    var activeGroupIndex: Int {
        groups.firstIndex { $0.id == activeGroupID } ?? 0
    }
    var activeGroup: VennGroup { groups[activeGroupIndex] }

    private func owningGroupIndex(of tag: String) -> Int? {
        groups.firstIndex { $0.sets.contains(tag) }
    }

    func state(for tag: String) -> TriState {
        if owningGroupIndex(of: tag) != nil { return .include }
        if queryExcludes.contains(tag) { return .exclude }
        return .off
    }

    /// The state the user *sees*: a set whose bit is off in every painted
    /// region of its diagram reads as excluded even though it's a circle.
    func effectiveState(for tag: String) -> TriState {
        if regionRole(tag) == .excluded { return .exclude }
        return state(for: tag)
    }

    /// What a diagram's painted regions imply for one of its sets.
    func regionRole(_ tag: String) -> RegionRole? {
        guard let gi = owningGroupIndex(of: tag) else { return nil }
        let g = groups[gi]
        guard !g.regions.isEmpty, let i = g.sets.firstIndex(of: tag) else { return nil }
        let bit = 1 << i
        if g.regions.allSatisfy({ $0 & bit != 0 }) { return .required }
        if g.regions.allSatisfy({ $0 & bit == 0 }) { return .excluded }
        return .mixed
    }

    // MARK: Group management

    func addGroup() {
        editQuery("Add Diagram") {
            let g = VennGroup()
            groups.append(g)
            activeGroupID = g.id
            refreshResults()
        }
    }

    func removeGroup(_ id: UUID) {
        editQuery("Remove Diagram") {
            guard groups.count > 1, let i = groups.firstIndex(where: { $0.id == id }) else { return }
            groups.remove(at: i)
            if activeGroupID == id { activeGroupID = groups[min(i, groups.count - 1)].id }
            refreshResults()
        }
    }

    func activateGroup(_ id: UUID) {
        guard groups.contains(where: { $0.id == id }) else { return }
        activeGroupID = id
    }

    func setGroupMode(_ id: UUID, _ m: MatchMode) {
        editQuery("Diagram Mode") {
            guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
            groups[i].mode = m
            groups[i].regions = []   // choosing a preset clears painted regions
            refreshResults()
        }
    }

    func toggleGroupOp(_ id: UUID) {
        editQuery("AND / OR") {
            guard let i = groups.firstIndex(where: { $0.id == id }), i > 0 else { return }
            groups[i].op = groups[i].op == .and ? .or : .and
            refreshResults()
        }
    }

    /// Toggle a painted region on one diagram.
    func toggleRegion(group id: UUID, mask: Int) {
        editQuery("Paint Region") {
            guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
            if groups[i].regions.contains(mask) { groups[i].regions.remove(mask) }
            else { groups[i].regions.insert(mask) }
            refreshResults()
        }
    }

    func clearRegions(group id: UUID) {
        editQuery("Clear Regions") {
            guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
            groups[i].regions = []
            refreshResults()
        }
    }

    /// Drop painted masks that no item actually carries. The include/exclude
    /// bit-expansion generates the full powerset of variants; the empty ones
    /// are result-neutral (they match nothing) but they clutter the diagram and
    /// balloon saved queries — so prune them to keep `regions` == what's real.
    private func pruneEmptyRegions(_ gi: Int) {
        guard gi >= 0, gi < groups.count, !groups[gi].regions.isEmpty,
              !visibleItems.isEmpty else { return }   // no data yet → don't wipe
        let live = Set(vennData(groups[gi].sets).regions.keys)
        groups[gi].regions.formIntersection(live)
    }

    // MARK: Tag mutation (group-aware)

    /// Add a tag as a new circle on the ACTIVE diagram (no-op if it's already
    /// on any diagram — unless region-excluded there, which re-includes it).
    func include(_ tag: String) {
        editQuery("Add “\(QuerySet.displayName(tag))”") {
            queryExcludes.remove(tag)
            if let gi = owningGroupIndex(of: tag) {
                // re-including a region-excluded set lifts the constraint
                if regionRole(tag) == .excluded, let i = groups[gi].sets.firstIndex(of: tag) {
                    let bit = 1 << i
                    groups[gi].regions = Set(groups[gi].regions.flatMap { [$0, $0 | bit] })
                    pruneEmptyRegions(gi)
                }
                refreshResults()
            } else {
                mutateSets(in: activeGroupIndex) { $0.append(tag) }
            }
        }
    }

    /// Exclude a tag. If it's a circle with painted regions, constrain that
    /// diagram's regions (circle stays); otherwise move it to the excludes.
    func exclude(_ tag: String) {
        editQuery("Exclude “\(QuerySet.displayName(tag))”") {
            if let gi = owningGroupIndex(of: tag), !groups[gi].regions.isEmpty,
               let i = groups[gi].sets.firstIndex(of: tag) {
                let bit = 1 << i
                let constrained = Set(groups[gi].regions.map { $0 & ~bit }).filter { $0 != 0 }
                if !constrained.isEmpty {
                    groups[gi].regions = constrained
                    pruneEmptyRegions(gi)
                    refreshResults()
                    return
                }
            }
            queryExcludes.insert(tag)
            if let gi = owningGroupIndex(of: tag) {
                mutateSets(in: gi) { $0.removeAll { $0 == tag } }
            } else {
                refreshResults()
            }
        }
    }

    /// Drop a tag from the query entirely.
    func clear(_ tag: String) {
        editQuery("Remove “\(QuerySet.displayName(tag))”") {
            queryExcludes.remove(tag)
            if let gi = owningGroupIndex(of: tag) {
                mutateSets(in: gi) { $0.removeAll { $0 == tag } }
            } else {
                refreshResults()
            }
        }
    }

    func set(_ tag: String, to s: TriState) {
        switch s {
        case .include: include(tag)
        case .exclude: exclude(tag)
        case .off: clear(tag)
        }
    }

    /// Cycle through the states the user sees: + → − → off.
    func cycle(_ tag: String) { set(tag, to: effectiveState(for: tag).next) }

    func clearQuery() {
        editQuery("Clear Query") {
            clearSearch(refresh: false)
            let g = VennGroup()
            groups = [g]
            activeGroupID = g.id
            queryExcludes = []
            applyQueryDefaults()
            refreshResults()
        }
    }

    /// Explore's All Tags: the whole library, so tag defaults and the type
    /// filter go too, not just what was clicked.
    func clearQueryEntirely() {
        clearSearch(refresh: false)
        let g = VennGroup()
        groups = [g]
        activeGroupID = g.id
        queryExcludes = []
        kindFilter = []
        extFilter = []
        refreshResults()
    }

    /// Seed the (freshly cleared) query from each tag's default stance. Mutates
    /// the query state directly — the caller triggers the single refresh.
    private func applyQueryDefaults() {
        for (tag, stance) in tagDefaults {
            // While locked, hidden tags are already filtered out of the pool;
            // skip them so their names never surface as query chips.
            if !revealed && isHiddenTag(tag) { continue }
            switch stance {
            case .include:
                if owningGroupIndex(of: tag) == nil {
                    groups[activeGroupIndex].sets.append(tag)
                }
            case .exclude:
                queryExcludes.insert(tag)
            case .off:
                break
            }
        }
    }

    // MARK: - Saved queries

    private func loadSavedQueries() {
        guard let data = UserDefaults.standard.data(forKey: savedQueriesKey),
              let decoded = try? JSONDecoder().decode([SavedQuery].self, from: data) else { return }
        savedQueries = decoded
    }

    /// Queries naming a hidden tag go to the keychain with the other private
    /// settings; the plist keeps the rest.
    private func persistSavedQueries() {
        persistPrivacySensitive()
    }

    func isPrivateQuery(_ q: SavedQuery) -> Bool {
        q.allTags.contains { isHiddenTag($0) }
    }

    /// The saved queries the user may see: ones naming a hidden tag only
    /// while revealed.
    var visibleSavedQueries: [SavedQuery] {
        revealed ? savedQueries : savedQueries.filter { !isPrivateQuery($0) }
    }

    /// Snapshot of the live query — diagrams, excludes, search text, and the
    /// type filter when `includeTypes`.
    func currentQuerySnapshot(name: String, includeTypes: Bool = false) -> SavedQuery {
        let hasTypes = includeTypes && (!kindFilter.isEmpty || !extFilter.isEmpty)
        return SavedQuery(name: name, groups: groups, excludes: activeExcludes,
                          searchQuery: searchQuery,
                          kinds: hasTypes ? kindFilter.map(\.rawValue).sorted() : nil,
                          exts: hasTypes ? extFilter.sorted() : nil)
    }

    var hasTypeFilter: Bool { !kindFilter.isEmpty || !extFilter.isEmpty }

    /// Snapshot the current query under `name`. Same name overwrites, so
    /// re-saving updates in place.
    func saveCurrentQuery(name: String, includeTypes: Bool = false) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var snapshot = currentQuerySnapshot(name: trimmed, includeTypes: includeTypes)
        if let i = savedQueries.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            snapshot.id = savedQueries[i].id
            savedQueries[i] = snapshot
        } else {
            savedQueries.append(snapshot)
        }
        persistSavedQueries()
    }

    /// Replace the live query with a saved one and refresh.
    func applySavedQuery(_ id: UUID) {
        guard let q = savedQueries.first(where: { $0.id == id }) else { return }
        applyQuery(q)
    }

    /// Make `q` the live query: diagrams, excludes, type filter (when it has
    /// one), and the search (run, or cleared when it has none).
    func applyQuery(_ q: SavedQuery) {
        if mode == .queue || mode == .remote || mode == .schema {
            mode = tagsAsDiagram ? .find : .tags
            lastLibraryMode = mode
            selection = []
        }
        groups = q.groups.isEmpty ? [VennGroup()] : q.groups
        activeGroupID = groups[0].id
        queryExcludes = Set(q.excludes)
        for gi in groups.indices { pruneEmptyRegions(gi) }
        if q.kinds != nil || q.exts != nil {
            kindFilter = Set((q.kinds ?? []).compactMap(FileKind.init(rawValue:)))
            extFilter = Set(q.exts ?? [])
        }
        if !revealed {
            reconcileHiddenInQuery()   // an imported query may name hidden tags
        }
        if let text = q.searchQuery, !text.isEmpty {
            clearSearch(refresh: false)
            refreshResults()
            runSearch(text)
        } else {
            clearSearch()
        }
    }

    /// Suspend until a running (or index-pending) search has delivered results.
    func waitForSearch(timeout: TimeInterval = 180) async {
        let deadline = Date().addingTimeInterval(timeout)
        while searching && Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Which of these logical paths (see `VaultDisk.originalPath`) belong to
    /// hidden files: carrying a hidden tag, or living in the vault.
    func privatePaths(among paths: [String]) -> Set<String> {
        guard !hiddenTags.isEmpty || vaultEnabled, !paths.isEmpty else {
            return []
        }
        let wanted = Set(paths)
        var known: [String: FileItem] = [:]
        for item in allItems + queueItems {
            let logical = VaultDisk.originalPath(of: item.id)
            if wanted.contains(logical) {
                known[logical] = item
            }
        }
        let checkVault = vaultEnabled && VaultDisk.isAttached
        let fm = FileManager.default
        var out = Set<String>()
        for path in wanted {
            if let item = known[path] {
                if itemHidden(item) || isVaultItem(item) {
                    out.insert(path)
                }
            } else if checkVault,
                      fm.fileExists(atPath: VaultDisk.vaultURL(forOriginal: URL(fileURLWithPath: path)).path) {
                out.insert(path)
            }
        }
        return out
    }

    func renameSavedQuery(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = savedQueries.firstIndex(where: { $0.id == id }) else { return }
        savedQueries[i].name = trimmed
        persistSavedQueries()
    }

    func deleteSavedQuery(_ id: UUID) {
        savedQueries.removeAll { $0.id == id }
        persistSavedQueries()
    }

    /// File › Open Query…: pick an exported folder (or its manifest) and make
    /// the query that produced it live again.
    func openQueryFile() {
        let panel = NSOpenPanel()
        panel.title = "Open Query"
        panel.message = "Choose a folder exported from Overlap, or its .overlap-query.json."
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let manifestURL = isDir ? url.appendingPathComponent(".overlap-query.json") : url
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? dec.decode(QueryExportManifest.self, from: data) else {
            let alert = NSAlert()
            alert.messageText = "No Overlap query found"
            alert.informativeText = "\(url.lastPathComponent) has no readable .overlap-query.json."
            alert.runModal()
            return
        }
        let hasTypes = !manifest.kinds.isEmpty || !manifest.exts.isEmpty
        applyQuery(SavedQuery(name: manifest.query, groups: manifest.groups,
                              excludes: manifest.excludes, searchQuery: manifest.searchQuery,
                              kinds: hasTypes ? manifest.kinds : [],
                              exts: hasTypes ? manifest.exts : []))
    }

    // MARK: - Hidden tags & default stance (public)

    func setHidden(_ tag: String, _ hidden: Bool) {
        if hidden { hiddenTags.insert(tag) } else { hiddenTags.remove(tag) }
        persistPrivacySensitive()
        applyVisibility()
        reconcileVault()
    }

    func defaultStance(_ tag: String) -> TriState { tagDefaults[tag] ?? .off }

    func setDefault(_ tag: String, _ stance: TriState) {
        if stance == .off { tagDefaults.removeValue(forKey: tag) }
        else { tagDefaults[tag] = stance }
        persistPrivacySensitive()
    }

    /// Load hidden-tag state from the keychain, migrating the old plaintext
    /// UserDefaults list the first time.
    private func loadPrivateSettings() {
        let legacyHidden = UserDefaults.standard.stringArray(forKey: hiddenTagsKey) ?? []
        let secret = PrivateSettings.load() ?? PrivateSettings()
        hiddenTags = Set(secret.hiddenTags).union(legacyHidden)
        knownTags.formUnion(secret.knownTags)
        let savedIDs = Set(savedQueries.map(\.id))
        savedQueries += (secret.savedQueries ?? []).filter { !savedIDs.contains($0.id) }
        for (tag, raw) in secret.tagDefaults {
            if let stance = TriState(rawValue: raw) {
                tagDefaults[tag] = stance
            }
        }
        if !legacyHidden.isEmpty {
            UserDefaults.standard.removeObject(forKey: hiddenTagsKey)
        }
        // Older builds kept every saved query in the plist, hidden tags included.
        let plistNamesHidden = (secret.savedQueries ?? []).count
            < savedQueries.filter { isPrivateQuery($0) }.count
        if !legacyHidden.isEmpty || plistNamesHidden {
            persistPrivacySensitive()
        }
    }

    /// Split state that can name a hidden tag: hidden entries go to the
    /// keychain, UserDefaults keeps the rest, so its plist never lists them.
    private func persistPrivacySensitive() {
        let privateQueries = savedQueries.filter { isPrivateQuery($0) }
        PrivateSettings(hiddenTags: Array(hiddenTags),
                        tagDefaults: tagDefaults.filter { isHiddenTag($0.key) }.mapValues(\.rawValue),
                        knownTags: knownTags.filter { isHiddenTag($0) },
                        savedQueries: privateQueries.isEmpty ? nil : privateQueries).save()
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(savedQueries.filter { !isPrivateQuery($0) }) {
            defaults.set(data, forKey: savedQueriesKey)
        }
        defaults.set(Array(knownTags.filter { !isHiddenTag($0) }), forKey: "knownTags")
        defaults.set(tagDefaults.filter { !isHiddenTag($0.key) }.mapValues { $0.rawValue },
                     forKey: tagDefaultsKey)
        defaults.set(tagOrder.filter { !isHiddenTag($0) }, forKey: "tagOrder")
    }

    // MARK: - Passcode / reveal

    /// A passcode set before 0.4 still sits in UserDefaults as a plain SHA256;
    /// it moves to the keychain as PBKDF2 on its first successful use.
    private var hasLegacyPasscode: Bool { UserDefaults.standard.string(forKey: passHashKey) != nil }

    var hasPasscode: Bool { Passcode.isSet || hasLegacyPasscode }

    /// Reveal must go through Touch ID / the login password: chosen by the
    /// user, or forced when a vault exists and no passcode guards it.
    var revealNeedsDeviceAuth: Bool { useDeviceAuth || (vaultEnabled && !hasPasscode) }

    /// Changing privacy settings needs the same authority as revealing.
    var canEditPrivacy: Bool { revealed || (!hasPasscode && !vaultEnabled) }

    func setPasscode(_ code: String) {
        guard !code.isEmpty else { return }
        Passcode.set(code)
        clearLegacyPasscode()
    }

    func removePasscode() {
        Passcode.remove()
        clearLegacyPasscode()
    }

    func verifyPasscode(_ code: String) -> Bool {
        if Passcode.isSet {
            return Passcode.verify(code)
        }
        guard let salt = UserDefaults.standard.string(forKey: passSaltKey),
              let hash = UserDefaults.standard.string(forKey: passHashKey) else { return true }
        guard Self.legacyHash(code, salt: salt) == hash else { return false }
        setPasscode(code)   // upgrade in place
        return true
    }

    private func clearLegacyPasscode() {
        UserDefaults.standard.removeObject(forKey: passSaltKey)
        UserDefaults.standard.removeObject(forKey: passHashKey)
    }

    private static func legacyHash(_ code: String, salt: String) -> String {
        SHA256.hash(data: Data((salt + code).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Reveal with the passcode. Returns false when the passcode is wrong, or
    /// when there is none and device auth is required instead.
    @discardableResult
    func reveal(_ code: String = "") -> Bool {
        if hasPasscode {
            guard verifyPasscode(code) else { return false }
        } else if revealNeedsDeviceAuth {
            return false
        }
        unlock()
        return true
    }

    func revealWithDeviceAuth() {
        Task {
            guard await DeviceAuth.authenticate(reason: "reveal hidden tags") else { return }
            unlock()
        }
    }

    /// Open the vault with the recovery key (keychain entry lost). On success
    /// the key goes back into the keychain and hidden tags are revealed.
    func revealWithRecoveryKey(_ input: String) {
        let key = VaultDisk.normalizeKey(input)
        let epoch = lockEpoch
        attachVault(key: key) { [weak self] ok in
            guard let self, ok else { return }
            VaultDisk.storeKey(key)
            self.vaultKeyMissing = false
            self.vaultError = nil
            self.finishReveal(ifStill: epoch)
        }
    }

    /// The vault key, for the user to write down. Only while revealed.
    func recoveryKey() -> String? {
        revealed ? VaultDisk.storedKey() : nil
    }

    private func unlock() {
        guard !revealed else { return }
        let epoch = lockEpoch
        guard vaultEnabled else {
            finishReveal(ifStill: epoch)
            return
        }
        guard let key = VaultDisk.storedKey() else {
            vaultKeyMissing = true
            return
        }
        attachVault(key: key) { [weak self] ok in
            if ok {
                self?.finishReveal(ifStill: epoch)
            }
        }
    }

    private func finishReveal(ifStill epoch: Int) {
        guard epoch == lockEpoch else {
            // Locked while the vault was opening: close it again.
            dropVaultItems()
            detachVaultIfIdle()
            return
        }
        revealed = true
        applyVisibility()
        reconcileVault()   // pull out anything unhidden while it was locked
        if pluginsInVault {
            warmUpVaultPlugins()
            rerunPluginQueries()   // hidden hits join in
        }
    }

    func lock() {
        lockEpoch += 1
        guard revealed else { return }
        revealed = false
        exploreInVault = false
        endVaultWork()
        // Even while a vault job keeps the image attached: no plugin keeps
        // reading hidden files past the lock, nor starts on an older partition.
        let doomed = VaultRuns.close()
        Task.detached(priority: .userInitiated) {
            VaultRuns.kill(doomed)
        }
        clearSuggestions()   // chips may name hidden tags
        // Undo steps name tags and capture vault paths.
        undoStack.removeAll()
        redoStack.removeAll()
        updateUndoFlags()
        dropVaultItems()
        let purgeAll = purgeAllThumbnailsOnLock
        if purgeAll {
            ThumbnailCache.shared.removeAll()
        } else {
            ThumbnailCache.shared.removeVaultThumbnails()
        }
        applyVisibility()
        if pluginsInVault {
            rerunPluginQueries()   // hidden hits leave
        }
        detachVaultIfIdle()
        if vaultEnabled {
            // The preview pane and Quick Look panel render through QuickLook.
            Task.detached(priority: .utility) {
                if purgeAll {
                    QuickLookCache.reset()
                } else {
                    QuickLookCache.resetIfVaultFilesPreviewed()
                }
            }
        }
    }

    private func startAutoLock() {
        autoLock = AutoLock(idleMinutes: autoLockMinutes) { [weak self] in self?.lock() }
        // A crash while revealed can leave the vault attached; launch is locked.
        if VaultDisk.isAttached {
            detachVaultIfIdle()
        }
    }

    // MARK: - Vault

    private func isVaultItem(_ item: FileItem) -> Bool { VaultDisk.contains(item.id) }

    /// Attach off-main and fold the vault's files into the catalog.
    private func attachVault(key: String, then done: @escaping @MainActor (Bool) -> Void) {
        guard !vaultBusy else {
            done(false)
            return
        }
        vaultBusy = true
        vaultStatus = "Unlocking vault…"
        Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<[FileItem], Error>
            do {
                result = .success(try await VaultDisk.inOrder { () throws -> [FileItem] in
                    try VaultDisk.attach(key: key)
                    return VaultDisk.scanFiles().map { FileItem.load($0) }
                })
            } catch {
                result = .failure(error)
            }
            await MainActor.run {
                guard let self else { return }
                self.vaultBusy = false
                self.vaultStatus = nil
                switch result {
                case .success(let items):
                    self.vaultError = nil
                    self.vaultItems = items
                    self.allItems.removeAll { self.isVaultItem($0) }
                    self.allItems += items
                    done(true)
                case .failure(let error):
                    self.vaultError = "Couldn't open the vault: \(error.localizedDescription)"
                    done(false)
                }
            }
        }
    }

    /// Forget every vault file (the image is about to detach).
    private func dropVaultItems() {
        let ids = Set(vaultItems.map(\.id))
        vaultItems = []
        allItems.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
        for id in ids {
            searchExtras.removeValue(forKey: id)
        }
    }

    private func detachVaultIfIdle() {
        guard !vaultBusy else { return }   // the running job detaches when it ends
        VaultDisk.serially {
            VaultDisk.detach()
        }
    }

    /// Create the vault and move every hidden file into it. `done` receives the
    /// recovery key to show the user once, or nil on failure.
    func createVault(_ done: @escaping @MainActor (String?) -> Void) {
        guard !vaultEnabled, !vaultBusy, canEditPrivacy else {
            done(nil)
            return
        }
        let key = VaultDisk.generateKey()
        guard VaultDisk.storeKey(key) else {
            vaultError = "Couldn't save the vault key to the keychain."
            done(nil)
            return
        }
        vaultBusy = true
        vaultStatus = "Creating vault…"
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try VaultDisk.create(key: key) }
            await MainActor.run {
                guard let self else { return }
                self.vaultBusy = false
                self.vaultStatus = nil
                switch result {
                case .success:
                    self.vaultEnabled = true
                    self.vaultError = nil
                    done(key)
                    if self.revealed {
                        self.attachVault(key: key) { ok in
                            if ok {
                                self.reconcileVault()
                            }
                        }
                    } else {
                        self.reconcileVault()
                    }
                case .failure(let error):
                    VaultDisk.deleteKey()
                    self.vaultError = "Couldn't create the vault: \(error.localizedDescription)"
                    done(nil)
                }
            }
        }
    }

    /// Keep "hidden ⇔ in the vault": files carrying a hidden tag move in, and
    /// vault files that no longer carry one move back to where they came from.
    /// Runs off-main with progress; attaches the vault briefly when locked.
    private func reconcileVault() {
        onPrivacyChange?()
        guard vaultEnabled else { return }
        guard !vaultBusy else {
            vaultNeedsReconcile = true
            return
        }
        var seen = Set<String>()
        let incoming = (allItems + queueItems).filter {
            !isVaultItem($0) && itemHidden($0) && !vaultFailedPaths.contains($0.id)
                && seen.insert($0.id).inserted
        }
        let outgoing = revealed ? vaultItems.filter { !itemHidden($0) && !vaultFailedPaths.contains($0.id) } : []
        guard !incoming.isEmpty || !outgoing.isEmpty else { return }
        guard let key = VaultDisk.storedKey() else {
            vaultKeyMissing = true
            return
        }
        vaultBusy = true
        let total = incoming.count + outgoing.count
        vaultStatus = "Securing 0/\(total)…"
        let ins = incoming.map(\.url), outs = outgoing.map(\.url)
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = VaultMover.run(key: key, into: ins, outOf: outs) { done in
                if done % 10 == 0 || done == total {
                    Task { @MainActor in self?.vaultStatus = "Securing \(done)/\(total)…" }
                }
            }
            await MainActor.run { self?.finishVaultMoves(outcome) }
        }
    }

    private func finishVaultMoves(_ outcome: VaultMoveOutcome) {
        vaultBusy = false
        vaultStatus = nil
        vaultFailedPaths.formUnion(outcome.failed)
        if let error = outcome.error {
            vaultError = error
        }
        let movedIn = Set(outcome.movedIn.map(\.from.path))
        let movedOut = Set(outcome.movedOut.map(\.from.path))
        let gone = movedIn.union(movedOut)
        remapSeeds(Dictionary((outcome.movedIn + outcome.movedOut).map { ($0.from.path, $0.to.path) },
                              uniquingKeysWith: { first, _ in first }))
        allItems.removeAll { gone.contains($0.id) }
        queueItems.removeAll { movedIn.contains($0.id) }
        vaultItems.removeAll { movedOut.contains($0.id) }
        searchHits = searchHits?.filter { !movedIn.contains($0.path) }
        for id in gone {
            searchExtras.removeValue(forKey: id)
        }
        if revealed {
            let arrived = outcome.movedIn.map { FileItem.load($0.to) }
            vaultItems += arrived
            allItems += arrived
            var newSelection = selection
            for m in outcome.movedIn where newSelection.remove(m.from.path) != nil {
                newSelection.insert(m.to.path)
            }
            selection = newSelection
        } else {
            selection.subtract(movedIn)
        }
        selection.subtract(movedOut)
        if !gone.isEmpty {
            // Recorded undo steps point at the old paths.
            undoStack.removeAll()
            redoStack.removeAll()
            updateUndoFlags()
        }
        readd(outcome.movedOut.map(\.to))   // back in the catalog before Spotlight notices
        saveCache()
        if !movedIn.isEmpty {
            // Plugins forget a file only on a full sync after it leaves the disk.
            // The corpus signature excludes hidden files, so it didn't change: force it.
            lastWarmedSig = ""
            lastSearchWarmedSig = ""
            warmUpPlugins()
        }
        if !revealed {
            detachVaultIfIdle()
        } else if !gone.isEmpty {
            warmUpVaultPlugins()
        }
        if vaultNeedsReconcile {
            vaultNeedsReconcile = false
            reconcileVault()
        }
    }

    /// Bytes the vault image takes on disk vs what its files use. Off-main.
    func vaultUsage() async -> VaultDisk.Usage? {
        guard revealed, vaultEnabled else { return nil }
        return await Task.detached(priority: .utility) { VaultDisk.usage() }.value
    }

    /// Rebuild the image to give freed space back to the disk.
    func reclaimVaultSpace(_ done: @escaping @MainActor () -> Void) {
        guard revealed, vaultEnabled, !vaultBusy, let key = VaultDisk.storedKey() else {
            done()
            return
        }
        vaultBusy = true
        vaultRebuilding = true
        vaultStatus = "Reclaiming space…"
        endVaultWork()   // the rebuild kills vault runs; whatever they did is redone after
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try VaultDisk.rebuild(key: key) }
            await MainActor.run {
                guard let self else { return }
                self.vaultBusy = false
                self.vaultRebuilding = false
                self.vaultStatus = nil
                if case .failure(let error) = result {
                    self.vaultError = "Couldn't reclaim space: \(error.localizedDescription)"
                }
                if !self.revealed {
                    self.detachVaultIfIdle()
                } else {
                    self.onPrivacyChange?()   // Explore writes what it held back
                    self.warmUpVaultPlugins()
                }
                done()
            }
        }
    }

    /// Move every vault file back to its original place, then delete the
    /// image and its key. Hidden tags stay hidden (UI filter only again).
    func removeVault() {
        guard revealed, vaultEnabled, !vaultBusy, let key = VaultDisk.storedKey() else { return }
        vaultBusy = true
        let outs = vaultItems.map(\.url)
        let total = outs.count
        vaultStatus = "Restoring 0/\(total)…"
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = VaultMover.run(key: key, into: [], outOf: outs) { done in
                if done % 10 == 0 || done == total {
                    Task { @MainActor in self?.vaultStatus = "Restoring \(done)/\(total)…" }
                }
            }
            let emptied = outcome.failed.isEmpty && VaultDisk.scanFiles().isEmpty
            if emptied {
                VaultDisk.destroy()
            }
            await MainActor.run {
                guard let self else { return }
                if emptied {
                    self.vaultEnabled = false
                    // A new vault starts opted out again.
                    self.exploreInVault = false
                    self.endVaultWork()
                    self.pluginsInVault = false
                    UserDefaults.standard.set(false, forKey: "pluginsInVault")
                } else {
                    outcome.error.map { self.vaultError = "Some files couldn't be restored: \($0)" }
                }
                self.finishVaultMoves(outcome)
            }
        }
    }

    func popSet() {
        editQuery("Remove Circle") {
            let gi = activeGroupIndex
            guard !groups[gi].sets.isEmpty else { return }
            mutateSets(in: gi) { $0.removeLast() }
        }
    }

    /// Apply a change to one diagram's sets, remapping its painted regions so
    /// overlaps survive adding/removing circles.
    private func mutateSets(in gi: Int, _ change: (inout [String]) -> Void) {
        let old = groups[gi].sets
        var new = old
        change(&new)
        groups[gi].sets = new
        groups[gi].regions = Self.remapRegions(groups[gi].regions, from: old, to: new)
        refreshResults()
    }

    /// Remap region bitmasks across a change in the ordered set list.
    /// Appending a set splits each region into with/without the new bit;
    /// removing a set drops its bit and compresses the higher bits.
    static func remapRegions(_ regions: Set<Int>, from old: [String], to new: [String]) -> Set<Int> {
        guard !regions.isEmpty else { return [] }
        var masks = regions
        // Removals: process old tags missing from new, highest bit first.
        let removed = old.enumerated().filter { !new.contains($0.element) }.map(\.offset).sorted(by: >)
        for bit in removed {
            var next = Set<Int>()
            for m in masks {
                let low = m & ((1 << bit) - 1)
                let high = (m >> (bit + 1)) << bit
                let compressed = high | low
                if compressed != 0 { next.insert(compressed) }
            }
            masks = next
        }
        // Additions: each surviving mask splits into with/without the new bit.
        let survivors = old.filter { new.contains($0) }
        let added = new.enumerated().filter { !survivors.contains($0.element) }
        for (bit, _) in added {
            var next = Set<Int>()
            for m in masks {
                // re-seat existing bits around the inserted position
                let low = m & ((1 << bit) - 1)
                let high = (m >> bit) << (bit + 1)
                let seated = high | low
                next.insert(seated)
                next.insert(seated | (1 << bit))
            }
            masks = next
        }
        return masks
    }

    /// Region counts for the Venn: membership bitmask -> item count.
    func vennData(_ tags: [String]) -> (totals: [Int], regions: [Int: Int]) {
        var regions: [Int: Int] = [:]
        for item in visibleItems {
            let mask = membershipMask(of: item, over: tags)
            if mask != 0 { regions[mask, default: 0] += 1 }
        }
        let totals = tags.map { tag in
            tag.hasPrefix("@") && !QuerySet(tag).isTag
                ? visibleItems.filter { hasTag($0, tag) }.count
                : tagCounts[tag] ?? 0
        }
        return (totals, regions)
    }

    // MARK: - The single evaluator

    private func hasTag(_ item: FileItem, _ tag: String) -> Bool {
        if item.tagSet.contains(tag) { return true }
        if tag.hasPrefix("@") {
            switch QuerySet(tag) {
            case .tag:
                break
            case .kind(let kind):
                return item.kind == kind
            case .ext(let ext):
                return item.ext == ext
            case .year(let year):
                return item.year == year
            case .search, .similar:
                return setHits[tag]?.contains(item.id) ?? false
            }
        }
        // A parent means everything beneath it, as its rolled-up count says.
        return item.tagSet.contains { $0.hasPrefix(tag + "/") }
    }

    /// Does a query set name this tag (itself, or as its parent)?
    private func covers(_ sets: [String], _ tag: String) -> Bool {
        sets.contains { $0 == tag || tag.hasPrefix($0 + "/") }
    }

    private func membershipMask(of item: FileItem, over tags: [String]) -> Int {
        var mask = 0
        for (i, t) in tags.enumerated() where hasTag(item, t) { mask |= (1 << i) }
        return mask
    }

    /// Evaluate THE query as sum-of-products over the diagrams: OR junctions
    /// split clauses, AND binds within a clause; an item passes when any
    /// clause passes and no exclude matches. Per diagram: painted regions
    /// gate the membership mask; otherwise the diagram's mode does.
    func refreshResults() {
        ensureSetHits()
        if mode == .remote {
            results = remoteItems
            return
        }
        if mode == .explore {
            results = resolvedExploreItems()
            return
        }
        if mode == .schema {
            results = resolvedSchemaItems()
            return
        }
        if mode == .queue {
            results = sortItems(filteredQueue())
            rebuildQueueSections()   // sections track the visible queue for free
            return
        }
        let predicate = queryPredicate()
        if let hits = searchHits {
            // Relevance order from the plugin, narrowed by the tag/type query
            // when one is active. Bypasses sortItems on purpose.
            results = rankedSearchResults(hits, predicate: predicate)
            return
        }
        guard let predicate else { results = []; return }
        results = sortItems(visibleItems.filter(predicate))
        writeVennDump()
    }

    /// THE query as a filter closure; nil when nothing is selected (nothing
    /// selected → nothing shown).
    private func queryPredicate() -> ((FileItem) -> Bool)? {
        let activeGroups = groups.filter { !$0.sets.isEmpty }
        let exc = activeExcludes
        let kindFilter = kindFilter, extFilter = extFilter
        let hasTypeFilter = !kindFilter.isEmpty || !extFilter.isEmpty
        guard !activeGroups.isEmpty || !exc.isEmpty || hasTypeFilter else { return nil }

        // Split into OR-separated clauses of AND-joined diagrams.
        var clauses: [[VennGroup]] = []
        for g in activeGroups {
            if clauses.isEmpty || g.op == .or { clauses.append([g]) }
            else { clauses[clauses.count - 1].append(g) }
        }

        // Exact = this diagram's sets and no tag the query doesn't name, so an
        // Exact diagram still combines with the others.
        let named = querySets.filter { QuerySet($0).isTag }
        func passes(_ item: FileItem, _ g: VennGroup) -> Bool {
            let mask = membershipMask(of: item, over: g.sets)
            if !g.regions.isEmpty { return g.regions.contains(mask) }
            switch g.mode {
            case .all:  return mask == (1 << g.sets.count) - 1
            case .any:  return mask != 0
            case .only:
                return mask == (1 << g.sets.count) - 1
                    && item.tags.allSatisfy { self.covers(named, $0) }
            }
        }

        return { item in
            if !clauses.isEmpty {
                let anyClause = clauses.contains { clause in
                    clause.allSatisfy { passes(item, $0) }
                }
                if !anyClause { return false }
            }
            for e in exc where self.hasTag(item, e) { return false }
            if !kindFilter.isEmpty && !kindFilter.contains(item.kind) { return false }
            if !extFilter.isEmpty && !extFilter.contains(item.ext) { return false }
            return true
        }
    }

    /// Each hit resolved to its catalog item (so the hidden-tag lock applies)
    /// or to the on-demand extra for an untagged file, in score order. Untagged
    /// extras fail any tag clause naturally; type filters still apply.
    private func rankedSearchResults(_ hits: [SearchHit],
                                     predicate: ((FileItem) -> Bool)?) -> [FileItem] {
        var visible: [String: FileItem] = [:]
        visible.reserveCapacity(visibleItems.count)
        for it in visibleItems { visible[it.id] = it }
        let catalog = Set(allItems.map(\.id))
        let locked = !revealed && !hiddenTags.isEmpty
        var out: [FileItem] = []
        out.reserveCapacity(hits.count)
        for h in hits {
            let item: FileItem?
            if catalog.contains(h.path) {
                item = visible[h.path]
            } else if let extra = searchExtras[h.path] {
                item = locked && itemHidden(extra) ? nil : extra
            } else {
                item = nil
            }
            guard let item, predicate?(item) ?? true else { continue }
            out.append(item)
        }
        return out
    }

    /// Debug hook for the headless validator (scripts/validate-venn.swift):
    /// when launched with OVERLAP_VENN_DUMP=1, snapshot every non-empty diagram
    /// (tags/totals/regions/selection) to venn-dump.json on each refresh.
    private func writeVennDump() {
        guard ProcessInfo.processInfo.environment["OVERLAP_VENN_DUMP"] != nil else { return }
        // Debug output, written in plain text: never a hidden set.
        let diagrams: [VennDump.Diagram] = groups.filter { g in
            !g.sets.isEmpty && !g.sets.contains(where: isHiddenTag)
        }.map { g in
            let d = vennData(g.sets)
            return VennDump.Diagram(
                tags: g.sets, totals: d.totals,
                regions: d.regions.map { VennDump.RegionCount(mask: $0.key, count: $0.value) },
                selected: Array(g.regions))
        }
        guard !diagrams.isEmpty,
              let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let data = try? JSONEncoder().encode(VennDump(diagrams: diagrams)) else { return }
        let dir = base.appendingPathComponent("Overlap", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: dir.appendingPathComponent("venn-dump.json"))
    }

    // MARK: - Type filter

    func setKindFilter(_ kind: FileKind, _ on: Bool) {
        if on { kindFilter.insert(kind) } else { kindFilter.remove(kind) }
        refreshResults()
    }

    func setExtFilter(_ ext: String, _ on: Bool) {
        if on { extFilter.insert(ext) } else { extFilter.remove(ext) }
        refreshResults()
    }

    func clearTypeFilter() {
        kindFilter = []; extFilter = []
        refreshResults()
    }

    /// Counts per kind for the type-filter menu badges. `queue` counts the queue
    /// intake; otherwise the visible catalog pool.
    func kindCounts(queue: Bool = false) -> [FileKind: Int] {
        var counts: [FileKind: Int] = [:]
        for item in (queue ? queueItems : visibleItems) { counts[item.kind, default: 0] += 1 }
        return counts
    }

    /// Counts per extension, most-common first.
    func extCounts(queue: Bool = false) -> [(ext: String, count: Int)] {
        var counts: [String: Int] = [:]
        for item in (queue ? queueItems : visibleItems) where !item.ext.isEmpty {
            counts[item.ext, default: 0] += 1
        }
        return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { ($0.key, $0.value) }
    }

    private func refreshVisible() {
        refreshResults()   // refreshResults handles queue mode itself
    }

    // MARK: - Sorting

    func sortItems(_ items: [FileItem]) -> [FileItem] {
        let sorted: [FileItem]
        switch sortKey {
        case .name:
            sorted = items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .type:
            sorted = items.sorted {
                $0.ext == $1.ext
                    ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
                    : $0.ext < $1.ext
            }
        case .dateModified:
            sorted = items.sorted { ($0.modDate ?? .distantPast) < ($1.modDate ?? .distantPast) }
        case .dateCreated:
            sorted = items.sorted { ($0.createdDate ?? .distantPast) < ($1.createdDate ?? .distantPast) }
        case .size:
            sorted = items.sorted { ($0.size ?? 0) < ($1.size ?? 0) }
        }
        return sortAscending ? sorted : sorted.reversed()
    }

    func setSortKey(_ key: SortKey) {
        sortKey = key
        UserDefaults.standard.set(key.rawValue, forKey: "sortKey")
        refreshVisible()
    }

    func setSortAscending(_ asc: Bool) {
        sortAscending = asc
        UserDefaults.standard.set(asc, forKey: "sortAscending")
        refreshVisible()
    }

    // MARK: - Undo infrastructure

    private struct QuerySnapshot: Equatable {
        var groups: [VennGroup]
        var activeGroupID: UUID
        var excludes: Set<String>
    }

    private var querySnapshot: QuerySnapshot {
        QuerySnapshot(groups: groups, activeGroupID: activeGroupID, excludes: queryExcludes)
    }

    private func restoreQuery(_ snapshot: QuerySnapshot) {
        groups = snapshot.groups
        activeGroupID = snapshot.activeGroupID
        queryExcludes = snapshot.excludes
        refreshResults()
    }

    private func withoutUndo(_ body: () -> Void) {
        let paused = recordingPaused
        recordingPaused = true
        body()
        recordingPaused = paused
    }

    /// Run a query edit as one undo step; an edit that changed nothing leaves
    /// no step behind.
    private func editQuery(_ name: String, _ change: () -> Void) {
        let before = querySnapshot
        change()
        let after = querySnapshot
        guard after != before else {
            return
        }
        push(name,
             undo: { [weak self] in self?.restoreQuery(before) },
             redo: { [weak self] in self?.restoreQuery(after) })
    }

    private func push(_ name: String, undo: @escaping () -> Void, redo: @escaping () -> Void) {
        // An undo that replays query edits mustn't record them again.
        guard !recordingPaused else {
            return
        }
        undoStack.append(UndoStep(name: name, undo: undo, redo: redo))
        redoStack.removeAll()
        updateUndoFlags()
    }

    private func updateUndoFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    var undoName: String? { undoStack.last?.name }
    var redoName: String? { redoStack.last?.name }

    func performUndo() {
        guard let step = undoStack.popLast() else { return }
        withoutUndo { step.undo() }
        redoStack.append(step)
        updateUndoFlags()
    }

    func performRedo() {
        guard let step = redoStack.popLast() else { return }
        withoutUndo { step.redo() }
        undoStack.append(step)
        updateUndoFlags()
    }

    // MARK: - Low-level (non-registering) mutations

    private func syncTags(for urls: [URL]) {
        let ids = Set(urls.map { $0.path })
        for i in allItems.indices where ids.contains(allItems[i].id) {
            allItems[i] = FileItem.reload(allItems[i].url)
        }
        for i in queueItems.indices where ids.contains(queueItems[i].id) {
            queueItems[i] = FileItem.reload(queueItems[i].url)
        }
        for id in ids where searchExtras[id] != nil {
            searchExtras[id] = FileItem.reload(URL(fileURLWithPath: id))
        }
        for i in vaultItems.indices where ids.contains(vaultItems[i].id) {
            vaultItems[i] = FileItem.reload(vaultItems[i].url)
        }
        recomputeCounts()
        refreshVisible()
        reconcileVault()   // gaining or losing a hidden tag moves the file
    }

    private func lowSetTag(_ tag: String, on urls: [URL], add: Bool) {
        if add { TagIO.addTag(tag, to: urls) } else { TagIO.removeTag(tag, from: urls) }
        syncTags(for: urls)
    }

    private func lowRename(_ from: String, to: String, urls: [URL]) {
        TagIO.renameTag(from, to: to, in: urls)
        syncTags(for: urls)
    }

    // MARK: - Public tag editing (registers undo)

    func addTag(_ tag: String, to urls: [URL]) {
        if urls.contains(where: isRemote) {
            Task {
                let files = await libraryURLs(for: urls, tagging: true)
                addTag(tag, to: files)
            }
            return
        }
        let changed = urls.filter { !TagIO.tags(of: $0).contains(tag) }
        guard !changed.isEmpty else { return }
        lowSetTag(tag, on: changed, add: true)
        push("Add “\(tag)”",
             undo: { [weak self] in self?.lowSetTag(tag, on: changed, add: false) },
             redo: { [weak self] in self?.lowSetTag(tag, on: changed, add: true) })
    }

    // MARK: - Tag suggestions (out-of-process plugins)

    /// The corpus similarity plugins (`wantsLibrary`) match against: the full
    /// tagged catalog (`allItems`) unioned with any tagged items in the current
    /// view/queue, deduped by path. Using `allItems` — not just what's visible —
    /// is what lets a fresh untagged queue match against the whole library; adding
    /// the visible tagged items lets queue items tagged this session inform the
    /// rest before Spotlight reindexes them into the catalog.
    ///
    /// Hidden files are left out even while revealed: plugins persist what
    /// they're sent (paths, tags, OCR text) in plaintext caches.
    var taggedLibrary: [FileItem] {
        var byPath: [String: FileItem] = [:]
        for it in allItems + visibleItems where !it.tags.isEmpty && pluginMaySee(it) {
            byPath[it.url.path] = it
        }
        return Array(byPath.values)
    }

    private func pluginMaySee(_ item: FileItem) -> Bool {
        !itemHidden(item) && !isVaultItem(item)
    }

    // MARK: - Vault partition (hidden files' own plugin indexes)

    /// Where the local ML plugins keep what they learn about hidden files: a
    /// cache inside the attached vault. Nil unless opted in and revealed.
    var vaultPartition: PluginPartition? {
        guard pluginsInVault, vaultEnabled, revealed, !vaultRebuilding, VaultDisk.isAttached else { return nil }
        return VaultDisk.pluginPartition
    }

    /// Turn the vault partition on or off. Off deletes what it learned.
    func setPluginsInVault(_ on: Bool) {
        guard on != pluginsInVault, vaultEnabled, canEditPrivacy, !vaultBusy else { return }
        pluginsInVault = on
        UserDefaults.standard.set(on, forKey: "pluginsInVault")
        endVaultWork()
        if on {
            // Queued behind any "off" still deleting, so the new index isn't
            // deleted under the warm-up.
            VaultDisk.serially {
                Task { @MainActor [weak self] in self?.warmUpVaultPlugins() }
            }
        } else {
            exploreInVault = false
            clearSuggestions()
            // Closing the gate voids every partition handed out before, so a
            // query already on its way can't launch into the vault afterwards.
            VaultDisk.serially {
                VaultRuns.closeAndKill()
                VaultDisk.clearAppData(keepingExplore: false)
                VaultRuns.reopen()
            }
        }
        rerunPluginQueries()
    }

    /// A "like X" seed follows X into (or out of) the vault: in it, the seed
    /// turns private with the file (stripped on lock, kept in the keychain)
    /// instead of naming X's old path in the open.
    private func remapSeeds(_ moves: [String: String]) {
        guard !moves.isEmpty else { return }
        if let images = similarTo, images.contains(where: { moves[$0.path] != nil }) {
            similarTo = images.map { URL(fileURLWithPath: moves[$0.path] ?? $0.path) }
        }
        for gi in groups.indices {
            groups[gi].sets = groups[gi].sets.map { QuerySet.remapSeeds($0, moves) }
        }
        queryExcludes = Set(queryExcludes.map { QuerySet.remapSeeds($0, moves) })
        let remapped = savedQueries.map { $0.remappingSeeds(moves) }
        if remapped.map(\.allTags) != savedQueries.map(\.allTags) {
            savedQueries = remapped
            persistSavedQueries()
        }
        NotificationCenter.default.post(name: .vaultSeedsMoved, object: self, userInfo: ["moves": moves])
        NotDuplicates.remap(moves)
        setHits = [:]
        if vaultPartition == nil {
            dropVaultSimilarSeeds()
        }
    }

    /// The group minus hidden tags and hidden seeds, for a manifest in the open.
    private func withoutHiddenSets(_ group: VennGroup) -> VennGroup {
        var out = group
        out.sets = group.sets.filter { !isHiddenTag($0) }
        out.regions = Self.remapRegions(group.regions, from: group.sets, to: out.sets)
        return out
    }

    /// Abandon vault work in flight: its results and progress no longer count.
    private func endVaultWork() {
        vaultGeneration += 1
        vaultWarmingUp = false
        vaultSuggestWarming = false
        vaultIndexProgress = nil
        lastVaultWarmedSig = ""
        lastVaultSentCorpusSig = ""
    }

    /// Images that may seed a Find Similar: library files, and vault files
    /// while the partition is open. A plugin embeds a source it hasn't indexed
    /// in memory only, so a hidden one can rank the library without staying in it.
    func similarSources(_ urls: [URL]) -> [URL] {
        let vaultOpen = vaultPartition != nil
        let known = Dictionary((allItems + queueItems + vaultItems).map { ($0.id, $0) },
                               uniquingKeysWith: { first, _ in first })
        return urls.filter { url in
            let item = known[url.path] ?? FileItem.load(url)
            return pluginMaySee(item) || (vaultOpen && isVaultItem(item))
        }
    }

    private func libraryItem(_ item: FileItem) -> LibraryItem {
        LibraryItem(path: item.url.path, kind: item.kind.rawValue, tags: item.tags, modDate: item.modDate)
    }

    /// Sync the vault partition over the hidden files: the suggest corpus,
    /// then the search index. On reveal, and whenever files move in or out.
    func warmUpVaultPlugins(force: Bool = false) {
        guard let vault = vaultPartition, !vaultWarmingUp else { return }
        let tagged = vaultItems.filter { !$0.tags.isEmpty }
        let sig = Self.corpusSignature(of: tagged, withDates: true)
        guard force || sig != lastVaultWarmedSig else { return }
        if vaultItems.isEmpty {
            // An empty library makes neither plugin forget anything: wipe it.
            VaultDisk.serially { VaultDisk.clearAppData(keepingExplore: true) }
            lastVaultWarmedSig = sig
            lastVaultSentCorpusSig = sig
            return
        }
        let generation = vaultGeneration
        vaultWarmingUp = true
        vaultSuggestWarming = true
        vaultIndexProgress = "Indexing hidden files…"
        let library = tagged.map(libraryItem)
        let images = vaultItems.filter { $0.kind == .image }.map(libraryItem)
        lastVaultSentCorpusSig = sig
        let known = Array(knownTags)
        let disabled = disabledPluginIDs, settings = pluginSettings
        let report: @Sendable (String) -> Void = { [weak self] line in
            Task { @MainActor in
                if self?.vaultGeneration == generation, self?.vaultWarmingUp == true {
                    self?.vaultIndexProgress = "Hidden files: \(line)"
                }
            }
        }
        Task.detached(priority: .utility) { [weak self] in
            let suggestSynced = await SuggestionEngine.sync(library: library, knownTags: known, kinds: [.image],
                                                            disabledIDs: disabled, pluginSettings: settings,
                                                            partition: vault, onProgress: report)
            let current = await MainActor.run { () -> Bool in
                guard let self, self.vaultGeneration == generation else { return false }
                self.vaultSuggestWarming = false
                if !suggestSynced {
                    self.lastVaultSentCorpusSig = ""   // the next suggest re-sends the corpus
                }
                self.autoSuggestSelection()
                return true
            }
            guard current else { return }
            let search = await SearchEngine.run(query: nil, library: images, disabledIDs: disabled,
                                                pluginSettings: settings, partition: vault, onProgress: report)
            let searchSynced = !search.ranPlugin || search.indexedCount != nil
            await MainActor.run {
                guard let self, self.vaultGeneration == generation else { return }
                self.vaultWarmingUp = false
                self.vaultIndexProgress = nil
                // A failed run (timeout, crash, refused) is retried next time.
                if suggestSynced && searchSynced {
                    self.lastVaultWarmedSig = sig
                }
                self.rerunPluginQueries()
                if suggestSynced && searchSynced {
                    self.warmUpVaultPlugins()   // files that moved meanwhile
                }
            }
        }
    }

    /// Hidden hits come and go with the vault partition: ask the plugins again.
    private func rerunPluginQueries() {
        if vaultPartition == nil {
            dropVaultSimilarSeeds()
        }
        setHitsGeneration += 1
        setHitsInFlight = []
        setHits = [:]
        if searchQuery != nil || similarTo != nil {
            searching = true
            startSearch(query: searchQuery, similarTo: similarTo?.map(\.path))
        } else {
            refreshResults()
        }
    }

    /// Without the vault partition, a hidden image may not seed a query: the
    /// library plugin would read it. Locking strips the circles too, through
    /// `reconcileHiddenInQuery`; this also covers turning the partition off.
    private func dropVaultSimilarSeeds() {
        if let images = similarTo, images.contains(where: { VaultDisk.contains($0.path) }) {
            clearSearch(refresh: false)
        }
        let seeded = { (raw: String) in QuerySet(raw).similarPaths.contains(where: VaultDisk.contains) }
        queryExcludes = queryExcludes.filter { !seeded($0) }
        for gi in groups.indices where groups[gi].sets.contains(where: seeded) {
            let old = groups[gi].sets
            groups[gi].sets = old.filter { !seeded($0) }
            groups[gi].regions = Self.remapRegions(groups[gi].regions, from: old, to: groups[gi].sets)
        }
    }

    /// Results seeded by hidden files: a Find Similar from a vault image, or
    /// hidden Explore. Whatever is made from them is private.
    var resultsFromHiddenSource: Bool {
        if mode == .explore {
            return exploreInVault
        }
        return similarTo?.contains { VaultDisk.contains($0.path) } ?? false
    }

    /// Explore over the hidden files only, with their own taste profile.
    func setExploreInVault(_ on: Bool) {
        guard on != exploreInVault, !on || vaultPartition != nil else { return }
        exploreInVault = on
    }

    /// Files an Explore batch may show in the current context.
    private func exploreMaySee(_ item: FileItem) -> Bool {
        exploreInVault ? isVaultItem(item) : pluginMaySee(item)
    }

    /// Which of these paths an Explore batch may show.
    func exploreAllows(_ paths: [String]) -> Set<String> {
        let known = Dictionary(allItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(paths.filter { path in
            exploreMaySee(known[path] ?? FileItem.load(URL(fileURLWithPath: path)))
        })
    }

    /// The vault files right now, for the hidden profile to drop what left.
    var vaultPaths: Set<String> { Set(vaultItems.map(\.id)) }

    // MARK: - Source plugins (external services)

    /// Which of `urls` may leave the machine: the same rule as the suggest
    /// plugins — never a hidden-tag file or a vault file, even while revealed.
    func shareableForSource(_ urls: [URL]) -> (allowed: [URL], dropped: Int) {
        let known = Dictionary((allItems + queueItems + vaultItems).map { ($0.id, $0) },
                               uniquingKeysWith: { first, _ in first })
        let allowed = urls.filter { url in
            pluginMaySee(known[url.path] ?? FileItem.load(url))
        }
        return (allowed, urls.count - allowed.count)
    }

    /// Catalog files carrying `tag`, outside the vault.
    func paths(taggedWith tag: String) -> [String] {
        allItems.filter { $0.tags.contains(tag) && !isVaultItem($0) }.map(\.id)
    }

    /// Fold files a source plugin created or retagged into the catalog now,
    /// rather than waiting for Spotlight to notice them.
    func adoptSourceFiles(_ urls: [URL], tags newTags: [String]) {
        guard !urls.isEmpty else {
            return
        }
        for tag in newTags where !knownTags.contains(tag) {
            addKnownTag(tag)
        }
        syncTags(for: urls)
        readd(urls)
    }

    /// Last corpus signature sent to the similarity plugins. Resets to "" each
    /// launch, so the first Suggest of a session always re-syncs the full library.
    private var lastSentCorpusSig = ""

    /// Cheap content signature of the tagged catalog: count + a fold of each item's
    /// path and tags. Changes whenever a file is tagged/untagged/renamed, so the
    /// suggestion path knows when to re-send the library vs let the plugin reuse its
    /// persisted copy. O(catalog) but no allocation/serialization — ~1ms for
    /// thousands. (path.hashValue is per-launch, which is why the first run re-syncs.)
    private func corpusSignature() -> String {
        Self.corpusSignature(of: allItems.filter(pluginMaySee))
    }

    /// `withDates`: an edited file counts as a change too.
    private static func corpusSignature(of corpus: [FileItem], withDates: Bool = false) -> String {
        var h: UInt64 = 14695981039346656037
        h = (h ^ UInt64(corpus.count)) &* 1099511628211
        if withDates {
            for it in corpus {
                h = (h ^ (it.modDate?.timeIntervalSince1970 ?? 0).bitPattern) &* 1099511628211
            }
        }
        for it in corpus {
            h = (h ^ UInt64(bitPattern: Int64(it.url.path.hashValue))) &* 1099511628211
            for t in it.tags { h = (h ^ UInt64(bitPattern: Int64(t.hashValue))) &* 1099511628211 }
        }
        return String(h)
    }

    func clearSuggestions() {
        autoSuggestTask?.cancel()
        suggestToken = UUID()
        suggestions = []
        suggesting = false
    }

    /// Debounced suggestion run for whatever is currently selected. Called on
    /// every selection change — the delay coalesces rapid arrow-key / drag
    /// selection into one plugin invocation, and the token guard in
    /// `suggestTags` supersedes anything still in flight.
    func autoSuggestSelection() {
        autoSuggestTask?.cancel()
        // Never run a selection suggest while a queue-wide run or index warm-up is
        // in flight: concurrent plugin processes would race the persistent indexes.
        guard !queueSuggesting, !warmingUp, !vaultSuggestWarming else { return }
        guard autoSuggestEnabled, mode != .remote else { clearSuggestions(); return }
        let items = results.filter { selection.contains($0.id) }
        guard !items.isEmpty else { clearSuggestions(); return }
        autoSuggestTask = Task { [weak self] in
            // Short debounce: enough to coalesce rapid arrow-key/drag selection into
            // one run, but low enough that a single deliberate click feels immediate
            // (the warm plugin itself is ~10ms). The token guard supersedes stragglers.
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard !Task.isCancelled else { return }
            self?.suggestTags(for: items)
        }
    }

    /// Drop one suggestion chip after the user applies it, leaving the rest so
    /// cluster-style suggestions can be worked through one group at a time.
    func consumeSuggestion(_ tag: String) {
        suggestions.removeAll { $0.tag == tag }
    }

    /// Shared plugin-run core for both the selection chips and the queue-wide
    /// grouped view: build the request, apply the corpus-signature library gating,
    /// run the engine off-main, deliver merged suggestions back on main.
    ///
    /// Note `lastSentCorpusSig` is shared by both callers on purpose: plugins
    /// persist their corpus index, so whichever path syncs the library first
    /// covers the other — the second caller correctly sends an empty library.
    private func runSuggestionEngine(items: [FileItem],
                                     onlyPlugin: String? = nil,
                                     onProgress: @escaping @Sendable (String) -> Void,
                                     completion: @escaping @MainActor ([TagSuggestion]) -> Void) {
        let vault = vaultPartition
        let hidden = vault == nil ? [] : items.filter(isVaultItem)
        let items = items.filter(pluginMaySee)
        guard !items.isEmpty || !hidden.isEmpty else {
            completion([])
            return
        }
        // Similarity plugins persist their own corpus index, so only re-send the
        // (potentially large) tagged library when it actually changed since the last
        // run — otherwise send nothing and let the plugin use its persisted copy.
        // This keeps a warm click from serializing + piping the whole catalog.
        let library: [LibraryItem]
        if items.isEmpty {
            library = []
        } else {
            let sig = corpusSignature()
            library = sig != lastSentCorpusSig ? taggedLibrary.map(libraryItem) : []
            lastSentCorpusSig = sig
        }
        // Hidden files ask the vault partition, which knows only hidden files
        // and may suggest hidden tags.
        let hiddenLibrary: [LibraryItem]
        if hidden.isEmpty {
            hiddenLibrary = []
        } else {
            let tagged = vaultItems.filter { !$0.tags.isEmpty }
            let sig = Self.corpusSignature(of: tagged, withDates: true)
            hiddenLibrary = sig != lastVaultSentCorpusSig ? tagged.map(libraryItem) : []
            lastVaultSentCorpusSig = sig
        }
        let files = items.map(requestFile), hiddenFiles = hidden.map(requestFile)
        let known = Array(knownTags.filter { !isHiddenTag($0) })
        let allKnown = Array(knownTags)
        let kinds = Set(items.map(\.kind)), hiddenKinds = Set(hidden.map(\.kind))
        let settings = pluginSettings
        let disabled = onlyPlugin.map { only in   // restrict this run to a single source
            disabledPluginIDs.union(PluginRegistry.discover().map(\.id).filter { $0 != only })
        } ?? disabledPluginIDs

        Task.detached(priority: .userInitiated) {
            async let visible = files.isEmpty ? [] : SuggestionEngine.run(
                files: files, library: library, knownTags: known, kinds: kinds,
                disabledIDs: disabled, pluginSettings: settings, onProgress: onProgress)
            async let secret = hiddenFiles.isEmpty ? [] : SuggestionEngine.run(
                files: hiddenFiles, library: hiddenLibrary, knownTags: allKnown, kinds: hiddenKinds,
                disabledIDs: disabled, pluginSettings: settings, partition: vault ?? .library,
                onProgress: onProgress)
            // Face clusters are numbered per index: "Person 1" here and there
            // are different people, so the hidden handles never merge.
            let hiddenGroups = await secret.map { s -> TagSuggestion in
                guard s.isGroup else { return s }
                return TagSuggestion(tag: s.tag + " (hidden)", confidence: s.confidence, source: s.source,
                                     paths: s.paths, isGroup: true)
            }
            let merged = SuggestionEngine.merge(await visible, hiddenGroups)
            await MainActor.run { completion(merged) }
        }
    }

    private func requestFile(_ item: FileItem) -> RequestFile {
        RequestFile(path: item.url.path, kind: item.kind.rawValue, ext: item.ext, tags: item.tags,
                    size: item.size, modDate: item.modDate, createdDate: item.createdDate)
    }

    /// Run the suggestion plugins on `items` and publish the merged results,
    /// dropping tags already on the whole selection. A newer call supersedes an
    /// in-flight one (token guard) so stale results can't land.
    func suggestTags(for items: [FileItem]) {
        guard !items.isEmpty else { clearSuggestions(); return }
        let token = UUID()
        suggestToken = token
        suggestions = []
        suggesting = true
        suggestProgress = nil

        let applied = items.reduce(into: Set<String>()) { $0.formUnion($1.tagSet) }
        runSuggestionEngine(items: items, onProgress: { [weak self] line in
            Task { @MainActor in
                guard let self, self.suggestToken == token else { return }
                self.suggestProgress = line
            }
        }, completion: { [weak self] merged in
            guard let self, self.suggestToken == token else { return }
            self.suggestions = merged.filter { !applied.contains($0.tag) }
            self.suggesting = false
            self.suggestProgress = nil
        })
    }

    // MARK: Queue-wide suggestion grouping

    /// Run the plugins over the ENTIRE queue and publish `queueSuggestions` +
    /// the derived `queueSections`. Powers the "group by suggestions" view.
    func suggestQueue() {
        guard !warmingUp else { return }   // warm-up completion re-triggers this
        let items = queueItems.filter { $0.kind != .folder }
        guard !items.isEmpty else {
            queueSuggestions = []; queueSections = []; return
        }
        let token = UUID()
        queueSuggestToken = token
        queueSuggesting = true
        queueSuggestProgress = nil

        runSuggestionEngine(items: items, onlyPlugin: groupPluginID, onProgress: { [weak self] line in
            Task { @MainActor in
                guard let self, self.queueSuggestToken == token else { return }
                self.queueSuggestProgress = line
            }
        }, completion: { [weak self] merged in
            guard let self, self.queueSuggestToken == token else { return }
            self.queueSuggestions = merged
            self.queueSuggesting = false
            self.queueSuggestProgress = nil
            self.rebuildQueueSections()
            if self.warmUpAgain {
                self.warmUpAgain = false
                self.warmUpPlugins(force: true)
            }
        })
    }

    /// Section order from the previous rebuild, so applying/tagging doesn't
    /// reshuffle groups under the user's scroll position.
    private var queueSectionOrder: [String: Int] = [:]

    /// Derive the sectioned view from `queueSuggestions` ∩ visible `results`.
    /// Each file appears in EXACTLY ONE section — its best-ranked suggestion —
    /// so selection never highlights ghosts in other groups and applying a tag
    /// can't shift unrelated sections. Section order is sticky across rebuilds
    /// (new sections rank by faces-first/size/confidence and append after known
    /// ones); trailing leftover section holds files nothing claimed.
    func rebuildQueueSections() {
        guard queueGrouping, mode == .queue, !queueSuggestions.isEmpty else {
            queueSections = []
            queueSectionOrder = [:]
            return
        }
        // Candidate members per suggestion (visible + not already carrying it).
        var candidates: [(s: TagSuggestion, members: [FileItem])] = []
        for s in queueSuggestions {
            let members = results.filter { s.paths.contains($0.id) && !$0.tagSet.contains(s.tag) }
            if !members.isEmpty { candidates.append((s, members)) }
        }
        // Rank: previously-seen sections keep their order; new ones sort by
        // faces-first, then size, then confidence, and follow the known ones.
        candidates.sort { a, b in
            let (oa, ob) = (queueSectionOrder[a.s.tag], queueSectionOrder[b.s.tag])
            switch (oa, ob) {
            case let (x?, y?): return x < y
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none):
                if a.s.isGroup != b.s.isGroup { return a.s.isGroup }
                if a.members.count != b.members.count { return a.members.count > b.members.count }
                return a.s.confidence > b.s.confidence
            }
        }
        // Exclusive assignment: first (best-ranked) section to claim a file wins.
        var claimed = Set<String>()
        var sections: [SuggestionSection] = []
        for c in candidates {
            let mine = c.members.filter { !claimed.contains($0.id) }
            guard !mine.isEmpty else { continue }
            claimed.formUnion(mine.map(\.id))
            sections.append(SuggestionSection(suggestion: c.s, items: mine))
        }
        let leftover = results.filter { !claimed.contains($0.id) }
        if !leftover.isEmpty {
            sections.append(SuggestionSection(suggestion: nil, items: leftover))
        }
        queueSections = sections
        queueSectionOrder = Dictionary(uniqueKeysWithValues:
            sections.compactMap { $0.suggestion.map(\.tag) }.enumerated().map { ($1, $0) })
    }

    /// Drop one queue-wide suggestion (after Apply All) and rebuild sections.
    func consumeQueueSuggestion(_ tag: String) {
        queueSuggestions.removeAll { $0.tag == tag }
        rebuildQueueSections()
    }

    /// Toggle the grouped view; entering it with no suggestions kicks off a run
    /// (unless one is already in flight — its completion will build the sections).
    func setQueueGrouping(_ on: Bool) {
        queueGrouping = on
        UserDefaults.standard.set(on, forKey: "queueGrouping")
        if on && queueSuggestions.isEmpty {
            if !queueSuggesting { suggestQueue() }
        } else {
            rebuildQueueSections()
        }
    }

    /// Declared defaults overlaid with the user's stored tweaks; nil when the
    /// plugin declares no settings (host then omits `settings` from the request).
    nonisolated static func effectiveSettings(for plugin: DiscoveredPlugin,
                                              stored: [String: [String: SettingValue]]) -> [String: SettingValue]? {
        guard let schema = plugin.manifest.settings, !schema.isEmpty else { return nil }
        var merged: [String: SettingValue] = [:]
        for s in schema { merged[s.key] = s.defaultValue }
        for (k, v) in stored[plugin.id] ?? [:] where merged[k] != nil { merged[k] = v }
        return merged
    }

    /// Set one plugin setting and re-suggest everything live — tuning has
    /// immediate, visible effect.
    func setPluginSetting(_ pluginID: String, key: String, value: SettingValue) {
        pluginSettings[pluginID, default: [:]][key] = value
        persistPluginSettings()
        resuggestAfterSettingsChange()
    }

    func resetPluginSettings(_ pluginID: String) {
        pluginSettings.removeValue(forKey: pluginID)
        persistPluginSettings()
        resuggestAfterSettingsChange()
    }

    private func persistPluginSettings() {
        if let d = try? JSONEncoder().encode(pluginSettings) {
            UserDefaults.standard.set(d, forKey: "pluginSettings")
        }
    }

    private func resuggestAfterSettingsChange() {
        clearSuggestions()
        queueSuggestions = []
        rebuildQueueSections()
        autoSuggestSelection()
        if mode == .queue && queueGrouping { suggestQueue() }
    }

    /// Kick a background index warm-up (no target files — plugins just sync their
    /// persistent indexes over the library). Skipped when the corpus hasn't
    /// changed since the last warm-up, unless forced from the Plugins menu.
    func warmUpPlugins(force: Bool = false) {
        guard !warmingUp, !queueSuggesting else {
            // A file just moved into the vault must leave the library index:
            // run again once this one is done, whatever its signature says.
            warmUpAgain = warmUpAgain || force || lastWarmedSig.isEmpty
            return
        }
        let sig = corpusSignature()
        guard force || sig != lastWarmedSig else { warmUpSearchIndex(); return }
        warmingUp = true
        warmupProgress = nil
        let library = taggedLibrary.map { LibraryItem(path: $0.url.path, kind: $0.kind.rawValue,
                                                      tags: $0.tags, modDate: $0.modDate) }
        lastSentCorpusSig = sig   // this run delivers the corpus; later runs send []
        let known = Array(knownTags.filter { !isHiddenTag($0) })
        let disabled = disabledPluginIDs
        let settings = pluginSettings
        Task.detached(priority: .utility) {
            _ = await SuggestionEngine.run(files: [], library: library, knownTags: known,
                                           kinds: [.image], disabledIDs: disabled,
                                           pluginSettings: settings,
                                           onProgress: { [weak self] line in
                Task { @MainActor in self?.warmupProgress = line }
            })
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.warmingUp = false
                self.warmupProgress = nil
                self.lastWarmedSig = sig
                if self.warmUpAgain {
                    self.warmUpAgain = false
                    self.warmUpPlugins(force: true)
                    return
                }
                // Anything the warm-up blocked can go now, against a warm index.
                if self.mode == .queue && self.queueGrouping && self.queueSuggestions.isEmpty {
                    self.suggestQueue()
                }
                self.autoSuggestSelection()
                // Chained, not concurrent: CLIP indexing competes for the same CPU/ANE.
                self.warmUpSearchIndex()
            }
        }
    }

    // MARK: - Semantic search

    func requestSearchFocus() { searchFocusRequest &+= 1 }

    /// Catalog and queue files that must not reach a plugin or the taste
    /// profile, hidden or in the vault, even while revealed.
    func pathsWithheldFromPlugins() -> Set<String> {
        Set((allItems + queueItems + vaultItems).filter { !pluginMaySee($0) }.map(\.id))
    }

    /// The folders the Explore page draws from: the same roots as the corpus.
    /// `explorePaths` is what keeps the queue out.
    var exploreRoots: [String] {
        if exploreInVault {
            return [VaultDisk.filesRoot.path]
        }
        return ([scopeURL] + queueFolders).map { Self.canon($0.path).path }
    }

    /// The files batches may come from: the tagged library, so nothing still
    /// waiting in the queue, narrowed by THE query. Hidden files never make the list.
    var explorePaths: [String] {
        let predicate = queryPredicate()
        return visibleItems.filter { (predicate?($0) ?? true) && exploreMaySee($0) }.map(\.id)
    }

    /// Changes exactly when THE query does; empty when nothing is selected.
    var exploreFilterSignature: String {
        let diagrams = groups.filter { !$0.sets.isEmpty }.map { "\($0.op) \($0.mode) \($0.sets) \($0.regions.sorted())" }
        let types = kindFilter.map { "\($0)" }.sorted() + extFilter.sorted()
        return (diagrams + activeExcludes.map { "-\($0)" } + types).joined(separator: "|")
    }

    /// One Explore candidate pool from the plugin's index.
    func runExploreQuery(_ query: ExploreQuery) async -> SearchEngine.ExploreOutcome {
        let disabled = disabledPluginIDs, settings = pluginSettings
        let partition: PluginPartition
        if exploreInVault {
            guard let vault = vaultPartition else { return SearchEngine.ExploreOutcome() }
            partition = vault
        } else {
            partition = .library
        }
        return await Task.detached(priority: .userInitiated) {
            await SearchEngine.explore(query, disabledIDs: disabled, pluginSettings: settings,
                                       partition: partition)
        }.value
    }

    // MARK: - Schema

    /// Visible library files carrying each of `tags`, in one pass.
    func items(taggedWith tags: Set<String>) -> [String: [FileItem]] {
        var byTag: [String: [FileItem]] = [:]
        for item in visibleItems {
            for tag in item.tags where tags.contains(tag) {
                byTag[tag, default: []].append(item)
            }
        }
        return byTag
    }

    var classifyAvailable: Bool {
        !SearchEngine.searchPlugins(disabledIDs: disabledPluginIDs, capability: "classify").isEmpty
    }

    /// Zero-shot suggestions over the library partition: the scope and watched
    /// folders, never the vault, and nothing withheld from plugins.
    func runClassify(labels: [ClassifyLabel], only: [String]? = nil, within: [String]? = nil,
                     perLabel: Int, minScore: Double) async -> [ClassifyClass]? {
        let query = ClassifyQuery(labels: labels,
                                  roots: ([scopeURL] + queueFolders).map { Self.canon($0.path).path },
                                  exclude: Array(pathsWithheldFromPlugins()),
                                  within: within, perLabel: perLabel, minScore: minScore, only: only)
        let disabled = disabledPluginIDs, settings = pluginSettings
        return await Task.detached(priority: .userInitiated) {
            await SearchEngine.classify(query, disabledIDs: disabled, pluginSettings: settings)
        }.value
    }

    private func refreshSearchAvailability() {
        searchAvailable = !SearchEngine.searchPlugins(disabledIDs: disabledPluginIDs).isEmpty
        similarAvailable = !SearchEngine.searchPlugins(disabledIDs: disabledPluginIDs,
                                                       capability: "similar").isEmpty
        exploreAvailable = !SearchEngine.searchPlugins(disabledIDs: disabledPluginIDs,
                                                       capability: "explore").isEmpty
    }

    /// Every image under the scope (any depth) and the watched folders (queue
    /// depth), tagged or not — the semantic-search corpus. Off-main. Returns a
    /// cheap signature too, so an unchanged corpus isn't re-sent.
    nonisolated private static func searchCorpus(scope: URL, queueFolders: [URL], queueDepth: Int,
                                                 tagsByPath: [String: [String]], excluded: Set<String>)
        -> (items: [LibraryItem], sig: String) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        var kindByExt: [String: FileKind] = [:]
        var seen = Set<String>()
        var items: [LibraryItem] = []
        var h: UInt64 = 14695981039346656037
        let roots = [(scope, Int.max)] + queueFolders.map { ($0, queueDepth) }
        for (root, depth) in roots {
            for url in intakeURLs(in: root, fm: fm, maxDepth: depth, prefetchKeys: keys) {
                let ext = url.pathExtension.lowercased()
                guard !ext.isEmpty else { continue }
                let kind: FileKind
                if let k = kindByExt[ext] { kind = k } else {
                    kind = FileKind.of(contentType: nil, ext: ext); kindByExt[ext] = kind
                }
                guard kind == .image else { continue }
                let path = canon(url.path).path
                guard !excluded.contains(path), seen.insert(path).inserted else { continue }
                let vals = try? url.resourceValues(forKeys: Set(keys))
                guard vals?.isRegularFile != false else { continue }
                let mod = vals?.contentModificationDate
                items.append(LibraryItem(path: path, kind: kind.rawValue,
                                         tags: tagsByPath[path] ?? [], modDate: mod))
                h = (h ^ UInt64(bitPattern: Int64(path.hashValue))) &* 1099511628211
                h = (h ^ (mod?.timeIntervalSince1970 ?? 0).bitPattern) &* 1099511628211
            }
        }
        h = (h ^ UInt64(items.count)) &* 1099511628211
        return (items, String(h))
    }

    /// Build/refresh the search plugin's index over the whole corpus. Runs after
    /// the suggest warm-up, on scope/watched-folder changes, and from the
    /// Plugins menu (`force`). Skips when the corpus hasn't changed.
    func warmUpSearchIndex(force: Bool = false) {
        refreshSearchAvailability()
        guard searchAvailable else { return }
        guard !searchIndexing, !searching else {
            // Not dropped: a file just hidden must still leave the index.
            searchWarmUpPending = true
            searchWarmUpForced = searchWarmUpForced || force
            return
        }
        let scope = scopeURL, folders = queueFolders, depth = queueDepth
        var tagsByPath: [String: [String]] = [:]
        for it in allItems where !it.tags.isEmpty && pluginMaySee(it) { tagsByPath[it.id] = it.tags }
        // Hidden files outside the vault are still on disk under the scope.
        let excluded = Set(allItems.filter { itemHidden($0) }.map(\.id))
        let disabled = disabledPluginIDs, settings = pluginSettings
        let lastSig = lastSearchWarmedSig
        let token = UUID()
        searchWarmupToken = token
        Task.detached(priority: .utility) { [weak self] in
            let corpus = Self.searchCorpus(scope: scope, queueFolders: folders,
                                           queueDepth: depth, tagsByPath: tagsByPath,
                                           excluded: excluded)
            guard force || corpus.sig != lastSig else { return }
            let proceed = await MainActor.run { () -> Bool in
                guard let self, self.searchWarmupToken == token, !self.searchIndexing else { return false }
                self.searchIndexing = true
                self.searchProgress = nil
                return true
            }
            guard proceed else { return }
            _ = await SearchEngine.run(query: nil, library: corpus.items, disabledIDs: disabled,
                                       pluginSettings: settings, onProgress: { line in
                Task { @MainActor in self?.searchProgress = line }
            })
            await MainActor.run {
                guard let self else { return }
                self.searchIndexing = false
                self.searchProgress = nil
                self.lastSearchWarmedSig = corpus.sig
                if !self.setHits.isEmpty {
                    self.setHits = [:]   // the index changed: circles re-run
                    self.refreshResults()
                }
                if let q = self.pendingSearchQuery {
                    self.pendingSearchQuery = nil
                    self.searching = false
                    self.runSearch(q)
                } else if let urls = self.pendingSimilar {
                    self.pendingSimilar = nil
                    self.searching = false
                    self.findSimilar(urls)
                }
            }
        }
    }

    /// Submit a free-text query. Hits resolve to catalog items where possible
    /// and to on-demand extras for untagged files; `refreshResults` then shows
    /// them in relevance order (narrowed by the tag query if one is active).
    func runSearch(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { clearSearch(); return }
        searchQuery = text
        similarTo = nil
        searching = true
        if searchIndexing { pendingSearchQuery = text; return }   // runs when it finishes
        startSearch(query: text, similarTo: nil)
    }

    /// Rank the library by likeness to these images (averaged when several).
    /// The images themselves are left out; the tag query narrows the hits.
    func findSimilar(_ urls: [URL]) {
        // Hidden files only while the vault partition is open.
        let images = similarSources(urls)
            .filter { FileKind.of(contentType: nil, ext: $0.pathExtension) == .image }
        guard !images.isEmpty else { return }
        if mode != .tags && mode != .find {
            showTagsTab()
        }
        searchQuery = nil
        similarTo = images
        searching = true
        if searchIndexing { pendingSearchQuery = nil; pendingSimilar = images; return }
        startSearch(query: nil, similarTo: images.map(\.path))
    }

    private func startSearch(query text: String?, similarTo paths: [String]?) {
        let token = UUID()
        searchToken = token
        let known = Set(allItems.map(\.id))
        let disabled = disabledPluginIDs, settings = pluginSettings
        let extras = searchExtras
        let vault = vaultPartition
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = await SearchEngine.run(query: text, similarTo: paths, disabledIDs: disabled,
                                                 pluginSettings: settings, vault: vault)
            let hits = Array(outcome.hits.prefix(maxSearchHits))
            let hitPaths = Set(hits.map(\.path))
            var loaded = extras.filter { hitPaths.contains($0.key) }
            let fm = FileManager.default
            for h in hits where !known.contains(h.path) && loaded[h.path] == nil
                && fm.fileExists(atPath: h.path) {
                loaded[h.path] = FileItem.load(URL(fileURLWithPath: h.path))
            }
            let status: SearchStatus = !outcome.ranPlugin ? .noPlugin
                : ((outcome.indexedCount ?? 0) == 0 ? .noIndex : .ok)
            await MainActor.run {
                guard let self, self.searchToken == token else { return }
                self.searchHits = hits
                self.searchExtras = loaded
                self.searchStatus = status
                self.searching = false
                self.refreshResults()
            }
        }
    }

    // MARK: - Query export (results → a real Finder folder)

    /// Human-readable summary of THE query + search + type filter, e.g.
    /// `“girl with spiral hair” fashion + hair −by png`. Doubles as the
    /// suggested export folder name.
    var queryDescription: String { describeQuery(publicOnly: false) }

    /// `publicOnly`: leave out hidden tags and hidden seeds, for names that
    /// land on disk in the open (export folders and manifests).
    private func describeQuery(publicOnly: Bool) -> String {
        let shown = { (raw: String) in !publicOnly || !self.isHiddenTag(raw) }
        var parts: [String] = []
        if let q = searchQuery { parts.append("“\(q)”") }
        if let images = similarTo, images.count > 0 {
            // Names folders and boards: a hidden image's name stays out of it.
            if images.contains(where: { VaultDisk.contains($0.path) }) {
                parts.append(images.count == 1 ? "like a hidden image" : "like \(images.count) images")
            } else {
                parts.append(images.count == 1
                             ? "like \(images[0].deletingPathExtension().lastPathComponent)"
                             : "like \(images.count) images")
            }
        }
        var clause = ""
        for g in groups where g.sets.contains(where: shown) {
            let joiner = g.regions.isEmpty && g.mode == .any ? " or " : " + "
            let text = g.sets.filter(shown).map(QuerySet.displayName).joined(separator: joiner)
            if clause.isEmpty { clause = text }
            else { clause += (g.op == .or ? " or " : " and ") + text }
        }
        if !clause.isEmpty { parts.append(clause) }
        parts.append(contentsOf: activeExcludes.filter(shown).map { "−\(QuerySet.displayName($0))" })
        if !kindFilter.isEmpty { parts.append(kindFilter.map(\.rawValue).sorted().joined(separator: ",")) }
        if !extFilter.isEmpty { parts.append(extFilter.sorted().joined(separator: ",")) }
        return parts.isEmpty ? "All results" : parts.joined(separator: " ")
    }

    /// Export every current result (not just the selection) into a new folder
    /// the user picks: clone (default) or hard link per file, plus an
    /// `.overlap-query.json` manifest. Folders in the results are skipped.
    func exportResults() {
        guard exportProgress == nil else { return }
        let all = results.filter { $0.kind != .folder }
        guard !all.isEmpty else { return }
        // Exporting a hidden file decrypts a copy into a plain folder: ask.
        var items = all
        let visible = all.filter { !itemHidden($0) && !isVaultItem($0) }
        if visible.count < all.count {
            switch QueryExporter.askAboutHidden(count: all.count - visible.count, total: all.count) {
            case .skip:
                items = visible
            case .include:
                break
            case .cancel:
                return
            }
        }
        let skippedHidden = all.count - items.count
        guard !items.isEmpty else { return }
        // The folder name and manifest never name a hidden tag or a hidden seed.
        let description = describeQuery(publicOnly: true)
        guard let choice = QueryExporter.askDestination(
            suggestedName: QueryExporter.folderName(for: description), count: items.count) else { return }
        let manifest = QueryExportManifest(
            created: Date(), scope: scopeURL.path, query: description,
            groups: groups.map(withoutHiddenSets).filter { !$0.sets.isEmpty },
            excludes: activeExcludes.filter { !isHiddenTag($0) },
            kinds: kindFilter.map(\.rawValue).sorted(), exts: extFilter.sorted(),
            searchQuery: searchQuery, mode: choice.mode.rawValue, count: items.count)
        let urls = items.map(\.url)
        exportProgress = "Exporting 0/\(urls.count)…"
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = QueryExporter.materialize(urls, into: choice.folder, mode: choice.mode,
                                                    manifest: manifest) { done, total in
                if done % 20 == 0 || done == total {
                    Task { @MainActor in self?.exportProgress = "Exporting \(done)/\(total)…" }
                }
            }
            await MainActor.run {
                self?.exportProgress = nil
                QueryExporter.finish(outcome, folder: choice.folder, mode: choice.mode, skippedHidden: skippedHidden)
            }
        }
    }

    func clearSearch(refresh: Bool = true) {
        searchToken = UUID()
        pendingSearchQuery = nil
        pendingSimilar = nil
        searchQuery = nil
        similarTo = nil
        searchHits = nil
        searchExtras = [:]
        searching = false
        searchStatus = .ok
        if refresh { refreshResults() }
    }

    /// Pick the single plugin that drives grouping (nil = grouping off). Changing
    /// source invalidates the previous run's suggestions and re-runs.
    func setGroupPlugin(_ id: String?) {
        groupPluginID = id
        UserDefaults.standard.set(id, forKey: "groupPluginID")
        guard let _ = id else { setQueueGrouping(false); return }
        queueSuggestions = []
        queueSections = []
        queueGrouping = true
        UserDefaults.standard.set(true, forKey: "queueGrouping")
        suggestQueue()
    }

    func removeTag(_ tag: String, from urls: [URL]) {
        let changed = urls.filter { TagIO.tags(of: $0).contains(tag) }
        guard !changed.isEmpty else { return }
        lowSetTag(tag, on: changed, add: false)
        push("Remove “\(tag)”",
             undo: { [weak self] in self?.lowSetTag(tag, on: changed, add: true) },
             redo: { [weak self] in self?.lowSetTag(tag, on: changed, add: false) })
    }

    func renameTagEverywhere(_ old: String, to new: String) {
        let cleanNew = new.trimmingCharacters(in: .whitespaces)
        let urls = allURLs(withTag: old)
        let wasKnown = knownTags.contains(old)
        guard !cleanNew.isEmpty, !urls.isEmpty || wasKnown else { return }

        func apply(_ from: String, _ to: String) {
            if !urls.isEmpty { lowRename(from, to: to, urls: urls) }
            if knownTags.contains(from) {
                knownTags.remove(from); knownTags.insert(to); saveKnownTags()
            }
            swapState(from, to)
            recomputeCounts()
        }
        apply(old, cleanNew)
        push("Rename “\(old)” → “\(cleanNew)”",
             undo: { [weak self] in self?.applyRename(cleanNew, old, urls: urls) },
             redo: { [weak self] in self?.applyRename(old, cleanNew, urls: urls) })
    }

    private func applyRename(_ from: String, _ to: String, urls: [URL]) {
        if !urls.isEmpty { lowRename(from, to: to, urls: urls) }
        if knownTags.contains(from) {
            knownTags.remove(from); knownTags.insert(to); saveKnownTags()
        }
        swapState(from, to)
        recomputeCounts()
    }

    func deleteTagEverywhere(_ tag: String) {
        let urls = allURLs(withTag: tag)
        let wasKnown = knownTags.contains(tag)
        guard !urls.isEmpty || wasKnown else { clear(tag); return }
        let hadState = state(for: tag)

        if !urls.isEmpty { lowSetTag(tag, on: urls, add: false) }
        if wasKnown { knownTags.remove(tag); saveKnownTags() }
        withoutUndo { clear(tag) }   // the Delete step below restores it
        recomputeCounts(); refreshVisible()

        push("Delete “\(tag)”",
             undo: { [weak self] in
                 guard let self else { return }
                 if !urls.isEmpty { self.lowSetTag(tag, on: urls, add: true) }
                 if wasKnown { self.knownTags.insert(tag); self.saveKnownTags() }
                 if hadState != .off { self.set(tag, to: hadState) }
                 self.recomputeCounts(); self.refreshVisible()
             },
             redo: { [weak self] in
                 guard let self else { return }
                 if !urls.isEmpty { self.lowSetTag(tag, on: urls, add: false) }
                 if wasKnown { self.knownTags.remove(tag); self.saveKnownTags() }
                 self.clear(tag)
                 self.recomputeCounts(); self.refreshVisible()
             })
    }

    /// Carry a tag's query membership across a rename.
    private func swapState(_ from: String, _ to: String) {
        if let gi = owningGroupIndex(of: from),
           let idx = groups[gi].sets.firstIndex(of: from) {
            // in-place swap preserves the diagram's set order and region masks
            groups[gi].sets[idx] = to
        } else if queryExcludes.contains(from) {
            queryExcludes.remove(from)
            queryExcludes.insert(to)
        }
    }

    /// Merge one tag into another across the whole library (files with the
    /// source tag get the target instead; duplicates collapse).
    func mergeTag(_ source: String, into target: String) {
        let t = target.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, t != source else { return }
        renameTagEverywhere(source, to: t)
    }

    // MARK: - Fix extension (registers undo)

    func fixExtension(_ urls: [URL]) {
        let fm = FileManager.default
        var moves: [(from: URL, to: URL)] = []
        for url in urls {
            guard let ext = Self.correctExtension(for: url),
                  url.pathExtension.lowercased() != ext else { continue }
            let dir = url.deletingLastPathComponent()
            let base = url.deletingPathExtension().lastPathComponent
            let dest = uniqueDestination(in: dir, name: "\(base).\(ext)")
            if (try? fm.moveItem(at: url, to: dest)) != nil { moves.append((url, dest)) }
        }
        guard !moves.isEmpty else { return }
        remapItems(moves)
        push("Fix \(moves.count) extension\(moves.count > 1 ? "s" : "")",
             undo: { [weak self] in self?.applyDiskMoves(moves.map { (from: $0.to, to: $0.from) }) },
             redo: { [weak self] in self?.applyDiskMoves(moves) })
    }

    static func correctExtension(for url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let uti = CGImageSourceGetType(src) as String?,
              let ext = UTType(uti)?.preferredFilenameExtension else { return nil }
        return ext.lowercased()
    }

    private func applyDiskMoves(_ moves: [(from: URL, to: URL)]) {
        let fm = FileManager.default
        for m in moves { try? fm.moveItem(at: m.from, to: m.to) }
        remapItems(moves)
    }

    /// After files move on disk, update in-memory ids/paths and selection.
    private func remapItems(_ moves: [(from: URL, to: URL)]) {
        let map = Dictionary(uniqueKeysWithValues: moves.map { ($0.from.path, $0.to) })
        for i in allItems.indices { if let to = map[allItems[i].id] { allItems[i] = FileItem.load(to) } }
        for i in queueItems.indices { if let to = map[queueItems[i].id] { queueItems[i] = FileItem.load(to) } }
        for m in moves where searchExtras.removeValue(forKey: m.from.path) != nil {
            searchExtras[m.to.path] = FileItem.load(m.to)
        }
        exploreURLs = exploreURLs.map { map[$0.path] ?? $0 }
        searchHits = searchHits?.map { h in map[h.path].map { SearchHit(path: $0.path, score: h.score) } ?? h }
        var newSel = selection
        for m in moves where newSel.remove(m.from.path) != nil { newSel.insert(m.to.path) }
        selection = newSel
        recomputeCounts()
        refreshVisible()
    }

    // MARK: - Trash (registers undo)

    func trash(_ urls: [URL]) {
        guard !urls.contains(where: isRemote) else {
            return
        }
        let pairs = lowTrash(urls)
        guard !pairs.isEmpty else { return }
        push("Move \(pairs.count) to Trash",
             undo: { [weak self] in self?.lowRestore(pairs) },
             redo: { [weak self] in _ = self?.lowTrash(pairs.map { $0.original }) })
    }

    private func lowTrash(_ urls: [URL]) -> [(original: URL, inTrash: URL)] {
        guard !urls.isEmpty else { return [] }
        // Mid-move or mid-rebuild the vault is spoken for: its files stay put.
        let requested = urls.count
        let urls = vaultBusy || vaultRebuilding ? urls.filter { !VaultDisk.contains($0.path) } : urls
        if urls.count < requested {
            NSSound.beep()
        }
        let ids = Set(urls.map { $0.path })
        let anchor = results.firstIndex { ids.contains($0.id) }
        var pairs: [(URL, URL)] = []
        for url in urls {
            if VaultDisk.contains(url.path) {
                // The system Trash is on the host disk: a hidden file stays encrypted.
                if let dest = try? VaultDisk.trash(url) {
                    pairs.append((url, dest))
                }
                continue
            }
            var out: NSURL?
            if (try? FileManager.default.trashItem(at: url, resultingItemURL: &out)) != nil,
               let dest = out as URL? {
                pairs.append((url, dest))
            }
        }
        allItems.removeAll { ids.contains($0.id) }
        vaultItems.removeAll { ids.contains($0.id) }
        queueItems.removeAll { ids.contains($0.id) }
        for id in ids { searchExtras.removeValue(forKey: id) }
        selection.subtract(ids)
        recomputeCounts()
        refreshVisible()
        if let anchor, !results.isEmpty {
            let id = results[min(anchor, results.count - 1)].id
            selection = [id]; scrollTarget = id
        }
        return pairs
    }

    private func lowRestore(_ pairs: [(original: URL, inTrash: URL)]) {
        var restored: [URL] = []
        for p in pairs {
            // A hidden file comes back only into the open vault it left.
            if VaultDisk.contains(p.original.path),
               !(revealed && VaultDisk.isAttached) || vaultBusy || vaultRebuilding {
                NSSound.beep()
                continue
            }
            if (try? FileManager.default.moveItem(at: p.inTrash, to: p.original)) != nil {
                restored.append(p.original)
            }
        }
        readd(restored)
    }

    /// Re-add restored/returned files to the right in-memory list.
    private func readd(_ urls: [URL]) {
        for url in urls {
            let item = FileItem.load(url)
            if VaultDisk.contains(url.path) {
                if !vaultItems.contains(where: { $0.id == item.id }) {
                    vaultItems.append(item)
                }
                if !allItems.contains(where: { $0.id == item.id }) {
                    allItems.append(item)
                }
                continue
            }
            if url.path.hasPrefix(scopeURL.path),
               !allItems.contains(where: { $0.id == item.id }) {
                allItems.append(item)
            }
            // A restored search hit outside the catalog comes back as an extra.
            if searchHits?.contains(where: { $0.path == item.id }) == true {
                searchExtras[item.id] = item
            }
            if item.tags.isEmpty,
               queueFolders.contains(where: { url.path.hasPrefix($0.path) }),
               !Self.isExcluded(url, from: queueExclusions().map { $0.standardizedFileURL.path }),
               !queueItems.contains(where: { $0.id == item.id }) {
                queueItems.append(item)
            }
        }
        recomputeCounts()
        refreshVisible()
    }

    // MARK: - Selection movement

    func selectedURLs() -> [URL] {
        selectedItems().map { $0.url }
    }

    /// Selected items resolved against everything on screen — the flat `results`
    /// AND the grouped `queueSections`, whose cached `items` can outlive a
    /// `results` refresh (a file tagged this session is still shown in its
    /// section). Filtering `results` alone dropped those, so clicking such a
    /// tile and tagging it silently no-op'd. Deduped by id (a file could sit in
    /// both), preserving `results` order first.
    func selectedItems() -> [FileItem] {
        var seen = Set<String>()
        var out: [FileItem] = []
        for it in results where selection.contains(it.id) && seen.insert(it.id).inserted {
            out.append(it)
        }
        for sec in queueSections {
            for it in sec.items where selection.contains(it.id) && seen.insert(it.id).inserted {
                out.append(it)
            }
        }
        return out
    }

    func moveSelection(dx: Int, dy: Int) {
        guard !results.isEmpty else { return }
        let idx: Int
        if let cur = results.firstIndex(where: { selection.contains($0.id) }) {
            idx = min(max(cur + dx + dy * max(1, columnsHint), 0), results.count - 1)
        } else { idx = 0 }
        let id = results[idx].id
        selection = [id]; selectionAnchor = id; scrollTarget = id
    }

    // MARK: - Queue

    /// The tag list or the query diagrams (Find), whichever was used last.
    /// Both edit one query.
    func showTagsTab() {
        setMode(tagsAsDiagram ? .find : .tags)
    }

    /// The Library tab as it was left: Tags, Query or Explore.
    func showLibrary() {
        if lastLibraryMode == .explore || lastLibraryMode == .schema {
            setMode(lastLibraryMode)
        } else {
            showTagsTab()
        }
    }

    func setTagsAsDiagram(_ diagram: Bool) {
        tagsAsDiagram = diagram
        setMode(diagram ? .find : .tags)
    }

    func setMode(_ m: LibraryMode) {
        guard m != mode else { return }
        mode = m
        if m == .tags || m == .find || m == .explore || m == .schema {
            lastLibraryMode = m
        }
        selection = []
        // The query persists across Tags/Queue/Find — same model everywhere.
        // Search doesn't: the queue has its own bar and no search field.
        if m == .queue { clearSearch(refresh: false); scanQueue() } else { refreshResults() }
        if m == .remote { clearSuggestions() }
    }

    /// Replace remote mode's results, keeping whatever is still selected.
    func showRemote(_ items: [FileItem]) {
        remoteItems = items
        guard mode == .remote else {
            return
        }
        results = items
        let ids = Set(items.map(\.id))
        selection.formIntersection(ids)
    }

    /// Replace Explore's results, keeping whatever is still selected.
    func showExplore(_ urls: [URL]) {
        exploreURLs = urls
        guard mode == .explore else {
            return
        }
        results = resolvedExploreItems()
        selection.formIntersection(results.map(\.id))
    }

    /// Explore's files as they are now: tags edited since the batch was drawn,
    /// trashed files gone, anything hidden since left out.
    private func resolvedExploreItems() -> [FileItem] {
        let catalog = Dictionary(allItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let fm = FileManager.default
        return exploreURLs.compactMap { url in
            guard fm.fileExists(atPath: url.path) else {
                return nil
            }
            let item = catalog[url.path] ?? FileItem.load(url)
            return exploreMaySee(item) ? item : nil
        }
    }

    /// Replace the Schema tab's results, keeping whatever is still selected.
    func showSchema(_ urls: [URL]) {
        schemaURLs = urls
        guard mode == .schema else {
            return
        }
        results = resolvedSchemaItems()
        selection.formIntersection(results.map(\.id))
    }

    /// Tagged files come from the visible catalog (so the lock applies);
    /// a suggestion outside it is loaded fresh and shown only if plugins may
    /// see it. A catalog file missing from the visible pool is hidden: skipped.
    private func resolvedSchemaItems() -> [FileItem] {
        let visible = Dictionary(visibleItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let catalog = Set(allItems.map(\.id))
        let fm = FileManager.default
        return schemaURLs.compactMap { url in
            if let item = visible[url.path] {
                return item
            }
            guard !catalog.contains(url.path), fm.fileExists(atPath: url.path) else {
                return nil
            }
            let item = FileItem.load(url)
            return pluginMaySee(item) ? item : nil
        }
    }

    func isRemote(_ url: URL) -> Bool {
        remoteHandler?.isRemote(url) ?? false
    }

    /// Library files for `urls`: remote previews are saved first (and come
    /// back as the saved files); everything else passes through. `tagging` =
    /// the caller adds its own tag next.
    func libraryURLs(for urls: [URL], tagging: Bool = false) async -> [URL] {
        let remote = urls.filter(isRemote)
        guard !remote.isEmpty, let remoteHandler else {
            return urls
        }
        let saved = await remoteHandler.libraryFiles(for: remote, tagging: tagging)
        return urls.filter { !isRemote($0) } + saved
    }

    /// Everything visible enters the queue — files of any kind AND folders. The
    /// Type filter (Images / PDFs / Folders / …) is the single control over what
    /// the user sees; there's no separate intake gate. Hidden files and package
    /// internals are already skipped by the enumerator options.
    ///
    /// Scanning walks every file+folder under the watched roots and reads each
    /// one's tags (a stat + xattr) — with recursion over a big tree that's tens
    /// of thousands of items, so it runs OFF the main thread and publishes back.
    func scanQueue() {
        // Drilled into a folder → show just its immediate contents (depth 1) so
        // stepping deeper is one click at a time; else the watched roots.
        let folders = queueDrill.last.map { [$0] } ?? queueFolders
        let depth = queueDrill.isEmpty ? queueDepth : 1
        let excluded = queueExclusions().map { $0.standardizedFileURL.path }
        isScanning = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let fm = FileManager.default
            var found: [FileItem] = []
            for folder in folders {
                for url in TagStore.intakeURLs(in: folder, fm: fm, maxDepth: depth)
                where !TagStore.isExcluded(url, from: excluded) {
                    let fi = FileItem.load(url)
                    if fi.tags.isEmpty { found.append(fi) }
                }
            }
            let result = found
            await MainActor.run {
                guard let self else { return }
                self.queueItems = result
                self.isScanning = false
                if self.mode == .queue { self.selection = []; self.results = self.sortItems(self.filteredQueue()) }
                // The queue's contents changed — stale queue-wide suggestions are
                // meaningless. Clear, and recompute if the grouped view is active.
                self.queueSuggestions = []
                self.queueSections = []
                if self.mode == .queue && self.queueGrouping { self.suggestQueue() }
            }
        }
    }

    nonisolated private static func isExcluded(_ url: URL, from excluded: [String]) -> Bool {
        let path = url.standardizedFileURL.path
        return excluded.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// Queue items narrowed by the active type filter (kind + extension), minus
    /// hidden-tagged ones while locked.
    private func filteredQueue() -> [FileItem] {
        let locked = !revealed && !hiddenTags.isEmpty
        return queueItems.filter { item in
            !(locked && itemHidden(item)) &&
            (kindFilter.isEmpty || kindFilter.contains(item.kind)) &&
            (extFilter.isEmpty || extFilter.contains(item.ext))
        }
    }

    /// URLs under `folder` down to `maxDepth` subfolder levels (1 = immediate
    /// contents only). A directory sitting AT the limit has its descendants
    /// skipped, so the walk never goes deeper than requested.
    /// `prefetchKeys` are bulk-fetched by the enumerator so a later
    /// `resourceValues` read for them is a cache hit, not a stat per file.
    nonisolated static func intakeURLs(in folder: URL, fm: FileManager, maxDepth: Int,
                                       prefetchKeys: [URLResourceKey] = []) -> [URL] {
        if maxDepth <= 1 {
            return (try? fm.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: prefetchKeys.isEmpty ? nil : prefetchKeys,
                options: [.skipsHiddenFiles])) ?? []
        }
        var acc: [URL] = []
        let en = fm.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey] + prefetchKeys,
                               options: [.skipsHiddenFiles, .skipsPackageDescendants])
        while let url = en?.nextObject() as? URL {
            acc.append(url)
            if let en, en.level >= maxDepth,
               (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                en.skipDescendants()
            }
        }
        return acc
    }

    func setQueueDepth(_ depth: Int) {
        queueDepth = max(1, depth)
        UserDefaults.standard.set(queueDepth, forKey: queueDepthKey)
        scanQueue()
    }

    /// Step into a folder shown in the queue: its immediate contents replace the
    /// current view; the breadcrumb grows so you can step back out.
    func enterQueueFolder(_ url: URL) {
        queueDrill.append(url)
        scanQueue()
    }

    /// Pop the breadcrumb back to `depth` levels (0 = the watched roots).
    func popQueueDrill(to depth: Int) {
        guard depth < queueDrill.count else { return }
        queueDrill = Array(queueDrill.prefix(max(0, depth)))
        scanQueue()
        warmUpSearchIndex()
    }

    var taggedQueueCount: Int { queueItems.filter { !$0.tags.isEmpty }.count }

    func addQueueFolder(_ url: URL) {
        guard !queueFolders.contains(url) else { return }
        queueFolders.append(url); saveQueueFolders(); scanQueue()
        warmUpSearchIndex()   // watched folders are part of the search corpus
    }

    func removeQueueFolder(_ url: URL) {
        queueFolders.removeAll { $0 == url }; saveQueueFolders(); scanQueue()
        warmUpSearchIndex()
    }

    // MARK: - Apply queue (registers undo)

    func applyQueue() {
        let moves = lowMoveToLibrary(queueItems.filter { !$0.tags.isEmpty }.map { $0.url })
        guard !moves.isEmpty else { return }
        push("Apply \(moves.count) to Library",
             undo: { [weak self] in self?.lowMoveBack(moves) },
             redo: { [weak self] in _ = self?.lowMoveToLibrary(moves.map { $0.from }) })
    }

    private func lowMoveToLibrary(_ urls: [URL]) -> [(from: URL, to: URL)] {
        let fm = FileManager.default
        let scope = scopeURL.standardizedFileURL.path
        func inLibrary(_ url: URL) -> Bool {
            let p = url.standardizedFileURL.path
            return p == scope || p.hasPrefix(scope + "/")
        }
        // Only import files that live OUTSIDE the library. A watched folder can
        // be a subfolder of the library itself — those files are already in the
        // library, so tagging is enough; moving them would flatten the tree.
        var moves: [(URL, URL)] = []
        for url in urls where !inLibrary(url) {
            let target = uniqueDestination(in: scopeURL, name: url.lastPathComponent)
            if (try? fm.moveItem(at: url, to: target)) != nil { moves.append((url, target)) }
        }
        // Drop every applied item from the queue — the moved ones and the
        // in-library ones (which stay put, now tagged).
        let appliedIDs = Set(urls.map { $0.path })
        queueItems.removeAll { appliedIDs.contains($0.id) }
        selection.subtract(appliedIDs)
        refreshVisible()
        return moves
    }

    private func lowMoveBack(_ moves: [(from: URL, to: URL)]) {
        let fm = FileManager.default
        for m in moves {
            let dir = m.from.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fm.moveItem(at: m.to, to: m.from)
        }
        let toIDs = Set(moves.map { $0.to.path })
        allItems.removeAll { toIDs.contains($0.id) }
        readd(moves.map { $0.from })
    }

    private func uniqueDestination(in dir: URL, name: String) -> URL {
        let fm = FileManager.default
        var candidate = dir.appendingPathComponent(name)
        guard fm.fileExists(atPath: candidate.path) else { return candidate }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 2
        repeat {
            let newName = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            candidate = dir.appendingPathComponent(newName)
            n += 1
        } while fm.fileExists(atPath: candidate.path)
        return candidate
    }

    private func allURLs(withTag tag: String) -> [URL] {
        allItems.filter { $0.tagSet.contains(tag) }.map { $0.url }
    }

    // MARK: - Stats

    struct LibraryStats {
        let total: Int
        let totalSize: Int64
        let tagCount: Int
        let untagged: Int
        let byType: [(String, Int)]
        let topTags: [(String, Int)]
        let largest: FileItem?
    }

    func libraryStats() -> LibraryStats {
        var typeCounts: [String: Int] = [:]
        var totalSize: Int64 = 0
        var untagged = 0
        for item in visibleItems {
            typeCounts[item.ext.isEmpty ? "—" : item.ext, default: 0] += 1
            totalSize += item.size ?? 0
            if item.tags.isEmpty { untagged += 1 }
        }
        let byType = typeCounts.sorted { $0.value > $1.value }.map { ($0.key, $0.value) }
        let topTags = tagCounts.filter { $0.value > 0 }
            .sorted { $0.value > $1.value }
            .prefix(15).map { ($0.key, $0.value) }
        let largest = visibleItems.max { ($0.size ?? 0) < ($1.size ?? 0) }
        return LibraryStats(
            total: visibleItems.count,
            totalSize: totalSize,
            tagCount: tagCounts.filter { $0.value > 0 }.count,
            untagged: untagged,
            byType: byType,
            topTags: Array(topTags),
            largest: largest)
    }

    // MARK: - Persistence

    private func loadQueueFolders() {
        let paths = UserDefaults.standard.stringArray(forKey: foldersDefaultsKey) ?? []
        var urls = paths.map { URL(fileURLWithPath: $0) }
        if urls.isEmpty {
            urls = [fmHome.appendingPathComponent("Downloads", isDirectory: true)]
        }
        queueFolders = urls
        queueDepth = max(1, UserDefaults.standard.integer(forKey: queueDepthKey))
        showPreview = UserDefaults.standard.bool(forKey: "showPreview")
        knownTags = Set(UserDefaults.standard.stringArray(forKey: "knownTags") ?? [])
        tagOrder = UserDefaults.standard.stringArray(forKey: "tagOrder") ?? []
        if let raw = UserDefaults.standard.dictionary(forKey: tagDefaultsKey) as? [String: Int] {
            tagDefaults = raw.compactMapValues { TriState(rawValue: $0) }
        }
        if let raw = UserDefaults.standard.string(forKey: "sortKey"),
           let key = SortKey(rawValue: raw) { sortKey = key }
        if UserDefaults.standard.object(forKey: "sortAscending") != nil {
            sortAscending = UserDefaults.standard.bool(forKey: "sortAscending")
        }
    }

    private func saveQueueFolders() {
        UserDefaults.standard.set(queueFolders.map { $0.path }, forKey: foldersDefaultsKey)
    }

    private var fmHome: URL { FileManager.default.homeDirectoryForCurrentUser }
}

// MARK: - Duplicates

extension TagStore {
    /// Files a duplicate scan looks at: the current results, or every file
    /// Overlap knows (tagged and queue). Vault files join while revealed; a
    /// hidden file still outside the vault never does.
    func duplicateCandidates(wholeLibrary: Bool) -> [URL] {
        let pool = wholeLibrary ? allItems + queueItems + vaultItems : results
        let withVault = revealed && VaultDisk.isAttached
        var seen = Set<String>()
        return pool.filter { item in
            item.kind != .folder && (pluginMaySee(item) || (withVault && isVaultItem(item)))
                && seen.insert(item.id).inserted
        }
        .map(\.url)
    }

    var duplicatePluginsAvailable: Bool {
        !SearchEngine.searchPlugins(disabledIDs: disabledPluginIDs, capability: "duplicates").isEmpty
    }

    /// Resolve one duplicate group: `others` lose nothing, as their tags are
    /// copied onto `keeper` first; then, when `trashOthers`, they go to the
    /// Trash. One undo step.
    func resolveDuplicates(keeper: URL, others: [URL], trashOthers: Bool) {
        let keeperTags = Set(TagIO.tags(of: keeper))
        // A hidden tag on a file outside the vault would sit in the open and
        // pull the keeper into the vault unasked: those stay behind.
        let keeperHidden = VaultDisk.contains(keeper.path)
        var added: [String] = []
        for tag in others.flatMap(TagIO.tags(of:)) where !keeperTags.contains(tag) && !added.contains(tag)
            && (keeperHidden || !isHiddenTag(tag)) {
            added.append(tag)
        }
        for tag in added {
            lowSetTag(tag, on: [keeper], add: true)
        }
        let trashed = trashOthers ? lowTrash(others) : []
        guard !added.isEmpty || !trashed.isEmpty else { return }
        let name = trashOthers ? "Keep 1 of \(others.count + 1)" : "Merge Tags"
        push(name,
             undo: { [weak self] in
                 self?.lowRestore(trashed)
                 for tag in added {
                     self?.lowSetTag(tag, on: [keeper], add: false)
                 }
             },
             redo: { [weak self] in
                 for tag in added {
                     self?.lowSetTag(tag, on: [keeper], add: true)
                 }
                 _ = self?.lowTrash(trashed.map { $0.original })
             })
    }
}

// MARK: - Plugin-backed circles and region actions

extension TagStore {
    /// Start a plugin run for each `@search:` / `@similar:` circle whose
    /// members aren't known yet; results refresh when it lands.
    func ensureSetHits() {
        let wanted = (querySets + activeExcludes).filter { QuerySet($0).needsPlugin }
        if setHits.keys.contains(where: { !wanted.contains($0) }) {
            setHits = setHits.filter { wanted.contains($0.key) }
        }
        for raw in wanted where setHits[raw] == nil && !setHitsInFlight.contains(raw) {
            setHitsInFlight.insert(raw)
            let set = QuerySet(raw)
            let disabled = disabledPluginIDs, settings = pluginSettings
            let vault = vaultPartition
            let generation = setHitsGeneration
            if vault == nil, set.similarPaths.contains(where: VaultDisk.contains) {
                setHitsInFlight.remove(raw)
                setHits[raw] = []
                continue
            }
            Task.detached(priority: .userInitiated) { [weak self] in
                let outcome: SearchEngine.Outcome
                switch set {
                case .search(let text):
                    outcome = await SearchEngine.run(query: text, disabledIDs: disabled,
                                                     pluginSettings: settings, vault: vault)
                case .similar(let paths):
                    outcome = await SearchEngine.run(query: nil, similarTo: paths, disabledIDs: disabled,
                                                     pluginSettings: settings, vault: vault)
                default:
                    outcome = SearchEngine.Outcome()
                }
                var members = Set(outcome.hits.prefix(maxSearchHits).map(\.path))
                if case .similar(let paths) = set {
                    members.formUnion(paths)   // a "like these" circle holds them too
                }
                await MainActor.run {
                    guard let self, self.setHitsGeneration == generation else {
                        return
                    }
                    self.setHitsInFlight.remove(raw)
                    self.setHits[raw] = members
                    self.refreshResults()
                }
            }
        }
    }

    /// Add a non-tag circle to a diagram.
    func addCircle(_ set: QuerySet, to group: UUID) {
        activateGroup(group)
        include(set.raw)
    }

    /// Years and extensions present in the library, for the Add Circle menu.
    var circleChoices: (years: [Int], exts: [String], kinds: [FileKind]) {
        var years = Set<Int>(), exts: [String: Int] = [:], kinds = Set<FileKind>()
        for item in visibleItems {
            if let year = item.year {
                years.insert(year)
            }
            if !item.ext.isEmpty {
                exts[item.ext, default: 0] += 1
            }
            kinds.insert(item.kind)
        }
        let topExts = exts.sorted { $0.value > $1.value }.prefix(12).map(\.key)
        return (years.sorted(by: >), topExts, FileKind.allCases.filter { kinds.contains($0) && $0 != .folder })
    }

    /// Files in exactly this region of a diagram (the count its chip shows).
    func regionItems(group id: UUID, mask: Int) -> [FileItem] {
        guard let g = groups.first(where: { $0.id == id }) else {
            return []
        }
        return visibleItems.filter { membershipMask(of: $0, over: g.sets) == mask }
    }

    /// Paint only this region.
    func showOnlyRegion(group id: UUID, mask: Int) {
        editQuery("Only This Region") {
            guard let i = groups.firstIndex(where: { $0.id == id }) else {
                return
            }
            groups[i].regions = [mask]
            refreshResults()
        }
    }

    /// Everything the diagram matches now, minus this region. Turns a preset
    /// mode into painted regions first.
    func excludeRegion(group id: UUID, mask: Int) {
        editQuery("Exclude Region") {
            guard let i = groups.firstIndex(where: { $0.id == id }) else {
                return
            }
            let g = groups[i]
            let full = (1 << g.sets.count) - 1
            var painted = g.regions
            if painted.isEmpty {
                let live = vennData(g.sets).regions.keys
                switch g.mode {
                case .any:
                    painted = Set(live)
                case .all, .only:
                    painted = [full]
                }
            }
            painted.remove(mask)
            guard !painted.isEmpty else {
                return
            }
            groups[i].regions = painted
            refreshResults()
        }
    }

    /// Can this region be taken out without leaving the diagram empty?
    func canExcludeRegion(group id: UUID, mask: Int) -> Bool {
        guard let g = groups.first(where: { $0.id == id }) else {
            return false
        }
        if !g.regions.isEmpty {
            return g.regions.contains(mask) && g.regions.count > 1
        }
        return g.mode == .any && vennData(g.sets).regions.count > 1
    }

    /// Select this region's files among the current results.
    func selectRegion(group id: UUID, mask: Int) {
        let ids = Set(regionItems(group: id, mask: mask).map(\.id))
        let shown = results.filter { ids.contains($0.id) }.map(\.id)
        selection = Set(shown)
        scrollTarget = shown.first
    }

    /// The query in a sentence: "Images tagged fashion and hair, not by".
    var plainEnglishQuery: String? {
        plainEnglishWords.map { words in words.map(\.text).joined() }
    }

    /// The same sentence as styled words, so the query bar can set tag names
    /// apart from the connecting prose.
    var plainEnglishWords: [QueryWord]? {
        func joined(_ names: [String], by separator: String,
                    as word: (String) -> QueryWord) -> [QueryWord] {
            var out: [QueryWord] = []
            for (i, name) in names.enumerated() {
                if i > 0 {
                    out.append(.plain(separator))
                }
                out.append(word(name))
            }
            return out
        }
        func setsInRegion(_ mask: Int, _ sets: [String]) -> [QueryWord] {
            let inside = sets.enumerated().filter { mask & (1 << $0.offset) != 0 }.map { QuerySet.displayName($0.element) }
            let outside = sets.enumerated().filter { mask & (1 << $0.offset) == 0 }.map { QuerySet.displayName($0.element) }
            var words: [QueryWord] = inside.count == 1
                ? [.plain("only "), .painted(inside[0])]
                : joined(inside, by: " and ", as: QueryWord.painted)
            if !outside.isEmpty && inside.count > 1 {
                words.append(.plain(" (not "))
                words += joined(outside, by: " or ", as: QueryWord.excluded)
                words.append(.plain(")"))
            }
            return words
        }
        let nonEmpty = groups.filter { !$0.sets.isEmpty }
        var clause: [QueryWord] = []
        for g in nonEmpty {
            let names = g.sets.map(QuerySet.displayName)
            var words: [QueryWord]
            if !g.regions.isEmpty {
                words = []
                let painted = g.regions.sorted { $0.nonzeroBitCount > $1.nonzeroBitCount }
                for (i, mask) in painted.enumerated() {
                    if i > 0 {
                        words.append(.plain(", or "))
                    }
                    words += setsInRegion(mask, g.sets)
                }
            } else {
                switch g.mode {
                case .all:
                    words = joined(names, by: " and ", as: QueryWord.set)
                case .any:
                    words = joined(names, by: " or ", as: QueryWord.set)
                case .only:
                    words = [.plain("exactly ")] + joined(names, by: " and ", as: QueryWord.set)
                }
            }
            if nonEmpty.count > 1 {
                words = [.plain("(")] + words + [.plain(")")]
            }
            if !clause.isEmpty {
                clause.append(.plain(g.op == .or ? " or " : " and "))
            }
            clause += words
        }
        var parts: [[QueryWord]] = []
        if !clause.isEmpty {
            parts.append(clause)
        }
        if !activeExcludes.isEmpty {
            parts.append([.plain("not ")]
                         + joined(activeExcludes.map(QuerySet.displayName), by: " or ", as: QueryWord.excluded))
        }
        guard !parts.isEmpty else {
            return nil
        }
        let noun = kindFilter.count == 1 ? kindFilter.first!.label : "Files"
        var sentence: [QueryWord] = [.plain("\(noun) with ")]
        for (i, part) in parts.enumerated() {
            if i > 0 {
                sentence.append(.plain(", "))
            }
            sentence += part
        }
        return sentence
    }
}
