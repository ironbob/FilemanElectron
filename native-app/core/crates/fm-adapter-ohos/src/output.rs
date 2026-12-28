//! Parse the hdc command-line protocol separately from process management.
use fm_model::{CoreError, FileKind};

pub const EXIT_MARKER: &str = "__FM_OHOS_EXIT__";

pub fn valid_target(key: &str) -> bool {
    !key.is_empty()
        && !key.starts_with('-')
        && key.len() <= 256
        && key
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b":._-".contains(&b))
}

pub fn targets(text: &str) -> Vec<String> {
    let mut keys = Vec::new();
    for key in text.lines().map(str::trim) {
        if valid_target(key) && !keys.iter().any(|item| item == key) {
            keys.push(key.to_owned());
        }
    }
    keys
}

fn protocol(detail: &str) -> CoreError {
    CoreError::Protocol {
        detail: format!("hdc: {detail}"),
    }
}

/// A successful hdc host exit does not establish that the device operation
/// succeeded. Only accept the trailing status appended by the wrapper.
pub fn shell_output(text: &str) -> Result<&str, CoreError> {
    let (payload, code) = text
        .rsplit_once(EXIT_MARKER)
        .ok_or_else(|| protocol("missing command status"))?;
    let payload = payload
        .strip_suffix("\r\n")
        .or_else(|| payload.strip_suffix('\n'))
        .ok_or_else(|| protocol("missing command status separator"))?;
    let status = code
        .trim_end_matches(['\r', '\n'])
        .parse::<u8>()
        .map_err(|_| protocol("invalid command status"))?;
    if status != 0 {
        return Err(protocol(&format!("device command exited with {status}")));
    }
    Ok(payload)
}

pub(crate) fn install_result(stdout: &str, stderr: &str) -> Result<(), CoreError> {
    let mut success = false;
    for line in stdout.lines().chain(stderr.lines()) {
        // Ignore echoed package paths. A filename can itself contain "Success".
        let lower = line.trim().to_ascii_lowercase();
        let result = lower
            .rsplit_once("msg:")
            .map_or(lower.as_str(), |(_, s)| s)
            .trim();
        if lower.starts_with("[fail]")
            || lower.starts_with("[error]")
            || result.starts_with("error")
            || result.contains("failed")
            || result.starts_with("fail")
        {
            return Err(CoreError::Io {
                detail: line.trim().chars().take(300).collect(),
            });
        }
        success |= matches!(
            result.trim_end_matches('.'),
            "install bundle successfully" | "success"
        );
    }
    if success {
        Ok(())
    } else {
        Err(CoreError::Io {
            detail: "HAP_INSTALL_FAILED".into(),
        })
    }
}

#[test]
fn check_install_response() {
    for text in [
        "[Info]App install path:/tmp/a.hap, msg:install bundle successfully.\r\n",
        "Success",
        "install bundle successfully",
    ] {
        assert!(install_result(text, "").is_ok());
        assert!(install_result("", text).is_ok());
        assert!(install_result(text, "[Fail] busy").is_err());
    }
    for text in [
        "",
        "not Success",
        "path:/tmp/Success.hap",
        "[Fail] msg:Success",
        "error: failed to install bundle. code:9568322",
    ] {
        assert!(install_result(text, "").is_err());
    }
}

#[derive(Debug, PartialEq, Eq)]
pub struct StatRow<'a> {
    pub path: &'a str,
    pub kind: FileKind,
    pub bytes: u64,
    pub seconds: i64,
    pub mode: u32,
}

/// Device stat format: %n|%F|%s|%Y|%a. Split from the right to preserve
/// vertical bars and whitespace in paths. Never infer a path by row order.
pub fn stat_row(line: &str) -> Result<StatRow<'_>, CoreError> {
    let mut parts = line.trim_end_matches('\r').rsplitn(5, '|');
    let bad = || protocol("invalid stat row");
    let mode = u32::from_str_radix(parts.next().ok_or_else(bad)?, 8).map_err(|_| bad())?;
    let seconds = parts
        .next()
        .ok_or_else(bad)?
        .parse::<i64>()
        .map_err(|_| bad())?;
    let bytes = parts
        .next()
        .ok_or_else(bad)?
        .parse::<u64>()
        .map_err(|_| bad())?;
    let kind = match parts.next().ok_or_else(bad)? {
        "regular file" | "regular empty file" => FileKind::File,
        "directory" => FileKind::Dir,
        "symbolic link" | "link" => FileKind::Symlink,
        _ => return Err(protocol("unsupported file kind")),
    };
    let path = parts.next().ok_or_else(bad)?;
    if !path.starts_with('/') || path.contains(['\r', '\n', '\0']) || mode > 0o7777 {
        return Err(bad());
    }
    Ok(StatRow {
        path,
        kind,
        bytes,
        seconds,
        mode,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn target_list_handles_usb_network_and_status_lines() {
        assert!(targets("[Empty]\r\n[I] No device\n").is_empty());
        assert_eq!(
            targets("[I] Connected\nUSB-123\r\n127.0.0.1:5555\nUSB-123\n-t\n"),
            ["USB-123", "127.0.0.1:5555"]
        );
    }

    #[test]
    fn exit_status_is_required_even_on_host_success() {
        assert_eq!(
            shell_output("entry__FM_OHOS_EXIT__1\r\n__FM_OHOS_EXIT__0\r\n").unwrap(),
            "entry__FM_OHOS_EXIT__1"
        );
        for invalid in [
            "",
            "file__FM_OHOS_EXIT__0",
            "\n__FM_OHOS_EXIT__1",
            "\n__FM_OHOS_EXIT__0oops",
        ] {
            assert!(shell_output(invalid).is_err());
        }
    }

    #[test]
    fn stat_preserves_names_and_64_bit_sizes() {
        let row = stat_row("/storage/中文|a b |regular file|8589934593|1723766401|0644\r").unwrap();
        assert_eq!(row.path, "/storage/中文|a b ");
        assert_eq!(row.mode, 0o644);
        assert_eq!(row.bytes, 8589934593);
        assert_eq!(
            stat_row("/empty|regular empty file|0|0|600").unwrap().kind,
            FileKind::File
        );
        assert_eq!(
            stat_row("/d|directory|4096|0|755").unwrap().kind,
            FileKind::Dir
        );
        assert_eq!(
            stat_row("/l|symbolic link|4|0|777").unwrap().kind,
            FileKind::Symlink
        );
        for invalid in [
            "/dev/x|block special|0|0|600",
            "/a|regular file|1|2|888",
            "partial",
            "/a|regular file|-1|2|644",
        ] {
            assert!(stat_row(invalid).is_err());
        }
    }
}
