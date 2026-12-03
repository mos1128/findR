# Findr

[简体中文](README.md) | English

[![Flutter](https://img.shields.io/badge/Flutter-3.47.5-blue.svg)](https://flutter.dev/)
[![Dart](https://img.shields.io/badge/Dart-3.13.4-0175C2.svg)](https://dart.dev/)
[![SQLite](https://img.shields.io/badge/SQLite-FTS5%20%2B%20trigram-003B57.svg)](https://www.sqlite.org/)
[![License](https://img.shields.io/badge/License-AGPL--3.0-blue.svg)](LICENSE)

Findr is an Android memory assistant for the low-frequency things you always forget: **where items are stored**, **ad-hoc reminders**, and **multi-step procedures**.

Snap a photo or speak a note, and Findr organizes the rest—sorting categories, location trees, and checklists so you can find them later in plain language. All data stays on your phone with no account, no third-party servers, and your own model API key.

## Feature Overview

![Quick Capture & Location Reuse](docs/images/01-capture-stream.jpg)

![Card Detail & Multi-Turn Follow-up Chat](docs/images/02-card-chat.jpg)

![Plain-Language Search & Highlights](docs/images/03-locate-search.jpg)

![L3 Full-Library Advice](docs/images/04-l3-advice.jpg)

![Local-First & Open-Source BYOK](docs/images/05-local-open-source.jpg)

## Features

- **Capture with Photos, Voice, and Text**: Mix camera/burst photos, gallery images, voice memos, typed notes, and plain-text files (`txt / md / markdown / json / csv / tsv / log / yaml / yml`, up to 20,000 chars per file), or share directly from other apps into Findr.
- **Automatic Location Reuse**: Once an item's location is recorded, simply say "my passport is kept with my ID card" and Findr automatically resolves and reuses the existing location hierarchy.
- **Capture Anytime, Even Offline**: Notes and media are saved to your device immediately and processed automatically once you are back online. Vision analysis can be turned off per capture to save tokens and triggered later in one tap.
- **On-Device Offline Speech Recognition**: Built-in SenseVoice transcription works offline on your phone without an API key, alongside optional cloud ASR support.
- **Two-Tab Card Detail & Multi-Turn Chat**: Every capture starts a clean Q&A timeline where follow-ups refine details without mutating your original note, with collapsible model reasoning, per-turn token/cache stats, and one-tap reorganization after manual edits.
- **Find Items or Ask for Advice**: Ask "Where is my passport?" for fast on-device search with automatic fallback and a summarized answer; ask "What should I pack?" to have the model review your library and group items into *Essential / Situational / Missing*.
- **No Accounts, Bring Your Own Model**: No sign-up, no hosted backend, and no subscriptions. Supports Anthropic, OpenAI Chat Completions, and OpenAI Responses protocols (DeepSeek, Qwen, Kimi, OpenAI, Anthropic, etc.), with unified *Probe & Save* detection for connectivity, vision, and protocol-level structured outputs; keys stay in the system keystore.
- **One-Tap Backup & Archiving**: Export or import complete `.findrpack` backups (incremental merge or full restore, including media and model settings), plus archiving and batch management.
- **In-App Updates**: Check and install updates from GitHub or Gitee, with customizable GitHub mirror acceleration and automatic fallback.

## Usage Notes

- **Capture & Voice**: The bottom dock switches between typing and hold-to-speak (shared across capture and search). Plain-text files are treated identically to typed text; oversized files are explicitly rejected instead of silently truncated.
- **Parsing & Follow-ups**: Successfully parsed cards enter the library directly without a manual approval step. Cards that still fail after retry keep their original content with a pending badge; the card detail *Follow-up Chat* tab records the complete multi-turn timeline from initial capture, including field-change summaries, collapsible thinking, and token/cache stats, and manual edits saved in *Card Info* offer a one-tap reorganize prompt.
- **Archiving**: Archived cards are hidden from the memory stream and search results without being deleted. They can be restored or permanently removed under *Settings -> Data & Maintenance -> Archived*.

## Getting Started

### Direct Install (Android)

1. Download the latest `app-release.apk` from [GitHub Releases](https://github.com/mos1128/findR/releases) or [Gitee Releases](https://gitee.com/ms6/findR/releases).
2. Install the APK on your device (enable *Install unknown apps* if prompted).
3. Open Findr, go to *Settings -> Primary Model (LLM)*, pick a preset or enter your protocol/base URL/model name and API key, then tap *Probe & Save* to verify connectivity, vision, and structured output capabilities before saving.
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

Released under the [GNU AGPL-3.0 License](LICENSE). Any modified version distributed to others or offered as a network service must also disclose its source code under the same license and retain original attribution.
