# Changelog

## 1.3.0

### Added

- Drag sessions and folders into place with **Arrange Tree → Manual Order**. Switch to **Sort by Name** and back without losing your custom order.
- Encrypted backups now include global settings, Syntax Highlighting rules and SFTP bookmarks. You can also include SSH private keys, which are excluded by default.
- Restore selected sessions, passwords, SSH keys, bookmarks, Button Bars, global settings and Syntax Highlighting independently.
- Enable **Auto reconnect** to reconnect dropped SSH sessions automatically.
- Connect to older SSH devices with legacy SHA-1 and AES-CBC compatibility enabled by default, while preferring modern algorithms. Connection details mark negotiated legacy algorithms in orange.
- Use Tab to complete paths in SFTP.
- Enable **Copy on select** and **Paste on right-click** independently in terminal settings.
- Search with **Match Case**, **Whole Words** or **Regular Expression**.
- Highlight IPv6 addresses, whole words and regular expression matches in terminal output.

### Fixed

- Closing Local Shell tabs no longer leaves child processes running.
- Improved scrollback and selection when switching between the shell and full-screen programs such as Vim, less, screen and tmux.
- Restoring selected sessions preserves unrelated folders.

### Changed

- Updated SwiftTerm to 1.99.6 and improved Metal rendering, terminal search and output highlighting.
- Reduced memory use during large SFTP transfers.
- New backups use encrypted format v3 and require a password. External SSH keys are restored as managed copies.

## 1.2.0

### Added

- Copy folders containing symbolic links over SFTP while preserving the links on supported servers.
- In Files, use **View → Swap Panes** (⇧⌘S) to exchange panes or **Equalize Panes** (⇧⌘E) to open the active folder on both sides.
- Save protected local files from the Files editor with **Save as Administrator**.
- Press Space in Files or SFTP to preview text, including extensionless files and configuration files. Large text previews show the first 256 KiB.
- Open file and folder properties in the local pane of an SFTP session with ⌘I.

### Fixed

- Check that a remote symbolic link still points to the same folder before downloading, previewing, inspecting or editing files through it.
- Keep local panes up to date in split views and after a watched folder is renamed and recreated.
- Offer **Keep Both** when moving links that point to the same file.
- Allow SSH connections to start without X11 forwarding when no local display is available.
- Include the character where a terminal drag starts in either direction and trim blank space at the edges of single-line selections.
- Prevent delayed terminal output from marking a tab as unread after you have viewed it.
- Fix selection in Active Tunnels and Host Keys and focus in the button editor.

### Changed

- Process terminal highlighting in the background and limit outstanding SSH output while the terminal catches up.
- Group links to folders with folders and keep the path used to enter them when navigating back up.
- Clean up empty transfer queue databases when they close.
- Return to open editors from the bottom of the left pane without shifting the file list.
- Keep Files paths with their tab and avoid creating persistent path preferences for temporary connections.
- Move name filtering and hidden-file controls to the View menu. Hide session controls on the start screen.

## 1.1.0

### Added

- Set, change or remove a private key passphrase in **Settings → SSH Keys**. For linked keys, this edits the original file. For imported keys, only the copy in muty changes.
- Save or forget a key passphrase in the local vault. Change a saved session password from Session Settings.
- Navigate SFTP and Files paths by clicking folder names. Press ⌘⇧G to enter a path or F2 to rename the selected item.
- See the combined size of selected files and available disk space in each pane. Remote free space requires server support.
- Manage tunnels from the status bar and keep connection details visible when switching between SSH and SFTP.

### Fixed

- Keep idle sessions open when a server silently ignores SSH keepalive requests.
- Open Saved Session Settings from the tab menu of a saved Files session.
- Show host key removal feedback in Settings without duplicating it in the main window.

### Changed

- RTT measures the SSH round trip to the destination, including any jump host. The status bar hides RTT when no reply is available. Traffic counters still measure the TCP connection to the first hop.
- New backups default to encryption. Private key files remain excluded.
- Group SSH profile settings under Connection, Appearance and Port Forwarding. Local Shell and Files use compact single-page forms.
- Use consistent controls across Quick Connect, Manage Button Sets, bulk editing, imports and backups. File properties now show permissions in a grid.

## 1.0.0

### Added

- Press ⌘⇧K to find a saved session. Use ⌘⌥← and ⌘⌥→ to switch focus between split panes.
- See TCP round-trip time, total traffic and X11 forwarding status in the terminal status bar. Right-click for connection details and negotiated algorithms. With a jump host, TCP metrics describe the connection to the jump host.
- Added support for servers that require keyboard-interactive password authentication.

### Fixed

