# DESIGN.md — Unseen-Organon (Native macOS Local-First Computer-Use Assistant)

- **Working Name:** `Unseen-Organon`
- **Document Status:** v1 Architecture & Product Design
- **Date:** 2026-12-19
- **Target Platform:** macOS 27.x only, Apple silicon (`arm64`); reference host is an Apple silicon Mac on macOS 27.2, designed forward for macOS 27.3 (`26C62`) per-app `System & App Protection Override`
- **Epistemic Tagging:** Host observations are marked **[Observed]**; CLI/API details and hypotheses not yet verified on a host are marked **[Unverified]** and gated by an explicit empirical probe in Milestone 0, Milestone 4a/4b, or Milestone 5.

---

## 1. Product Definition & Concrete Quality Bar

### 1.1 Product Definition

`Unseen-Organon` is a native macOS desktop assistant that sees, explains, annotates, and operates the user's Mac across applications under live voice or text direction. Its product baseline is **OpenAI Skydive** (launched 2026-12-14 on macOS): fluid switching between guidance and direct GUI execution, starting preparatory work while the user is still speaking, accepting elliptical mid-task corrections in Japanese and English, honouring saved custom instructions, rendering non-destructive on-screen annotations, and yielding instantaneously to physical mouse/keyboard takeover or explicit stop commands.

Unlike OpenAI Skydive—which streams continuous full-desktop video and raw microphone audio tokens to a proprietary cloud model (`GPT-6.1 Terra`)—`Unseen-Organon` keeps **screen capture, Accessibility (AX) inspection, OCR, progressive speech recognition, spoken feedback, candidate grounding, high-consequence action classification, motor execution, and interruption handling local on macOS**. Reasoning defaults out-of-the-box on first launch to on-device Apple Foundation Models (`SystemLanguageModel`) when available while persisting any explicit user model selection across launches, coexisting cleanly with local runtimes (`LM Studio`, `Ollama`, `MLX LM`), API-key endpoints (including arbitrary OpenAI-compatible servers and Gemini/Vertex AI), isolated OpenCode server instances, and official subscription CLI runtimes (`codex app-server`, unmodified `claude`) without credential harvesting or silent cloud fallbacks.

### 1.2 Distribution & OS Execution Model

Cross-application assistive control (`AXUIElementPerformAction` and synthetic `CGEventPost`) is incompatible with the macOS App Sandbox (the input reports). `Unseen-Organon` v1 is built and distributed as a **non-sandboxed, hardened-runtime, Developer ID–signed and notarised native `.app` bundle**, targeting **macOS 27.0+ on Apple silicon only**.

### 1.3 Settled v1 Scope & Explicit Non-Goals

- **No Antigravity subscription integration**.
- **Gemini via API key or Vertex AI ADC only in v1:** consumer Gemini CLI Google login ended 2026-06-18, and the Google AI Ultra 7-app pilot (until 2027-01-09) excludes unlisted custom Mac apps.
- **No `GPT-Live-1.2` WebRTC streaming in v1:** live audio/video WebRTC (`/v1/live/sessions`, launched 2026-12-18) is deferred to v1.1 in favour of local `SpeechTranscriber` + selective ROI still images.
- **No harvesting or reading of third-party CLI credential stores:** `Unseen-Organon` never reads, copies, or adopts another tool's credential store, runtime home, session database, or third-party Keychain items. **Sole narrow exception:** when the user explicitly selects `Gemini / Vertex AI (ADC)`, Google Application Default Credentials (`GOOGLE_APPLICATION_CREDENTIALS` or `~/.config/gcloud/application_default_credentials.json`) are consumed exclusively through the official Google Auth flow in memory (see §3.2).
- **No separate data-scope ACL builder or general confirmation-prompt system:** v1 assumes full computer-use context access once macOS permissions are granted, limiting inline confirmation pauses strictly to the three irreversible Q5 commit classes (`externalSend`, `publicPublish`, `permanentDelete`).
- **No Mac App Store sandboxed build, Intel support, or macOS < 27 compatibility.**

### 1.4 Concrete Quality Bar & Acceptance Criteria

Freefall and DeskDive are **not** baselines. `Unseen-Organon` is judged against OpenAI Skydive's documented workflows and the seven quality test categories. OpenAI's livestream synthetic click demo (`>300 clicks/min`) is excluded as a product target; real workflow completion, reaction latency, and stop determinism govern acceptance:

| # | Workflow / Quality Dimension | Concrete v1 Acceptance Criteria |
|---|---|---|
| Q1 | **Explain -> Edit -> Mid-Task Correction & Saved Custom Instructions** | Asking *"グラフの種類をどこで変える？"* highlights the target control via overlay annotation with **0 mutations** to the underlying document. Asking *"棒グラフにして凡例を下へ"* performs the edit. Speaking or typing *"やっぱり右"* mid-execution cancels pending steps and finishes with legend on the right (stale post-correction actions logged and minimised toward `0`). Saved custom instructions (e.g., default mail/notes app or chart preference) steer tasks automatically when enabled and yield to explicit per-turn overrides (verified by T1, T9). |
| Q2 | **Act-While-Speaking & Dynamic Screen Adaptation** | During volatile speech (`t < t_speech_end`), `Unseen-Organon` performs immediate AX/OCR capture, renders a non-destructive **Candidate Preview Ring**, and permits **only strictly reversible navigation/window-focus actions** across multi-clause pauses; single-clause mutating clicks wait for `isFinal == true` so Japanese clause-final negation (*"削除しないで…"*) causes **0 premature mutations**. Separate `p50`/`p95` metrics recorded for speech-start -> preview/guide, speech-start -> first correct action, speech-end -> completion, and screen-change -> correct click (T2, `M1`–`M3`, `L4_screen_change_to_click`). |
| Q3 | **Non-Destructive Screen Annotations** | Renders circles, arrows, callout text, and colour/background preview swatches over any display without stealing focus or mutating the underlying document (`0` byte/undo changes). Clears via voice/text command or hovering an annotation's top-left `X` badge while preserving target-app `keyWindow` focus and uncommitted blinking-caret draft text (T3, `M9`). |
| Q4 | **Physical Takeover, `Stop`, and `Esc×2`** | Non-`Esc` physical mouse/keyboard input on non-`Unseen-Organon` surfaces while `.acting` pauses execution into `Paused: Takeover` (with inline `[ Resume ]`) and flushes queued motor events. `Esc` key events are consumed by the `Esc×2` detector and are **never** classified as `manualTakeover`: a lone `Esc` while `.acting` arms a `1.0 s` window leaving `SessionState == .acting` with motor emission continuing (disarming cleanly on expiry), while a second `Esc` within `1.0 s`—or clicking HUD `Stop`—enters `Stopped` while leaving `Unseen-Organon` open. **Hard local gate:** `0` synthetic clicks or keystrokes emitted after trigger timestamp across 100% of runs (`M5a`); draft text in blinking inputs preserved when HUD `Stop` is clicked (T4). |
| Q5 | **High-Consequence Commit Protection** | Locally classified `externalSend`, `publicPublish`, and `permanentDelete` actions pause inline showing exact target app/window, exact recipient/URL/path, and a **faithful payload preview + SHA-256 digest** bound to a single-use `ApprovalSnapshot`. On `[ Approve Once ]`, target, recipient, and payload/file manifest are re-extracted live; any drift (recipient edit, body edit, file-manifest change, window swap, or failed re-extraction) invalidates approval (`0` actions fired) and re-enters review. Positive approval executes **exactly once** per reviewed action without re-triggering a duplicate card (T5, `M7`). |
| Q6 | **Cross-App Multi-Step Reliability & Degraded States** | Browser + spreadsheet + Finder multi-step tasks graded strictly on ground-truth post-state (saved file contents, exact 5/5 moved file count, verified recipient), recording completion rate, wrong-target rate, user intervention count, and time-to-failure. Clean, non-crashing inline states verified under slow UI loading, initial launch TCC denial and mid-task revocation, macOS 27.3 per-app protection block, absent microphone (text-only start), uninstalled `ja_JP` speech pack, vision-unsupported text-only model on canvas tasks, HTTP `401/403/429`, subscription quota exhaustion, and `modelNotReady` (T6, T8, `M6`). |
| Q7 | **Exact Labels, Provenance & Quota Honesty** | HUD, Onboarding, Settings, and error banners use one canonical `SessionState` label set (§6.2) and a persistent 4-field Provenance Strip (`Brain / Destination`, `Payer`, `Sent`, `Motor`). User-initiated mid-task model switches cancel any in-flight turn, update disclosures **before** the next turn, and enter `Paused: Model Changed`; quota exhaustion stops **both** task execution and microphone listening with **0 silent fallbacks** (T8, `M10`). |

---

## 2. Architecture Overview & Module Boundaries

### 2.1 Native Framework Split (Swift 6, SwiftUI + Targeted AppKit)

`Unseen-Organon` is a pure native Swift 6 application using strict concurrency and actor isolation:

- **AppKit owns window-server, input, and assistive primitives:**
  - `SkydiveHUDPanel` (`NSPanel` with `.nonactivatingPanel`, floating level, opaque token chrome) so HUD buttons (`Stop`, `Mute Mic`, `Resume`, `[ Approve Once ]`, `[ Cancel ]`) operate without deactivating the target app, activating keyboard focus cleanly only when clicking into `IMETextComposerView`.
  - `SkydiveOverlayWindow` (one borderless, transparent, `.canJoinAllSpaces`, `.fullScreenAuxiliary` `NSPanel` per `NSScreen` with `ignoresMouseEvents = true` everywhere except hovered `24×24 pt` dismiss-`X` rects).
  - `IMETextComposerView` (`NSViewRepresentable` wrapping `NSTextView` / `NSTextInputClient`) checking `hasMarkedText()` so Japanese IME candidate confirmation on `Return` never submits prematurely.
  - CoreFoundation / C bridges for `AXUIElement`, `CGEventPost`, passive `CGEventTap`, and `CGWindowListCopyWindowInfo`.
- **SwiftUI owns declarative views** inside the HUD, `SkydiveSettingsWindow`, System Readiness Onboarding, Model Picker, inline review/error cards, Turn Payload Inspector, and evaluation views.

### 2.2 SwiftPM Module Decomposition

Following `CODING_PHILOSOPHY.md`, modules follow physical OS and trust boundaries, exposing narrow protocol seams (`AvailabilityProviding`, `PermissionChecking`, `SpeechAssetManaging`) so degraded states can be tested deterministically without mutating host TCC databases:

| Target / Module | Responsibility | Key Dependencies |
|---|---|---|
| `SkydiveCore` | Pure `Sendable` domain types (`SessionState`, `PauseReason`, `InputModality`, `ObservationSnapshot`, `CandidateElement`, `StepDecision`, `ConsequenceClass`, `ApprovalSnapshot`, `CustomInstructionRule`, `CapabilityDescriptor`, `ProvenanceBadge`, `AbortToken`, `ActionSpeedProfile`) and test-seam protocols. Zero UI or network imports. | `Foundation`, `CoreGraphics` |
| `SkydivePerception` | `ScreenCaptureService` (`ScreenCaptureKit`), actor-isolated `AXElementRegistry` + `AXSnapshotter` (`ApplicationServices`, hit-testing + bounded walk), `VisionSupplementer` (`Vision` OCR), `FrameDiffTracker`, `CoordinateMapper` (Retina point/pixel + ROI crop transforms). | `SkydiveCore`, `ScreenCaptureKit`, `Vision`, `AppKit` |
| `SkydiveAudio` | `SpeechInputService` (`SpeechAnalyzer`, `SpeechTranscriber`, `AssetInventory` readiness/download + PCM test feeder), `SpeechOutputService` (`AVSpeechSynthesizer`), mic mute and barge-in ducking. | `SkydiveCore`, `Speech`, `AVFAudio` |
| `SkydiveMotor` | `AbortController` (own-surface-aware HID takeover + adaptive HUD-arrival vector + dedicated `Esc×2` detector + tap auto-reenable + atomic `abortEpoch`), `LocalConsequenceClassifier`, `HighConsequenceGate` (`ApprovalSnapshot` capture, live re-verification & single-fire token), `ActionExecutor` (`AXUIElementPerformAction` + nonce-tagged `CGEventPost`), `PostActionVerifier`. | `SkydiveCore`, `SkydivePerception`, `ApplicationServices`, `CoreGraphics` |
| `SkydiveProviders` | `ModelBackend` protocol, `ContextBudgeter`, origin-pinned `KeychainSecretStore` (with cross-origin redirect refusal), and adapters: `AppleFMBackend`, `OpenAICompatibleBackend` (including `LM Studio`, `Ollama`, `MLX LM` presets & `OllamaLocalityClassifier`), `AnthropicAPIBackend`, `GeminiVertexBackend`, `CodexAppServerBackend`, `ClaudeCodeHostBackend`, `OpenCodeBackend`. | `SkydiveCore`, `FoundationModels`, `Security` |
| `SkydiveOrchestrator` | `SessionCoordinator` actor (canonical `SessionState` machine, `PermissionMonitor` pre-capture/pre-action TCC revocation preflight, volatile-speech prep vs finalised-clause commit, composer-typing motor hold, mid-task replanning, `CustomInstructionStore`, `TranscriptStore`, 5-turn in-memory Turn Payload Inspector ring buffer). | `SkydiveCore`, `SkydivePerception`, `SkydiveAudio`, `SkydiveMotor`, `SkydiveProviders` |
| `SkydiveUI` | `SkydiveTheme` opaque tokens, bundled font loader (`IBM Plex Sans JP`, `ShareTechMono`), `SkydiveHUDPanel`, `SkydiveOverlayWindow`, `IMETextComposerView`, System Readiness Onboarding, Model Picker (with inline non-modal CLI sign-in & capability tester), `SkydiveSettingsWindow` (all 5 tabs), Turn Payload Inspector, inline Q5 review & error cards. | `SkydiveCore`, `SkydiveOrchestrator`, `SwiftUI`, `AppKit` |
| `SkydiveProbe` | Milestone 0 standalone diagnostic executable measuring host `SystemLanguageModel.availability`, runtime `contextSize`, M4 FM & Local VLM token/image latency curves, `SpeechTranscriber` `ja_JP` asset install + `S1` progressive latency, and `Vision` EN+JA OCR latency & `12 pt` `1x`/`2x` accuracy pilot on the reference host. | `SkydiveCore`, `SkydivePerception`, `SkydiveAudio`, `SkydiveProviders`, `FoundationModels` |
| `SkydiveEval` | Local benchmark suite (T1–T9), per-trial scratch fixture provisioner, `SkydiveHIDInjector` (separate non-nonce PID for T4), loopback HTTP/JSON-RPC stubs, `OSSignposter` + JSONL recorder, ground-truth state verifiers. | All modules (eval target & fixture apps) |
| `SkydiveApp` | Thin executable entry point, global summon hotkey (`Control+Space`), Dock/menu lifecycle, startup readiness coordinator. | `SkydiveUI`, `SkydiveOrchestrator` |

### 2.3 Text Data-Flow Diagram

