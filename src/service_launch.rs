//! Starts a stopped service when the main window is opened.
//!
//! On Windows and Linux this happens before the main window becomes the host.
//! Both the host and the service's `--server` need the main ipc, so starting the
//! service later means restarting the app.

use hbb_common::{
    config::{self, Config},
    log,
};
use std::{
    path::PathBuf,
    sync::{Condvar, Mutex},
    time::Duration,
};

const OPTION_STOP_SERVICE: &str = "stop-service";
const SKIP_VALID_FOR: Duration = Duration::from_secs(60);
#[cfg(all(feature = "flutter", any(target_os = "windows", target_os = "linux")))]
const WINDOW_TIMEOUT: Duration = Duration::from_secs(30);

static WINDOW_SHOWN: Mutex<bool> = Mutex::new(false);
static WINDOW_SHOWN_CHANGED: Condvar = Condvar::new();

fn skip_marker() -> PathBuf {
    Config::path("skip_service_start")
}

/// Stopping the service in the settings reopens the app, which must not start it
/// again. Call it only when the app is about to be reopened.
pub fn skip_next_start() {
    let path = skip_marker();
    if let Err(err) = std::fs::write(&path, "") {
        log::error!("Failed to write {}: {}", path.display(), err);
    }
}

fn take_skip() -> bool {
    let path = skip_marker();
    let Ok(modified) = std::fs::metadata(&path).and_then(|m| m.modified()) else {
        return false;
    };
    if let Err(err) = std::fs::remove_file(&path) {
        log::error!("Failed to remove {}: {}", path.display(), err);
    }
    modified
        .elapsed()
        .map_or(false, |elapsed| elapsed < SKIP_VALID_FOR)
}

fn is_start_allowed() -> bool {
    !config::is_outgoing_only()
        && !crate::ui_interface::is_option_fixed(OPTION_STOP_SERVICE)
        && !take_skip()
}

/// Called by the UI when the main window is shown, but not when a link opened it.
/// Returns whether the UI has to start the service, i.e. where that is only a
/// matter of changing the option and doesn't restart the app.
pub fn on_main_window_shown() -> bool {
    *WINDOW_SHOWN.lock().unwrap() = true;
    WINDOW_SHOWN_CHANGED.notify_all();
    (cfg!(target_os = "macos") || !crate::platform::is_installed())
        && Config::get_option(OPTION_STOP_SERVICE) == "Y"
        && is_start_allowed()
}

/// `crate::start_server()` for the main window.
pub fn start_server(no_server: bool) {
    #[cfg(all(feature = "flutter", any(target_os = "windows", target_os = "linux")))]
    let no_server = no_server || start_stopped_service();
    crate::start_server(false, no_server);
}

#[cfg(all(feature = "flutter", any(target_os = "windows", target_os = "linux")))]
fn start_stopped_service() -> bool {
    if !crate::platform::is_installed_service_stopped() || !is_start_allowed() {
        return false;
    }
    // A second instance exits before showing a window, so it never asks for
    // permission. It also keeps the prompt from opening in the background.
    let (shown, _) = WINDOW_SHOWN_CHANGED
        .wait_timeout_while(WINDOW_SHOWN.lock().unwrap(), WINDOW_TIMEOUT, |shown| {
            !*shown
        })
        .unwrap();
    if !*shown {
        log::warn!("The main window is not shown, do not start the service");
        return false;
    }
    drop(shown);
    let started = crate::platform::start_service_in_place();
    log::info!("Start the stopped service on launch: {started}");
    crate::ui_interface::refresh_options();
    started
}
