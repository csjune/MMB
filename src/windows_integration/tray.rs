use std::cell::RefCell;
use std::collections::VecDeque;
use std::fmt;
use std::mem;
use std::ptr;
use std::rc::Rc;
use std::sync::Mutex;
use std::sync::atomic::{AtomicIsize, Ordering};
use std::time::Duration;

use windows_sys::Win32::Foundation::{GetLastError, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::UI::Shell::{
    NIF_ICON, NIF_MESSAGE, NIF_SHOWTIP, NIF_TIP, NIM_ADD, NIM_DELETE, NIM_MODIFY, NIM_SETVERSION,
    NIN_SELECT, NOTIFYICON_VERSION_4, NOTIFYICONDATAW, NOTIFYICONDATAW_0, NOTIFYICONIDENTIFIER,
    Shell_NotifyIconGetRect, Shell_NotifyIconW,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, ChangeWindowMessageFilterEx, CreatePopupMenu, CreateWindowExW, DefWindowProcW,
    DestroyMenu, DestroyWindow, DispatchMessageW, GA_ROOT, GetAncestor, GetClassNameW,
    GetCursorPos, GetMessageW, HICON, KillTimer, MF_SEPARATOR, MF_STRING, MSG, MSGFLT_ALLOW,
    PostMessageW, PostQuitMessage, RegisterClassW, RegisterWindowMessageW, SetForegroundWindow,
    SetTimer, TPM_BOTTOMALIGN, TPM_LEFTALIGN, TPM_RETURNCMD, TPM_RIGHTBUTTON, TrackPopupMenu,
    TranslateMessage, WM_APP, WM_CLOSE, WM_CONTEXTMENU, WM_DESTROY, WM_ENDSESSION, WM_LBUTTONUP,
    WM_NULL, WM_RBUTTONUP, WM_TIMER, WNDCLASSW, WS_OVERLAPPED, WindowFromPoint,
};

use super::wide_null;
use crate::log::log;

const TRAY_WINDOW_CLASS: &str = "MmbTrayWindow";
const TRAY_ICON_ID: u32 = 1;
const WM_APP_TRAY: u32 = WM_APP + 1;
const WM_APP_WAKE: u32 = WM_APP + 2;
const WM_APP_RELEASE_POPUP: u32 = WM_APP + 3;
const NIN_KEYSELECT: u32 = NIN_SELECT | 1;

const MENU_ID_TOGGLE: u32 = 1001;
const MENU_ID_QUIT: u32 = 1002;

pub const TIMER_MONITOR_TIMEOUT: usize = 1;
pub const TIMER_OUTSIDE_CLICK: usize = 2;

// Top-level windows that can host notification area icons: the primary
// taskbar and the hidden-icons overflow flyout (Windows 10 and 11).
const NOTIFICATION_AREA_CLASSES: [&str; 3] = [
    "Shell_TrayWnd",
    "NotifyIconOverflowWindow",
    "TopLevelWindowForOverflowXamlIsland",
];

static TRAY_HWND: AtomicIsize = AtomicIsize::new(0);
static PENDING_ACTIONS: Mutex<VecDeque<Box<dyn FnOnce() + Send>>> = Mutex::new(VecDeque::new());

thread_local! {
    static TRAY_STATE: RefCell<Option<TrayRuntime>> = const { RefCell::new(None) };
}

struct TrayRuntime {
    taskbar_created_msg: u32,
    icon: HICON,
    tooltip: String,
    shown: bool,
    version_4: bool,
    on_toggle: Option<Rc<dyn Fn(bool)>>,
    on_quit: Option<Rc<dyn Fn()>>,
    on_timer: Option<Rc<dyn Fn(usize)>>,
    on_release_popup: Option<Rc<dyn Fn()>>,
}

#[derive(Debug)]
pub struct TrayError(String);

impl fmt::Display for TrayError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(formatter)
    }
}

impl std::error::Error for TrayError {}

/// Owns the hidden top-level message window that hosts the system tray icon,
/// native context menu, Win32 timers, and cross-thread wakeup queue.
pub struct TrayHost {
    hwnd: HWND,
}

