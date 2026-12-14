import SwiftUI

/// A visual-rhetoric schema: operations (what a picture does to the viewer)
/// draw on families of principles, which hold techniques. Techniques are plain
/// tags (`<tagPrefix>/<technique name>`), so a schema needs no storage of its
/// own: the graph comes from this file, the images from Finder tags.
///
/// Every `Schemas/*.json` in the bundle is a schema, named by its file. A file
/// of the same name in `Application Support/Overlap/Schemas` overrides it
/// (Edit Schema…), and any other file there adds one.
struct CompositionSchema: Codable, Identifiable {
    struct Operation: Codable, Identifiable {
        let id: String
        let name: String
        let symbol: String
        let color: String          // #RRGGBB
        let families: [String]     // family ids, left to right
    }

    struct Family: Codable, Identifiable {
        let id: String
        let name: String
        let symbol: String
        let primary: [String]      // technique ids: solid edges
        let secondary: [String]    // technique ids: dashed edges
    }

    struct Technique: Codable, Identifiable {
        let id: String
        let name: String
        let symbol: String
        let definition: String
        let prompts: [String]      // CLIP phrasings, averaged
    }

    /// What the three columns are called, when not operation / family / technique.
    struct Levels: Codable {
        var operation: String?
        var family: String?
        var technique: String?
    }

    /// The file name without extension; not stored in the file.
    var id = ""
    let name: String
    let tagPrefix: String
    var source: String?
    var levels: Levels?
    let operations: [Operation]
    let families: [Family]
    let techniques: [Technique]

    private enum CodingKeys: String, CodingKey {
        case name, tagPrefix, source, levels, operations, families, techniques
    }

    var operationLevel: String { levels?.operation ?? "Operation" }
    var familyLevel: String { levels?.family ?? "Family" }
    var techniqueLevel: String { levels?.technique ?? "Technique" }

    func tag(for technique: Technique) -> String { tagPrefix + "/" + technique.name }

    func family(_ id: String) -> Family? { families.first { $0.id == id } }
    func technique(_ id: String) -> Technique? { techniques.first { $0.id == id } }
    func operation(_ id: String) -> Operation? { operations.first { $0.id == id } }

    /// Every technique a family links to, primary first.
    func techniqueIDs(in family: Family) -> [String] { family.primary + family.secondary }

    func isPrimary(_ techniqueID: String, in family: Family) -> Bool { family.primary.contains(techniqueID) }

    // MARK: Loading

