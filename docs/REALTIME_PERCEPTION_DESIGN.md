# REALTIME_PERCEPTION_DESIGN.md — Responsive Screen Perception, Control, and Lightweight Decision Models

- **Status:** Proposal (parallel design work; not implemented)
- **Date:** 2026-12-22
- **Audience:** Unseen-Organon implementation worker and owner review
- **Relationship to `docs/DESIGN.md`:** Additive. This document proposes an architecture and staged adoption path for faster screen perception and control. `docs/DESIGN.md` (v1, audited) remains authoritative for product scope, safety invariants, UI labels, and v1 acceptance gates. Where this document conflicts with `docs/DESIGN.md`, `docs/DESIGN.md` wins and this document must be amended first.
- **Implementation status:** `Sources/` has active M3 work in progress from a T3 Code worker. This document intentionally changes no code, configuration, branch, or existing document.
- **Epistemic tags:** **[Verified]** = checked against a dated primary source or the local repository. **[Observed]** = measured on the reference host the reference host. **[Proposal]** = design recommendation. **[Assumption]** = unverified working assumption. **[Unverified]** = explicitly open; requires an empirical probe before adoption.

---

## 0. Executive summary

1. **OpenAI's own launch post confirms the streaming hypothesis.** Unseen-Organon sends a live video feed of the entire desktop to the model continuously, including while actions run, and sends voice as audio tokens. OpenAI attributes the speed to streaming plus a rebuilt inference stack and computer-control loop. Speed claims: over 10× faster; 17× (Default) / 26× (Fastest) time-to-see-and-click; ~2 minutes vs ~11 minutes per task on the same GPT-6.1 Terra model. [S1][S2]
2. **Streaming video is not the only path to responsiveness, and for Unseen-Organon v1 it is the wrong default.** Cua Driver Live (merged 2026-12-18) shows that OS-level window watchers plus on-demand single-use views and guarded local batches improve both accuracy and cost: macOS foreground 10/14 → 14/14, estimated cost $1.916 → $0.844 (−56.0%), wall time −15.2%; Windows foreground cost $0.540 → $0.145. Its opt-in realtime path was less accurate and roughly 10× more expensive per trial. [S6]
3. **The three references point to a layered design, not one mode.** inoino describes a local decision-model + local voice + USB HID + continuous-screen stack [S4]; Cua Driver Live describes event-driven OS observation with guarded batching [S6]; jev-chat-jarvis and `jev-use` describe a typed decision model that chooses among a locally built, closed candidate table and never sees tools, arguments, screenshots, or credentials [S8][S7].
4. **The highest-leverage design move is a typed decision-model role.** Unseen-Organon already converts the screen into numbered candidates (`#eN`, `#oM`) and expects a `StepDecision`. Adding a closed-set, single-forward-pass **Selector** (choice/score/noul, probabilities, abstain) between perception and the planner fits the existing architecture and allows fast, cheap local models: Liquid d1-3B (8–26 ms on NVIDIA edge; Mac unmeasured) [S14], Cloudflare Clef / Clef 2 (open-weight, multimodal, Apache-2.0; hosted ~100 ms and $0.24/M input) [S12][S13], CUA-S1 research models [S15], and local Jev-likes (Laya 420M; local-jev 4B) [S16][S17]. Hosted TypeSafe Jev is a valid opt-in Selector but is closed-weight, English-centric, and requires sending screen-derived text off-device [S10][S11].
5. **Name resolutions:** "Helium" in the Antigravity context is **Gemini Helium**, a Google reasoning model in Antigravity and the Gemini API (GA 2026-12-18; $1.50/$7.50 per M tokens; 1M context). It is not an accessibility-tree or streaming mechanism. "Ember" is **Meta Muse Ember 1.1** (closed-weight cloud API, $0.07/$0.35 per M, 1M context). "kurefu" (クレフ) is **Cloudflare Clef**, a family of open-weight multimodal **decision models** (Clef 27B, Clef 2 56.8B MoE). "DeepSeek" is **DeepSeek-V4.1-Flash-1214** (MIT weights, 763B parameters / ~510 GB, 1M context, native computer use). [S18][S19][S20][S21][S12][S13]
6. **Fully local streaming is feasible as a research path, not a v1 production path.** `mlx-delta-cua` demonstrates 6.2–10.7× speedups on reactive UI by streaming 32×32 vision-token deltas into stock 4B/9B VLMs on an M4 Pro 48 GB, using 81–228 vision tokens per step instead of 880–3,600. It also fails complex multi-step tasks and depends on low-level open-weight inference hooks. Its M4 24 GB behavior is unmeasured. [S22]
7. **Recommendation:** keep Unseen-Organon v1's event-driven, non-streaming pipeline. Add (a) event-driven watchers that invalidate caches without triggering model turns, (b) single-use observation views and stale-observation guards, (c) a local-first `TypedDecisionBackend` Selector for bounded actions and safety classification with explicit abstention, and (d) guarded batches of 1–4 steps (hard cap 12) that stop on modal/window/geometry/pixel-anchor changes. Treat local delta-token streaming as an experimental, feature-flagged accelerator after measurement on the reference host. Do not add cloud video streaming to v1 or v1.1 without a new explicit decision and egress contract.

---

## 1. Goal, scope, and non-goals

### 1.1 Goal

Define how Unseen-Organon can achieve Unseen-Organon-class responsiveness (sub-second perception-to-action on common UI steps) without adopting cloud continuous-video streaming as the default, while staying consistent with the existing local-first, fail-closed, provenance-transparent v1 design.

### 1.2 In scope

- Synthesis of the three shared references and what should/should not be carried into Unseen-Organon.
- A comparison of screen-perception and control approaches: cloud continuous video, event-driven OS watchers, AX/OCR text-first observation, closed-set decision models, local delta-token streaming, and hybrids.
- Candidate lightweight models and decision models, their verified identities, availability, latency, resource footprint, and suitability.
- Proposed interfaces, flows, state, integration points, failure modes, staged adoption plan, acceptance criteria, and open questions.
- A validation plan for the the reference host (M4, 24 GiB) host.

### 1.3 Non-goals

- Implementing or modifying any Swift source, tests, configuration, or the active M3 worker's state.
- Replacing `docs/DESIGN.md`'s safety invariants (`AbortController`, `HighConsequenceGate`, `LocalConsequenceClassifier`, credential isolation, zero silent fallback).
- Adding cloud video streaming (`GPT-Live-1.2` WebRTC) to v1; that remains deferred as stated in `docs/DESIGN.md` §1.3 and §7.2.
- Shipping Antigravity subscription integration; that is excluded by `docs/DESIGN.md` §1.3.
- Declaring parity with OpenAI Skydive without local measurements under identical tasks (`docs/DESIGN.md` §8 Parity Honesty Rule).

---

## 2. Evidence base and provenance

### 2.1 The three references

| Ref | Source | Type | What it contributes |
|---|---|---|---|
| R1 | inoino, X post `2134859313130951011`, 2026-12-21 [S4] | Author testimony; no benchmark data | Claims the strongest computer use is a USB device that hooks mouse/keyboard input, a Jev-family local model, continuous screen streaming, and local voice input; claims OSS/local reproduction of Unseen-Organon is likely impossible; claims AX/CDP cannot replace every app and that per-app manual Skills are the compromise. |
| R2 | natsume, X post `2134110732635791860`, 2026-12-19 [S5], quoting injaneity `2134034980720574974`; primary implementation evidence in trycua/cua PR #9647 (merged 2026-12-18) [S6] | Secondary summary + primary PR/benchmark | Cua Driver Live: native window watchers, compact AX context, background-first control, guarded batches up to 12 steps, stop on dialog/screen change; benchmark and realtime-path numbers. |
| R3 | `github.com/jev-chat/jev-chat-jarvis` [S8] and the Jev/`jev-use`/`jevdrive` materials [S7][S9][S10][S11] | Primary repository + primary tooling docs + author spot checks | A chat co-pilot built on Jev: window adapters (AX text or screenshot + Apple Vision OCR), typed decisions (choice/score/noul), local model for judgement, candidate ranking, fill-only/no-send posture. The `jev-use` example is the closest existing pattern to a decision-model Selector over Unseen-Organon candidates. |

### 2.2 Verified facts vs proposals vs assumptions

