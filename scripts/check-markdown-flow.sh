#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
work=$(mktemp -d "$PWD/.build/markdown-flow.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/volume" "$work/fixtures"
cat > "$work/fixtures/diskutil" <<'SH'
#!/bin/bash
set -eu
[[ "$1" == info && "$2" == -plist && ( "$3" == "$MF_FIXTURE_MOUNT" || "$3" == 11111111-1111-4111-8111-111111111111 ) ]]
printf '%s' "<plist version=\"1.0\"><dict><key>VolumeUUID</key><string>11111111-1111-4111-8111-111111111111</string><key>MountPoint</key><string>$MF_FIXTURE_MOUNT</string><key>Internal</key><false/><key>WritableVolume</key><true/></dict></plist>"
SH
chmod +x "$work/fixtures/diskutil"
export MF_FIXTURE_DISKUTIL="$work/fixtures/diskutil" MF_FIXTURE_MOUNT="$work/volume"
files=()
for source in MinuteFlow/Models/*.swift MinuteFlow/Core/Audio/*.swift MinuteFlow/Core/Storage/MeetingRepository.swift MinuteFlow/Core/MiniPush/*.swift scripts/MarkdownFlowChecks.swift; do
  case "$source" in
    */MeetingTextReceiver.swift)
      python3 -c 'import os,sys; from pathlib import Path; s=Path(sys.argv[1]).read_text().replace("/usr/sbin/diskutil", chr(39)+os.environ["MF_FIXTURE_DISKUTIL"].replace(chr(39), chr(39)+chr(34)+chr(39)+chr(34)+chr(39))+chr(39)); Path(sys.argv[2]).write_text(s)' "$source" "$work/MeetingTextReceiver.swift"
      files+=("$work/MeetingTextReceiver.swift");;
    *) files+=("$source");;
  esac
done
swiftc -swift-version 6 -parse-as-library "${files[@]}" -o "$work/checks"
"$work/checks" "$MF_FIXTURE_MOUNT"
