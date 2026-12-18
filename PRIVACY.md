# Privacy

muty does not require an account and does not include telemetry, analytics, advertising or a muty-operated cloud service.

Data such as sessions, preferences, credentials, backups, terminal logs and transfer history is processed locally. muty uses bundled libssh for SSH connections, SFTP channels and tunnels. It checks server keys against its local host-key file.

By default, muty requests the latest release from the GitHub API at startup. You can turn off “Check for updates at startup” in Settings or check manually. GitHub receives your IP address and the request headers, including the user agent `muty`. The update check sends no session details or credentials.

Passwords and SSH key passphrases may be stored in the local muty vault. muty can reference a private SSH key at its original path or store a local copy in its key library when you choose to import a copy. Changing passphrase protection on a linked key modifies the original file. For an imported key, only the local copy changes. muty backups exclude private key files. Plain backups that include passwords contain readable secrets and require explicit acknowledgement.

Terminal output logging is opt-in. Log files may contain sensitive remote output and are created with mode `0600`.
