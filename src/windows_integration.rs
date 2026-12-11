#[cfg(not(windows))]
compile_error!("MMB only supports Windows.");

#[derive(Clone, Copy, Debug)]
pub struct WorkArea {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
    pub scale_factor: f32,
}

#[derive(Clone, Copy, Debug)]
pub struct IconSizes {
    pub small: u32,
    pub large: u32,
}

#[path = "windows_integration/desktop.rs"]
mod desktop;
#[path = "windows_integration/mouse_hook.rs"]
mod mouse_hook;
#[path = "windows_integration/single_instance.rs"]
mod single_instance;
#[path = "windows_integration/theme.rs"]
mod theme;
#[path = "windows_integration/tray.rs"]
mod tray;

/// Encodes `value` as a NUL-terminated UTF-16 string for Win32 calls.
pub(crate) fn wide_null(value: &str) -> Vec<u16> {
    value.encode_utf16().chain(Some(0)).collect()
}

pub use desktop::{
    debug_output, enable_dpi_awareness, icon_sizes, show_error_message, system_scale_factor,
    work_area_near_cursor,
};
pub use mouse_hook::{GlobalMouseEvent, GlobalMouseWatcher};
pub use single_instance::acquire_single_instance;
pub use theme::{
    WindowsThemeWatcher, next_windows_dark_mode, set_process_menu_dark_mode, set_windows_dark_mode,
    windows_accent_rgb, windows_main_dark_mode,
};
pub use tray::{
    TIMER_MONITOR_TIMEOUT, TIMER_OUTSIDE_CLICK, TrayError, TrayHost, point_is_over_tray_icon,
    post_to_ui_thread, quit_event_loop,
};
