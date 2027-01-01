# Changelog

## 1.4.0

### Added

- Choose **Set as Default** in **Manage Button Sets**. Sessions set to **Automatic** follow that choice. Backups preserve the default set.
- Drag to reorder button sets or several buttons at once. **Copy to Set** and **Move to Set** work on the whole selection.
- Duplicate a rule in **Active Tunnels** and edit it before starting the new tunnel.
- In **Settings → Credentials**, right-click a session to change or forget its saved password or open its settings.

### Fixed

- **Active Tunnels** checks changes before stopping a running tunnel. If saving fails, muty tries to restart the original tunnel. You can no longer remove the last rule in **Tunnels only** mode.
- If an SSH server rejects a saved password and still accepts password authentication, you can retry and save the replacement before switching to keyboard-interactive authentication.
- Dragging to select text in Vim no longer triggers Visual mode. Plain mouse drags now select text locally even when a terminal application captures the mouse.
- Short `psql` results displayed in `less` keep the preceding terminal output visible.
- SFTP sorts symbolic links to folders with other folders before displaying the list. Rows no longer jump as link targets are identified.
- Resizing Session Manager no longer starts a session or folder drag.
- **Temporary Tab Settings** and **Save as Session** now show the button set inherited by a new Local Shell tab.

### Changed

- **Active Tunnels** and session settings now share a tunnel editor. New rules suggest a listening port. In saved sessions, **Apply** saves and starts the tunnel. **Start** and **Stop** affect only the current connection.
- In Files and SFTP, opening a file or refreshing a folder keeps both panes in place. If the operation takes more than three seconds, progress appears in the pane’s status line.
- Temporary messages in Files and SFTP clear after three seconds. Hover over a message to keep it visible.
- Use ↑ and ↓ to switch sections in **Settings** and → and ← to move between the sidebar and the selected section. Tab, Shift+Tab and Escape work more consistently across dialogs.
- Scrollbars stay visible in Files, SFTP, Session Manager and settings lists.
- Redesigned the **Syntax Highlighting** rule manager with a compact table and a movable editor. Choose IPv4 or IPv6 as a match type and preview rules in your terminal colors.

## 1.3.1

### Added

- Export an SSH key pair from **Settings → SSH Keys**. The private key keeps its passphrase protection and the public key is saved alongside it as a `.pub` file.
- Scroll from `less` and `man` into terminal history without blank space or flickering.

### Fixed

- Pasting into Vim no longer inserts stray escape sequences when the paste dialog closes.
- Setting, changing or removing a passphrase now preserves the original SSH private key format.
- Escape now closes the SFTP Properties dialog regardless of keyboard focus.

### Changed

- **Restore Backup** now selects sessions as a group. It adds missing sessions, keeps existing ones and reports skipped sessions in the restore log.
- SFTP bookmarks restore with sessions. Local Files bookmarks restore automatically. **Global Settings** now includes Syntax Highlighting.
- SSH keys now use local copies. On upgrade, muty copies linked keys into its library. Passphrase changes apply only to the library copy. If a key is unavailable, restore the original file and restart muty or import a replacement.
- Redesigned **Host Keys** settings with a compact list grouped by host. Expand a host to inspect fingerprints. Remove individual keys or select a host to remove all its visible keys.
- Removing host keys no longer creates automatic backup files.
- Moving files between SFTP panes is faster. Both F6 and Cut/Paste show per-file progress while copying, checking the copy and removing the source.
- SFTP queues now clear when you close the tab or quit muty. Finish pending transfers before upgrading because queues saved by earlier versions cannot be resumed.
- **Locations** refreshes when you open the menu or return to muty.
- Press ⌘⌫ to delete remote files in SFTP.
- Tab now follows a consistent order in password and authentication dialogs.

## 1.3.0

### Added

- Choose which parts of a backup to restore, including sessions, passwords, SSH keys, bookmarks, Button Bars, settings and highlighting rules.
- Move files and folders between volumes, including SMB shares. Files verifies the copy before deleting the source.
- Enable **Auto reconnect** for interrupted SSH sessions.
- Reorder sessions and folders manually, move sessions together and drag them to Favorites.
- Customize terminal search, IPv6 highlighting, **Copy on select** and **Paste on right-click**.
- Press Tab to complete paths in SFTP.

### Fixed

