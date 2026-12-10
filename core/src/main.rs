use swiftdesk_core::*;

fn main() -> std::process::ExitCode {
    if std::env::args().any(|arg| arg == "--login-helper-diagnose") {
        return swiftdesk_core::login_helper::diagnose();
    }
    if std::env::args().any(|arg| arg == "--login-helper") {
        #[cfg(target_os = "macos")]
        {
            return swiftdesk_core::login_helper::serve();
        }
        #[cfg(not(target_os = "macos"))]
        {
            return std::process::ExitCode::SUCCESS;
        }
    }
    // A detached guard keeps the physical displays recoverable if the core is
    // killed while single-display mode has them disabled.
    if let Some(index) = std::env::args().position(|arg| arg == "--display-guard") {
        let parent = std::env::args()
            .nth(index + 1)
            .and_then(|value| value.parse::<u32>().ok());
        if let Some(parent) = parent {
            #[cfg(target_os = "macos")]
            {
                while unsafe { hbb_common::libc::getppid() } as u32 == parent {
                    std::thread::sleep(std::time::Duration::from_secs(1));
                }
                swiftdesk_core::platform::macos::adaptive_display::restore_after_crash(parent);
            }
        }
        return std::process::ExitCode::SUCCESS;
    }
    // Preserve command failures, notably verified macOS offline update failures,
    // as a non-zero process exit status for CLI callers.
    let exit_code = match crate::core_main::core_main() {
        Some(crate::core_main::CoreMainAction::StartUi(_args)) => {
            // A plain launch starts the local core service that the Swift app
            // talks to over the IPC socket.
            #[cfg(target_os = "macos")]
            let result = crate::rpc::serve_with_main_run_loop();
            #[cfg(not(target_os = "macos"))]
            let result = crate::rpc::serve();
            match result {
                Ok(()) => std::process::ExitCode::SUCCESS,
                Err(err) => {
                    eprintln!("Core service failed: {err}");
                    hbb_common::log::error!("Core service failed: {err}");
                    std::process::ExitCode::FAILURE
                }
            }
        }
        Some(crate::core_main::CoreMainAction::ExitFailure(err)) => {
            eprintln!("Command failed: {err}");
            hbb_common::log::error!("Command failed: {err}");
            std::process::ExitCode::FAILURE
        }
        None => std::process::ExitCode::SUCCESS,
    };
    common::global_clean();
    exit_code
}