impl TrayHost {
    pub fn new(initial_icon: HICON, initial_tooltip: String) -> Result<Self, TrayError> {
        let instance = unsafe { GetModuleHandleW(ptr::null()) };
        let class_name = wide_null(TRAY_WINDOW_CLASS);
        let window_title = wide_null("MMB");

        let window_class = WNDCLASSW {
            lpfnWndProc: Some(tray_wnd_proc),
            hInstance: instance,
            lpszClassName: class_name.as_ptr(),
            ..Default::default()
        };
        // RegisterClassW returns 0 if already registered (e.g. in tests), which is fine.
        unsafe {
            RegisterClassW(&window_class);
        }

        let hwnd = unsafe {
            CreateWindowExW(
                0,
                class_name.as_ptr(),
                window_title.as_ptr(),
                WS_OVERLAPPED,
                0,
                0,
                0,
                0,
                ptr::null_mut(),
                ptr::null_mut(),
                instance,
                ptr::null(),
            )
        };
        if hwnd.is_null() {
            let error = unsafe { GetLastError() };
            return Err(TrayError(format!(
                "CreateWindowExW for tray window failed (win32 error {error})"
            )));
        }

        let taskbar_created_msg =
            unsafe { RegisterWindowMessageW(wide_null("TaskbarCreated").as_ptr()) };
        if taskbar_created_msg != 0 {
            unsafe {
                ChangeWindowMessageFilterEx(
                    hwnd,
                    taskbar_created_msg,
                    MSGFLT_ALLOW,
                    ptr::null_mut(),
                );
            }
        }

        TRAY_HWND.store(hwnd as isize, Ordering::Release);
        TRAY_STATE.with(|slot| {
            *slot.borrow_mut() = Some(TrayRuntime {
                taskbar_created_msg,
                icon: initial_icon,
                tooltip: initial_tooltip,
                shown: false,
                version_4: false,
                on_toggle: None,
                on_quit: None,
                on_timer: None,
                on_release_popup: None,
            });
        });

        Ok(Self { hwnd })
    }

    pub fn set_handlers(
        &self,
        on_toggle: impl Fn(bool) + 'static,
        on_quit: impl Fn() + 'static,
        on_timer: impl Fn(usize) + 'static,
        on_release_popup: impl Fn() + 'static,
    ) {
        TRAY_STATE.with(|slot| {
            if let Some(state) = slot.borrow_mut().as_mut() {
                state.on_toggle = Some(Rc::new(on_toggle));
                state.on_quit = Some(Rc::new(on_quit));
                state.on_timer = Some(Rc::new(on_timer));
                state.on_release_popup = Some(Rc::new(on_release_popup));
            }
        });
    }

    pub fn show(&self) -> Result<(), TrayError> {
        let (icon, tooltip) = TRAY_STATE.with(|slot| {
            let state = slot.borrow();
            let state = state.as_ref().expect("tray state should exist");
            (state.icon, state.tooltip.clone())
        });
        let version_4 = add_tray_icon(self.hwnd, icon, &tooltip)?;
        TRAY_STATE.with(|slot| {
            if let Some(state) = slot.borrow_mut().as_mut() {
                state.shown = true;
                state.version_4 = version_4;
            }
        });
        Ok(())
    }

    pub fn set_icon(&self, icon: HICON) {
        let (shown, version_4) = TRAY_STATE.with(|slot| {
            let mut state = slot.borrow_mut();
            let Some(state) = state.as_mut() else {
                return (false, false);
            };
            state.icon = icon;
            (state.shown, state.version_4)
        });
        if shown {
            let mut data = base_notify_icon_data(self.hwnd);
            data.uFlags = NIF_ICON | if version_4 { NIF_SHOWTIP } else { 0 };
            data.hIcon = icon;
            if unsafe { Shell_NotifyIconW(NIM_MODIFY, &data) } == 0 {
                log!("Shell_NotifyIconW(NIM_MODIFY icon) failed");
            }
        }
    }

