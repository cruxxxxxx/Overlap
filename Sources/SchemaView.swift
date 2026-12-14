import SwiftUI
import Combine

/// The Schema tab's state: the chosen schema, the focused node, and CLIP's
/// zero-shot suggestions (in memory only; accepting one writes a real tag).
/// It hands the grid its files through `TagStore.showSchema`.
@MainActor
final class SchemaModel: ObservableObject {
    /// Every schema found; the tab shows one at a time.
    @Published private(set) var schemas: [CompositionSchema] = []
    @Published private(set) var schema: CompositionSchema?
    @Published private(set) var loadError: String?
    @Published private(set) var focus: SchemaFocus?
    /// Technique id → suggested images, best first, never already tagged.
    @Published private(set) var suggestions: [String: [SearchHit]] = [:]
    /// Image path → suggested technique ids (in `path`), best first.
    @Published private(set) var imageSuggestions: [String: [SearchHit]] = [:]
    /// Technique id → files carrying its tag.
    @Published private(set) var tagged: [String: [FileItem]] = [:]
    @Published private(set) var busy = false
    @Published private(set) var status: String?
    private var techniquesByImage: [String: Set<String>] = [:]
    private var rejected: [String: Set<String>] = [:]
    /// Per-technique suggestion count, raised by More.
    private var limits: [String: Int] = [:]
    private var autoSuggestPending = false
    private weak var store: TagStore?
    private var subscriptions: Set<AnyCancellable> = []

    /// Suggestions per technique: one asked for alone, or several at once.
    static let singleStep = 60
    static let batchStep = 24
    /// z-score cutoffs: an image must stand out this far for the technique.
    private let imageMinScore = 1.5
    private let techniqueMinScore = 1.2

    private static let chosenKey = "schemaChosen"
    /// The picker's "Show Schemas Folder…" row: not a schema id.
    static let folderTag = "\u{0}folder"

    init() {
        load()
    }

    private func load() {
        let loaded = CompositionSchema.loadAll()
        let chosen = schema?.id ?? UserDefaults.standard.string(forKey: Self.chosenKey)
        schemas = loaded.schemas
        schema = loaded.schemas.first { $0.id == chosen } ?? loaded.schemas.first
        loadError = loaded.errors.isEmpty ? nil : loaded.errors.joined(separator: " ")
    }

