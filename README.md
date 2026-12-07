# muty

Native SSH and SFTP client for macOS. Built with SwiftUI and SwiftTerm, powered by macOS OpenSSH. No account or cloud service required.

- SSH and local shell tabs with split panes and independent tab groups.
- Two-pane SFTP browser and Local Shell file manager with transfer queues, bookmarks and built-in text editing.
- Saved sessions, folder colors, search, shared credentials and encrypted backups.
- Terminal themes, keyword highlighting and configurable Button Bar with folder inheritance and per-session assignments through Bulk Edit.
- Jump hosts, port forwarding and tunnel-only sessions.
- SSH key plus password authentication, external private-key selection and SFTP sudo mode.
- Import sessions from SecureCRT and MobaXterm.

![SSH terminal and SFTP browser in split view](docs/ssh-sftp-split.png)

![SSH terminal](docs/ssh-terminal.png)

![Two-pane Files manager](docs/files.png)

## Download

muty requires Apple silicon (arm64) and macOS 14 or later. Download the app ZIP from the [latest GitHub release](https://github.com/degritsenko/muty/releases/latest), unzip it, and move `muty.app` to Applications.

The app is ad-hoc signed and has not been notarized. If macOS blocks the app and you trust the download, go to **System Settings → Privacy & Security → Open Anyway** after the first launch attempt and confirm. macOS saves an exception for muty. [Apple Support](https://support.apple.com/en-us/102445)

## Build from source

Requires macOS 14 or later and an Xcode toolchain with Swift 6.0 or later. Clone this repository and run the following commands from its root.

```sh
bash scripts/build-app.sh
open dist/muty.app
```

See [Contributing](CONTRIBUTING.md) for development and testing, [Security](SECURITY.md) for vulnerability reporting, and [Privacy](PRIVACY.md) for local data handling.

## SFTP browser

Enable SFTP in an SSH session to open the two-pane SFTP browser. It shares the SSH authentication and jump host, supports transfers, Finder drop, bookmarks, permissions, and remote file editing. On a new connection, both panes start in their respective home directories.

## Files

Files is muty's built-in two-pane local file manager, introduced in 0.9.8.

Save a Files profile in New Session to configure its starting folders and select it as the startup session. Restored tabs keep their last folders.

Use **Locations** in either Files pane to open iCloud Drive, Google Drive for desktop, and mounted disks including SMB shares. Browse and copy files to and from these locations when they are available on the Mac.

Press **⌘⇧L** or choose **New Files Tab** to open Files directly. Files opens as a dedicated tab with its own local file operations. Each Files tab browses two local directories. Click a pane or press Tab in its file table to select the source; F5 (Fn+F5 on some Macs) copies to the opposite pane after confirming its destination. Each pane remembers its directory independently. Copy/Paste uses the same transfer queue and conflict choices as F5, with the destination set to the pane receiving Paste. Local directory copies are normally staged before appearing under their final name. On volumes without exclusive rename, such as some SMB shares, new copies appear immediately and an interrupted copy may remain at the destination. Existing folders offer Skip, Keep Both or Cancel. Local copies preserve macOS metadata. Move · F6 (Fn+F6 on some Macs) moves selected items to the opposite pane after confirmation. Cut/Paste also moves items within the same volume; for other volumes, copy first and then move the originals to Trash. View/Edit uses the built-in local editor. Delete moves items to Trash, or permanently deletes them after confirmation on SMB shares.

Closing the Files tab ends its file operations. Both local panes access the filesystem directly. Double-click opens files with their default macOS application; Open With selects another application, and View/Edit uses the built-in editor.

When **Restore tabs on launch** is enabled, temporary Local Shell and Quick Connect tabs also return. Restoring Local Shell starts a new process; Quick Connect waits for an explicit reconnect. Workspace snapshots contain connection parameters without passwords.

## Host keys

muty stores trusted server keys separately from OpenSSH in `~/Library/Application Support/muty/known_hosts`.


Original code is licensed under [Apache-2.0](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md).
