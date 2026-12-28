# Privacy

muty requires no account and has no telemetry, analytics, advertising or muty-operated cloud service.

## Local data

muty processes sessions, preferences, credentials, backups and terminal logs on your Mac. It checks SSH server keys against a local [host key file](SECURITY.md#host-keys).

SFTP transfer queues stay in memory. Closing a tab clears its queue. Quitting muty clears all queues.

## Network requests

muty uses bundled libssh for SSH connections, SFTP transfers and tunnels.

By default, muty checks the GitHub API for the latest release at startup. GitHub receives your IP address and request headers, including the user agent `muty`. The request contains no session details or credentials.

Turn off **Check for updates at startup** in Settings to use manual checks only.

## Passwords and SSH keys

You can save passwords and SSH key passphrases in the [local vault](SECURITY.md#credentials).

muty copies private keys into its local SSH key library and preserves their passphrase protection. Changing a passphrase or deleting a key affects only the library copy. On upgrade, muty copies previously linked keys into the library when the source files are available.

## Backups

muty encrypts new backups with a backup password. Private SSH keys are excluded by default. Selecting **Include SSH private keys** includes all private keys in the library.

**Older unencrypted backups may contain readable passwords.**

## Terminal logs

Logging is off by default. If you enable it, muty creates log files with permissions `0600` (owner read and write only). Logs may contain sensitive remote output.
