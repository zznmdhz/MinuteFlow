import Foundation
import Darwin

protocol MiniPushCommandRunning: Sendable {
    func run(executable: String, arguments: [String], input: Data, timeout: TimeInterval) async throws -> Data
}

/// File-backed stdio avoids pipe deadlocks with large summaries; execution never occupies MainActor.
struct MiniPushProcessRunner: MiniPushCommandRunning {
    func run(executable: String, arguments: [String], input: Data, timeout: TimeInterval) async throws -> Data {
        try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let directory = fm.temporaryDirectory.appendingPathComponent("minuteflow-push-\(UUID())")
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: directory) }
            let stdinURL = directory.appendingPathComponent("input")
            let stdoutURL = directory.appendingPathComponent("output")
            try input.write(to: stdinURL)
            fm.createFile(atPath: stdoutURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            let stdin = try FileHandle(forReadingFrom: stdinURL)
            let stdout = try FileHandle(forWritingTo: stdoutURL)
            defer { try? stdin.close(); try? stdout.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            try process.run()
            let deadline = ProcessInfo.processInfo.systemUptime + min(max(timeout, 0.1), 45)
            while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            if process.isRunning {
                process.terminate()
                try await Task.sleep(for: .milliseconds(100))
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                let reapDeadline = ProcessInfo.processInfo.systemUptime + 1
                while process.isRunning && ProcessInfo.processInfo.systemUptime < reapDeadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                throw MiniPushError.transport
            }
            // Foundation's process monitor already reaps exited children. waitUntilExit()
            // can hang a migrated Swift concurrency worker's RunLoop even after isRunning=false.
            guard process.terminationStatus == 0 else { throw MiniPushError.transport }
            let size = (try fm.attributesOfItem(atPath: stdoutURL.path)[.size] as? NSNumber)?.intValue ?? 0
            guard size <= 4096 else { throw MiniPushError.verification }
            return try Data(contentsOf: stdoutURL)
        }.value
    }
}

struct SSHMiniPushTransport: MiniPushTransport {
    var runner: any MiniPushCommandRunning = MiniPushProcessRunner()

    func deliver(_ job: MiniPushJob, to destination: MiniPushDestination) async throws -> String {
        guard destination.isValid else { throw MiniPushError.invalidDestination }
        guard job.isMarkdownOnly, job.destination == destination else { throw MiniPushError.invalidDestination }
        let arguments = [
            "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
            "-o", "PasswordAuthentication=no", "-o", "KbdInteractiveAuthentication=no",
            "-o", "UseKeychain=no", "-o", "AddKeysToAgent=no",
            "-o", "NumberOfPasswordPrompts=0", "-o", "ConnectTimeout=8",
            "-o", "ConnectionAttempts=1", "-o", "ServerAliveInterval=5",
            "-o", "ServerAliveCountMax=2", "-o", "ForwardAgent=no",
            "-o", "ClearAllForwardings=yes", "-o", "RequestTTY=no",
            "-o", "ControlMaster=no", "-o", "ControlPath=none",
            "-l", destination.user, "--", destination.host, "/bin/sh", "-s"
        ]
        let output = try await runner.run(executable: "/usr/bin/ssh", arguments: arguments,
                                          input: Data(try remoteScript(job, destination: destination).utf8), timeout: 45)
        let receipt = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if receipt == "conflict" { throw MiniPushError.conflict }
        guard receipt == (try job.revisionHash) else { throw MiniPushError.verification }
        return receipt
    }

    private func remoteScript(_ job: MiniPushJob, destination: MiniPushDestination) throws -> String {
        return try MeetingTextReceiver.script(job, destination: destination)
    }