    pub fn set_tooltip(&self, tooltip: String) {
        let (shown, version_4) = TRAY_STATE.with(|slot| {
            let mut state = slot.borrow_mut();
            let Some(state) = state.as_mut() else {
                return (false, false);
            };
            if state.tooltip == tooltip {
                return (false, false);
            }
            state.tooltip = tooltip.clone();
            (state.shown, state.version_4)
        });
        if shown {
            let mut data = base_notify_icon_data(self.hwnd);
            data.uFlags = NIF_TIP | if version_4 { NIF_SHOWTIP } else { 0 };
            data.szTip = encode_tooltip_utf16(&tooltip);
            if unsafe { Shell_NotifyIconW(NIM_MODIFY, &data) } == 0 {
                log!("Shell_NotifyIconW(NIM_MODIFY tooltip) failed");
            }
        }
    }

    pub fn start_timer(&self, timer_id: usize, duration: Duration) {
        let millis = u32::try_from(duration.as_millis())
            .unwrap_or(u32::MAX)
            .max(1);
        unsafe {
            SetTimer(self.hwnd, timer_id, millis, None);
        }
    }

    pub fn stop_timer(&self, timer_id: usize) {
        unsafe {
            KillTimer(self.hwnd, timer_id);
        }
    }

    pub fn post_release_popup(&self) {
        unsafe {
            PostMessageW(self.hwnd, WM_APP_RELEASE_POPUP, 0, 0);
        }
    }

