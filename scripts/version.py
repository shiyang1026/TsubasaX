#!/usr/bin/env python3
from __future__ import annotations

import argparse
from dataclasses import dataclass
import os
from pathlib import Path
import sys
import tempfile
import tomllib


class VersionError(Exception):
    pass


@dataclass(frozen=True)
class SemVer:
    raw: str
    major: int
    minor: int
    patch: int
    prerelease: str

    @property
    def core(self) -> str:
        return f"{self.major}.{self.minor}.{self.patch}"

    @property
    def apple_marketing_version(self) -> str:
        # Apple CFBundleShortVersionString only accepts numeric MAJOR.MINOR.PATCH.
        return self.core

    @property
    def android_version_code_base(self) -> int:
        # Must stay identical to .github/workflows/release-android.yml.
        if not self.prerelease:
            pre_slot = 99
        else:
            pre_lc = self.prerelease.lower()
            raw_seq = _extract_first_uint(pre_lc)
            if pre_lc.startswith("alpha"):
                pre_slot = max(1, min(raw_seq, 30))
            elif pre_lc.startswith("beta"):
                pre_slot = 30 + max(1, min(raw_seq, 30))
            elif pre_lc.startswith("rc"):
                pre_slot = 60 + max(1, min(raw_seq, 38))
            else:
                pre_slot = 1
        return self.major * 1_000_000 + self.minor * 10_000 + self.patch * 100 + pre_slot


@dataclass(frozen=True)
class CheckMismatch:
    target: str
    expected: str
    actual: str


def _is_ascii_digit(ch: str) -> bool:
    return "0" <= ch <= "9"


def _is_ascii_alnum_or_dash(ch: str) -> bool:
    return ("0" <= ch <= "9") or ("A" <= ch <= "Z") or ("a" <= ch <= "z") or ch == "-"


def _extract_first_uint(text: str) -> int:
    start = -1
    for idx, ch in enumerate(text):
        if _is_ascii_digit(ch):
            start = idx
            break
    if start < 0:
        return 1
    end = start
    while end < len(text) and _is_ascii_digit(text[end]):
        end += 1
    return int(text[start:end])


def _parse_numeric_identifier(part: str, raw: str) -> int:
    if not part or not all(_is_ascii_digit(ch) for ch in part):
        raise VersionError(f"invalid SemVer {raw!r}: non-numeric core segment {part!r}")
    if len(part) > 1 and part[0] == "0":
        raise VersionError(f"invalid SemVer {raw!r}: leading zero in {part!r}")
    return int(part)


def parse_semver(raw: str) -> SemVer:
    text = raw.strip()
    if not text or any(ch.isspace() for ch in text) or "+" in text:
        raise VersionError(
            f"invalid SemVer {raw!r}: expected MAJOR.MINOR.PATCH or MAJOR.MINOR.PATCH-prerelease"
        )

    core, dash, pre = text.partition("-")
    core_parts = core.split(".")
    if len(core_parts) != 3:
        raise VersionError(
            f"invalid SemVer {raw!r}: expected MAJOR.MINOR.PATCH or MAJOR.MINOR.PATCH-prerelease"
        )

    major = _parse_numeric_identifier(core_parts[0], raw)
    minor = _parse_numeric_identifier(core_parts[1], raw)
    patch = _parse_numeric_identifier(core_parts[2], raw)

    if dash:
        if not pre:
            raise VersionError(f"invalid SemVer {raw!r}: empty prerelease suffix")
        for ident in pre.split("."):
            if not ident or not all(_is_ascii_alnum_or_dash(ch) for ch in ident):
                raise VersionError(f"invalid SemVer {raw!r}: invalid prerelease identifier {ident!r}")
            if all(_is_ascii_digit(ch) for ch in ident) and len(ident) > 1 and ident[0] == "0":
                raise VersionError(
                    f"invalid SemVer {raw!r}: leading zero in numeric prerelease identifier {ident!r}"
                )

    return SemVer(raw=text, major=major, minor=minor, patch=patch, prerelease=pre)


def _strip_hash_comment(line: str) -> str:
    in_double = False
    in_single = False
    escaped = False
    for idx, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if ch == "\\" and in_double:
            escaped = True
            continue
        if ch == '"' and not in_single:
            in_double = not in_double
            continue
        if ch == "'" and not in_double:
            in_single = not in_single
            continue
        if ch == "#" and not in_double and not in_single:
            return line[:idx]
    return line