- Cancel superseded SFTP directory requests without interrupting active transfers or file previews.
- Limit how long disconnect waits for temporary upload cleanup. Report files that could not be removed, including after switching SFTP privileges.
- Retry password authentication when a server offers keyboard-interactive but rejects it without asking for a password.
- Release SSH transport resources when a disconnected tab stays open.

### Changed

- muty now uses bundled libssh for SSH, SFTP channels, forwarding and SSH key handling. The terminal, SFTP and tunnels share one SSH session to the destination. A jump host uses a separate session.
- Review **Settings → Host Keys** if you imported OpenSSH keys. Hashed names, patterns, certificates and revoked keys in muty's known_hosts file block all SSH connections. Errors identify the line and reason. Imports containing unsupported entries are rejected in full.
- Update file panes independently and simplify SFTP controls.
- Reorder buttons and sets in **Manage Sets…** with the arrow controls or ⌥↑ and ⌥↓. General stays first, and its buttons can be reordered. Dragging on the Button Bar no longer changes the order.
- Preview button colors and commands in the resizable manager. On the Button Bar, command previews appear after 800 ms and disappear on press.

Requires Apple silicon and macOS 14 or later. The ZIP contains an ad-hoc signed app without Apple notarization.

## 1.0.0-rc.4

### Added

- Start and stop session logging from the session tab. Open the last log or reveal it in Finder from the same menu.
- Show a recording indicator in the tab and the log name, duration, and size in its tooltip. Show when the log is being saved and offer to open it once it is ready.
- Move files and folders between local and remote SFTP panes with the Move button or F6.
- Show or hide passwords in backup and restore, shared credentials, SSH and key authentication, SFTP sudo, and SecureCRT import dialogs.

### Fixed

- Preserve the end of the session log when SSH exits.
- Clean up temporary SFTP uploads after cancelling a move or transfer. Keep the saved destination copy if the move has already reached source cleanup.
- Keep cancelled transfers out of the recovered queue after reconnecting.
- Preserve distinct Unicode filenames when selecting and deleting remote items.
- Export sessions and saved credentials from a consistent backup snapshot.

### Changed

- Reworked multiline terminal paste. The confirmation opens with Paste focused, so Return confirms immediately. The editable preview and optional delay between lines also apply while SSH is connecting.
- Reworked session logs as readable terminal transcripts. The recorder handles screen updates from pagers such as `less` and keeps the original terminal output independent of display highlighting.
- Use one Remove action for remote folders. It removes folders on the server when SSH execution is available, including sudo configurations that require a TTY, with SFTP as the fallback when the preliminary check fails.
- Show running file counts when copying folders in Files and separate copied and moved counts during SFTP moves. Show the final moved count when the operation completes.
- Label Copy and Move with F5 and F6 in Files and SFTP, and keep the labels visible when a pane gets narrow.
- Collapse transfer details or dismiss the finished transfer status directly from the status bar.
- Copy saved SSH passwords with copied sessions. Show a brief result after pasting sessions or folders in Session Manager.
- Show how many sessions outside the restore selection will be affected before replacing a shared credential password.
- Simplify the remote Remove confirmation to the selected names and confirmation buttons.

## 0.9.14

### Added

- Use native search fields in Session Manager, Credentials, and Host Keys.
- Show clear actions when session searches or file filters return no matches.
- Show full session names and endpoints in tab tooltips.

### Fixed

- Prevent horizontal column shifts during arrow navigation in Files and SFTP.
- Preserve hidden terminal sizes when resizing split panes to prevent prompt redraws from triggering unread-output indicators.
- Keep background local shells from showing unread output before their first display.
- Keep the local file filter's empty state available after an SSH disconnect.
- Reuse session search results for the tree and empty-state message.

### Changed

- Standardize settings headings, spacing, and action bars across Session Manager, Button Sets, and Port Forwarding.
- Reorganize the session editor, align fields, and show validation messages above Save and Cancel.
- Separate navigation from file actions in Files and SFTP and mark the active pane.
- Distinguish the active split tab from the selected tab in the other pane, enlarge tab close targets, and simplify the merge-panes icon.
- Distinguish import progress, success, and partial results.
- Show transfer errors beneath their files and label retry actions for failed and cancelled transfers.
- Clear successful transfer queues immediately and show the result for four seconds after temporary-file cleanup, including skipped items and cleanup warnings.

## 0.9.13

### Added

- Manage Button Bar sets and buttons in a two-pane window, with duplicate and move actions for buttons.
- Show session endpoints in native tooltips in the session manager, favorites, and search results.

### Fixed

