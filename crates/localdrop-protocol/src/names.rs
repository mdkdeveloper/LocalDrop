//! Safe handling of file names received from peers.

/// Turns a peer-supplied relative path into safe path components.
///
/// - splits on `/` and `\`;
/// - drops empty, `.` and `..` components (no directory traversal);
/// - strips characters invalid on Windows/Android/iOS file systems and control chars;
/// - neutralizes Windows reserved names (`CON`, `NUL`, `COM1`, ...);
/// - returns `None` if nothing usable remains.
pub fn sanitize_file_name(name: &str) -> Option<Vec<String>> {
    let parts: Vec<String> = name
        .split(['/', '\\'])
        .filter(|p| !p.is_empty() && *p != "." && *p != "..")
        .filter_map(sanitize_component)
        .collect();
    if parts.is_empty() { None } else { Some(parts) }
}

fn sanitize_component(part: &str) -> Option<String> {
    let cleaned: String = part
        .chars()
        .filter(|c| !c.is_control() && !matches!(c, '<' | '>' | ':' | '"' | '|' | '?' | '*'))
        .collect();
    let cleaned = cleaned
        .trim_end_matches([' ', '.'])
        .trim_start()
        .to_string();
    if cleaned.is_empty() || cleaned == "." || cleaned == ".." {
        return None;
    }
    Some(if is_reserved_name(&cleaned) {
        format!("_{cleaned}")
    } else {
        cleaned
    })
}

/// A device name from a peer, fit to show: no control or text-direction characters
/// (which could make one name look like another), trimmed, at most
/// [`MAX_DEVICE_NAME_CHARS`](crate::MAX_DEVICE_NAME_CHARS) characters, and
/// `"Unnamed device"` if nothing is left.
pub fn clean_device_name(name: &str) -> String {
    let cleaned: String = name
        .chars()
        .filter(|c| {
            !c.is_control()
                && !matches!(
                    c,
                    '\u{200E}' | '\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}'
                )
        })
        .collect();
    let cut: String = cleaned
        .trim()
        .chars()
        .take(crate::MAX_DEVICE_NAME_CHARS)
        .collect();
    match cut.trim_end() {
        "" => "Unnamed device".to_owned(),
        s => s.to_owned(),
    }
}

/// Whether Windows treats `name` as a device rather than a file, with or without an
/// extension: `CON`, `PRN`, `AUX`, `NUL`, `CONIN$`, `CONOUT$`, `COM0`–`COM9` and
/// `LPT0`–`LPT9` (also with the superscript digits `¹ ² ³`). Trailing spaces before the
/// extension don't help (`NUL .txt` is a device too).
pub fn is_reserved_name(name: &str) -> bool {
    let stem = name
        .split('.')
        .next()
        .unwrap_or("")
        .trim_end()
        .to_uppercase();
    if matches!(
        stem.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) {
        return true;
    }
    let Some(digit) = stem
        .strip_prefix("COM")
        .or_else(|| stem.strip_prefix("LPT"))
    else {
        return false;
    };
    let mut chars = digit.chars();
    matches!(
        (chars.next(), chars.next()),
        (Some('0'..='9' | '¹' | '²' | '³'), None)
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn traversal_removed() {
        assert_eq!(
            sanitize_file_name("../../etc/passwd").unwrap(),
            ["etc", "passwd"]
        );
        assert_eq!(sanitize_file_name("..\\..\\win.ini").unwrap(), ["win.ini"]);
        assert_eq!(
            sanitize_file_name("/abs/path.txt").unwrap(),
            ["abs", "path.txt"]
        );
    }

    #[test]
    fn bad_chars_and_reserved() {
        assert_eq!(sanitize_file_name("a:b?.txt").unwrap(), ["ab.txt"]);
        assert_eq!(sanitize_file_name("CON.txt").unwrap(), ["_CON.txt"]);
        assert_eq!(sanitize_file_name("name. ").unwrap(), ["name"]);
        for device in [
            "conin$",
            "CONOUT$.log",
            "COM¹",
            "lpt³.txt",
            "NUL .txt",
            "com0",
        ] {
            assert_eq!(
                sanitize_file_name(device).unwrap(),
                [format!("_{device}")],
                "{device}"
            );
        }
        for fine in ["COM10", "console.txt", "LPT", "nul-points", "COMa"] {
            assert_eq!(sanitize_file_name(fine).unwrap(), [fine], "{fine}");
        }
    }

    #[test]
    fn device_names_are_cleaned() {
        assert_eq!(clean_device_name("  Desk PC \n"), "Desk PC");
        assert_eq!(clean_device_name("Desk\u{202E}CP"), "DeskCP");
        assert_eq!(clean_device_name("\u{0}\u{2066}"), "Unnamed device");
        assert_eq!(clean_device_name(&"й".repeat(500)).chars().count(), 64);
    }

    #[test]
    fn empty_rejected() {
        assert!(sanitize_file_name("").is_none());
        assert!(sanitize_file_name("../..").is_none());
        assert!(sanitize_file_name("???").is_none());
    }
}
