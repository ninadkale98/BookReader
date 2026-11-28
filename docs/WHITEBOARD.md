# Book Reader — Whiteboard

Platforms: iPhone · iPad · Mac (one SwiftUI codebase)

Status: **Phase 1 — Requirements** (no decisions made yet)

---

## Phase 1 — What the app is
_How you want the app to work, in your words. I record it here as you describe it._

### Vision (one line)
- _TBD_

### Who uses it
- _TBD_ (just you / public App Store)

### Books
- Formats: _TBD_ (EPUB? PDF? CBZ? TXT?)
- Where books come from: _TBD_ (own files / store / Calibre / Gutenberg / cloud drive)

### Screens & flows
| Screen | What it does | Notes |
|---|---|---|
| _TBD_ | | |

### Reading experience
- _TBD_ (fonts, themes, page-turn vs scroll, highlights, notes, dictionary, read-aloud…)

### Across devices
- _TBD_ (what syncs: library, position, highlights, the book files themselves?)

### Per-platform differences
- iPhone: _TBD_
- iPad: _TBD_
- Mac: _TBD_

### Out of scope (for v1)
- _TBD_

---

## Phase 2 — How it could be built
_Filled in only after Phase 1 is agreed._

```mermaid
flowchart TB
    UI[SwiftUI views<br/>iPhone · iPad · Mac] --> VM[App state / view models]
    VM --> LIB[Library service]
    VM --> RDR[Reader engine]
    LIB --> STORE[(Local storage)]
    LIB --> SYNC[(Sync — TBD)]
    RDR --> FMT[Format renderers — TBD]
```
_Placeholder skeleton only — every box is up for discussion._

### Decisions
| # | Question | Options | Decision | Why |
|---|---|---|---|---|
| 1 | | | | |

---

## Phase 3 — Build plan
_Milestones, in order. Filled in after Phase 2._

1. _TBD_

---

## Open questions
- Formats to support
- Source of books
- Personal use vs public release
- Must-have features for v1