- Cancel pending SSH authentication when stored authentication is revoked, and discard late passphrase responses.
- Prevent SFTP transfers from starting while remote removal is in progress.
- Apply Button Bar assignments from Bulk Edit to open saved sessions.
- Reject ambiguous shared-credential mappings during backup restore and preserve the vault when an update would exceed its readable size limit.
- Restore selected sessions without requiring credentials used only by excluded sessions; avoid rewriting an unchanged vault and reject stale restore plans.
- Center Password Storage relative to its owner window.
- Keep Files and SFTP columns within their intended widths and handle arrow navigation, including Command-Up and Command-Down.
- Stabilize session-tree scrollbar layout to mitigate a reported AttributeGraph crash; the isolated crash has not been reproduced.

### Changed

- Hide the Button Bar by default and rename the built-in Default set to General.
- Use General unless another set is explicitly selected for a session or assigned through Bulk Edit; remove folder inheritance and starter-set creation.
- Open Button Sets and New/Edit Button in separate modal windows, with immediate row selection and double-click editing.
- Remove the extra session-color dot from tabs while retaining connection status.

## 0.9.12

### Added

- Choose multiple saved sessions to open at launch and set their order.
- Share local folder bookmarks across Files profiles, temporary Files tabs, and the Local pane of every SFTP browser.

### Fixed

- Preserve terminal text selection while output is streaming when mouse reporting is disabled.
- Increase terminal search match contrast with a bright background and dark text.
- Allow horizontal scrolling to the end of long lines in the multi-line paste dialog.
- Prevent overscroll when content fits in Files, SFTP, settings, tab and button bars, and dialogs.
- Select the folder just exited when navigating to its parent in Files and SFTP.
- Give saved SSH and Local Shell session settings more vertical space by default.
- Preserve the startup session list when switching launch modes and use an empty window when the active list is cleared.
- Correct nested folder indentation in the startup session picker and avoid its native outline-view update path.
- Keep scroll indicators visible while scrolling is available, scoped to the target viewport, and use compact indicators on both axes throughout the app.
- Preserve Files bookmarks across restarts and merge older local bookmark collections into the shared collection.
- Prefill new SFTP bookmark names from the current folder.

### Changed

- Replace previous-tab restoration with an explicit startup session list.
- Order Credentials tabs as All, Sessions, Shared and show credential creation only in Shared.
- Rename the terminal Option key setting to "Use Option as Alt" and remove the terminal settings reset action.
- Share the folder tree and search UI between startup session selection and Open Saved Session in split panes.

## 0.9.11

### Added

- Preview the effective terminal theme in session settings, including inherited global themes and session overrides.
- Distinguish duplicate SSH and Local Shell tabs with numbered titles.
- Move open tabs directly between split panes from the tab context menu.

### Fixed

- Make the entire target split pane accept dragged tabs, while preserving tab ordering when dropping on its tab bar.

### Changed

- Share the terminal theme preview between global Terminal settings and session settings.

## 0.9.10

### Added

- Verify encrypted SSH keys on import and optionally save their passphrases in the vault during import or connection.
- Choose from installed monospaced fonts in Terminal settings.

### Fixed

- Stop the SSH master before removing its control socket and show transport diagnostics, including rejected host keys, in the terminal.
- Cancel SSH key verification and retain a retryable deletion record while cleaning up keys and saved passphrases.
- Report overly permissive private-key permissions before connecting.
- Protect remote documents open in other tabs from conflicting file operations and handle Command-I independently of keyboard layout.
- Restore file-list focus and selection after folder navigation in Files and the SFTP browser. Keep the parent row selected during background refreshes in Files.
- Open Files bookmarks in either pane and use the current folder name as the default for new bookmarks.

### Changed

- Start the SFTP browser in the remote user's home directory and the local home directory after restart or reconnect.
- Keep two-pane horizontal and vertical splits as the supported split layouts.
- Keep dragged tabs aligned with the tab strip and highlight the grabbed tab.
- Disable presentation animations for app windows and dialogs.
- Fit Quick Connect without an internal scrollbar.

## 0.9.9

### Added

- Browse iCloud Drive and Google Drive for desktop in Files and copy files to and from them. Open either provider from Locations when it is available on the Mac.
- Open mounted SMB (Samba) shares from Locations and copy files to and from them. Locations refreshes when a share is mounted or unmounted.
- Files refreshes both panes when files are created, removed, or renamed outside muty, preserving the selection of remaining files.
- Press Return to enter a selected folder, including the parent directory, in Files or SFTP. Both SFTP panes also support selecting files by typing a name prefix.
- Show the current file while copying a folder in Files.
- Show or hide dotfiles in both Files panes with the Show Hidden Files toggle.
- Configure hidden file visibility in saved Files profiles and remember the last selection for each profile and for temporary Files tabs.
- Use Command-Delete in Files to move selected items to Trash, or permanently delete them on SMB after confirmation. Use Delete to remove selected remote SFTP items and Command-I to open Properties in Files or remote SFTP.
- Delete files and folders permanently in Files after confirmation, including on SMB shares without a Trash folder.
- Choose starting folders in saved Files profiles and open profile settings from a Files tab.
- Preview terminal fonts and color schemes in Settings and restore terminal settings or output highlight rules to their defaults.
- Open a split from the tab bar and return all tabs to one pane with a single control. Empty panes offer direct actions for saved sessions, open tabs, and Local Shell.

