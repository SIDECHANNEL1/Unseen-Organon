# Unseen-Organon

**Unseen-Organon** is a native **macOS 27.0+ (`arm64` / Apple silicon)** local-first computer-use assistant written in Swift 6 with SwiftUI and AppKit. It observes your screen, explains UI controls, draws non-destructive screen annotations, and operates macOS applications under voice or text direction.

Unlike cloud-streaming computer-use assistants that continuously upload desktop video and raw audio, Unseen-Organon keeps screen capture, Accessibility (AX) inspection, OCR, progressive speech recognition, text-to-speech, candidate grounding, motor execution, and interruption handling local on your Mac (with local consequence classification and high-consequence commit gating planned / in progress for Milestone 5). The HUD and overlay use opaque, no-blur surfaces with bundled `IBM Plex Sans JP` and `ShareTechMono` typography, a Japanese IME-safe composer (`hasMarkedText()`), and zero native modal dialogs.

---

## Key Capabilities

- **On-Device EN + JA Speech & Vision OCR:** Uses `SpeechAnalyzer` / `SpeechTranscriber` (`ja_JP` and `en_US`) and local `AVSpeechSynthesizer` speech output. A two-phase speculative preview ring lets capture start while you speak while deferring single-clause mutating actions until final transcript confirmation, so Japanese clause-final negation (e.g., *"削除しないで…"*) can cancel a pending mutation before dispatch rather than executing on volatile partial speech. Local Vision OCR supplements sparse AX trees, and at most one cropped ROI still image is attached when visual grounding is actually required.
- **Non-Destructive Overlay Annotations & Color Swatches:** Renders circles, arrows, boxes, callout labels, and color/background preview swatches across displays in a click-through `NSPanel` overlay with zero mutations to the target document. Clear annotations by voice, text, or hovering and clicking an annotation's top-left `X` badge without stealing focus or losing uncommitted draft text.
- **Local-First High-Consequence Commit Gate *(planned / in progress — Milestone 5)*:** Designed to locally classify `externalSend`, `publicPublish`, and `permanentDelete` actions and pause inline with exact target app/window, recipient/URL/path, and a faithful payload preview plus SHA-256 `ApprovalSnapshot`. Approving once will re-extract live state before dispatch; any recipient/body/manifest drift, window swap, or re-extraction failure aborts with zero actions fired and re-enters review.
- **Instant Physical Takeover, `Stop`, and `Esc×2`:** An out-of-band `AbortController` (`CGEventTap` with own-surface exemption, adaptive HUD-arrival freeze, and a dedicated `Esc×2` detector) halts queued motor output immediately (design target: `<= 10 ms` p50 / `<= 25 ms` p95, `0` post-trigger events). Clicking `Stop` or pressing `Esc×2` enters `Stopped` while keeping Unseen-Organon open and preserving draft text.
- **4-Field Provenance Strip & Turn Payload Inspector:** Every HUD header and Model Picker row displays `Brain / Destination`, `Payer`, `Sent`, and `Motor`. Clicking `Sent` opens an inline read-only Turn Payload Inspector holding the last 5 turns in memory.
- **Saved Custom Instructions:** Global (`All Apps`) and per-app (`bundleID`) rules stored locally with a `<= 200`-token save-time budget cap. Explicit per-turn user commands always override saved defaults.
- **Flexible Model Backends with Zero Silent Fallbacks:**
  - **On-device default:** Apple Foundation Models (`SystemLanguageModel`) on first launch when available. (`PrivateCloudComputeLanguageModel` is disabled in v1.)
  - **Local presets:** `LM Studio` (`http://127.0.0.1:1234/v1`), `Ollama` (`http://127.0.0.1:11434/v1`, with fail-closed `OllamaLocalityClassifier` flagging `-cloud`, `:cloud`, `size == 0`, remote hosts, or unverified metadata as external), and `MLX LM` (`http://127.0.0.1:8080`, defaults text-only).
  - **Direct API (BYOK):** OpenAI-compatible endpoints (Responses API with `store: false` and Chat Completions); Anthropic Messages API, Gemini AI Studio API key, and Vertex AI ADC / Express key *(planned / in progress — M4b)*.
  - **Isolated official CLI runtimes:** `Codex CLI` (`codex app-server`), `Claude Code CLI` (unmodified signed native `claude`), and `OpenCode` (app-spawned isolated `opencode serve`, *planned / in progress — M4b*).
  - **Zero silent fallbacks:** Unavailable models, auth/network errors, vision-unsupported steps, permission blocks, and rate or plan quota limits pause inline using the canonical `SessionState` labels in [docs/DESIGN.md](docs/DESIGN.md). Quota exhaustion pauses both task execution and microphone listening.

---

## Implementation Status & Roadmap

