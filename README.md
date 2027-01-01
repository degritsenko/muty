# muty

Native SSH and SFTP client for macOS. No account or cloud service required.

**[Download](https://github.com/degritsenko/muty/releases/latest)** · [Installation](#installation) · [Changelog](CHANGELOG.md) · macOS 14+ · Apple silicon

![SSH terminal and SFTP browser side by side](docs/ssh-sftp-split.png)

## Features

- **Terminal** — Run SSH sessions and local shells side by side, with independent tab groups and search in each pane.
- **Session management** — Organize sessions into folders, pin favorites, reorder sessions and edit them in bulk.
- **SSH and authentication** — Use passwords, SSH keys, shared credentials or multi-factor authentication. Configure jump hosts, automatic reconnect, X11 forwarding and legacy SSH compatibility.
- **SSH tunnels** — Create local, remote and SOCKS5 tunnels. Start, stop or edit them while connected, or run a session without opening a shell.
- **SFTP and Files** — Browse remote servers, local folders and mounted SMB shares in two panes. Bookmark folders, queue transfers, preview and edit files, or use sudo over SFTP.
- **Button Bar** — Group frequent commands into sets. Choose a default set or assign a different one to each session.
- **Terminal appearance** — Choose a color scheme and preview highlighting rules for text, regular expressions and IP addresses.
- **Backup and import** — Create encrypted backups, choose which categories to restore and import sessions from SecureCRT or MobaXterm.

## Screenshots

![SSH terminal](docs/ssh-terminal.png)

![Two-pane local file manager](docs/files.png)

## Installation

1. Download the ZIP from the [latest GitHub release](https://github.com/degritsenko/muty/releases/latest).
2. Unzip it, move `muty.app` to **Applications** and open it.

muty is ad-hoc signed and has not been notarized by Apple. If macOS blocks the first launch, use **System Settings → Privacy & Security → Open Anyway** only if you trust the download. [Apple Support](https://support.apple.com/en-us/102445)

## Build from source

With [the build prerequisites](CONTRIBUTING.md#development) installed, run these commands from the repository root.

```sh
bash scripts/build-app.sh
open dist/muty.app
```

[Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Privacy](PRIVACY.md)

## License

Original code is licensed under [Apache-2.0](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md).