### Fixed

- Support copying to SMB volumes without exclusive rename, with protection against overwriting existing names.
- Keep Files responsive while reading the Locations list and bound the wait for blocked file operations on quit.
- Show cancelled transfers without a Swift cancellation error. Display cancellation and cleanup status, disable unavailable actions, and allow clearing interrupted transfers.
- Identify the failing step, file, and system error when a local copy fails.
- Remove the SFTP-specific ownership hint from Files Properties and correct the local editor warning about preserved ACLs and extended attributes.
- Show the SFTP reconnect screen when returning to a disconnected SFTP pane.
- Keep split pane heights stable when switching focus between terminal and file browser, and show session status in split panes.
- Make editor shortcuts independent of keyboard layout and keep search matches highlighted while searching.
- Enable file commands in the Edit menu when a file pane is focused.

### Changed

- Show owner and group names in Files Properties, falling back to numeric IDs when names are unavailable.
- Use the short hostname without its domain for the default Local Shell tab name.
- Wait for iCloud downloads with cancellation and a timeout before reading files.
- Confirm before closing a Files tab. Use Tab to switch between file panes in Files and SFTP.
- Use a concise default set of terminal output highlight rules, with valid IPv4 addresses and an optional expanded set.

## 0.9.8

### Added

- **Files**, a new built-in two-pane local file manager. Open it with Command-Shift-L or save a Files profile with starting folders and select it as the startup session. Files tabs restore their names and folders on restart. Duplicated tabs have independent navigation history and transfer queues.
- Copy between local panes with F5 or Copy/Paste. Both use the same transfer queue with progress, Pause/Resume, cancellation, and conflict choices. Local copies preserve macOS metadata, including creation dates, and stage directories before they appear at the destination.
- Move between panes with F6 or Cut/Paste. F6 can replace an existing file or merge folders, apply a choice to all matching conflicts, and report items already moved if the operation stops partway through.
- Open files with their default macOS app or Open With, view and edit text in muty's built-in editor, inspect Properties in either pane, find a file by typing its name prefix, and move items to Trash. Files copies symbolic links as links and can open or edit their targets.
- Warn before closing a Files tab or quitting during an active operation. Protect documents open in the built-in editor across tabs, including after the originating tab closes, and recheck before replacement.

### Fixed

- Refresh both Files panes after moving items to Trash and return to the nearest existing parent when a displayed directory is removed.
- Route Copy, Cut, and Paste to the focused file or session table regardless of keyboard layout.
- Clean up staging files after interrupted SFTP transfers and handle broken SFTP pipes without terminating muty.

### Changed

- Restore temporary Local Shell and Quick Connect tabs on restart. Local shells start fresh and SSH tabs wait for an explicit reconnect.

## 0.9.7

### Added

- View and edit Local-panel text files in the built-in editor, with atomic saves, external-change checks and protection for open documents.
- Add F5 to copy selected items from the active SFTP pane to the opposite pane, with destination confirmation and the shortcut shown on the Copy buttons.

### Fixed

- Allow directory navigation during copying and refresh Local/Remote listings while files arrive, without interrupting the transfer.
- Append `_copy` after the complete file or folder name when pasting into an occupied destination, using `_copy_2` for subsequent copies.
- Protect open remote documents and their parent folders from deletion, moves and renames until the editor is closed.
- Restore the remote editor window and text focus when returning to its SFTP tab or switching from SSH to SFTP, and provide an Open Editors button.
- Update the Disconnect toolbar button immediately when the selected connection starts, stops or reconnects.
- Keep visible SFTP sessions green after reconnect; mark new terminal output only for background sessions.
- Send Ctrl+C through the Local Shell terminal and allow up to five seconds for foreground command cleanup before closing the shell.

### Changed

- Keep transfers compact with direction, progress, Pause/Cancel and expandable details; link open-document warnings directly to the affected editor.
- Offer a matching Reconnect SSH button in the closed SFTP connection view.
- Show the tunnel indicator only while at least one forwarding listener is active.
- Automatically clear a successful transfer queue and remove completed/cancelled history when starting a new copy batch; keep unsuccessful jobs available for retry.

## 0.9.6

### Fixed

- Allow manual update checks while a startup notification is waiting for the application to become available, discarding the pending result and requesting the latest release again.

