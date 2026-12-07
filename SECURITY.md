# Security Policy

## Scope & Credential Hygiene

- **Never commit runtime files or credentials**: The `data/` directory, `storage.json`, `webview*`, `ytmapi.json`, `lyrics_jwt`, `app.ron`, and `*.log` files stay strictly on the user's machine and are excluded via `.gitignore`.
- **Credential storage**: YouTube Music session cookies and Spotify `sp_dc` credentials are stored in the operating system's credential vault (Windows Credential Manager / macOS Keychain / Linux Secret Service) rather than plaintext configuration files in source control.
- **Third-party extensions**: Community audio/lossless extensions are installed dynamically via the Extension Repo Store or release packages. Never hardcode personal account tokens, API secrets, or private cookies inside `src/` or extension manifests.
- **Build & release artifacts**: Compiled installers (`*.exe`) and portable bundles (`*.zip`) are distributed via GitHub Releases rather than tracked in Git history. Verify `SHA-256` checksums on downloaded binaries before running.

## Supported Versions

| Version | Status |
| --- | --- |
| `0.4.x` (Experimental Lossless + Spotify Fork) | Actively maintained |

## Reporting a Vulnerability

Please **do not** disclose security vulnerabilities in public GitHub issues, pull requests, or discussions.

1. Use GitHub **Security › Advisories › Report a vulnerability** (Private Vulnerability Reporting) on this repository if enabled, or contact the maintainer privately before public disclosure.
2. Include steps to reproduce, affected components (`src/audio.rs`, `src/spotify.rs`, `src/ext/`, etc.), and potential impact.
3. For security issues that originate in upstream `ytm-rs`, please also follow upstream's security advisory policy at [`grapedjuice/ytm-rs/security`](https://github.com/grapedjuice/ytm-rs/security/advisories/new).