| Statement | Status | Evidence |
|---|---|---|
| OpenAI Skydive sends a live video feed of the entire desktop continuously, plus audio tokens for voice. | **Verified** | OpenAI "Meet Skydive" (2026-12-14, updated 2026-12-18): "Skydive instead sends a live video feed of the entire desktop so the model can see the screen continuously, including while actions are running." [S1] |
| OpenAI's speed claims are >10× vs prior computer use; 17× (Default) / 26× (Fastest) time-to-see-and-click; ~2 min vs ~11 min per task. | **Verified as vendor claims** | Same page and GPT-6.1 Terra Unseen-Organon addendum; no independent reproduction in the sources. [S1][S2] |
| Unseen-Organon's transport (e.g., H.264/VideoToolbox/WebRTC) is documented by OpenAI. | **Unverified** | OpenAI describes the live video feed but not the wire format. Third-party analyses claim ScreenCaptureKit + VideoToolbox H.264 + streaming; treat as secondary. |
| Cua Driver Live watchers run between turns and the model receives single-use views, not continuous video. | **Verified** | PR #9647: native watchers (XDamage/WGC/ScreenCaptureKit), "single-use `view` ID", "validates up to 12 steps", "requires fresh pixel anchors". [S6] |
| Cua Driver Live benchmark results (macOS 10/14 → 14/14; cost −56.0%; Windows $0.540 → $0.145). | **Verified as author benchmark** | PR #9647 cross-OS table; not independently replicated. [S6] |
| Cua Driver realtime path (Gemini 4 Live) was less accurate and more expensive per trial. | **Verified as author benchmark** | PR #9647 realtime table: 6/14 pass, $0.06066/trial vs Terra live turn-based 13/14, $0.00584/trial. [S6] |
| Unseen-Organon v1 is non-streaming: 2 fps local SCStream for frame diff only, event-driven inference, at most one ROI still image per turn. | **Verified (repository)** | `docs/DESIGN.md` §3.4, §4.1, §4.4, §5.4; `Sources/SkydivePerception/*`. |
| Apple Foundation Models on the reference host is `unavailable(modelNotReady)` with `contextSize == 0`; Vision OCR p50 84.4 ms / p95 97.1 ms; `ja_JP` speech assets installed. | **Observed** | `docs/host-baseline.md`. |
| Jev is a hosted, closed-weight decision model with typed outputs and no free-form generation. | **Verified** | TypeSafe/local page ("You can't download Jev itself — TypeSafe ships it as a hosted, closed-weight API"); Cloudflare blog describes Jev as the origin of the decision-model category. [S10][S12] |
| Jev is English-centric. | **Verified as author caveat** | jev-chat README/jevforagents notes ("trained mainly on English; calibrate on your own labelled chats"). [S8][S9] |
| "kurefu" = Cloudflare Clef. | **Verified** | Japanese sources "Clef（クレフ）"; Cloudflare docs and HF model cards. [S12][S13] |
| "Helium" = Gemini Helium (Antigravity model), not an observation mechanism. | **Verified** | Antigravity model docs; Gemini API release notes (GA 2026-12-18). [S21] |
| "Ember" = Meta Muse Ember 1.1 (cloud, closed weights). | **Verified** | Meta research blog; API pricing pages. [S18] |
| Local delta-token streaming speedups on Apple Silicon. | **Verified as single-author research prototype** | `mlx-delta-cua` README reports 6.2–10.7× on M4 Pro 48 GB; not independently replicated; M4 24 GB unmeasured. [S22] |
| A single local decision model can replace the planner for Unseen-Organon. | **Assumption (rejected)** | Decision models return bounded choices/probabilities; they do not generate plans, explanations, or annotations. They are Selector/Safety components only. |
| Fully local continuous-video CUA can meet Unseen-Organon v1 latency and reliability on M4 24 GB. | **Unverified** | No direct measurement on the reference host; evidence only from M4 Pro 48 GB prototype and it fails complex tasks. |

### 2.3 Local project context used

- `docs/DESIGN.md` — v1 architecture, quality bar, state table, model/provider contracts, latency budgets, milestones.
- `docs/host-baseline.md` — Milestone 0 host measurements.
- `Sources/SkydiveCore/*`, `Sources/SkydivePerception/*`, `Sources/SkydiveProviders/*`, `Sources/SkydiveOrchestrator/*`, `Sources/SkydiveMotor/*`, `Sources/SkydiveUI/*`, `Sources/SkydiveEval/*` — current contracts and WIP.
- During inspection on 2026-12-22 the active worker had uncommitted M3 changes at HEAD `502e31e`; while this document was being written the worker advanced to `05d9ab1`. This document adds only the new file `docs/REALTIME_PERCEPTION_DESIGN.md` and touches none of the worker's files.

---

## 3. What the references establish

### 3.1 Reference A — inoino's local streaming + USB HID stack

**Claims (author testimony, not measured):**
- The strongest computer-use setup is a USB device that hooks mouse/keyboard input, with a Jev-family local model continuously receiving the PC screen and issuing input.
- Reproducing Unseen-Organon as OSS/local is "probably impossible given the service mechanism"; the author does not plan to reference it.
- AX trees and CDP cannot replace all apps or operations; the realistic compromise is manual per-app/per-environment "Skills".
- The author's build uses a microcontroller carrying "Liquid d1" and "OpenHinoVoice" for local voice input to achieve fast computer use.

**What the component names resolve to:**
- **Liquid d1** is Liquid AI's family of open-weight **decision models** (`d1-3B`, `d1-omni-600M`, `d1-omni-2B`), which answer typed questions in one forward pass for text, images, and audio; not a generative VLM planner. [S14]
- **OpenHinoVoice** is an MIT-licensed local Japanese voice-input app (Windows; local speech recognition, optional OpenAI-compatible text cleanup). [S24]

**Assessment for Unseen-Organon:**
- **Adopt:** local decision models for bounded choices; local voice input (Unseen-Organon already has on-device `SpeechTranscriber`); continuous screen as an **experiment**, not the default; the acknowledgment that AX/CDP have coverage gaps (which supports the existing OCR/ROI fallback and optional per-app recipes).
- **Adapt:** USB HID is a **motor** transport, not a perception or verification mechanism. It cannot read back state, offers no per-event provenance, requires physical hardware pairing, and bypasses Unseen-Organon's own-surface `AbortController` semantics unless carefully integrated. If pursued, it should be an opt-in experimental motor adapter behind the existing `MotorExecuting` seam, with the same nonce/abort/verification invariants.
- **Reject:** "Unseen-Organon cannot be reproduced locally" as a design conclusion — Cua Driver Live, `mlx-delta-cua`, and Unseen-Organon v1 itself are counter-evidence for useful subsets. Reject per-app Skills as the primary strategy; keep them as optional accelerators/recipes. Reject continuous screen streaming as the default due to privacy egress, cost, and the absence of a local duplex model with acceptable reliability.

### 3.2 Reference B — Cua Driver Live (natsume summary + PR #9647)