### Changed

- Show tunnel-only routes, listener states and forwarding errors directly in the session, with Start/Stop controls.

## 0.9.5

### Added

- Create files and folders and rename items directly in the SFTP table, with inline errors and selection of the resulting item.
- Support SFTP sudo on servers requiring a terminal through an automatic PTY fallback.
- Retain local scrollback in the alternate terminal screen, with mouse-wheel scrolling and a scrollbar.

### Fixed

- Wait for previous SSH and SFTP cleanup before reconnecting and preserve runtime tunnel start/stop choices.
- Preserve SSH key plus password authentication when remembering a password.
- Keep remote editor Save dialogs consistent when the connection closes.
- Report session log finalization errors after a tab closes and collect cleanup failures during application shutdown.
- Remove stale per-session passwords during bulk forget while retaining shared credentials.
- Refresh the local file list after partially successful Trash operations and preserve the error.
- Explain filename conflicts and prevent replacement during local file creation and rename.
- Keep SFTP controls accessible in narrow panels and preserve keyboard focus during inline editing.

### Changed

- Read local directories outside the main thread and discard stale navigation results.
- Cache SFTP sorting and filtering results to reduce repeated work.

## 0.9.4

### Added

- Mark the active button set and shorten long command tooltips.
- Check for updates at startup by default, with an option to disable; notify only when a newer release is available.
- Search within each terminal pane using the tab bar search button or Command-F; close with Escape while keeping the query.
- Focus the active SFTP filename filter with Command-F and show filtered and selected item counts.
- Compare remote editor conflicts with a read-only server snapshot, save drafts locally, or reload from the server after confirming discarded changes.
- Show SFTP queue byte totals, transfer rate and estimated remaining time when sufficient progress data is available.

### Fixed

- Preserve explicit Button Bar choices and duplicated temporary tab selections; switch references to Default when removing a set.
- Restore saved tabs in their last SSH or SFTP mode, including after reconnect; retain the previous SFTP directories.
- Show SFTP connection and reconnect screens without briefly displaying the terminal; support Enter to reconnect.
- Keep tabs accessible in narrow split panels with scroll arrows and automatic positioning of the selected tab.
- Register the resize cursor on the SFTP Local/Remote divider and suppress the oversized focus effect on workspace dividers.
- Preserve the active input focus when a background SFTP tab reconnects.
- Keep conflict actions usable in narrow editor windows and update transfer totals from actual progress.
- Move focus from button name to command with Tab in the Button Bar editor.

### Changed

- Move Bookmarks to an icon beside Remote Copy, removing the separate header row.
- Use “Latest version” in the update check result.

## 0.9.3

### Added

- Check for stable updates from the app menu and open GitHub Releases for manual download and installation.

## 0.9.2

### Added

- Select paths from SFTP directory history and filter filenames independently in Local and Remote panels.
- Navigate back and forward through separate Local and Remote SFTP directory histories.

### Fixed

- Avoid repeating unchanged SSH status updates and hide inactive terminal views while continuing to process their output.
- Disable redundant sudo switching for SSH sessions logged in as root and record root privileges in their transfer queues.
- Keep temporary tab Button Bar settings consistent across the panel, settings editor and restart. Retain temporary tunnel edits across reconnect and clarify when tab changes are saved or applied.
- Remove tunnels from active connections and persist tunnel additions, edits and removals to saved sessions.
- Show Saved when a tunnel matches its saved session rule, independently of whether it is currently running.

## 0.9.1

### Added

- Choose a saved SSH session as a Jump Host in Quick Connect. Browse folders or search for a session in Quick Connect and Session Settings.

- Enable trusted X11 forwarding for temporary SSH sessions in Quick Connect.

### Fixed

- Avoid replaying SSH startup diagnostics after a successful session exit.

- Clarify X11 availability, identify selected Jump Hosts by folder, and avoid duplicate SFTP cleanup on quit.

- Show the X11 forwarding option for password-authenticated SSH sessions.

- Keep SSH Key + Password and its saved credentials when changing library keys in Bulk Edit.
- Check the Jump Host route before restoring passwords to existing sessions and preserve per-session Button Bar settings in backups.
- Recheck the selected remote item before deleting it. Confirm privilege changes before retrying SFTP transfers.
- Update the SFTP sudo button when editors or transfers finish, show progress during slow switches, and clean up staged files before releasing the previous channel.
- Keep Quick Connect open when a required key is missing and keep temporary tab settings open when a restart is cancelled.
- Preserve temporary tab names and Button Bar selections on restart. Include all split tabs in keyboard navigation and allow keyboard and VoiceOver resizing.
- Apply the same limits when saving and loading backups and workspaces.

### Changed

