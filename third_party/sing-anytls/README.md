# sing-anytls (local patch of upstream v0.0.11)

Upstream repository: https://github.com/anytls/sing-anytls (GPL-3.0-or-later, see `LICENSE`).

This directory carries a minimal local patch applied on 2026-12-27 on top of upstream `v0.0.11` to fix concurrent data races on `session.Stream` and `session.Session` while upstream PR https://github.com/anytls/sing-anytls/pull/6 remains unmerged:

- Synchronizes `Stream.dieErr` writes (`closeLocally` / `closeWithError`) with `Stream.Read` / `Stream.Write` via a closed `die` channel inside `dieOnce`.
- Synchronizes `Stream.dieHook` installation and single-execution handoff via `dieHookAccess` mutex (`setDieHook` / `takeDieHook`).
- Protects `Session.peerVersion` with `atomic.Uint32` and `Session.buffering` transitions with `connLock`.
- Adds `-race` regression tests in `session/close_race_test.go`.

Remove this directory and the `replace` directives in `core/go.mod`, `server/go.mod`, and `go.work` once an upstream release includes these fixes.
