use std::fs::{self, File};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use serde::{Deserialize, Serialize};
use tsubasax_ipc::{InboundMode, NetworkSnapshotInfo};

use crate::error::HelperError;
use crate::platform::{SystemProxySnapshot, TunNetworkSnapshot};

pub const SNAPSHOT_SCHEMA_VERSION: u32 = 1;
static TEMP_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PersistedNetworkSnapshot {
    pub schema_version: u32,
    pub snapshot_id: String,
    pub captured_at_ms: u64,
    pub helper_pid: u32,
    pub core_pid: Option<u32>,
    pub core_binary_name: Option<String>,
    pub target_user_sid: Option<String>,
    pub active_inbound_mode: InboundMode,
    pub system_proxy: SystemProxySnapshot,
    pub tun_network: TunNetworkSnapshot,
}

impl PersistedNetworkSnapshot {
    #[must_use]
    pub fn to_info(&self) -> NetworkSnapshotInfo {
        NetworkSnapshotInfo {
            snapshot_id: self.snapshot_id.clone(),
            captured_at_ms: self.captured_at_ms,
            has_system_proxy: self.system_proxy.captured,
            has_dns: self.tun_network.has_dns,
            has_routes: self.tun_network.has_routes,
        }
    }
}

#[derive(Debug, Clone)]
pub struct SnapshotStore {
    path: PathBuf,
}

impl SnapshotStore {
    #[must_use]
    pub const fn new(path: PathBuf) -> Self {
        Self { path }
    }

    #[must_use]
    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn load(&self) -> Result<Option<PersistedNetworkSnapshot>, HelperError> {
        let data = match fs::read(&self.path) {
            Ok(data) => data,
            Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(err) => {
                return Err(HelperError::Snapshot(format!(
                    "failed to read snapshot '{}': {err}",
                    self.path.display()
                )));
            }
        };
        let parsed: PersistedNetworkSnapshot = serde_json::from_slice(&data).map_err(|err| {
            HelperError::Snapshot(format!(
                "corrupted network snapshot '{}': {err}",
                self.path.display()
            ))
        })?;
        if parsed.schema_version != SNAPSHOT_SCHEMA_VERSION {
            return Err(HelperError::Snapshot(format!(
                "unsupported snapshot schema version {} (expected {SNAPSHOT_SCHEMA_VERSION})",
                parsed.schema_version
            )));
        }
        Ok(Some(parsed))
    }

    pub fn save_atomic(&self, snapshot: &PersistedNetworkSnapshot) -> Result<(), HelperError> {
        let encoded = serde_json::to_vec_pretty(snapshot)
            .map_err(|err| HelperError::Snapshot(format!("failed to encode snapshot: {err}")))?;
        atomic_write_private_file(&self.path, &encoded)
            .map_err(|err| HelperError::Snapshot(format!("failed to persist snapshot: {err}")))
    }

    pub fn remove(&self) -> Result<(), HelperError> {
        match fs::remove_file(&self.path) {
            Ok(()) => Ok(()),
            Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
            Err(err) => Err(HelperError::Snapshot(format!(
                "failed to remove snapshot '{}': {err}",
                self.path.display()
            ))),
        }
    }
}

pub fn atomic_write_private_file(target: &Path, data: &[u8]) -> io::Result<()> {
    if let Some(parent) = target.parent() {
        if !parent.as_os_str().is_empty() {
            ensure_private_dir(parent)?;
        }
    }

    let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let file_name = target
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("state");
    let tmp_path = target.with_file_name(format!(".{file_name}.tmp.{}.{seq}", std::process::id()));

    let mut file = create_private_file(&tmp_path)?;
    #[cfg(windows)]
    if let Err(err) = apply_windows_private_dacl(&tmp_path) {
        drop(file);
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }

    if let Err(err) = file.write_all(data).and_then(|()| file.sync_all()) {
        drop(file);
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }
    drop(file);

    if let Err(err) = replace_file_atomic(&tmp_path, target) {
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }
    #[cfg(windows)]
    apply_windows_private_dacl(target)?;

    #[cfg(unix)]
    if let Some(parent) = target.parent() {
        if !parent.as_os_str().is_empty() {
            if let Ok(dir) = File::open(parent) {
                let _ = dir.sync_all();
            }
        }
    }

    Ok(())
}