- Use library keys in Bulk Edit and list sessions that need their external key remapped after backup restore.
- Warn about metadata that remote editor saves may lose and show usable SFTP entries when some filenames are not valid UTF-8.

## 0.9.0

### Added

- Choose session icons in Session Settings and Bulk Edit; preserve them when copying sessions and creating backups.
- Switch the SFTP browser to root privileges using sudo, with password and NOPASSWD support.
- Enable trusted X11 forwarding for SSH sessions, including connections through a jump host.
- Connect with an explicitly selected SSH key followed by a password.
- Assign external private-key files through Bulk Edit.

### Fixed

- Resize SFTP columns, remember Local and Remote widths separately, and show full truncated filenames on hover.
- Save Button Bar selections for saved sessions and remember the last selection for new Local Shell tabs.
- Open the external private-key chooser from Quick Connect and Session Settings.
- Improve Quick Connect reopening and quit handling.
- Automatically select the only shared credential available in Quick Connect after unlocking credentials.

### Changed

- Present Quick Connect as a sheet attached to the main window.
- Place SSH keys before credentials in combined authentication, and move X11 options below authentication.
- Clarify that a backup can use a new password independent of the vault password.
- Delay status messages for quick SFTP operations and suppress status popups when switching sudo mode.
- Move the SFTP sudo control beside navigation actions.

## 0.8.5

### Fixed

- Preserve each tab's Button Bar selection when restoring the workspace, including an explicit Default selection and folder inheritance.

### Changed

- Keep the terminal scrollbar visible with a compact dark track and a light thumb, independently of macOS scrollbar preferences.

## 0.8.4

### Added

- Assign a Button Bar set to sessions through Bulk Edit, with folder inheritance and an explicit Default option.
- Open Bulk Edit from the Session Manager toolbar and show the number of affected sessions without duplicates.
- Show a warning when SSH asks for a password again after rejecting the previous password.

### Fixed

- Cancel SSH password authentication with one press without reopening the password prompt.
- Offer SFTP queue recovery only when transfers still need recovery, rather than for completed history alone.
- Focus the Username field in Quick Connect when a required SSH username is missing.
- Remove nested grouped forms and unstable scrolling from connection, session and settings editors; keep Bulk Edit compact without scrolling.

### Changed

- Align Quick Connect, session editors and Settings with labeled fields and more compact layouts.
- Replace terminal font-size and scrollback sliders with numeric fields; add one-point font-size controls.
- Simplify the terminal color-scheme picker and place Import & Backup before Window in the menu bar.

## 0.8.3

### Added

- Open a selected HTTP or HTTPS URL from the terminal context menu.

### Fixed

- Avoid terminal hangs caused by automatic link detection. Keep explicit OSC 8 hyperlinks available with Command-click.
- Make the horizontal pane divider easier to drag, including beside SFTP panes.
- Keep the SSH transport available while cleaning staged SFTP uploads when closing a tab or disconnecting.
- Write and flush session logs in the background with a bounded buffer to keep the interface responsive on slow storage.
- Release unused SFTP transfer queues and their database connections after tabs close or are replaced.

### Changed

- Disable automatic URL and file-path detection in terminal output.
- Update the README workspace screenshot and remove obsolete screenshots and internal verification reports.

## 0.8.2

### Added

- Restore a saved SFTP queue from any tab connected to the same profile and route. Restart an interrupted file from the beginning or start waiting transfers separately.
- Add an Empty Pane option to both two-pane split menus when multiple tabs are open.

### Fixed

- Reject Quick Connect addresses whose username conflicts with the selected shared credential.
- Allow retrying source cleanup after a cross-pane SFTP move has saved its copy. Verify the saved copy before retrying.
- Clean up staged SFTP uploads before closing SSH connections on quit.

### Changed

- Remove the active terminal label from the Button Bar.

## 0.8.1

### Fixed

- Open the private-key file chooser from Quick Connect.
- Send Button Bar commands only to a ready terminal and show the active target. Stop queued commands if their terminal is no longer active when a pause ends.
- Restore folder-based button set selection and confirm button deletion.

## 0.8.0

### Added

- Copy, cut and paste files and folders in both SFTP panes with Command-C, Command-X and Command-V. Create adjacent copies with an available name.
- Remove non-empty remote folders recursively in the SFTP browser, with current-path progress and cancellation.
- Mark background terminal output by changing the existing session indicator from green to blue until the output is viewed.

### Fixed