    /// Follow the store's tags and lock (idempotent).
    func attach(to store: TagStore) {
        guard self.store == nil else {
            return
        }
        self.store = store
        store.$tagCounts
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &subscriptions)
        store.$revealed
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &subscriptions)
        store.$mode
            .removeDuplicates()
            .filter { $0 == .schema }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &subscriptions)
    }

    func reload() {
        load()
        reset()
    }

    /// Show another schema. Rejections are kept: technique ids are per schema.
    func choose(_ id: String) {
        if id == Self.folderTag {
            CompositionSchema.revealUserDirectory()
            return
        }
        guard id != schema?.id, let next = schemas.first(where: { $0.id == id }) else {
            return
        }
        schema = next
        UserDefaults.standard.set(id, forKey: Self.chosenKey)
        reset()
    }

    private func reset() {
        focus = nil
        suggestions = [:]
        imageSuggestions = [:]
        limits = [:]
        refresh()
    }

    func select(_ next: SchemaFocus?) {
        focus = next == focus ? nil : next
        publish()
        autoSuggest()
    }

    /// Fetch suggestions for focused techniques that have none yet. While a
    /// fetch runs, the latest focus is picked up when it finishes.
    private func autoSuggest() {
        guard let schema, store?.classifyAvailable == true else {
            return
        }
        guard !busy else {
            autoSuggestPending = true
            return
        }
        let missing = focusedTechniqueIDs.filter { suggestions[$0] == nil }
        guard !missing.isEmpty else {
            return
        }
        let step = focusedTechniqueIDs.count == 1 ? Self.singleStep : Self.batchStep
        for id in missing {
            limits[id] = max(limits[id] ?? 0, step)
        }
        suggestImages(for: missing.compactMap(schema.technique))
    }

    // MARK: What the grid shows

    /// The techniques the focus covers; all of them when nothing is focused.
    var focusedTechniqueIDs: [String] {
        guard let schema else {
            return []
        }
        switch focus {
        case .operation(let id):
            var ids: [String] = []
            for family in schema.operation(id)?.families.compactMap(schema.family) ?? [] {
                for technique in schema.techniqueIDs(in: family) where !ids.contains(technique) {
                    ids.append(technique)
                }
            }
            return ids
        case .family(_, let id):
            return schema.family(id).map(schema.techniqueIDs(in:)) ?? []
        case .technique(let id):
            return [id]
        case .none:
            return schema.techniques.map(\.id)
        }
    }

    var focusTitle: String {
        guard let schema else {
            return "Schema"
        }
        switch focus {
        case .operation(let id):
            return schema.operation(id)?.name ?? id
        case .family(let op, let id):
            return [schema.operation(op)?.name, schema.family(id)?.name].compactMap { $0 }.joined(separator: " › ")
        case .technique(let id):
            return schema.technique(id)?.name ?? id
        case .none:
            return schema.name
        }
    }

    /// Distinct tagged and suggested files under the focus.
    var focusCounts: (tagged: Int, suggested: Int) {
        let ids = focusedTechniqueIDs
        let tagged = Set(ids.flatMap { (self.tagged[$0] ?? []).map(\.id) })
        let suggested = Set(ids.flatMap { (suggestions[$0] ?? []).map(\.path) }).subtracting(tagged)
        return (tagged.count, suggested.count)
    }

    /// Round-robin over the focused techniques, so each shows near the top:
    /// tagged files first, then suggestions.
    private var orderedPaths: [String] {
        let ids = focusedTechniqueIDs
        var seen = Set<String>()
        var out: [String] = []
        for lists in [ids.map { (tagged[$0] ?? []).map(\.id) }, ids.map { (suggestions[$0] ?? []).map(\.path) }] {
            var round = 0
            while lists.contains(where: { $0.count > round }) {
                for list in lists where list.count > round && seen.insert(list[round]).inserted {
                    out.append(list[round])
                }
                round += 1
            }
        }
        return out
    }

    /// Tagged and suggested techniques of one image.
    func techniques(ofImage path: String) -> (tagged: Set<String>, suggested: Set<String>) {
        let tagged = techniquesByImage[path] ?? []
        var suggested = Set(suggestions.filter { $0.value.contains { $0.path == path } }.keys)
        suggested.formUnion((imageSuggestions[path] ?? []).map(\.path))
        return (tagged, suggested.subtracting(tagged))
    }

    /// The suggestion a grid badge offers: the focused technique when it's
    /// one of them, else the best.
    func badgeTechnique(for path: String) -> (technique: CompositionSchema.Technique, others: Int)? {
        guard let schema else {
            return nil
        }
        let ids = techniques(ofImage: path).suggested
        guard !ids.isEmpty else {
            return nil
        }
        let focused = focusedTechniqueIDs.first { ids.contains($0) }
        let best = focused ?? ids.max { score(path, $0) < score(path, $1) }
        guard let id = best, let technique = schema.technique(id) else {
            return nil
        }
        return (technique, ids.count - 1)
    }

    private func score(_ path: String, _ technique: String) -> Double {
        suggestions[technique]?.first { $0.path == path }?.score
            ?? imageSuggestions[path]?.first { $0.path == technique }?.score ?? 0
    }

    /// Recompute what's tagged, drop suggestions that got tagged, and hand
    /// the grid its files.
    func refresh() {
        guard let schema, let store else {
            return
        }
        let byTag = store.items(taggedWith: Set(schema.techniques.map(schema.tag(for:))))
        var tagged: [String: [FileItem]] = [:]
        var byImage: [String: Set<String>] = [:]
        for technique in schema.techniques {
            let items = byTag[schema.tag(for: technique)] ?? []
            tagged[technique.id] = items
            for item in items {
                byImage[item.id, default: []].insert(technique.id)
            }
        }
        self.tagged = tagged
        techniquesByImage = byImage
        for (id, hits) in suggestions {
            let have = Set((tagged[id] ?? []).map(\.id))
            suggestions[id] = hits.filter { !have.contains($0.path) }
        }
        for (path, hits) in imageSuggestions {
            imageSuggestions[path] = hits.filter { !(byImage[path]?.contains($0.path) ?? false) }
        }
        publish()
    }

    private func publish() {
        guard let store, store.mode == .schema else {
            return
        }
        store.showSchema(orderedPaths.map { URL(fileURLWithPath: $0) })
    }

    // MARK: Suggestions

    var canSuggest: Bool { !busy && (store?.classifyAvailable ?? false) }

    /// Suggestions for the focused techniques. `more` asks each for another step.
    func suggestForFocus(more: Bool = false) {
        guard let schema else {
            return
        }
        let ids = focusedTechniqueIDs
        let step = ids.count == 1 ? Self.singleStep : Self.batchStep
        for id in ids {
            let current = limits[id] ?? 0
            limits[id] = more ? max(current, step) + step : max(current, step)
        }
        suggestImages(for: ids.compactMap(schema.technique))
    }

    private func suggestImages(for techniques: [CompositionSchema.Technique]) {
        guard let schema, let store, canSuggest, !techniques.isEmpty else {
            return
        }
        // Every technique goes along as context: scores are relative to the
        // others, so one technique alone would have nothing to stand out from.
        let labels = schema.techniques.map { ClassifyLabel(id: $0.id, prompts: $0.prompts) }
        let only = techniques.map(\.id)
        let limits = self.limits
        let ask = techniques.map { limits[$0.id] ?? Self.batchStep }.max() ?? Self.batchStep
        let have = tagged.mapValues { Set($0.map(\.id)) }
        let minScore = imageMinScore
        run("Finding images…") { [weak self] in
            // Ask for extra: already tagged and rejected images are dropped after.
            guard let classes = await store.runClassify(labels: labels, only: only, perLabel: ask * 2,
                                                        minScore: minScore) else {
                return "No classify plugin answered"
            }
            guard let self else {
                return nil
            }
            var found = 0
            for cls in classes where schema.technique(cls.id) != nil {
                let skip = (have[cls.id] ?? []).union(self.rejected[cls.id] ?? [])
                let hits = Array(cls.hits.filter { !skip.contains($0.path) }.prefix(limits[cls.id] ?? Self.batchStep))
                self.suggestions[cls.id] = hits
                found += hits.count
            }
            self.publish()
            return found == 0 ? "No strong matches" : nil
        }
    }

    func suggestTechniques(forImage path: String) {
        guard let schema, let store, canSuggest else {
            return
        }
        let labels = schema.techniques.map { ClassifyLabel(id: $0.id, prompts: $0.prompts) }
        let minScore = techniqueMinScore
        run("Reading image…") { [weak self] in
            guard let classes = await store.runClassify(labels: labels, within: [path], perLabel: 1,
                                                        minScore: minScore) else {
                return "No classify plugin answered"
            }
            guard let self else {
                return nil
            }
            let have = self.techniquesByImage[path] ?? []
            let hits = classes.compactMap { cls in cls.hits.first.map { SearchHit(path: cls.id, score: $0.score) } }
                .filter { !have.contains($0.path) && !(self.rejected[$0.path]?.contains(path) ?? false) }
                .sorted { $0.score > $1.score }
            self.imageSuggestions[path] = hits
            return hits.isEmpty ? "Not indexed, or nothing stands out" : nil
        }
    }

    func accept(_ technique: CompositionSchema.Technique, paths: [String]) {
        guard let schema, let store, !paths.isEmpty else {
            return
        }
        store.addTag(schema.tag(for: technique), to: paths.map { URL(fileURLWithPath: $0) })
        forget(technique.id, paths: Set(paths))
    }

    /// Tag every suggestion under the focus with the technique it came from.
    func acceptAllInFocus() {
        guard let schema else {
            return
        }
        for id in focusedTechniqueIDs {
            if let technique = schema.technique(id), let hits = suggestions[id], !hits.isEmpty {
                accept(technique, paths: hits.map(\.path))
            }
        }
    }

    func reject(_ techniqueID: String, path: String) {
        rejected[techniqueID, default: []].insert(path)
        forget(techniqueID, paths: [path])
        publish()
    }

    func removeTag(_ technique: CompositionSchema.Technique, from path: String) {
        guard let schema, let store else {
            return
        }
        store.removeTag(schema.tag(for: technique), from: [URL(fileURLWithPath: path)])
    }

    func clearSuggestions() {
        suggestions = [:]
        imageSuggestions = [:]
        limits = [:]
        publish()
    }

    private func forget(_ techniqueID: String, paths: Set<String>) {
        suggestions[techniqueID]?.removeAll { paths.contains($0.path) }
        for path in paths {
            imageSuggestions[path]?.removeAll { $0.path == techniqueID }
        }
    }

    /// One plugin call at a time; the closure returns a status line or nil.
    private func run(_ label: String, _ work: @escaping () async -> String?) {
        busy = true
        status = label
        Task {
            let outcome = await work()
            busy = false
            status = outcome
            if autoSuggestPending {
                autoSuggestPending = false
                autoSuggest()
            }
        }
    }
}

