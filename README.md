<p align="center">
  <img src="Assets/logo.png" alt="OmniType Logo" width="128" height="128" />
</p>

<h1 align="center">OmniType</h1>

<p align="center">
  <strong>Offline-first (~41 MB DMG, zero API key required) native macOS voice-to-text menu-bar app</strong><br/>
  Powered by embedded <strong>TinyASR</strong> (INT4 Zipformer — English built-in + 1-click Bangla &amp; 10+ languages) with optional <strong>Gemini</strong> / <strong>Groq</strong> cloud modes — Intel &amp; Apple Silicon Universal.
</p>

Hold **`Fn`**, speak naturally, release, and watch crisp text paste straight into **Terminal, Word, Browsers, Slack, VS Code, or any macOS app**.

No API key required. No internet needed. No Electron bloat. No multi-gigabyte Whisper downloads. No 2,000-word weekly caps. Runs natively at **8–12x realtime** on Intel (`x86_64` AVX2) and **100x+ realtime** on Apple Silicon (`arm64` NEON/i8mm).

---

## Why OmniType?

| Feature | OmniType (Native Swift + TinyASR) | Electron Dictation Apps | Local Whisper Apps |
| :--- | :---: | :---: | :---: |
| **App Download Size** | **~41 MB DMG (English built-in!)** | 150–350 MB | 500 MB – 3 GB |
| **Extra Language Size** | **~30–37 MB each** (on-demand) | Cloud-only | 500 MB – 3 GB |
| **Active / Idle RAM** | **~100–160 MB active / ~30 MB idle** | 300–500 MB | 700 MB – 2.5 GB |
| **Offline Privacy** | **100% Local Default (Zero API Key)** | Cloud-only | Local |
| **Intel Mac Speed** | **~0.7–1.0s** (8–12x realtime) | ~1.5–2s (network) | Slow / CPU fan spin |
| **Bangla Accuracy (WER)** | **9.9%–14.5% + English Code-Switching** | Varies | 75%–92% (Whisper v3/Turbo) |

---

## Features

* **100% Offline Out of the Box (English Built-In):** Download, open, grant Microphone + Accessibility once, and dictate immediately — no account, no API key, no internet needed.
* **1-Click On-Demand Language Packs:** Open **Menu Bar → Offline Models** to add **Bangla (with native English code-switching)**, Hindi/Urdu/Marathi, Arabic, Spanish/Italian/Portuguese, French/German, Chinese, Japanese, Korean, Indonesian/Malay, Turkish/Azerbaijani, or Vietnamese (~30–37 MB each, stored in `~/Library/Application Support/OmniType/models/` so they persist across app updates without touching permissions).
* **Automatic Spoken Language Switching (`TinyLID` + Silero VAD):** Speak English in one sentence and Bangla (or another installed language) in the next without switching keyboards or menus — or lock a single language in **Menu Bar → Local Language**.
* **Minimal Red → Green Floating Capsule HUD:** Ultra-clean, distraction-free floating capsule (glows **red** with live audio waveform while speaking, switches to **green** as it finalizes and pastes) with an optional toggle for live streaming text.
* **Hold `Fn` to talk, release to paste** — or **double-tap `Fn`** for hands-free dictation (`Esc` cancels). Auto-cancels `Fn + Arrow/F-key` shortcuts and checks macOS's Globe/Fn setting on first run.
* **Custom Vocabulary Context Biasing:** Add names, technical acronyms, or scientific terms in `~/.config/omnitype/config.json` to boost local decoder accuracy directly.
* **Optional Cloud Modes + Offline Auto-Fallback:** Optionally add a free Gemini or Groq API key for cloud rewriting or *Any Language → Clean English* translation; if Wi-Fi drops, OmniType automatically falls back to local TinyASR.
* **Built-In GitHub Auto-Updater, Launch at Login, Clipboard Restore & Recent History.**

---

## Quick Install (macOS 13+)

### Option 1: Download the Universal DMG (Recommended)
1. Download the latest **`OmniType-*-universal.dmg`** from [GitHub Releases](../../releases).
2. Open the `.dmg` and drag **OmniType** into **Applications**.
3. **First-time Gatekeeper note (unsigned open-source build):** Because this open-source app is not notarized with a paid Apple Developer certificate, macOS may block the first launch. Run this once in Terminal (or go to *System Settings → Privacy & Security → Open Anyway*):
   ```bash
   xattr -cr /Applications/OmniType.app
   open /Applications/OmniType.app
   ```

### Option 2: Build From Source (Requires Xcode Command Line Tools + Rust >= 1.85)
```bash
git clone https://github.com/nehalhasnain/OmniType.git
cd OmniType
chmod +x build.sh
./build.sh --install
open /Applications/OmniType.app
```

---

## 1-Minute Setup

1. **Grant macOS permissions (one-time):**
   * **Microphone** — lets OmniType listen while you hold `Fn`.
   * **Accessibility** (*System Settings → Privacy & Security → Accessibility* → enable **OmniType**) — required for global `Fn` key detection and auto-paste (`Cmd+V`). Once granted, permissions persist across restarts and language-pack downloads.
2. **Start talking in English offline immediately!**
   * To add **Bangla** or other languages, open **Menu Bar → Offline Models** and click any language pack (~30–37 MB).
   * *(Optional)* Add a free Gemini or Groq API key anytime via **Menu Bar → Set Cloud API Keys...** if you also want cloud translation.

---

## Privacy

* **Zero telemetry, zero analytics, zero backend servers.**
* In the default **Local Offline (TinyASR)** mode, audio stays strictly in memory on your Mac and **never touches disk or the network**.
* If you opt into Cloud mode (Gemini/Groq), temporary `.wav` clips are deleted immediately after transcription.

---

## License & Credits

Apache License 2.0 — see [LICENSE](LICENSE). Built by **Md. Nehal Hasnain**.
Offline speech engine powered by [TinyASR](https://github.com/dkaraush/tinyasr) (Apache-2.0) and [Silero VAD](https://github.com/snakers4/silero-vad) (MIT).
