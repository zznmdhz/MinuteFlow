#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# A focused executable: no application build, hardware capture, or network.
mkdir -p .build/realtime-completion
swiftc -swift-version 6 -parse-as-library \
  MinuteFlow/Models/TranscriptSegment.swift \
  MinuteFlow/Core/Audio/AudioCaptureService.swift \
  MinuteFlow/Core/Audio/AudioLevelMeter.swift \
  MinuteFlow/Core/Transcription/AdaptiveVoiceActivityDetector.swift \
  MinuteFlow/Core/Transcription/WAVChunkWriter.swift \
  MinuteFlow/Core/Transcription/RemoteRealtimeTranscriptionService.swift \
  scripts/RealtimeCompletionChecks.swift \
  -o .build/realtime-completion/checks -framework AVFoundation -framework Accelerate
.build/realtime-completion/checks
