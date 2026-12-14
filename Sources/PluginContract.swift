import Foundation

/// The wire contract between Overlap and out-of-process suggestion plugins.
///
/// A plugin is any standalone executable discovered under the Plugins dir with a
/// `manifest.json`. Overlap writes a `SuggestRequest` (JSON) to the plugin's
/// stdin and reads a `SuggestResponse` (JSON) from its stdout. Nothing here is
/// shared as a library — the contract IS the JSON, so plugins can be written in
/// any language. Bump `PluginProtocol.version` on a breaking change.
///
/// Environment: `OVERLAP_PLUGIN_CACHE` is where a plugin keeps what it learns
/// about files; `OVERLAP_PLUGIN_SHARED_CACHE` is for file-free assets (config,
/// models). With `OVERLAP_PLUGIN_CACHE_STRICT=1` the cache root sits inside the
/// vault (mounted at `OVERLAP_PLUGIN_CACHE_VOLUME`): if the root is missing or
/// not on that volume, exit without creating anything. Only `"local": true`
/// plugins are run there. That flag is the plugin's own promise: Overlap can't
/// stop a plugin from writing elsewhere, so install only local plugins you trust. Never persist a `similarTo` source the request's
/// library didn't include.
enum PluginProtocol { static let version = 1 }

// MARK: - Request (host → plugin stdin)

struct SuggestRequest: Codable {
    var protocolVersion = PluginProtocol.version
    var files: [RequestFile]          // the targets to suggest tags FOR
    var knownTags: [String]?          // sent only when manifest.wantsKnownTags
    var library: [LibraryItem]?       // sent only when manifest.wantsLibrary
    var settings: [String: SettingValue]?  // merged values for manifest.settings keys
    var query: String? = nil          // search plugins only: free-text query; nil = index warm-up
    var similarTo: [String]? = nil    // `similar` plugins only: rank by likeness to these images
    var duplicates: DuplicatesQuery? = nil  // `duplicates` plugins only: near-identical pairs
    var explore: ExploreQuery? = nil  // `explore` plugins only: candidates for the Explore page
    var classify: ClassifyQuery? = nil  // `classify` plugins only: zero-shot images per label
}

/// One Explore draw. Vectors are base64 little-endian Float32 at the index's
/// dimension, already normalized.
struct ExploreQuery: Codable {
    var tastes: [Data]        // the top `perTaste` matches for each of these
    var avoid: [Data]         // matches near these are pushed down
    var exclude: [String]     // never return these paths
    var roots: [String]       // only files under these folders
    var perTaste: Int
    var random: Int           // this many uniform random picks as well
    var within: [String]?     // only these paths
}

struct ExploreCandidateWire: Codable {
    let path: String
    let score: Double
    let taste: Int?           // index into `tastes`; nil = a random pick
    let vector: Data
}

struct ExploreResult: Codable {
    let model: String         // which encoder made the vectors; others don't compare
    let candidates: [ExploreCandidateWire]
}

/// Near-duplicate scan: pairs scoring at least `threshold` (plugin-defined,
/// cosine for overlap-clip), among `paths` when given, else the whole index.
struct DuplicatesQuery: Codable {
    var threshold: Double
    var paths: [String]?
}

struct DuplicatePair: Codable, Hashable {
    let a: String
    let b: String
    let score: Double
}

/// Zero-shot labelling over the plugin's index: for each label, the images
/// under `roots` that fit it best. `score` on a hit is plugin-defined; for
/// overlap-clip it's a z-score (how unusual the image is for that label), and
/// `minScore` is on the same scale. `within` narrows the hits only; `only`
/// names the labels to answer, the rest are context for the scoring.
struct ClassifyQuery: Codable {
    var labels: [ClassifyLabel]
    var roots: [String]
    var exclude: [String]
    var within: [String]?
    var perLabel: Int
    var minScore: Double
    var only: [String]? = nil
}

struct ClassifyLabel: Codable {
    let id: String
    let prompts: [String]     // phrasings of one idea, averaged
}

struct ClassifyClass: Codable {
    let id: String
    let hits: [SearchHit]     // best first
}

// MARK: - Plugin-declared settings (rendered by the host's Plugin Settings UI)

/// A JSON scalar setting value — bool, number, or string. Tolerant decode so any
/// language's JSON maps cleanly.
enum SettingValue: Codable, Hashable {
    case bool(Bool), number(Double), string(String)

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let n = try? c.decode(Double.self) { self = .number(n); return }
        self = .string(try c.decode(String.self))
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        }
    }

    var boolValue: Bool? { if case .bool(let b) = self { return b }; return nil }
    var numberValue: Double? { if case .number(let n) = self { return n }; return nil }
    var stringValue: String? { if case .string(let s) = self { return s }; return nil }
}

