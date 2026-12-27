# muty

Native SSH and SFTP client for macOS. Built with SwiftUI and SwiftTerm, powered by libssh. No account or cloud service required.

- SSH and local shell tabs with split panes and independent tab groups.
- Two-pane SFTP browser and local file manager with transfer queues, bookmarks and built-in text editing.
- Saved sessions, folder colors, search, shared credentials and encrypted backups.
- Terminal themes, keyword highlighting and configurable Button Bar with a two-pane set manager and per-session assignments through Bulk Edit.
- Jump hosts, port forwarding and tunnel-only sessions.
- SSH key plus password authentication, external private-key selection and SFTP sudo mode.
- Import sessions from SecureCRT and MobaXterm.

![SSH terminal and SFTP browser in split view](docs/ssh-sftp-split.png)

![SSH terminal](docs/ssh-terminal.png)

![Two-pane Files manager](docs/files.png)

## SSH sessions

Use **⌘⇧K** to find a saved session and **⌘⌥←** or **⌘⌥→** to switch between split panes. The terminal, SFTP and tunnels share one connection to the destination. The SSH and SFTP status bar shows total traffic and lets you manage tunnels. RTT measures the round trip to the destination over SSH and disappears if no reply is available. With a jump host, RTT covers both hops while traffic counters cover the TCP connection between your Mac and the jump host.

In Session Manager, choose **Arrange Tree → Manual Order** to reorder sessions and folders. Select multiple sessions with ⌘ or Shift, release the modifier and drag a selected row to move the group. Drag sessions to **Favorites** to keep them in their original folders and add shortcuts.

**Auto reconnect** retries an interrupted SSH connection once when the network is available. Changing only the jump host keeps the saved password for the target account.

muty supports passwords, private keys, key plus password and multi-round keyboard-interactive authentication, including PAM password changes and one-time codes. SSH agent authentication is unsupported.

Legacy SHA-1 and AES-CBC compatibility is enabled by default for older SSH devices, with modern algorithms preferred. Right-click the connection status bar to see negotiated algorithms and orange **Legacy** indicators.

## SSH keys and backups

In **Settings → SSH Keys**, use **Link Key File…** to reference an existing file or **Import Key Copy…** to keep an independent copy. Setting, changing or removing a passphrase rewrites the linked original or the imported copy. Back up the key separately before editing it. **Save Passphrase…** and **Forget Passphrase…** only affect the local vault.

**Back Up** requires a password and encrypts every new backup. Keep the password separately. Private keys are optional and excluded by default. External keys are restored as managed copies.

Backups include global settings and Syntax Highlighting rules. Restore global settings, Syntax Highlighting and Button Bars independently. These replacements are off by default. Turning off Sessions also deselects passwords, keys and bookmarks. You can enable them separately. Only available startup sessions open on the next launch.

## SFTP browser

Enable SFTP in an SSH session to open the two-pane SFTP browser. It shares the terminal’s SSH session, supports transfers, Finder drop, bookmarks, permissions, and remote file editing. The remote pane starts in the server’s home directory. The local pane can reuse the last folder from a saved session.

## Files

Two-pane local file manager with copy/move, built-in editing, and access to cloud folders and mounted SMB shares. Open with **⌘⇧L** or **New Files Tab**. Local bookmarks are shared with SFTP’s Local pane. Saved Files profiles support starting folders and autostart.

When moving between volumes, including mounted SMB shares, Files copies each item and checks the copy before removing the source. If cleanup stops partway through a folder, check both locations before retrying.

In **View**, choose **Swap Panes** (⇧⌘S) to exchange both panes, including their selection, sorting, filters and history. **Equalize Panes** (⇧⌘E) opens the active folder in the opposite pane. Use Back there to return to the previous folder. Neither command copies files.

If a local save fails because of permissions, Files can offer **Save as Administrator**. Review the destination before approving the macOS prompt.

## Files and SFTP shortcuts

Press **Space** to preview text, **⌘I** for properties or **⌘R** to refresh. Text previews show the first 5 MiB. Search covers only the displayed text. The built-in editor opens UTF-8 files up to 5 MiB. Use **View → Filter Names** (⌘F) to filter the current folder and **View → Show Hidden Files** (⇧⌘.) to toggle hidden items.

In both Files and SFTP, click a folder in the path bar to navigate, press **⌘⇧G** to type a path, use **Tab** to complete it or press **F2** to rename an item. Press Return to apply a rename or Escape to cancel. Clicking outside the name field also cancels the edit. Each pane shows the size of selected files and free space when available. Remote free space requires the `statvfs@openssh.com` extension.

## Host keys

muty stores trusted server keys separately from OpenSSH in `~/Library/Application Support/muty/known_hosts`.


**Settings → Host Keys** lists saved keys by line number. Only plain host names and keys are supported. A hashed name, host pattern, certificate authority, host certificate or revoked key in this file blocks all SSH connections. The error identifies the first affected line. Review the trust policy before making changes.

**Import from OpenSSH** reads `~/.ssh/known_hosts` without modifying it. If any entry is unsupported, the entire import is cancelled.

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