**Mechanism (verified in PR #9647):**
- Native watchers keep observing the active window between turns: XDamage (Linux X11), Windows Graphics Capture (Windows), ScreenCaptureKit (macOS); fall back to sampled capture when a stream cannot start, reporting the capture source honestly.
- Each view carries a screenshot, compact numbered accessibility context, and a monotonically increasing single-use `view` ID.
- The host validates up to **12 steps** locally, rechecks process identity (PID reuse), window membership/geometry between steps, and requires fresh pixel anchors before coordinate actions. A title change alone does not falsely interrupt a valid plan.
- Background delivery by default; explicit `--foreground` opt-in. Hover/tooltip capture uses foreground only where needed for native tooltips.
- Opt-in `--features experimental-realtime` adds push frame notifications and structural interrupts; the default wire format is unchanged.
- "Stops immediately if a modal dialog, window change, or pixel mismatch appears."

**Benchmark (author-run, not independently replicated):**
- macOS SCK foreground: 10/14 → 14/14 (100%), wall −15.2% (404.4 s → 342.8 s), estimated cost −56.0% ($1.916 → $0.844); background 8/10 → 8/10, cost −56.6%.
- Windows WGC foreground: 14/14 → 14/14, cost −73.1% ($0.540 → $0.145); background 3/10 → 8/10, cost −74.4%.
- Linux X11 foreground (Terra): 12/14 → 13/14; Taskpack 4/10 → 6/10.
- Realtime experiment (Gemini 4 Live on Linux X11): best arm 6/14 pass, 242 ms dispatch/action, 7.88 s mean wall, 71.8 actions/min, $0.06066/trial, versus Terra turn-based 13/14 and $0.00584/trial. Adapter telemetry: 88.6 ms isolated click RTT, 612 ms p50 reaction, 0/130 caret lockout rejections.

**Assessment for Unseen-Organon:**
- **Adopt:** watcher-driven invalidation; single-use view/generation IDs; stale-observation guards; background-first with explicit foreground fallback; stop conditions on modal/window/geometry/pixel-anchor change; title-only changes do not interrupt; measured preference for event-driven over duplex streaming.
- **Adapt:** Unseen-Organon's v1 rule "never per-frame inference" stays. Watchers should only invalidate caches and arm the next turn; they must not call the model. Batch sizes start at 1–4, with a hard cap of 12 after evidence. High-consequence actions (`externalSend`, `publicPublish`, `permanentDelete`) must pause inline even inside a batch; they cannot be "validated and executed" locally. Unseen-Organon's cursor/`AbortController` own-surface and physical-takeover semantics take precedence over any foreground fallback.
- **Reject:** duplex realtime as the default (lower accuracy, ~10× cost per trial in the author's own data); continuous video to the model as the normal path.

### 3.3 Reference C — Jev (`jev-chat-jarvis`, `jev-use`, `jevdrive`)

**Mechanism:**
- jev-chat-jarvis reads the current chat window through an adapter: system text APIs (AX) with no screenshot/OCR, or window screenshot + Apple Vision OCR as fallback; window chrome/bubble classification is explicit. Jev answers choice/score/yes-no questions in one request (author figure ~1 s; macOS README reports ~1.5 s intent and 1.5–2 s candidates on M1 Pro); a generative model drafts replies; Jev ranks them; the app fills the input box and never sends. Open source MIT; "your keys, no server of ours". [S8][S9]
- `jev-use` (Cua Driver example) builds a small candidate table locally (opaque IDs mapped to complete Driver actions, plus `reobserve` and `abstain`), sends the chooser only the goal, `capture_id`, compact regions, and candidate descriptions, accepts exactly one known ID, and dispatches the prebuilt action unchanged. The chooser never sees tool names, arguments, screenshots, or credentials. [S7]
- `jevdrive` wraps Jev + Cua Driver: Jev picks each step (~0.5 s author figure), Cua Driver performs it; alpha, macOS only; author spot check 30/30 on Claude Code runs; Jev's share <$0.001/task. [S11]

**Jev model facts:**
- Hosted, closed-weight decision model (System One). Pricing $0.042 per M input tokens, output free; measured raw latency 458–563 ms from a laptop with a ~199 ms network floor (server remainder 259–364 ms), 184 ms median from US-East via OpenRouter. JevBench 86.6% (published; local-jev measured 80.5% with a 4B local model on the 231 public items). English-centric per author caveat. [S10][S16][S17]

**Assessment for Unseen-Organon:**
- **Adopt:** the typed-decision contract; the closed candidate table with opaque IDs; `reobserve` and `abstain` as first-class options; "dispatch the prebuilt action unchanged"; never give the chooser raw tool names, arguments, screenshots, or credentials; keep generative explanation separate from step selection; "the user presses send" autonomy posture aligns with Unseen-Organon's high-consequence gate.
- **Adapt:** Jev's hosted API means screen-derived text leaves the device; Unseen-Organon's default must be a local decision backend, with hosted Jev as an explicit opt-in model whose Provenance Strip says "text candidates only" (or "regions + text") and never silently switches. Jev is English-centric; run Japanese UI candidate tables through threshold/abstain calibration. Use Jev for selection and safety classification, not as the planner.
- **Reject:** Jev as the only model; Jev for open-ended planning or annotation generation; sending raw screenshots when a text candidate table suffices.

### 3.4 Adopt / adapt / reject matrix

| Idea | Source | Verdict | Application in Unseen-Organon |
|---|---|---|---|
| Local decision model over screen state | R1, R3 | **Adopt** | `TypedDecisionBackend` Selector + Safety role; local-first portfolio (d1, Clef if fit, CUA-S1 experimental, local Jev-likes). |
| Continuous video stream to model | R1, OpenAI | **Experiment only** | Feature-flagged local delta streaming; cloud live video out of v1. |
| Event-driven OS watchers | R2 | **Adopt** | Watch between turns; invalidate caches/arm turns; no model call from watcher alone. |
| Single-use view IDs + fresh pixel anchors | R2 | **Adopt** | New `ObservationFreshness` / generation checks before every action. |
| Guarded local batches up to 12 | R2 | **Adopt, reduced** | Start with 1–4; stop on modal/window/geometry/pixel mismatch; Q5 always interrupts. |
| Background-first, foreground opt-in | R2 | **Adopt** | Keep Unseen-Organon background AX/CGEvent default; per-app explicit foreground fallback. |
| USB HID motor | R1 | **Defer / spike** | Optional `MotorExecuting` adapter only if AX/CGEvent coverage fails and the owner wants hardware. |
| Per-app manual Skills | R1 | **Adopt as fallback** | Optional per-app candidate providers/recipes; not the primary loop. |
| Typed choice/score/noul closed-set selection | R3 | **Adopt** | Selector contract; probabilities, threshold, abstain → planner. |
| Hosted-only closed model | R3 | **Adapt** | Local default; hosted opt-in with explicit provenance. |
| Duplex realtime voice | R2 | **Defer** | Local STT/TTS stays; full-duplex local voice unverified. |

---

## 4. Current project constraints

### 4.1 Architecture and invariants (verified in repository)

- Native macOS 27+, Apple silicon only; Swift 6 strict concurrency (`Package.swift`, `docs/DESIGN.md` §1.2).
- Modules: `SkydiveCore`, `SkydivePerception`, `SkydiveAudio`, `SkydiveMotor`, `SkydiveProviders`, `SkydiveOrchestrator`, `SkydiveUI`, `SkydiveEval`, plus app/probe/fixtures.
- v1 capture: `ScreenCaptureKit` `SCStream` at 2 fps (`queueDepth = 3`) only while `.listening`, `.thinking`, or `.acting`; 0 fps otherwise; `FrameDiffTracker` computes a 64×36 luma grid for post-action deltas and OCR-cache invalidation; it never triggers model turns (`docs/DESIGN.md` §3.4, §4.1, §5.2; `Sources/SkydiveCore/MultimodalTypes.swift`).
- AX snapshot: 40 ms per-IPC cap and 80 ms total walk deadline; partial snapshots trigger OCR; candidates are `#eN`; OCR-only candidates are `#oM`; at most one ROI image per turn (`docs/DESIGN.md` §4.2–§4.4).
- Inference is event-driven only: finalised speech/text, or multi-step continuation after `PostActionVerifier`; never per-frame; `>= 250 ms` inter-turn floor on Apple FM (`docs/DESIGN.md` §3.4).
- Providers: Apple FM default, OpenAI-compatible (Responses/Chat), Anthropic, Gemini/Vertex, Codex `app-server`, unmodified `claude`, isolated `opencode serve`, local presets (LM Studio, Ollama, MLX LM); `CapabilityDescriptor` already has `acceptsLiveAudio` and `acceptsLiveVideo` (both false for v1 adapters) (`Sources/SkydiveCore/ProviderContracts.swift`).
- Safety: `AbortController` local cut-off ≤10 ms p50 / ≤25 ms p95 with 0 leaks; `HighConsequenceGate` live re-verification; `LocalConsequenceClassifier` fail-closed; zero silent fallback (`docs/DESIGN.md` §4.7, §4.9, §7).
- v1 excludes Antigravity subscription integration and `GPT-Live-1.2` WebRTC; v1.1 defers live mode (`docs/DESIGN.md` §1.3, §7.2).

### 4.2 Measured host baseline (reference host)

- `SystemLanguageModel.default`: `unavailable(modelNotReady)`, `contextSize == 0`; FM probes skipped. [Observed]
- Vision OCR (`ja-JP` + `en-US`, accurate): mean recall 99.5%, min 97.3%, p50 84.4 ms, p95 97.1 ms; 8/8 cases pass. [Observed]
- `SpeechTranscriber`: `ja_JP` and `en_US` installed; progressive benchmark first volatile 1104.3 ms, final 7397.8 ms. [Observed]
- This host has 24 GiB unified memory and no separate GPU. Any local-model memory plan must leave room for macOS, Unseen-Organon, ScreenCaptureKit, OCR, and the active app. `docs/host-baseline.md`.

### 4.3 Current work in progress

- Head: `502e31e feat(m3): WS-M3-6 app wiring, 7-app packaging, integration wrappers`.
- Modified M3 files exist under `Sources/SkydiveEval`, `Sources/SkydiveOrchestrator`, `Sources/SkydiveProviders`, `Tests/*` (active T3 Code worker). This document does not touch them or run builds against that tree.

---

## 5. Research findings

### 5.1 The Unseen-Organon streaming hypothesis (verified)

OpenAI's launch post states that previous computer-use loops took a screenshot, sent it, reasoned, asked for a new screenshot, and repeated. "Unseen-Organon instead sends a live video feed of the entire desktop so the model can see the screen continuously, including while actions are running. When talking out loud to Unseen-Organon, your voice goes straight into the model as a stream of audio tokens." OpenAI says it rebuilt the inference stack and the computer-control software, and that streaming improves speed, adds understanding of the passage of time, and enables real-time audio-visual collaboration. [S1]

Implications:
- The speed is not attributable to video alone; it is streaming + model + rebuilt control loop + continuous safety stack.
- The transport (H.264/VideoToolbox/WebRTC, frame rate, resolution, tokenization) is **not** documented in the primary source. Third-party analyses should be treated as hypotheses. [Unverified]
- Any Unseen-Organon local design that only adds video streaming without changing the control/selection loop will not reproduce the claimed speedup.

### 5.2 Practical approaches compared

| Approach | Mechanism | Latency evidence | Cost / resource | Accuracy evidence | Privacy / egress | Fit for Unseen-Organon |
|---|---|---|---|---|---|---|
| **Cloud continuous video** (OpenAI Skydive) | Live desktop video + audio tokens to GPT-6.1 Terra | Vendor: 17×/26× time-to-see-and-click; ~2 min vs ~11 min/task [S1][S2] | High; proprietary model; continuous upload | Vendor claims; no independent replication | Full desktop video + audio leave device; no retention claimed [S3] | Not reproducible; out of v1; reference target only |
| **Event-driven OS watchers + on-demand view** (Cua Driver Live) | XDamage/WGC/SCK watchers between turns; single-use view; screenshot + numbered AX; ≤12 guarded steps | macOS wall −15.2%; 88.6 ms click RTT; 612 ms p50 reaction [S6] | Cost −56% to −75.7% on paired suites; no continuous video to model | macOS FG 14/14; BG 8/10 [S6] | Screenshots/AX go to the chosen model only when a view is requested; background-first | **High** for v1 evolution; watcher concept fits existing 2 fps SCStream + AXObserver |
| **AX/OCR text-first** (Unseen-Organon v1; jev-chat) | AX tree candidates + Vision OCR; ROI still only when needed; candidate IDs | AX 80 ms cap; OCR p50 84.4 ms [Observed]; text-only local turns cheaper | Low CPU/memory; 0 egress with local model; tiny tokens | AX/OCR good for native/text; gaps on canvas/games/custom UI | Minimal; text candidates only | **Current default**; keep |
| **Closed-set decision model** (Jev, Clef, d1, CUA-S1, Laya) | One forward pass over state + typed questions; returns probabilities | d1-3B 8–26 ms on NVIDIA edge [S14]; Clef-2 ~100 ms hosted [S13]; Jev 458–563 ms raw / 184 ms median [S10]; Laya 7–14 ms community [S16] | Very cheap: Jev $0.042/M in, Clef/Clef-2 $0.24/M, d1 open weights, Laya 420M | JevBench/Clef tables; CUA-S1 narrow; calibration varies | Local models: 0 egress. Hosted: screen-derived text leaves device | **High** as Selector/Safety, not as planner |
| **Local delta vision-token streaming** (`mlx-delta-cua`) | SCK frames → 32×32 token grid → dirty delta crops → inject vision tokens into local VLM | M4 Pro 48 GB: 0.60–0.95 s reactive step; 1.50 s/step gliding dialogs; 6.2–10.7× vs ReAct | Vision tokens 81–228 vs 880–3,600; 4B/9B 4-bit; low-level hooks; thermal | Reactive 9–10/10; gliding dialogs 15/17 vs 1/17; **fails complex multi-step** [S22] | Fully local; zero egress | **Experiment**; not default |
| **Hybrid** (recommended) | Watchers + AX/OCR candidates + ROI still + optional decision Selector + guarded batch + local delta accelerator | Inherits best of each; target ≤ current `M3a` gates | Local-first; hosted only on explicit selection | Must be measured | Local-first; explicit provenance | **Recommended** |

### 5.3 Non-streaming approaches, accessibility trees, and their limits

**AX-tree observation:**
- Strengths: direct element identity (role, title, description, value, enabled, focused, rect), stable `#eN` IDs, deterministic hit-testing, text-only payloads, low latency (40 ms per IPC; 80 ms walk cap in Unseen-Organon).
- Limits:
  - **Canvas/custom-drawn surfaces:** games, Blender, Metal/Canvas fixtures, charts, image editors expose little or no element structure (`docs/DESIGN.md` T7).
  - **Electron/Chromium dormant trees:** Chromium builds accessibility lazily; `AXManualAccessibility = true` may be needed and is version-dependent (Electron docs; `docs/DESIGN.md` §4.2). [S25]
  - **Virtualized/large trees:** partial snapshots; list views recycle nodes; the 80 ms walk deadline intentionally returns `isPartialSnapshot`.
  - **Apps with no useful AX labels:** icon-only buttons, custom web components, cross-origin iframes (CDP is browser-only and per-target).
  - **Foreground-only apps:** some apps require foreground input; background delivery is unavailable (Cua Driver PR documents `--foreground` opt-in; games/Blender are the canonical example in natsume's summary).
  - **OS protection:** macOS 27.3 per-app `System & App Protection Override` can block control (`docs/DESIGN.md` §4.8).
  - **Language/OCR:** Vision OCR is strong on the measured host (99.5% mean recall), but 12 pt 1x and dense CJK remain the known boundary; Unseen-Organon already has a pilot fallback rule.
- **CDP:** useful only for browsers and only with a debuggable target; does not cover native apps, and browser-internal state can differ from what the user sees. It is a candidate source for a `BrowserStateProvider` adapter, not a general solution.

**What non-streaming can look like in Unseen-Organon (three levels):**
1. **Pure event-driven snapshotting (v1):** on intent or after action, take AX + OCR; choose from `#eN`/`#oM`; attach one ROI image when `VisualTurnPolicy` demands it; verify; repeat. This is already implemented, fast for native/text UIs, and cheap.
2. **Event-driven with watcher freshness:** the same, but a live watcher invalidates snapshots when the frame/AX changes, and a single-use view prevents acting on a stale observation. This is the main proposal.
3. **Non-streaming + typed Selector + guarded batch:** the model sees a compact candidate table (text, optional regions), not video; a decision model picks one candidate and returns confidence; the driver executes a short guarded batch, rechecking anchors and stopping on change. This reproduces much of Cua Driver Live's measured benefit without continuous video.

**Combinations that are worth adopting:**
- AX-first, OCR fallback (already in v1) + **visual-region candidates** (`#rN`, text/icon regions) from an optional perception extension — matches Cua's `parse_visual_regions` and keeps OCR/model artifacts separate.
- ROI still attachment only when `VisualTurnPolicy` says a visual answer is required (already in v1).
- Decision model on the candidate table + generative planner for ambiguous/multi-step cases.
- OS watcher + single-use view + guarded batch.
- Local delta token streaming as an optional accelerator for reactive UI (dialogs/popups), not as the general planner.

### 5.4 Candidate models: verified identities, availability, and fit

| Candidate | Verified identity / availability | Modality, output | Reported latency / resources | Fit for Unseen-Organon | Caveats |
|---|---|---|---|---|---|
| **TypeSafe Jev (1.16)** | Hosted closed-weight decision model; API `POST /v1/systemone`; $0.042/M input, output free [S10] | Text/JSON (typed choice/score/noul, probabilities); no open-ended generation | 458–563 ms raw laptop; 184 ms median US-East via OpenRouter; ~0.5 s/step in jevdrive author spot check [S10][S11] | **Selector / Safety** (hosted opt-in) | Closed; English-centric; screen-derived text leaves device; not a planner |
| **Cloudflare Clef** | 27B multimodal decision model; Apache-2.0 open weights on HF; hosted on Workers AI at $0.24/M input; 65,536 ctx [S12] | Text, JSON, images, video → typed questions in one forward pass | Hosted latency not given for Clef; Clef 2 ~100 ms typical; local 27B 4-bit memory unmeasured (~14 GB weights estimate) | **Selector / Safety**; strongest open-weight local candidate if it fits 24 GB | Not generative; vision/decision quality on UI candidates unmeasured; local inference path needs MLX/llama.cpp probe |
| **Cloudflare Clef 2** | 56.8B safetensors MoE (Qwen4 backbone); Apache-2.0; Workers AI; up to 32 images/request; ~100 ms typical; same $0.24/M [S13] | Text/JSON/images → typed questions | Hosted ~100 ms; local 57B likely too large for comfortable 24 GB | **Selector / Safety** (hosted or high-memory local) | Memory on 24 GB unverified; decision-only |
| **Liquid d1-3B** | Open-weight (LFM2.5-VL-3B base); text + images; one forward pass; llama.cpp support [S14] | Text/images → typed decision | 8 ms RTX 4090, 16 ms Jetson AGX Thor, 26 ms Jetson AGX Orin; Mac latency unmeasured | **Local Selector / Safety** (top candidate) | Decision accuracy 48.57 Decision Index; UI-specific accuracy and Mac footprint need measurement |
| **Liquid d1-omni-600M / d1-omni-2B** | Open-weight; text/image/audio decisions; experimental 600M [S14] | Text/images or text/audio → typed decision | Edge-targeted; Mac unmeasured | **Local Safety / audio-intent Selector** | Lower decision accuracy (15.95 index for 600M); audio decision benchmarks immature |
| **CUA-S1** (`cua-s1-4b-0.1/0.2`, `cua-s1-form-v0`) | Research family; 4B LoRA on Qwen3.5-4B with text and multimodal adapters; single-forward-pass closed-set selection; open HF adapters [S15] | Text (AX) or screenshot → choose one of N (element, action) options | 4B base; Mac unmeasured | **Experimental Selector** | Narrow evaluation (text cross-dataset 0.167–0.571; same-distribution multimodal 1.0; chess/game 0); not production |
| **Local Jev-likes** (Laya-MLX 420M, local-jev 4B, OpenJev 4B/9B, NanoJev 0.6B) | Open weights; Laya-MLX in-process; local-jev server wire-compatible with Jev; JevBench 231 items: 80.5% (4B) vs Jev 86.6% [S16][S17] | Typed choice/score/noul | Laya 7–14 ms community-reported; local-jev default Qwen3.5-4B ~9.32 GB disk / ~8.5 GB RAM; GPU recommended | **Local Selector / Safety** | Calibration unverified; quality gap on hard tier; local-jev research project |
| **Meta Muse Ember 1.1** | Closed weights; Meta Model API; $0.07/$0.35 per M; 1M ctx; multimodal; OSWorld 2.1 75.7 partial / 39.1 binary (vendor) [S18] | Text/images → text | Cloud only; no live video streaming API verified | **Cloud Planner / Selector** opt-in | Not local; no continuous video; cannot be the local-first default |
| **Meta Muse Glimmer 1.5** | 29.6B dense multimodal; Apache-2.0; 1M+ ctx; INT4/NVFP4; reported 24 GB GPU / 32 GB Mac [S19] | Text/images → text | Too heavy for sub-second per-frame on 24 GB; local planner/verifier only | **Local Planner / Verifier** (non-real-time) | Tight on 24 GB; no streaming harness; quality/benchmarks vendor-reported |
| **DeepSeek-V4.1-Flash-1214** | MIT open weights; 763B safetensors (~510 GB); 1M ctx; native computer use (DSH; works with Cua Driver/Codex) [S20] | Text/images → text/tool calls; computer-use mode | API $0.30/M in, $1.20/M out; not runnable locally on 24 GB | **Cloud Planner / CUA brain** opt-in | Huge; not local; computer-use requires 1214+; cloud egress |
| **Gemini Helium** | Google DeepMind reasoning model; GA 2026-12-18; Antigravity all plans; Gemini API; reported $1.50/$7.50 per M; 1M ctx [S21] | Text/images → text (reasoning) | Cloud; high per-token price; no documented live-video CUA API | **Cloud Planner** only; not a perception mechanism | Antigravity subscription excluded in v1; high cost/latency for per-step selection |
| **Apple Foundation Models** | On-device; `unavailable(modelNotReady)` on the reference host; text + still images; no continuous video API [Observed] | Text/images → guided generation | Local; context 4–8K; no live video | **Default local Planner** | Currently unavailable on host; not a decision model; no video |

### 5.5 Fully local streaming: feasibility and requirements

**What "fully local streaming" would require:**
1. **Capture:** ScreenCaptureKit continuous frames (Unseen-Organon already runs 2 fps while active; a streaming experiment needs event-driven higher-rate capture or frame-differencing). No new TCC permission beyond Screen Recording.
2. **Open-weight VLM with low-level hooks:** direct vision-tower → `inputs_embeds` injection, KV/SSM state ownership and rewind, exact coordinate/mRoPE handling, and speculative decoding. No public cloud API exposes these hooks; `mlx-delta-cua` built them in MLX. [S22]
3. **Delta vision-token encoding:** map the screen to the model's 32×32 token grid, diff against a cached overview keyframe, encode only dirty tile clusters (81–228 tokens/step vs 880 for 720p / 3,600 for 1440p). [S22]
4. **Context/state discipline:** keep the system prompt cached, isolate per-frame coordinate spaces via clean rewind, use a rolling window (6 turns), avoid SSM state drift; native turn boundaries and native `bbox_2d`-first grounding are required for accuracy. [S22]
5. **Model quality:** stock 4B/9B VLMs handle reactive widgets/dialogs and simple single-app flows, but fail chained multi-app and complex web tasks; dedicated streaming post-training or a stronger model is required. [S22]
6. **Local duplex audio:** Unseen-Organon already has on-device `SpeechTranscriber` and `AVSpeechSynthesizer`; a local speech-to-speech model with interruptible duplex turn-taking is not verified. d1-omni-600M is a decision model for audio, not a conversational speech generator.
7. **Hardware/resource budget:** evidence is from M4 Pro 48 GB. On the reference host (M4, 24 GiB), 4B/9B 4-bit weights fit, but latency, thermal behavior, and memory pressure while ScreenCaptureKit + OCR + Unseen-Organon run are unmeasured.
8. **Safety:** the local streaming helper must be out-of-process or strongly isolated, expose abort tokens, never bypass `AbortController`, and keep provenance local-only.

**Verdict:**
- **Feasible as an experimental accelerator** for reactive UI (dialogs, popups, small single-app flows) on Apple Silicon, with a measured speedup over full-screenshot ReAct.
- **Not yet a production path** for Unseen-Organon's general multi-app tasks: accuracy fails on complex workflows, the implementation depends on non-portable low-level hooks, and the reference host measurements do not exist.
- **Not a replacement for event-driven AX/OCR + Selector + planner** in v1. Keep it behind a feature flag and an evaluation gate.

### 5.6 What changes the architecture should make now (design-stage optimization)

1. **Separate model roles:** Planner (open-ended `StepDecision`), Selector (closed-set typed decision), Safety (typed risk classification), Verifier (post-action delta). This lets the cheap/fast role carry most steps without forcing the planner to run per step.
2. **Make observation tier a runtime choice:** text candidate table (default) → OCR/visual regions → ROI still → delta vision tokens (experimental) → live video (future). Each tier declares its cost, egress, and latency in `CapabilityDescriptor`.
3. **Build candidates locally; send choices, not tools:** the model sees opaque candidate IDs and descriptions; the app dispatches a prebuilt action unchanged. This matches `jev-use` and existing `#eN`/`#oM`.
4. **Make freshness explicit:** every observation has a generation/epoch; every action is guarded by a fresh pixel anchor and window identity; stale means reobserve, not retry.
5. **Keep the v1 safety and UI contracts:** no new `SessionState` cases; pauses reuse existing reasons; Q5 gate stays local and interruptible inside batches.
6. **Make egress explicit per role:** a local Selector sends 0 bytes; a hosted Selector sends only the candidate table (never screenshots by default) and shows that in the Provenance Strip.

---

## 6. Proposed architecture

### 6.1 Principles

- **Event-driven by default.** Watchers invalidate; they do not trigger model turns.
- **Candidates over pixels.** Prefer AX/OCR/region candidates; attach pixels only when the task requires visual grounding.
- **Typed decisions over prose.** Bounded choices use a Selector; prose is reserved for planning, explanation, and annotations.
- **Local-first, explicit escalation.** Local Selector/Safety by default; cloud models only when the user selected them; no silent fallback.
- **Stale observations never execute.** Generation/epoch checks plus fresh pixel anchors before every action.
- **Safety gates are local and interruptible.** Batches stop at Q5 actions; `AbortController` retains precedence.
- **Additive contracts.** Extend `CapabilityDescriptor` and add new protocols; do not break existing v1 adapters or UI strings.

### 6.2 Roles and capability negotiation

Add to `SkydiveCore`:

```swift
public enum ModelRole: String, Sendable, Codable, CaseIterable {
    case planner      // existing ModelBackend: StepDecision
    case selector     // closed-set typed decisions
    case safety       // typed consequence/risk classification
    case verifier     // post-action delta interpretation (optional)
}

public struct TypedDecisionCapabilities: Sendable, Equatable, Codable {
    public var supportsChoice: Bool
    public var supportsScore: Bool
    public var supportsNoul: Bool
    public var maxImagesPerRequest: Int
    public var acceptsVideo: Bool
    public var acceptsVisionTokenDeltas: Bool   // experimental
    public var supportsAbstain: Bool
    public var isLocalWeights: Bool
    public var typicalLatencyMs: Int?
    public var maxStateTokens: Int?
}

public struct DecisionOption: Sendable, Equatable, Codable, Identifiable {
    public var id: String                 // opaque, e.g. "opt-3"
    public var description: String        // human/model-readable, no tool names
    public var action: ActionSpec?        // prebuilt, dispatched unchanged
    public var isAbstain: Bool
    public var isReobserve: Bool
}

public enum TypedQuestion: Sendable, Equatable, Codable {
    case choice(id: String, instructions: String, options: [DecisionOption])
    case score(id: String, instructions: String, levels: [String])
    case noul(id: String, instructions: String)
}

public struct TypedDecisionRequest: Sendable, Equatable, Codable {
    public var requestID: UUID
    public var snapshotEpoch: UInt64
    public var state: String              // JSON/text candidate table, optional region summary
    public var questions: [TypedQuestion]
    public var maxLatencyMs: Int?
}

public struct TypedDecisionResult: Sendable, Equatable, Codable {
    public var requestID: UUID
    public var chosenOptionID: String?    // nil when abstaining
    public var confidence: Double?
    public var probabilities: [String: Double]
    public var abstained: Bool
    public var reason: String?            // short, optional, never an action
}

public protocol TypedDecisionBackend: Sendable {
    var id: BackendID { get }
    func capabilities() async -> TypedDecisionCapabilities
    func decideTyped(
        _ request: TypedDecisionRequest,
        abortToken: AbortToken
    ) async throws -> TypedDecisionResult
}
```

Extension points:
- `CapabilityDescriptor` (in `ProviderContracts.swift`) gains an optional `typedDecisions: TypedDecisionCapabilities?` and keeps `acceptsLiveVideo` / `acceptsLiveAudio` unchanged. Default `nil` preserves existing adapters.
- `BackendID` and `ModelBackend` stay unchanged; `TypedDecisionBackend` is a sibling protocol so existing adapters need no edits.
- A Selector result never carries free-form actions. The orchestrator maps `chosenOptionID` back to the exact `DecisionOption.action` it built; unknown IDs, missing options, or malformed responses are rejected and treated as abstain (fail closed).

### 6.3 Observation tiers and freshness

```swift
public enum ObservationTier: String, Sendable, Codable, CaseIterable {
    case eventOnly           // watcher/AX notification; cache invalidation only
    case axCandidates        // existing AX snapshot (#eN)
    case ocrRegions          // existing OCR (#oM) plus optional visual regions (#rN)
    case roiStillImage       // existing single ROI attachment
    case deltaVisionTokens   // experimental local streaming
    case liveVideoFeed       // future/opt-in only; false in v1
}

public struct ObservationFreshness: Sendable, Equatable, Codable {
    public var snapshotEpoch: UInt64
    public var viewGeneration: UInt64
    public var frameSequence: UInt64?
    public var lumaQuantizedHash: UInt64?
    public var capturedAtTicks: UInt64
    public var invalidatedAtTicks: UInt64?
    public var captureSource: CaptureSource   // .screenCaptureKit, .ax, .sampled
}

public enum CaptureSource: String, Sendable, Codable {
    case screenCaptureKit, xdamage, wgc, sampled, accessibility
}

public enum LiveInvalidationReason: String, Sendable, Codable {
    case frameDelta, axNotification, modalDialog, windowGeometry, windowMembership,
         pidReuse, titleOnly, pixelAnchorMismatch, captureSourceChanged
}
```

Rules:
- A watcher event updates `ObservationFreshness` and may set `invalidatedAtTicks`; it does not start a model turn.
- A model turn is still triggered only by the v1 triggers (final speech/text, post-action continuation). A view is captured at turn start; its `viewGeneration` is single-use.
- Before dispatch, recheck PID/window membership/geometry and a fresh pixel anchor (Unseen-Organon already has epoch/rect checks in `docs/DESIGN.md` §4.8). Title-only changes do not invalidate (per Cua evidence).
- `eventOnly` is not a sufficient observation for a decision; it is an invalidation signal.

### 6.4 Live observation policy and guarded batches

```swift
public struct LiveObservationPolicy: Sendable, Equatable, Codable {
    public var isEnabled: Bool
    public var maxBatchSteps: Int              // default 4; hard cap 12
    public var requireFreshPixelAnchor: Bool   // true
    public var stopOnModal: Bool               // true
    public var stopOnWindowGeometryChange: Bool // true
    public var stopOnWindowMembershipChange: Bool // true
    public var stopOnPidChange: Bool           // true
    public var titleOnlyChangeInvalidates: Bool // false
    public var allowForegroundFallback: Bool   // false by default; per-app opt-in
    public var captureSource: CaptureSource
}
```

Batch rules:
- A batch is built from one observation and consists of prebuilt actions with expected deltas.
- Q5 classes (`externalSend`, `publicPublish`, `permanentDelete`) always break the batch and enter `.awaitingApproval`; a batch can never carry an approved single-fire token across a class change.
- On any stop condition, cancel remaining steps immediately through `AbortController`, mark the observation stale, and re-observe before replanning. Never auto-replay a stopped batch.
- Foreground fallback is per-app, explicit, and never silent; it must not override physical takeover.

### 6.5 Flows

**Flow A — v1 default (non-streaming):**
`speech final/text` → `AXSnapshotter` (+ `VisionSupplementer`, optional ROI) → `VisualTurnPolicy` → (optional Selector) → Planner `StepDecision` → `LocalConsequenceClassifier`/`HighConsequenceGate` → `ActionExecutor` → `PostActionVerifier` → next turn. Unchanged from `docs/DESIGN.md`, with watcher freshness added.

**Flow B — event-driven watcher + guarded batch:**
watcher/AX notification → invalidation and freshness update → turn/view captured at start → candidate table → Selector/Planner → guarded batch (≤4) → recheck PID/window/geometry/pixel anchor between steps → stop on modal/change/mismatch or Q5 → `PostActionVerifier`.

**Flow C — typed Selector fast path:**
`ObservationSnapshot` → build `DecisionOption`s (each maps to an existing `ActionSpec` plus `reobserve`/`abstain`) → `TypedDecisionBackend.decideTyped` → confidence threshold → dispatch chosen prebuilt action unchanged → verify. If abstain or low confidence → Planner. Local Selector by default; hosted only if selected.

**Flow D — local delta streaming (experimental):**
`ScreenCaptureKit` → `FrameDiffTracker`/32×32 token grid → dirty-cluster vision tokens → local VLM helper (`MLX`) → candidate selection → `ActionExecutor`. Feature-flagged, out-of-process, no default; gated by benchmark on the reference host.

**Flow E — future cloud live video:**
Only with a provider that exposes a live-video API and an explicit owner-approved egress contract. Not in v1 or v1.1.

### 6.6 State (additive, no new `SessionState` cases)

- `PerceptionMode`: `.polling` (v1), `.eventDriven` (watchers + freshness), `.deltaStream` (experimental, local only).
- `DecisionStage`: `.observing`, `.selecting`, `.planning`, `.acting`, `.verifying`, `.abstained`.
- `ObservationFreshness` as above; `BatchExecutionState`: `.idle`, `.executing(stepIndex, viewGeneration)`, `.stopped(reason)`.
- `SessionState` (21-row table in `docs/DESIGN.md` §6.2) is untouched. A stale batch or ambiguous target pauses into existing `.paused(.targetAmbiguousOrStalled)`; a Q5 step enters `.awaitingApproval`; no new UI labels are needed for the default path.

### 6.7 Integration points (file-level, proposed)

| Module / file | Change | Notes |
|---|---|---|
| `Sources/SkydiveCore/ProviderContracts.swift` | Add `ModelRole`, `TypedDecisionCapabilities`, optional `typedDecisions` on `CapabilityDescriptor` | Additive; default `nil`; existing initializers unchanged |
| `Sources/SkydiveCore/PerceptionTypes.swift` | Add `ObservationTier`, `ObservationFreshness`, `CaptureSource`, `VisualRegionCandidate` | `CandidateElement` unchanged |
| `Sources/SkydiveCore/MultimodalTypes.swift` | Add `LiveInvalidationReason`, `LiveObservationPolicy` | Reuse `FrameDiffResult`, `LumaGrid64x36` |
| `Sources/SkydiveCore/StepDecision.swift` | No change; reuse `ActionSpec` as the prebuilt option payload | Selector maps to existing actions |
| `Sources/SkydiveCore/SeamProtocols.swift` | Add `TypedDecisionBackend` (or place in a new `TypedDecisionContracts.swift`) | No breaking protocol changes |
| `Sources/SkydivePerception/ScreenCaptureService.swift` | Expose watcher/freshness hooks over the existing 2 fps stream; keep `queueDepth = 3` | No new TCC |
| `Sources/SkydivePerception/FrameDiffTracker.swift` | Reuse 64×36 luma/dirty rect; optionally cluster dirty tiles | Existing tests cover luma grid |
| `Sources/SkydivePerception/AXSnapshotter.swift`, `AXElementRegistry.swift` | Emit freshness/generation; keep 40 ms/80 ms caps | Existing `AXNotificationObserving` seam |
| `Sources/SkydivePerception/VisionSupplementer.swift` | Optional visual-region candidate builder (`#rN`, text/icon) | Off by default; extension-like separation |
| `Sources/SkydiveProviders/` | New `TypedDecisionBackend` adapters: `TypeSafeJevBackend`, `CloudflareClefBackend`, `LiquidD1LocalBackend`, `LocalJevLikeBackend`; preserve origin-pinned HTTP, Keychain, cross-origin refusal | Local adapter must respect loopback-only; hosted adapters show egress in provenance |
| `Sources/SkydiveProviders/ProviderConfigurationStore.swift`, `LiveModelBackendBuilder.swift` | Store/persist selector model choice separately from planner model | Do not silently reuse planner model as selector |
| `Sources/SkydiveOrchestrator/SessionCoordinator.swift`, `VisualTurnPolicy.swift` | Add `StepSelector` and `LiveObservationCoordinator`; integrate freshness checks; keep event-driven triggers | M3 file is actively modified; schedule after worker clears |
| `Sources/SkydiveMotor/AbortController.swift`, `PostActionVerifier.swift`, `ActionExecutor.swift` | Batch guard reuses abort epoch, PID/window/anchor checks; Q5 breaks batches | Keep ≤10/25 ms cut-off invariant |
| `Sources/SkydiveEval/` | Add T10/T11 fixtures and metrics (see §9) | Reuse JSONL recorder |
| `Sources/SkydiveUI/Inspector/ProvenanceStripView.swift`, `ModelPickerView.swift` | Show role (Planner/Selector), local/remote, sent modalities (text candidates vs regions vs image) | No new `SessionState` labels |
| `docs/DESIGN.md` | Do not edit in this pass; fold accepted parts into the next design revision | This doc is the proposal input |

---

## 7. Tradeoffs and failure modes

### 7.1 Tradeoff summary

| Choice | Benefit | Cost / risk | Decision |
|---|---|---|---|
| Event-driven watchers vs continuous video | Much less bandwidth/cost; background-friendly; measured accuracy gains | Watcher gaps; need fresh anchors; can miss very fast animations | **Default** |
| AX-first vs screenshot-first | Cheap, text-only, precise IDs | Gaps on canvas/games/Electron; partial trees | **Default with OCR/ROI fallback** |
| Typed Selector vs full planner per step | Sub-100 ms–1 s, tiny cost, probabilities/abstain | No reasoning; calibration/English bias; needs candidate construction | **Default for bounded steps** |
| Local decision model vs hosted Jev/Clef | Zero egress, predictable latency, no API keys | Memory/CPU/GPU contention; quality gap; runtime packaging | **Local-first**; hosted opt-in |
| Continuous local delta stream | Very low vision tokens; local-only; large speedup on reactive UI | Fails complex tasks; low-level hooks; thermal/memory; unmeasured on M4 24 GB | **Experimental** |
| Guarded batch up to 12 | Fewer round trips; measured cost/wall gains | Overshoot/drift; Q5 risk; harder to abort | **Start 1–4, cap 12, stop on change** |
| Foreground fallback | Covers apps with no background element info | Steals focus; conflicts with user input | **Per-app explicit opt-in** |

### 7.2 Failure modes and mitigations

| Failure | Detection | Mitigation / state |
|---|---|---|
| Stale observation after window swap/PID reuse | `viewGeneration`, PID, window membership, geometry, pixel anchor mismatch | Drop action, re-observe; pause `.paused(.targetAmbiguousOrStalled)` if repeated |
| Modal dialog appears mid-batch | Watcher/AX notification + screen delta; modal role | Stop batch immediately; re-observe; never auto-continue |
| Title-only change | Window title diff without geometry/content change | Do not interrupt (Cua evidence); keep plan |
| AX partial/hung app | 80 ms deadline, `isPartialSnapshot` | OCR/ROI fallback; bounded retries; pause if unresolved |
| Electron dormant AX tree | Sparse AX | `AXManualAccessibility` probe; OCR/region fallback; per-app recipe |
| Canvas/game/custom-drawn UI | Sparse AX + sparse OCR | ROI still or (later) local delta stream; text-only model → `.paused(.visionUnsupported)` |
| OCR error / small CJK text | Confidence, recall; 12 pt 1x pilot | ROI crop, 2x capture, visual regions; abstain; never guess without verification |
| Selector low confidence / calibration drift | Threshold and abstain | Fall back to Planner; re-observe; never dispatch an unknown option ID |
| Selector sees prompt-injected text | Candidate table built from screen text | Selector only chooses a prebuilt local action; Q5 gate is local; system contract keeps options closed |
| Hosted Selector egress of screen text | Provenance Strip, explicit model choice | Default local; hosted requires user-selected model; text candidates only unless explicitly allowed |
| Local model memory pressure/thermal | RSS/swap, latency drift | 4B/600M first; preflight memory; unload on idle; stop experiment on thermal cliff |
| Delta streaming loses global context | Eval traces; task failures | Keep overview keyframe; rolling window; abstain to Planner for complex steps; feature flag |
| Local streaming helper crash | Process exit, empty reply | Abort turn; fall back to v1 path only if the user-selected model is the local planner (no silent model switch) |
| Q5 action inside batch | `LocalConsequenceClassifier` | Break batch, enter `.awaitingApproval`, verify live, single-fire |
| TCC/permission revocation | `PermissionMonitor` preflight | Existing `.paused(.permissionRevoked(perm))`; no watcher bypass |
| macOS 27.3 protected app | `kAXError`/zero-delta detection | Existing `.paused(.protectedAppBlocked(app))`; surface per-app |

---

## 8. Staged adoption plan

All stages are additive and independently revertible. Each stage ends with a measured gate; no stage may weaken v1 safety or acceptance gates.

### Stage 0 — Measurement and identity probes (read-only; no code)
- Probe on the reference host: AX snapshot latency (already measured), OCR p50/p95 (measured), `SCStream` frame gap distribution, watcher event coalescing.
- Local decision models: Liquid d1-3B / d1-omni-600M via llama.cpp or MLX; local-jev 4B; Laya-MLX; CUA-S1 text/multimodal adapters; Clef 4-bit feasibility. Record RSS, p50/p95 latency, Japanese candidate accuracy, thermal notes.
- Hosted decision models (if owner approves a test): Jev API and Clef Workers AI latency from Japan; confirm whether images are sent by the adapter.
- Output: `docs` measurement note (new file only) and go/no-go for Stage 2.

### Stage 1 — Event-driven freshness (no new model)
- Add `ObservationFreshness`, single-use `viewGeneration`, watcher invalidation; keep v1 triggers and 2 fps stream.
- Integrate with existing `AXNotificationObserving`/`ScreenCaptureService`; no new TCC.
- Gate: 0 stale actions in window-swap/PID-reuse fixtures; no increase in `M3a`/`L4` latency; existing tests green.

### Stage 2 — Typed Selector (local-first)
- Add `TypedDecisionBackend`, `DecisionOption`, `StepSelector`; build candidate tables from `ObservationSnapshot`; map chosen ID to prebuilt `ActionSpec`; abstain → Planner.
- Start with the best measured local backend; add hosted Jev/Clef as explicit, user-selected options with provenance.
- Gate: selector accuracy target on a closed-set fixture (see §9); latency within budget; abstain behavior; 0 egress with local backend; no unknown-ID dispatch.

### Stage 3 — Guarded batches
- Add `LiveObservationPolicy`; start with max 4, measure, then consider up to 12; stop conditions on modal/window/geometry/PID/pixel anchor; Q5 interrupts.
- Gate: drift/swap tests pass with 0 post-stop actions; `AbortController` cut-off unchanged; batch benefit measured against single-step.

### Stage 4 — Local delta streaming experiment (feature flag, out-of-process helper)
- Prototype MLX delta-token path for the best-fitting 4B/9B local VLM; keep existing AX/OCR path as default.
- Gate on the reference host: ≥2× reaction speedup vs full-screenshot baseline on reactive UI; no regression on a small task set; memory ≤ budget; thermal acceptable; abort works. If it fails, keep it disabled and document.

### Stage 5 — Optional cloud live video (future)
- Only if a provider exposes a stable live-video API and the owner approves a new egress contract; requires a new `CapabilityDescriptor` flag and a separate provenance disclosure. Out of scope for v1/v1.1.

---

## 9. Acceptance criteria and validation plan

### 9.1 Metrics (new, additive to `docs/DESIGN.md` §8)

| Metric | Definition | Proposed gate |
|---|---|---|
| `P1_watcher_invalidation_latency` | Frame/AX change → `ObservationFreshness` invalidated | p50 ≤ 50 ms, p95 ≤ 120 ms (target; measure) |
| `P2_view_freshness_violation` | Actions dispatched on stale generation/PID/window/anchor | **0** in all tests |
| `P3_selector_latency` | `decideTyped` call → result | Local p50 ≤ 100 ms (d1/Laya class); Clef/hosted ≤ 400 ms; Jev ≤ 800 ms (measured 458–563 ms) |
| `P4_selector_accuracy` | Correct option on closed-set fixtures (EN + JA) | ≥ 95% clear cases; ambiguous cases must trigger abstain ≥ 90% |
| `P5_batch_stop_accuracy` | Batch stops on injected modal/window/geometry/pid/anchor change | 100%; 0 post-stop actions |
| `P6_selector_egress` | Bytes sent externally when local Selector selected | **0**; hosted Selector sends candidate text only by default (no image) |
| `P7_memory_footprint` | RSS delta for local Selector / delta stream helper | Selector ≤ 4 GiB; delta experiment ≤ 12 GiB on 24 GiB host; record swap |
| `P8_actions_per_minute` | Successful actions per minute on a fixture | ≥ current v1 baseline; target improvement consistent with measured latency |
| `P9_thermal_sustained` | p95 latency drift over 5 min active | ≤ 25% drift; no swap growth |
| `P10_compatibility` | Existing `M3a`, `L4`, `M5a`, T1–T9 gates | Unchanged or better; no new `SessionState` strings |

### 9.2 Validation experiments

1. **E1 — Streaming claim check (done):** OpenAI primary text verified. Record transport as unverified.
2. **E2 — Cua Driver Live replication (read-only measurement):** run the same 14 macOS foreground pairs with the pinned Unseen-Organon fixture set; compare background/foreground and cost; do not adopt third-party code.
3. **E3 — Local decision model bench:** d1-3B, d1-omni-600M, local-jev 4B, Laya-MLX, Clef-4bit (if it loads), CUA-S1 adapters on the reference host; measure latency, RSS, Japanese candidate accuracy, abstain calibration.
4. **E4 — Hosted decision model bench (opt-in):** Jev and Clef on a tiny synthetic candidate set; measure latency from Japan and confirm payload (no images unless explicitly enabled).
5. **E5 — Local delta-stream feasibility:** reproduce `mlx-delta-cua` on the reference host with 4B/9B 4-bit; measure reactive-step latency, token count, memory, thermal; confirm or refute the M4 Pro result.
6. **E6 — AX/OCR coverage:** T7 fixtures plus a sample of native/Electron/canvas apps; record sparse/partial AX rate and OCR recall.
7. **E7 — Watcher stop-condition fuzzing:** inject modal, window move, PID swap, pixel-anchor mismatch, title-only change; assert stop/no-stop behavior.
8. **E8 — Q5-in-batch:** ensure a batch containing `externalSend`/`publicPublish`/`permanentDelete` always pauses and never executes unapproved.

### 9.3 Exit criteria for folding into `docs/DESIGN.md`

- Stage 1 and 2 gates pass on the reference host with measured numbers.
- No new `SessionState` labels or UI strings are required for default operation.
- Provenance and egress are verified for every backend selected.
- `docs/DESIGN.md` review/audit conventions are followed (new revision, not an inline edit of the audited text).

---

## 10. Open questions (decisions required)

1. **Hosted decision models and screen-derived text:** may Unseen-Organon send a text candidate table (titles, roles, OCR snippets) to Jev/Clef when the user explicitly selects a hosted model? Default in this proposal: **no**, local-only unless the owner opts in; if opted in, never send screenshots by default.
2. **Default local Selector:** which of d1-3B, local-jev 4B, Laya-MLX, Clef-4bit, or CUA-S1 becomes the default after measurement? (No default until Stage 0 data exists.)
3. **Runtime packaging:** bundle a local decision runtime (LLaMA.cpp/MLX) inside Unseen-Organon, or expose it as a loopback local preset integrated through the existing `ModelBackend`/preset UI? The latter is simpler and matches LM Studio/Ollama/MLX LM presets.
4. **Foreground fallback:** should Unseen-Organon add explicit per-app foreground delivery for apps with no usable background AX, and how should it interact with the own-surface/takeover rules?
5. **USB HID motor:** is a hardware HID adapter worth a later spike for AX/CGEvent-resistant apps, or is it out of scope for privacy/safety reasons?
6. **Per-app recipes:** should "Skills" be modeled as optional per-app candidate providers/recipes (accelerators), not as the primary control loop?
7. **Cloud live video:** confirm v1/v1.1 stay non-streaming; revisit only if a provider exposes a live-video API and the owner approves the egress contract.
8. **Japanese calibration:** what labelled Japanese UI candidate set is authoritative for Selector confidence thresholds?

---

## 11. Sources

| ID | Source | Date | Type |
|---|---|---|---|
| S1 | OpenAI, "Meet Unseen-Organon": https://openai.com/index/meet-Unseen-Organon/ | 2026-12-14 (upd. 2026-12-18) | Primary |
| S2 | OpenAI, GPT-6.1 Terra system card addendum, Unseen-Organon appendix: https://deploymentsafety.openai.com/gpt-6-1-terra/Unseen-Organon | 2026-12-14 | Primary |
| S3 | OpenAI Help, "Using Unseen-Organon on Mac and Windows": https://help.openai.com/en/articles/20001745-using-Unseen-Organon-on-mac-and-windows | undated (observed 2026-12-19) | Primary |
| S4 | inoino, X post 2134859313130951011: https://x.com/inoino65536/status/2134859313130951011 | 2026-12-21 | Author testimony |
| S5 | natsume, X post 2134110732635791860 (quoting injaneity 2134034980720574974): https://x.com/natsume_aurlia/status/2134110732635791860 | 2026-12-19 | Secondary summary |
| S6 | trycua/cua PR #9647, "feat(cua-driver): pack desktop MCP with live window control across OSes": https://github.com/trycua/cua/pull/9647 | merged 2026-12-18 | Primary (author benchmark) |
| S7 | Cua docs, "Parse visual regions" / `jev-use`: https://cua.ai/docs/how-to-guides/driver/jev-use | 2026-12 | Primary docs |
| S8 | jev-chat/jev-chat-jarvis and jev-chat-jarvis-mac: https://github.com/jev-chat/jev-chat-jarvis | 2026-12 | Primary repo |
| S9 | Jev for Agents, "jev-chat-jarvis": https://jevforagents.com/builds/jev-chat-jarvis | 2026-12 | Secondary |
| S10 | TypeSafe docs, "Models": https://docs.typesafe.ai/models ; Jev pricing/measurement: https://github.com/WallerChen/jev-measured | 2026-09 / 2026-12 | Primary + independent measurement |
| S11 | jevdrive README: https://github.com/awesamarth/jevdrive | 2026-12-18 | Primary (author spot check) |
| S12 | Cloudflare, Clef docs: https://developers.cloudflare.com/workers-ai/models/clef/ ; blog: https://blog.cloudflare.com/clef-decision-models ; HF: https://huggingface.co/Cloudflare/clef | 2026-10-01 | Primary |
| S13 | Cloudflare, Clef 2 changelog: https://developers.cloudflare.com/changelog/post/2026-12-11-clef-2-workers-ai/ ; HF: https://huggingface.co/Cloudflare/clef-2 | 2026-12-11 | Primary |
| S14 | Liquid AI, "Open d1": https://liquid.ai/blog/d1-open ; HF: https://huggingface.co/LiquidAI/d1-omni-600M | 2026-12 | Primary |
| S15 | trycua/cua CUA-S1 model card: https://github.com/trycua/cua/blob/main/libs/cua-s1/MODEL_CARD.md | 2026-12 | Primary (research) |
| S16 | Jev local alternatives: https://www.jevtypesafeai.com/jev/local ; https://github.com/amithgc/local-jev | 2026-12 | Primary/author |
| S17 | local-jev README (JevBench 80.5% vs 86.6%) | 2026-12 | Author measurement |
| S18 | Meta, "Muse Ember 1.1": https://research.meta.ai/blog/muse-ember-1-1 | 2026-12-08 | Primary |
| S19 | Meta, "Muse Glimmer 1.5": https://research.meta.ai/blog/muse-glimmer-1-5 (coverage: the-decoder) | 2026-12-18 | Primary/secondary |
| S20 | DeepSeek-V4.1-Flash-1214: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214 ; computer use docs: https://api-docs.deepseek.com/guides/computer_use | 2026-12-14 | Primary |
| S21 | Gemini Helium: https://antigravity.google/docs/models ; https://ai.google.dev/gemini-api/docs/changelog ; model card | 2026-12-18 | Primary |
| S22 | mlx-delta-cua: https://github.com/iasonbax/mlx-delta-cua | 2026-12 | Primary (research prototype) |
| S23 | Apple, ScreenCaptureKit docs: https://developer.apple.com/documentation/screencapturekit | current | Primary |
| S24 | OpenHinoVoice: https://github.com/iiinno/OpenHinoVoice | 2026 | Primary |
| S25 | Electron accessibility docs (AXManualAccessibility): https://www.electronjs.org/docs/latest/tutorial/accessibility | current | Primary |
| S26 | Cua Driver Bench: https://cua.ai/blog/cua-driver-bench | 2026-11-06 | Primary |

**Local references:** `docs/DESIGN.md`; `docs/host-baseline.md`; an internal design note.

---

## Appendix A — Mapping to existing `docs/DESIGN.md`

| This document | Existing section | Compatibility |
|---|---|---|
| Observation tiers / freshness | §4.1–§4.4, §5.2 | Extends; no change to 2 fps / queueDepth / ROI rules |
| Typed Selector | §3.1, §3.3, §3.5 | Sibling to `ModelBackend`; no change to `StepDecision` |
| Guarded batches | §4.7.2, §4.8, §4.9 | Reuses epoch/rect guard, `AbortController`, `PostActionVerifier` |
| Q5 inside batches | §4.7.1, §7.1 | Unchanged; always interrupts |
| Provenance / no silent fallback | §3.2, §3.6, §5.5, §5.6 | Adds role/egress detail; no silent switch |
| Latency gates | §5.1, §8.1 | Additive metrics; existing gates unchanged |
| Milestones | §9 | Stages are post-M3 candidates; do not edit active M3 work |
| Non-goals | §1.3, §7.2 | Antigravity and live WebRTC remain excluded |

## Appendix B — What not to carry over

- Continuous cloud desktop video as the default.
- A hosted-only decision model with no local option.
- A USB HID motor as the primary input path.
- Per-app manual Skills as the primary control strategy.
- Treating a decision model's confidence as proof of success without post-action verification.
- Assuming a stereo "video" observation alone reproduces OpenAI's speed without the rebuilt inference/control loop.
- Treating third-party transport details (H.264/WebRTC/VideoToolbox) as verified OpenAI facts.
