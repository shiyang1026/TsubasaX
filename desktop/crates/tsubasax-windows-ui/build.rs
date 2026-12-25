use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=../../../assets/brand/tsubasax.ico");
    println!("cargo:rerun-if-env-changed=TSUBASAX_APP_VERSION");

    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_env = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    if target_os != "windows" || target_env != "msvc" {
        return;
    }

    let manifest_dir = match env::var("CARGO_MANIFEST_DIR") {
        Ok(dir) => PathBuf::from(dir),
        Err(_) => return,
    };
    let icon_path = manifest_dir
        .join("..")
        .join("..")
        .join("..")
        .join("assets")
        .join("brand")
        .join("tsubasax.ico");
    let icon_abs = match fs::canonicalize(&icon_path) {
        Ok(path) => strip_verbatim_prefix(path),
        Err(err) => {
            println!("cargo:warning=tsubasax.ico not found for PE resource embedding: {err}");
            return;
        }
    };

    let Some(rc_exe) = find_rc_exe() else {
        println!("cargo:warning=Windows SDK rc.exe not found; skipping PE icon resource embedding");
        return;
    };

    let out_dir = match env::var("OUT_DIR") {
        Ok(dir) => PathBuf::from(dir),
        Err(_) => return,
    };
    let rc_file = out_dir.join("tsubasax.rc");
    let res_file = out_dir.join("tsubasax.res");
    let staged_icon = out_dir.join("tsubasax.ico");
    if let Err(err) = fs::copy(&icon_abs, &staged_icon) {
        println!("cargo:warning=failed to stage tsubasax.ico into OUT_DIR: {err}");
        return;
    }

    // Resource ID 1 matches gpui_platform_windows::load_icon (LoadImageW MAKEINTRESOURCEW(1)).
    // Staging into OUT_DIR and using a relative filename avoids ANSI/UTF-8 path issues in rc.exe.
    if let Err(err) = fs::write(&rc_file, "1 ICON \"tsubasax.ico\"\n") {
        println!("cargo:warning=failed to write tsubasax.rc: {err}");
        return;
    }

    let status = Command::new(&rc_exe)
        .current_dir(&out_dir)
        .arg("/nologo")
        .arg("/c")
        .arg("65001")
        .arg("/fo")
        .arg(&res_file)
        .arg(&rc_file)
        .status();

    match status {
        Ok(exit) if exit.success() => {
            println!(
                "cargo:rustc-link-arg-bin=tsubasax-windows-ui={}",
                res_file.display()
            );
        }
        Ok(exit) => {
            println!("cargo:warning=rc.exe exited with {exit}; PE icon resource not embedded");
        }
        Err(err) => {
            println!("cargo:warning=failed to invoke rc.exe: {err}");
        }
    }
}

fn strip_verbatim_prefix(path: PathBuf) -> PathBuf {
    let raw = path.to_string_lossy();
    if let Some(stripped) = raw.strip_prefix(r"\\?\") {
        PathBuf::from(stripped)
    } else {
        path
    }
}

fn find_rc_exe() -> Option<PathBuf> {
    if Command::new("rc.exe").arg("/?").output().is_ok() {
        return Some(PathBuf::from("rc.exe"));
    }

    let arch_dir = match env::var("CARGO_CFG_TARGET_ARCH").as_deref() {
        Ok("aarch64") => "arm64",
        Ok("x86") => "x86",
        _ => "x64",
    };

    if let Ok(sdk_dir) = env::var("WindowsSdkDir")
        && let Some(found) = scan_windows_kits_bin(&PathBuf::from(sdk_dir).join("bin"), arch_dir)
    {
        return Some(found);
    }

    for env_key in ["ProgramFiles(x86)", "ProgramFiles"] {
        if let Ok(base) = env::var(env_key) {
            let kits_bin = Path::new(&base).join("Windows Kits").join("10").join("bin");
            if let Some(found) = scan_windows_kits_bin(&kits_bin, arch_dir) {
                return Some(found);
            }
        }
    }

    None
}

fn scan_windows_kits_bin(kits_bin: &Path, arch_dir: &str) -> Option<PathBuf> {
    let direct = kits_bin.join(arch_dir).join("rc.exe");
    if direct.is_file() {
        return Some(direct);
    }

    let entries = fs::read_dir(kits_bin).ok()?;
    let mut versions: Vec<PathBuf> = entries
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| path.is_dir())
        .collect();
    versions.sort();
    versions.reverse();

    for ver_dir in versions {
        let candidate = ver_dir.join(arch_dir).join("rc.exe");
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}