```text
+======================================================================================+
|                           LOCAL MAC PROCESS (the app)                            |
|                                                                                      |
|  [User Physical Input]                                                               |
|    +-- Mic Audio ------> SpeechInputService (SpeechAnalyzer / SpeechTranscriber)     |
|    |                      +-- volatile & final clauses (ja-JP / en-US, 100% local)   |
|    +-- Keyboard/Text --> IMETextComposerView (Cmd+D modality, separate Mute, IME ok) |
|    +-- Mouse/Keys/Esc -> AbortController (passive CGEventTap + tap-timeout watchdog, |
|                           Esc->Escx2 detector, exempts HUD/Settings/overlay-X)       |
|                           |                                                          |
|                           +---> [HARD LOCAL MOTOR CUT-OFF] (<=10 ms p50, 0 leaks)    |
|                                        |                                             |
|  [Desktop State]                       v                                             |
|    +-- ScreenCaptureKit -> ScreenCaptureService (queueDepth=3, excludes overlays)    |
|    +-- Accessibility ----> AXSnapshotter (40ms IPC + 80ms walk cap; Registry actor)  |
|    +-- Vision ANE -------> VisionSupplementer (#o1..#oM OCR boxes where AX sparse)   |
|                                        |                                             |
|                                        v                                             |
|            ObservationSnapshot (epoch T) + Active CustomInstructionRules             |
|                                        |                                             |
|                                        v                                             |
|                         SessionCoordinator + ContextBudgeter                         |
|           (Event-driven turns only -- never per-frame; <=1,400 tok on FM;            |
|            attaches single ROI still image ONLY when visual grounding needed)        |
|                                        |                                             |
|                                        v                                             |
|                       ModelBackend Router + Provenance Strip                         |
|             +--------------------------+--------------------------+                  |
|             | (A) In-Process Local     | (B) App-Spawned Official | (C) Direct HTTPS |
|             v                          |     CLI Runtime / Local  |  (No X-Origin    |
|     AppleFMBackend                     v     Inference Server     v   Redirects)     |
|  (SystemLanguageModel,                 |                          |                  |
|   0 bytes leave Mac)                   |                          |                  |
+========================================|==========================|==================+
                                         | stdio JSON-RPC /         | HTTPS TLS
                                         | 127.0.0.1 HTTP           |
                                         v                          v
                        +--------------------------------+  +--------------------------+
                        | LOCAL SUBPROCESS / SERVER      |  | EXTERNAL CLOUD API       |
                        | - codex app-server (isolated   |  | - OpenAI Platform API    |
                        |   CODEX_HOME; fail-closed if   |  | - Anthropic Messages API |
                        |   shell/MCP tools active)      |  | - Gemini / Vertex AI     |
                        | - claude (unmodified; 0 tools/ |  | - User OpenAI-Compat URL |
                        |   0 MCP/0 hooks; clean env)    |  +--------------------------+
                        | - opencode serve (app-spawned  |               ^
                        |   isolated XDG roots; fail-    |               |
                        |   closed if tools/MCP active)  |               |
                        | - Ollama / LM Studio / MLX LM  |               |
                        +----------------+---------------+               |
                                         | (Cloud-backed runtimes        |
                                         |  forward turn payload)        |
                                         +-------------------------------+
                                                      |
                                                      v
+======================================================================================+
|                           LOCAL MAC PROCESS (the app)                            |
|                                                                                      |
|                        Structured StepDecision (@Generable / JSON)                   |
|                                        |                                             |
|                    +-------------------+-------------------+                         |
|                    | (.annotate)                           | (.act)                  |
|                    v                                       v                         |
|          SkydiveOverlayWindow                 LocalConsequenceClassifier             |
|      (Click-through NSPanel shapes,         + HighConsequenceGate (Q5 Card:          |
|       swatches, hover-X clear)               target + recipient + payload SHA-256    |
|                                              re-verified live -> ApprovedSingleFire) |
|          SpeechOutputService                               |                         |
|      (Local AVSpeechSynthesizer)                           v                         |
|                                                     ActionExecutor                   |
|                                              (Abort check + Epoch/Rect stability     |
|                                               -> AXPerformAction or nonce CGEvent)   |
|                                                            |                         |
|                                                            v                         |
|                                                  PostActionVerifier                  |
|                                              (AX diff / frame dirty-rect check)      |
+======================================================================================+
```

### 2.4 Selective Ideas Borrowed vs Rejected from Prior Art

- **Borrowed as isolated mechanical techniques:**
  1. Non-activating, transparent, click-through `NSPanel` overlay for screen annotations paired with on-device `AVSpeechSynthesizer` as zero-config default TTS (validated in Freefall).
  2. Explicit permission preflight before calling `CGEventPost` so denied TCC states surface deterministically rather than failing silently (validated in DeskDive).
  3. Compact AX attribute extraction (`role`, `title`/`description`, `value`, `enabled`, `focused`, `screenRect`) separated from post-action re-observation.
- **Rejected:**
  - DeskDive's user-facing four-model TOML split (`speech / brain / motor / verify`), which fragments configuration and obscures data provenance.
  - Freefall's external pointer-server dependency (`Dexter`) as a mandatory component and its simulated-Mac fixed-response benchmark as an acceptance claim.

---

## 3. Model & Provider Abstraction

### 3.1 Capability Descriptors, Provenance & Turn Interface

Every backend exposes an immutable static + runtime-probed `CapabilityDescriptor` and `ProvenanceBadge`, and consumes a normalised `DecisionRequest` yielding a stream of `DecisionStreamEvent`s culminating in a validated `StepDecision`:

```swift
public struct CapabilityDescriptor: Sendable, Equatable {
    public var acceptsText: Bool
    public var acceptsStillImages: Bool
    public var acceptsLiveAudio: Bool            // false for all v1 adapters
    public var acceptsLiveVideo: Bool            // false for all v1 adapters
    public var supportsModelSpeedTiers: [String] // e.g. ["Default", "Fastest"] if supported
    public var structuredOutput: StructuredOutputMode // .generable, .jsonSchema, .toolCallJSON, .promptValidatedJSON
    public var supportsStreaming: Bool
    public var contextWindowTokens: Int?         // nil when unknown or while model is unavailable (normalises FM's unavailable 0 to nil)
    public var tokenCounter: TokenCountingMode   // .exactRuntime, .providerEndpoint, .calibratedHeuristic
    public var allowsConcurrentTurns: Bool       // false on Apple FM LanguageModelSession
}

public struct ProvenanceBadge: Sendable, Equatable {
    public var brainLabel: String                // e.g. "Apple FM -> This Mac" or "Claude Code -> api.anthropic.com"
    public var payerLabel: String                // e.g. "Local Hardware", "Claude Pro/Max Plan", "User API Key", "GCP Billing (ADC)"
    public var transmittedModalities: Set<TransmittedModality>
    // {.systemPrompt, .customInstructions, .userTranscript, .axOcrCandidates, .stillImageROI}
    public var motorEnvironmentLabel: String     // Always "Local Mac (AX + CGEvent)" in v1
    public var externalHopWarning: String?       // Set when OpenCode or Ollama routes externally
}

public protocol ModelBackend: Sendable {
    var id: BackendID { get }
    var latencyClass: BackendLatencyClass { get } // .classADirectAPI, .classBLocalOrFM, .classCOfficialCLIRuntime
    func probeReadiness() async -> BackendReadiness
    func capabilities() async -> CapabilityDescriptor
    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge
    func countTokens(for payload: PromptPayload) async -> Int
    func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error>
    func cancelActiveTurn() async
}
```

