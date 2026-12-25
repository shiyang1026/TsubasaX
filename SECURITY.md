# Security Policy

## Reporting a Vulnerability

Please do not open public GitHub Issues for security vulnerabilities, credential
leaks, or privilege-escalation bugs in the desktop helper or proxy core.

Instead, report vulnerabilities privately through GitHub's Private Vulnerability
Reporting feature on this repository (`Security` -> `Advisories` -> `Report a
vulnerability`).

When submitting a report, please include:

- Affected component (`core`, `desktop/tsubasax-helper`, `apple`, `server`) and version or commit SHA
- Reproduction steps or a minimal proof of concept
- Expected vs. actual security boundary behavior

## Scope

Security-sensitive areas include:

- Privileged desktop helper IPC authentication, path containment, and network rollback (`desktop/crates/tsubasax-helper`, `desktop/crates/tsubasax-ipc`)
- Control API authentication and loopback/socket isolation (`core/internal/controlapi`)
- Credential storage and log/diagnostic redaction (`apple/Sources/TsubasaXShared`, `desktop/`)
- Server control plane authentication and SSH peer sync (`server/`)