Unseen-Organon is under active v1 development. The table below separates what is already implemented in this repository from remaining v1 milestones and post-v1 design work:

| Stage | Status | Scope |
|---|---|---|
| **Milestones 0–3 & 4a** | **Implemented in repo** | `SkydiveProbe` host probe; core `SessionCoordinator` turn loop; `ScreenCaptureKit` + `AXSnapshotter` + Vision OCR + ROI cropping; `SkydiveOverlayWindow` annotations and color swatches; `AbortController` (`Takeover`, `Stop`, `Esc×2`); EN+JA `SpeechInputService` / `SpeechOutputService` with `ja_JP` negation protection; `CustomInstructionStore`; 4-field Provenance Strip & 5-turn Turn Payload Inspector; Onboarding & 5-tab Settings; `AppleFMBackend`; `OpenAICompatibleBackend` + `LM Studio`, `Ollama` (with locality classifier), and `MLX LM` presets; isolated `CodexAppServerBackend` and `ClaudeCodeHostBackend` + inline CLI sign-in drawer; origin-pinned `KeychainSecretStore`; cross-origin redirect refusal. |
| **Milestone 4b** | **In progress / pending** | Direct `AnthropicAPIBackend`, `GeminiVertexBackend` (AI Studio API key + Vertex AI ADC), isolated app-spawned `OpenCodeBackend`, `Model Speed` selector, and full 19-row degraded-state matrix verification. |
| **Milestone 5** | **In progress / pending** | `LocalConsequenceClassifier` + `HighConsequenceGate` live SHA-256 re-verification (`externalSend`, `publicPublish`, `permanentDelete`), macOS 27.3 live protected-app verification, and full v1 quality-bar sign-off. |
| **Realtime Perception Stages 1–3** | **Design proposal (not yet shipped in binaries)** | Documented in [docs/REALTIME_PERCEPTION_DESIGN.md](docs/REALTIME_PERCEPTION_DESIGN.md): **Stage 1** event-driven `ObservationFreshness` & single-use `viewGeneration` invalidation; **Stage 2** local-first `TypedDecisionBackend` Selector over closed candidate tables with explicit abstain/reobserve to the planner; **Stage 3** guarded local action batches (1–4 steps initially, hard cap 12) halting on modal/window/geometry/PID/pixel-anchor changes or high-consequence actions. *(Stages 4–5—experimental local MLX delta vision-token streaming and future opt-in cloud live video—remain deferred.)* |

---

## System Requirements

- **OS:** macOS 27.0 or later (macOS < 27 is unsupported)
- **Hardware:** Apple silicon (`arm64`) only (Intel Macs are unsupported)
- **Distribution model:** Non-sandboxed, Hardened Runtime native `.app` bundle (no Mac App Store sandboxed build, because cross-app `AXUIElement` and `CGEventPost` control are incompatible with the App Sandbox)
- **Building from source:** Xcode / Swift 6 toolchain with the macOS 27 SDK

---

## Install from `.dmg`

1. **Verify checksums** before mounting or extracting:

   ```bash
   shasum -a 256 -c SHA256SUMS.txt
   # or verify just the disk image:
   shasum -a 256 -c Unseen-Organon-0.1.0-arm64.dmg.sha256
   ```

2. Open `Unseen-Organon-0.1.0-arm64.dmg` and drag **Unseen-Organon.app** into **Applications**.

### Ad-Hoc Hardened Runtime Disclosure (Current Builds)

Current release builds are **ad-hoc signed (`--sign -`) with Hardened Runtime (`--options runtime`)** and are **not yet Developer ID–signed or notarized**:

- **First-launch Gatekeeper prompt:** macOS will block the initial launch of an unnotarized app. After verifying the SHA-256 checksum above, either Control-click **Unseen-Organon.app** in Applications → **Open** (or **System Settings → Privacy & Security → Open Anyway**), or clear the quarantine attribute directly:

  ```bash
  xattr -dr com.apple.quarantine /Applications/Unseen-Organon.app
  ```

- **Keychain `-34018` (`errSecMissingEntitlement`) behavior:** macOS Data Protection Keychain access requires a `keychain-access-groups` code-signing entitlement (independent of Gatekeeper notarization status). Because ad-hoc builds (`--sign -`) lack that entitlement, macOS returns `-34018` (`errSecMissingEntitlement`), and `KeychainSecretStore` automatically falls back to **session-only volatile memory**. API keys are never written to plaintext disk and clear on quit, so they must be re-entered after relaunching until builds are signed with a `keychain-access-groups` entitlement.

---

## Build from Source

Build a release `Unseen-Organon.app`, `.dmg`, `.zip`, and verified basename-only SHA-256 checksum files:

```bash
./Scripts/package-release-dmg.sh
```

By default, artifacts are written to `.build/release-dist/`:

- `Unseen-Organon-<version>-arm64.dmg`
- `Unseen-Organon-<version>-arm64.zip`
- `Unseen-Organon-<version>-arm64.dmg.sha256`
- `Unseen-Organon-<version>-arm64.zip.sha256`
- `SHA256SUMS.txt`

Common flags:

```bash
# Override version string or output directory
./Scripts/package-release-dmg.sh --version 0.1.0 --output-dir ./dist

# Repackage an existing directory containing Unseen-Organon.app without rebuilding
./Scripts/package-release-dmg.sh --skip-build --app-dir .build/adhoc-apps
```

To run the unit test suite or the host readiness probe:

```bash
swift test
swift run -c release SkydiveProbe
```

---

## Permissions

| Permission | Required | Purpose | Behavior When Denied / Absent |
|---|---|---|---|
| **Screen Recording** | Required for visual capture & OCR | Captures local screen state via `ScreenCaptureKit` for OCR, diff tracking, and on-demand ROI images (overlays excluded). | Surfaces `Paused: Permission Needed` with `[ Open Privacy Settings ]`; no capture occurs. |
| **Accessibility** | Required for cross-app control | Reads AX element trees and executes user-directed actions. On macOS 27.3+, per-app `System & App Protection Override` detection is planned / in progress *(Milestone 5)*. | Surfaces `Paused: Permission Needed` with Settings link (`Paused: App Protected` per-app block detection is planned / in progress for Milestone 5). |
| **Input Monitoring** | Optional | Enables local-only `Esc×2` detection and cross-app keyboard takeover monitoring. | Mouse takeover and HUD `Stop` continue to work without Input Monitoring. |
| **Microphone & Speech Recognition** | Optional | Runs strictly on-device `SpeechTranscriber` voice input (`ja_JP` / `en_US`). Raw audio never leaves the Mac. | Use `[ Start with Text Only ]` (or `Command+D`) with zero microphone required; missing locale packs pause with `[ Install Speech Pack ]`. |

---

## Privacy & Credential Isolation

- **Local perception, audio, and motor loop:** Screen capture, AX inspection, Vision OCR, speech recognition (STT), TTS, annotation rendering, and interruption detection execute locally on your Mac. Raw audio and continuous desktop video are never streamed.
- **Explicit external-model payload disclosure:** On-device and local backends send zero bytes externally. **When an external model is explicitly selected**, Unseen-Organon sends only the text prompt, active custom instructions, compact AX/OCR candidate rows, and—only when visually needed—a single cropped ROI still image. Destination and payload categories are always disclosed live in the **4-field Provenance Strip** and inspectable in the in-memory **5-turn Turn Payload Inspector**.
- **No third-party CLI credential harvesting:** Unseen-Organon never reads, copies, or adopts another tool's credential store, runtime home, session database, or third-party Keychain items. *Sole explicit exception (planned / in progress — M4b):* when you explicitly select Vertex AI (ADC), Google Application Default Credentials will be consumed in memory through the official Google Auth flow only.
- **Fail-closed subprocess containment:** Official CLI runtimes (`codex`, `claude`, and the planned / in progress M4b isolated `opencode serve`) execute in an empty `0700` working directory with app-isolated config roots and built-in shell, file-read/patch, MCP, hook, and plugin tools disabled. If containment cannot be verified, the runtime fails closed and refuses activation.
- **Origin-pinned credentials & redirect refusal:** API keys are stored under `app.Unseen-Organon.provider-keys` with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and `kSecAttrSynchronizable = false` (falling back to session memory under ad-hoc `-34018`). Keys are bound to canonical `(scheme, host, port)`, and authenticated HTTP clients refuse cross-origin `3xx` redirects.
- **Subscription billing & stateless API hygiene:** `ANTHROPIC_API_KEY` is scrubbed when running `claude` in subscription mode. OpenAI Responses requests set `store: false`.
- **Entitlement hygiene:** Packaged `Unseen-Organon.app` builds strictly forbid both `com.apple.security.app-sandbox` and `com.apple.developer.private-cloud-compute`.

---

## Known v1 Scope & Honest Limitations

- **Apple Foundation Models `modelNotReady`:** On reference hardware (Apple M4, 24 GiB unified memory, macOS 27.2.1) without downloaded OS model assets, `SystemLanguageModel.default` reports `unavailable(modelNotReady)` with `contextSize == 0`. Unseen-Organon pauses honestly with `Apple Foundation Model Not Ready (modelNotReady)` and performs zero silent fallback. On-device FM latency remains unmeasured until OS assets are ready.
- **macOS 27.3 protected-app test boundary:** Per-app `System & App Protection Override` handling is planned / in progress for macOS 27.3 (`26C62`); live protected-app verification awaits Milestone 5.
- **Deferred latency optimization:** Speech-end-to-action (`M3a`) latency optimization and post-v1 realtime perception stages (`TypedDecisionBackend`, guarded batches, and experimental delta-token streaming) are not yet optimized or shipped.
- **Explicit v1 non-goals:** No Antigravity subscription integration, no consumer Gemini CLI login, no `GPT-Live-1.2` WebRTC live audio/video streaming, no Apple Private Cloud Compute, and no separate data-scope ACL builder.