    static var userDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Overlap/Schemas", isDirectory: true)
    }

    static var bundledURLs: [URL] {
        let urls = Bundle.main.urls(forResourcesWithExtension: "json", subdirectory: "Schemas")
            ?? Bundle.main.urls(forResourcesWithExtension: "json", subdirectory: nil) ?? []
        return urls.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func userURLs() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: userDirectory, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Bundled schemas in file order (user copies win), then the user's own.
    /// A broken user copy falls back to the bundled one, with a warning.
    static func loadAll() -> (schemas: [CompositionSchema], errors: [String]) {
        var errors: [String] = []
        var bundled: [String: CompositionSchema] = [:]
        var order: [String] = []
        for url in bundledURLs {
            let id = url.deletingPathExtension().lastPathComponent
            if let schema = try? decode(url, id: id) {
                bundled[id] = schema
                order.append(id)
            }
        }
        var user: [String: CompositionSchema] = [:]
        for url in userURLs() {
            let id = url.deletingPathExtension().lastPathComponent
            do {
                user[id] = try decode(url, id: id)
                if bundled[id] == nil {
                    order.append(id)
                }
            } catch {
                errors.append("\(url.lastPathComponent) couldn’t be read (\(error.localizedDescription)).")
            }
        }
        if order.isEmpty {
            errors.append("No schema found.")
        }
        return (order.compactMap { user[$0] ?? bundled[$0] }, errors)
    }

    private static func decode(_ url: URL, id: String) throws -> CompositionSchema {
        var schema = try JSONDecoder().decode(CompositionSchema.self, from: Data(contentsOf: url))
        schema.id = id
        return schema
    }

    /// Copy a bundled schema out for editing (once), then open it.
    static func openForEditing(_ id: String) {
        let fm = FileManager.default
        let target = userDirectory.appendingPathComponent(id + ".json")
        try? fm.createDirectory(at: userDirectory, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: target.path),
           let bundled = bundledURLs.first(where: { $0.deletingPathExtension().lastPathComponent == id }) {
            try? fm.copyItem(at: bundled, to: target)
        }
        NSWorkspace.shared.open(target)
    }

    /// Where a new schema file goes.
    static func revealUserDirectory() {
        try? FileManager.default.createDirectory(at: userDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([userDirectory])
    }
}

extension Color {
    init(hex: String) {
        let value = UInt64(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x888888
        self.init(red: Double((value >> 16) & 0xFF) / 255,
                  green: Double((value >> 8) & 0xFF) / 255,
                  blue: Double(value & 0xFF) / 255)
    }
}

// MARK: - Focus

/// The clicked node. Everything connected to it lights up, and the results
/// show its techniques' images.
enum SchemaFocus: Hashable {
    case operation(String)
    case family(operation: String, family: String)
    case technique(String)
}

/// One family chip: families repeat under each operation that uses them.
struct SchemaChip: Hashable {
    let operation: String
    let family: String
}

/// The lit part of the graph. Nil sets mean "everything".
struct SchemaHighlight {
    var operations: Set<String>?
    var chips: Set<SchemaChip>?
    var techniques: Set<String>?

    static let all = SchemaHighlight()

    var isAll: Bool { operations == nil && chips == nil && techniques == nil }

    func lit(operation id: String) -> Bool { operations?.contains(id) ?? true }
    func lit(chip: SchemaChip) -> Bool { chips?.contains(chip) ?? true }
    func lit(technique id: String) -> Bool { techniques?.contains(id) ?? true }
}

// MARK: - Layout

/// Fixed positions for the sidebar's left-to-right graph: operations, their
/// family chips, then one technique per row (ordered by where their chips
/// sit, to keep edges short). The columns spread out as the sidebar widens.
struct SchemaLayout {
    static let top: CGFloat = 16
    static let rowHeight: CGFloat = 30
    static let operationRadius: CGFloat = 25
    static let chipSize = CGSize(width: 70, height: 20)
    static let techniqueIcon: CGFloat = 24

    let width: CGFloat
    let height: CGFloat
    let operationX: CGFloat
    let chipX: CGFloat
    let techniqueX: CGFloat
    let labelWidth: CGFloat
    let operations: [String: CGPoint]
    let chips: [SchemaChip: CGPoint]
    let chipOrder: [SchemaChip]
    let techniques: [String: CGPoint]

    init(schema: CompositionSchema, width: CGFloat) {
        // Chip → technique edges fan out much more, so that gap gets more room.
        let operationGap = min(max((width - 320) * 0.15, 14), 40)
        let techniqueGap = min(max((width - 300) * 0.35, 24), 90)
        let operationX = 6 + Self.operationRadius
        let chipX = operationX + Self.operationRadius + operationGap + Self.chipSize.width / 2
        let techniqueX = chipX + Self.chipSize.width / 2 + techniqueGap + Self.techniqueIcon / 2
        let span = CGFloat(schema.techniques.count) * Self.rowHeight

        let chipOrder = schema.operations.flatMap { op in
            op.families.map { SchemaChip(operation: op.id, family: $0) }
        }
        var chips: [SchemaChip: CGPoint] = [:]
        let chipStep = span / CGFloat(max(chipOrder.count, 1))
        for (i, chip) in chipOrder.enumerated() {
            chips[chip] = CGPoint(x: chipX, y: Self.top + chipStep * (CGFloat(i) + 0.5))
        }

        var operations: [String: CGPoint] = [:]
        for op in schema.operations {
            let ys = chipOrder.filter { $0.operation == op.id }.compactMap { chips[$0]?.y }
            let y = ys.isEmpty ? Self.top + span / 2 : (ys.min()! + ys.max()!) / 2
            operations[op.id] = CGPoint(x: operationX, y: y)
        }

        var techniques: [String: CGPoint] = [:]
        for (i, id) in Self.barycentricOrder(schema: schema, chips: chips).enumerated() {
            techniques[id] = CGPoint(x: techniqueX, y: Self.top + Self.rowHeight * (CGFloat(i) + 0.5))
        }

        self.width = width
        self.height = span + 2 * Self.top
        self.operationX = operationX
        self.chipX = chipX
        self.techniqueX = techniqueX
        self.labelWidth = max(60, width - techniqueX - Self.techniqueIcon / 2 - 10)
        self.operations = operations
        self.chips = chips
        self.chipOrder = chipOrder
        self.techniques = techniques
    }

    /// Each technique at the mean y of the chips linking to it (primary links
    /// weigh double), then sorted: the classic crossing-reduction heuristic.
    private static func barycentricOrder(schema: CompositionSchema, chips: [SchemaChip: CGPoint]) -> [String] {
        var sum: [String: CGFloat] = [:]
        var weight: [String: CGFloat] = [:]
        for (chip, point) in chips {
            guard let family = schema.family(chip.family) else {
                continue
            }
            for id in schema.techniqueIDs(in: family) {
                let w: CGFloat = schema.isPrimary(id, in: family) ? 2 : 1
                sum[id, default: 0] += point.y * w
                weight[id, default: 0] += w
            }
        }
        let indexed = schema.techniques.enumerated().map { index, technique -> (String, CGFloat, Int) in
            let w = weight[technique.id] ?? 0
            return (technique.id, w > 0 ? sum[technique.id]! / w : .greatestFiniteMagnitude, index)
        }
        return indexed.sorted { $0.1 < $1.1 || ($0.1 == $1.1 && $0.2 < $1.2) }.map(\.0)
    }
}
