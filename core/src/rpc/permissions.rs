//! Permission checks are read-only unless a specific capability was requested by the user.
use serde_json::{json, Value};

#[derive(Debug, PartialEq)]
pub(super) enum Permission {
    ScreenRecording,
    Accessibility,
}

impl Permission {
    pub(super) fn parse(value: Option<&str>) -> Result<Self, String> {
        match value {
            Some("screen_recording") => Ok(Self::ScreenRecording),
            Some("accessibility") => Ok(Self::Accessibility),
            _ => Err("Choose screen_recording or accessibility".into()),
        }
    }
}

pub(super) fn report(request: Option<Permission>) -> Value {
    match request {
        Some(Permission::ScreenRecording) => {
            crate::platform::macos::is_can_screen_recording(true);
        }
        Some(Permission::Accessibility) => {
            // Some macOS releases separate app automation from event posting.
            // Ask for the missing permission, then recheck the running process.
            if !crate::platform::macos::is_process_trusted(false) {
                crate::platform::macos::is_process_trusted(true);
            } else if !crate::login_helper::status().post_event_access {
                crate::login_helper::request_local_input_permission();
            }
        }
        None => {}
    }
    let local = crate::login_helper::status();
    json!({
        "screen_recording": crate::platform::macos::is_can_screen_recording(false),
        "accessibility": local.accessibility,
        "input_control": local.post_event_access,
        "helper_installed": std::path::Path::new("/Library/PrivilegedHelperTools/com.swiftdesk.loginhelper").is_file()
            && std::path::Path::new("/Library/LaunchAgents/com.swiftdesk.loginhelper.plist").is_file(),
        "keyboard": crate::login_helper::permission_report(false),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn requests_must_name_one_supported_permission() {
        assert_eq!(Permission::parse(Some("screen_recording")), Ok(Permission::ScreenRecording));
        assert_eq!(Permission::parse(Some("accessibility")), Ok(Permission::Accessibility));
        for value in [None, Some(""), Some("all"), Some("input_monitoring"), Some("login_helper")] {
            assert!(Permission::parse(value).is_err());
        }
    }
}