- Changing a jump host preserves the destination password.
- Leaving a rename field no longer blocks Files or SFTP.
- Long restore summaries keep their buttons accessible.
- Improved scrolling and text selection in Vim, `less`, `screen` and `tmux`.

### Changed

- New backups require a password and use encrypted format v3. Private keys are excluded by default. External keys restore as copies managed by muty.
- SHA-1 and AES-CBC are enabled by default for older SSH devices. Connection details flag legacy algorithms.
- Edit UTF-8 files up to 5 MiB or preview the first 5 MiB of larger files. Both views support background search.
- Large SFTP transfers use less memory.
- Tunnel errors identify the process using a busy port when available.

## 1.2.0

### Added

- Preserve symbolic links when copying folders over SFTP on supported servers.
- Press Space in Files or SFTP to preview the first 256 KiB of text files, including files without extensions.
- Press ⌘I for local properties in SFTP.
- In Files, swap panes with ⇧⌘S or open the active folder on both sides with ⇧⌘E.
- Save protected local files with **Save as Administrator** in the Files editor.

### Fixed

- SFTP rechecks the target folder before accessing files through a symbolic link. **Keep Both** works when moving links to the same file.
- Local panes refresh correctly in split views and after a folder is recreated.
- SSH can connect without X11 forwarding when no local display is available.
- Terminal selections include the first character in either direction. Delayed output no longer marks viewed tabs as unread.
- Fixed selection in Active Tunnels and Host Keys and keyboard focus in the button editor.

### Changed

- Terminal highlighting runs in the background during heavy SSH output.
- Folder links appear with folders. Going up follows the path you used to enter the link.
- Files remembers paths per tab. Name filters and hidden-file controls moved to **View**.

## 1.1.0

### Added

- Manage passphrases in **Settings → SSH Keys**. Changes affect the original file for linked keys and only muty’s copy for imported keys.
- Save or forget passphrases in the vault and change saved session passwords in Session Settings.
- In Files and SFTP, click a folder in the path, press ⇧⌘G to enter a path or F2 to rename an item.
- See the combined size of selected files and available space in each pane. Remote free space requires server support.
- Manage tunnels from the status bar and view connection details in both SSH and SFTP.

### Fixed

- Idle sessions stay connected when the server ignores SSH keepalives.
- Saved Files sessions open their settings from the tab menu.

### Changed

- RTT measures the full SSH route through any jump host and disappears without a reply. Traffic counters still cover only the first hop.
- New backups use encryption by default and exclude private key files.
- SSH settings are grouped by connection, appearance and port forwarding. File properties show permissions in a grid.

## 1.0.0

Requires Apple silicon and macOS 14 or later. The ZIP contains an ad-hoc signed app without Apple notarization.

### Added

- Connect to servers that require keyboard-interactive password authentication.
- View TCP round-trip time, traffic and X11 status in the status bar. Right-click for negotiated algorithms. With a jump host, TCP metrics cover the first hop.
- Find saved sessions with ⇧⌘K and switch split panes with ⌥⌘← or ⌥⌘→.

### Fixed

- SSH retries password authentication if the server rejects keyboard-interactive authentication without prompting.
- Changing SFTP folders no longer interrupts transfers or previews. Disconnects report temporary uploads that could not be removed.

### Changed

- **Review Settings → Host Keys after importing OpenSSH keys.** Hashed names, patterns, certificates or revoked keys in muty’s `known_hosts` block all SSH connections in this version. Errors identify the line. Imports with unsupported entries are rejected in full.
- The terminal, SFTP and tunnels share one SSH session to the destination. A jump host uses a separate session.
- Reorder buttons and sets in **Manage Sets…** with the arrows or ⌥↑ and ⌥↓. General stays first. Dragging on the Button Bar no longer reorders buttons.

## 1.0.0-rc.4

### Added

- Start and stop logging from the session tab, check recording status and open the last log or reveal it in Finder.
- Move files and folders between local and remote SFTP panes with F6.
- Show or hide passwords in authentication, backup, restore and SecureCRT import dialogs.

### Fixed

- Cancelling an SFTP move keeps the saved copy once source cleanup starts. Cancelled transfers no longer return after reconnecting.
- SFTP distinguishes similar Unicode filenames during selection and deletion.
- Session logs retain the final output when SSH exits.
- Backups keep sessions and saved credentials in sync.

### Changed