def _split_line_ending(line: str) -> tuple[str, str]:
    if line.endswith("\r\n"):
        return line[:-2], "\r\n"
    if line.endswith("\n"):
        return line[:-1], "\n"
    return line, ""


def _read_text(path: Path) -> str:
    if not path.is_file():
        raise VersionError(f"missing required manifest: {path}")
    return path.read_text(encoding="utf-8")


def _atomic_write(path: Path, content: str) -> None:
    mode = path.stat().st_mode if path.exists() else 0o644
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as fh:
            fh.write(content)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp_path, mode)
        os.replace(tmp_path, path)
    except Exception:
        if tmp_path.exists():
            tmp_path.unlink()
        raise


def _parse_toml(text: str, path: Path) -> dict[str, object]:
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError as exc:
        raise VersionError(f"invalid TOML in {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise VersionError(f"unexpected TOML root in {path}")
    return data


def _read_cargo_workspace_info(desktop_dir: Path) -> tuple[str, list[str]]:
    cargo_toml_path = desktop_dir / "Cargo.toml"
    data = _parse_toml(_read_text(cargo_toml_path), cargo_toml_path)

    workspace = data.get("workspace")
    if not isinstance(workspace, dict):
        raise VersionError(f"missing [workspace] table in {cargo_toml_path}")

    package = workspace.get("package")
    if not isinstance(package, dict) or not isinstance(package.get("version"), str):
        raise VersionError(f"missing [workspace.package].version in {cargo_toml_path}")
    workspace_version = package["version"]

    members = workspace.get("members")
    if not isinstance(members, list) or not members or not all(isinstance(m, str) for m in members):
        raise VersionError(f"missing [workspace].members in {cargo_toml_path}")

    crate_names: list[str] = []
    for member in members:
        member_toml = desktop_dir / member / "Cargo.toml"
        crate_name = ""
        if member_toml.is_file():
            member_data = _parse_toml(_read_text(member_toml), member_toml)
            pkg = member_data.get("package")
            if isinstance(pkg, dict) and isinstance(pkg.get("name"), str):
                crate_name = pkg["name"]
        crate_names.append(crate_name or Path(member).name)

    return workspace_version, crate_names


def _replace_toml_string_assignment(body: str, key: str, new_value: str) -> str | None:
    code = _strip_hash_comment(body)
    lhs, eq, rhs = code.partition("=")
    if not eq or lhs.strip() != key:
        return None
    rhs_stripped = rhs.lstrip()
    if not rhs_stripped.startswith('"'):
        return None
    eq_idx = body.index("=")
    quote_start = body.index('"', eq_idx + 1)
    quote_end = body.find('"', quote_start + 1)
    if quote_end < 0:
        return None
    return f"{body[: quote_start + 1]}{new_value}{body[quote_end:]}"


def _rewrite_cargo_toml(path: Path, new_version: str) -> str:
    text = _read_text(path)
    lines = text.splitlines(keepends=True)
    section = ""
    replaced = 0

    for idx, raw_line in enumerate(lines):
        body, eol = _split_line_ending(raw_line)
        clean = _strip_hash_comment(body).strip()
        if clean.startswith("[") and clean.endswith("]") and not clean.startswith("[["):
            section = clean[1:-1].strip()
            continue
        if section == "workspace.package":
            updated = _replace_toml_string_assignment(body, "version", new_version)
            if updated is not None:
                lines[idx] = f"{updated}{eol}"
                replaced += 1

    if replaced != 1:
        raise VersionError(f"expected exactly 1 [workspace.package] version in {path}, found {replaced}")

    new_text = "".join(lines)
    parsed = _parse_toml(new_text, path)
    workspace = parsed.get("workspace")
    pkg = workspace.get("package") if isinstance(workspace, dict) else None
    if not isinstance(pkg, dict) or pkg.get("version") != new_version:
        raise VersionError(f"post-write TOML verification failed for {path}")
    return new_text


def _read_cargo_lock_versions(path: Path, workspace_crates: list[str]) -> dict[str, str]:
    data = _parse_toml(_read_text(path), path)
    packages = data.get("package")
    if not isinstance(packages, list):
        raise VersionError(f"missing [[package]] entries in {path}")

    workspace_set = set(workspace_crates)
    found: dict[str, str] = {}
    duplicates: list[str] = []

    for pkg in packages:
        if not isinstance(pkg, dict):
            continue
        name = pkg.get("name")
        if not isinstance(name, str) or name not in workspace_set or "source" in pkg:
            continue
        if name in found:
            duplicates.append(name)
            continue
        ver = pkg.get("version")
        if not isinstance(ver, str):
            raise VersionError(f"missing string version for {name} in {path}")
        found[name] = ver

    if duplicates:
        raise VersionError(f"duplicate local workspace package blocks in {path}: {', '.join(duplicates)}")
    return found


def _parse_toml_string_assignment(body: str, key: str) -> str | None:
    code = _strip_hash_comment(body)
    lhs, eq, rhs = code.partition("=")
    if not eq or lhs.strip() != key:
        return None
    rhs_val = rhs.strip()
    if len(rhs_val) >= 2 and rhs_val[0] == '"' and rhs_val[-1] == '"':
        return rhs_val[1:-1]
    return None


def _rewrite_cargo_lock(path: Path, workspace_crates: list[str], new_version: str) -> str:
    existing = _read_cargo_lock_versions(path, workspace_crates)
    missing = [name for name in workspace_crates if name not in existing]
    if missing:
        raise VersionError(f"missing workspace package blocks in {path}: {', '.join(missing)}")

    text = _read_text(path)
    lines = text.splitlines(keepends=True)
    workspace_set = set(workspace_crates)

    @dataclass
    class LockBlock:
        start: int
        end: int
        name: str = ""
        version_idx: int = -1
        has_source: bool = False

    blocks: list[LockBlock] = []
    current: LockBlock | None = None

    for idx, raw_line in enumerate(lines):
        body, _ = _split_line_ending(raw_line)
        clean = _strip_hash_comment(body).strip()
        if clean.startswith("[[") and clean.endswith("]]"):
            if current is not None:
                current.end = idx
            if clean[2:-2].strip() == "package":
                current = LockBlock(start=idx, end=len(lines))
                blocks.append(current)
            else:
                current = None
            continue
        if current is None:
            continue
        if not current.name:
            name_val = _parse_toml_string_assignment(body, "name")
            if name_val is not None:
                current.name = name_val
                continue
        if current.version_idx < 0 and _parse_toml_string_assignment(body, "version") is not None:
            current.version_idx = idx
            continue
        if _parse_toml_string_assignment(body, "source") is not None:
            current.has_source = True

    updated_crates: set[str] = set()
    for block in blocks:
        if block.name in workspace_set and not block.has_source:
            if block.version_idx < 0:
                raise VersionError(f"missing version line for {block.name} in {path}")
            body, eol = _split_line_ending(lines[block.version_idx])
            rewritten = _replace_toml_string_assignment(body, "version", new_version)
            if rewritten is None:
                raise VersionError(f"failed to update version line for {block.name} in {path}")
            lines[block.version_idx] = f"{rewritten}{eol}"
            updated_crates.add(block.name)

            for line_idx in range(block.start, block.end):
                dep_body, dep_eol = _split_line_ending(lines[line_idx])
                updated_dep = dep_body
                for dep_name, old_ver in existing.items():
                    updated_dep = updated_dep.replace(f'"{dep_name} {old_ver}"', f'"{dep_name} {new_version}"')
                if updated_dep != dep_body:
                    lines[line_idx] = f"{updated_dep}{dep_eol}"

    if updated_crates != workspace_set:
        raise VersionError(f"failed to update all workspace crates in {path}")

    new_text = "".join(lines)
    verified = _read_cargo_lock_versions_from_text(new_text, path, workspace_crates)
    if any(verified.get(name) != new_version for name in workspace_crates):
        raise VersionError(f"post-write Cargo.lock verification failed for {path}")
    return new_text


def _read_cargo_lock_versions_from_text(
    text: str,
    path: Path,
    workspace_crates: list[str],
) -> dict[str, str]:
    data = _parse_toml(text, path)
    packages = data.get("package")
    if not isinstance(packages, list):
        raise VersionError(f"missing [[package]] entries in {path}")
    workspace_set = set(workspace_crates)
    found: dict[str, str] = {}
    for pkg in packages:
        if not isinstance(pkg, dict):
            continue
        name = pkg.get("name")
        if isinstance(name, str) and name in workspace_set and "source" not in pkg:
            ver = pkg.get("version")
            if isinstance(ver, str):
                found[name] = ver
    return found


def _locate_apple_marketing_version(lines: list[str], path: Path) -> tuple[int, str]:
    # Track YAML mapping indentation path to match settings -> base -> MARKETING_VERSION exactly.
    stack: list[tuple[int, str]] = []
    matches: list[tuple[int, str]] = []

    for idx, raw_line in enumerate(lines):
        body, _ = _split_line_ending(raw_line)
        code = _strip_hash_comment(body)
        stripped = code.strip()
        if not stripped or stripped.startswith("- "):
            continue
        indent = len(body) - len(body.lstrip(" "))
        key, colon, rest = stripped.partition(":")
        if not colon:
            continue
        key = key.strip()
        while stack and stack[-1][0] >= indent:
            stack.pop()
        value_raw = rest.strip()
        if not value_raw:
            stack.append((indent, key))
            continue
        path_keys = [name for _, name in stack] + [key]
        if path_keys == ["settings", "base", "MARKETING_VERSION"]:
            if len(value_raw) >= 2 and value_raw[0] == value_raw[-1] and value_raw[0] in ('"', "'"):
                val = value_raw[1:-1]
            else:
                val = value_raw
            matches.append((idx, val))

    if len(matches) != 1:
        raise VersionError(
            f"expected exactly 1 settings.base.MARKETING_VERSION in {path}, found {len(matches)}"
        )
    return matches[0]


def _read_apple_marketing_version(path: Path) -> str:
    lines = _read_text(path).splitlines(keepends=True)
    _, value = _locate_apple_marketing_version(lines, path)
    return value


def _rewrite_apple_project_yml(path: Path, new_version: str) -> str:
    lines = _read_text(path).splitlines(keepends=True)
    line_idx, _ = _locate_apple_marketing_version(lines, path)

    body, eol = _split_line_ending(lines[line_idx])
    colon_idx = body.index(":")
    prefix = body[: colon_idx + 1]
    after_colon = body[colon_idx + 1 :]
    code_part = _strip_hash_comment(after_colon)
    comment_part = after_colon[len(code_part) :]

    leading_ws_len = len(code_part) - len(code_part.lstrip(" "))
    leading_ws = code_part[:leading_ws_len] or " "
    trailing_ws_len = len(code_part) - len(code_part.rstrip(" "))
    trailing_ws = code_part[len(code_part) - trailing_ws_len :] if trailing_ws_len else ""
    token = code_part.strip()
    quote = token[0] if len(token) >= 2 and token[0] == token[-1] and token[0] in ('"', "'") else '"'

    lines[line_idx] = f"{prefix}{leading_ws}{quote}{new_version}{quote}{trailing_ws}{comment_part}{eol}"
    new_text = "".join(lines)

    _, verified = _locate_apple_marketing_version(new_text.splitlines(keepends=True), path)
    if verified != new_version:
        raise VersionError(f"post-write YAML verification failed for {path}")
    return new_text


def _find_kotlin_val_block(lines: list[str], var_name: str, path: Path) -> tuple[int, int]:
    decl_prefix = f"val {var_name} "
    decl_prefix_eq = f"val {var_name}="
    starts: list[int] = []
    for idx, raw_line in enumerate(lines):
        stripped = raw_line.lstrip()
        if stripped.startswith(decl_prefix) or stripped.startswith(decl_prefix_eq):
            starts.append(idx)

    if len(starts) != 1:
        raise VersionError(f"expected exactly 1 'val {var_name}' declaration in {path}, found {len(starts)}")

    start = starts[0]
    end = len(lines)
    for idx in range(start + 1, len(lines)):
        raw = lines[idx]
        stripped = raw.strip()
        if not stripped:
            end = idx
            break
        if not raw[0].isspace():
            end = idx
            break
    return start, end


def _locate_gradle_version_fields(lines: list[str], path: Path) -> tuple[tuple[int, int, int, str], tuple[int, int, int, int]]:
    name_start, name_end = _find_kotlin_val_block(lines, "releaseVersionName", path)
    name_hits: list[tuple[int, int, int, str]] = []
    for idx in range(name_start, name_end):
        body, _ = _split_line_ending(lines[idx])
        marker = '.orElse("'
        pos = body.find(marker)
        if pos >= 0:
            val_start = pos + len(marker)
            val_end = body.find('")', val_start)
            if val_end > val_start:
                name_hits.append((idx, val_start, val_end, body[val_start:val_end]))
    if len(name_hits) != 1:
        raise VersionError(
            f"expected exactly 1 string literal .orElse(...) in releaseVersionName of {path}, found {len(name_hits)}"
        )

    code_start, code_end = _find_kotlin_val_block(lines, "releaseVersionCodeBase", path)
    code_hits: list[tuple[int, int, int, int]] = []
    for idx in range(code_start, code_end):
        body, _ = _split_line_ending(lines[idx])
        pos = body.find("?:")
        if pos >= 0:
            cursor = pos + 2
            while cursor < len(body) and body[cursor].isspace():
                cursor += 1
            num_start = cursor
            while cursor < len(body) and _is_ascii_digit(body[cursor]):
                cursor += 1
            if cursor > num_start:
                code_hits.append((idx, num_start, cursor, int(body[num_start:cursor])))
    if len(code_hits) != 1:
        raise VersionError(
            f"expected exactly 1 integer default '?: <digits>' in releaseVersionCodeBase of {path}, found {len(code_hits)}"
        )

    return name_hits[0], code_hits[0]


def _read_android_gradle_versions(path: Path) -> tuple[str, int]:
    lines = _read_text(path).splitlines(keepends=True)
    name_hit, code_hit = _locate_gradle_version_fields(lines, path)
    return name_hit[3], code_hit[3]


def _rewrite_android_gradle(path: Path, new_version_name: str, new_version_code: int) -> str:
    lines = _read_text(path).splitlines(keepends=True)
    name_hit, code_hit = _locate_gradle_version_fields(lines, path)

    n_idx, n_start, n_end, _ = name_hit
    n_body, n_eol = _split_line_ending(lines[n_idx])
    lines[n_idx] = f"{n_body[:n_start]}{new_version_name}{n_body[n_end:]}{n_eol}"

    c_idx, c_start, c_end, _ = code_hit
    c_body, c_eol = _split_line_ending(lines[c_idx])
    lines[c_idx] = f"{c_body[:c_start]}{new_version_code}{c_body[c_end:]}{c_eol}"

    new_text = "".join(lines)
    v_name_hit, v_code_hit = _locate_gradle_version_fields(new_text.splitlines(keepends=True), path)
    if v_name_hit[3] != new_version_name or v_code_hit[3] != new_version_code:
        raise VersionError(f"post-write Gradle verification failed for {path}")
    return new_text


def read_root_version(root: Path) -> SemVer:
    version_path = root / "VERSION"
    raw = _read_text(version_path).strip()
    if not raw:
        raise VersionError(f"VERSION file is empty: {version_path}")
    return parse_semver(raw)


def check_versions(root: Path) -> tuple[SemVer, list[CheckMismatch]]:
    expected = read_root_version(root)
    mismatches: list[CheckMismatch] = []

    desktop_dir = root / "desktop"
    cargo_lock_path = desktop_dir / "Cargo.lock"
    apple_ios_path = root / "apple" / "project.yml"
    apple_macos_path = root / "apple" / "project-macos.yml"
    android_gradle_path = root / "android" / "app" / "build.gradle.kts"

    cargo_ver, workspace_crates = _read_cargo_workspace_info(desktop_dir)
    if cargo_ver != expected.raw:
        mismatches.append(CheckMismatch("desktop/Cargo.toml [workspace.package].version", expected.raw, cargo_ver))

    lock_versions = _read_cargo_lock_versions(cargo_lock_path, workspace_crates)
    for crate in workspace_crates:
        actual = lock_versions.get(crate, "<missing>")
        if actual != expected.raw:
            mismatches.append(CheckMismatch(f"desktop/Cargo.lock package {crate}", expected.raw, actual))

    ios_ver = _read_apple_marketing_version(apple_ios_path)
    if ios_ver != expected.apple_marketing_version:
        mismatches.append(
            CheckMismatch("apple/project.yml MARKETING_VERSION", expected.apple_marketing_version, ios_ver)
        )

    macos_ver = _read_apple_marketing_version(apple_macos_path)
    if macos_ver != expected.apple_marketing_version:
        mismatches.append(
            CheckMismatch(
                "apple/project-macos.yml MARKETING_VERSION",
                expected.apple_marketing_version,
                macos_ver,
            )
        )

    android_name, android_code = _read_android_gradle_versions(android_gradle_path)
    if android_name != expected.raw:
        mismatches.append(
            CheckMismatch("android/app/build.gradle.kts releaseVersionName", expected.raw, android_name)
        )
    expected_code = expected.android_version_code_base
    if android_code != expected_code:
        mismatches.append(
            CheckMismatch(
                "android/app/build.gradle.kts releaseVersionCodeBase",
                str(expected_code),
                str(android_code),
            )
        )

    return expected, mismatches


def bump_versions(root: Path, new_version_raw: str) -> tuple[SemVer, list[Path]]:
    target = parse_semver(new_version_raw)

    version_path = root / "VERSION"
    desktop_dir = root / "desktop"
    cargo_toml_path = desktop_dir / "Cargo.toml"
    cargo_lock_path = desktop_dir / "Cargo.lock"
    apple_ios_path = root / "apple" / "project.yml"
    apple_macos_path = root / "apple" / "project-macos.yml"
    android_gradle_path = root / "android" / "app" / "build.gradle.kts"

    # Parse, transform, and round-trip verify all manifests in memory before writing to disk.
    _, workspace_crates = _read_cargo_workspace_info(desktop_dir)
    new_cargo_toml = _rewrite_cargo_toml(cargo_toml_path, target.raw)
    new_cargo_lock = _rewrite_cargo_lock(cargo_lock_path, workspace_crates, target.raw)
    new_apple_ios = _rewrite_apple_project_yml(apple_ios_path, target.apple_marketing_version)
    new_apple_macos = _rewrite_apple_project_yml(apple_macos_path, target.apple_marketing_version)
    new_android_gradle = _rewrite_android_gradle(
        android_gradle_path,
        target.raw,
        target.android_version_code_base,
    )

    updates: list[tuple[Path, str]] = [
        (version_path, f"{target.raw}\n"),
        (cargo_toml_path, new_cargo_toml),
        (cargo_lock_path, new_cargo_lock),
        (apple_ios_path, new_apple_ios),
        (apple_macos_path, new_apple_macos),
        (android_gradle_path, new_android_gradle),
    ]
    for path, content in updates:
        _atomic_write(path, content)

    return target, [path for path, _ in updates]


def _default_repo_root() -> Path:
    return Path(__file__).resolve().parent.parent


def _build_parser() -> argparse.ArgumentParser:
    root_parent = argparse.ArgumentParser(add_help=False)
    root_parent.add_argument(
        "--root",
        type=Path,
        default=argparse.SUPPRESS,
        help="Repository root directory (defaults to parent of scripts/)",
    )

    parser = argparse.ArgumentParser(
        description="Manage synchronized SemVer version across TsubasaX manifests.",
        parents=[root_parent],
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    subparsers.add_parser(
        "check",
        parents=[root_parent],
        help="Verify VERSION matches all native platform manifests",
    )

    bump_parser = subparsers.add_parser(
        "bump",
        parents=[root_parent],
        help="Bump VERSION and synchronize all native platform manifests",
    )
    bump_parser.add_argument("version", help="Target SemVer (e.g. 1.0.3 or 1.1.0-rc.1)")

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)
    root = getattr(args, "root", _default_repo_root()).resolve()

    try:
        if args.command == "check":
            expected, mismatches = check_versions(root)
            if mismatches:
                print(
                    f"Version mismatch detected against VERSION ({expected.raw}):",
                    file=sys.stderr,
                )
                for item in mismatches:
                    print(
                        f"  - {item.target}: expected={item.expected}, actual={item.actual}",
                        file=sys.stderr,
                    )
                return 1
            print(
                f"OK: version {expected.raw} synchronized across all manifests "
                f"(apple={expected.apple_marketing_version}, "
                f"android_version_code_base={expected.android_version_code_base})"
            )
            return 0

        if args.command == "bump":
            target, updated_paths = bump_versions(root, args.version)
            rel_paths = [str(p.relative_to(root)) for p in updated_paths]
            print(
                f"Bumped version to {target.raw} "
                f"(apple={target.apple_marketing_version}, "
                f"android_version_code_base={target.android_version_code_base})"
            )
            for rel in rel_paths:
                print(f"  updated {rel}")
            return 0
    except VersionError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
