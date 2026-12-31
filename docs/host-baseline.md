# Host Baseline (Milestone 0)

- **Generated:** `2026-12-19T15:50:47Z` (schema `1.0.0`)
- **JSON Baseline:** [`docs/host-baseline.json`](host-baseline.json)
- **Host:** macOS 27.2.1 (`26B131`) | Apple silicon (`arm64`)

## Foundation Models (`SystemLanguageModel.default`)
- **Availability:** `unavailable(modelNotReady)` | **contextSize:** `0` (effective: `nil`) | **Variant:** ``
- **Locales & Capabilities:** `ja_JP=true`, `en_US=true`, `vision=true`, `guidedGeneration=true`, `toolCalling=true`
- **`/usr/bin/fm license --status`:** `Agreed to license FM1 version 1.1 on Dec 6, 2026 at 23:12.` (exit `0`)
- **`/usr/bin/fm models`:** `Apple Foundation Models / ✗ system  (modelNotReady) / ✗ pcc     (Private Cloud Compute is not available in this context. Please use the Terminal app.)` (exit `1`)
- **Model Probe:** `skipped` — `unavailable(modelNotReady)`

## Speech (`SpeechTranscriber` / `SpeechAnalyzer`)
- **Availability:** `isAvailable=true` | `ja_JP=installed` | `en_US=installed` | supported `45` locales | installed `[en_AU, en_CA, en_GB, en_IE, en_IN, en_NZ, en_SG, en_US, en_ZA, ja_JP]`
- **Asset Installation (`--install-speech-assets`):** `completed` — ja_JP: installed->installed [already_installed, 47.0 ms]; en_US: installed->installed [already_installed, 3.9 ms]
- **Progressive Benchmark (`ja_JP`):** `completed` (voice `Kyoko (Japanese (Japan))`) | first volatile `1104.3 ms` | final `7397.8 ms` (post-audio flush `122.8 ms`) | transcript: `ナンバーズを前に出して、グラフの種類を棒グラフに変えてから判例を右に配置してください。`

## Vision OCR Pilot (`VNRecognizeTextRequest`, `.accurate`, `ja-JP` + `en-US`)
| Case | Size | Scale | Background | Image (px) | Normalized Recall | Latency (ms) | Status |
|---|---:|---:|---|---|---:|---:|---|
| `12pt_1x_light` | 12 pt | 1x | light | 520x276 | 98.7% | 77.4 | ok |
| `12pt_1x_dark` | 12 pt | 1x | dark | 520x276 | 97.3% | 67.4 | ok |
| `12pt_2x_light` | 12 pt | 2x | light | 1040x552 | 100.0% | 91.5 | ok |
| `12pt_2x_dark` | 12 pt | 2x | dark | 1040x552 | 100.0% | 97.0 | ok |
| `16pt_1x_light` | 16 pt | 1x | light | 520x312 | 100.0% | 69.1 | ok |
| `16pt_1x_dark` | 16 pt | 1x | dark | 520x312 | 100.0% | 67.5 | ok |
| `16pt_2x_light` | 16 pt | 2x | light | 1040x624 | 100.0% | 92.3 | ok |
| `16pt_2x_dark` | 16 pt | 2x | dark | 1040x624 | 100.0% | 97.2 | ok |

- **Summary:** mean recall `99.5%` (min `97.3%`, `12pt@1x=98.0%`, `16pt@1x=100.0%`, `2x=100.0%`) | latency p50 `84.4 ms`, p95 `97.1 ms` (cold warmup `275.1 ms`) | `M8b>=95% all cases`: `true` | `T7 12pt@1x fallback recommended`: `false`

## Skipped / Unmeasured Items
- **`foundationModels.modelProbe`** (`skipped`): unavailable(modelNotReady)
- **`foundationModels.textTokenCounts[short, approx_500_tokens, approx_1400_tokens]`** (`unmeasured`): unavailable(modelNotReady)
- **`foundationModels.imageTokenCounts[64px, 128px, 256px, 372px, 512px, 1024px]`** (`unmeasured`): unavailable(modelNotReady)
- **`foundationModels.LanguageModelSession.generation`** (`skipped`): unavailable(modelNotReady)