- Session logs capture readable transcripts, including pager updates, without display highlighting.
- Edit multiline pastes and set a delay between lines even while connecting. Return confirms the paste.
- SFTP uses one **Remove** action for remote folders, with support for sudo requiring a terminal and an SFTP fallback if the SSH precheck fails.
- Track copied and moved files separately and collapse transfer details from the status bar.
- Copying sessions includes saved SSH passwords. Restore warns how many unselected sessions share a password before replacing it.

## 0.9.14

### Added

- View full session names and destinations in tab tooltips. Clear searches and file filters directly when no results match.

### Fixed

- Resizing split panes and opening background shells no longer trigger false unread indicators.
- Arrow navigation keeps file columns in place.
- Local filters remain accessible after SSH disconnects.

### Changed

- Files and SFTP mark the active pane and show errors and retry options beside affected transfers.
- Successful queues clear immediately. The result shows skipped files and cleanup warnings for four seconds.
- Import results distinguish partial success from completion.

## 0.9.13

### Added

- Manage Button Bar sets side by side and duplicate or move buttons between sets.
- Hover over sessions in Session Manager, Favorites or search results to see their destinations.

### Fixed

- Restore rejects ambiguous shared credentials and outdated selections. Excluded sessions no longer require credentials.
- Oversized updates leave the vault intact.
- Revoking saved authentication cancels pending SSH sign-ins.
- SFTP blocks new transfers during remote removal.
- Bulk Edit applies Button Bar assignments to open saved sessions.

### Changed

- The Button Bar is hidden by default. **General** replaces Default and applies unless a session has an explicit assignment. Sets no longer inherit from folders.

## 0.9.12

### Added

- Choose which saved sessions open at launch and in what order. This replaces reopening previous tabs.
- Share local bookmarks across Files and SFTP. Existing bookmark lists merge automatically.

### Fixed

- Switching startup modes preserves the session list. Clearing the active list opens an empty window.
- Terminal selection survives incoming output when mouse reporting is off. Long lines scroll fully in the paste preview.
- Going up in Files or SFTP selects the folder you just left. Files bookmarks survive restarts.

### Changed

- Create credentials in the **Shared** tab.
- Terminal settings now label the Option key preference **Use Option as Alt** and no longer offer a reset action.

## 0.9.11

### Added

- Preview the terminal theme a session will use, including global defaults and overrides.
- Move tabs between panes from the tab menu. Duplicate SSH and Local Shell tabs have numbered titles.

### Fixed

- Drop tabs anywhere in the destination pane or on its tab bar to choose their position.

## 0.9.10

### Added

- Verify encrypted SSH keys on import and optionally save passphrases in the vault during import or connection.
- Choose an installed monospaced font in Terminal settings.

### Fixed

- SSH reports rejected host keys in the terminal and warns about overly permissive private key files before connecting.
- File operations protect remote documents open in other tabs. ⌘I works across keyboard layouts.
- Files and SFTP restore focus and selection after folder navigation. Files bookmarks open in either pane.

### Changed

- SFTP starts in the local and remote home folders after restart or reconnect.
- Split layouts now support two panes, arranged horizontally or vertically.

## 0.9.9

### Added

- Open iCloud Drive, Google Drive for desktop and mounted SMB shares from **Locations**. Files refreshes both panes when files change outside muty.
- Set starting folders and hidden-file visibility in Files profiles. Folder copies show the current file.
- Press Return to enter a folder, Tab to switch panes and ⌘I for properties. Type a filename prefix in either SFTP pane to select a file.
- In Files, ⌘⌫ moves items to Trash or permanently deletes them on SMB after confirmation. Delete removes remote SFTP items.
- Split or merge panes from the tab bar.
- Preview terminal fonts and colors and reset terminal settings or highlighting rules.

### Fixed

- Copies to SMB shares protect existing files. Local copy errors identify the file and failed step.
- Files stays responsive while loading Locations. Cancelled transfers show cleanup progress and can be cleared.
- Disconnected SFTP panes show reconnect controls. Switching between terminal and file panes preserves split heights.
- Editor shortcuts work across keyboard layouts and search results stay highlighted.

### Changed

- Files asks before closing a tab. Pending iCloud downloads can be cancelled and time out if stalled.
- Local Shell tabs use the short hostname. Terminal highlighting defaults to a smaller rule set with optional extra rules.

## 0.9.8

### Added