    pub fn run_event_loop(&self) {
        // Drain anything queued before the loop began.
        drain_pending_actions();
        let mut msg = MSG::default();
        while unsafe { GetMessageW(&mut msg, ptr::null_mut(), 0, 0) } > 0 {
            unsafe {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }
    }
}

impl Drop for TrayHost {
    fn drop(&mut self) {
        let was_shown =
            TRAY_STATE.with(|slot| slot.borrow_mut().take().is_some_and(|state| state.shown));
        TRAY_HWND.store(0, Ordering::Release);
        if was_shown {
            let data = base_notify_icon_data(self.hwnd);
            unsafe {
                Shell_NotifyIconW(NIM_DELETE, &data);
            }
        }
        if !self.hwnd.is_null() {
            unsafe {
                DestroyWindow(self.hwnd);
            }
        }
    }
}

pub fn post_to_ui_thread(action: impl FnOnce() + Send + 'static) {
    let hwnd = TRAY_HWND.load(Ordering::Acquire) as HWND;
    if hwnd.is_null() {
        return;
    }
    if let Ok(mut queue) = PENDING_ACTIONS.lock() {
        queue.push_back(Box::new(action));
    }
    unsafe {
        PostMessageW(hwnd, WM_APP_WAKE, 0, 0);
    }
}

pub fn quit_event_loop() {
    unsafe {
        PostQuitMessage(0);
    }
}

/// Cheap check that is safe to run inside the low-level mouse hook. It only
/// tells whether the point is over a window that can show tray icons.
pub(super) fn point_is_in_notification_area(x: i32, y: i32) -> bool {
    let window = unsafe { WindowFromPoint(POINT { x, y }) };
    if window.is_null() {
        return false;
    }

    let root = unsafe { GetAncestor(window, GA_ROOT) };
    let mut class_name = [0u16; 64];
    let length = unsafe { GetClassNameW(root, class_name.as_mut_ptr(), class_name.len() as i32) };
    if length <= 0 {
        return false;
    }

    let class_name = &class_name[..length as usize];
    NOTIFICATION_AREA_CLASSES
        .iter()
        .any(|candidate| candidate.encode_utf16().eq(class_name.iter().copied()))
}

pub fn point_is_over_tray_icon(x: i32, y: i32) -> bool {
    let window = TRAY_HWND.load(Ordering::Acquire) as HWND;
    if window.is_null() {
        return false;
    }

    let identifier = NOTIFYICONIDENTIFIER {
        cbSize: mem::size_of::<NOTIFYICONIDENTIFIER>() as u32,
        hWnd: window,
        uID: TRAY_ICON_ID,
        ..unsafe { mem::zeroed() }
    };
    let mut rect = RECT::default();
    let result = unsafe { Shell_NotifyIconGetRect(&identifier, &mut rect) };

    result >= 0 && x >= rect.left && x < rect.right && y >= rect.top && y < rect.bottom
}

fn base_notify_icon_data(hwnd: HWND) -> NOTIFYICONDATAW {
    NOTIFYICONDATAW {
        cbSize: mem::size_of::<NOTIFYICONDATAW>() as u32,
        hWnd: hwnd,
        uID: TRAY_ICON_ID,
        ..Default::default()
    }
}

fn add_tray_icon(hwnd: HWND, icon: HICON, tooltip: &str) -> Result<bool, TrayError> {
    let mut data = base_notify_icon_data(hwnd);
    data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
    data.uCallbackMessage = WM_APP_TRAY;
    data.hIcon = icon;
    data.szTip = encode_tooltip_utf16(tooltip);

    if unsafe { Shell_NotifyIconW(NIM_ADD, &data) } == 0 {
        return Err(TrayError("Shell_NotifyIconW(NIM_ADD) failed".into()));
    }

    let mut version_data = base_notify_icon_data(hwnd);
    version_data.Anonymous = NOTIFYICONDATAW_0 {
        uVersion: NOTIFYICON_VERSION_4,
    };
    let version_4 = unsafe { Shell_NotifyIconW(NIM_SETVERSION, &version_data) } != 0;
    Ok(version_4)
}

fn drain_pending_actions() {
    loop {
        let next = PENDING_ACTIONS
            .lock()
            .ok()
            .and_then(|mut queue| queue.pop_front());
        let Some(action) = next else {
            break;
        };
        action();
    }
}

fn show_context_menu(hwnd: HWND, anchor: Option<(i32, i32)>) {
    let menu = unsafe { CreatePopupMenu() };
    if menu.is_null() {
        return;
    }

    let show_hide = wide_null("Show/Hide");
    let quit = wide_null("Quit");
    unsafe {
        AppendMenuW(menu, MF_STRING, MENU_ID_TOGGLE as usize, show_hide.as_ptr());
        AppendMenuW(menu, MF_SEPARATOR, 0, ptr::null());
        AppendMenuW(menu, MF_STRING, MENU_ID_QUIT as usize, quit.as_ptr());
    }

    let (x, y) = anchor.unwrap_or_else(|| {
        let mut pt = POINT::default();
        unsafe {
            GetCursorPos(&mut pt);
        }
        (pt.x, pt.y)
    });

    // Required by Windows so clicking outside the popup menu dismisses it.
    unsafe {
        SetForegroundWindow(hwnd);
    }
    let command = unsafe {
        TrackPopupMenu(
            menu,
            TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_BOTTOMALIGN | TPM_LEFTALIGN,
            x,
            y,
            0,
            hwnd,
            ptr::null(),
        )
    } as u32;
    unsafe {
        PostMessageW(hwnd, WM_NULL, 0, 0);
        DestroyMenu(menu);
    }

    match command {
        MENU_ID_TOGGLE => invoke_toggle(true),
        MENU_ID_QUIT => invoke_quit(),
        _ => {}
    }
}

fn invoke_toggle(from_menu: bool) {
    let handler = TRAY_STATE.with(|slot| {
        slot.borrow()
            .as_ref()
            .and_then(|state| state.on_toggle.as_ref().map(Rc::clone))
    });
    if let Some(handler) = handler {
        handler(from_menu);
    }
}

fn invoke_quit() {
    let handler = TRAY_STATE.with(|slot| {
        slot.borrow()
            .as_ref()
            .and_then(|state| state.on_quit.as_ref().map(Rc::clone))
    });
    if let Some(handler) = handler {
        handler();
    }
}

fn invoke_timer(timer_id: usize) {
    let handler = TRAY_STATE.with(|slot| {
        slot.borrow()
            .as_ref()
            .and_then(|state| state.on_timer.as_ref().map(Rc::clone))
    });
    if let Some(handler) = handler {
        handler(timer_id);
    }
}

fn invoke_release_popup() {
    let handler = TRAY_STATE.with(|slot| {
        slot.borrow()
            .as_ref()
            .and_then(|state| state.on_release_popup.as_ref().map(Rc::clone))
    });
    if let Some(handler) = handler {
        handler();
    }
}

unsafe extern "system" fn tray_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_APP_WAKE => {
            drain_pending_actions();
            0
        }
        WM_APP_RELEASE_POPUP => {
            invoke_release_popup();
            0
        }
        WM_TIMER => {
            invoke_timer(wparam);
            0
        }
        WM_APP_TRAY => {
            let version_4 =
                TRAY_STATE.with(|slot| slot.borrow().as_ref().is_some_and(|state| state.version_4));
            let event = if version_4 {
                (lparam as u32) & 0xFFFF
            } else {
                lparam as u32
            };
            match event {
                NIN_SELECT | NIN_KEYSELECT if version_4 => invoke_toggle(false),
                WM_LBUTTONUP if !version_4 => invoke_toggle(false),
                WM_CONTEXTMENU if version_4 => {
                    let x = (wparam & 0xFFFF) as u16 as i16 as i32;
                    let y = ((wparam >> 16) & 0xFFFF) as u16 as i16 as i32;
                    let anchor = if (x == -1 && y == -1) || (x == 0 && y == 0) {
                        None
                    } else {
                        Some((x, y))
                    };
                    show_context_menu(hwnd, anchor);
                }
                WM_RBUTTONUP if !version_4 => show_context_menu(hwnd, None),
                _ => {}
            }
            0
        }
        WM_CLOSE | WM_ENDSESSION => {
            quit_event_loop();
            0
        }
        WM_DESTROY => 0,
        _ => {
            let taskbar_recreated = TRAY_STATE.with(|slot| {
                let state = slot.borrow();
                let state = state.as_ref()?;
                if state.shown && state.taskbar_created_msg != 0 && msg == state.taskbar_created_msg
                {
                    Some((state.icon, state.tooltip.clone()))
                } else {
                    None
                }
            });
            if let Some((icon, tooltip)) = taskbar_recreated {
                match add_tray_icon(hwnd, icon, &tooltip) {
                    Ok(version_4) => {
                        TRAY_STATE.with(|slot| {
                            if let Some(state) = slot.borrow_mut().as_mut() {
                                state.version_4 = version_4;
                            }
                        });
                    }
                    Err(error) => {
                        log!("failed to restore tray icon after explorer restart: {error}");
                    }
                }
                return 0;
            }
            unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) }
        }
    }
}