// MARK: - Sidebar

/// The Schema tab's sidebar: the graph, then details for the focused node
/// and the selected image.
struct SchemaSidebar: View {
    @EnvironmentObject var store: TagStore
    @EnvironmentObject var model: SchemaModel

    var body: some View {
        if let schema = model.schema {
            VStack(spacing: 0) {
                SchemaPicker()
                Divider()
                SchemaGraphView(schema: schema)
                    .frame(maxHeight: .infinity)
                Divider()
                ScrollView {
                    SchemaDetails(schema: schema)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 230)
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 32)).foregroundStyle(.tertiary)
                Text(model.loadError ?? "No schema").font(.caption).foregroundStyle(.secondary)
                Button("Show Schemas Folder") { CompositionSchema.revealUserDirectory() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Loads another schema into the Theory view.
private struct SchemaPicker: View {
    @EnvironmentObject var model: SchemaModel

    var body: some View {
        HStack(spacing: 6) {
            Picker("Schema", selection: Binding(get: { model.schema?.id ?? "" }, set: { model.choose($0) })) {
                ForEach(model.schemas) { Text($0.name).tag($0.id) }
                Divider()
                Text("Show Schemas Folder…").tag(SchemaModel.folderTag)
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            Spacer()
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .help(model.schema?.source ?? "Load another schema")
    }
}

/// The left-to-right graph. Click a node to focus it; with one image
/// selected in the grid, its techniques light up instead.
private struct SchemaGraphView: View {
    @EnvironmentObject var store: TagStore
    @EnvironmentObject var model: SchemaModel
    let schema: CompositionSchema

    var body: some View {
        GeometryReader { geo in
            let layout = SchemaLayout(schema: schema, width: geo.size.width)
            let highlight = highlight
            ScrollView(.vertical) {
                ZStack(alignment: .topLeading) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { model.select(nil) }
                    edges(layout: layout, highlight: highlight)
                        .allowsHitTesting(false)
                    nodes(layout: layout, highlight: highlight)
                }
                .frame(width: layout.width, height: layout.height)
            }
        }
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    // MARK: Highlight

    /// One selected image wins: its techniques and everything they hang from.
    private var selectedImage: String? {
        store.selection.count == 1 ? store.selection.first : nil
    }

    private var highlight: SchemaHighlight {
        if let path = selectedImage {
            let links = model.techniques(ofImage: path)
            let ids = links.tagged.union(links.suggested)
            let chips = chips(reaching: ids)
            return SchemaHighlight(operations: Set(chips.map(\.operation)), chips: chips, techniques: ids)
        }
        switch model.focus {
        case .none:
            return .all
        case .operation(let id):
            let chips = Set((schema.operation(id)?.families ?? []).map { SchemaChip(operation: id, family: $0) })
            return SchemaHighlight(operations: [id], chips: chips, techniques: techniques(under: chips))
        case .family(let op, let family):
            let chip = SchemaChip(operation: op, family: family)
            return SchemaHighlight(operations: [op], chips: [chip], techniques: techniques(under: [chip]))
        case .technique(let id):
            let chips = chips(reaching: [id])
            return SchemaHighlight(operations: Set(chips.map(\.operation)), chips: chips, techniques: [id])
        }
    }

    private func techniques(under chips: Set<SchemaChip>) -> Set<String> {
        Set(chips.compactMap { schema.family($0.family) }.flatMap(schema.techniqueIDs(in:)))
    }

    private func chips(reaching techniques: Set<String>) -> Set<SchemaChip> {
        var out = Set<SchemaChip>()
        for op in schema.operations {
            for familyID in op.families {
                if let family = schema.family(familyID),
                   !techniques.isDisjoint(with: schema.techniqueIDs(in: family)) {
                    out.insert(SchemaChip(operation: op.id, family: familyID))
                }
            }
        }
        return out
    }

    // MARK: Edges

    private func edges(layout: SchemaLayout, highlight: SchemaHighlight) -> some View {
        let focused = !highlight.isAll
        return Canvas { context, _ in
            let dim = 0.07
            let idle = 0.3
            for op in schema.operations {
                guard let from = layout.operations[op.id] else {
                    continue
                }
                let color = Color(hex: op.color)
                for familyID in op.families {
                    let chip = SchemaChip(operation: op.id, family: familyID)
                    guard let to = layout.chips[chip], let family = schema.family(familyID) else {
                        continue
                    }
                    let lit = highlight.lit(chip: chip)
                    stroke(&context, from: CGPoint(x: from.x + SchemaLayout.operationRadius, y: from.y),
                           to: CGPoint(x: to.x - SchemaLayout.chipSize.width / 2, y: to.y),
                           color: color.opacity(focused ? (lit ? 1 : dim) : idle * 1.5),
                           dashed: false, width: lit && focused ? 1.6 : 1)
                    for techniqueID in schema.techniqueIDs(in: family) {
                        guard let end = layout.techniques[techniqueID] else {
                            continue
                        }
                        let litEdge = lit && highlight.lit(technique: techniqueID)
                        stroke(&context, from: CGPoint(x: to.x + SchemaLayout.chipSize.width / 2, y: to.y),
                               to: CGPoint(x: end.x - SchemaLayout.techniqueIcon / 2, y: end.y),
                               color: color.opacity(focused ? (litEdge ? 0.9 : dim * 0.6) : idle),
                               dashed: !schema.isPrimary(techniqueID, in: family),
                               width: litEdge && focused ? 1.4 : 0.8)
                    }
                }
            }
        }
    }

    /// A horizontal S-curve.
    private func stroke(_ context: inout GraphicsContext, from: CGPoint, to: CGPoint,
                        color: Color, dashed: Bool, width: CGFloat) {
        var path = Path()
        path.move(to: from)
        let midX = (from.x + to.x) / 2
        path.addCurve(to: to, control1: CGPoint(x: midX, y: from.y), control2: CGPoint(x: midX, y: to.y))
        context.stroke(path, with: .color(color),
                       style: StrokeStyle(lineWidth: width, lineCap: .round, dash: dashed ? [4, 3] : []))
    }

    // MARK: Nodes

    @ViewBuilder
    private func nodes(layout: SchemaLayout, highlight: SchemaHighlight) -> some View {
        let focused = !highlight.isAll
        ForEach(schema.operations) { op in
            if let point = layout.operations[op.id] {
                SchemaOperationNode(operation: op, selected: model.focus == .operation(op.id))
                    .opacity(!focused || highlight.lit(operation: op.id) ? 1 : 0.35)
                    .position(point)
                    .onTapGesture { model.select(.operation(op.id)) }
            }
        }
        ForEach(layout.chipOrder, id: \.self) { chip in
            if let point = layout.chips[chip], let family = schema.family(chip.family),
               let op = schema.operation(chip.operation) {
                SchemaChipNode(family: family, color: Color(hex: op.color),
                               lit: focused && highlight.lit(chip: chip),
                               selected: model.focus == .family(operation: op.id, family: family.id))
                    .opacity(!focused || highlight.lit(chip: chip) ? 1 : 0.35)
                    .position(point)
                    .onTapGesture { model.select(.family(operation: op.id, family: family.id)) }
            }
        }
        ForEach(schema.techniques) { technique in
            if let point = layout.techniques[technique.id] {
                let rowWidth = SchemaLayout.techniqueIcon + 6 + layout.labelWidth
                SchemaTechniqueRow(technique: technique,
                                   count: model.tagged[technique.id]?.count ?? 0,
                                   suggested: model.suggestions[technique.id]?.count ?? 0,
                                   labelWidth: layout.labelWidth,
                                   lit: focused && highlight.lit(technique: technique.id),
                                   selected: model.focus == .technique(technique.id))
                    .opacity(!focused || highlight.lit(technique: technique.id) ? 1 : 0.3)
                    .position(x: point.x - SchemaLayout.techniqueIcon / 2 + rowWidth / 2, y: point.y)
                    .onTapGesture { model.select(.technique(technique.id)) }
            }
        }
    }
}

private struct SchemaOperationNode: View {
    let operation: CompositionSchema.Operation
    let selected: Bool

    var body: some View {
        let color = Color(hex: operation.color)
        VStack(spacing: 2) {
            Image(systemName: operation.symbol)
                .font(.system(size: 10))
                .foregroundStyle(color)
            Text(operation.name)
                .font(.system(size: 10, design: .serif))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 3)
        }
        .frame(width: SchemaLayout.operationRadius * 2, height: SchemaLayout.operationRadius * 2)
        .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(Circle().strokeBorder(color, lineWidth: selected ? 2.5 : 1.2))
        .contentShape(Circle())
        .help(operation.name)
    }
}

private struct SchemaChipNode: View {
    let family: CompositionSchema.Family
    let color: Color
    let lit: Bool
    let selected: Bool

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: family.symbol).font(.system(size: 8))
            Text(family.name).font(.system(size: 9.5, weight: lit || selected ? .semibold : .regular))
                .lineLimit(1)
        }
        .frame(width: SchemaLayout.chipSize.width, height: SchemaLayout.chipSize.height)
        .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 3)
            .strokeBorder(color.opacity(lit || selected ? 1 : 0.5), lineWidth: selected ? 2 : 1))
        .contentShape(Rectangle())
    }
}

