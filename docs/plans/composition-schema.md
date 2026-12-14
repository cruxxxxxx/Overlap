# Composition Schema: a visual-rhetoric map over your images

Status: first version built 2026-11-30, to iterate by use. Inspired by a
node-graph explainer that ties operations → principle families → techniques →
example images. No new index: techniques are Finder tags, suggestions come from
overlap-clip's existing vectors.

## Model
- **Schema files**: every `Resources/Schemas/*.json` is a schema, named by
  its file; the tab's picker switches between them (remembered). Bundled:
  `concepts.json`, shown as Concepts (the node-graph explainer: operations → families →
  techniques) and `visual-grammar.json` (Christian Leborg, *Visual Grammar*,
  2006: parts → sections → 61 concepts, a plain tree, tags under
  `Visual Grammar/`). Edit “…” copies the shown one to
  `~/Library/Application Support/Overlap/Schemas/<id>.json`, which wins from
  then on; any other JSON there adds a schema. Reload Schemas picks up edits.
  A broken copy falls back to the bundled one with a warning. Optional
  `source` and `levels` (`{operation, family, technique}`) rename the columns.
- **Composition's fidelity**: names are all those legible in the source
  screenshots; which family links which technique, and primary vs secondary,
  is inferred (the edges weren't readable), as are Differentiate's and Infer's
  chip lists past the screenshot edges.
- **Leborg's tag names** swap his `/` for `&` (`Symmetry & asymmetry`), since
  `/` nests tags; his two "Direction" entries become `Direction of movement`
  (Activities) and `Direction` (Relations). Definitions are paraphrased.
- **Operations** (Differentiate, Group, Sequence, Infer) each list the families
  they draw on, left to right. A family repeats under every operation that uses it.
- **Families** (Feature, Grouping, Space, Social, Semantic, Cultural) link to
  techniques as `primary` (solid edge) or `secondary` (dashed edge). That
  strength lives in the schema, not on images.
- **Techniques** carry a symbol, a one-line definition and 2–3 CLIP prompts.
  An image uses a technique when it has the tag `<tagPrefix>/<name>`, e.g.
  `Concepts/Leading lines`, so Tag Map, Venn, saved queries and export all
  work on them unchanged.

## Theory view (Explore ▸ Theory)
- The sidebar is Tags | Explore; Explore holds Venn (the query diagrams,
  ⌘D) and Theory (⇧⌘K), in a row that folds away when the pointer leaves
  the header. A dropdown above the tree picks the schema. Its own
  mode, like Explore: THE query is untouched.
- Sidebar: the graph flowing left to right (operations → family chips →
  one technique per row, ordered by the mean position of their chips to
  shorten edges). Technique rows show tagged count and `+n` suggestions.
  Below: details for the focused node, and for the one selected image.
- Click an operation, chip or technique to light everything connected and
  dim the rest; click it again or the background to clear. Select one image
  in the grid and its techniques light up instead.
- Results: the normal grid, so preview layouts, Quick Look, boards and the
  tag field all work. Tagged files first, then suggestions, round-robin over
  the focused techniques. A suggestion carries a ✦ badge with ✓ / ✕ (also in
  the context menu, and over the carousel preview).
- Results bar: Suggest, then More (another step per technique), Tag All
  Suggested, Clear, New Board, schema file menu.

## Suggestions (overlap-clip `classify`)
- Each technique's prompts are encoded and averaged. Every indexed image
  under the scope and watched folders is scored against every technique,
  double-centred (minus the image's mean over techniques, then z-scored per
  technique), so a hit means "unusually this technique for this library".
- Clicking a node fetches suggestions for its techniques that have none yet
  (a click during a fetch runs after it). Suggest/More in the bar asks again.
- Suggest (focused technique, family, operation, or all): top hits with
  z ≥ 1.5, already tagged and rejected ones dropped; 60 for one technique,
  24 each for several. More adds the same again.
- Suggest Techniques (one image): techniques where that image scores z ≥ 1.2.
- Suggestions and rejections live in memory only. Accepting writes the tag
  (undoable from the main window's Edit ▸ Undo).
- Library partition only: never the vault, never hidden-tagged files.
- Expect CLIP to do well on subject-level ideas (faces, gaze, scale, color
  blocking, surreal hybrids) and worse on pure geometry (leading lines,
  symmetry, frame within a frame). It's a starting point to confirm, not a label.

## Next, if it earns it
- Let overlap-suggest learn from accepted techniques once each has ~20 images.
- "More like this technique" into Explore.
