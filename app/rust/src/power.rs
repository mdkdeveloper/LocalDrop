//! Whether this computer has a battery, to tell a laptop from a desktop on systems
//! where the core can't (Windows, macOS). Linux is handled in the core.

/// `Some(true)` with a battery, `Some(false)` without, `None` where unknown.
pub fn has_battery() -> Option<bool> {
    imp::has_battery()
}

#[cfg(windows)]
mod imp {
    #[repr(C)]
    #[derive(Default)]
    struct SystemPowerStatus {
        ac_line_status: u8,
        battery_flag: u8,
        battery_life_percent: u8,
        system_status_flag: u8,
        battery_life_time: u32,
        battery_full_life_time: u32,
    }

    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn GetSystemPowerStatus(status: *mut SystemPowerStatus) -> i32;
    }

    pub fn has_battery() -> Option<bool> {
        let mut s = SystemPowerStatus::default();
        // SAFETY: `s` is a valid, writable SYSTEM_POWER_STATUS.
        if unsafe { GetSystemPowerStatus(&mut s) } == 0 {
            return None;
        }
        match s.battery_flag {
            255 => None,             // unknown status
            f => Some(f & 128 == 0), // 128 = no system battery
        }
    }
}

#[cfg(target_os = "macos")]
mod imp {
    pub fn has_battery() -> Option<bool> {
        let out = std::process::Command::new("/usr/bin/pmset")
            .args(["-g", "batt"])
            .output()
            .ok()?;
        Some(String::from_utf8_lossy(&out.stdout).contains("InternalBattery"))
    }
}

#[cfg(not(any(windows, target_os = "macos")))]
mod imp {
    pub fn has_battery() -> Option<bool> {
        None
    }
}
