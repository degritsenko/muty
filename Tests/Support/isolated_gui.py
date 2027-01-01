"""Launch an isolated copy for settings checks. Verify the printed marker before interacting."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import subprocess as sp
import tempfile
import time
import uuid


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--ssh-port", type=int, help="Allow a disposable SSH/SFTP server on 127.0.0.1")
    port = parser.parse_args().ssh_port
    if port is not None and not 1024 <= port <= 65535:
        parser.error("Use a test port between 1024 and 65535")
    source = Path(__file__).resolve().parents[2] / "dist/muty.app"
    root = Path(tempfile.mkdtemp(prefix="muty-ui-", dir="/private/tmp"))
    home = root / "home"
    support = home / "Library/Application Support/muty"
    for folder in (support, home / ".ssh", home / "Library/Preferences"):
        folder.mkdir(parents=True, mode=0o700)
    token = uuid.uuid4().hex
    marker = "LAB-" + token[:8]
    app = root / (marker + ".app")
    sp.run(["ditto", source, app], check=True)
    plist = app / "Contents/Info.plist"
    info = plistlib.loads(plist.read_bytes())
    original = info["CFBundleIdentifier"]
    bundle = "local.muty.gui." + token
    info.update(CFBundleIdentifier=bundle, CFBundleName=marker, CFBundleDisplayName=marker)
    plist.write_bytes(plistlib.dumps(info))
    exe = app / "Contents/MacOS/muty"
    for binary in [exe, *(app / "Contents/Frameworks").glob("*.dylib")]:
        symbols = sp.check_output(["nm", "-u", binary])
        check(b"_SecItem" not in symbols and b"_SecKeychain" not in symbols, "Review Keychain use")
    sp.run(["codesign", "--force", "--sign", "-", app], check=True)
    sp.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    entitlements = sp.check_output(["codesign", "-d", "--entitlements", "-", app])
    check(not entitlements or not plistlib.loads(entitlements).get("keychain-access-groups"), "Shared Keychain group")
    profile = dict(id=str(uuid.uuid4()), name=marker, host="gui.invalid", port=22, user="fixture")
    if port:
        profile.update(host="127.0.0.1", port=port, user="tester", sftpEnabled=True)
    (support / "profiles.json").write_text(json.dumps(dict(version=1, profiles=[profile])))
    env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(root),
               PATH="/usr/bin:/bin:/usr/sbin:/sbin", LANG="en_US.UTF-8")
    probe = """ObjC.import('Foundation');
    var fm = $.NSFileManager.defaultManager;
    JSON.stringify([ObjC.unwrap(fm.homeDirectoryForCurrentUser.path), ObjC.unwrap($.NSHomeDirectory()),
      ObjC.unwrap(fm.URLsForDirectoryInDomains($.NSApplicationSupportDirectory,$.NSUserDomainMask).objectAtIndex(0).path),
      ObjC.unwrap($('~/.ssh').stringByExpandingTildeInPath)])"""
    paths = json.loads(sp.check_output(["osascript", "-l", "JavaScript", "-e", probe], env=env))
    check([Path(p).resolve() for p in paths] == [home, home, support.parent, home / ".ssh"], "Unsafe Foundation paths: " + repr(paths))
    protected = [".ssh", "Library/Application Support/muty", "Library/Keychains",
                 "Library/Preferences/" + original + ".plist"]
    filters = " ".join("(subpath " + json.dumps(str(Path.home() / p)) + ")" for p in protected)
    policy = "(version 1)(allow default)(deny network-outbound)(deny file-read* file-write* " + filters + ")"
    if port:
        policy += f'(allow network-outbound (remote tcp "localhost:{port}"))'
    args = ["sandbox-exec", "-p", policy, str(exe), "-checkUpdatesOnLaunch", "NO",
            "-startupAction", "none", "-sessionManagerPinned", "YES"]
    with (root / "app.log").open("w") as log:
        proc = sp.Popen(args, env=env, cwd=root, stdout=log, stderr=log, start_new_session=True)
    try:
        time.sleep(2)
        check(proc.poll() is None, "Launch failed: " + str(root / "app.log"))
        actual = sp.check_output(["ps", "-ww", "-p", str(proc.pid), "-o", "comm="], text=True).strip()
        check(actual == str(exe), "Unexpected executable: " + actual)
        values = sp.check_output(["ps", "eww", "-p", str(proc.pid), "-o", "command="], text=True).split()
        for key in ("HOME", "CFFIXED_USER_HOME"):
            check(key + "=" + str(home) in values, "Missing " + key)
        print(proc.pid, app, bundle, marker, info["CFBundleVersion"])
    except BaseException:
        if proc.poll() is None:
            proc.terminate()
        raise


if __name__ == "__main__":
    main()
