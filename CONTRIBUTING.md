# Contributing to TsubasaX

TsubasaX is an unofficial third-party cross-platform client for the
[`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) protocol.

## Pull Request Policy

This repository does not accept unsolicited external Pull Requests. External
contributions are welcome through GitHub Issues (bug reports, platform
compatibility feedback, and feature suggestions).

## Reporting Issues

When filing an issue, please include:

- Platform and OS version (e.g., macOS 15.x Apple Silicon, iOS 18.x, Windows 11 x64)
- App version and whether the build includes `tsubasa` or uses `without_tsubasa`
- Redacted logs or diagnostic bundle (never paste node passwords, subscription URLs, or private server IPs)

## Building Locally

Refer to [README.md](./README.md) and the root [Makefile](./Makefile) for local
toolchain setup, formatting, linting, and test gates:

```bash
make help
make check
```
