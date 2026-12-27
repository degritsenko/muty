import Foundation
import CryptoKit
import Darwin

enum AdministratorSave {
    static func canRetry(_ error: Error, expected: RemoteTextSnapshot) -> Bool {
        guard expected.attributes.owner == 0,
              let mode = expected.attributes.permissions, mode & 0o7133 == 0 else { return false }
        let failure = error as NSError
        return (failure.domain == NSPOSIXErrorDomain && [EACCES, EPERM].contains(Int32(failure.code)))
            || (failure.domain == NSCocoaErrorDomain && failure.code == NSFileWriteNoPermissionError)
    }

    static func destination(_ path: String) throws -> String {
        guard let resolved = realpath(path, nil) else { throw POSIXError(.ENOENT) }
        defer { free(resolved) }
        let target = String(cString: resolved)
        guard !target.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              try URL(fileURLWithPath: target).resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
        else { throw MutyError("Administrator save requires a local file.") }
        return target
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    // Only the fixed script runs with privileges. Never execute code from the app
    // bundle or the staging directory as root. Check ancestors from the root down.
    private static let script = #"""
    set -eu
    set -o pipefail
    umask 077
    export LC_ALL=C
    protected() {
        [ ! -L "$1" ] && [ "$(/usr/bin/stat -f %u "$1")" = 0 ] || exit 1
        mode=$(/usr/bin/stat -f %OLp "$1")
        [ $((0$mode & 0022)) -eq 0 ] || exit 1
        details=$(/bin/ls -lde "$1")
        case "$details" in *$'\n'*) exit 1;; esac
    }
    directory() {
        [ "$1" != / ] || return 0
        [ -z "${1%/*}" ] || directory "${1%/*}"
        protected "$1"
    }
    hash() {
        result=$(/usr/bin/openssl dgst -sha256 -r < "$1")
        [ "${result%% *}" = "$2" ]
    }
    deadline=$7
    check_deadline() { [ "$(/bin/date +%s)" -lt "$deadline" ] || exit 1; }
    check_deadline
    target=$1
    parent=${target%/*}
    parent=${parent:-/}
    directory "$parent"
    protected "$target"
    [ -f "$target" ] && [ "$(/usr/bin/stat -f %l "$target")" = 1 ] || exit 1
    metadata() { /usr/bin/stat -f '%u:%g:%OLp' "$1"; }
    [ "$(metadata "$target")" = "$5" ] || exit 1
    original=$(/usr/bin/stat -f '%d:%i:%c:%m' "$target")
    hash "$target" "$3"
    work=$(/usr/bin/mktemp -d "$parent/.muty-save.XXXXXXXX")
    trap '/bin/rm -f "$work/file"; /bin/rmdir "$work"' EXIT
    /bin/cp -p "$target" "$work/file"
    # Only the original user opens the draft. Validate the open descriptor, not
    # a path checked earlier, and bound the read even if the draft is replaced.
    /usr/bin/sudo -n -u "#$6" -- /usr/bin/perl -T -f -MFcntl=O_RDONLY,O_NOFOLLOW,O_NONBLOCK -e '
        alarm 10;
        die if $> == 0;
        sysopen(my $fh, $ARGV[0], O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or die;
        my @st = stat($fh);
        die unless -f $fh && $st[4] == $> && $st[3] == 1 && $st[7] <= \#(RemoteTextSnapshot.maximumBytes);
        my $remaining = $st[7];
        while ($remaining) {
            my $n = sysread($fh, my $chunk, $remaining);
            die unless $n;
            print STDOUT $chunk or die;
            $remaining -= $n;
        }
        close STDOUT or die;
    ' -- "$2" | /usr/bin/head -c 1048577 > "$work/file"
    hash "$work/file" "$4"
    [ "$(metadata "$work/file")" = "$5" ] || exit 1
    hash "$target" "$3"
    [ "$(/usr/bin/stat -f '%d:%i:%c:%m' "$target")" = "$original" ] || exit 1
    check_deadline
    /bin/mv -f "$work/file" "$target"
    """#

    static func save(_ target: String, bytes: Data, expected: RemoteTextSnapshot) throws -> RemoteTextSnapshot {
        let latest = try LocalTextDocument.read(target)
        guard latest == expected else { throw RemoteTextConflict(latest: latest) }
        _ = try RemoteTextSnapshot(bytes: bytes, attributes: latest.attributes)
        guard let group = latest.attributes.group, let mode = latest.attributes.permissions else { throw POSIXError(.EPERM) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let draft = folder.appendingPathComponent("draft")
        try bytes.write(to: draft, options: .withoutOverwriting)
        let metadata = "0:\(group):" + String(mode & 0o7777, radix: 8)
        let timeout = 60
        let deadline = Int(Date().timeIntervalSince1970) + timeout
        let arguments = [script, "muty", target, draft.path, digest(expected.bytes), digest(bytes),
                         metadata, String(getuid()), String(deadline)]
        let command = "/usr/bin/env -i PATH=/usr/bin:/bin /bin/sh -c " + arguments.map(SSHNetworking.quote).joined(separator: " ")
        let source = """
        on run argv
            try
                do shell script (item 1 of argv) with administrator privileges
            on error number -128
                return "cancelled"
            end try
        end run
        """
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source, command]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        guard finished.wait(timeout: .now() + .seconds(timeout)) == .success else {
            if process.isRunning { process.terminate() }
            throw MutyError("Administrator save timed out. Check the file before retrying.")
        }
        if String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).contains("cancelled") {
            throw MutyError("Save cancelled.")
        }
        let saved = try LocalTextDocument.read(target)
        guard process.terminationStatus == 0 else {
            if saved != expected { throw RemoteTextConflict(latest: saved) }
            throw MutyError("Administrator save failed. Check authorization and file protection.")
        }
        guard saved.bytes == bytes else { throw RemoteTextConflict(latest: saved) }
        return saved
    }
}