- Keep SFTP navigation available during remote deletion and limit deletion-progress updates.
- Recheck remote parent directories before deletion batches and verify move sources before cleanup. Report the saved copy and remaining source when move cleanup is interrupted.
- Route SFTP clipboard shortcuts to the focused file pane.
- Avoid false terminal activity indicators when opening SFTP, changing split layouts or resizing the window.
- Preserve shared credentials when editing temporary tabs, apply the selected username, and restart after credential or forwarding changes are confirmed.
- Restore Jump Host and terminal-activity handlers when temporary tab settings replace a connection.
- Restore the Quick Connect shortcut and Escape handling, and center its window.
- Allow keyboard layout switching in master-password fields.
- Show Host Keys operation errors inside Settings.

### Changed

- Pipeline SFTP file reads, writes and parent-directory checks. Use server-side Remote-to-Remote copying when supported, with download/upload fallback.
- Edit syntax-highlighting rules in a dedicated editor with preview and regex validation. Support duplication and confirm deletion.
- Group startup options in one settings section and choose the startup session from a searchable folder tree. Expand session-picker folders during search.
- Make Quick Connect resizable and align its controls with session settings.
- Distinguish saved-profile settings from temporary-tab settings and explain when changes apply. Confirm that Save as Session creates a profile while the current tab remains temporary.
- Show file-transfer progress and confirm transfers between the Local and Remote panes.
- Clarify the difference between linking an SSH key file and importing a private copy.

## 0.7.12

### Added

- Open saved sessions from a folder tree in a split pane, or move an open tab from another pane.
- Return to two panes from three- and four-pane layouts; split a single session into two panes.
- Move multiple selected sessions to a folder.
- Open remote files for editing with a double-click and show owner and group names when provided by the SFTP server.

### Fixed

- Keep Session Manager focused on a newly created folder.
- Avoid applying zero permissions when the SFTP server does not provide a file mode, and label special permission bits.
- Apply backup key selection only to selected sessions.
- Preserve tab authentication when profile or password changes fail and are rolled back. Thanks to @zurkiryy for PR #8.

### Changed

- Show tab shortcuts with the Command symbol and collapse folders by default in the pane session picker.

## 0.7.11

### Added

- Send Ctrl+C from a Button Bar button with the `\x03` escape.
- Search saved sessions by folder path.
- Give each split pane its own tab group. Drag live tabs between panes and restore saved groups after relaunch.
- Add the Two Left + Right layout to the Window menu.
- Save named SFTP bookmarks for pairs of local and remote directories.
- Choose a session for each split pane and remember the selected Button Bar for each open tab.

### Fixed

- Cycle through visible panes with Ctrl+Tab and Ctrl+Shift+Tab in split layouts.
- Prevent a crash when closing the last Local Shell tab.
- Preserve folder colors when saving changes to the session catalog. Thanks to @zurkiryy for PR #6.
- Restore folder colors from backups and retain local colors for folders absent from the backup. Thanks to @zurkiryy for PR #7.

## 0.7.10

### Added

- Color folders with the session palette. Nested folders inherit their nearest colored parent unless assigned their own color.
- Use one font size for the saved-session and terminal search fields.
- Open session settings from a tab, including temporary Quick Connect and Local Shell tabs. Apply appearance changes immediately and reconnect temporary sessions when connection settings change.
- Inspect SFTP file metadata and edit Unix permissions from a Properties window.
- Name new Local Shell tabs after the machine hostname.

- Forget saved passwords for selected SSH sessions through Bulk Edit, with confirmation and shared credential unlinking.

- Assign session colors and terminal themes through Bulk Edit. Override the global terminal theme per session, with inheritance by default and immediate updates to open terminals. Preserve overrides in configuration backups.

- Choose from 16 built-in terminal color schemes, applied to open and new sessions. Preserve the original Dark and Light appearances as Muty Dark and Muty Light.

### Fixed

- Preserve split pane assignments when temporary session settings restart a connection. Use the same tab replacement flow for session settings and reconnect.
- Keep pending authentication intact when Bulk Edit changes only appearance. Update open-tab colors immediately and inherit the global theme for unknown imported scheme IDs.

### Changed

- Thank you to @zurkiryy for contributing built-in terminal color schemes in PR #3.
- Thank you to @zurkiryy for contributing the SFTP transfer queue improvements in PR #4.

## 0.7.9

### Added

- Keep backup and restore logs open with operation details, results and Copy Log.
- Pause and resume the current SFTP transfer between data blocks.
- Pin Session Manager as a sidebar that resizes the terminal. Remember its pinned state between launches.
- Search saved sessions when choosing the startup session. Choose an empty window, Local Shell or Quick Connect when no startup session or restored tabs are available.
- Reveal the master password during setup, unlock and password changes. Disable the master password from a dedicated menu action.

### Fixed

- Preview the actual sessions, folders and passwords to be added, replaced or kept before restoring a backup.
- Keep Session Manager open during session deletion and return focus to its search field afterward.
- Show the effective username from shared credentials in Quick Connect.
- Distinguish paused transfers from cancelled jobs. Offer Retry Failed after cancellation and allow clearing failed or cancelled transfers.