private struct SchemaTechniqueRow: View {
    let technique: CompositionSchema.Technique
    let count: Int
    let suggested: Int
    let labelWidth: CGFloat
    let lit: Bool
    let selected: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: technique.symbol)
                .font(.system(size: 11))
                .frame(width: SchemaLayout.techniqueIcon, height: SchemaLayout.techniqueIcon)
                .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
                .overlay(Circle().strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.4),
                                               lineWidth: selected ? 2 : 1))
            HStack(spacing: 4) {
                Text(technique.name)
                    .font(.system(size: 10.5, weight: lit || selected ? .semibold : .regular, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 2)
                if count > 0 {
                    Text("\(count)").font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary)
                }
                if suggested > 0 {
                    Text("+\(suggested)").font(.system(size: 9).monospacedDigit()).foregroundStyle(Color.accentColor)
                }
            }
            .frame(width: labelWidth, alignment: .leading)
        }
        .frame(height: SchemaLayout.rowHeight)
        .contentShape(Rectangle())
        .help(technique.definition)
    }
}

// MARK: - Details

private struct SchemaDetails: View {
    @EnvironmentObject var store: TagStore
    @EnvironmentObject var model: SchemaModel
    let schema: CompositionSchema

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            focusPanel
            if let path = store.selection.count == 1 ? store.selection.first : nil {
                Divider()
                imagePanel(path)
            }
        }
    }

    @ViewBuilder
    private var focusPanel: some View {
        switch model.focus {
        case .none:
            let used = schema.techniques.filter { !(model.tagged[$0.id] ?? []).isEmpty }.count
            let images = Set(model.tagged.values.flatMap { $0.map(\.id) }).count
            VStack(alignment: .leading, spacing: 6) {
                Text("\(images) images tagged across \(used) of \(schema.techniques.count) \(schema.techniqueLevel.lowercased())s")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Click \(schema.operationLevel.lowercased()), \(schema.familyLevel.lowercased()) or \(schema.techniqueLevel.lowercased()) nodes to see their images; select an image to see what it uses. Each \(schema.techniqueLevel.lowercased()) is a tag under “\(schema.tagPrefix)/”." + (schema.source.map { "\n\nFrom \($0)." } ?? ""))
                    .font(.caption).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if let error = model.loadError {
                    Text(error).font(.caption).foregroundStyle(.orange)
                }
            }
        case .operation(let id):
            if let op = schema.operation(id) {
                header(op.name, symbol: op.symbol, color: Color(hex: op.color), kind: schema.operationLevel)
                Text(op.families.compactMap(schema.family).map(\.name).joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .family(let op, let id):
            if let family = schema.family(id) {
                let operation = schema.operation(op)
                header(family.name, symbol: family.symbol, color: operation.map { Color(hex: $0.color) } ?? .secondary,
                       kind: operation.map { "\(schema.familyLevel) · \($0.name)" } ?? schema.familyLevel)
                if !family.secondary.isEmpty {
                    Text("Dashed links are secondary.")
                        .font(.caption).foregroundStyle(.tertiary)
                }
            }
        case .technique(let id):
            if let technique = schema.technique(id) {
                techniquePanel(technique)
            }
        }
    }

    private func techniquePanel(_ technique: CompositionSchema.Technique) -> some View {
        let tag = schema.tag(for: technique)
        let families = schema.families.filter { schema.techniqueIDs(in: $0).contains(technique.id) }
        return VStack(alignment: .leading, spacing: 6) {
            header(technique.name, symbol: technique.symbol, color: .accentColor, kind: schema.techniqueLevel)
            Text(technique.definition).font(.callout).fixedSize(horizontal: false, vertical: true)
            Text(families.map { $0.name + (schema.isPrimary(technique.id, in: $0) ? "" : " (secondary)") }
                    .joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            Text(tag).font(.caption.monospaced()).foregroundStyle(.tertiary).textSelection(.enabled)
            Button("Add to Query") {
                store.include(tag)
                store.show(ExplorePane.venn)
            }
            .controlSize(.small)
            .disabled((model.tagged[technique.id] ?? []).isEmpty)
            .help("Use “\(tag)” in the Venn diagrams")
        }
    }

    private func imagePanel(_ path: String) -> some View {
        let links = model.techniques(ofImage: path)
        let have = schema.techniques.filter { links.tagged.contains($0.id) }
        let suggested = schema.techniques.filter { links.suggested.contains($0.id) }
        return VStack(alignment: .leading, spacing: 5) {
            Text("SELECTED IMAGE").font(.caption2.monospaced()).foregroundStyle(.secondary)
            if have.isEmpty && suggested.isEmpty {
                Text("No techniques yet").font(.caption).foregroundStyle(.tertiary)
            }
            ForEach(have) { technique in
                HStack {
                    Label(technique.name, systemImage: technique.symbol).font(.callout)
                    Spacer()
                    Button {
                        model.removeTag(technique, from: path)
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove “\(schema.tag(for: technique))”")
                }
            }
            ForEach(suggested) { technique in
                HStack {
                    Label(technique.name, systemImage: technique.symbol)
                        .font(.callout).foregroundStyle(.secondary)
                    Image(systemName: "sparkles").font(.caption2).foregroundStyle(Color.accentColor)
                    Spacer()
                    Button {
                        model.accept(technique, paths: [path])
                    } label: {
                        Image(systemName: "checkmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Tag “\(schema.tag(for: technique))”")
                    Button {
                        model.reject(technique.id, path: path)
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Not this technique")
                }
            }
            Button {
                model.suggestTechniques(forImage: path)
            } label: {
                Label("Suggest Techniques", systemImage: "sparkles")
            }
            .controlSize(.small)
            .disabled(!model.canSuggest)
        }
    }

    private func header(_ title: String, symbol: String, color: Color, kind: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(kind.uppercased()).font(.caption2.monospaced()).foregroundStyle(.secondary)
            Label(title, systemImage: symbol)
                .font(.headline)
                .foregroundStyle(color)
        }
    }
}

// MARK: - Results bar, badges, empty state

struct SchemaBar: View {
    @EnvironmentObject var store: TagStore
    @EnvironmentObject var boards: BoardStore
    @EnvironmentObject var model: SchemaModel
    @Environment(\.openWindow) private var openWindow
    @Binding var thumbSize: CGFloat

    var body: some View {
        let counts = model.focusCounts
        let hasSuggestions = counts.suggested > 0
        HStack(spacing: 10) {
            Text(model.focusTitle).font(.headline).lineLimit(1)
            Text("\(counts.tagged) tagged" + (hasSuggestions ? " · \(counts.suggested) suggested" : ""))
                .foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if model.busy {
                ProgressView().controlSize(.small)
            }
            if let status = model.status {
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Button {
                model.suggestForFocus(more: hasSuggestions)
            } label: {
                Label(hasSuggestions ? "More" : "Suggest", systemImage: "sparkles")
            }
            .disabled(!model.canSuggest)
            .help(hasSuggestions
                  ? "Ask CLIP for more images per technique"
                  : "Ask CLIP for the images that best fit \(model.focus == nil ? "each technique" : model.focusTitle)")
            if hasSuggestions {
                Button("Tag All Suggested") { model.acceptAllInFocus() }
                    .help("Tag every suggestion here with the technique it was suggested for")
                Button("Clear") { model.clearSuggestions() }
                    .help("Drop the suggestions")
            }
            Button("New Board") { makeBoard() }
                .disabled(store.results.isEmpty)
                .help("Put these images on a mood board")
            Menu {
                Button("Edit “\(model.schema?.name ?? "Schema")”…") {
                    if let id = model.schema?.id {
                        CompositionSchema.openForEditing(id)
                    }
                }
                .disabled(model.schema == nil)
                Button("Show Schemas Folder") { CompositionSchema.revealUserDirectory() }
                Divider()
                Button("Reload Schemas") { model.reload() }
            } label: {
                Image(systemName: "doc.text")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Edit or reload the schema file")
            Divider().frame(height: 16)
            Slider(value: $thumbSize, in: 90...280).frame(width: 110)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func makeBoard() {
        let name = model.focusTitle
        Task { @MainActor in
            if let id = await boards.createFromResults(store, name: name) {
                openWindow(id: "board", value: id)
            }
        }
    }
}

/// On a suggested image in the grid: which technique, and ✓ / ✕.
struct SchemaSuggestionBadge: View {
    @EnvironmentObject var model: SchemaModel
    let path: String
    var large = false

    var body: some View {
        if let badge = model.badgeTechnique(for: path) {
            HStack(spacing: 4) {
                Image(systemName: "sparkles")
                Text(badge.technique.name + (badge.others > 0 ? " +\(badge.others)" : ""))
                    .lineLimit(1)
                Button {
                    model.accept(badge.technique, paths: [path])
                } label: {
                    Image(systemName: "checkmark.circle.fill")
                }
                .buttonStyle(.plain)
                .help("Tag “\(badge.technique.name)”")
                Button {
                    model.reject(badge.technique.id, path: path)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .help("Not \(badge.technique.name)")
            }
            .font(large ? .callout : .system(size: 10))
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(Capsule().fill(Color.black.opacity(0.6)))
            .padding(.bottom, large ? 0 : 22)
        }
    }
}

/// Context-menu items for a grid file in the Schema tab.
struct SchemaContextItems: View {
    @EnvironmentObject var model: SchemaModel
    let path: String

    var body: some View {
        if let schema = model.schema {
            let links = model.techniques(ofImage: path)
            let suggested = schema.techniques.filter { links.suggested.contains($0.id) }
            ForEach(suggested) { technique in
                Button("Tag as \(technique.name)") { model.accept(technique, paths: [path]) }
            }
            ForEach(suggested) { technique in
                Button("Not \(technique.name)") { model.reject(technique.id, path: path) }
            }
            Button("Suggest Techniques") { model.suggestTechniques(forImage: path) }
                .disabled(!model.canSuggest)
            Divider()
        }
    }
}

struct SchemaEmptyState: View {
    @EnvironmentObject var store: TagStore
    @EnvironmentObject var model: SchemaModel

    var body: some View {
        if model.busy {
            ProgressView()
        } else {
            Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 40)).foregroundStyle(.tertiary)
            Text("No images for \(model.focusTitle) yet").foregroundStyle(.secondary)
            Text(store.classifyAvailable
                 ? "Tag images “\(model.schema?.tagPrefix ?? "Concepts")/…”, or press Suggest for CLIP’s picks"
                 : "Tag images “\(model.schema?.tagPrefix ?? "Concepts")/…”, or enable Overlap CLIP Search for suggestions")
                .font(.caption).foregroundStyle(.tertiary)
            if store.classifyAvailable {
                Button {
                    model.suggestForFocus()
                } label: {
                    Label("Suggest", systemImage: "sparkles")
                }
                .padding(.top, 4)
            }
        }
    }
}
