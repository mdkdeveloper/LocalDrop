//! The platform a device runs on and its form factor, sent in
//! [`ControlMessage::DeviceInfo`] so that other devices can show a matching icon (the
//! device shape from the form factor, the logo from the platform).
//!
//! Form factor: `phone`, `tablet`, `laptop`, `desktop`, or empty when unknown. Systems
//! where the core can't tell by itself have the app say it ([`set_form_factor`]).
//!
//! The value is a short lowercase string: `windows`, `macos`, `linux`, `android`, `ios`,
//! or `linux:<distro>` with the `ID` from `/etc/os-release` (`linux:ubuntu`,
//! `linux:steamos`, …; `linux:omarchy` for Arch with Omarchy installed). Receivers
//! treat values they don't know as an unknown platform, so new ones need no protocol
//! change.
//!
//! [`ControlMessage::DeviceInfo`]: crate::ControlMessage::DeviceInfo

/// Longest platform string kept; longer ones are cut.
pub const MAX_PLATFORM_LEN: usize = 32;

/// The form factor the app set, over [`local_form_factor`]'s own guess.
static FORM_FACTOR: std::sync::RwLock<Option<String>> = std::sync::RwLock::new(None);

/// Sets (or, with `None`, clears) the form factor this device reports: the app knows
/// a tablet from a phone by its screen, and a laptop by its battery on systems the core
/// can't ask. Takes effect for connections made afterwards.
pub fn set_form_factor(form: Option<String>) {
    let form = form.map(|f| clean_platform(&f)).filter(|f| !f.is_empty());
    *FORM_FACTOR.write().unwrap_or_else(|e| e.into_inner()) = form;
}

/// This device's form factor: the one the app set, else a guess (`phone` on Android
/// and iOS, Linux by its chassis and battery), else empty.
pub fn local_form_factor() -> String {
    if let Some(f) = FORM_FACTOR
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
    {
        return f;
    }
    if cfg!(any(target_os = "android", target_os = "ios")) {
        "phone".into()
    } else if cfg!(target_os = "linux") {
        linux_form_factor().unwrap_or_default().into()
    } else {
        String::new()
    }
}

/// Linux: the DMI chassis type, else whether there is a battery.
fn linux_form_factor() -> Option<&'static str> {
    let chassis = std::fs::read_to_string("/sys/class/dmi/id/chassis_type").ok();
    if let Some(form) = chassis.and_then(|c| chassis_form(c.trim().parse().ok()?)) {
        return Some(form);
    }
    let batteries = std::fs::read_dir("/sys/class/power_supply").ok()?;
    let battery = batteries.flatten().any(|e| {
        std::fs::read_to_string(e.path().join("type")).is_ok_and(|t| t.trim() == "Battery")
    });
    Some(if battery { "laptop" } else { "desktop" })
}

/// SMBIOS chassis types.
fn chassis_form(t: u8) -> Option<&'static str> {
    match t {
        3..=7 | 13 | 15 | 16 | 24 | 35 | 36 => Some("desktop"),
        8..=10 | 14 | 31 | 32 => Some("laptop"),
        11 | 30 => Some("tablet"),
        _ => None,
    }
}

/// This device's platform.
pub fn local_platform() -> String {
    if cfg!(target_os = "android") {
        "android".into()
    } else if cfg!(target_os = "ios") {
        "ios".into()
    } else if cfg!(target_os = "macos") {
        "macos".into()
    } else if cfg!(windows) {
        "windows".into()
    } else if cfg!(target_os = "linux") {
        match linux_distro() {
            Some(d) => format!("linux:{d}"),
            None => "linux".into(),
        }
    } else {
        std::env::consts::OS.into()
    }
}

/// The distribution's `ID` (or `omarchy`), cleaned.
fn linux_distro() -> Option<String> {
    let text = ["/etc/os-release", "/usr/lib/os-release"]
        .iter()
        .find_map(|p| std::fs::read_to_string(p).ok())?;
    let id = os_release_id(&text)?;
    if id == "arch" && omarchy_installed() {
        return Some("omarchy".into());
    }
    Some(id)
}

/// Omarchy keeps Arch's os-release; it is told apart by its own folder.
fn omarchy_installed() -> bool {
    std::env::var_os("HOME").is_some_and(|h| {
        std::path::Path::new(&h)
            .join(".local/share/omarchy")
            .is_dir()
    }) || std::path::Path::new("/usr/share/omarchy").is_dir()
}

/// `ID=…` from an os-release file.
fn os_release_id(text: &str) -> Option<String> {
    let v = text
        .lines()
        .find_map(|l| l.trim().strip_prefix("ID="))?
        .trim()
        .trim_matches(['"', '\'']);
    let id = clean_platform(v);
    (!id.is_empty()).then_some(id)
}

/// Keeps only `a-z 0-9 : . _ -`, lowercased, at most [`MAX_PLATFORM_LEN`] bytes.
pub fn clean_platform(s: &str) -> String {
    s.chars()
        .map(|c| c.to_ascii_lowercase())
        .filter(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || ":._-".contains(*c))
        .take(MAX_PLATFORM_LEN)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_os_release_id() {
        let text = "NAME=\"SteamOS\"\nID=steamos\nID_LIKE=arch\n";
        assert_eq!(os_release_id(text).as_deref(), Some("steamos"));
        assert_eq!(os_release_id("ID=\"ubuntu\"").as_deref(), Some("ubuntu"));
        assert_eq!(os_release_id("ID_LIKE=debian\n").as_deref(), None);
    }

    #[test]
    fn cleans_values() {
        assert_eq!(clean_platform("Linux:Ubuntu"), "linux:ubuntu");
        assert_eq!(clean_platform("a b\u{202E}c"), "abc");
        assert_eq!(clean_platform(&"x".repeat(100)).len(), MAX_PLATFORM_LEN);
    }

    #[test]
    fn chassis_types() {
        assert_eq!(chassis_form(3), Some("desktop"));
        assert_eq!(chassis_form(10), Some("laptop"));
        assert_eq!(chassis_form(30), Some("tablet"));
        assert_eq!(chassis_form(1), None);
    }

    #[test]
    fn local_is_clean() {
        let p = local_platform();
        assert!(!p.is_empty());
        assert_eq!(clean_platform(&p), p);
    }
}
