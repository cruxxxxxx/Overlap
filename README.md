<div align="center">

<img src="Resources/icon-1024.png" width="120" alt="Overlap icon">

# Overlap

**Tag and query any file with native macOS Finder tags — boolean/Venn queries, on-device semantic search, mood boards, connected services like Are.na, and content-based suggestions.**

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
&nbsp;![macOS 13+](https://img.shields.io/badge/macOS-13%2B-black)
&nbsp;![Swift 5](https://img.shields.io/badge/Swift-5-orange)

</div>

Overlap reads and writes real macOS tags (`com.apple.metadata:_kMDItemUserTags`), so everything stays interoperable with Finder, Spotlight, and other tag tools — nothing is locked in a private database. It works on **any file type** (images, video, audio, PDFs, text, archives, even folders), not just photos.

<div align="center">

![Venn query demo](docs/demo-15fps.gif)

</div>

## Screenshots

| Explore — Venn diagrams | Tags — grid + preview |
|---|---|
| ![Diagram](docs/screenshots/explore-venn.png) | ![Grid](docs/screenshots/grid-preview.png) |
| **Queue — intake & drill** | **Explore — tag map** |
| ![Queue](docs/screenshots/queue.png) | ![Tag map](docs/screenshots/tag-map.png) |

## Features

- **Boolean & Venn queries** — tri-state tag chips (include / exclude / off) with **All** (AND), **Any** (OR), **Exact** (only these tags), and multi-diagram **Groups** (`(A OR B) AND C`). Paint regions of a Venn diagram to select exact intersections; the diagram is laid out from the real data.
- **Saved queries** — name and reuse a whole Venn setup (diagrams + excludes).
- **More than tags in a Venn** — a circle can be a semantic search, "like these images", a file type, an extension or a year. Right-click any region to show only it, exclude it, select it, tag it or make a board from it. A plain sentence spells out the query.
- **Find Similar** (⌘L) — right-click images and get your library ranked by likeness. Works on connected-service previews too.
- **Find Duplicates** (⌘⇧D) — byte-identical copies plus resized or recompressed ones, side by side with size and resolution. Keep one (the others go to the Trash, their tags move onto it), merge tags only, or mark "not duplicates".
- **Any file type** — images, video (inline playback), audio, PDFs, text, archives, and folders. Filter results by **kind** or **extension**.
- **Live results grid** — QuickLook thumbnails (ImageIO fallback for odd files), animated GIFs, adjustable size, multi-select, keyboard navigation.
- **Split preview** — a large live preview with per-type info (resolution, duration, size, dates) and image EXIF (camera, lens, exposure).
- **Slideshow** — auto-advancing preview over the results, arrow-key nav, interval + shuffle.
- **Fast tagging** — quick-tag bar (`T`, type-ahead), drag-onto-tag, click-to-apply; create / rename / **merge** / delete tags.
- **Queue** — watch folders for untagged files, tag them, then **Apply** to move them into your library. Configurable depth and **Finder-style drill-in**.
- **Tag suggestions** — content-based suggestions from a plugin extension point (see [Plugins](#plugins)).
- **Semantic search** — press ⌘F, type "girl with spiral hair", hit ⏎ and get ranked matches from every image in your scope and watched folders, tagged or not. Combine it with the tag query to narrow by relevance. Powered by the bundled MobileCLIP plugin; it downloads ~200 MB of Apple's Core ML models the first time it runs, then everything stays on-device.
- **Export results as a folder** (⌘⇧E) — turn any query (tags, search, or both) into a real Finder folder for upload dialogs and other apps. Files are APFS copy-on-write clones by default (instant, no extra disk until edited) or hard links; a `.overlap-query.json` manifest records the query that produced it.
- **Mood boards** — turn any query into a free-form canvas in its own window: drag, resize, align and snap tiles; add notes, labels and boxes; pull a color palette from the images; export as an image or a folder. Boards remember their query, so **Refresh** adds new matches (files you removed stay off).
- **Connected services** — browse, import and sync collections from external image services, and send files back; ships with **Are.na**. Browse your feed, followed channels and any channel by link right in the main grid (Space for Quick Look), drag blocks onto your tags to save them, or import whole channels (tagged `arena/<Channel>`, stored as real files), link a board to a channel and sync both ways, or publish a board as a new channel. Tokens stay in the keychain; hidden files never leave your Mac, and every send is confirmed.
- **Tag colors** — Finder's tag colors show in the sidebar and on chips; set one from a tag's menu and every file gets it, so Finder matches. Overlap keeps colors intact when it edits tags.
- **Hidden tags** — passcode- or Touch ID-gated sensitive tags with per-tag default include/exclude, auto-lock, and an optional **encrypted vault** (AES-256 disk image) so hidden files are unreadable outside Overlap. With the vault on, hidden files can opt into search, suggestions and their own Discover feed; their plugin index lives inside the vault.
- **Theory** — Explore ▸ Theory (⇧⌘K) lays your images over a visual vocabulary: **Concepts** (operations → principles → techniques like leading lines or gaze cues) or Christian Leborg's **Visual Grammar** (point, line, rhythm, balance…). Click a node and CLIP suggests images that fit; accept one to tag it `Concepts/…` or `Visual Grammar/…`. Add your own theories as JSON.
- **Undo/redo** across every mutation (⌘Z / ⌘⇧Z), plus Stats, Fix Extension, Reveal, Export, and drag-out to other apps.

## Install

Download the notarized build from the **[latest release](https://github.com/cruxxxxxx/Overlap/releases/latest)**, unzip, and launch. macOS 13+.

## Build

Requires Xcode 15+ (macOS 13+). The project is generated with [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```sh
brew install xcodegen
xcodegen generate
open Overlap.xcodeproj      # ⌘R
```

Overlap runs unsandboxed so it can read and write Finder tags across your folders.

## Usage

1. Point it at a folder (toolbar folder button, default `~/Pictures`). Spotlight must have indexed the scope for tags to appear.
2. Filter by clicking sidebar tags (cycle include → exclude → off), or paint Venn regions under **Explore ▸ Venn** at the top of the sidebar (⌘D). Or wander: the **Discover** button on the results bar (⌘3) shows an endless feed of images, random at first, then steered by what you like and look at. The profile stays on your Mac. Narrow by file **Type** as needed.
3. Select files, press **T**, type a tag, ⏎ — tags are written to the files, so Finder and Spotlight see them immediately.
4. **Queue**: add watched folders, set the subfolder depth, tag the untagged items, then **Apply** to move them into your library.
5. **Search**: ⌘F, describe what you're looking for, ⏎. The first run downloads the models and indexes your images in the background (progress shows above the grid); later launches only index what changed. Escape clears the search.
6. **Export**: with results on screen, ⌘⇧E creates a folder holding all of them — handy when a web form wants "choose a folder" and your query isn't one.

> Tags live on the files. Deleting a tag in Overlap removes it everywhere — Finder, Spotlight, other tools.

## Architecture

- **Catalog** — an `NSMetadataQuery` (`kMDItemUserTags LIKE '*'`) finds every tagged item of any type. Metadata is parsed off the main thread and cached to `~/Library/Application Support/Overlap/`, so tags appear instantly on the next launch. Firmlink path aliases (`/Users` vs `/System/Volumes/Data/Users`) are canonicalized to avoid duplicates.
- **One model** — `TagStore` is the single source of truth. The query is a list of `VennGroup`s evaluated as **sum-of-products**: `OR` starts a clause, `AND` binds diagrams within it. Sidebar, chips, Venn, and saved queries all edit this one model.
- **Venn layout** — deterministic, data-driven geometry (`VennLayout.swift`): each pair of circles targets a distance from its real overlap, then relaxation + hard constraints settle it. It's SwiftUI-free, so a headless validator (`scripts/validate-venn.swift`) can replay the exact layout and check every selected region renders.
- **Tag I/O** — writes go through `URLResourceValues.tagNames`; every mutation is undoable.

## Plugins

Tag suggestions, semantic search and connected services come from an **out-of-process plugin system** — standalone executables, in any language, discovered at runtime. Overlap pipes a JSON request to a plugin's stdin and reads the answer from stdout, so model and service logic ship separately from the app, which knows nothing about any particular service. Three plugins are bundled:

- **overlap-suggest** (Tag Suggestions) — Apple Vision: visual similarity, face identities, scene labels, OCR, fused with your own tag co-occurrence.
- **overlap-clip** (Search) — MobileCLIP-S2 text→image search over every image in scope, plus Find Similar and near-duplicate detection from the same index.
- **overlap-arena** (Connected Services) — Are.na: browse, import, sync, send, and publish channels.

→ **[How to write a plugin](docs/PLUGINS.md).**

## Credits

Inspired by **[Tagception](https://madebyevan.com/tagception/)** by **[Evan Wallace](https://madebyevan.com/)** — the project that showed how good a Finder-tag browser can feel.

## License

Overlap is free software under the **[GNU GPL v3.0](LICENSE)**. You may use, study, share, and modify it; any derivative you distribute must also be open source under the GPL. Free, forever.
