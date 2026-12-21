# Typed search filters (1.8, step 1)

Agreed with the owner on 2026-12-21: first of three steps (typed filters → Apple Intelligence prompt → image
analysis). The owner wants to narrow the grid by date ranges and other details, then select and drag the result onto
an album.

## What

- The sidebar **Search** field understands filter words next to plain text; plain text keeps matching as today.
- **Dates** (day.month.year as written in Czechia; also ISO `2026-09-01`; a year alone `2026`, a month `9.2026`):
  - `>1.9.2026` after (inclusive of that day), `<15.9.2026` before (inclusive), `1.9.2026-15.9.2026` (or `–`, `..`)
    a range; `1.9.2026` alone is that day; `2026` that year; `9.2026` that month.
- **Other filters**, mirroring the smart-album conditions (`SmartAlbum` / PhotoQuery):
  - `camera:<text>`, `lens:<text>`, `tag:<text>`, `album:<text>`, `person:<name>`, `name:<text>` (file name)
  - `rating:4`, `rating:4+`, `rating:<3`
  - `fav`/`favorite`, `edited`, `raw`, `video`, `pano`/`panorama`, `hidden` is not offered
  - `-` before any filter negates it (`-raw`, `-tag:work`)
  - quotes for spaces: `album:"Iceland 2026"`
- Words combine with AND, together with the toolbar filters and the current sidebar view.
- Added 2026-12-21 (owner's request): `|` is OR between groups, space (AND) binds tighter: `a b | c` = (a and b)
  or c, all within the view and the toolbar filters. Save as Smart Album works when each group is one rule (match
  any); otherwise the link is disabled with a tooltip, as a smart album can't nest AND inside OR.
- **Hover the magnifying glass** (or click it) → a popover listing every filter with an example, clickable to insert.
- **Save as Smart Album…** when the search has filters: makes a smart album with the same conditions (plain text →
  a filename/keyword contains condition where possible; anything not expressible is said in the dialog).
- Works on all photos the grid shows: own, phone (connected) and cloud-only, since filters run on the index.

## Not now

Apple Intelligence prompt (step 2) and content search by image analysis (step 3). The owner decided (2026-12-21):
no album → smart album conversion, and "smart photo selection" means these filters, not automatic best-shot picking.

## Left to the builder

The parser's shape (a small tokenizer into the existing query conditions is expected), how invalid tokens show
(e.g. treated as plain text, with the popover hinting), localisation of dates beyond day.month.year and ISO.