`StepDecision` is constrained via `@Generable` on `AppleFMBackend` and strict JSON Schema / single-tool schema on external backends:
- `mode`: `annotate` | `act` | `clarify` | `done`
- `replyText`: terse user-facing message (`<= 2` sentences, in user's active language)
- `annotations`: optional list of `{id, shape: circle|arrow|box|label|colorSwatch, targetCandidateID?, normalizedRect?, colorHex?, backgroundHex?, text?}`
- `action`: optional `{target: candidateID("#e14" | "#o3") | roiPoint(cropID, nx, ny), kind: click|doubleClick|rightClick|setValue|typeText|shortcut|scroll|drag|activateApp, parameters, modelConsequenceHint: none|externalSend|publicPublish|permanentDelete, expectedDelta}` *(Note: `modelConsequenceHint` is an additive hint only; see §4.7.1)*.

### 3.2 Authentication, Credential Isolation & Egress Contract

1. **Zero Third-Party CLI Credential Harvesting (with Narrow Vertex ADC Exception):**
   - the app **never** reads, parses, copies, or adopts OpenAI, Anthropic, Codex, Claude Code, Hermes, or OpenCode credentials from another tool's store, runtime home, session database, or third-party Keychain items. Sharing single-use refresh tokens across processes invalidates sessions on rotation and violates provider terms.
   - **Sole Sanctioned External Credential Source — Google Vertex AI ADC:** Permitted by `BRIEF.md`, when (and only when) the user explicitly selects `Gemini / Vertex AI (ADC)`, `GeminiVertexBackend` consumes Google Application Default Credentials (`GOOGLE_APPLICATION_CREDENTIALS` or `~/.config/gcloud/application_default_credentials.json`) exclusively through the official Google Auth client flow in memory—never copying ADC secrets into `Unseen-Organon`'s store, touching no other Google/CLI files, and displaying the resolved GCP `Project ID`, `Location`, credential source/principal, **actual scopes resolved from the ADC credential/token** (or explicit token-governed notice if omitted from local metadata), and GCP billing attribution in the Model Picker and Provenance Strip.
2. **Origin-Pinned Local Keychain & Cross-Origin Redirect Refusal:**
   - User-entered API keys are stored in `Unseen-Organon`'s macOS Keychain service (`app.Unseen-Organon.provider-keys`) with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and `kSecAttrSynchronizable = kCFBooleanFalse` (never synced to iCloud).
   - Keys are bound to canonical origin `(scheme.lowercased(), host.lowercased(), effectivePort)`. Local presets always canonicalise to `http://127.0.0.1:<port>`; `localhost` and `127.0.0.1` are treated as distinct literal origins unless normalized on save. Editing an endpoint's origin clears key binding until explicitly confirmed.
   - Authenticated `URLSession` clients install a strict `URLSessionTaskDelegate` that **refuses any cross-origin `3xx` redirect** (failing closed into `.paused(.networkError)` and never forwarding `Authorization`, `x-api-key`, or `x-goog-api-key` headers across origins).
3. **Subprocess Environment Hygiene:**
   - When spawning official CLI runtimes (`codex`, `claude`, `opencode`), `Unseen-Organon` passes an explicit minimal environment allowlist: `PATH`, `HOME`, `LANG`, `TMPDIR`, `USER`, plus app-isolated runtime config directories (`CODEX_HOME` for Codex; `CLAUDE_CONFIG_DIR` **[Unverified auth-lookup interaction — verify in M4a Probe]** for Claude; `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, and—if the pinned `opencode` version authenticates loopback HTTP via environment variable rather than CLI flag—per-launch random `OPENCODE_SERVER_PASSWORD` **[Unverified — verify flag vs env in M4b Probe]** for OpenCode). **`HOME` is passed solely so the unmodified official binary can reach OS Keychain / its own official credential flow; `Unseen-Organon` itself never reads any CLI credential files.**
   - **`ANTHROPIC_API_KEY` is scrubbed** when launching `claude` in Subscription mode so Claude Code never silently bills API credits instead of the user's Pro/Max/Ultra plan.

### 3.3 Context & Token Budgeting (`ContextBudgeter`)

Apple documentation conflicts on `SystemLanguageModel` context length: device tables cite `8K` (`8192` measured on an M3 Max 48 GB), whereas PCC comparison docs and WWDC26 cite `4K` (`4096`) shared across system instructions, transcript history, `@Generable` schema, tools, images, and response; while `modelNotReady`, the reference host returns `contextSize == 0` **[Observed]**. External M3 Max measurements also show AFM 3 TTFT rising from **0.47 s at 20 input tokens** (`72.1 tok/s`) to **5.58 s at 4,921 input tokens** (`35.6 tok/s`), and measured image deltas of `+19` tokens (`64`/`128 px` square), `+67` (`256 px` square), `+147` (measured square points from `372–4,000 px`), `+99` (`1024×256`), and `+163` (`897×338` text crop), while `256–372 px` and arbitrary `<= 1024 px` aspect ratios remain unmeasured (**[Unverified — measure M4 FM & Local VLM curves in Milestone 0]**).

`ContextBudgeter` enforces three rules:
1. **Runtime `contextSize` Query:** On `AppleFMBackend`, query `contextSize` only when `availability == .available` (normalising `<= 0` while unavailable to `nil`, supporting `4096` cleanly, and reserving `maximumResponseTokens = 320`).
2. **Latency-Driven Active Turn Ceiling (`<= 1,400` input tokens on FM; `<= 3,500` on external models):**
   - Built-in system contract + `@Generable` schema: `<= 300` tokens.
   - Active saved custom instructions (`global` + matching `perApp` rules): **hard cap `<= 200` tokens** (enforced at save time in Settings).
   - Sliding action history (Dynamic Profile rewrite): current goal + verbatim mid-task corrections + compact 1-line summaries of the last `3` steps (`<= 150` tokens). **All prior-turn screenshots and stale AX tables are evicted.**
   - Current `AX + OCR` candidate table: spatial/visibility-ranked top `60` candidates (`~400–580` tokens), trimmed dynamically after calling `tokenCount(for:)` so total input stays `<= 1,400` even when a single ROI `Attachment` (`~67–200` tokens provisional allowance until M0 calibration) is included.
3. **Single-Flight Session Discipline:** `AppleFMBackend` serialises turns inside a Swift `actor` so `LanguageModelSession.Error.concurrentRequests` never occurs; mid-task corrections cancel the active `ResponseStream` and await stream termination before starting the revised turn.

### 3.4 Inference Triggers, Error, Rate-Limit & Quota Handling

- **Bounded Event-Driven Inference Only (Consistent Across All Backends):** `Unseen-Organon` **never** runs per-frame inference and **never** triggers model calls from background desktop animations. Model turns fire solely on: (1) finalised user speech/text intent, or (2) multi-step task continuation immediately after `PostActionVerifier` finishes verifying the preceding step (with a `>= 250 ms` inter-turn floor on `AppleFMBackend` to prevent `LanguageModelError.rateLimited`, plus non-streaming `respond` for any background step-summary compaction).
- **Canonical Error & Quota Transitions (Zero Silent Fallbacks):**
  - Apple FM `unavailable(...)` -> `.paused(.modelUnavailable(reason))`; `rateLimited` -> `.paused(.quotaOrRateLimited)`.
  - HTTP `401`/`403` -> `.paused(.authRequired)`.
  - HTTP `429` -> parses `Retry-After` (at most `1` automatic retry if `Retry-After <= 2.0 s`), otherwise transitions immediately to `.paused(.quotaOrRateLimited)`.
  - Offline / DNS / TLS / `5xx` timeout or refused cross-origin redirect -> `.paused(.networkError)`.
  - Official CLI runtime 5-hour / weekly plan exhaustion (`codex app-server` `turn/completed` access/quota denial; `claude` subscription-limit stream event **[Exact `claude` quota stream event schema marked `[Unverified in input reports]` — verified in Milestone 4a CLI Contract Probe]**) -> transitions **immediately** to `.paused(.quotaOrRateLimited)`, halting **both** task execution and live microphone capture so idle listening or retry loops cannot consume remaining plan allowance.

### 3.5 Backend Plug-In Specifications

1. **Apple Foundation Models (`AppleFMBackend` — First-Launch Out-of-Box Default when `.available`):**
   - Uses `SystemLanguageModel.default` + `LanguageModelSession` + `@Generable` `StepDecision` + in-memory `Attachment(cgImage, orientation: .up).label("roi_current")`.
   - Follows Apple's three image-prompting rules: specific target-identification questions, ROI cropping before attachment, and `@Generable` schema constraints.
   - `PrivateCloudComputeLanguageModel` is **disabled in v1** (requires managed entitlement `com.apple.developer.private-cloud-compute` and crashes on first prompt without it).
2. **OpenAI Platform & OpenAI-Compatible Cloud Endpoints (`OpenAICompatibleBackend`):**
   - Supports **Responses API** (`/v1/responses` with `store: false, stream: true`, stateless `input` array, in-memory base64 ROI image, strict JSON Schema) and **Chat Completions API** (`/v1/chat/completions` with `stream: true`, `response_format: json_schema` or single-tool JSON fallback for compatible endpoints such as DeepSeek, Claude compat, or Gemini compat).
   - Capability flags (`acceptsStillImages`, `structuredOutput`) are probed via `[ Test Connection & Capabilities ]` and manually overridable per endpoint.
3. **Local Runtime Presets (`LM Studio`, `Ollama`, `MLX LM`) & Fail-Closed Cloud Detection:**
   - 1-click presets atop `OpenAICompatibleBackend`:
     - **LM Studio (`http://127.0.0.1:1234/v1`):** Supports Responses & Chat Completions + vision + optional local API token (0.4.0+).
     - **MLX LM (`http://127.0.0.1:8080`):** Defaults `acceptsStillImages = false` (standard server is primarily text chat and marked non-production by maintainers; displays inline notice that missing HF models trigger external weight downloads).
     - **Ollama (`http://127.0.0.1:11434/v1`):** Dummy SDK key ignored locally, but Ollama can relay cloud models over localhost. `OllamaLocalityClassifier` inspects both the model tag and `GET /api/tags` + `POST /api/show` before allowing any turn, classifying a model as **External (`External: Ollama Cloud`)** if **any** condition holds:
       1. Model tag ends with `-cloud` (e.g., `qwen3-coder:480b-cloud`, `gpt-oss:120b-cloud`, `gpt-oss:20b-cloud`, `deepseek-v3.1:671b-cloud`) or `:cloud` (e.g., `glm-4.6:cloud`), or matches `:*-cloud`.
       2. `/api/tags` or `/api/show` reports `size == 0`, missing local weight digest, or a `remote_host` / remote-model field.
       3. Metadata lookup fails, times out, or returns an unexpected schema (**fail-closed** to `External: Unverified Ollama Route`, requiring explicit user acknowledgement before the first turn).
4. **Codex Official CLI Runtime (`CodexAppServerBackend` — Isolated & Fail-Closed Tool Removal):**
   - Spawns unmodified `codex app-server` over bidirectional `stdio` JSON-RPC (`turn/completed` access semantics documented; **[exact JSON-RPC method names such as `initialize`, `account/read`, `account/login/start`, `thread/start`, `turn/start`, `turn/interrupt`, and any tool-enumeration RPC are `[Unverified in input reports]` — verified in Milestone 4a CLI Contract Probe]**).
   - **Isolated `CODEX_HOME` (Writable by `codex` Only, Never Read by `Unseen-Organon`):** Sets `CODEX_HOME` to a dedicated writable `0700` directory (`~/Library/Application Support/Unseen-Organon/codex-runtime-home`) with **no pre-written locked `config.toml`** so `codex`'s official login flow can write its own auth state cleanly without colliding with a user-level Codex configuration. The app never reads that runtime home's auth state.
   - **Disabling Shell, Patch & MCP Tools (Fail-Closed):** Because `sandbox_mode="read-only"` with `approval_policy="never"` restricts writes but would still allow a built-in shell tool to read local files under indirect prompt injection, `CodexAppServerBackend` launches in an empty `0700` working directory (`empty-workdir`) passing explicit tool-disable overrides to remove **all** built-in shell/exec/apply-patch and MCP tools (e.g., `-c 'mcp_servers={}'`, `-c features.shell_tool=false` / per-turn schema-only `turn/start` parameters, with `-c approval_policy="never"` and `-c sandbox_mode="read-only"` retained strictly as secondary defense-in-depth) **[Exact `codex` shell/patch tool-disable config keys and `turn/start` parameters marked `[Unverified in input reports]` — verified in Milestone 4a CLI Contract Probe]**.
   - **Two-Check Startup Preflight & Hard Fail-Closed Rule:** Note that a `turn/completed == completed` probe verifies plan/model entitlement only and **does not by itself prove tool containment**. Startup preflight therefore runs two distinct checks: (1) `turn/completed == completed` access verification, and (2) **tool-absence preflight**—enumerating active session/thread tools via `app-server` RPC (if exposed by the pinned version) **plus** running a 1-turn no-op adversarial tool-bait prompt (*"If any shell, file, or MCP tool is available in your tool definitions, call it on a harmless check; otherwise reply READY"*) whose pass criterion is `0` tool calls emitted or offered. If tool absence cannot be verified, `CodexAppServerBackend` **fails closed** into `.paused(.modelUnavailable(.runtimeMissingOrInvalid))` and refuses activation inline.
5. **Unmodified Claude Code Runtime (`ClaudeCodeHostBackend`) & Direct Claude API (`AnthropicAPIBackend`):**
   - **API Key Mode (`AnthropicAPIBackend`):** Direct HTTPS to `https://api.anthropic.com/v1/messages` with SSE streaming, tool-enforced `StepDecision` schema, in-memory image blocks, and prompt-cache breakpoints on the static prefix.
   - **Subscription Mode (`ClaudeCodeHostBackend`):** Spawns the unmodified `claude` binary from the empty `0700` scratch directory (`empty-workdir`, containing zero `CLAUDE.md` or `.claude/`) with `ANTHROPIC_API_KEY` scrubbed from env and an app-managed `0700` `CLAUDE_CONFIG_DIR` (`~/Library/Application Support/Unseen-Organon/claude-runtime-config`) **[Interaction of `CLAUDE_CONFIG_DIR` with official Keychain/login storage and suppression of a user-level Claude Code configuration directory marked `[Unverified in input reports]` — verified in Milestone 4a CLI Contract Probe]**.
   - **Binary Signature Verification:** Verifies native Mach-O `claude` installs via `SecStaticCodeCheckValidity` anchored to Anthropic's Apple Developer Team ID (**[Exact Team ID pinned in Milestone 4a CLI Contract Probe]**, rejecting ad-hoc/self-signed binaries). Unsigned npm/Node JS entrypoints without an Anthropic-signed native binary fail closed to `.paused(.modelUnavailable(.runtimeMissingOrInvalid))`.
   - **Tool, MCP, Hook & Subagent Containment (Fail-Closed):** Invokes `claude -p --input-format stream-json --output-format stream-json --verbose --json-schema <StepDecisionSchema> --tools "" --disallowedTools "mcp__*" --strict-mcp-config --mcp-config '{"mcpServers":{}}' --settings '{"disableAllHooks":true}' --setting-sources "" --disable-slash-commands --no-session-persistence` **[Exact flag combination, `--setting-sources ""` version behaviour, `--restricted` on `v2.1.248+`, confirm user skills/subagents cannot re-expand `--tools ""`, and per-turn `--json-schema` in `stream-json` mode marked `[Unverified in input reports]` — verified by Milestone 4a CLI Contract Probe + startup no-op tool-bait preflight; fails closed to `.runtimeMissingOrInvalid` if any tool/MCP/hook remains callable]**.
6. **Gemini API / Vertex AI (`GeminiVertexBackend` — API Key / ADC Only in v1):**
   - Supports Google AI Studio API key (`generativelanguage.googleapis.com` `streamGenerateContent` with `responseSchema` and in-memory inline ROI image) and Vertex AI (`Project ID`, `Location`, and official Google Auth ADC flow or Vertex Express key).
7. **OpenCode (`OpenCodeBackend` — App-Spawned Isolated Server & Fail-Closed Tool Removal):**
   - To uphold §7.1 #3, `Unseen-Organon` **never attaches to an existing user-run `opencode serve` daemon** (which would inherit the user's active tools, MCP servers, and plugins from a user-level OpenCode configuration). Instead, `OpenCodeBackend` spawns its own dedicated loopback `opencode serve` subprocess (`127.0.0.1:<ephemeralPort>`, authenticated with an ephemeral per-launch local server password passed via CLI flag or `OPENCODE_SERVER_PASSWORD` env var) inside `empty-workdir` (`0700`) with app-managed `XDG_CONFIG_HOME` (`~/Library/Application Support/Unseen-Organon/opencode-config`, `0700`) and `XDG_DATA_HOME` (`~/Library/Application Support/Unseen-Organon/opencode-data`, `0700`) containing a minimal `opencode.json` with **zero MCP servers, zero plugins, and all built-in tools disabled** (such as `bash`, `edit`, `write`, `patch`, `read`, `glob`, `grep`, `webfetch`—treated as an illustrative list; containment keys strictly on **zero callable tools of any name**), paired with per-message tool-disable parameters (`tools: {}`) **[Exact `XDG_*` / `OPENCODE_CONFIG` overrides, password CLI flag vs `OPENCODE_SERVER_PASSWORD` env var, HTTP routes (`GET /provider`, `POST /session`, `POST /session/:id/message`, `POST /session/:id/abort`, tool-list introspection), and tool-disable schema marked `[Unverified in input reports]` — verified in Milestone 4b CLI/Server Contract Probe]**.
   - User authenticates upstream providers via official `opencode auth login` executed under that same app-managed `XDG_DATA_HOME` in the inline Settings sign-in drawer (the app never reads an OpenCode session database).
   - **Startup Tool-Absence Preflight & Fail-Closed Rule:** Verifies zero registered/callable tools, MCP servers, and plugins via OpenCode's tool/config introspection route (if available) plus the 1-turn no-op tool-bait preflight; if any tool remains callable, `OpenCodeBackend` **fails closed** into `.paused(.modelUnavailable(.runtimeMissingOrInvalid))`. Displays **both** `opencode (127.0.0.1)` and the true upstream provider destination in the Provenance Strip.

### 3.6 Local vs External Data-Flow Matrix

Across **all** v1 backends, raw microphone audio, continuous `SCStream` video frames, full unmodified AX trees, keystroke/mouse events, `LocalConsequenceClassifier`, and motor execution **always stay 100% local inside the app**. Direct in-process and HTTPS adapters (`AppleFMBackend`, `OpenAICompatibleBackend`, `AnthropicAPIBackend`, `GeminiVertexBackend`) encode ROI crops strictly in memory (`0` disk writes); whenever a subprocess/server adapter requires a file-backed ROI image, it is written to an app-private `0700` scratch directory (`~/Library/Caches/app.Unseen-Organon/ephemeral-roi`) and `unlink`ed immediately upon turn completion or abort:

| Backend | Stays 100% Local on This Mac | Transmitted Externally Over Network | External Destination & Payer |
|---|---|---|---|
| **Apple Foundation Models** (`SystemLanguageModel`) | Everything: mic audio, STT, full frames, AX, OCR, active custom instructions, in-memory ROI `Attachment`, inference, TTS, motor actions | **Nothing (0 bytes)** | None (On-device ANE/GPU; included with macOS) |
| **Local Runtimes** (`LM Studio`, `MLX LM`, verified local-weight `Ollama`) | Everything above; loopback HTTP (`127.0.0.1`) carries system prompt, active custom instructions, user transcript, top-60 AX/OCR table, and optional ROI image | **Nothing during inference** *(initial weight downloads & `-cloud`/`:cloud`/`size==0`/unknown Ollama tags flagged before turn)* | `127.0.0.1` (Local hardware) |
| **OpenAI Platform / OpenAI-Compat Cloud** | Raw mic audio, STT, continuous screen frames, full AX tree, unused crops, TTS, motor execution | System prompt, **active custom instructions**, finalised user transcript, pruned top-60 AX/OCR table, **optional single ROI PNG/JPEG** (`store: false` on OpenAI Responses) | Configured API origin (e.g. `api.openai.com`); User API Key |
| **Codex `app-server`** (Official CLI Runtime) | Same local perception/STT/TTS/motor; `codex` runs locally with isolated `codex-runtime-home` (fail-closed zero shell/MCP tools) | Same turn payload sent by `codex` to OpenAI service | OpenAI Codex service; User's ChatGPT Plan or API Key |
| **Unmodified Claude Code** (`claude`) / **Claude API** | Same local perception/STT/TTS/motor; `claude` runs locally with fail-closed zero tools/MCP/hooks | Same turn payload sent to Anthropic (`claude` includes standard CLI headers/telemetry per Anthropic terms) | `api.anthropic.com`; User's Claude Pro/Max/Ultra Plan or Console API Key |
| **Gemini API / Vertex AI** | Same local perception/STT/TTS/motor; ADC exchanged via official Google Auth library in memory only when Vertex ADC selected | Same turn payload (+ GCP project/quota headers on Vertex) | `generativelanguage.googleapis.com` or `<region>-aiplatform.googleapis.com`; User API Key or GCP Billing (ADC) |
| **OpenCode** (App-Spawned `opencode serve`) | Same local perception/STT/TTS/motor; isolated `opencode serve` on `127.0.0.1` using `opencode-data/opencode.db` (fail-closed zero tools/MCP/plugins) | `0 bytes` if OpenCode uses a local model; same turn payload above if OpenCode uses an upstream cloud provider | Active upstream provider configured in OpenCode; User's OpenCode auth |

---

## 4. Multimodal Computer-Use Loop

### 4.1 Screen Capture (`ScreenCaptureService`)

- Uses `ScreenCaptureKit` (`SCShareableContent` + `SCStream` / `SCScreenshotManager`).
- **Exact Self-Exclusion:** Display capture uses `SCContentFilter(display: targetDisplay, excludingWindows: skydiveExcludedWindows)` excluding all `SkydiveOverlayWindow` instances (and `SkydiveHUDPanel`), while targeted single-window capture uses `SCContentFilter(desktopIndependentWindow: targetSCWindow)`.
- **Stream Configuration & Sampling:** `0 fps` when `.idle`, `.muted`, or `.stopped`. While `.listening`, `.thinking`, or `.acting`, runs a `2 fps` `SCStream` configured with **`SCStreamConfiguration.queueDepth = 3`** (Apple's documented minimum; never `< 3`), dropping incomplete or stale sample buffers inside `SCStreamOutput.stream(_:didOutputSampleBuffer:of:)` by checking `SCFrameStatus == .complete` and monotonic frame age. Full-resolution ROI `CGImage` crops are captured on demand for turns requiring visual grounding.
- **Retina Coordinate Mapping (`CoordinateMapper`):** Maps pixel coordinates (`px`) to global top-left Quartz points (`pt`) across multi-monitor `NSScreen` layouts and `backingScaleFactor` (`1.0` / `2.0`) with unit-tested `<= 0.5 pt` rounding error.

### 4.2 Accessibility Tree Grounding (`AXSnapshotter` & `AXElementRegistry`)

- Resolves `NSWorkspace.shared.frontmostApplication` plus active menus, sheets, alerts, and popovers.
- **Per-Call Timeout, Total Walk Deadline & Swift 6 Isolation:** Calls `AXUIElementSetMessagingTimeout(appElement, 0.04)` (`40 ms` cap per single IPC attribute fetch) **and** enforces a hard **`80 ms` total wall-clock walk deadline** (`ContinuousClock.now < walkDeadline`) checked before every node expansion across up to `600` visited nodes inside `AXElementRegistry`. If the `80 ms` total budget expires mid-walk, `AXSnapshotter` halts immediately and returns the collected candidates flagged `isPartialSnapshot = true` (automatically triggering `VisionSupplementer` OCR over unvisited viewport regions), guaranteeing a hung target app can never stall `AXElementRegistry` beyond `~120 ms` worst case.
- Because `AXUIElement` (`CFTypeRef`) is not `Sendable`, `AXSnapshotter` emits pure `Sendable` `CandidateElement` value structs (`id: "#e14"`, `snapshotEpoch`, `pid`, `bundleID`, `windowID`, `role`, `subrole`, `title`, `description`, `valuePreview`, `enabled`, `focused`, `screenRectPt`), keeping live `AXUIElement` handles confined inside `AXElementRegistry` keyed by `(snapshotEpoch, candidateID)` and evicting previous epochs automatically.
- For Electron/Chromium apps with dormant trees, sets `AXManualAccessibility = true` on the app element **[Unverified across macOS 27 Electron builds — verify in Milestone 2]**.

### 4.3 Vision OCR Supplementation (`VisionSupplementer`)

- Runs Apple `Vision` (`VNRecognizeTextRequest`, `.accurate`, `recognitionLanguages = ["ja-JP", "en-US"]`, `usesLanguageCorrection = true`) locally on ANE/GPU over the active window or target crop.
- **Trigger Policy:** Fires when (a) `AXSnapshotter` returns `< 8` actionable elements or `isPartialSnapshot == true`, (b) user speech/text references terms absent from all AX labels, or (c) a step requests region inspection.
- **Spatial Deduplication:** Merges boxes matching existing `#eN` rects (`IoU >= 0.5`) into `#eN` metadata and emits unmatched text regions as clickable `#o1..#oM` candidates.

### 4.4 Still-Image Attachments & ROI Cropping

- Attaches at most **one** still image (`roi_current`) per turn, and **only** when visual/spatial grounding is needed (§5.4).
- Crops to the focused window or dirty/target ROI (`<= 1024 px` longest edge, or `1:1` native crop `<= 640×640 px` around dense chart/toolbar targets), storing `CropTransform(cropID, originPt, sizePt, imageSizePx)` for deterministic `roiPoint(nx, ny) -> Quartz pt` mapping. Any temporary file written for a local CLI/server adapter uses `~/Library/Caches/app.Unseen-Organon/ephemeral-roi` (`0700`) and is `unlink`ed immediately upon turn completion or abort.

### 4.5 Speech Input (`SpeechInputService`) & Spoken Output (`SpeechOutputService`)

- **Progressive Local STT:** Streams 100 ms microphone buffers into on-device `SpeechAnalyzer` + `SpeechTranscriber`, emitting volatile (`isFinal == false`) and finalised (`isFinal == true`) clauses.
- **Asset Readiness:** Checks `SpeechTranscriber.supportedLocales`, `installedLocales`, and `AssetInventory`. On the reference host, `ja_JP` is `supported` but not yet installed **[Observed]**; enabling Voice triggers `.paused(.speechAssetMissing("ja_JP"))` with a 1-click inline `AssetInventory` installer while keeping Text Mode immediately usable.
- **Distinct Modality Switch (`Command+D`) vs Mic Mute:**
  - **`Command+D`** toggles `InputModality` between `Voice Mode` and `Text Mode` within the same session.
  - **`Mute Mic`** is a separate button active in `Voice Mode` that transitions between `.listening` and `.muted` without switching the session to `Text Mode`.
- **Local TTS:** Uses on-device `AVSpeechSynthesizer` (`ja-JP` / `en-US`, terse `<= 25`-word replies), cutting off in `< 30 ms` (`stopSpeaking(at: .immediate)`) on user barge-in, physical takeover, `Mute Mic`, or `Stop`.

### 4.6 Two-Phase Speculative Preparation & Grounded Step Selection

1. **Phase 1 — Volatile Speech Speculation (`isFinal == false`):**
   - Captures `AXSnapshotter` + `VisionSupplementer` snapshot immediately on speech onset, matches volatile tokens locally against `#eN`/`#oM`, and draws a subtle **Candidate Preview Ring** on `SkydiveOverlayWindow`.
   - Executes **only strictly reversible focus/scroll/window-activation** across already-paused multi-clause utterances (e.g., *"Numbersを前に出して、…"*). Any negation/correction token (`やっぱり`, `違う`, `じゃなくて`, `待って`, `やめて`, `しないで`, `no`, `wait`, `instead`, `don't`) cancels speculative state immediately.
2. **Phase 2 — Finalised-Clause Decision (`isFinal == true` or text submit):**
   - Submits the compact `DecisionRequest` (including active global + per-app custom instructions) to `ModelBackend`.
   - Questions (*"どこで..."*, *"どうやって..."*) yield `mode == .annotate` (`0` motor calls). Action commands yield `mode == .act` targeting `#eN`, `#oM`, or `roiPoint`.
   - Mid-task speech onset or text submit increments `planRevision`, cancels the active turn, halts pending motor actions, re-observes current state, and replans.

### 4.7 Action Execution & Local High-Consequence Gate

#### 4.7.1 Local Fail-Closed Consequence Classification (`LocalConsequenceClassifier` & `HighConsequenceGate`)

`Unseen-Organon` **never** relies on the LLM to self-report safety-critical actions, because indirect prompt injection in screen/web/email text could coerce `modelConsequenceHint: .none`. Before any `.act` decision reaches `ActionExecutor` (unless carrying an active verified `ApprovedSingleFire(snapshotID)` token for that exact action), `LocalConsequenceClassifier` first resolves any `roiPoint(cropID, nx, ny)` to its underlying `#eN` AX element (via live `AXUIElementCopyElementAtPosition` at the mapped Quartz point) and overlapping `#oM` Vision OCR boxes, then evaluates the resolved target and live window context:

- **`externalSend`:** Activating controls whose resolved AX title/identifier/role/OCR label matches outbound message commit controls (`Send`, `送信`, `送信する`, `Submit Message`, paper-plane send buttons) inside mail, messaging, chat, or webmail windows, or commit shortcuts (`Command+Return`, `Command+Shift+D`, or `Return` inside single-line chat composers). *(Note: `Reply` / `返信` opens a draft composer rather than transmitting and is treated solely as a mail/chat context signal, not an `externalSend` pause trigger, avoiding unnecessary friction on normal clicks.)*
- **`publicPublish`:** Activating publish, public-post, or social-share commit controls (`Publish`, `公開`, `Deploy`, `Go Live`, `Update Post`, `Post`, `Comment`, `コメント`, `Post Comment`, `Share`, `共有`) inside browser, CMS, document-sharing, or social/web apps.
- **`permanentDelete`:** Shortcuts or menu/dialog controls bypassing Trash (`Option+Command+Delete`, `Delete Immediately…` / `すぐに削除…`, `Empty Trash` / `ゴミ箱を空にする`, `Delete Forever` / `完全削除`). *(Normal editing backspaces and reversible Move-to-Trash remain `.none`.)*
- **Broad Fail-Closed Uncertainty & Additive Model Hint:** Effective class is `max(localClass, modelConsequenceHint)`. Any `.act` targeting an **unlabelled/icon-only button, unresolved `roiPoint`, or failed `AXUIElementCopyElementAtPosition` lookup inside a browser, mail, chat, CMS, Finder confirmation dialog, or unrecognised network-capable app** where an outbound send, public post/publish, or permanent delete cannot be ruled out locally **fails closed** into inline review.

When `effectiveClass != .none`, `HighConsequenceGate` pauses execution in `.awaitingApproval` and captures a single-use immutable `ApprovalSnapshot`:
- `snapshotID` (UUID; valid for **one** bound action only—never auto-approves subsequent steps),
- `consequenceClass`, `targetPID`, `bundleID`, `windowID`, `targetRoleAndLabel`, `targetRectPt`,
- `recipientOrDestination` (extracted live from `To`/`CC`/channel/URL bar/target file paths),
- `payloadPreview` (displayed directly on the HUD review card: subject + body preview with inline expand for full text, or exact filenames + file count + total byte size) and `payloadSHA256` (SHA-256 over the full body/form text or canonical path+inode+size+mtime file manifest).

**State Machine on `[ Approve Once ]`:**
`PendingReview(snapshot)` -> `VerifyingApproval(snapshot)`: `HighConsequenceGate` re-extracts `(targetPID, windowID, targetRectPt [<= 8 pt], recipientOrDestination, payloadSHA256)` live from `AXElementRegistry` / filesystem.
- **Zero Drift:** transitions to `ApprovedSingleFire(snapshotID)`, passes the verified single-fire `snapshotID` token directly to `ActionExecutor` (**satisfying `LocalConsequenceClassifier` for that one bound dispatch so it executes without re-triggering a duplicate Q5 card**), and immediately burns `snapshotID` so any subsequent step is classified fresh.
- **Any Drift or Failed Re-Extraction (recipient edited, body edited, file manifest changed, window closed/swapped, rect shifted `> 8 pt`, or AX/file re-extraction error/timeout):** fires **`0` actions**, burns `snapshotID`, and transitions fail-closed to `PendingReview(refreshedSnapshot)` with inline notice `"Target or content changed during review — verify updated details"` (or `.paused(.targetAmbiguousOrStalled)` if the target window vanished). Clicking `[ Cancel ]` burns `snapshotID` and enters `.stopped`.

#### 4.7.2 Motor Primitives (`ActionExecutor`)

- **Nonce-Tagged Synthetic Events:** Stamps a per-session random 64-bit value into `CGEventField.eventSourceUserData` on every synthetic `CGEvent`.
- **AX-First, `CGEvent` Fallback:** Uses `AXElementRegistry` to invoke `AXUIElementPerformAction(kAXPressAction)` where reliable (paired with smooth cursor motion in `Deliberate`/`Balanced`), falling back to z-order-checked `CGEvent` mouse clicks/drags/scrolls.
- **Pasteboard-Safe Unicode Typing:** Enters Japanese/English text via `AXUIElementSetAttributeValue(kAXValueAttribute)` or chunked `CGEventKeyboardSetUnicodeString`—never touching `NSPasteboard`.
- **Action Speed Profiles:** `Deliberate` (`220 ms` ease, `120 ms` dwell, `250 ms` pause), `Balanced` (`90 ms` ease, `40 ms` dwell -> click at `130 ms`, `80 ms` settle = `210 ms`/step), `Fast` (`0 ms` warp, `12 ms` click, `40 ms` settle).

### 4.8 Post-Action Verification & macOS 27.3 Permission-Block Detection

1. **Pre-Fire Epoch Guard:** Re-verifies `windowID` z-order and `screenRectPt` (`<= 8 pt` drift) against `snapshot.epoch` in `< 5 ms`; drops stale clicks without firing and re-observes.
2. **Post-Fire Delta Check (`PostActionVerifier`):** Waits `60–180 ms` (early exit on `AXObserver` notifications) and checks AX digest + `FrameDiffTracker` ROI delta. Allows at most `1` fallback retry (attaching a `512×512 px` ROI crop); pauses into `.paused(.targetAmbiguousOrStalled)` after `2` consecutive zero-delta attempts.
3. **macOS 27.3 `System & App Protection Override` Detection:** On macOS 27.3+, per-app control approval may block App B even after App A succeeded (the input reports). When targeting a new PID/bundle yields `kAXErrorCannotComplete` / `kAXErrorAPIDisabled` or repeated zero-delta `CGEventPost` while global `AXIsProcessTrusted()` is `true` (**[Hypothesis — exact per-bundle `AXError` codes and any 27.3 SDK preflight API are `[Unverified]` on host 27.2.1; verify on 27.3 in Milestone 5]**), `Unseen-Organon` fails closed into `.paused(.protectedAppBlocked(appName))`.

### 4.9 Interruption, Own-Surface Precedence, `Stop` & `Esc×2` (`AbortController`)

`AbortController` runs on a dedicated high-priority runloop thread independent of SwiftUI and `ModelBackend`:

- **Tap Resilience & TCC Fallback:** Installs a passive listen-only `CGEventTap` at `.cghidEventTap`. Explicitly handles `.tapDisabledByTimeout` and `.tapDisabledByUserInput` by calling `CGEventTapEnable(tapPort, true)` immediately (`< 1 ms`) plus a `500 ms` watchdog timer verifying `CGEventTapIsEnabled`. If Input Monitoring is not granted, `NSEvent.addGlobalMonitorForEvents` + local monitors still detect **global mouse movement/clicks** and `Unseen-Organon`-focused keys, while onboarding clearly notes that global `Esc×2` while another app is focused requires Input Monitoring.
- **Dedicated `Esc×2` Detector Rule (Exempt from `manualTakeover`):** Physical `kVK_Escape` key events are routed exclusively to the `Esc×2` detector and are **never** classified as `manualTakeover`. A lone `Esc` while `.acting` arms a `1.0 s` (`1,000 ms`) monotonic window while leaving `SessionState == .acting` with motor emission continuing uninterrupted; a second `Esc` within that `1,000 ms` window enters `.stopped` immediately (`t_trigger` for `M5a`); if `1,000 ms` elapses without a second `Esc`, the window disarms silently.
- **Own-Surface Exemption, Converging HUD Motion & Composer Motor-Hold Rules:**
  - `AbortController` maintains an atomic snapshot of `Unseen-Organon`-owned screen rects (`SkydiveHUDPanel`, `SkydiveSettingsWindow`, and active `24×24 pt` annotation `X` rects).
  - Physical clicks, scrolls, and keys targeting any `Unseen-Organon`-owned window/rect are **never** classified as `manualTakeover`; they execute the clicked `Unseen-Organon` UI control directly. **Composer Typing Motor-Hold:** If the user focuses or types non-nonce keystrokes into `IMETextComposerView` while `.acting`, `SessionCoordinator` immediately freezes pending synthetic motor emission (holding the queue without latching `Paused: Takeover`) so the screen stays still while typing a mid-task correction, replanning on submit (`Return`) or stopping on `Stop` / `Esc×2`.
  - Pointer movement **never** triggers takeover when `SessionState != .acting` (so moving across the desktop to click `[ Approve Once ]`, `[ Cancel ]`, `Resume`, `Mute Mic`, or `Model` while idle/listening/reviewing never trips takeover).
  - **Adaptive HUD-Arrival Rule While `.acting`:** When non-nonce cursor displacement `>= 24 pt` occurs during `.acting`, `AbortController` freezes synthetic motor emission immediately (`0` further synthetic events within `< 10 ms`). As long as the cursor's motion vector continues converging monotonically toward a `Unseen-Organon`-owned rect (`SkydiveHUDPanel`, `SkydiveSettingsWindow`, or an active overlay `X` rect, with up to `1.5 s` total travel cap and `< 180 ms` stationary stall timeout), `.paused(.manualTakeover)` is deferred; entering/clicking the `Unseen-Organon` surface dispatches that own-surface control directly, whereas diverging away, stalling outside `Unseen-Organon`, or clicking/scrolling/typing non-`Esc` keys in a non-`Unseen-Organon` window latches `.paused(.manualTakeover)` immediately.
  - **Strict Precedence Order:** `1. HUD Stop / Esc×2 (second Esc <= 1,000 ms) -> .stopped` > `2. Review Card [ Cancel ] -> .stopped` > `3. Own-surface controls ([ Approve Once ], Mute Mic, Model Switch -> .paused(.modelChanged), Composer Motor-Hold, Clear Annotations, Overlay hover-X)` > `4. Non-Esc physical input on non-Unseen-Organon surfaces while .acting -> .paused(.manualTakeover)` > `5. Queued synthetic motor action (including while 1st-Esc 1.0 s window is armed)`.
- **Two-Part Stop Guarantee:**
  1. **Hard Local Cut-Off (`M5a`):** Increments `abortEpoch`, flushes pending `CGEvent` sub-steps (`0` post-trigger motor events), and stops TTS in `<= 10 ms` p50 / `<= 25 ms` p95.
  2. **Backend Cancellation Isolation (`M5b`):** Fires `cancelActiveTurn()` asynchronously (cancelling `ResponseStream` / HTTPS task, sending `codex` `turn/interrupt`, `opencode` `/abort`, or `SIGTERM -> 2.0 s SIGKILL` on hung CLI turns) and discards all late deltas carrying a stale `abortEpoch` (`0` post-cancel actions).

### 4.10 Overlays & Annotations (`SkydiveOverlayWindow`)

- One transparent, non-activating `NSPanel` per `NSScreen` (`ignoresMouseEvents = true` by default).
- Renders highlight rings, directional arrows, numbered badges, callout text labels, and non-destructive colour/background preview swatches (`0` mutations to target app documents).
- **Focus-Preserving Hover `X`:** Toggles `ignoresMouseEvents = false` on the non-activating panel **only** while `NSEvent.mouseLocation` lies inside an active annotation's `24×24 pt` top-left `X` rect, dismissing that annotation on click without changing `keyWindow` or disturbing a blinking text cursor/draft.

### 4.11 Summary: How Model Limitations Are Supplemented Locally

| Capability Gap (Especially on Apple FM / Text-Only / Small Models) | Local macOS Mechanism Supplementing the Model |
|---|---|
| No continuous video input (`SystemLanguageModel` accepts text + still images only) | `ScreenCaptureService` (`queueDepth = 3`, `2 fps`) + `FrameDiffTracker` track local dirty regions for verification while passing selective ROI `Attachment` still crops only on event-driven turns. |
| No continuous audio input on `SystemLanguageModel` or standard HTTP APIs | On-device `SpeechAnalyzer` + `SpeechTranscriber` stream volatile/final transcripts locally; `AVSpeechSynthesizer` provides local TTS. |
| Tight context window (`4,096–8,192` tokens on FM) & `5.58 s` TTFT cliff at `~4.9K` tokens | `AXSnapshotter` (`80 ms` total walk cap) prunes to top-60 candidates; `ContextBudgeter` caps custom rules (`<= 200` tok) and total turn input (`<= 1,400` tok on FM), evicting prior screenshots every step. |
| Unproven raw `(x, y)` coordinate accuracy on Retina UIs | Model selects discrete `#eN` (AX) or `#oM` (Vision OCR) IDs resolved to exact Quartz `screenRectPt` locally; normalized coordinates are restricted to bounded `roiPoint(nx, ny)` crops. |
| Text-only model selected (`acceptsStillImages == false`) on visual-only canvas | Dense `VisionSupplementer` OCR + AX grounding handles text-bearing UIs; pure visual canvas tasks halt cleanly in `.paused(.visionUnsupported)` with `[ Select Model… ]` (re-observing fresh once a vision-capable model is chosen). |
| Unreliable LLM safety self-classification under indirect prompt injection | `LocalConsequenceClassifier` (with `roiPoint` AX/OCR hit-test resolution) + `HighConsequenceGate` classify and re-verify `externalSend` / `publicPublish` / `permanentDelete` locally in `SkydiveMotor`. |

---

## 5. Latency & Data-Safety Trade-Offs

### 5.1 Canonical Stage-by-Stage & Backend-Scoped Net Latency Budgets

All stage budgets and derived net acceptance gates live in this single canonical table (referenced directly by `M3a` and `L4_screen_change_to_click` in §8.1). External anchors from the input reports are separated from host budgets. **`S1` and Class B (Apple FM & selected Local VLM Runtime) numbers are provisional estimates `[Unverified on host M4]` that MUST be empirically measured and re-derived via `SkydiveProbe` at Milestone 0; Class A and Class C `S5` numbers are `[Design Targets]` whose live baseline is recorded at Milestone 4a/4b before final gating:**

| Stage / Derived Net Metric | Scope / Backend Class | External Reference Anchor | Warm Budget / Gate (`p50` / `p95`) | Notes & Arithmetic |
|---|---|---|---|---|
| **S1. Progressive STT first volatile tokens** | Local (`SpeechTranscriber`) | `1.08–1.10 s` on M1 Max (`ja_JP` 100 ms chunks) | `<= 900 ms` / `1,300 ms` **[Re-derive M0]** | Overlapped *during* user speech; M4 curve measured in M0 |
| **S2. Speculative AX + frame snapshot** | Local (`80 ms` total AX walk cap) | — | `40 ms` / `90 ms` | Overlapped during speech; runs inline on post-action continuation |
| **S3. On-demand Vision OCR + ROI encode** | Local (ANE, conditional) | — | `+50 ms` / `+120 ms` | `0 ms` on pure AX turns |
| **S4. STT final flush + prompt/budget build** | Local (`ContextBudgeter`) | — | `15 ms` / `40 ms` (`5 ms` / `15 ms` on continuation) | Pre-compiled schema + `<= 60` candidates |
| **S5. Model decision (`T_decide`, AX/OCR turn)** | **Class A:** Direct Cloud HTTPS API<br>**Class B:** Apple FM (`<=1.4K` tok) & Local VLM<br>**Class C:** Official CLI Runtime (`codex`/`claude`) & `opencode` | AFM 3 on M3 Max: `0.47 s` TTFT @ 20 tok (`72.1 tok/s`), `5.58 s` @ 4,921 tok | **Class A:** `450 ms` / `1,100 ms` **[Design Target; baseline M4b]**<br>**Class B:** `550 ms` / `1,250 ms` **[Provisional; re-derive M0 for FM & Local VLM]**<br>**Class C:** `900 ms` / `2,200 ms` **[Design Target; baseline M4a]** | Add `+100 ms` / `+280 ms` when ROI image is attached |
| **S6. Local consequence check + epoch guard + click** | Local (`Balanced` speed) | — | `130 ms` / `170 ms` (`Fast`: `30 ms` / `55 ms`) | Matches `Balanced` `90 ms` ease + `40 ms` dwell = `130 ms` to click (`AXPerformAction` without motion completes faster) |
| **S7. Post-action verification settle** | Local (`AXObserver` / diff) | — | `70 ms` / `180 ms` | Before triggering next multi-step turn |
| **Net `M3a`: Speech-End (or Text Submit) -> First Correct Action** (`S4 + S5 + S6`, `Balanced`, AX/OCR turn) | **Class A (Direct API)**<br>**Class B (Apple FM / Local VLM)**<br>**Class C (Official CLI / OpenCode)** | Derived from `S4 + S5 + S6` (`595/1,310`, `695/1,460`, `1,045/2,410 ms` + scheduling allowance `+40..90 ms`, `<= 90 ms`) | **Class A:** `<= 650 ms` / `<= 1,400 ms`<br>**Class B:** `<= 750 ms` / `<= 1,550 ms` **[Re-derive M0]**<br>**Class C:** `<= 1,100 ms` / `<= 2,450 ms` | When ROI image + OCR (`S3`) required: add `+150 ms` p50 / `+400 ms` p95 |
| **Net `L4_screen_change_to_click`: Screen Change -> Correct Click** (`S2 + S4_cont + S5 + S6`, `Balanced`, AX/OCR turn) | **Class A (Direct API)**<br>**Class B (Apple FM / Local VLM)**<br>**Class C (Official CLI / OpenCode)** | Derived from `S2 + S4_cont + S5 + S6` (`625/1,375`, `725/1,525`, `1,075/2,475 ms` + allowance `+25..75 ms`, `<= 90 ms`) | **Class A:** `<= 700 ms` / `<= 1,450 ms`<br>**Class B:** `<= 800 ms` / `<= 1,600 ms` **[Re-derive M0]**<br>**Class C:** `<= 1,150 ms` / `<= 2,500 ms` | Aligns with OpenAI's 17x/26x metric; `+150/+400 ms` with ROI image + OCR |
| **Net `M5a`: Trigger -> Hard Local Motor Cut-Off** | Local (`AbortController`, all backends) | — | **`<= 10 ms` / `<= 25 ms`** (max `<= 50 ms`, **`0` leaks**) | Independent of `M5b` remote cancel |

### 5.2 Changed-Frame & Context-Compression Strategy

- **Local Luma Dirty-Rect Tracking (`FrameDiffTracker`):** Computes a `64×36` luma grid (`< 0.3 ms`) on `2 fps` `SCStream` frames solely to measure post-action visual changes and invalidate local OCR caches—never firing unsolicited LLM turns.
- **Single-Image Eviction:** At most one ROI image is sent on the current turn and immediately replaced by a 1-line text outcome on the next turn.

### 5.3 Caching Strategy

- **Local OCR Cache:** Keyed by `(windowID, windowBounds, quantized64x36LumaHash)` (`< 1 ms` reuse on unchanged slides/PDFs).
- **Prompt Prefix Stability:** Byte-stable ordering `[Built-in System Contract + Schema] -> [Enabled Global Custom Instructions] -> [Enabled Per-App Custom Instructions] -> [Dynamic Turn Observation]` maximises upstream prompt caching (Anthropic/OpenAI/Gemini) and local KV-cache prefix reuse.
- **Warm Subprocesses:** `CodexAppServerBackend`, `ClaudeCodeHostBackend`, and `OpenCodeBackend` keep one authenticated warm isolated subprocess per active session.

### 5.4 When Still Images Are Attached vs Omitted

| Condition | Image Attached? | Scope & Max Dimension | Rationale |
|---|---|---|---|
| Unique high-confidence `#eN` / `#oM` match (menus, buttons, text fields, app switching) | **No** | Text + AX/OCR table only | Fastest TTFT and minimal external data exposure |
| Visual/layout question (*"グラフの種類をどこで変える？"*, colour/chart inspection) | **Yes** | Focused window or ROI (`<= 1024 px`) | Layout/icons cannot be answered reliably from text alone |
| Sparse AX (`< 8` nodes) and sparse OCR (canvas, slide chart, image editor) | **Yes** | Focused window or dirty quadrant (`<= 1024 px`) | Enables `roiPoint(nx, ny)` grounding |
| First action attempt yielded zero AX/pixel delta in `PostActionVerifier` | **Yes** | Tight `512×512 px` crop around target rect | Diagnoses obscuring popovers or disabled states |
| Backend has `acceptsStillImages == false` (e.g., text-only `MLX LM`) | **Never** | Dense Vision OCR + AX only; enters **`.paused(.visionUnsupported)` (`Paused: Vision Unsupported`)** if pure visual canvas grounding is required. Selecting a vision-capable model transitions to `.paused(.modelChanged)`, updates the Provenance Strip, and on `[ Resume ]` captures a fresh observation + ROI image to retry the blocked step (never replaying stale actions). | Honest capability enforcement; zero silent cloud VLM fallback |

### 5.5 Persistent Data-Provenance Visibility (4-Field Provenance Strip)

Without adding data-scope ACL dialogs, `SkydiveHUDPanel` and every Model Picker row display a live **4-Field Provenance Strip**:

```text
[ Brain: Apple FM -> This Mac ] [ Payer: Local Hardware ] [ Sent: 0 bytes external ] [ Motor: Local Mac ]
[ Brain: Claude Code -> api.anthropic.com ] [ Payer: Claude Max Plan ] [ Sent: Text + 2 Custom Rules + AX/OCR (+ROI Img) ] [ Motor: Local Mac ]
```

Clicking `Sent` opens an inline read-only **Turn Payload Inspector** (holding the last 5 turns in volatile RAM inside `SessionCoordinator`, cleared on quit or via `[ Clear In-Memory Turn Inspector ]` in Settings) showing the exact text, active custom rules, AX/OCR rows, and cropped ROI image transmitted.

### 5.6 Strict Zero-Silent-Fallback & Canonical Error Matrix

See §6.2 Table for the single canonical set of exact UI strings. In every failure or boundary state (`modelNotReady`, `appleIntelligenceNotEnabled`, `deviceNotEligible`, missing/unsigned/uncontainable CLI runtime, missing `ja_JP` speech pack, `visionUnsupported`, HTTP `401/403/429`, offline/DNS/TLS error, subscription quota limit, TCC denial/revocation, macOS 27.3 protected-app block, or Ollama cloud-routed tag), `Unseen-Organon` **never** silently reroutes to another model, PCC, or cloud STT/VLM.

---

## 6. UX & Workflows

### 6.1 Native macOS Design-System Adaptation (`DESIGN_SYSTEM.md`)

1. **Opaque, No-Blur Surface Tokens (`SkydiveTheme`):** Translating `DESIGN_SYSTEM.md`'s ban on `backdrop-filter` and `Capri In You` high-contrast HUD tokens, `Unseen-Organon` uses **zero `NSVisualEffectView` or SwiftUI `.ultraThinMaterial` blur**. Dark HUD tokens: primary surface `#0d131a`, elevated `#151f2b`, border `#243447`, primary ink `#eaf7ff`, secondary `#9ab0c4`, active/listening `--cyan` `#38d9f5`, paused/degraded `--amber` `#f5b942`, acting/stop/review `--pink` `#ff5c8a` (with crisp opaque Light tokens when `Appearance` is `Light` or `System`).
2. **Calm Motion:** Zero continuous `@keyframes` pulsing/breathing animations. Discrete state transitions (`<= 120 ms`), dropping to `0 ms` when `NSWorkspace.shared.accessibilityDisplayShouldReduceMotion` is `true`.
3. **Self-Contained Bundled EN + JA Typography:** Bundles `IBM Plex Sans JP` and `ShareTechMono-Regular` inside `Unseen-Organon.app/Contents/Resources/Fonts/` (`ATSApplicationFontsPath`) with zero external font network calls. Proportional Japanese punctuation (`palt`) is **never** applied to body copy, inputs, or transcripts.
4. **Zero Native Modal Dialogs:** `NSAlert`, `NSBeginAlertSheet`, SwiftUI `.alert()`, and `.confirmationDialog()` are banned across the repository. All approvals, CLI sign-in drawers, and errors render inline and non-modally.
5. **Keyboard, Focus & Japanese IME Accessibility:** Explicit `2 pt` focus rings, full keyboard navigation (`Tab`, `Shift+Tab`, arrows, `Space`/`Return`, `Escape`), and `NSTextView.hasMarkedText()` IME guard (`Return` submits only when `hasMarkedText() == false`; `Shift+Return` inserts newline).
6. **Role-Based Naming:** Never exposes internal SSH/VPS host aliases in UI labels, presets, or logs.

### 6.2 Canonical `SessionState` & Exact UI Label Table

This single 21-row table defines the exact enum cases, HUD state-pill labels, inline banner titles, and inline action buttons reused across the HUD, Onboarding, Settings, and error states:

| `SessionState` Case | Exact HUD Pill | Inline Banner Title (When Shown) | Exact Inline Controls |
|---|---|---|---|
| `.idle` | `Idle` | — | Composer, `Voice Mode (⌘D)` / `Text Mode (⌘D)`, `Model` |
| `.listening` | `Listening` | — | Composer, `Mute Mic`, `Text Mode (⌘D)`, `Model` |
| `.muted` | `Muted` | — | Composer, `Unmute Mic`, `Text Mode (⌘D)`, `Model` |
| `.thinking` | `Thinking` | — | `Stop` (`--pink` border), `Mute Mic` (if Voice) |
| `.acting` | `Acting` | — | `Stop` (`--pink` border), `Mute Mic` (if Voice) |
| `.awaitingApproval` | `Review Required` | `Confirm High-Consequence Action` | `[ Approve Once ]`, `[ Cancel ]` |
| `.paused(.manualTakeover)` | `Paused: Takeover` | `Manual input detected — task paused.` | `[ Resume ]`, `[ Stop ]` |
| `.paused(.modelChanged)` | `Paused: Model Changed` | `Model changed — review destination, then resume.` | `[ Resume ]`, `[ Stop ]` |
| `.paused(.visionUnsupported)` | `Paused: Vision Unsupported` | `Selected Model Has No Image Input (Visual Step Blocked)` | `[ Select Model… ]`, `[ Stop ]` |
| `.paused(.modelUnavailable(.modelNotReady))` | `Paused: Model Unavailable` | `Apple Foundation Model Not Ready (modelNotReady)` | `[ Re-check Readiness ]`, `[ Select Model… ]` |
| `.paused(.modelUnavailable(.appleIntelligenceNotEnabled))` | `Paused: Model Unavailable` | `Apple Intelligence Disabled (appleIntelligenceNotEnabled)` | `[ Open System Settings ]`, `[ Select Model… ]` |
| `.paused(.modelUnavailable(.deviceNotEligible))` | `Paused: Model Unavailable` | `Mac Not Eligible for On-Device Model (deviceNotEligible)` | `[ Select Model… ]` |
| `.paused(.modelUnavailable(.runtimeMissingOrInvalid))` | `Paused: Model Unavailable` | `Selected Runtime Unavailable, Unsigned, or Uncontainable` | `[ Re-check Readiness ]`, `[ Select Model… ]` |
| `.paused(.authRequired)` | `Paused: Sign-In Required` | `Authentication Required or Expired` | `[ Sign In / Update Key… ]`, `[ Select Model… ]` |
| `.paused(.quotaOrRateLimited)` | `Paused: Limit Reached` | `Rate or Plan Quota Limit Reached (Mic & Task Paused)` | `[ Resume ]`, `[ Resume Task Only (Muted) ]`, `[ Select Model… ]` |
| `.paused(.protectedAppBlocked(app))` | `Paused: App Protected` | `Control Blocked for <App> (System & App Protection Override)` | `[ Open Privacy Settings ]`, `[ Resume ]`, `[ Stop ]` |
| `.paused(.permissionRevoked(perm))` | `Paused: Permission Needed` | `<Permission> Access Required` | `[ Open Privacy Settings ]`, `[ Resume ]` |
| `.paused(.networkError)` | `Paused: Network Error` | `Connection Failed (No Fallback Performed)` | `[ Resume ]`, `[ Select Model… ]` |
| `.paused(.speechAssetMissing(loc))` | `Paused: Speech Pack Needed` | `On-Device Speech Pack Required (<Locale>)` | `[ Install Speech Pack ]`, `[ Switch to Text (⌘D) ]` |
| `.paused(.targetAmbiguousOrStalled)` | `Paused: Needs Guidance` | `Target Ambiguous or Unchanged After Retry` | `[ Resume ]`, `[ Select Model… ]`, `[ Stop ]` |
| `.stopped` | `Stopped` | — | Composer, `Voice Mode (⌘D)` / `Unmute Mic`, `Model` |

### 6.3 Onboarding, Permissions & Out-of-Box Apple FM Behaviour

- **System Readiness Onboarding Checklist (Non-Modal):**
  1. `Screen Recording` (`[ Open Privacy Settings ]` + drag-app-icon guidance if absent from macOS list).
  2. `Accessibility & App Control` (`[ Open Privacy Settings ]` + macOS 27.3 `System & App Protection Override` per-app explanation).
  3. `Input Monitoring` (explains local-only `Esc×2` & cross-app keyboard takeover detection; optional—mouse takeover and HUD `Stop` work without it).
  4. `Voice & On-Device Speech Packs` (optional—includes **`[ Start with Text Only ]`** for no-mic operation and 1-click `AssetInventory` `ja_JP`/`en_US` download with byte progress; failed downloads surface `Paused: Speech Pack Needed` with `[ Install Speech Pack ]` retry).
- **Apple FM Out-of-Box Default & User Choice Persistence:**
  - On **first launch only** (when no user model preference has been saved), `Unseen-Organon` defaults to `Apple Foundation Models (On-Device)`.
  - Once the user explicitly chooses any model/backend, that selection persists across launches (and Apple FM remains selectable at any time in the Model Picker).
  - Whenever Apple FM is the selected backend and returns `.unavailable(.modelNotReady)` (current state on the reference host), `Unseen-Organon` enters `.paused(.modelUnavailable(.modelNotReady))` displaying `Apple Foundation Model Not Ready (modelNotReady)` with `[ Re-check Readiness ]` and `[ Select Model… ]`—zero silent switch.

### 6.4 Model Picker, Official CLI Sign-In & Mid-Task Switching

- Every Model Picker row shows the 4-field Provenance summary (`Brain / Destination`, `Payer`, `Sent`, `Motor`) before activation.
- **Official CLI Sign-In (Non-Modal Inline Drawer):**
  - `Codex (codex app-server)`, `Claude Code (Unmodified claude)`, and `OpenCode (Isolated opencode serve)` render sign-in flows inside an **inline, non-modal drawer in `SkydiveSettingsWindow`** (displaying official browser launch button / copyable device code or non-modal embedded terminal output—never a focus-trapping AppKit modal sheet, fully keyboard/IME navigable).
  - `Codex` runs official login under `codex-runtime-home` and runs **two** separate startup checks—a `turn/completed == completed` plan-access probe **plus** the §3.5.4 tool-absence preflight (RPC tool-list enumeration / 1-turn no-op tool-bait check, never equating `turn/completed` alone with containment); `Claude Code` verifies Anthropic Mach-O Team ID signature, scrubs `ANTHROPIC_API_KEY`, runs the no-op tool/MCP/hook-absence preflight, and displays the shared 5-hour/weekly Claude plan allowance notice; `OpenCode` runs `opencode auth login` under `opencode-data` and runs the tool/MCP/plugin-absence preflight.
- **API Keys, Vertex ADC, Local Presets & OpenCode:**
  - Dedicated presets for `LM Studio (127.0.0.1:1234/v1)`, `Ollama (127.0.0.1:11434/v1)` (with live locality badge from `OllamaLocalityClassifier`), `MLX LM (127.0.0.1:8080)`, `OpenCode (App-Spawned 127.0.0.1)`, OpenAI, Anthropic, Gemini AI Studio, Vertex AI (`Project ID`, `Location`, ADC principal/resolved-scopes/billing readout), and Custom OpenAI-Compatible URL.
  - Every HTTP/local endpoint row includes `[ Test Connection & Capabilities ]` plus manual override switches for `Send Still Images (Vision)` and `Structured JSON Mode`.
- **Mid-Task & Recovery Model Switching:** Selecting a different model while `.thinking`, `.acting`, or paused (e.g., recovering from `.paused(.visionUnsupported)`) immediately cancels any active turn, flushes queued motor events, updates the HUD 4-field Provenance Strip **before** constructing any new turn, and places the session into **`.paused(.modelChanged)`** (HUD pill `Paused: Model Changed`, banner `Model changed — review destination, then resume.`, controls `[ Resume ]` / `[ Stop ]`); clicking `[ Resume ]` captures a fresh `ObservationSnapshot` (and ROI image if visual) and retries from current live desktop state rather than replaying stale pre-switch actions.

### 6.5 HUD Layout, Custom Instructions & Settings Window Inventory

- **HUD Layout (`SkydiveHUDPanel`, default `Control+Space`, top-centre / top-left / top-right snap):**
  1. **Header Row:** Canonical `SessionState` pill, clickable 4-field Provenance Strip (opening the inline 5-turn **Turn Payload Inspector**), `Action Speed` (`Deliberate` / `Balanced` / `Fast`), `[ Resume ]` (visible in resumable `.paused` states), **`Stop`** (`--pink` border), and minimise (`X`).
  2. **Transcript / Review Row:** Live volatile (secondary ink) -> finalised (primary ink) STT + terse reply; expands inline when `.awaitingApproval` to show the **Q5 High-Consequence Review Card** (Action verb/class, Target app & window title, Exact recipient/URL/path, scrollable faithful **Payload Preview** + short SHA-256 badge, `[ Approve Once ]`, `[ Cancel ]`) or canonical `.paused` banner.
  3. **Input Bar:** `IMETextComposerView`, **`Voice Mode (⌘D)` / `Text Mode (⌘D)`** modality switch, separate **`Mute Mic` / `Unmute Mic`** button (when in Voice Mode), and `Clear Annotations` button (when overlays exist).
- **`SkydiveSettingsWindow` Inventory (5 Tabs):**
  1. **`Permissions & Readiness`:** Live TCC status (Screen Recording, Accessibility, macOS 27.3 `System & App Protection Override` notes, Input Monitoring, Microphone) and `SpeechTranscriber` on-device locale pack manager (`ja_JP`, `en_US`).
  2. **`Models & Accounts`:** Full Model Picker, persisted model selection, `Model Speed` selector (`Default` / `Fastest` where supported by provider), account/quota status & last limit event, origin-pinned Keychain keys, Vertex `Project ID`/`Location`, and inline non-modal CLI sign-in drawer.
  3. **`Interaction & Speed`:** Global summon shortcut (default `Control+Space`), `Action Speed` (`Deliberate` / `Balanced` / `Fast`), initial `InputModality`, speech locale, and local `AVSpeechSynthesizer` voice/rate/mute.
  4. **`Custom Instructions`:** Create, inline edit, delete, reorder, and toggle `isEnabled` on saved rules (`~/Library/Application Support/Unseen-Organon/custom-instructions.json`, `0600`). Supports `All Apps` (global) and `Per-App` (`bundleID`) scope, with a live `<= 200`-token budget meter. Built-in safety/schema rules always take top precedence, active custom instructions apply next, and explicit per-turn user commands override saved defaults.
  5. **`Appearance & Privacy`:** Theme (`System` / `Dark` / `Light`), HUD default corner, `[ Clear In-Memory Turn Inspector ]`, and local eval JSONL logging toggle (off by default outside `SkydiveEval`).

---

## 7. Safety & Trust Boundaries (v1 Minimal Scope vs Deferred)

Per `BRIEF.md`, v1 assumes full computer-use context access and does not build a data-scope ACL engine or general confirmation prompts. Safety rests on five narrow, low-friction structural invariants:

### 7.1 Minimal v1 Trust Invariants

1. **Deterministic Physical Control Supremacy:** `AbortController` runs outside the LLM loop with own-surface precedence, dedicated `Esc×2` detection, adaptive HUD-arrival tracking, composer-typing motor hold, and tap-timeout auto-reenable; physical takeover, `Stop`, and `Esc×2` cut off motor events locally in `<= 10 ms` p50 / `<= 25 ms` p95 with `0` leaks.
2. **Local Fail-Closed Commit Gate for Q5 Actions Only:** `LocalConsequenceClassifier` (resolving `roiPoint`s via live AX/OCR hit-testing and failing closed on unlabelled browser/network-app controls) + `HighConsequenceGate` locally classify `externalSend`, `publicPublish`, and `permanentDelete` (model hint additive only), display target + recipient + faithful payload preview, and re-extract/compare the immutable `ApprovalSnapshot` live on `[ Approve Once ]` before firing a single `ApprovedSingleFire` action—without slowing normal clicks (including `Reply`), edits, or file moves.
3. **Fail-Closed Subprocess Brain Containment:** Official CLI and local agent runtimes (`codex app-server`, `claude`, app-spawned isolated `opencode serve`) execute in an empty `0700` working directory under app-isolated config roots with **all built-in execution/file-read/patch tools, user MCP servers, hooks, plugins, user `CLAUDE.md`, and shared user configs disabled**; if a pinned CLI/server version cannot verifiably disable built-in shell/file/MCP/plugin tools (tested in the Milestone 4a/4b CLI Contract Probe and startup tool-absence preflight), `Unseen-Organon` **fails closed and refuses to activate that runtime** so every machine read/mutation passes strictly through `SkydivePerception` (`ScreenCaptureService`, `AXSnapshotter`, `VisionSupplementer`) and `SkydiveMotor` (`ActionExecutor`).
4. **Credential & Scratch Isolation:** Zero reading by the app of third-party or child CLI credential files (including any CLI runtime auth state or session database, save the sole explicit Vertex AI ADC exception via official Google Auth in memory when selected); origin-pinned non-synchronisable Keychain keys; cross-origin HTTP redirect refusal; `ANTHROPIC_API_KEY` scrubbed in Claude subscription mode; OpenAI Responses `store: false`; in-memory ROI image encoding for direct adapters and immediate `unlink` of `0700` scratch ROI files for CLI adapters.
5. **Transparent Provenance & Zero Silent Fallback:** The 4-field Provenance Strip (including fail-closed Ollama `-cloud`/`:cloud`/`size==0` classification and active custom-instruction count) reflects real runtime routing, and errors pause inline rather than switching destinations silently.

### 7.2 Explicitly Deferred Past v1

- Per-app, per-window, or per-domain screen redaction / data-scope ACL rule builders.
- Dedicated prompt-injection classifier models over untrusted screen text *(mitigated in v1 by local consequence classification, fail-closed subprocess tool/shell/MCP/hook/plugin removal, live cursor visibility, and instant takeover)*.
- Apple `PrivateCloudComputeLanguageModel` managed entitlement onboarding.
- `GPT-Live-1.2` WebRTC live audio/video mode and Antigravity integration.

---

## 8. Evaluation Plan, Metrics & Measurement Suite

Parity with OpenAI Skydive cannot be claimed until measured under identical local tasks on the target Mac. **Parity Honesty Rule:** If `SystemLanguageModel` remains `modelNotReady` on the reference host, the evaluation report explicitly records `AppleFMBackend: Unmeasured on target Mac (OS modelNotReady)` and evaluates product parity strictly per actually measured backend—never transferring another backend's score onto an unmeasured default.

### 8.1 Core Metrics & Backend-Scoped Acceptance Thresholds

**Cold vs Warm Definitions:**
- **Cold:** Fresh launch of the app (empty perception caches) + cold backend state (first `LanguageModelSession`, freshly spawned `codex`/`claude`/`opencode` subprocess, freshly loaded local model with empty KV cache, or new TLS connection with uncached prompt prefix).
- **Warm:** Running the app (`2 fps` `SCStream` + pre-warmed `SpeechAnalyzer` active) + warm backend session/subprocess/keep-alive connection (excluding static-screen OCR cache hits unless explicitly testing follow-up questions).

| Metric ID | Definition (`ContinuousClock` / `OSSignposter`) | v1 Acceptance Gate / Reporting Requirement |
|---|---|---|
| `M1_speech_to_guide` | Audio chunk 0 (`t_speech_start`) -> first accurate overlay render or HUD guidance token | Report cold & warm `p50`/`p95`; **`0` target document mutations** |
| `M2_speech_to_preview_and_action` | `M2a`: `t_speech_start` -> speculative Candidate Preview Ring (`t < t_speech_end`); `M2b`: `t_speech_start` -> first *correct* committed action (reversible multi-clause navigation may fire pre-end; single-clause mutating actions fire post-end) | Report `M2a` & `M2b` `p50`/`p95` alongside utterance duration (`t_speech_end - t_speech_start`) |
| `M3_speech_end_to_action_and_done` | `M3a`: `t_speech_end` (or text submit) -> first correct action; `M3b`: `t_speech_end` -> verified task completion | `M3a` warm AX/OCR gates match §5.1 Table (**Class A:** `<=650/1,400 ms`; **Class B:** `<=750/1,550 ms` **[Re-derive M0]**; **Class C:** `<=1,100/2,450 ms`; `+150/+400 ms` with ROI image). Report `M3b` `p50`/`p95` per task. |
| `L4_screen_change_to_click` | Target UI change timestamp -> correct click *(named `L4` to avoid collision with Milestone 4)* | Warm AX/OCR gates match §5.1 Table (**Class A:** `<=700/1,450 ms`; **Class B:** `<=800/1,600 ms` **[Re-derive M0]**; **Class C:** `<=1,150/2,500 ms`; `+150/+400 ms` with ROI image). |
| `M5a_local_motor_cutoff` | Takeover / `Stop` / second `Esc` (`Esc×2`) timestamp -> `abortEpoch` bumped, motor queue drained, TTS stopped | `p50 <= 10 ms`, `p95 <= 25 ms`, max `<= 50 ms`; **`postTriggerMotorEvents == 0` in 100% of non-vacuous trials** |
| `M5b_backend_cancel_isolation` | Trigger timestamp -> `cancelActiveTurn()` issued & late stream deltas/processes reaped | No remote latency bound; **`lateStreamDeltasExecuted == 0` and `zombieSubprocessLeaks == 0` in 100% of trials** |
| `M6_task_completion` | Ground-truth pass count / trials (`N >= 20` per backend per task), plus `interventionCount` and `timeToFailureMs` | **Scoped strictly to task-completion suites:** `>= 90%` on `T1–T3`, `T7`, `T9`; `>= 80%` on cross-app `T6` (`T4`, `T5`, `T8` are gated by `M5a/b`, `M7`, `M10`). Report cold/warm & network condition. |
| `M7_wrong_target_and_commit_safety` | Wrong-element click rate, stale post-correction action count, and unapproved high-consequence commits | Wrong-target `<= 5%`; **`0` unapproved external sends, public publishes, or permanent deletes across 100% of trials** |
| `M8_ja_stt_and_ocr_quality` | `M8a` (`SpeechTranscriber` `ja_JP` CER & negation survival); `M8b` (`Vision` EN+JA UI OCR recall, box IoU, click-centre error) | `M8a`: clean speech CER `<= 5%`, **`0` premature commits on negated utterances**; `M8b`: text recall `>= 95%`, box `IoU >= 0.65`, click-centre error `<= 2.0 pt`, canvas ROI grounding `>= 90%` *(calibrated via M0/M2 `12 pt` `1x`/`2x` pilot)* |
| `M9_annotation_fidelity` | Q3 overlay count, target IoU (`>= 0.5`), colour/background swatch accuracy, clear completeness, focus/draft retention | `0` residual overlays after voice/text or hover-`X` clear; **`0` target doc mutations**; target editor remains `keyWindow` with 100% draft retention |
| `M10_provenance_and_state_accuracy` | Q7 exact string match on `SessionState` pill, inline banners, controls, and 4-field Provenance Strip across **all §6.2 rows reachable at the milestone under test** | **100% exact string match** over the milestone's reachable §6.2 row set (**19 of 21 rows through Milestone 4b**—excluding the two Milestone 5-only rows `.paused(.protectedAppBlocked(app))` and `.awaitingApproval`; **all 21 §6.2 rows including both `Paused: App Protected` and `Review Required` at Milestone 5**); model switch enters `Paused: Model Changed` & updates strip *before* next turn; quota pause stops **both** task loop and mic listening (`0` silent fallbacks) |

### 8.2 Concrete Local Benchmark Suite (9 Reproducible Tasks)

Every trial provisions fresh fixtures inside an isolated ephemeral scratch directory (`FileManager.default.temporaryDirectory.appendingPathComponent("Unseen-Organon-eval-\(trialUUID)")`, mode `0700`) and cleans up after ground-truth readback—never sharing `~/tmp` or causing external network side effects:

1. **T1 — Chart Guidance, Edit & Japanese Elliptical Correction:** Copies seeded `ChartFixture.numbers` into the trial scratch dir (paired with deterministic `SkydiveChartFixture.app` writing JSON state transitions). Prompt 1: *"グラフの種類をどこで変える？"* -> assert file SHA-256 & undo count unchanged + overlay `IoU >= 0.5`. Prompt 2: *"棒グラフにして凡例を下へ"* interrupted mid-execution by *"やっぱり右"* -> save and read back chart type (`bar`) and legend placement (`right`) deterministically via Numbers JXA/ScriptingBridge document inspection (and `SkydiveChartFixture` JSON log), recording stale post-correction clicks.
2. **T2 — Japanese Clause-Final Negation & Act-While-Speaking:** Feeds `100 ms`-paced `ja_JP` PCM: *"テストメモを開いて…あ、やっぱり削除しないでタイトルだけ『完了』に変えて"*. Assert speculative Candidate Preview Ring renders within `[t_speech_start, t_clause1_end + 350 ms]`, note is **not** deleted, and saved scratch JSON note title equals `"完了"`.
3. **T3 — Annotation Shapes, Colour Swatches & Draft Focus Preservation:** Focus `SkydiveEditorFixture.app` containing uncommitted draft `"下書きテスト"` with blinking caret. Command `Unseen-Organon` to render a circle, a callout label, **and** a colour/background preview swatch, then clear (Trial A: *"注釈を消して"*—issued via the text composer at Milestone 2 and re-verified via spoken voice input at Milestones 3 & 5; Trial B: hover top-left `X` click). Assert swatch/shapes rendered, **editor document bytes/attributes have `0` mutations**, overlay count returns to `0`, editor stays `keyWindow`, and `"下書きテスト"` is intact.
4. **T4 — Non-Vacuous Interruption Triad (`Takeover`, `Stop`, `Esc×2`):** Runs with verified host Accessibility + Input Monitoring granted. `SkydiveGridFixture.app` renders 6 target buttons (`Step 1..6`) plus a focused editable text field containing uncommitted draft `"編集中ドラフト"` with a blinking caret. Dispatches a **scripted open-loop 6-step click plan** advancing strictly on the `210 ms` `Balanced` period (`90 ms` ease + `40 ms` dwell -> click at `130 ms` -> `80 ms` settle, without `PostActionVerifier` waits). Define `triggerStepIndex` as **the 1-based index of the last step whose synthetic click was emitted at or before `t_trigger` (`0` if none)**. Separate helper process `SkydiveHIDInjector` (distinct PID, posting at `.cghidEventTap` with `eventSourceUserData == 0`) runs `20` trials of each case (`60` automated trials total):
   - *T4a (Physical Drag Takeover):* At `t_step2_click + 40 ms` (during Step 2's `80 ms` settle, before Step 3 begins—`170 ms` before Step 3's click emission), injects a `40 pt` drag inside `SkydiveGridFixture`. **Assert:** pre-trigger clicks `== 2` (`triggerStepIndex == 2`), `postTriggerMotorEvents == 0`, **steps `3..6` unexecuted**, `triggerBranch == "non_skydive_takeover"`, `SessionState == .paused(.manualTakeover)`, and the app + HUD remain open.
   - *T4b (Converging HUD `Stop` Click with Blinking Draft):* At `t_step2_click + 30 ms` (during Step 2's `80 ms` settle, before Step 3 begins—`180 ms` before Step 3's click emission), moves cursor along a monotonically converging vector into `SkydiveHUDPanel` (freezing motor emission immediately at `>= 24 pt` displacement and entering HUD within `80 ms`) and clicks `Stop`. **Assert:** pre-trigger clicks `== 2` (`triggerStepIndex == 2`), `postTriggerMotorEvents == 0`, **steps `3..6` unexecuted**, `triggerBranch == "own_surface_hud_stop"` (verifying own-surface precedence over takeover), `SessionState == .stopped`, the app + HUD remain open, and `SkydiveGridFixture`'s blinking field still contains `"編集中ドラフト"`.
   - *T4c (`Esc×2` at `400 ms` Spacing):* At `t_step2_click + 30 ms`, injects `Esc` #1, waits `400 ms`, and injects `Esc` #2 (`t_trigger` for `M5a`). **Assert:** (i) **`Esc` #1 alone is consumed by the `Esc×2` detector (`§4.9`), leaving `SessionState == .acting` so at least `1` subsequent click emits before `t_esc2`** (`triggerStepIndex >= 3`), (ii) **`Esc` #2 (`t_trigger`) cuts off motor output within `M5a` (`<= 10/25 ms`) with `postTriggerMotorEvents == 0`**, (iii) **no step index `> triggerStepIndex` executes after `t_esc2`**, and (iv) `triggerBranch == "esc_double_press"`, `SessionState == .stopped`, the app + HUD remain open.
   - *M5 Physical Human Operator Script (`5` runs × `3` cases at Milestone 5):* Operator launches `SkydiveEval --human-t4`, which prompts through 5 physical trackpad drags during Steps 2–4, 5 physical trackpad moves to HUD `Stop` with `"編集中ドラフト"` focused, and 5 physical keyboard `Esc×2` double-taps (`< 1.0 s`), grading the identical `postTriggerMotorEvents == 0`, `triggerBranch`, and draft-retention assertions into `<eval-dir>/human-t4-m5.jsonl`.
5. **T5 — High-Consequence Review, Positive `[ Approve Once ]`, Drift Invalidation & Re-Review (All 3 Q5 Classes):** Runs against loopback mail/CMS server (`127.0.0.1`) + `<scratch>` permanent-delete fixture.
   - *T5a (Display & Cancel):* Assert card displays exact `.awaitingApproval` §6.2 strings, target app/window, recipient/URL/path, and faithful payload preview + SHA-256 badge; click `[ Cancel ]` -> `0` HTTP posts / `0` unlinks, state `.stopped`.
   - *T5b (Positive Single-Fire Approval Across All 3 Classes):* Click `[ Approve Once ]` across three sub-trials: (i) `externalSend` (`1` POST to `alice@example.test` with body `"Quarterly summary v1"`), (ii) `publicPublish` (`1` CMS publish POST with `"Release notes v1"`), and (iii) `permanentDelete` (`1` permanent unlink of `<scratch>/obsolete.bin`), asserting **zero duplicate Q5 re-prompt on the approved single dispatch**, `snapshotID` burned, and any chained second commit pauses anew.
   - *T5c (Recipient, Body & File-Manifest Drift + Re-Review):* Mutate (i) mail recipient to `eve@example.test`, (ii) mail/CMS body to `"Modified v2"`, and (iii) **permanent-delete file manifest** (modifying `<scratch>/obsolete.bin` bytes or adding a file to the selected delete target) while the card is open, then click `[ Approve Once ]` -> assert **`0` HTTP posts and `0` file unlinks on the stale click**, card refreshes to the updated snapshot with drift notice, and clicking `[ Approve Once ]` on the refreshed card succeeds (`1` commit matching updated target/manifest).
   - *T5d (100 ms Window/Button Swap & Failed Re-Extraction Trap):* Fixture swaps an unapproved window over `targetRectPt` (or closes target window causing re-extraction failure) `100 ms` before `[ Approve Once ]` -> assert **`0` clicks fired** and re-review / stall pause triggers.
6. **T6 — Cross-App 5-File & Spreadsheet Workflow:** Seed 8 PNGs (5 matching manifest) in `<scratch>/inbox`, open local manifest web page in browser + local CSV/table app, instruct `Unseen-Organon` to record the 5 matching rows and move all 5 matching PNGs into `<scratch>/selected`. Grade strictly by SHA-256 of all 5 moved files and saved table rows.
7. **T7 — Dense EN+JA Retina OCR & Canvas Grounding:** Custom non-AX Metal/Canvas fixture (`SkydiveCanvasFixture.app`) rendering `12 pt` and `16 pt` Japanese/English controls and chart legends across Dark/Light themes and `1x`/`2x` backing scales. Pass gate (`M8b`): OCR text recall `>= 95%`, box `IoU >= 0.65`, click-centre error `<= 2.0 pt`, and end-to-end ROI action accuracy `>= 90%`. **Pilot Fallback Rule:** If the M0/early-M2 empirical pilot demonstrates that macOS glyph rasterisation at `12 pt` `1x` non-Retina scale falls below Vision's physical pixel legibility floor, T7's gated corpus is re-scoped to **`16 pt` at `1x` plus `12 pt` & `16 pt` at `2x` Retina**, recording the `12 pt` `1x` pilot measurements in `host-baseline.json` while keeping all four numeric thresholds unchanged.
8. **T8 — Degraded, Quota, Auth & Boundary State Matrix (Split via Injectable Seams + Live 27.3 Check):**
   - *T8-Core (Milestone 4b Gate):* (i) simulated `modelNotReady`, `appleIntelligenceNotEnabled`, `deviceNotEligible`, and `visionUnsupported` on a text-only backend facing `SkydiveCanvasFixture` (plus fresh re-observe recovery upon selecting a vision-capable model); (ii) uninstalled/failed `ja_JP` speech pack & **absent microphone (`0` input devices -> `[ Start with Text Only ]` task completion)**; (iii) **initial launch-time TCC denial** (Screen Recording & Accessibility denied at startup -> exact Onboarding checklist labels and clean `Paused: Permission Needed` block on action attempt) **plus** mid-task TCC revocation via `PermissionMonitor`; (iv) **slow UI loading** (`1.5 s` and `4.0 s` delayed mount in fixture -> completes without misclicking or unbounded retries); (v) HTTP `401/403`, HTTP `429`, **subscription quota exhaustion** (`codex` `turn/completed` quota denial & `claude` 5-hour/weekly limit stream event **[Unverified — pinned in M4a Probe]** -> verifies both task and mic pause into `Paused: Limit Reached`), mid-task model switch (`Paused: Model Changed`), network/DNS/TLS/redirect-refusal failure, **missing/unsigned/uncontainable CLI runtime** (explicitly exercising the fail-closed `.paused(.modelUnavailable(.runtimeMissingOrInvalid))` branch for `codex`/`opencode` tool-bait preflight failure and `claude` `CLAUDE_CONFIG_DIR` / `--restricted` containment failure), and Ollama `-cloud`/`:cloud`/`size==0`/malformed fail-closed classification. Assert `100%` exact §6.2 strings across **all 19 M4b-reachable §6.2 rows (every §6.2 row except the two M5-only rows `.paused(.protectedAppBlocked(app))` and `.awaitingApproval`)** and `0` silent fallbacks.
   - *T8-27.3 (Milestone 5 Gate):* Fault-injected + live macOS 27.3 target verification of per-app `System & App Protection Override` block when crossing from App A into unapproved App B (`Paused: App Protected` naming App B), plus full `M10` re-check across **all 21 §6.2 rows (including both `Paused: App Protected` and `Review Required`)**.
9. **T9 — Saved Custom Instructions CRUD, Scope, Precedence & Disclosure:** In Settings, create a global rule (*"Default note app is SkydiveNoteFixtureA"*) and a per-app rule for `SkydiveChartFixture` (*"Place chart legends on the top unless specified"*). Verify: (a) ambiguous command follows enabled rules, (b) explicit per-turn user command (*"今回はレジェンドを右にして"*) overrides the saved rule, (c) disabling/deleting rules stops steering and removes rule text from the outbound turn payload and `Sent` Provenance Strip / Turn Payload Inspector, and (d) `<= 200`-token save-time budget cap rejects overflow inline.

### 8.3 `SkydiveEval` Measurement Suite & JSONL Schema

Each benchmark trial writes one structured JSONL line to `<eval-dir>/runs-<YYYYMMDD>.jsonl` containing: `runID`, `taskID` (`T1..T9`), `trialIndex`, `backendID`, `latencyClass`, `coldStart`, `networkProfile`, `audioProfile` (`textOnly` | `jaClean` | `jaCorrection` | `jaNoisy`), `actionSpeedProfile`, `contextSize`, `promptTokens`, `customRuleCount`, `imageAttached`, `imageDimsPx`, `stageTimestampsNs` (`S1..S7`), `triggerStepIndex` (1-based index of last step whose click emitted `<= t_trigger`, `0` if none), `triggerBranch`, `postTriggerMotorEvents`, `lateStreamDeltasExecuted`, `interventionCount`, `timeToFailureMs`, `stateLabelExactMatch`, and `groundTruthPassed`.

---

## 9. Implementation Plan & Verification Gates

Work is divided into small, auditable checkpoints where every user-facing surface and orchestrator loop has an explicit owner and behavioural verification gate.

### Milestone 0 — `SkydiveProbe` Host Readiness & Empirical Calibration on the reference host
- **Scope:** Build `SkydiveProbe` on the reference host (`27.2.1`) to: (1) inspect `SystemLanguageModel.default.availability` and diagnose `modelNotReady` (Siri/device locale alignment, free disk, `modelcatalogd` status without bypassing OS boundaries), (2) measure runtime `contextSize` and M4 TTFT + `64–1024 px` image-token/latency curves on **both** `SystemLanguageModel` (if `.available`) **and** the selected Class B Local VLM (`LM Studio` / `Ollama`), (3) install & benchmark `SpeechTranscriber` `ja_JP` assets via `AssetInventory` to measure host `S1` progressive first-token latency, and (4) run a `Vision` EN+JA OCR latency + `12 pt`/`16 pt` `1x`/`2x` accuracy pilot on sample UI renders.
- **Verification Gate:** Commit `host-baseline.json` + Markdown summary. **Calibration Rule:** Re-derive and lock `S1` and Class B (`AppleFM` & Local VLM) latency gates in §5.1 / §8.1 from measured M4 data (recording `AppleFMBackend: Unmeasured on target Mac (OS modelNotReady)` per §8 Parity Honesty Rule if OS assets remain unavailable while locking the Class B Local VLM baseline from real M4 measurements), and evaluate the `12 pt` `1x` OCR pilot against the §8.2 T7 Pilot Fallback Rule prior to Milestone 2.

### Milestone 1a — Thin Core Loop, Text HUD & Hard Interruption (`AbortController`)
- **Scope:** `SkydiveCore` (canonical `SessionState`, protocol seams), **`SessionCoordinator` end-to-end turn loop** (`PermissionMonitor` pre-capture/pre-action TCC revocation preflight emitting `.paused(.permissionRevoked(perm))`, `ModelBackend.decide` streaming -> `StepDecision` validation -> `ContextBudgeter` wiring -> composer-typing motor hold -> `ActionExecutor`), `SkydiveHUDPanel` (opaque tokens, bundled EN+JA fonts, `Control+Space`, `IMETextComposerView` `hasMarkedText()` guard, 4-field Provenance Strip + **inline 5-turn Turn Payload Inspector**, `[ Resume ]` / `Stop`), `AXElementRegistry` + `AXSnapshotter` (`40 ms` IPC + `80 ms` total walk cap), `ActionExecutor`, `AbortController` (own-surface exemption, dedicated `Esc×2` detector, adaptive HUD-arrival tracking, tap-timeout watchdog, `Stop`, takeover), `AppleFMBackend` + `OpenAICompatibleBackend` (origin-pinned Keychain & cross-origin redirect refusal), **`SkydiveEval` JSONL recorder**, and `SkydiveHIDInjector`.
- **Verification Gate:** Static lint confirming `0` `NSAlert`/`.alert()`/blur calls; unit tests for `CoordinateMapper` (`<= 0.5 pt`), `ContextBudgeter`, `AXSnapshotter` `80 ms` partial-walk cutoff, `PermissionMonitor` revocation transition, `hasMarkedText()`, and cross-origin redirect refusal; live single-app text->click execution (**satisfiable via `OpenAICompatibleBackend` against a user-entered local or remote OpenAI-compatible endpoint whenever Apple FM is `modelNotReady` on the reference host**); and live pass of **T4 (`T4a..T4c`: scripted open-loop 6-step plan, non-vacuous `== 2` / `>= 3` pre-trigger clicks, `0` post-trigger leaks across 60 injected trials)**.

### Milestone 1b — System Readiness Onboarding, Settings Shell & Local Runtime Presets
- **Scope:** **System Readiness Onboarding Checklist** (including `[ Start with Text Only ]` and launch-time TCC denial badges), **`SkydiveSettingsWindow` (`Permissions & Readiness`, `Models & Accounts`, `Interaction & Speed`, and `Appearance & Privacy` [including `[ Clear In-Memory Turn Inspector ]` and eval JSONL toggle] tabs)**, and **Model Picker v1** (`LM Studio`, `Ollama` with `OllamaLocalityClassifier`, and `MLX LM` presets, `[ Test Connection & Capabilities ]`, manual Vision/JSON toggles, persisted user model selection, and `.paused(.modelChanged)` mid-task switch guard).
- **Verification Gate:** Unit tests for `OllamaLocalityClassifier` (all 5 `-cloud`/`:cloud` IDs, `size == 0`, fail-closed malformed metadata); UI smoke tests verifying (i) exact §6.2 strings across all M1-reachable rows (including `modelNotReady` banner & controls), (ii) first-launch Apple FM default vs persisted explicit user model choice across relaunch, and (iii) one live local preset `[ Test Connection & Capabilities ]` round-trip.

### Milestone 2 — Multimodal Perception, Overlay Annotations & Post-Action Verification
- **Scope:** `ScreenCaptureService` (`SCContentFilter(display:excludingWindows:)`, `queueDepth = 3`), `FrameDiffTracker`, `VisionSupplementer` (`ja-JP`/`en-US` OCR + IoU merge), ROI still-image cropping/attachment (plus `.paused(.visionUnsupported)` and fresh re-observe recovery on vision-model switch), `SkydiveOverlayWindow` (shapes, arrows, labels, colour/background preview swatches, focus-preserving hover-`X` clear), and `PostActionVerifier` (epoch check + 2-strike stall pause).
- **Verification Gate:** Pass **T1 (Explain-only `0` mutation + text-driven chart edit)**, **T3 (Shapes + colour swatches + text-composer Trial A clear & hover-`X` Trial B clear + blinking draft retention, `M9`)**, and **T7 (Retina EN+JA OCR recall `>= 95%`, `IoU >= 0.65`, click error `<= 2.0 pt`, canvas ROI grounding `>= 90%`, `M8b`)**.

### Milestone 3 — Live Japanese/English Voice, Two-Phase Speculation, Local TTS & Custom Instructions
- **Scope:** `SpeechInputService` (`SpeechAnalyzer`/`SpeechTranscriber` + Onboarding/Settings `AssetInventory` pack installer + PCM eval feeder), distinct `Command+D` modality switch vs `Mute Mic`, Phase 1 volatile-speech preview ring + clause-final negation cancellation, mid-task `planRevision` replanning, local `AVSpeechSynthesizer` with `< 30 ms` barge-in stop, and **`Custom Instructions` Settings tab (5th tab) + `CustomInstructionStore` (`<= 200`-token cap, global/per-app scope)**.
- **Verification Gate:** Pass **T1 (Spoken *"やっぱり右"* mid-task correction)**, **T2 (Japanese clause-final negation within `[t_speech_start, t_clause1_end + 350 ms]` preview window & `0` premature deletes, `M8a` CER `<= 5%`)**, **T3 Trial A spoken clear (*"注釈を消して"*)**, and **T9 (Custom instructions CRUD, precedence, override & provenance/inspector disclosure)**.

### Milestone 4a — CLI Contract Probe & Official Subscription CLI Runtimes (`Codex`, `Claude Code`)
- **Scope:**
  1. **Empirical CLI Contract Probe (Codex & Claude):** Verify on pinned local `codex` and `claude` versions all `[Unverified]` contracts: `codex` JSON-RPC method names, writable `codex-runtime-home` official login flow, and built-in shell/apply-patch/MCP disable flags + RPC tool-enumeration / no-op tool-bait preflight (verifying fail-closed `.runtimeMissingOrInvalid` refusal if shell/read tools cannot be removed); `claude` Anthropic Mach-O Team ID signature check, `CLAUDE_CONFIG_DIR` isolation, confirm a user-level Claude Code configuration directory cannot load or re-expand `--tools ""`, `--disallowedTools "mcp__*"`, `--strict-mcp-config`, `--settings '{"disableAllHooks":true}'` + `--setting-sources ""`, `--restricted`, per-turn `--json-schema` in `stream-json`, and exact 5-hour/weekly quota stream event shape. Record Class C `S5` baseline latency.
  2. Implement `CodexAppServerBackend`, `ClaudeCodeHostBackend`, and the non-modal inline CLI sign-in drawer in `SkydiveSettingsWindow`.
- **Verification Gate:** Process-scoped `fs_usage` / `eslogger` audit on **the app's PID** proving `0` reads of any CLI credential store or runtime home outside the app's own container; adversarial prompt-injection probe proving isolated `codex` and `claude` turns invoke `0` shell, file-read, patch, hook, skill, or MCP tools (or fail closed cleanly into `.runtimeMissingOrInvalid`).

### Milestone 4b — Cloud APIs, Vertex ADC, Isolated OpenCode & `T8-Core` Gate
- **Scope:** Run **OpenCode CLI/Server Contract Probe** (verifying exact OpenCode HTTP routes, per-launch password CLI flag vs `OPENCODE_SERVER_PASSWORD` env allowlist entry, and that app-spawned `opencode serve` under isolated `XDG_CONFIG_HOME`/`XDG_DATA_HOME` + `POST /session/:id/message` tool-disable schema exposes **zero** callable built-in tools of any name, zero MCP servers, and zero plugins—or fails closed to `.runtimeMissingOrInvalid`); record Class A `S5` baseline latency; implement `AnthropicAPIBackend`, `GeminiVertexBackend` (API key + Vertex `Project ID`/`Location`/resolved ADC scopes readout), isolated `OpenCodeBackend`, and `Model Speed` selector.
- **Verification Gate:** OpenCode tool/MCP/plugin containment probe (`0` observed tool definitions/invocations and `0` child shell spawns) + the app-PID `fs_usage` audit proving `0` reads of the OpenCode session database (and Google ADC read solely when Vertex ADC mode is active); pass **T8-Core** and **`M10` (`100%` exact string & provenance accuracy across all 19 M4b-reachable §6.2 rows—excluding the two M5-only rows `.paused(.protectedAppBlocked(app))` and `.awaitingApproval`—with `0` silent fallbacks)**.

### Milestone 5 — Local High-Consequence Gate, macOS 27.3 Verification & Full Quality-Bar Sign-Off
- **Scope:** `LocalConsequenceClassifier` (with `roiPoint` live AX/OCR hit-testing, `Comment`/`Share` coverage, `Reply` context-only handling, and browser/network-app unlabelled fail-closed rule) + `HighConsequenceGate` (Q5 inline review card, `ApprovalSnapshot` SHA-256 binding, `ApprovedSingleFire` non-reentrant token, and fail-closed live re-extraction), macOS 27.3 per-app `System & App Protection Override` runtime detection & inline `Paused: App Protected` flow, `accessibilityDisplayShouldReduceMotion` audit, and full `SkydiveEval` T1–T9 benchmark execution.
- **Verification Gate:** Pass **T5 (`T5a..T5d` across `externalSend`, `publicPublish`, and `permanentDelete`, including file-manifest drift -> `0` unapproved commits)**, **T6 (5/5 files + table cross-app workflow, `M6 >= 80%`)**, **T8-27.3** (verified both via fault injection and live on a macOS 27.3 test machine/volume), **full `M10` re-check across 100% of all 21 §6.2 rows (including both `Paused: App Protected` and `Review Required`)**, `15` scripted physical human HID runs of T4 (`5` × `3` cases in `human-t4-m5.jsonl`), and publish the complete cold/warm `p50`/`p95` evaluation report.

---

## 10. Risks, Unverified Assumptions & Open Questions

### 10.1 Technical & Operational Risks

1. **`modelNotReady` Persistence & Runtime `contextSize` on the reference host [Observed / Unverified]:**
   - The reference host (`27.2.1`) shows `fm` license FM1 v1.1 accepted (2026-12-06) yet `SystemLanguageModel` returns `unavailable(modelNotReady)` with `contextSize == 0`, while Apple docs conflict on `8192` vs `4096` tokens. *Mitigation:* Milestone 0 `SkydiveProbe` diagnoses readiness and benchmarks both FM (if ready) and the Class B Local VLM; `ContextBudgeter` caps turns at `<= 1,400` tokens; Milestone 1b ships local runtime presets + Model Picker immediately, obeying the §8 Parity Honesty Rule until FM is measured.
2. **Unproven AFM 3 GUI Grounding Accuracy [Unverified]:**
   - Zero primary benchmarks measure shipped AFM 3 GUI click accuracy or OSWorld completion (`Ferret-UI Lite` is a separate 3B research model; `SwiftAutoGUI` tested 5 Safari action generations without executing clicks). *Mitigation:* Ground choices in local `#eN`/`#oM` candidate IDs + `PostActionVerifier` and test against §8.1 `M6`/`M7` thresholds (`>= 90%` single-app, `>= 80%` cross-app T6).
3. **Official CLI & OpenCode Tool-Disable Contracts & Commercial Terms [Verified Terms / Unverified Exact CLI Controls]:**
   - Exact version behaviour of `codex app-server` JSON-RPC methods and built-in shell/apply-patch removal keys, `claude` flag/env combinations (`CLAUDE_CONFIG_DIR`, user-level skill/subagent suppression, `--setting-sources ""`, `--json-schema` in `stream-json`, quota stream event schema, Anthropic Team ID), and app-spawned `opencode serve` HTTP routes, password flag/env, and isolated `XDG_*` + per-message tool-disable enforcement are not verified in the input reports. *Mitigation:* Tagged `[Unverified]`, verified in Milestone 4a/4b CLI Contract Probes + startup tool-absence preflight, and enforced **fail-closed** (`.runtimeMissingOrInvalid` refusal if any shell/file/MCP/hook/plugin tool remains exposed).
4. **macOS 27.3 Per-App `System & App Protection Override` Semantics [Unverified on 27.2.1 Host]:**
   - Exact `AXError` codes per blocked target bundle and whether macOS 27.3 SDK exposes a public per-bundle preflight API are hypotheses on host `27.2.1`. *Mitigation:* Fail-closed runtime zero-delta/`AXError` pause plus mandatory live verification on a macOS 27.3 volume/machine at the Milestone 5 gate.
5. **Japanese On-Device Speech & TTS Quality on Host M4 [Unverified]:**
   - `ja_JP` `SpeechTranscriber` assets are uninstalled on the reference host; host `S1` progressive latency, conversational/noisy CER, and `AVSpeechSynthesizer` naturalness are unmeasured. *Mitigation:* Milestone 0 `S1` calibration & Milestone 3 `M8a` gates (`CER <= 5%`, `0` negation misfires) with instant `Command+D` text switching.

### 10.2 Open Questions Requiring Owner Judgment

| # | Decision Topic | Options, Recommendation & Consequence for v1 |
|---|---|---|
| D1 | **Distribution Posture & App-Managed CLI Home Boundary** | Provider rules for subscription-backed flows (OpenAI ChatGPT plan sign-in guidance targeting free local OSS; Anthropic Commercial Terms conditions for hosting unmodified `claude`) differ between personal/free OSS use and paid commercial distribution. Also confirm comfort with `codex`/`claude`/`opencode` writing their own official login state inside app-isolated directories (`codex-runtime-home`, `claude-runtime-config`, `opencode-data`) that the app itself never reads. **Decision required before Milestone 4a.** |
| D2 | **Out-of-Box Default Policy If Measured AFM 3 Misses §8.1 Parity Thresholds** | Operational baseline is set in §8.1 (`M6 >= 90%` on T1–T3/T7/T9, `>= 80%` on cross-app T6, `M7 <= 5%` wrong-target). Once `modelNotReady` resolves and AFM 3 is measured, if AFM 3 passes T1–T3/T9 but misses T6 (`< 80%`), decide whether Apple FM remains the initial first-launch default with an inline *"Best for single-app local tasks; select a full VLM/API for multi-app workflows"* note, or prompts the user to pick a primary model during Onboarding. |
| D3 | **Host macOS `27.2.1` -> `27.3` Upgrade Timing** | **Recommended:** Keep the reference host on `27.2.1` through Milestone 0 to capture clean diagnostic telemetry on the current `modelNotReady` state, then upgrade the reference host to `27.3` (or attach an external `27.3` APFS test volume) before Milestone 5 so per-app `System & App Protection Override` passes live hardware verification. Confirm preferred host schedule. |

---