- Open **Files**, a two-pane local file manager, with ⇧⌘L. Save starting folders in a profile or choose Files as your startup session.
- Copy with F5 or Copy/Paste. Pause, resume or cancel transfers. Copies preserve macOS metadata and symbolic links.
- Move with F6 or Cut/Paste. F6 supports replacing files, merging folders and applying conflict decisions to all matching items.
- Open files in macOS apps, edit text in muty, inspect properties and move items to Trash. Files protects open documents and warns before closing during transfers.

### Fixed

- Files refreshes both panes after moving items to Trash and returns to an existing parent if the current folder disappears.
- Copy, Cut and Paste follow keyboard focus across layouts.
- Interrupted SFTP transfers clean up temporary files and broken connections no longer crash muty.

### Changed

- Temporary Local Shell and Quick Connect tabs reopen at launch. Shells start fresh and SSH tabs wait for you to reconnect.

## 0.9.7

### Added

- Edit local text files in SFTP with checks for external changes.
- Press F5 to copy selected items to the opposite pane.

### Fixed

- Browse folders during transfers. Pasting into an occupied destination appends `_copy`, then `_copy_2` and so on.
- Open remote documents and their parent folders are protected from deletion, moves and renames. Returning to SFTP restores editor focus.
- Reconnected SFTP tabs show the correct status. Local Shell forwards Ctrl+C and allows up to five seconds for commands to exit.

### Changed

- Successful transfer queues clear automatically. Failed jobs remain available for retry.
- Reconnect SSH from a disconnected SFTP pane. The tunnel indicator appears only for active listeners.

## 0.9.6

### Fixed

- Manual update checks fetch the latest release even when a startup notification is pending.

### Changed

- Tunnel-only sessions show routes, listener status, errors and Start/Stop controls.

## 0.9.5

### Added

- Create and rename items directly in the SFTP list.
- SFTP sudo now works on servers that require a terminal.
- Scroll through local history on the alternate terminal screen using the mouse wheel or scrollbar.

### Fixed

- Reconnecting preserves tunnel choices.
- Saving a password keeps SSH Key + Password authentication enabled.
- Forgetting session passwords in bulk removes stale passwords and retains shared credentials.
- Local creation and rename operations prevent accidental replacement. Partial Trash operations refresh the list and report errors.
- Session log errors remain visible after a tab closes.

### Changed

- Browsing local folders and sorting or filtering SFTP listings is more responsive.

## 0.9.4

### Added

- Check for updates automatically at startup. Checks are enabled by default and can be disabled.
- Press ⌘F to search a terminal pane or filter the active SFTP list. Escape closes terminal search and keeps the query.
- Compare conflicting edits with a read-only server copy, save a local draft or confirm discarding changes before reloading.
- Track SFTP bytes transferred, speed and estimated time remaining.

### Fixed

- Saved tabs reopen in their last SSH or SFTP mode and retain SFTP paths. Reconnecting a background tab preserves keyboard focus.
- Button Bar choices survive tab duplication. Removing a set switches its sessions to Default.
- Narrow split panes keep tabs accessible. Narrow editor windows keep conflict actions available.

## 0.9.3

### Added

- Check for stable updates from the app menu and open GitHub Releases to download and install them manually.

## 0.9.2

### Added

- Browse history, go back or forward and filter filenames independently in each SFTP pane.

### Fixed

- SFTP recognizes root sessions and disables redundant sudo switching.
- Tunnel changes persist in saved sessions. Temporary tunnel edits survive reconnects, and **Saved** reflects the session rule even when the tunnel is stopped.
- Temporary tabs retain Button Bar settings after restart.

## 0.9.1

### Added

- Choose a saved jump host and enable trusted X11 forwarding in Quick Connect. Search or browse sessions when selecting a jump host.

### Fixed

- Restoring passwords checks the jump host route. Backups preserve per-session Button Bars and enforce the same size limits on save and restore.
- Changing library keys in Bulk Edit preserves SSH Key + Password and saved credentials. X11 options appear for password authentication.
- SFTP rechecks items before deletion and asks before retrying transfers with different privileges.
- Temporary tabs retain names and Button Bars across restarts. Split panes support keyboard navigation and VoiceOver resizing.

### Changed

- Bulk Edit uses library keys. Restore lists sessions that need external keys reassigned.
- The remote editor warns about metadata loss.
- Invalid UTF-8 filenames no longer hide other SFTP entries.

