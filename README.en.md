# Findr

[简体中文](README.md) | English

[![Flutter](https://img.shields.io/badge/Flutter-3.47.5-blue.svg)](https://flutter.dev/)
[![Dart](https://img.shields.io/badge/Dart-3.13.4-0175C2.svg)](https://dart.dev/)
[![SQLite](https://img.shields.io/badge/SQLite-FTS5%20%2B%20trigram-003B57.svg)](https://www.sqlite.org/)
[![License](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

A local-first personal long-term memory and retrieval app for Android. Built for three low-frequency but frustrating problems: **where things are stored**, **ad-hoc reminders**, and **multi-step procedures**.

Speak a note or snap a photo, and Findr organizes the rest—extracting categories, location trees, and checklists so you can retrieve them later in plain language. All data stays on your device, with Bring-Your-Own-Key (BYOK) models, no accounts, no backend servers, and no forced cloud sync.

## Feature Overview

![Quick Capture & Auto-Structuring](docs/images/01-capture-stream.jpg)

![Plain-Language Search & Highlights](docs/images/02-locate-search.jpg)

![L3 Full-Library Advice](docs/images/03-l3-advice.jpg)

![Local-First & Open-Source BYOK](docs/images/04-local-open-source.jpg)

## Features

- **Multimodal Capture & Share Target**: Combine text, camera/burst photos, gallery images, voice memos, and plain-text files (`txt / md / markdown / json / csv / tsv / log / yaml / yml`, up to 20,000 chars per file), or share directly from other apps into Findr.
- **Save-First, Parse-Later**: Captures are persisted locally immediately so nothing is lost offline; pending items are parsed automatically once connectivity returns. Vision analysis can be toggled per capture to save tokens and run later in one tap.
- **On-Device & Cloud Speech Recognition**: Built-in offline transcription powered by SenseVoice (no network or API key required), alongside cloud ASR support.
- **Three-Tier Retrieval**: Lookup queries translate your question into local SQLite (FTS5 + trigram) filters with progressive relaxation (L1) and optional answer synthesis (L2); advice queries rank up to 200 inventory entries for the model to classify into *Essential / Situational / Missing* (L3).
- **Automatic Structuring & Customization**: Automatically extracts entities, categories, hierarchical locations (*Room -> Furniture -> Container*), and step lists. Missing details trigger inline follow-up prompts; categories, locations, and all four system prompts are customizable.
- **BYOK Model Support**: Compatible with Anthropic, OpenAI Chat Completions, and OpenAI Responses protocols (DeepSeek, Qwen, Kimi, OpenAI, Anthropic, etc.), with API keys stored in the system keystore.
- **Full Backup & Archiving**: One-tap export/import via `.findrpack` archives (incremental merge or full restore, including media and configuration), plus archiving and batch management.
- **In-App Updates**: Dual-channel release checks and downloads via GitHub and Gitee, with customizable GitHub mirror acceleration and automatic fallback.

## Usage Notes

- **Capture & Voice**: The bottom dock switches between typing and hold-to-speak (shared across capture and search). Plain-text files are treated identically to typed text; oversized files are explicitly rejected instead of silently truncated.
- **Parsing & Follow-ups**: Successfully parsed cards enter the library directly without a manual approval step. Cards that still fail after retry keep their original content with a pending badge; answering a follow-up question merges the reply into the card and re-runs structuring.
- **Archiving**: Archived cards are hidden from the memory stream and search results without being deleted. They can be restored or permanently removed under *Settings -> Data & Maintenance -> Archived*.

## Getting Started

### Direct Install (Android)

1. Download the latest `app-release.apk` from [GitHub Releases](https://github.com/mos1128/findR/releases) or [Gitee Releases](https://gitee.com/ms6/findR/releases).
2. Install the APK on your device (enable *Install unknown apps* if prompted).
3. Open Findr, go to *Settings -> Primary Model (LLM)*, pick a preset or enter your protocol/base URL/model name and API key, then tap *Probe* to verify connectivity.
4. (Optional) For voice input and voice search, go to *Settings -> Speech Recognition (ASR)*, select *On-device*, and download the SenseVoice offline model (~228 MB, runs locally without an API key), or configure a cloud ASR endpoint.

### Build from Source

Requirements: Flutter 3.47.5 (Dart 3.13.4) and Android SDK (for release builds).

```bash
# Install dependencies at repository root (managed via pub workspaces)
flutter pub get

# Run on a connected device
flutter run

# Build Android arm64 release APK (requires signing config; outputs app-release.apk)
flutter build apk --release --target-platform android-arm64
```

See [DEVELOPMENT.md](DEVELOPMENT.md) for architecture rules, release workflow, and device verification checklists.

## Contributing

Issues and Pull Requests are welcome.

1. Fork this repository
2. Create a feature branch (`git checkout -b feature/your-feature`)
3. Commit your changes (`git commit -m 'feat: add your feature'`)
4. Push to the branch (`git push origin feature/your-feature`)
5. Open a Pull Request

Please ensure static analysis and tests pass before submitting:

```bash
flutter analyze && flutter test
```

## Acknowledgments

- [SenseVoice](https://github.com/FunAudioLLM/SenseVoice) - Multilingual on-device speech recognition model
- [LinuxDo](https://linux.do) - Community support and discussion

## License

Released under the [MIT License](LICENSE).
