# muty

Native SSH and SFTP client for macOS. Built with SwiftUI and SwiftTerm, powered by libssh. No account or cloud service required.

- SSH and local shell tabs with split panes and independent tab groups.
- Session Manager with folders, favorites, manual ordering and bulk editing.
- Jump hosts, port forwarding, X11 forwarding and automatic reconnect.
- Password, SSH key and multi-factor authentication, with legacy SSH compatibility.
- Two-pane SFTP browser and local file manager with support for mounted SMB shares, transfer queues and bookmarks.
- Built-in text editor, file previews and SFTP sudo mode.
- Terminal themes, syntax highlighting, advanced search and configurable Button Bars.
- Shared credentials and encrypted backups with selective restore.
- Session import from SecureCRT and MobaXterm.

![SSH terminal and SFTP browser in split view](docs/ssh-sftp-split.png)

![SSH terminal](docs/ssh-terminal.png)

![Two-pane Files manager](docs/files.png)

## Download

muty requires Apple silicon (arm64) and macOS 14 or later. Download the app ZIP from the [latest GitHub release](https://github.com/degritsenko/muty/releases/latest), unzip it, and move `muty.app` to Applications.

The app is ad-hoc signed and has not been notarized. If macOS blocks the app and you trust the download, go to **System Settings → Privacy & Security → Open Anyway** after the first launch attempt and confirm. macOS saves an exception for muty. [Apple Support](https://support.apple.com/en-us/102445)

## Build from source

Requires Apple silicon, macOS 14 or later, CMake on PATH, and an Xcode toolchain with Swift 6.0 or later. The build downloads the pinned libssh and OpenSSL source archives, checks their SHA-256 digests, and builds them for macOS 14. Homebrew libraries are not required. Clone this repository and run the following commands from its root.

```sh
bash scripts/build-app.sh
open dist/muty.app
```

See [Contributing](CONTRIBUTING.md) for development and testing, [Security](SECURITY.md) for vulnerability reporting, and [Privacy](PRIVACY.md) for local data handling.

Original code is licensed under [Apache-2.0](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md).
