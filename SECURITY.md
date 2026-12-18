# Security Policy

## Reporting a vulnerability

Do not open a public issue for vulnerabilities involving credentials, authentication, host-key verification, backup encryption, file replacement, command execution or privilege boundaries.

Use GitHub Private Vulnerability Reporting for this repository. Include:

- affected version or commit and whether the issue occurs on the latest stable release;
- macOS version and architecture;
- minimal reproduction steps using disposable credentials and hosts;
- expected and observed behavior;
- impact assessment;
- relevant logs with secrets, usernames, hostnames and addresses removed.

Never test against another person's system or use production credentials for failure, lockout or corruption testing.

## Security boundaries

- SSH uses bundled libssh. muty does not load OpenSSH configuration files, automatically select default identities or use an SSH agent.
- For compatibility with older servers, muty allows `ssh-rsa` host keys, `diffie-hellman-group14-sha1` key exchange and `hmac-sha1` as fallbacks by default.
- SSH and jump hosts verify server keys against muty's own `~/Library/Application Support/muty/known_hosts`. System and user OpenSSH host-key files are not trusted implicitly; importing user host keys requires an explicit action in Settings.
- muty handles SSH password and passphrase prompts in the app. Verify new host-key fingerprints before trusting them.
- The local vault uses AES-256-GCM. Master-password mode derives its key with PBKDF2-HMAC-SHA256 at 600,000 iterations. Backups exclude private SSH keys.
- Process memory may retain secret material. Complete zeroization is not guaranteed.

muty is a local desktop client and does not protect against a compromised macOS user account, malicious administrator, modified operating system or process-memory inspection. Automatic vault mode is not a security boundary because its key is stored locally beside the encrypted data.
