import Foundation

/// One canonical file. Ownership is attached to its inode and is committed with the body.
enum MeetingTextReceiver {
    static func script(_ job: MiniPushJob, destination: MiniPushDestination) throws -> String {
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
