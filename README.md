<p align="center">
  <img src="Assets/logo.png" alt="OmniType Logo" width="128" height="128" />
</p>

<h1 align="center">OmniType</h1>

<p align="center">
  <strong>Ultra-lightweight (~1 MB, ~28 MB RAM) native macOS voice-to-text menu-bar app</strong><br/>
  Powered by your own free <strong>Gemini</strong> or <strong>Groq</strong> API key — Intel &amp; Apple Silicon Universal.
</p>

Hold **`Fn`**, speak naturally in any language, release, and watch clean, polished text paste straight into **Terminal, Word, Browsers, Slack, VS Code, or any macOS app**.

No Electron bloat. No multi-gigabyte local models. No 2,000-word weekly caps. Runs natively on both **Intel (`x86_64`)** and **Apple Silicon (`arm64`)** Macs.

---

## Why OmniType?

| Feature | OmniType (Native Swift) | Electron Dictation Apps | Local-Only Whisper Apps |
| :--- | :---: | :---: | :---: |
| **App Download Size** | **~0.3–0.6 MB** | 150–350 MB | 500 MB – 2 GB (with models) |
| **Idle RAM Usage** | **~25–30 MB** | 300–500 MB | 700 MB – 2 GB |
| **Intel Mac Speed** | **~1.1–2.0s** (Cloud BYOK) | ~1.5–2s | Slow / CPU fan spin |
| **Weekly Word Limit** | **None (BYOK)** | 2,000 words/wk free | None |
| **Zero Dependencies** | Pure Swift + macOS frameworks | Node + Chromium | Python / CMake / ONNX |

---

## Features

* **Hold `Fn` to talk, release to paste** — or **double-tap `Fn`** for hands-free continuous dictation (press `Esc` anytime to cancel). Automatically cancels if you press `Fn + Arrow/F-key` shortcuts, and checks macOS's "Press 🌐/Fn key to" setting on first run so Emoji Picker, Input Source switching, or Apple Dictation won't collide silently.
* **Works in every app** — Terminal (no accidental trailing newline!), Microsoft Word, Chrome/Safari/BrowserOS, VS Code, Notion, Mail, Slack.
* **Clipboard-safe auto-paste** — saves your existing clipboard before pasting and restores it cleanly afterward.
* **4 Built-In Dictation Modes:**
  1. **Smart Clean** — transcribes in the spoken language's native script (no unwanted romanization), removes filler words (`um`, `uh`), resolves self-corrections cleanly, and fixes punctuation & technical terms.
  2. **Any Language → Clean English** — speak naturally in Bangla, Hindi, Urdu, Spanish, Arabic, Chinese, or mixed speech and paste crisp English.
  3. **Fast Verbatim** — ~1.1s direct native-script transcription via `gemini-3.5-transcribe` or Groq `whisper-large-v3-turbo`.
  4. **Terminal / Code Concise** — plain ASCII output tailored for CLI prompts.
* **Automatic Model Failover** — cycles cleanly through `gemini-3.1-flash-lite` (`thinkingLevel: "minimal"`), `gemini-3.5-flash-lite`, `gemini-2.5-flash`, `gemini-3.5-transcribe`, and optional **Groq Whisper Large v3 Turbo**.
* **Sleek Non-Activating Floating Pill HUD** — shows live audio waveform without stealing focus from your active app.
* **Custom Vocabulary** — add domain terminology, names, or acronyms in `~/.config/omnitype/config.json`.
* **Built-In GitHub Auto-Updater** — checks GitHub Releases quietly in the background (rate-limit free) and lets you click **Install & Relaunch** right from the menu bar, with SHA-256 checksum & code-signature verification.
* **Launch at Login + Recent History** — click any of your last 8 transcriptions in the menu bar to re-copy.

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

### Option 2: Build From Source in ~15 Seconds (Requires Xcode Command Line Tools)
```bash
git clone https://github.com/nehalhasnain/OmniType.git
cd OmniType
chmod +x build.sh
./build.sh --install
open /Applications/OmniType.app
```

---

## 2-Minute Setup

1. **Add your own free API key (BYOK):**
   * On first launch, OmniType prompts for your API key (or open **Menu Bar → Set API Keys...**).
   * **Google Gemini (free tier):** Get a key in 30 seconds at [Google AI Studio](https://aistudio.google.com/apikey).
   * **Groq (optional sub-second Whisper backup):** Get a free key at [Groq Console](https://console.groq.com).
   * Keys are stored **only on your Mac** at `~/.config/omnitype/config.json` with `chmod 600` (owner-only permissions).
2. **Grant macOS permissions (one-time):**
   * **Microphone** — lets OmniType record while you hold `Fn`.
   * **Accessibility** (*System Settings → Privacy & Security → Accessibility* → enable **OmniType**) — required for global `Fn` key detection and auto-paste (`Cmd+V`). Once granted, OmniType activates its keyboard hook automatically (no restart needed). *Upgrading from an older unsigned build? Click **OmniType** → **`-`** to remove the old entry → **`+`** to re-add `/Applications/OmniType.app`.*
3. **Automatic Globe / `Fn` Key Conflict Check:** On first launch (and live in the menu bar), OmniType reads macOS's **"Press 🌐/Fn key to"** setting (`com.apple.HIToolbox` → `AppleFnUsageType`). If it is set to *Show Emoji & Symbols*, *Change Input Source*, or *Start Dictation*, OmniType prompts you with one-click options to open **System Settings → Keyboard** (set to **Do Nothing**) or switch your trigger key to **Right Option** (or **Right Command**).

---

## Privacy

* OmniType has **zero telemetry, zero analytics, and zero backend servers**.
* Temporary `.m4a` clips live in macOS's temp folder only for the duration of transcription and are **deleted immediately** after the API call finishes.
* Audio is sent directly from your Mac to Google's Gemini API (or Groq's API) using **your own API key**. Please review Google AI Studio / Groq free-tier privacy policies before dictating sensitive or confidential information.

---

## License

Apache License 2.0 — see [LICENSE](LICENSE). Built by **Md. Nehal Hasnain**.