### Changed

- Show Session Manager search results in their folder tree, with matching branches expanded.
- Allow hiding the SFTP transfer list during copying, reduce transfer-panel height and always show hidden files.
- Include the server in remote editor and viewer window titles and file paths.
- Add the local date in dd-MM-yyyy format to backup filenames. Identify sessions and shared credentials in export logs.
- Leave the Quick Connect username empty by default.
- Reorder Settings sections, clarify Link Key File and Import Key Copy actions, and remove the connection menu from the toolbar.
- Hide Session Manager when it is unpinned.

## 0.7.8

### Added

- Select one of the first nine session tabs with ⌘1–9. Numbered labels show which shortcut selects each tab.

### Fixed

- Scroll the selected session tab into view when it falls outside the visible tab strip.
- Keep authentication controls in a consistent order when switching methods in Quick Connect.
- Show Disconnected when an SSH session ends or is stopped. Remove the generic error banner for SSH process exits while retaining specific errors.

### Changed

- Cycle through session tabs with Ctrl+Tab and Ctrl+Shift+Tab.
- Collapse completed SFTP transfers to a summary with Show and Clear. Expand the queue automatically when a transfer fails.
- Choose a library key or private-key file from one menu in Quick Connect. In password mode, choose between entering a password when prompted and using shared credentials.
- Keep connection state on the left of the status bar and fit destination, jump host and SSH details on the right as space allows.

## 0.7.7

### Added

- Foreground keyword highlighting with configurable literal and regex rules, legacy-rule migration, and View → Highlight Output (⇧⌘H). Thanks to @zurkiryy for [PR #1](https://github.com/degritsenko/muty/pull/1).
- Optional status bar showing connection state, destination, negotiated SSH cipher and jump host. Toggle it with View → Status Bar.
- Choose a private-key file directly in Quick Connect without adding it to the key library, with permission checks before connecting.

### Fixed

- Interrupt slow highlight regular expressions with a processing-time budget to keep the interface responsive.

### Changed

- Move Settings to File and remove Services from the application menu.
- Move SSH/SFTP switching into the session-tab row and reduce tab height and padding.
- Replace large session-state icons with compact green, yellow and red dots.
- Separate saved-session and terminal search fields with additional spacing and a divider.

## 0.7.6

### Added

- Search saved sessions by name or host from the toolbar next to terminal search, with suggestions, arrow-key navigation and Enter to connect.

### Fixed

- Hide the transfer panel immediately after clearing the last completed transfers.
- Close remote editor and viewer tabs with Escape, preserving the existing unsaved-change confirmation.
- Exclude folder names from Session Manager search and use the same matching rules as toolbar session search.
- Hide session suggestions when no hosts match.

### Changed

- Move the Button Bar set selector to the right, after the add button.

## 0.7.5

- Open remote text files in tabs within one editor window per SFTP session.
- Wrap long lines in the remote editor and insert spaces when pressing Tab in YAML files.
- Open Settings in a compact, resizable modal window that closes with Escape.

## 0.7.4

### Added

- Use a dedicated OpenSSH-format host-key file at `~/Library/Application Support/muty/known_hosts` for SSH sessions and jump hosts; SFTP reuses the verified SSH connection.
- Import trusted host keys explicitly from `~/.ssh/known_hosts` without modifying the source. Preserve hashed names, certificate-authority and revoked-key markers, and skip duplicate entries.
- Reveal saved session and shared-credential passwords after unlocking the vault. Hide them after 15 seconds, on selection changes, loss of focus, closing the view or locking the vault.
- Search saved credentials by name, username or host, with All, Shared and Sessions filters.

### Changed

- Move Username into Authentication and identify usernames provided by shared credentials.
- Show saved-password status and simplify credential selection labels.
- Organize the credential manager into a full-height list and a separate details pane, with actions appropriate to the selected entry.
- Move Credentials to the end of Settings and give its manager more space.
- Host-key removal affects only muty's file, preserving a backup.

## 0.7.2

### Fixed

- Make disabling the master password available through an explicit confirmation dialog.
- Set keyboard focus order in the password storage dialog.
- Show disconnected session status in a compact footer and keep password retry in the tab menu.
- Ignore authentication errors received during an intentional disconnect.

### Changed

- Outline the button set selector and separate it from command buttons.

## 0.7.1

### Fixed

- Command-W and File → Close Tab close the selected session tab.

## 0.7.0

### Added

- Initial public source release.
- Native SSH/SFTP workspace, session management, credential vault, backup/restore, SecureCRT import, tunnels, multi-pane layouts, remote editing, transfer queue, highlights and button sets.