    // Retained only as historical source reference; no send path can call it.
    private func legacyScript(_ job: MiniPushJob, destination: MiniPushDestination) throws -> String {
        let metadata = try job.metadataData
        let revisionHash = try job.revisionHash
        let metadataHash = MiniPushJob.hash(metadata)
        // Only strictly validated paths/UUIDs/hashes and base64 payloads enter the shell.
        return """
        set -eu
        set -f
        umask 077
        root='\(destination.root)'
        expected='\(destination.expectedVolumeUUID.uppercased())'
        case "$root" in /Volumes/Data|/Volumes/Data/*) exit 20;; esac
        # diskutil accepts a volume UUID or mountpoint, NOT an arbitrary directory.
        # Resolve the verified UUID first; containment and device checks below bind root to it.
        info=$(/usr/sbin/diskutil info -plist "$expected")
        volume=$(printf '%s' "$info" | /usr/bin/plutil -extract VolumeUUID raw -o - -)
        mount=$(printf '%s' "$info" | /usr/bin/plutil -extract MountPoint raw -o - -)
        [ "$volume" = "$expected" ] || exit 21
        case "$root/" in "${mount%/}/"*) ;; *) exit 22;; esac
        device=$(/usr/bin/stat -f %d "$mount")
        # Reject every existing symlink or cross-device ancestor BEFORE mkdir.
        path=''
        oldifs=$IFS
        IFS=/
        for component in $root; do
          [ -n "$component" ] || continue
          path="$path/$component"
          [ ! -L "$path" ] || exit 23
          if [ -e "$path" ]; then
            [ -d "$path" ] || exit 23
            case "$path/" in "${mount%/}/"*) [ "$(/usr/bin/stat -f %d "$path")" = "$device" ] || exit 24;; esac
          fi
        done
        IFS=$oldifs
        /bin/mkdir -p "$root"
        [ "$(/usr/bin/stat -f %d "$root")" = "$device" ] || exit 24
        meeting="$root/\(job.id.uuidString.lowercased())"
        revision="$meeting/\(revisionHash)"
        [ ! -L "$meeting" ] || exit 25
        /bin/mkdir -p "$meeting"
        [ "$(/usr/bin/stat -f %d "$meeting")" = "$device" ] || exit 24
        lock="$meeting/.push-lock"
        [ ! -L "$lock" ] || exit 26
        # Advisory FD lock survives concurrent callers and is released automatically on crash.
        # Keep the inode: unlinking a lock file could create two independently locked inodes.
        exec 9>"$lock"
        /usr/bin/lockf -s -t 0 9 || exit 26
        stage=''
        keep=0
        cleanup() {
          if [ "$keep" = 0 ] && [ -n "$stage" ]; then /bin/rm -rf "$stage"; fi
        }
        trap cleanup EXIT
        trap 'exit 27' HUP INT TERM
        stage=$(/usr/bin/mktemp -d "$meeting/.stage.XXXXXXXX")
        printf '%s' '\(Data(job.markdown.utf8).base64EncodedString())' | /usr/bin/base64 -D > "$stage/minutes.md"
        printf '%s' '\(metadata.base64EncodedString())' | /usr/bin/base64 -D > "$stage/metadata.json"
        hashfile() { /usr/bin/shasum -a 256 "$1" | /usr/bin/cut -d ' ' -f 1; }
        verify() {
          [ -d "$1" ] && [ ! -L "$1" ] && [ ! -L "$1/minutes.md" ] && [ ! -L "$1/metadata.json" ] &&
          [ "$(hashfile "$1/minutes.md")" = '\(job.contentHash)' ] &&
          [ "$(hashfile "$1/metadata.json")" = '\(metadataHash)' ]
        }
        verify "$stage" || exit 28
        if [ -e "$revision" ] || [ -L "$revision" ]; then
          # Preserve BOTH the prior target and staged incoming files on conflict.
          if ! verify "$revision"; then keep=1; exit 29; fi
        else
          /bin/mv "$stage" "$revision"
          stage=''
        fi
        # Success requires reading the exact published target back, not just exit=0.
        verify "$revision" || exit 30
        printf '%s\\n' '\(revisionHash)'
        """
    }
}