## 0.9.0

### Added

- Switch SFTP to root with sudo using a password or NOPASSWD.
- Enable trusted X11 forwarding, including through a jump host.
- Authenticate with an SSH key followed by a password.
- Assign external key files in Bulk Edit.
- Choose session icons that survive copying and backup.

### Fixed

- SFTP remembers column widths separately for each pane and shows full filenames on hover.
- Saved sessions retain Button Bar selections. New Local Shell tabs remember the last selection.
- Quick Connect and Session Settings open the external key picker. Quick Connect selects the only available shared credential after unlock.

### Changed

- Backup settings clarify that the backup password can differ from the vault password.

## 0.8.5

### Fixed

- Restored tabs retain their Button Bar selections, including Default and inherited folder settings.

### Changed

- The terminal scrollbar stays visible regardless of macOS scrollbar preferences.

## 0.8.4

### Added

- Assign Button Bar sets through Bulk Edit, including folder inheritance and an explicit Default option. See how many sessions will change.
- SSH warns when the server rejects a password and asks again.

### Fixed

- Cancelling SSH authentication dismisses the password prompt on the first attempt.
- Completed transfers alone no longer trigger SFTP recovery.
- Quick Connect focuses a missing username.

### Changed

- Enter terminal font size and scrollback limits numerically. Adjust font size one point at a time.

## 0.8.3

### Added

- Open a selected HTTP or HTTPS address from the terminal context menu.

### Fixed

- Slow log storage no longer stalls the interface.
- SFTP cleans up temporary uploads before disconnecting.

### Changed

- Automatic URL and file-path detection is disabled to prevent terminal freezes. ⌘-click still opens explicit OSC 8 links.

## 0.8.2

### Added

- Recover an SFTP queue from any tab using the same profile and route. Restart interrupted files from the beginning or start waiting transfers separately.
- Choose **Empty Pane** when splitting a window with multiple tabs.

### Fixed

- Retry source removal after an interrupted SFTP move. muty verifies the saved copy first and cleans up temporary uploads before quitting.
- Quick Connect rejects usernames that conflict with the selected shared credential.

## 0.8.1

### Fixed

- Button Bar commands run only in a ready terminal. After a pause, queued commands stop if the target terminal is no longer active.
- Folder-based button sets work again and deleting a button requires confirmation.
- Quick Connect opens the private key picker.

## 0.8.0

### Added

- Use ⌘C, ⌘X and ⌘V in either SFTP pane. Paste beside the original to create a uniquely named copy.
- Delete non-empty remote folders recursively with progress and cancellation.
- A blue session indicator marks unread terminal output in background tabs.

### Fixed

- SFTP rechecks parent folders before deletion and sources before move cleanup. Interrupted moves identify the saved copy and remaining source.
- Editing temporary tabs preserves shared credentials and jump hosts. Credential and forwarding changes require confirmation before restart.
- Resizing panes no longer triggers false activity indicators.
- Master password fields allow keyboard layout switching.

### Changed

- SFTP confirms cross-pane transfers and shows progress. Remote copies run on the server when supported and otherwise transfer through your Mac.
- Preview and duplicate highlighting rules, validate regular expressions and confirm deletion.
- Choose startup sessions from a searchable folder tree.
- **Save as Session** creates a profile while leaving the current tab temporary.

## 0.7.12

### Added

- Open saved sessions or move existing tabs into split panes. Split a single session or return from three or four panes to two.
- Move multiple sessions to a folder.
- Double-click remote files to edit them and view owner and group names when available.

### Fixed

- SFTP no longer sets permissions to 0000 when the server omits the file mode.
- Backup key selection applies only to selected sessions.
- Failed profile or password changes preserve tab authentication after rollback. Thanks to @zurkiryy for PR #8.

## 0.7.11

### Added

- Drag tabs between independent pane groups and restore saved groups after relaunch. Choose **Two Left + Right** from the Window menu.
- Save paired local and remote SFTP bookmarks.
- Search saved sessions by folder path.
- Remember each tab’s Button Bar and send Ctrl+C with `\x03`.

### Fixed

- Closing the last Local Shell tab no longer crashes muty.
- Ctrl+Tab and Ctrl+Shift+Tab cycle through visible panes.
- Saving and restoring sessions preserves folder colors, including local colors for folders missing from a backup. Thanks to @zurkiryy for PRs #6 and #7.

