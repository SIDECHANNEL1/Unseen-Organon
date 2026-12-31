# AGENTS.md — Unseen-Organon

## Purpose

Local-first macOS 27 computer-use assistant. The product, architecture, quality bar, evaluation plan, and implementation milestones are defined in `docs/DESIGN.md`.

## Layout

- `docs/DESIGN.md` — audited product/architecture/acceptance design.
- `Package.swift` — SwiftPM package.
- `Sources/SkydiveProbe/` — Milestone 0 host probe.
- `docs/host-baseline.json` / `docs/host-baseline.md` — measured host baseline.

## Current status

- Design finalized.
- Milestone 0 (`SkydiveProbe`) complete: release build succeeds and the host probe runs.
  - Foundation Models: `unavailable(modelNotReady)` recorded; probe skipped cleanly.
  - Speech: `ja_JP` assets installed; `Kyoko` voice progressive benchmark completed at 1.00x real-time feed.
  - Vision OCR pilot: 8/8 cases ok; mean normalized recall 99.5%; p50 84.4 ms.

## Rules

- Follow `docs/DESIGN.md`. macOS 27 only, Swift 6.
- No silent model/cloud fallback; local-first and explicit provenance.
- Keep changes small and auditable; add behavior tests where applicable.
- Verification: `swift build -c release`, `swift test` (once tests exist).
