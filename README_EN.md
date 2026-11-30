# MinuteFlow for macOS and Windows

[简体中文](README.md) | English | [Windows](windows/README.md)

MinuteFlow is a native meeting recorder and transcription app built with SwiftUI/AppKit on macOS and WPF/.NET on Windows. Recording is local. When transcription is enabled, short audio clips are sent to your configured speech-to-text service.

> **0.17.0 (22): macOS speaker-labeling preview source.** This branch corresponds to the preview installed on the maintainer's Mac, with no private receiver defaults. It is not a new GitHub binary release. Windows source remains available, but this update's macOS features were not ported or verified on Windows. See the [changelog](CHANGELOG.md).

## Record, label speaker groups, and correct a transcript

1. Choose separate system-audio and microphone tracks for an online call, or microphone-only recording for an in-person meeting. Dual tracks are analyzed by source and can be mixed for playback.
2. Configure your ASR endpoint, credential, and model under AI settings. Xiaomi MiMo Token Plan can use `mimo-v2.5-asr`; compatible OpenAI audio transcription endpoints are also supported.
3. After recording, MinuteFlow analyzes the recording **locally** and aligns anonymous speaker groups to the transcript by time. It does not need speaker labels from the ASR service.
4. Filter by speaker, seek to a segment, rename or merge groups, reassign a segment, create a group, or undo the last label change. Manual assignments are saved in Markdown and are not silently replaced by reanalysis. Reanalysis requires available audio.

**Eight candidate groups per track is an algorithm limit, not a verified speaker count.** Crosstalk can put one person in more than one group; overlap, short turns, or insufficient evidence may require review. Labels apply only within one meeting, without voice enrollment or cross-meeting identification. Synthetic checks cover attribution and editing behavior, not accuracy in real three-to-five-person meetings.

## Storage and privacy

- Choose whether to retain audio for a new meeting before recording. With retention off, transcription must be configured and enabled. Temporary audio is cleared only after processing and verified text save meet the cleanup conditions. Incomplete audio is kept for retry unless the user explicitly waives speaker labeling and the text requirements are satisfied. Historical recordings are not automatically removed.
- New macOS transcripts are Markdown-first, with editable text and preserved recognition evidence. Legacy JSON remains readable. Existing AI minutes and formatted drafts remain viewable; this preview does not generate new ones.
- Optional SSH delivery is off by default. It sends only original transcript Markdown to an explicitly configured recipient, not audio, JSON, minutes, or credentials. See the [storage and sync guide](docs/markdown-sync.md). ASR audio upload is independent of this feature.
- macOS stores credentials in encrypted local storage outside the meeting directory. The default meeting root is `~/Library/Application Support/MinuteFlow/Sessions/`.

## Build and test

On macOS 14 or later, open `MinuteFlow.xcodeproj` in Xcode, select the appropriate development signing identity and **My Mac**, then build. Recording requires microphone permission; system-audio capture also needs screen and system audio recording permission. See the [signing guide](docs/macos-signing.md) for release builds.

Use a matching Swift toolchain for `swift test`. For synthetic storage and receiver checks without cloud services or real meeting data, run `bash scripts/check-markdown-flow.sh`. See the [Windows guide](windows/README.md) for Windows setup, storage, and checks. No new installer is attached to this source branch.

## History and contributing

See the [changelog](CHANGELOG.md) and `legacy-history` branch. The recovered 0.9.0 and 0.10.0 binaries do not imply their source trees were recovered. [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT License](LICENSE)