/// One tunable a plugin exposes. The host renders bool → toggle, number → slider
/// (min/max/step), choice → picker; groups by `section`; and injects the merged
/// values into every request's `settings`.
struct PluginSetting: Codable {
    let key: String
    let type: String                 // "bool" | "number" | "choice"
    let label: String
    var help: String? = nil
    var section: String? = nil
    var min: Double? = nil
    var max: Double? = nil
    var step: Double? = nil
    var choices: [Choice]? = nil
    let defaultValue: SettingValue

    struct Choice: Codable { let value: String; let label: String }

    enum CodingKeys: String, CodingKey {
        case key, type, label, help, section, min, max, step, choices
        case defaultValue = "default"
    }
}

struct RequestFile: Codable {
    let path: String
    let kind: String                  // FileKind.rawValue
    let ext: String
    let tags: [String]
    let size: Int64?
    let modDate: Date?
    let createdDate: Date?
}

/// One already-tagged file in the corpus — a plugin's training / neighbor set.
/// Clustering plugins embed these (reading pixels from `path` themselves) and
/// suggest the tags of the nearest matches; `modDate` lets them cache by file.
struct LibraryItem: Codable {
    let path: String
    let kind: String
    let tags: [String]
    let modDate: Date?
}

// MARK: - Response (plugin stdout → host)

/// Every field past `protocolVersion` is optional on purpose: synthesized
/// Decodable ignores default values, so a search plugin answering only `hits`
/// (or a suggest plugin that has never heard of `hits`) must still decode.
struct SuggestResponse: Codable {
    let protocolVersion: Int?
    let suggestions: [RawSuggestion]?
    var hits: [SearchHit]? = nil      // search plugins: ranked matches for `query`
    var indexedCount: Int? = nil      // search plugins: images in the persisted index
    var pairs: [DuplicatePair]? = nil // duplicates plugins: pairs at or above the threshold
    var explore: ExploreResult? = nil // explore plugins: the candidate pool
    var classes: [ClassifyClass]? = nil // classify plugins: hits per label
}

/// One ranked search match. `score` is plugin-defined (CLIP cosine for
/// overlap-clip); the host only orders by it.
struct SearchHit: Codable, Hashable {
    let path: String
    let score: Double
}

struct RawSuggestion: Codable {
    let path: String                  // must match a request file path, else dropped
    let tag: String
    let confidence: Double            // 0…1, clamped host-side
    let source: String?               // optional; host overrides with the plugin name
    var group: Bool? = nil            // true: a cluster handle to name, not a tag to apply
}

// MARK: - Merged result the UI consumes

struct TagSuggestion: Identifiable, Hashable {
    let tag: String
    let confidence: Double
    let source: String                // plugin display name
    let paths: Set<String>            // which selected files it applies to
    var isGroup: Bool = false         // true: a cluster handle — select its members and
                                      // name them, rather than applying `tag` literally
    var id: String { tag }
}

// MARK: - Manifest

struct PluginManifest: Codable {
    let name: String
    let id: String
    let version: String
    var protocolVersion = 1
    let exec: String                  // executable path, relative to the manifest dir
    var handles: [String] = ["*"]     // FileKind rawValues, or ["*"] for all kinds
    var batch = true                  // true: one call for all targets; false: per-file
    var wantsKnownTags = false
    var wantsLibrary = false          // receive the full tagged corpus
    var timeoutMs = 5000
    var settings: [PluginSetting]? = nil   // tunables the host renders + injects
    // Optional (not defaulted) so every existing manifest keeps decoding.
    var capabilities: [String]? = nil      // "suggest" (default), "search", "explore", and/or "source"
    var queryTimeoutMs: Int? = nil         // search plugins: per-query budget (index uses timeoutMs)
    var source: SourceInfo? = nil          // source plugins: how the host presents the provider
    var secrets: [PluginSecret]? = nil     // credentials the host keeps in the keychain
    var local: Bool? = nil                 // true: never sends data off the Mac; may index hidden files
}

/// A manifest paired with its resolved on-disk location.
struct DiscoveredPlugin: Identifiable {
    let manifest: PluginManifest
    let dir: URL
    let execURL: URL
    var id: String { manifest.id }

    func handles(_ kind: FileKind) -> Bool {
        manifest.handles.contains("*") || manifest.handles.contains(kind.rawValue)
    }

    /// Declared capabilities; a manifest without the key is a classic suggester.
    var capabilities: [String] { manifest.capabilities ?? ["suggest"] }
    func supports(_ capability: String) -> Bool { capabilities.contains(capability) }

    /// Only plugins that declare themselves local, and talk to no service,
    /// may work in the vault partition.
    var mayUseVault: Bool { manifest.local == true && !supports("source") }
}

// MARK: - Shared JSON coders (ISO-8601 dates so any language can parse)

enum PluginCoder {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private static let wholeSeconds = ISO8601DateFormatter()
    private static let fractionalSeconds: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// ISO 8601 with or without fractional seconds (services send both).
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = wholeSeconds.date(from: text) ?? fractionalSeconds.date(from: text) {
                return date
            }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Not an ISO 8601 date: \(text)"))
        }
        return d
    }()
}