---

## Documentation & License

- [docs/DESIGN.md](docs/DESIGN.md) — Authoritative v1 product, architecture, safety, UX, and evaluation specification.
- [docs/REALTIME_PERCEPTION_DESIGN.md](docs/REALTIME_PERCEPTION_DESIGN.md) — Proposal for staged event-driven freshness, typed decision selectors, and guarded batches.

**License:** Unseen-Organon is released under the **GNU Affero General Public License, version 3 or later** (SPDX: `AGPL-3.0-or-later`). The full license text is in [`LICENSE`](LICENSE). Bundled fonts (IBM Plex Sans JP, ShareTechMono) remain under their original SIL Open Font License 1.1 notices in `Sources/SkydiveUI/Resources/Fonts/`.

---

## クイックスタート (日本語)

**Unseen-Organon** は macOS 27.0 以降・Apple silicon (`arm64`) 専用のローカルファーストなデスクトップ操作アシスタントです（Swift 6 / SwiftUI + AppKit）。画面取得・AX 解析・OCR・音声認識（`ja_JP` / `en_US` オンデバイス `SpeechTranscriber`）・読み上げ・注釈描画・物理介入による即時停止を Mac ローカルで処理します（危険操作判定・承認ゲートは Milestone 5 で開発中／予定）。外部モデルを明示的に選択した場合のみ、テキスト指示・有効なカスタム指示・要約された AX/OCR 候補行、および視覚確認が必要な場合のみ単一の ROI 切り出し静止画を送信し、送信先と送信種別は 4 項目の Provenance Strip（`Brain / Destination`・`Payer`・`Sent`・`Motor`）に常時表示され、`Sent` をクリックすると直近 5 ターンをメモリ上に保持する読み取り専用の Turn Payload Inspector をインラインで確認できます。

### 要件
- macOS 27.0 以降、Apple silicon (`arm64`) 専用（Intel・macOS 27 未満・Mac App Store サンドボックス版は非対応）

### `.dmg` からのインストールと検証
1. SHA-256 チェックサムを検証します：
   ```bash
   shasum -a 256 -c SHA256SUMS.txt
   ```
2. `Unseen-Organon-0.1.0-arm64.dmg` を開き、`Unseen-Organon.app` を `Applications` へドラッグします。
3. **アドホック署名 / Hardened Runtime に関する注意:** 現在のビルドは Developer ID 署名・公証前のアドホック署名（`--sign -` / `--options runtime`）です。
   - 初回起動時に Gatekeeper にブロックされた場合は、チェックサム検証後に右クリック → **開く**（または `システム設定 → プライバシーとセキュリティ → このまま開く`）か、`xattr -dr com.apple.quarantine /Applications/Unseen-Organon.app` を実行してください。
   - アドホック署名ビルドには `keychain-access-groups` エンタイトルメントが付与されないため（公証の有無とは独立）、Data Protection Keychain が `-34018`（`errSecMissingEntitlement`）を返し、API キーは平文ファイルに保存されず**セッション内の揮発性メモリのみ**に保持されます（終了時に消去され、再起動後は再入力が必要）。

### 必要な権限
- **必須:** 画面収録（OCR・画面認識）、アクセシビリティ（他アプリ操作。macOS 27.3 以降のアプリ別保護検知は Milestone 5 で開発中／予定）
- **任意:** 入力監視（`Esc×2`・キーボード操作奪取の検知。なくてもマウス介入・`Stop` ボタンは動作）、マイク・音声認識（オンデバイス音声入力。未設定でもテキストのみで起動可能）

### 基本操作と安全機能
- `Control+Space`: HUD 表示／非表示
- `Command+D`: 音声モード / テキストモード切替（マイクのミュートは別ボタン）
- `Stop` ボタン / `Esc×2` / 物理マウス・キーボード介入: 即時停止（HUD を閉じずに入力中の下書きを保持）
- 日本語の文末否定保護: 単一節の変更・削除操作は発話の最終確定まで実行を保留する設計により、「削除しないで…」などの文末否定で実行前にキャンセルできます。
- モデルの自動切替（サイレントフォールバック）は行わず、利用不可・認証エラー・クオータ上限時はそのまま一時停止します（クオータ上限時はマイクも同時停止）。

### ソースからのビルド
```bash
./Scripts/package-release-dmg.sh
```
生成物（`.dmg`・`.zip`・`.sha256`・`SHA256SUMS.txt`）は `.build/release-dist/` に出力されます。
