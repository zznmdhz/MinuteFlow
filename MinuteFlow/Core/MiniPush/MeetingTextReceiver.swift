import Foundation

/// One canonical file. Ownership is attached to its inode and is committed with the body.
enum MeetingTextReceiver {
    private static func revisionScript(_ job: MiniPushJob, destination: MiniPushDestination) throws -> String {
        guard destination.acceptsMeetingBundle, job.destination == destination, let files = job.textFiles,
              Set(files.keys).isSubset(of: MiniPushJob.allowedTextFiles),
              files["transcript.md"] != nil, files["transcript.json"] != nil,
              let sequence = job.sourceRevision, sequence > 0,
              job.sourceDevice.range(of: "\\A[A-Za-z0-9_-]{1,100}\\z", options: .regularExpression) != nil
        else { throw MiniPushError.invalidPayload }
        let revision = try job.revisionHash
        let metadata = try job.metadataData
        struct Manifest: Encodable {
            let schema_version = 2
            let revision: String
            let source_device: String
            let source_revision: Int
            let title: String
            let files: [String: String]
            let metadata_sha256: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let manifest = try encoder.encode(Manifest(revision: revision, source_device: job.sourceDevice,
            source_revision: sequence, title: job.title, files: files.mapValues(MiniPushJob.hash),
            metadata_sha256: MiniPushJob.hash(metadata)))
        let allFiles = files.merging(["metadata.json": metadata]) { _, new in new }
        let writes = allFiles.keys.sorted().map { name in
            "printf '%s' '\(allFiles[name]!.base64EncodedString())' | /usr/bin/base64 -D > \"$stage/\(name)\""
        }.joined(separator: "\n")
        let checks = allFiles.keys.sorted().map { name in
            "[ -f \"$1/\(name)\" ] && [ ! -L \"$1/\(name)\" ] && [ \"$(hashfile \"$1/\(name)\")\" = '\(MiniPushJob.hash(allFiles[name]!))' ]"
        }.joined(separator: " &&\n")
        return """
        set -eu
        set -f
        umask 077
        root='\(destination.root)'
        expected='\(destination.expectedVolumeUUID.uppercased())'
        case "$root" in /Volumes/Data|/Volumes/Data/*) exit 20;; esac
        # Resolve by UUID, then independently verify the actual mounted path before any mkdir.
        info=$(/usr/sbin/diskutil info -plist "$expected")
        volume=$(printf '%s' "$info" | /usr/bin/plutil -extract VolumeUUID raw -o - -)
        mount=$(printf '%s' "$info" | /usr/bin/plutil -extract MountPoint raw -o - -)
        [ "$volume" = "$expected" ] || exit 21
        [ "$(printf '%s' "$info" | /usr/bin/plutil -extract Internal raw -o - -)" = false ] || exit 21
        [ "$(printf '%s' "$info" | /usr/bin/plutil -extract WritableVolume raw -o - -)" = true ] || exit 21
        case "$mount" in /Volumes/Data|/Volumes/Data/*) exit 21;; /Volumes/*) ;; *) exit 21;; esac
        case "$root/" in "${mount%/}/"*) ;; *) exit 22;; esac
        mountinfo=$(/usr/sbin/diskutil info -plist "$mount")
        [ "$(printf '%s' "$mountinfo" | /usr/bin/plutil -extract VolumeUUID raw -o - -)" = "$expected" ] || exit 21
        [ "$(printf '%s' "$mountinfo" | /usr/bin/plutil -extract MountPoint raw -o - -)" = "$mount" ] || exit 21
        device=$(/usr/bin/stat -f %d "$mount")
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
        [ -d "$root" ] && [ ! -L "$root" ] || exit 23
        [ "$(/usr/bin/stat -f %d "$root")" = "$device" ] || exit 24
        meeting="$root/\(job.id.uuidString.lowercased())"
        [ ! -L "$meeting" ] || exit 25
        /bin/mkdir -p "$meeting"
        [ "$(/usr/bin/stat -f %d "$meeting")" = "$device" ] || exit 24
        lock="$meeting/.push-lock"
        [ ! -L "$lock" ] || exit 26
        [ ! -e "$lock" ] || [ -f "$lock" ] || exit 26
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
        \(writes)
        hashfile() { /usr/bin/shasum -a 256 "$1" | /usr/bin/cut -d ' ' -f 1; }
        verify() {
          [ -d "$1" ] && [ ! -L "$1" ] &&
          \(checks)
        }
        verify "$stage" || exit 28
        revision="$meeting/\(revision)"
        if [ -e "$revision" ] || [ -L "$revision" ]; then
          if ! verify "$revision"; then keep=1; exit 29; fi
        else
          /bin/mv "$stage" "$revision"
          stage=''
        fi
        verify "$revision" || exit 30
        # Read/compare monotonic source revisions under the same advisory lock.
        # A different source cannot take ownership of this meeting implicitly.
        current="$meeting/current.json"
        [ ! -L "$current" ] || exit 31
        [ ! -e "$current" ] || [ -f "$current" ] || exit 31
        publish=1
        if [ -f "$current" ]; then
          source=$(/usr/bin/plutil -extract source_device raw -o - "$current")
          number=$(/usr/bin/plutil -extract source_revision raw -o - "$current")
          previous=$(/usr/bin/plutil -extract revision raw -o - "$current")
          [ "$source" = '\(job.sourceDevice)' ] || exit 32
          case "$number" in ''|*[!0-9]*) exit 32;; esac
          [ "$number" -gt 0 ] || exit 32
          if [ "$number" -gt '\(sequence)' ]; then publish=0; fi
          if [ "$number" -eq '\(sequence)' ]; then
            [ "$previous" = '\(revision)' ] || exit 32
          fi
        fi
        if [ "$publish" = 1 ] && [ "${number:-0}" != '\(sequence)' ]; then
          # The convenience link changes as one directory view; current.json is authoritative.
          # Readers needing transactional identity open the revision named in current.json.
          [ ! -e "$meeting/current" ] || [ -L "$meeting/current" ] || exit 33
          linkstage=$(/usr/bin/mktemp -d "$meeting/.link.XXXXXXXX")
          /bin/ln -s '\(revision)' "$linkstage/current"
          /bin/mv -fh "$linkstage/current" "$meeting/current"
          /bin/rmdir "$linkstage"
          manifest=$(/usr/bin/mktemp "$meeting/.manifest.XXXXXXXX")
          printf '%s' '\(manifest.base64EncodedString())' | /usr/bin/base64 -D > "$manifest"
          [ "$(hashfile "$manifest")" = '\(MiniPushJob.hash(manifest))' ] || exit 34
          verify "$revision" || exit 30
          /bin/mv -f "$manifest" "$current"
          [ "$(hashfile "$current")" = '\(MiniPushJob.hash(manifest))' ] || exit 34
        fi
        # Also acknowledge stale-but-safely-archived retries without moving current backwards.
        verify "$revision" || exit 30
        printf '%s\\n' '\(revision)'
        """
    }

    static func script(_ job: MiniPushJob, destination: MiniPushDestination) throws -> String {
        if job.isMeetingBundle { return try revisionScript(job, destination: destination) }
        guard destination.isValid, job.isMarkdownOnly, job.destination == destination,
              let md = job.textFiles?["transcript.md"], let number = job.sourceRevision, number > 0,
              let digest = job.markdownDigest, digest == MiniPushJob.hash(md),
              job.sourceDevice.range(of: "\\A[A-Za-z0-9_-]{1,100}\\z", options: .regularExpression) != nil,
              job.previousMarkdownDigest == nil || job.previousMarkdownDigest?.range(of: "\\A[a-f0-9]{64}\\z", options: .regularExpression) != nil
        else { throw MiniPushError.invalidPayload }
        let payload = md.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
        return """
        set -eu
        set -f
        umask 077
        root='\(destination.root)'
        expected='\(destination.expectedVolumeUUID.uppercased())'
        info=$(/usr/sbin/diskutil info -plist "$expected")
        field() { printf '%s' "$info" | /usr/bin/plutil -extract "$1" raw -o - -; }
        [ "$(field VolumeUUID)" = "$expected" ] || exit 21
        [ "$(field Internal)" = false ] && [ "$(field WritableVolume)" = true ] || exit 21
        mount=$(field MountPoint)
        case "$mount" in /Volumes/Data|/Volumes/Data/*) exit 21;; /Volumes/*) ;; *) exit 21;; esac
        case "$root/" in "${mount%/}/"*) ;; *) exit 22;; esac
        info=$(/usr/sbin/diskutil info -plist "$mount")
        [ "$(field VolumeUUID)" = "$expected" ] && [ "$(field MountPoint)" = "$mount" ] || exit 21
        device=$(/usr/bin/stat -f %d "$mount")
        path=''
        oldifs=$IFS
        IFS=/
        for component in $root; do
          [ -n "$component" ] || continue
          path="$path/$component"
          [ ! -L "$path" ] && [ -d "$path" ] || exit 23
          case "$path/" in "${mount%/}/"*) [ "$(/usr/bin/stat -f %d "$path")" = "$device" ] || exit 24;; esac
        done
        IFS=$oldifs
        lock="$root/.minuteflow-publish.lock"
        [ ! -L "$lock" ] && { [ ! -e "$lock" ] || [ -f "$lock" ]; } || exit 26
        exec 9>>"$lock"
        /usr/bin/lockf -s -t 5 9 || exit 26
        lower='\(job.id.uuidString.lowercased())'
        meeting=''
        set +f
        for entry in "$root"/*; do
          name=${entry##*/}
          [ "$(printf '%s' "$name" | /usr/bin/tr A-F a-f)" = "$lower" ] || continue
          [ -z "$meeting" ] || exit 32
          meeting=$entry
        done
        set -f
        if [ -z "$meeting" ]; then meeting="$root/$lower"; /bin/mkdir "$meeting"; fi
        [ ! -L "$meeting" ] && [ -d "$meeting" ] && [ "$(/usr/bin/stat -f %d "$meeting")" = "$device" ] || exit 25
        target="$meeting/transcript.md"
        [ ! -L "$target" ] && { [ ! -e "$target" ] || [ -f "$target" ]; } || exit 25
        hashfile() { /usr/bin/shasum -a 256 "$1" | /usr/bin/cut -d ' ' -f 1; }
        conflict() { printf 'conflict\\n'; exit 0; }
        digest='\(digest)'
        owner='\(job.sourceDevice)'
        previous='\(job.previousMarkdownDigest ?? "")'
        revision='\(number)'
        if [ -f "$target" ]; then
          actual=$(hashfile "$target")
          if [ "$actual" = "$digest" ]; then printf '%s\\n' "$digest"; exit 0; fi
          prior_owner=$(/usr/bin/xattr -p com.minuteflow.source "$target" 2>/dev/null) || conflict
          prior_revision=$(/usr/bin/xattr -p com.minuteflow.revision "$target" 2>/dev/null) || conflict
          case "$prior_revision" in ''|*[!0-9]*) conflict;; esac
          [ "$prior_owner" = "$owner" ] && [ "$actual" = "$previous" ] && [ "$revision" -gt "$prior_revision" ] || conflict
        elif [ -n "$previous" ]; then
          conflict
        fi
        stage=$(/usr/bin/mktemp "$meeting/.md-stage.XXXXXXXX")
        trap '/bin/rm -f "$stage"' EXIT
        trap 'exit 27' HUP INT TERM
        /usr/bin/base64 -D > "$stage" <<'MINUTEFLOW_MARKDOWN'
        \(payload)
        MINUTEFLOW_MARKDOWN
        [ "$(hashfile "$stage")" = "$digest" ] || exit 28
        /usr/bin/xattr -w com.minuteflow.source "$owner" "$stage"
        /usr/bin/xattr -w com.minuteflow.revision "$revision" "$stage"
        if [ -n "$previous" ]; then
          [ ! -L "$target" ] && [ "$(hashfile "$target")" = "$previous" ] || conflict
          /bin/mv -fh "$stage" "$target"
        else
          /bin/ln -h "$stage" "$target" || conflict
        fi
        [ ! -L "$target" ] && [ "$(hashfile "$target")" = "$digest" ] || exit 30
        printf '%s\\n' "$digest"
        """
    }
}
