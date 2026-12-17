use super::{PrivacyMode, PrivacyModeState};
use hbb_common::{anyhow::anyhow, config::Config, log, ResultType};
use std::{
    ffi::CString,
    os::raw::c_char,
    path::Path,
    sync::atomic::{AtomicU64, Ordering},
};

extern "C" {
    fn MacSetPrivacyMode(on: bool, image_path: *const c_char) -> bool;
    fn MacPrivacyModeSetImage(image_path: *const c_char) -> i32;
    fn MacPrivacyModeFallbackToBlackout() -> bool;
    fn MacPrivacyModeOverlayWindowIds(out: *mut u32, cap: usize) -> usize;
}

pub const PRIVACY_MODE_IMPL: &str = "privacy_mode_impl_macos";

/// Image shown on the local screens in privacy mode: the path of a copy in the config directory,
/// empty for the blackout.
pub const OPTION_PRIVACY_MODE_IMAGE: &str = "privacy-mode-image";
const IMAGE_FILE_PREFIX: &str = "privacy-mode-image-";

/// Bumped when the screens switch between the image and the blackout during privacy mode,
/// so the video service recreates capture with the backend that cover needs.
static CAPTURE_GENERATION: AtomicU64 = AtomicU64::new(0);

/// The image to show, if capture can leave its windows out; None means the blackout.
fn image_path() -> Option<CString> {
    let path = Config::get_option(OPTION_PRIVACY_MODE_IMAGE);
    if path.is_empty() || !scrap::is_screen_capture_kit_available() {
        return None;
    }
    CString::new(path).ok()
}

fn as_ptr(path: &Option<CString>) -> *const c_char {
    path.as_ref().map_or(std::ptr::null(), |p| p.as_ptr())
}

pub fn capture_generation() -> u64 {
    CAPTURE_GENERATION.load(Ordering::Acquire)
}

/// Before a capturer is created: leave the image windows out (none outside privacy mode).
pub fn sync_capture_exclusions() {
    let mut ids = [0u32; 32];
    let n = unsafe { MacPrivacyModeOverlayWindowIds(ids.as_mut_ptr(), ids.len()) };
    scrap::set_excluded_window_ids(ids[..n.min(ids.len())].to_vec());
}

/// After a capturer is created: without ScreenCaptureKit the remote side would see only the image,
/// so the screens fall back to the blackout.
pub fn check_capture_backend() {
    if scrap::take_screen_capture_kit_fallback() {
        log::warn!("Capture cannot leave the privacy mode image out, using the blackout instead");
        unsafe {
            MacPrivacyModeFallbackToBlackout();
        }
        scrap::set_excluded_window_ids(Vec::new());
    }
}

/// Server process: the image option changed; applies it at once if privacy mode is on.
pub fn on_image_option_changed() {
    let image = image_path();
    if unsafe { MacPrivacyModeSetImage(as_ptr(&image)) } != 0 {
        CAPTURE_GENERATION.fetch_add(1, Ordering::AcqRel);
    }
}

/// UI process: copies the chosen image into the config directory and returns the option value
/// (the copy's path, or empty for the blackout). The server then reads it from there, not from a
/// folder that needs its own file permission, and moving the original does not matter.
pub fn import_image(source: &str) -> String {
    let dir = Config::path("");
    let source_path = Path::new(source);
    let is_copy = source_path.parent() == Some(dir.as_path())
        && source_path
            .file_name()
            .map_or(false, |n| n.to_string_lossy().starts_with(IMAGE_FILE_PREFIX));
    let result = if source.is_empty() || is_copy {
        source.to_owned()
    } else {
        let ext = source_path
            .extension()
            .map(|e| e.to_string_lossy().to_lowercase())
            .unwrap_or_else(|| "png".to_owned());
        let target = dir.join(format!(
            "{}{}.{}",
            IMAGE_FILE_PREFIX,
            hbb_common::get_time(),
            ext
        ));
        if let Err(err) = std::fs::copy(source_path, &target) {
            log::error!("Failed to copy the privacy mode image {}: {}", source, err);
            // Keep the current image. This runs in the UI process, whose Config is not updated
            // when the server saves options, so read the UI's option cache instead.
            return crate::ui_interface::get_option(OPTION_PRIVACY_MODE_IMAGE);
        }
        target.to_string_lossy().to_string()
    };
    if let Ok(entries) = std::fs::read_dir(&dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            let is_image = path
                .file_name()
                .map_or(false, |n| n.to_string_lossy().starts_with(IMAGE_FILE_PREFIX));
            if is_image && path.to_string_lossy() != result {
                std::fs::remove_file(&path).ok();
            }
        }
    }
    result
}

pub struct PrivacyModeImpl {
    impl_key: String,
    conn_id: i32,
}

impl PrivacyModeImpl {
    pub fn new(impl_key: &str) -> Self {
        Self {
            impl_key: impl_key.to_owned(),
            conn_id: 0,
        }
    }
}

impl PrivacyMode for PrivacyModeImpl {
    fn is_async_privacy_mode(&self) -> bool {
        false
    }

    fn init(&self) -> ResultType<()> {
        Ok(())
    }

    fn clear(&mut self) {
        unsafe {
            MacSetPrivacyMode(false, std::ptr::null());
        }
        self.conn_id = 0;
    }

    fn turn_on_privacy(&mut self, conn_id: i32) -> ResultType<bool> {
        if self.check_on_conn_id(conn_id)? {
            return Ok(true);
        }
        let image = image_path();
        let success = unsafe { MacSetPrivacyMode(true, as_ptr(&image)) };
        if !success {
            return Err(anyhow!("Failed to turn on privacy mode"));
        }
        self.conn_id = conn_id;
        Ok(true)
    }

    fn turn_off_privacy(&mut self, conn_id: i32, _state: Option<PrivacyModeState>) -> ResultType<()> {
        // Note: The `_state` parameter is intentionally ignored on macOS.
        // On Windows, it's used to notify the connection manager about privacy mode state changes
        // (see win_topmost_window.rs). macOS currently has a simpler single-mode implementation
        // without the need for such cross-component state synchronization.
        self.check_off_conn_id(conn_id)?;
        let success = unsafe { MacSetPrivacyMode(false, std::ptr::null()) };
        if !success {
            return Err(anyhow!("Failed to turn off privacy mode"));
        }
        self.conn_id = 0;
        Ok(())
    }

    fn pre_conn_id(&self) -> i32 {
        self.conn_id
    }

    fn get_impl_key(&self) -> &str {
        &self.impl_key
    }
}

impl Drop for PrivacyModeImpl {
    fn drop(&mut self) {
        // Use the same cleanup logic as other code paths to keep conn_id consistent
        // and ensure all cleanup is centralized in one place.
        self.clear();
    }
}

/// Most closes lock before the connection loop turns privacy mode off, and a lock shortcut
/// injected while the tap and the blackout are torn down can be lost (#15875).
pub fn turn_off_before_lock(conn_id: i32) {
    if super::get_privacy_mode_conn_id() == Some(conn_id) {
        if let Some(Err(e)) = super::turn_off_privacy(conn_id, None) {
            hbb_common::log::error!("Failed to turn off privacy mode before locking: {}", e);
        }
    }
}
