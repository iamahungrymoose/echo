# 🎙️ Project Echo

[![macOS](https://img.shields.io/badge/macOS-15.0%2B%20Sequoia-black?style=flat&logo=apple)](https://apple.com)
[![Apple Silicon](https://img.shields.io/badge/Architecture-Apple%20Silicon%20(M1--M5)-58A63A?style=flat&logo=apple)](https://apple.com)
[![Metal GPU](https://img.shields.io/badge/GPU-Metal%20Accelerated-yellow?style=flat)](https://developer.apple.com/metal/)
[![Privacy](https://img.shields.io/badge/Privacy-100%25%20On--Device%20Processing-blue?style=flat)](https://github.com/iamahungrymoose/echo)
[![Swift](https://img.shields.io/badge/Swift-6.0%20%7C%20SwiftUI-orange?style=flat&logo=swift)](https://swift.org)
[![License](https://img.shields.io/badge/License-MIT-lightgrey.svg)](LICENSE)

> **Fast, private voice-to-text dictation and live meeting transcription for macOS.**  
> Runs 100% locally in RAM on Apple Silicon Metal GPUs with embedded `whisper.cpp`.  
> Zero cloud latency, zero telemetry, and no subscriptions.

---

### [Features](#-key-features) · [Screenshots](#-screenshots) · [Languages & Models](#-supported-languages--models) · [Installation](#-installation) · [Building from Source](#-building-from-source) · [Privacy & Verification](#-privacy--architecture-transparency) · [Technical Details](#-technical-details) · [Under the Hood](#-under-the-hood-how-echo-actually-works) · [Support 🌮](#-support--buy-me-a-taco)

---

## 🌟 Key Features

* 🔒 **100% On-Device Processing:** All speech-to-text inference runs strictly on-device in RAM on your Apple Silicon Metal GPU (`MTL0`), with optional Core ML / Neural Engine encoder acceleration. No audio or transcripts ever leave your Mac, and no telemetry is collected.
* ⚡ **Fast Local Inference:** Transcribes significantly faster than real-time on Apple Silicon using vendored `whisper.cpp` with Metal shaders.
* 🎙️ **Two Modes - Dictation & Meeting Mode:**
  * **Dictation (`Cmd + Shift + D` by default):** Press once to record in memory, press again to transcribe and paste directly at your cursor in any app. Includes a configurable safety cutoff from **10 seconds to 10 minutes**.
  * **Meeting Mode (`Cmd + Shift + G` by default):** Continuous live streaming with a floating transcript HUD, pause-aware ring buffer slicing, and automatic live Markdown session saving.
* ⌨️ **Customizable Dual Hotkeys:** Both global shortcuts can be rebound and mapped independently to any of four actions: **Meeting Mode**, **Dictate, paste at cursor**, **Dictate, copy to clipboard**, or **Dictate, save note to inbox** (`.md`).
* 🔊 **Microphone & System Audio Capture:** Record from any CoreAudio microphone or capture your Mac's internal audio output driverlessly via macOS Core Audio process tap - ideal for meetings, calls, videos, and lectures.
* 🌐 **Multilingual & Live Translation:** Supports 99+ languages, specialized regional models (such as Kotoba Whisper for Japanese), and optional live translation to English.
* 👥 **Offline Speaker Diarization (Meeting Mode):** Optional on-device multi-speaker labeling for Meeting Mode transcripts using local Core ML embeddings (Nemotron 3 weights download automatically from Hugging Face during onboarding or on first use if not already bundled).
* 🖥️ **Native macOS UI:**
  * **Menu Bar Status Item:** Live monospaced timer (`🔴 01:24 / 03:00`) and popover with audio level telemetry and quick mode controls.
  * **Floating HUD:** Non-activating floating panel (`canBecomeKey = false`) that never steals focus from your active cursor, showing a real-time waveform and live streaming transcript.
  * **5-Tab Preferences & Onboarding:** Guided first-run setup plus `General`, `Voice & Audio`, `System & App`, `Help`, and `About` settings tabs.
* 🛡️ **Crash-Safe Recording Pipeline:** Captures 16 kHz mono Float32 PCM in RAM with an in-flight emergency recovery buffer (`~/Library/Caches/ProjectEcho/emergency_buffer.pcm`) and optional WAV Audio Vault archiving for Meeting Mode sessions.

---

## 📸 Screenshots

### Menu Bar & Live HUD

| Menu Bar Popover (Idle) | Floating Dictation HUD |
| :---: | :---: |
| <img src="docs/images/01-menubar-idle.png" alt="Project Echo Menu Bar Popover" width="320" /> | <img src="docs/images/02-dictation-hud-waveform.png" alt="Project Echo Floating Dictation HUD" width="380" /> |
| *Quick access to Dictation, Meeting Mode, Live Translation, and settings* | *Non-activating floating panel with real-time audio waveform* |

| Meeting Mode Floating Teleprompter | Meeting Mode Menu Bar |
| :---: | :---: |
| <img src="docs/images/03-meeting-mode-hud.png" alt="Project Echo Meeting Mode Floating HUD" width="440" /> | <img src="docs/images/04-menubar-meeting.png" alt="Project Echo Menu Bar in Meeting Mode" width="300" /> |
| *Live streaming transcript, speaker diarization badge, and Markdown export* | *Live session timer, audio telemetry, and transcript preview* |

### Preferences & First-Run Onboarding

| General & Dual Hotkeys | Voice, Models & Audio Input |
| :---: | :---: |
| <img src="docs/images/05-preferences-general.png" alt="Project Echo Preferences - General" width="420" /> | <img src="docs/images/06-preferences-voice-audio.png" alt="Project Echo Preferences - Voice and Audio" width="420" /> |
| *Configurable safety cutoff and independent primary/secondary hotkeys* | *Local Whisper models, Live Translation, CoreAudio/System Audio, and diarization* |

<p align="center">
  <img src="docs/images/07-onboarding-welcome.png" alt="Project Echo Onboarding Welcome" width="520" /><br />
  <em>Guided first-run onboarding for permissions, local model setup, and hotkeys</em>
</p>

---

## 🌐 Supported Languages & Models

Echo runs quantized `ggml` models directly on Apple Silicon Metal GPU shaders (with optional Core ML encoder support). The in-app Preferences dropdown includes pre-configured presets:

| Model Preset | Filename | Languages | Best For |
| :--- | :--- | :--- | :--- |
| **Whisper Large Turbo - English** *(Recommended)* | `ggml-large-v3-turbo.bin` | English (`en`) | **Primary recommendation.** 32-layer acoustic encoder + 4-layer fast decoder, clamped to English tokens for speed and accuracy. |
| **Whisper Large Turbo - Auto Detect** | `ggml-large-v3-turbo.bin` | 99+ Languages | Automatic language detection for multilingual workflows. |
| **Whisper Large Turbo - Japanese** | `ggml-large-v3-turbo.bin` | Japanese (`ja`) | General Japanese speech recognition. |
| **Kotoba Whisper v2.0 - Japanese** | `ggml-kotoba-whisper-v2.0.bin` | Japanese (`ja`) | Japanese-specialized model for conversational and technical speech. |
| **Whisper Large Turbo - Chinese** | `ggml-large-v3-turbo.bin` | Mandarin (`zh`) | Standard Mandarin Chinese transcription. |
| **Whisper Large Turbo - Cantonese** | `ggml-large-v3-turbo.bin` | Cantonese (`yue`) | Dedicated Cantonese dialect recognition. |
| **Whisper Large Turbo - Korean** | `ggml-large-v3-turbo.bin` | Korean (`ko`) | Modern Korean speech recognition. |
| **Whisper Large Turbo - Vietnamese** | `ggml-large-v3-turbo.bin` | Vietnamese (`vi`) | Vietnamese tonal speech recognition. |
| **Whisper Medium - English** | `ggml-medium.en.bin` | English (`en`) | Dedicated 24-layer English-only model. |
| **Whisper Small / Base - English** | `ggml-small.en.bin` | English (`en`) | Lightweight models for low-memory setups. |

*Weights are stored in `~/.config/whisper-models/` (or `~/Library/Application Support/ProjectEcho/models/`) and can be downloaded in-app with SHA-256 verification.*

---

## 🚀 Installation

### Prebuilt App Bundle (when published on Releases)

1. Download the latest `Echo.dmg` from the [Releases](https://github.com/iamahungrymoose/echo/releases) page (or build from source below).
2. Open the disk image and drag **Echo.app** into your `/Applications` folder.
3. Launch Echo from Applications:
   * On first launch, follow the onboarding steps to grant **Microphone** and **Accessibility** permissions (plus **Audio Capture** if you use System Audio).
   * Echo will offer a one-click download for your preferred model weights (`Whisper Large Turbo - English`).
4. Press `Cmd + Shift + D` anywhere on macOS to dictate, or `Cmd + Shift + G` to start Meeting Mode.

---

## 🛠️ Building from Source

### Prerequisites
* macOS 15.0 (Sequoia) or later
* Apple Silicon Mac (M1, M2, M3, M4, M5)
* Xcode 16+ or Swift 6.0+ Command Line Tools (`xcode-select --install`)

### 1. Clone the Repository
```bash
git clone https://github.com/iamahungrymoose/echo.git
cd echo
```

### 2. Download Model Weights
You can let Echo download models automatically in Preferences or Onboarding, or download manually via `curl`:
```bash
mkdir -p ~/.config/whisper-models
curl -L -o ~/.config/whisper-models/ggml-large-v3-turbo.bin \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin
```

### 3. Build & Run
Compile the release executable using Swift Package Manager:
```bash
cd Echo
swift build -c release
./.build/release/Echo
```

---

## 🔒 Privacy & Architecture Transparency

Because Echo handles microphone audio and accessibility keystroke simulation (`CGEvent`), privacy claims should be **verifiable, not taken on faith**:

### 1. Verify It Yourself
* **Verify Zero Network Activity During Dictation:** While dictating (and not downloading a model), inspect Echo's open sockets in Terminal:
  ```bash
  lsof -i -P | grep -i Echo
  ```
  *(Echo outputs no network sockets during speech recognition. The only network activity Echo performs is an explicit, user-initiated model download from Hugging Face.)*
* **Verify What's Logged:**
  ```bash
  tail -f ~/Library/Logs/ProjectEcho/activity.log
  ```
  *(Operational log only: state transitions, timing, and word counts. Never your spoken text.)*

  Echo also keeps a separate **transcript safety net** at `~/Library/Logs/ProjectEcho/transcripts.log` - every dictation, timestamped, so nothing is lost if a paste lands somewhere unexpected. This file does contain your spoken text by design. It is owner-only permissioned (`0600`), never rotated or truncated automatically, and excluded from the in-app diagnostics exporter, so it is yours to inspect or delete at any time:
  ```bash
  tail -f ~/Library/Logs/ProjectEcho/transcripts.log   # read it
  rm ~/Library/Logs/ProjectEcho/transcripts.log        # or clear it (recreated on next launch)
  ```

### 2. Permission Source Code Links
The code handling sensitive macOS permissions is open and inspectable:
* 🎤 **Microphone Audio:** Streamed into memory for Metal GPU inference; briefly mirrored to an owner-only, auto-deleted crash-recovery cache on disk during capture. 👉 [AudioCapture.swift](Echo/Sources/Echo/AudioCapture.swift)
* 🔊 **System Audio:** Driverless internal audio capture via Core Audio process tap. 👉 [AudioCaptureProcessTap.swift](Echo/Sources/Echo/AudioCaptureProcessTap.swift)
* ⌨️ **Accessibility (`CGEvent`):** Synthesizes `Cmd + V` paste. Echo does **not** install keyloggers. 👉 [TextInsertion.swift](Echo/Sources/Echo/TextInsertion.swift)

### 3. File Footprint & Data Retention
| Location | What is Stored | Persisted Across Sessions? |
| :--- | :--- | :---: |
| `~/Library/Application Support/ProjectEcho/config.json` | Hotkey bindings, mode actions, and model preferences | Yes (Plain JSON) |
| `~/.config/whisper-models/` | Open-source GGML / Core ML model weights | Yes |
| `~/Library/Logs/ProjectEcho/activity.log` (+ one `.log.1` backup) | Operational log: state/timing/word counts only, capped at 5 MB total | Yes |
| `~/Library/Logs/ProjectEcho/transcripts.log` | Dictated transcripts, timestamped (safety net) | Yes, unrotated by design |
| `~/Library/Caches/ProjectEcho/emergency_buffer.pcm` | Raw audio, written only while a recording is actively in flight | No - deleted as soon as transcription finishes |

*Every file above is created with owner-only (`0600`) permissions. Only `activity.log`/`activity.log.1` are included in the in-app diagnostics export; `transcripts.log` and the audio cache are excluded.*

### 4. Static Analysis & Build Verification
| Check | Scope & Tooling | Result (`v1.0.1`) |
| :--- | :--- | :--- |
| **Static Security Scan** | Semgrep (`p/swift`, `p/secrets`, `p/security-audit`, plus custom rules banning `Process`/`NSTask`/`system`/`popen` and hardcoded user paths) across `Echo/Sources/Echo` and `Scripts/` | **0 findings** (98 rules run on 57 files, 2026-12-06) |
| **Signing & Notarization** | Developer ID Application + Hardened Runtime + Apple Notary Service (`notarytool` + `stapler`) | **Accepted** (`spctl` Gatekeeper verified) |
| **Vulnerability Reporting** | Private reporting via GitHub Security Advisories | See [SECURITY.md](SECURITY.md) |

> **Why Semgrep?** Because Echo runs with Microphone, System Audio, and Accessibility permissions, every release is statically audited with [Semgrep](.semgrep.yml) in addition to runtime checks. Custom rules in `.semgrep.yml` explicitly prohibit spawning external shell commands or subprocesses (`Process`, `NSTask`, `system`, `popen`) inside the Swift app and block hardcoded personal paths, while community rulesets (`p/swift`, `p/secrets`, `p/security-audit`) audit for secrets and unsafe patterns.
>
> You can re-run the same scan locally:
> ```bash
> semgrep scan --config .semgrep.yml --config p/swift --config p/secrets --config p/security-audit --metrics=off Echo/Sources/Echo Scripts
> ```

---

## 📁 Repository Architecture

```text
echo/
├── .gitignore                          # Git exclusions
├── README.md                           # Project overview & documentation
├── LICENSE                             # MIT License
├── THIRD_PARTY_NOTICES.md              # Open-source attributions
├── docs/
│   └── images/                         # README UI screenshots
└── Echo/                               # Main Swift Package
    ├── Package.swift                   # SPM manifest (macOS 15+, Swift 6, Metal)
    ├── Info.plist                      # App bundle metadata & permission strings
    ├── Echo.entitlements               # App entitlements
    ├── Resources/                      # App resources (icon, audio cues)
    └── Sources/
        ├── Echo/                       # Native Swift Application
        └── CWhisper/                   # Vendored whisper.cpp C/C++ engine & Metal shaders
```

---

## 🧠 Technical Details

Echo's onboarding wizard, Preferences window, and menu bar keep their language plain on purpose - "Meeting Mode," not layer counts and attention windows. The technical background lives here instead so the app stays simple while the details remain accessible.

### Dictation Modes, Technically
- **Dictation (Everyday Push/Toggle):** Buffers audio in memory for the duration of your recording, then transcribes the complete recording in one pass when you stop. Highest accuracy per word, at the cost of waiting until you stop talking to see any text.
- **Meeting Mode (Continuous Live Streaming):** Feeds audio through a rolling ring buffer (`AudioRingBuffer`) and transcribes chunks as you speak, streaming words to the floating HUD and a Markdown session file in near-real time. Built for meetings, lectures, and long-form sessions.

### Why Long Recordings Feel Different in Each Mode
Whisper's neural network encoder operates on fixed 30-second acoustic windows internally. In Dictation mode, a longer recording is sliced into consecutive 30-second chunks and transcribed in sequence *after* you stop - so a multi-minute recording takes a moment to process at the end. In Meeting Mode, Echo's `AudioRingBuffer` slices audio on natural pauses in speech while you talk, so the GPU works continuously and there is very little left to process when you stop.

### System Audio Capture ("Loopback")
When you select "System Audio" as your input source, Echo captures your Mac's internal audio output (Zoom, YouTube, podcasts, etc.) without a third-party virtual audio cable. It uses a native Core Audio process tap ([AudioCaptureProcessTap.swift](Echo/Sources/Echo/AudioCaptureProcessTap.swift)), which requests a narrower audio-capture permission instead of Screen Recording.

### Audio Pipeline Internals
Echo captures at Whisper's native 16 kHz mono sample rate, buffers ~2048 frames (~42.6 ms) per hardware callback, and uses a four-state speech-detection hysteresis machine rather than a single volume threshold. Details are readable directly in [AudioRingBuffer.swift](Echo/Sources/Echo/AudioRingBuffer.swift) and [AudioCapture.swift](Echo/Sources/Echo/AudioCapture.swift).

---

## ⚙️ Under the Hood: How Echo Actually Works

Press a hotkey and talk - the text shows up where your cursor is. Underneath, a local pipeline handles capture, slicing, transcription, and delivery in sub-second chunks.

### The Pipeline, Start to Finish

1. **Capture.** Echo grabs 16 kHz mono audio from either your microphone (`AVAudioEngine`) or your Mac's internal output via a Core Audio process tap.
2. **Slice.** In Meeting Mode, `AudioRingBuffer.swift` watches the incoming signal and finds natural speech pauses, cutting clean chunks rather than slicing mid-word.
3. **Transcribe.** Each chunk runs through vendored `whisper.cpp` on your Mac's Metal GPU (and optional Core ML encoder). Nothing crosses the network.
4. **Deliver.** Text lands wherever you configured that hotkey to send it - pasted at your cursor, copied to the clipboard, saved as an inbox Markdown note, or streamed into a live Meeting Mode session - and gets logged to the local safety net so a dictation is never lost to a bad paste.

### Telling Speech from Noise: the Pause Machine

A single volume threshold gets fooled by hard keystrokes, chair squeaks, or sharp breaths, causing Whisper to transcribe phantom words out of noise.

Echo uses a four-state hysteresis machine: `silence`, `pendingSpeech`, `confirmedSpeech`, and `pendingSilence`. A sound spike must hold above the onset threshold for a sustained stretch (60 ms) before it counts as speech. Once you are talking, the threshold for staying in `confirmedSpeech` drops lower than the entry threshold (like a thermostat) so trailing words at the end of a sentence are not clipped early. Only 300 ms of sustained quiet closes out the chunk. There is also a short guard window right after Echo's start-up chime plays so Echo does not hear its own chime.

### Speech Recognition Without the Hallucinations

Fed enough silence or background noise, Whisper can invent phrases or repeat itself. Echo's decode loop ([WhisperEngine.swift](Echo/Sources/Echo/WhisperEngine.swift)) checks Whisper's no-speech probability and bails early on non-speech, while Meeting Mode's [LiveStreamingCoordinator.swift](Echo/Sources/Echo/LiveStreamingCoordinator.swift) gates low-confidence chunks, rejects repetition loops, and keeps all-caps shouting chunks out of the rolling prompt context.

### Non-Blocking Session Lifecycle

Switching audio inputs or stopping a session while an audio tap is initializing used to risk blocking the main thread. Echo's start, stop, and input-switch sequences are non-blocking end to end across [DictationStateMachine.swift](Echo/Sources/Echo/DictationStateMachine.swift) and [LiveStreamingCoordinator.swift](Echo/Sources/Echo/LiveStreamingCoordinator.swift), queueing late stop or switch requests cleanly instead of dropping them or freezing the menu bar.

### Verified Model Downloads

Model weights (like Whisper Large Turbo at ~1.6 GB) are downloaded directly from Hugging Face. Every preset model has a pinned SHA-256 hash checked against the download so a corrupted or incomplete file is caught before loading.

---

## 🌮 Support & Buy Me a Taco

Project Echo is 100% free, private, and open source. There are no subscriptions, no paywalled features, and no tracking.

If Project Echo saves you time or keeps your private workflow secure, consider donating a taco:

* 🪙 **Bitcoin (BTC):** `3BgjDKfBk4xFgnrWdLpt7cBDkX928aptXn`
* 💎 **Ethereum (ETH):** `0x3d06AD6C1fc8059eD2b840a28F36487a4d789a57`

---

## ⚖️ License & Attribution

Project Echo is open-source software licensed under the [MIT License](LICENSE).

Third-party open-source components and notices (including `whisper.cpp`, `KeyboardShortcuts`, and `FluidAudio`) are documented in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