pub fn ensure_private_dir(dir: &Path) -> io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};

        if dir.exists() {
            let meta = fs::symlink_metadata(dir)?;
            if !meta.file_type().is_dir() {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    format!("private state path '{}' is not a directory", dir.display()),
                ));
            }
            let current_uid = rustix::process::geteuid().as_raw();
            if meta.uid() != current_uid && meta.uid() != 0 {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    format!(
                        "private state directory '{}' has untrusted owner uid {}",
                        dir.display(),
                        meta.uid()
                    ),
                ));
            }
            fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
        } else {
            fs::DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(dir)?;
        }
        Ok(())
    }
    #[cfg(windows)]
    {
        fs::create_dir_all(dir)?;
        apply_windows_private_dacl(dir)?;
        Ok(())
    }
}

fn create_private_file(path: &Path) -> io::Result<File> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;

        fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(path)
    }
    #[cfg(not(unix))]
    {
        fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(path)
    }
}

// Restrict Windows helper state directories and secret runtime configs strictly to SYSTEM,
// Builtin Administrators, and the current process owner, stripping inherited Users read access.
#[cfg(windows)]
fn apply_windows_private_dacl(path: &Path) -> io::Result<()> {
    use std::fmt::Write as _;
    use std::os::windows::ffi::OsStrExt;
    use std::ptr;

    use tsubasax_ipc::transport::{SYSTEM_SID, current_process_user_sid};
    use windows_sys::Win32::Foundation::{ERROR_SUCCESS, FALSE, HLOCAL, LocalFree};
    use windows_sys::Win32::Security::Authorization::{
        ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1, SE_FILE_OBJECT,
        SetNamedSecurityInfoW,
    };
    use windows_sys::Win32::Security::{
        ACL, DACL_SECURITY_INFORMATION, GetSecurityDescriptorDacl,
        PROTECTED_DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR,
    };

    struct LocalMemGuard(HLOCAL);
    impl Drop for LocalMemGuard {
        fn drop(&mut self) {
            if !self.0.is_null() {
                // SAFETY: Allocated by ConvertStringSecurityDescriptorToSecurityDescriptorW.
                #[allow(unsafe_code)]
                unsafe {
                    let _ = LocalFree(self.0);
                }
            }
        }
    }

    let mut sddl = String::from("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)");
    if let Ok(current_sid) = current_process_user_sid() {
        if !current_sid.eq_ignore_ascii_case(SYSTEM_SID) {
            let _ = write!(sddl, "(A;OICI;FA;;;{current_sid})");
        }
    }

    let wide_sddl: Vec<u16> = sddl.encode_utf16().chain(std::iter::once(0)).collect();
    let mut sd_ptr: PSECURITY_DESCRIPTOR = ptr::null_mut();
    // SAFETY: `wide_sddl` is NUL-terminated UTF-16; Win32 allocates `sd_ptr` on success.
    #[allow(unsafe_code)]
    let ok = unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            wide_sddl.as_ptr(),
            SDDL_REVISION_1,
            &raw mut sd_ptr,
            ptr::null_mut(),
        )
    };
    if ok == FALSE {
        return Err(io::Error::last_os_error());
    }
    let _sd_guard = LocalMemGuard(sd_ptr);

    let mut dacl_present: i32 = FALSE;
    let mut dacl_defaulted: i32 = FALSE;
    let mut dacl_ptr: *mut ACL = ptr::null_mut();
    // SAFETY: `sd_ptr` is a valid security descriptor owned for this scope.
    #[allow(unsafe_code)]
    let got_dacl = unsafe {
        GetSecurityDescriptorDacl(
            sd_ptr,
            &raw mut dacl_present,
            &raw mut dacl_ptr,
            &raw mut dacl_defaulted,
        )
    };
    if got_dacl == FALSE || dacl_present == FALSE || dacl_ptr.is_null() {
        return Err(io::Error::other(
            "failed to extract DACL from private security descriptor",
        ));
    }

    let wide_path: Vec<u16> = path
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();
    // SAFETY: `wide_path` is NUL-terminated UTF-16 and `dacl_ptr` points inside live `sd_ptr`.
    #[allow(unsafe_code)]
    let status = unsafe {
        SetNamedSecurityInfoW(
            wide_path.as_ptr(),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
            ptr::null_mut(),
            ptr::null_mut(),
            dacl_ptr,
            ptr::null(),
        )
    };
    if status != ERROR_SUCCESS {
        return Err(io::Error::from_raw_os_error(
            i32::try_from(status).unwrap_or(5),
        ));
    }
    Ok(())
}

