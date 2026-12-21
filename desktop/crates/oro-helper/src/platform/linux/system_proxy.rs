use std::path::Path;
use std::process::Command;

use crate::error::HelperError;
use crate::platform::{SystemProxyBackend, SystemProxySnapshot, UserContext};

#[derive(Debug, Default)]
pub struct LinuxSystemProxyBackend;

impl SystemProxyBackend for LinuxSystemProxyBackend {
    fn capture(&self, user: &UserContext) -> Result<SystemProxySnapshot, HelperError> {
        Ok(SystemProxySnapshot {
            captured: true,
            platform: "linux".to_string(),
            user_sid: user.uid.map(|uid| uid.to_string()),
            linux_gnome_mode: gsettings_get(user.uid, "org.gnome.system.proxy", "mode"),
            linux_gnome_http_host: gsettings_get(user.uid, "org.gnome.system.proxy.http", "host"),
            linux_gnome_http_port: gsettings_get(user.uid, "org.gnome.system.proxy.http", "port"),
            linux_gnome_https_host: gsettings_get(user.uid, "org.gnome.system.proxy.https", "host"),
            linux_gnome_https_port: gsettings_get(user.uid, "org.gnome.system.proxy.https", "port"),
            linux_gnome_socks_host: gsettings_get(user.uid, "org.gnome.system.proxy.socks", "host"),
            linux_gnome_socks_port: gsettings_get(user.uid, "org.gnome.system.proxy.socks", "port"),
            linux_gnome_ignore_hosts: gsettings_get(
                user.uid,
                "org.gnome.system.proxy",
                "ignore-hosts",
            ),
            ..SystemProxySnapshot::default()
        })
    }

    fn apply(
        &self,
        listen_addr: &str,
        bypass_list: &[String],
        user: &UserContext,
    ) -> Result<(), HelperError> {
        let (host, port) = split_host_port(listen_addr)?;
        let quoted_host = format!("'{host}'");
        gsettings_set(user.uid, "org.gnome.system.proxy", "mode", "'manual'")?;
        gsettings_set(
            user.uid,
            "org.gnome.system.proxy.http",
            "host",
            &quoted_host,
        )?;
        gsettings_set(user.uid, "org.gnome.system.proxy.http", "port", &port)?;
        gsettings_set(
            user.uid,
            "org.gnome.system.proxy.https",
            "host",
            &quoted_host,
        )?;
        gsettings_set(user.uid, "org.gnome.system.proxy.https", "port", &port)?;
        gsettings_set(
            user.uid,
            "org.gnome.system.proxy.socks",
            "host",
            &quoted_host,
        )?;
        gsettings_set(user.uid, "org.gnome.system.proxy.socks", "port", &port)?;

        let formatted_bypass = format_gsettings_list(bypass_list);
        gsettings_set(
            user.uid,
            "org.gnome.system.proxy",
            "ignore-hosts",
            &formatted_bypass,
        )?;
        Ok(())
    }

    fn restore(&self, snapshot: &SystemProxySnapshot) -> Result<(), HelperError> {
        let uid = snapshot
            .user_sid
            .as_deref()
            .and_then(|raw| raw.parse::<u32>().ok());
        let mode = snapshot.linux_gnome_mode.as_deref().unwrap_or("'none'");
        gsettings_set(uid, "org.gnome.system.proxy", "mode", mode)?;
        if let Some(host) = &snapshot.linux_gnome_http_host {
            gsettings_set(uid, "org.gnome.system.proxy.http", "host", host)?;
        }
        if let Some(port) = &snapshot.linux_gnome_http_port {
            gsettings_set(uid, "org.gnome.system.proxy.http", "port", port)?;
        }
        if let Some(host) = &snapshot.linux_gnome_https_host {
            gsettings_set(uid, "org.gnome.system.proxy.https", "host", host)?;
        }
        if let Some(port) = &snapshot.linux_gnome_https_port {
            gsettings_set(uid, "org.gnome.system.proxy.https", "port", port)?;
        }
        if let Some(host) = &snapshot.linux_gnome_socks_host {
            gsettings_set(uid, "org.gnome.system.proxy.socks", "host", host)?;
        }
        if let Some(port) = &snapshot.linux_gnome_socks_port {
            gsettings_set(uid, "org.gnome.system.proxy.socks", "port", port)?;
        }
        if let Some(ignore) = &snapshot.linux_gnome_ignore_hosts {
            gsettings_set(uid, "org.gnome.system.proxy", "ignore-hosts", ignore)?;
        }
        Ok(())
    }

    fn clear_blind(&self, user: &UserContext) -> Result<(), HelperError> {
        gsettings_set(user.uid, "org.gnome.system.proxy", "mode", "'none'")
    }
}

fn build_gsettings_command(target_uid: Option<u32>) -> Command {
    let mut cmd = Command::new("gsettings");
    if let Some(uid) = target_uid {
        let bus_path = format!("/run/user/{uid}/bus");
        if Path::new(&bus_path).exists() {
            cmd.env("DBUS_SESSION_BUS_ADDRESS", format!("unix:path={bus_path}"));
            cmd.env("XDG_RUNTIME_DIR", format!("/run/user/{uid}"));
        }
    }
    cmd
}

fn gsettings_get(target_uid: Option<u32>, schema: &str, key: &str) -> Option<String> {
    let output = build_gsettings_command(target_uid)
        .args(["get", schema, key])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

fn gsettings_set(
    target_uid: Option<u32>,
    schema: &str,
    key: &str,
    value: &str,
) -> Result<(), HelperError> {
    let output = build_gsettings_command(target_uid)
        .args(["set", schema, key, value])
        .output()
        .map_err(|err| HelperError::Network(format!("failed to invoke gsettings: {err}")))?;
    if !output.status.success() {
        return Err(HelperError::Network(format!(
            "gsettings set {schema} {key} failed: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        )));
    }
    Ok(())
}

fn format_gsettings_list(entries: &[String]) -> String {
    let mut items = Vec::with_capacity(entries.len().max(2));
    for entry in entries {
        let cleaned = entry.trim().replace('\'', "");
        if !cleaned.is_empty() {
            items.push(format!("'{cleaned}'"));
        }
    }
    if items.is_empty() {
        items.push("'localhost'".to_string());
        items.push("'127.0.0.0/8'".to_string());
    }
    format!("[{}]", items.join(", "))
}

fn split_host_port(addr: &str) -> Result<(&str, String), HelperError> {
    let (host, port_raw) = addr.rsplit_once(':').ok_or_else(|| {
        HelperError::InvalidInput(format!("listen_addr '{addr}' must be in host:port format"))
    })?;
    let port: u16 = port_raw
        .parse()
        .map_err(|_| HelperError::InvalidInput(format!("invalid port in listen_addr '{addr}'")))?;
    Ok((host.trim_matches(['[', ']']), port.to_string()))
}