/// Encodes `text` into a 128-code-unit NUL-terminated UTF-16 buffer for
/// `NOTIFYICONDATAW::szTip`, never splitting a UTF-16 surrogate pair.
fn encode_tooltip_utf16(text: &str) -> [u16; 128] {
    let mut buffer = [0u16; 128];
    let mut len = 0usize;
    let max_units = buffer.len() - 1;
    let mut scratch = [0u16; 2];

    for ch in text.chars() {
        let encoded = ch.encode_utf16(&mut scratch);
        if len + encoded.len() > max_units {
            break;
        }
        buffer[len..len + encoded.len()].copy_from_slice(encoded);
        len += encoded.len();
    }
    buffer
}

#[cfg(test)]
mod tests {
    use super::encode_tooltip_utf16;

    #[test]
    fn tooltip_encoding_truncates_cleanly_at_127_utf16_units() {
        let long = "a".repeat(200);
        let encoded = encode_tooltip_utf16(&long);
        assert_eq!(encoded[126], b'a' as u16);
        assert_eq!(encoded[127], 0);
    }

    #[test]
    fn tooltip_encoding_does_not_split_surrogate_pairs() {
        // 126 ASCII chars + 1 emoji (2 UTF-16 code units) would exceed 127.
        let text = format!("{}😀", "x".repeat(126));
        let encoded = encode_tooltip_utf16(&text);
        assert_eq!(encoded[125], b'x' as u16);
        assert_eq!(encoded[126], 0);
        assert_eq!(encoded[127], 0);
    }
}