#[cfg(windows)]
fn replace_file_atomic(src: &Path, dst: &Path) -> io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Foundation::FALSE;
    use windows_sys::Win32::Storage::FileSystem::{
        MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH, MoveFileExW,
    };

    let src_wide: Vec<u16> = src
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();
    let dst_wide: Vec<u16> = dst
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();
    // SAFETY: Both `src_wide` and `dst_wide` are NUL-terminated UTF-16 slices live for the call duration.
    #[allow(unsafe_code)]
    let ok = unsafe {
        MoveFileExW(
            src_wide.as_ptr(),
            dst_wide.as_ptr(),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
        )
    };
    if ok == FALSE {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(not(windows))]
fn replace_file_atomic(src: &Path, dst: &Path) -> io::Result<()> {
    fs::rename(src, dst)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn snapshot_store_roundtrip_atomic_overwrite_and_remove() {
        let Ok(dir) = tempfile::tempdir() else {
            panic!("failed to create temp dir");
        };
        let store = SnapshotStore::new(dir.path().join("state").join("network-snapshot.json"));
        assert!(matches!(store.load(), Ok(None)));

        let snap_v1 = PersistedNetworkSnapshot {
            schema_version: SNAPSHOT_SCHEMA_VERSION,
            snapshot_id: "snap-1".to_string(),
            captured_at_ms: 1_700_000_000_000,
            helper_pid: 100,
            core_pid: Some(200),
            core_binary_name: Some("tsubasax-core.exe".to_string()),
            target_user_sid: Some("S-1-5-21-1-2-3-1001".to_string()),
            active_inbound_mode: InboundMode::SystemProxy {
                listen_addr: "127.0.0.1:7890".to_string(),
                bypass_list: vec!["localhost".to_string()],
            },
            system_proxy: SystemProxySnapshot::default(),
            tun_network: TunNetworkSnapshot::default(),
        };
        assert!(store.save_atomic(&snap_v1).is_ok());

        #[cfg(windows)]
        {
            let Ok(dacl) = crate::security::read_windows_file_dacl_sddl(store.path()) else {
                panic!("failed to inspect persisted snapshot DACL");
            };
            assert!(
                dacl.starts_with("D:P") || dacl.starts_with("D:PAI"),
                "expected protected DACL on Windows private state file, got {dacl}"
            );
            assert!(
                !dacl.contains(";;;BU)") && !dacl.contains(";;;WD)") && !dacl.contains(";;;AU)"),
                "private state file must not grant broad Users/Everyone access: {dacl}"
            );
        }

        let Ok(Some(loaded)) = store.load() else {
            panic!("expected persisted snapshot");
        };
        assert_eq!(loaded, snap_v1);

        let mut snap_v2 = snap_v1;
        snap_v2.snapshot_id = "snap-2".to_string();
        assert!(store.save_atomic(&snap_v2).is_ok());
        assert_eq!(store.load().ok().flatten(), Some(snap_v2));

        assert!(store.remove().is_ok());
        assert!(matches!(store.load(), Ok(None)));
    }

    #[test]
    fn snapshot_store_reports_corrupted_json() {
        let Ok(dir) = tempfile::tempdir() else {
            panic!("failed to create temp dir");
        };
        let path = dir.path().join("network-snapshot.json");
        assert!(fs::write(&path, b"{corrupt").is_ok());
        let store = SnapshotStore::new(path);
        assert!(matches!(store.load(), Err(HelperError::Snapshot(_))));
    }
}