## 0.7.10

### Added

- Choose from 16 terminal color schemes and override the global theme per session. Backups preserve overrides. Thanks to @zurkiryy for PR #3.
- Assign colors and themes in Bulk Edit. Nested folders inherit the nearest parent color unless overridden.
- Forget saved session passwords in Bulk Edit with confirmation and shared credential unlinking.
- Edit settings from saved or temporary tabs. Appearance changes apply immediately and temporary sessions reconnect after connection changes.
- Inspect SFTP properties and edit Unix permissions.

### Fixed

- Restarting temporary sessions preserves split layouts.
- Appearance changes in Bulk Edit no longer interrupt authentication.

### Changed

- Thanks to @zurkiryy for the SFTP transfer queue improvements in PR #4.

## 0.7.9

### Added

- Pause and resume an active SFTP transfer.
- Pin Session Manager as a persistent sidebar. Search startup sessions and choose a fallback window, Local Shell or Quick Connect.
- Reveal the master password during setup, unlock or changes. Disable it from a dedicated menu action.
- Review and copy backup and restore logs.

### Fixed

- Restore previews identify which sessions, folders and passwords will be added, replaced or kept.
- SFTP distinguishes paused and cancelled transfers and lets you retry failed jobs after cancellation.
- Quick Connect shows the username supplied by shared credentials.

### Changed

- Session Manager expands matching folders in search results.
- Quick Connect starts with an empty username.
- SFTP always shows hidden files and lets you hide the transfer list during copies.
- Remote editor and viewer titles include the server name.
- Backup filenames include the local date in `dd-MM-yyyy` format.

## 0.7.8

### Added

- Press ⌘1–9 to select one of the first nine numbered tabs.

### Fixed

- Selected tabs scroll into view.
- SSH sessions show **Disconnected** on exit and retain specific error messages.

### Changed

- Cycle through tabs with Ctrl+Tab and Ctrl+Shift+Tab.
- Completed SFTP transfers collapse to a summary. Failures expand the queue automatically.
- Quick Connect groups library keys and external files in one menu and offers password prompts or shared credentials.

## 0.7.7

### Added

- Highlight terminal output with literal or regular expression rules. Existing rules migrate automatically. Toggle highlighting with ⇧⌘H. Thanks to @zurkiryy for [PR #1](https://github.com/degritsenko/muty/pull/1).
- Toggle **View → Status Bar** to see connection state, destination, SSH cipher and jump host.
- Choose an external private key in Quick Connect without importing it. muty checks file permissions before connecting.

### Fixed

- Slow highlighting expressions are interrupted to keep the terminal responsive.

### Changed

- Find Settings in **File** and switch between SSH and SFTP in the session tab row.

## 0.7.6

### Added

- Search saved sessions by name or host in the toolbar. Select a suggestion with the arrow keys and press Return to connect.

### Fixed

- Escape closes remote editor and viewer tabs and still prompts for unsaved changes.
- Session Manager and toolbar searches exclude folder names and hide empty suggestions.

## 0.7.5

### Added

- Edit remote text files in tabs within one window per SFTP session. Long lines wrap and Tab inserts spaces in YAML files.

### Changed

- Settings opens in a resizable dialog that closes with Escape.

## 0.7.4

### Added

- SSH sessions and jump hosts use `~/Library/Application Support/muty/known_hosts`. SFTP reuses the verified SSH connection.
- Import from `~/.ssh/known_hosts` without changing the source. Imports skip duplicates and preserve hashed names, certificate authority markers and revoked keys.
- Search credentials by name, username or host and reveal passwords after unlocking the vault. Passwords hide after 15 seconds or when selection, focus or vault state changes.

### Changed

- Removing host keys affects only muty’s file and creates a backup.
- Credential details show which usernames come from shared credentials and whether a password is saved.

## 0.7.2

### Fixed

- Disabling the master password requires confirmation.
- Password Storage follows a consistent keyboard focus order.
- Intentional disconnects no longer show authentication errors. Password retry remains in the tab menu.

## 0.7.1

### Fixed

- ⌘W and **File → Close Tab** close the selected session tab.

## 0.7.0

### Added

- Initial public source release with native SSH and SFTP, split panes, tunnels, remote editing, transfer queues, highlighting and button sets.
- Manage sessions and credentials, import SecureCRT sessions and back up or restore your configuration.
