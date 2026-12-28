# Security Policy

## Reporting a vulnerability

**Use GitHub Private Vulnerability Reporting for this repository.** Keep security reports out of public issues, including problems with credentials, authentication, host keys, backup encryption, file replacement, command execution or privileges.

Include the following in your report.

- Affected version or commit and whether the latest stable release is affected
- macOS version and processor architecture
- Minimal steps to reproduce with disposable hosts and credentials
- Expected behavior, actual behavior and impact
- Relevant logs with secrets, usernames, hostnames and addresses removed

Never test against someone else’s system or use production credentials for failure, lockout or corruption tests.

## SSH

muty uses bundled libssh and handles password and passphrase prompts in the app. It does not read OpenSSH configuration files, select default identities automatically or use an SSH agent.

For older servers, muty allows these fallbacks by default.

- **SHA-1** — `ssh-rsa` host keys, `diffie-hellman-group14-sha1` key exchange and `hmac-sha1` message authentication.
- **AES-CBC** — `aes256-cbc`, `aes192-cbc` and `aes128-cbc`. These ciphers remain available independently of SHA-1 compatibility.

## Host keys

**Verify a new host’s fingerprint before trusting it.** muty checks both destinations and jump hosts against its own file at `~/Library/Application Support/muty/known_hosts`.

muty does not automatically trust system or user OpenSSH host keys. You can import keys from your OpenSSH file in **Settings → Host Keys**.

## Credentials

The local vault uses AES-256-GCM. With a master password, muty derives the vault key using PBKDF2-HMAC-SHA256 with 600,000 iterations.

**Automatic mode stores the key beside the encrypted data.** Anyone who can read both files can decrypt the vault.

## Backups

New backups require a backup password. Private keys are excluded unless you select **Include SSH private keys**.

## Security limits

muty cannot protect secrets from a compromised macOS account, a malicious administrator, a modified operating system or process memory inspection. Secrets may remain in memory because complete erasure is not guaranteed.
