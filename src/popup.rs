//! The brightness popup's window: showing it near the tray, handling mouse,
//! wheel, and keyboard input, closing it on outside clicks, and releasing it
//! while it is closed so an idle app keeps no window, renderer, or pixel
//! buffers around.

use std::cell::{Cell, RefCell};
use std::fmt;
use std::mem;
use std::ptr;
use std::rc::{Rc, Weak};
use std::time::Duration;

use windows_sys::Win32::Foundation::{GetLastError, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows_sys::Win32::Graphics::Dwm::{
    DWMWA_BORDER_COLOR, DWMWA_USE_IMMERSIVE_DARK_MODE, DWMWA_WINDOW_CORNER_PREFERENCE,
    DWMWCP_ROUND, DwmSetWindowAttribute,
};
use windows_sys::Win32::Graphics::Gdi::{
    BeginPaint, EndPaint, HDC, InvalidateRect, PAINTSTRUCT, ScreenToClient,
};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::UI::HiDpi::GetDpiForWindow;
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
    GetKeyState, ReleaseCapture, SetCapture, TME_LEAVE, TRACKMOUSEEVENT, TrackMouseEvent, VK_DOWN,
    VK_END, VK_ESCAPE, VK_HOME, VK_LEFT, VK_NEXT, VK_PRIOR, VK_RETURN, VK_RIGHT, VK_SHIFT,
    VK_SPACE, VK_TAB, VK_UP,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CS_HREDRAW, CS_VREDRAW, CreateWindowExW, DefWindowProcW, DestroyWindow, GetClientRect,
    GetWindowRect, HICON, HWND_TOPMOST, ICON_BIG, ICON_SMALL, IDC_ARROW, LoadCursorW,
    RegisterClassW, SW_HIDE, SW_SHOW, SWP_NOACTIVATE, SWP_NOZORDER, SendMessageW,
    SetForegroundWindow, SetWindowPos, ShowWindow, WM_CAPTURECHANGED, WM_CLOSE, WM_DPICHANGED,
    WM_ERASEBKGND, WM_KEYDOWN, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MOUSEMOVE, WM_MOUSEWHEEL, WM_PAINT,
    WM_SETICON, WM_SIZE, WNDCLASSW, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP,
};

use crate::monitor_state::{MonitorEntry, WheelAccumulator};
use crate::popup_layout::{
    FocusTarget, FooterButton, HitTarget, PopupLayout, PopupPlacement, WINDOW_WIDTH,
    point_is_inside_rect, popup_placement, scroll_offset_for_thumb_top,
    scroll_offset_to_reveal_row, slider_value_from_x,
};
use crate::popup_render::{PopupRenderState, PopupRenderer};
use crate::windows_integration::{
    self, GlobalMouseEvent, GlobalMouseWatcher, TIMER_OUTSIDE_CLICK, TrayHost, WorkArea, wide_null,
};

const POPUP_WINDOW_CLASS: &str = "MmbPopupWindow";
const OUTSIDE_CLICK_POLL_INTERVAL: Duration = Duration::from_millis(16);
const WM_MOUSELEAVE: u32 = 0x02A3;
const LIST_SCROLL_PIXELS_PER_NOTCH: f32 = 41.0;

thread_local! {
    static ACTIVE_POPUP: RefCell<Option<(HWND, Weak<RefCell<PopupInner>>)>> =
        const { RefCell::new(None) };
}

#[derive(Debug)]
pub(crate) struct PopupError(String);

impl fmt::Display for PopupError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(formatter)
    }
}

impl std::error::Error for PopupError {}

pub(crate) enum PopupEvent {
    Closed,
    BrightnessChanged(String, i32),
    BrightnessScrolled(String, i32),
    SyncAllChanged(bool),
    RefreshRequested,
    ThemeToggleRequested,
}

pub(crate) struct PopupInitState {
    pub(crate) app_icon_large: HICON,
    pub(crate) app_icon_small: HICON,
    pub(crate) monitors: Vec<MonitorEntry>,
    pub(crate) dark_mode: bool,
    pub(crate) accent_rgb: [u8; 3],
    pub(crate) sync_all: bool,
    pub(crate) refreshing: bool,
    pub(crate) theme_changing: bool,
    pub(crate) status_message: String,
    pub(crate) placement: PopupPlacement,
}

struct PopupInner {
    dpi: f32,
    pixel_width: u32,
    pixel_height: u32,
    logical_height: f32,
    has_dwm_rounding: bool,
    visible: bool,
    monitors: Vec<MonitorEntry>,
    dark_mode: bool,
    accent_rgb: [u8; 3],
    sync_all: bool,
    refreshing: bool,
    theme_changing: bool,
    status_message: String,
    scroll_offset: f32,
    hovered: Option<HitTarget>,
    pressed: Option<HitTarget>,
    scrollbar_grab_offset: f32,
    focused: Option<FocusTarget>,
    show_focus_ring: bool,
    tracking_mouse_leave: bool,
    slider_wheels: Vec<WheelAccumulator>,
    on_event: Rc<dyn Fn(PopupEvent)>,
    renderer: Option<PopupRenderer>,
}

impl PopupInner {
    fn layout(&self) -> PopupLayout {
        PopupLayout::compute(self.logical_height, self.monitors.len())
    }

    fn clamp_scroll(&mut self) {
        let max_scroll = self.layout().max_scroll;
        self.scroll_offset = self.scroll_offset.clamp(0.0, max_scroll);
    }

    fn mark_hidden(&mut self) -> bool {
        self.visible = false;
        self.hovered = None;
        self.focused = None;
        self.show_focus_ring = false;
        self.scroll_offset = 0.0;
        self.tracking_mouse_leave = false;
        self.pressed.take().is_some()
    }

    fn button_enabled(&self, button: FooterButton) -> bool {
        match button {
            FooterButton::Sync => true,
            FooterButton::Theme => !self.theme_changing,
            FooterButton::Refresh => !self.refreshing,
        }
    }

    fn slider_already_at(&self, index: usize, value: i32) -> bool {
        if self.sync_all {
            self.monitors
                .iter()
                .all(|monitor| monitor.brightness == value)
        } else {
            self.monitors
                .get(index)
                .is_some_and(|monitor| monitor.brightness == value)
        }
    }

    fn focus_targets(&self) -> Vec<FocusTarget> {
        let mut targets = Vec::new();
        if !self.refreshing {
            for index in 0..self.monitors.len() {
                targets.push(FocusTarget::Slider(index));
            }
        }
        for button in [
            FooterButton::Sync,
            FooterButton::Theme,
            FooterButton::Refresh,
        ] {
            if self.button_enabled(button) {
                targets.push(FocusTarget::Button(button));
            }
        }
        targets
    }

    fn client_to_dip(&self, x: i32, y: i32) -> (f32, f32) {
        let scale = 96.0 / self.dpi.max(96.0);
        (x as f32 * scale, y as f32 * scale)
    }

    fn emit(&self, event: PopupEvent) -> (Rc<dyn Fn(PopupEvent)>, PopupEvent) {
        (Rc::clone(&self.on_event), event)
    }

    fn trigger_button(&mut self, button: FooterButton) -> (Rc<dyn Fn(PopupEvent)>, PopupEvent) {
        let event = match button {
            FooterButton::Sync => {
                self.sync_all = !self.sync_all;
                PopupEvent::SyncAllChanged(self.sync_all)
            }
            FooterButton::Theme => PopupEvent::ThemeToggleRequested,
            FooterButton::Refresh => PopupEvent::RefreshRequested,
        };
        self.emit(event)
    }

    fn paint(&mut self, hdc: HDC) {
        let layout = self.layout();
        self.scroll_offset = self.scroll_offset.clamp(0.0, layout.max_scroll);
        let state = PopupRenderState {
            monitors: &self.monitors,
            dark_mode: self.dark_mode,
            accent_rgb: self.accent_rgb,
            sync_all: self.sync_all,
            refreshing: self.refreshing,
            theme_changing: self.theme_changing,
            status_message: &self.status_message,
            scroll_offset: self.scroll_offset,
            hovered: self.hovered,
            pressed: self.pressed,
            focused: self.show_focus_ring.then_some(self.focused).flatten(),
            has_dwm_rounding: self.has_dwm_rounding,
        };
        if let Some(renderer) = self.renderer.as_mut() {
            renderer.paint(
                hdc,
                self.pixel_width,
                self.pixel_height,
                self.dpi,
                &layout,
                &state,
            );
        }
    }
}

pub(crate) struct PopupWindow {
    hwnd: HWND,
    inner: Rc<RefCell<PopupInner>>,
}

impl PopupWindow {
    pub(crate) fn new(
        init: PopupInitState,
        on_event: Rc<dyn Fn(PopupEvent)>,
    ) -> Result<Self, PopupError> {
        let renderer = PopupRenderer::new();

        let instance = unsafe { GetModuleHandleW(ptr::null()) };
        let class_name = wide_null(POPUP_WINDOW_CLASS);
        let title = wide_null("MMB");

        let window_class = WNDCLASSW {
            style: CS_HREDRAW | CS_VREDRAW,
            lpfnWndProc: Some(popup_wnd_proc),
            hInstance: instance,
            hCursor: unsafe { LoadCursorW(ptr::null_mut(), IDC_ARROW) },
            lpszClassName: class_name.as_ptr(),
            ..Default::default()
        };
        unsafe {
            RegisterClassW(&window_class);
        }

        let hwnd = unsafe {
            CreateWindowExW(
                WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
                class_name.as_ptr(),
                title.as_ptr(),
                WS_POPUP,
                init.placement.x,
                init.placement.y,
                init.placement.width,
                init.placement.height,
                ptr::null_mut(),
                ptr::null_mut(),
                instance,
                ptr::null(),
            )
        };
        if hwnd.is_null() {
            let error = unsafe { GetLastError() };
            return Err(PopupError(format!(
                "CreateWindowExW for popup failed (win32 error {error})"
            )));
        }

        unsafe {
            if !init.app_icon_large.is_null() {
                SendMessageW(
                    hwnd,
                    WM_SETICON,
                    ICON_BIG as WPARAM,
                    init.app_icon_large as LPARAM,
                );
            }
            if !init.app_icon_small.is_null() {
                SendMessageW(
                    hwnd,
                    WM_SETICON,
                    ICON_SMALL as WPARAM,
                    init.app_icon_small as LPARAM,
                );
            }
        }
        let has_dwm_rounding = apply_dwm_attributes(hwnd, init.dark_mode);
        let dpi = (unsafe { GetDpiForWindow(hwnd) } as f32).max(96.0);

        let mut client = RECT::default();
        unsafe {
            GetClientRect(hwnd, &mut client);
        }
        let pixel_width = (client.right - client.left).max(1) as u32;
        let pixel_height = (client.bottom - client.top).max(1) as u32;
        let wheel_count = init.monitors.len();

        let inner = Rc::new(RefCell::new(PopupInner {
            dpi,
            pixel_width,
            pixel_height,
            logical_height: init.placement.logical_height,
            has_dwm_rounding,
            visible: false,
            monitors: init.monitors,
            dark_mode: init.dark_mode,
            accent_rgb: init.accent_rgb,
            sync_all: init.sync_all,
            refreshing: init.refreshing,
            theme_changing: init.theme_changing,
            status_message: init.status_message,
            scroll_offset: 0.0,
            hovered: None,
            pressed: None,
            scrollbar_grab_offset: 0.0,
            focused: None,
            show_focus_ring: false,
            tracking_mouse_leave: false,
            slider_wheels: (0..wheel_count)
                .map(|_| WheelAccumulator::default())
                .collect(),
            on_event,
            renderer: Some(renderer),
        }));

        ACTIVE_POPUP.with(|slot| {
            *slot.borrow_mut() = Some((hwnd, Rc::downgrade(&inner)));
        });

        Ok(Self { hwnd, inner })
    }

    pub(crate) fn is_visible(&self) -> bool {
        self.inner.borrow().visible
    }

    pub(crate) fn scale_factor(&self) -> f32 {
        (self.inner.borrow().dpi / 96.0).max(1.0)
    }

    pub(crate) fn apply_placement(&self, placement: PopupPlacement) {
        {
            let mut inner = self.inner.borrow_mut();
            inner.logical_height = placement.logical_height;
            inner.clamp_scroll();
        }
        unsafe {
            SetWindowPos(
                self.hwnd,
                HWND_TOPMOST,
                placement.x,
                placement.y,
                placement.width,
                placement.height,
                SWP_NOACTIVATE,
            );
        }
        self.invalidate();
    }

    pub(crate) fn show(&self) {
        self.inner.borrow_mut().visible = true;
        unsafe {
            ShowWindow(self.hwnd, SW_SHOW);
            SetForegroundWindow(self.hwnd);
        }
        self.invalidate();
    }

    pub(crate) fn hide(&self) {
        let had_capture = self.inner.borrow_mut().mark_hidden();
        if had_capture {
            unsafe {
                ReleaseCapture();
            }
        }
        unsafe {
            ShowWindow(self.hwnd, SW_HIDE);
        }
    }

    pub(crate) fn contains_screen_point(&self, x: i32, y: i32) -> bool {
        let mut rect = RECT::default();
        if unsafe { GetWindowRect(self.hwnd, &mut rect) } == 0 {
            return false;
        }
        point_is_inside_rect(x, y, rect.left, rect.top, rect.right, rect.bottom)
    }

    pub(crate) fn set_monitors(&self, monitors: &[MonitorEntry]) {
        let release_capture = {
            let mut inner = self.inner.borrow_mut();
            if inner.monitors == monitors {
                return;
            }
            let count_changed = inner.monitors.len() != monitors.len();
            inner.monitors = monitors.to_vec();
            let mut release_capture = false;
            if count_changed {
                inner.slider_wheels = (0..monitors.len())
                    .map(|_| WheelAccumulator::default())
                    .collect();
                if let Some(FocusTarget::Slider(index)) = inner.focused
                    && index >= monitors.len()
                {
                    inner.focused = None;
                }
                if let Some(HitTarget::Slider(index)) = inner.pressed
                    && index >= monitors.len()
                {
                    inner.pressed = None;
                    release_capture = true;
                }
            }
            inner.clamp_scroll();
            release_capture
        };
        if release_capture {
            unsafe {
                ReleaseCapture();
            }
        }
        self.invalidate();
    }

    pub(crate) fn set_dark_mode(&self, dark_mode: bool, accent_rgb: [u8; 3]) {
        let has_dwm_rounding = apply_dwm_attributes(self.hwnd, dark_mode);
        {
            let mut inner = self.inner.borrow_mut();
            inner.dark_mode = dark_mode;
            inner.accent_rgb = accent_rgb;
            inner.has_dwm_rounding = has_dwm_rounding;
        }
        self.invalidate();
    }

    pub(crate) fn set_refreshing(&self, refreshing: bool) {
        let release_capture = {
            let mut inner = self.inner.borrow_mut();
            if inner.refreshing == refreshing {
                return;
            }
            inner.refreshing = refreshing;
            refreshing && inner.pressed.take().is_some()
        };
        if release_capture {
            unsafe {
                ReleaseCapture();
            }
        }
        self.invalidate();
    }

    pub(crate) fn set_theme_changing(&self, theme_changing: bool) {
        {
            let mut inner = self.inner.borrow_mut();
            if inner.theme_changing == theme_changing {
                return;
            }
            inner.theme_changing = theme_changing;
        }
        self.invalidate();
    }

    pub(crate) fn set_status_message(&self, message: &str) {
        {
            let mut inner = self.inner.borrow_mut();
            if inner.status_message == message {
                return;
            }
            inner.status_message.clear();
            inner.status_message.push_str(message);
        }
        self.invalidate();
    }

    fn invalidate(&self) {
        unsafe {
            InvalidateRect(self.hwnd, ptr::null(), 0);
        }
    }
}

impl Drop for PopupWindow {
    fn drop(&mut self) {
        ACTIVE_POPUP.with(|slot| {
            let mut current = slot.borrow_mut();
            if current.as_ref().is_some_and(|(hwnd, _)| *hwnd == self.hwnd) {
                *current = None;
            }
        });
        // Drop GDI resources before destroying the HWND.
        self.inner.borrow_mut().renderer = None;
        if !self.hwnd.is_null() {
            unsafe {
                DestroyWindow(self.hwnd);
            }
        }
    }
}

pub(crate) struct PopupController {
    tray: Rc<TrayHost>,
    window: RefCell<Option<PopupWindow>>,
    work_area: Cell<Option<WorkArea>>,
    mouse_watcher: GlobalMouseWatcher,
    last_outside_hide_click_id: Cell<Option<u64>>,
}

impl PopupController {
    pub(crate) fn new(tray: Rc<TrayHost>, mouse_watcher: GlobalMouseWatcher) -> Rc<Self> {
        Rc::new(Self {
            tray,
            window: RefCell::new(None),
            work_area: Cell::new(None),
            mouse_watcher,
            last_outside_hide_click_id: Cell::new(None),
        })
    }

    /// Runs `action` with the window, if one exists.
    pub(crate) fn with(&self, action: impl FnOnce(&PopupWindow)) {
        if let Some(window) = self.window.borrow().as_ref() {
            action(window);
        }
    }

    pub(crate) fn is_open(&self) -> bool {
        self.window
            .borrow()
            .as_ref()
            .is_some_and(PopupWindow::is_visible)
    }

    /// Call when the tray icon is clicked. Returns false when the same click
    /// already closed the popup as a click outside it, so the click must not
    /// reopen it.
    pub(crate) fn should_toggle_on_tray_click(self: &Rc<Self>) -> bool {
        self.poll_outside_click();
        !should_suppress_tray_toggle(
            self.last_outside_hide_click_id.replace(None),
            self.mouse_watcher.latest_click_id(),
        )
    }

    /// Shows the popup near the cursor, sized for `monitor_count` rows,
    /// creating its window with `create` if there is none.
    pub(crate) fn open(
        self: &Rc<Self>,
        monitor_count: usize,
        dark_mode: bool,
        accent_rgb: [u8; 3],
        create: impl FnOnce(PopupPlacement) -> Result<PopupWindow, PopupError>,
    ) -> Result<(), PopupError> {
        let work_area = windows_integration::work_area_near_cursor();
        self.work_area.set(work_area);
        let fallback_scale = self
            .window
            .borrow()
            .as_ref()
            .map(PopupWindow::scale_factor)
            .unwrap_or_else(windows_integration::system_scale_factor);
        let placement = popup_placement(monitor_count, work_area, fallback_scale);

        let newly_created = if self.window.borrow().is_none() {
            let window = create(placement)?;
            self.window.replace(Some(window));
            true
        } else {
            false
        };

        {
            let window_ref = self.window.borrow();
            let window = window_ref.as_ref().expect("popup window was just created");
            if !newly_created {
                window.set_dark_mode(dark_mode, accent_rgb);
                window.apply_placement(placement);
            }
            window.show();
        }
        self.start_outside_click_watcher();
        Ok(())
    }

    pub(crate) fn hide(self: &Rc<Self>) {
        self.with(PopupWindow::hide);
        self.closed();
    }

    /// Call once the window has been hidden, whoever hid it.
    pub(crate) fn closed(self: &Rc<Self>) {
        self.stop_outside_click_watcher();
        // Callers or `popup_wnd_proc` may still be on the stack, so release the
        // window on the next turn of the event loop.
        self.tray.post_release_popup();
    }

    /// Resizes the window for `monitor_count` rows and keeps an open popup
    /// anchored to the corner of the work area.
    pub(crate) fn relayout(&self, monitor_count: usize) {
        self.with(|window| {
            let placement =
                popup_placement(monitor_count, self.work_area.get(), window.scale_factor());
            window.apply_placement(placement);
        });
    }

    pub(crate) fn poll_outside_click(self: &Rc<Self>) {
        let mut hidden_by = None;
        {
            let window_ref = self.window.borrow();
            let Some(window) = window_ref.as_ref().filter(|window| window.is_visible()) else {
                drop(window_ref);
                self.stop_outside_click_watcher();
                return;
            };

            while let Ok(event) = self.mouse_watcher.try_recv() {
                match event {
                    GlobalMouseEvent::ButtonDown { click_id, x, y } => {
                        if !window.contains_screen_point(x, y) {
                            hidden_by = Some(click_id);
                            break;
                        }
                    }
                }
            }
        }

        if let Some(click_id) = hidden_by {
            self.hide();
            self.last_outside_hide_click_id.set(Some(click_id));
        }
    }

    pub(crate) fn release_if_hidden(&self) {
        let hidden = self
            .window
            .borrow()
            .as_ref()
            .is_some_and(|window| !window.is_visible());
        if hidden {
            self.window.replace(None);
        }
    }

    fn start_outside_click_watcher(&self) {
        self.last_outside_hide_click_id.set(None);
        self.mouse_watcher.set_watching_clicks(true);
        if self.mouse_watcher.needs_polling() {
            self.tray
                .start_timer(TIMER_OUTSIDE_CLICK, OUTSIDE_CLICK_POLL_INTERVAL);
        }
    }

    fn stop_outside_click_watcher(&self) {
        self.tray.stop_timer(TIMER_OUTSIDE_CLICK);
        self.mouse_watcher.set_watching_clicks(false);
    }
}

fn should_suppress_tray_toggle(hidden_click_id: Option<u64>, latest_click_id: u64) -> bool {
    hidden_click_id.is_some_and(|click_id| click_id == latest_click_id)
}

fn active_popup_for(hwnd: HWND) -> Option<Rc<RefCell<PopupInner>>> {
    ACTIVE_POPUP.with(|slot| {
        slot.borrow()
            .as_ref()
            .filter(|(active_hwnd, _)| *active_hwnd == hwnd)
            .and_then(|(_, weak)| weak.upgrade())
    })
}

unsafe extern "system" fn popup_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_ERASEBKGND => 1,
        WM_PAINT => {
            handle_paint(hwnd);
            0
        }
        WM_SIZE => {
            handle_size(hwnd, lparam);
            0
        }
        WM_DPICHANGED => {
            handle_dpi_changed(hwnd, wparam, lparam);
            0
        }
        WM_LBUTTONDOWN => {
            handle_lbutton_down(hwnd, lparam);
            0
        }
        WM_MOUSEMOVE => {
            handle_mouse_move(hwnd, lparam);
            0
        }
        WM_LBUTTONUP => {
            handle_lbutton_up(hwnd, lparam);
            0
        }
        WM_CAPTURECHANGED => {
            let repaint = active_popup_for(hwnd)
                .is_some_and(|popup| popup.borrow_mut().pressed.take().is_some());
            if repaint {
                invalidate_hwnd(hwnd);
            }
            0
        }
        WM_MOUSELEAVE => {
            let repaint = active_popup_for(hwnd).is_some_and(|popup| {
                let mut inner = popup.borrow_mut();
                inner.tracking_mouse_leave = false;
                inner.hovered.take().is_some()
            });
            if repaint {
                invalidate_hwnd(hwnd);
            }
            0
        }
        WM_MOUSEWHEEL => {
            handle_mouse_wheel(hwnd, wparam, lparam);
            0
        }
        WM_KEYDOWN => {
            handle_key_down(hwnd, wparam);
            0
        }
        WM_CLOSE => {
            handle_close(hwnd);
            0
        }
        _ => unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) },
    }
}

fn handle_paint(hwnd: HWND) {
    let mut ps = PAINTSTRUCT::default();
    let hdc = unsafe { BeginPaint(hwnd, &mut ps) };
    if !hdc.is_null()
        && let Some(popup) = active_popup_for(hwnd)
    {
        popup.borrow_mut().paint(hdc);
    }
    unsafe {
        EndPaint(hwnd, &ps);
    }
}

fn handle_size(hwnd: HWND, lparam: LPARAM) {
    let width = ((lparam as u32) & 0xFFFF).max(1);
    let height = (((lparam as u32) >> 16) & 0xFFFF).max(1);
    if let Some(popup) = active_popup_for(hwnd) {
        let mut inner = popup.borrow_mut();
        inner.pixel_width = width;
        inner.pixel_height = height;
        inner.dpi = (unsafe { GetDpiForWindow(hwnd) } as f32).max(96.0);
        if let Some(renderer) = inner.renderer.as_mut() {
            renderer.resize(width, height);
        }
    }
}

fn handle_dpi_changed(hwnd: HWND, wparam: WPARAM, lparam: LPARAM) {
    let new_dpi = ((wparam as u32) & 0xFFFF).max(96) as f32;
    let suggested = unsafe { &*(lparam as *const RECT) };
    let resize_target = active_popup_for(hwnd).map(|popup| {
        let mut inner = popup.borrow_mut();
        inner.dpi = new_dpi;
        let scale = new_dpi / 96.0;
        let width = (WINDOW_WIDTH * scale).ceil().max(1.0) as i32;
        let height = (inner.logical_height * scale).ceil().max(1.0) as i32;
        if let Some(renderer) = inner.renderer.as_mut() {
            renderer.resize(width as u32, height as u32);
        }
        (suggested.left, suggested.top, width, height)
    });
    if let Some((x, y, width, height)) = resize_target {
        unsafe {
            SetWindowPos(
                hwnd,
                ptr::null_mut(),
                x,
                y,
                width,
                height,
                SWP_NOZORDER | SWP_NOACTIVATE,
            );
        }
        invalidate_hwnd(hwnd);
    }
}

fn handle_lbutton_down(hwnd: HWND, lparam: LPARAM) {
    let (x_px, y_px) = unpack_coords(lparam);
    let mut capture = false;
    let mut pending = None;
    let mut repaint = false;

    if let Some(popup) = active_popup_for(hwnd) {
        let mut inner = popup.borrow_mut();
        let (x, y) = inner.client_to_dip(x_px, y_px);
        let layout = inner.layout();
        let hit = layout.hit_test(
            x,
            y,
            inner.monitors.len(),
            inner.refreshing,
            inner.scroll_offset,
        );
        inner.show_focus_ring = false;

        match hit {
            Some(HitTarget::Slider(index)) if index < inner.monitors.len() => {
                inner.pressed = Some(HitTarget::Slider(index));
                inner.hovered = Some(HitTarget::Slider(index));
                inner.focused = Some(FocusTarget::Slider(index));
                let row = layout.row_layout(index, inner.scroll_offset);
                let value = slider_value_from_x(x, row.track_left, row.track_right);
                if !inner.slider_already_at(index, value) {
                    let id = inner.monitors[index].id.clone();
                    pending = Some(inner.emit(PopupEvent::BrightnessChanged(id, value)));
                }
                capture = true;
                repaint = true;
            }
            Some(HitTarget::Button(button)) if inner.button_enabled(button) => {
                inner.pressed = Some(HitTarget::Button(button));
                inner.hovered = Some(HitTarget::Button(button));
                inner.focused = Some(FocusTarget::Button(button));
                capture = true;
                repaint = true;
            }
            Some(HitTarget::Scrollbar) => {
                if let Some(scrollbar) = layout.scrollbar(inner.scroll_offset) {
                    inner.pressed = Some(HitTarget::Scrollbar);
                    inner.hovered = Some(HitTarget::Scrollbar);
                    if scrollbar.thumb_rect.contains(scrollbar.thumb_rect.left, y) {
                        inner.scrollbar_grab_offset = y - scrollbar.thumb_rect.top;
                    } else {
                        inner.scrollbar_grab_offset = scrollbar.thumb_rect.height() * 0.5;
                        inner.scroll_offset =
                            scroll_offset_for_thumb_top(y - inner.scrollbar_grab_offset, scrollbar);
                    }
                    capture = true;
                    repaint = true;
                }
            }
            _ => {}
        }
    }

    if capture {
        unsafe {
            SetCapture(hwnd);
        }
    }
    if let Some((handler, event)) = pending {
        handler(event);
    }
    if repaint {
        invalidate_hwnd(hwnd);
    }
}

fn handle_mouse_move(hwnd: HWND, lparam: LPARAM) {
    let (x_px, y_px) = unpack_coords(lparam);
    let mut need_track_leave = false;
    let mut pending = None;
    let mut repaint = false;

    if let Some(popup) = active_popup_for(hwnd) {
        let mut inner = popup.borrow_mut();
        if !inner.tracking_mouse_leave {
            inner.tracking_mouse_leave = true;
            need_track_leave = true;
        }
        let (x, y) = inner.client_to_dip(x_px, y_px);
        let layout = inner.layout();

        match inner.pressed {
            Some(HitTarget::Slider(index)) if !inner.refreshing && index < inner.monitors.len() => {
                let row = layout.row_layout(index, inner.scroll_offset);
                let value = slider_value_from_x(x, row.track_left, row.track_right);
                if !inner.slider_already_at(index, value) {
                    let id = inner.monitors[index].id.clone();
                    pending = Some(inner.emit(PopupEvent::BrightnessChanged(id, value)));
                }
            }
            Some(HitTarget::Scrollbar) => {
                if let Some(scrollbar) = layout.scrollbar(inner.scroll_offset) {
                    let next =
                        scroll_offset_for_thumb_top(y - inner.scrollbar_grab_offset, scrollbar);
                    if (next - inner.scroll_offset).abs() > 0.1 {
                        inner.scroll_offset = next;
                        repaint = true;
                    }
                }
            }
            _ => {
                let next_hover = layout.hit_test(
                    x,
                    y,
                    inner.monitors.len(),
                    inner.refreshing,
                    inner.scroll_offset,
                );
                if inner.hovered != next_hover {
                    inner.hovered = next_hover;
                    repaint = true;
                }
            }
        }
    }

    if need_track_leave {
        let mut event = TRACKMOUSEEVENT {
            cbSize: mem::size_of::<TRACKMOUSEEVENT>() as u32,
            dwFlags: TME_LEAVE,
            hwndTrack: hwnd,
            dwHoverTime: 0,
        };
        unsafe {
            TrackMouseEvent(&mut event);
        }
    }
    if let Some((handler, event)) = pending {
        handler(event);
    }
    if repaint {
        invalidate_hwnd(hwnd);
    }
}

fn handle_lbutton_up(hwnd: HWND, lparam: LPARAM) {
    let (x_px, y_px) = unpack_coords(lparam);
    let mut release_capture = false;
    let mut pending = None;
    let mut repaint = false;

    if let Some(popup) = active_popup_for(hwnd) {
        let mut inner = popup.borrow_mut();
        let pressed = inner.pressed.take();
        if pressed.is_some() {
            release_capture = true;
            repaint = true;
        }
        let (x, y) = inner.client_to_dip(x_px, y_px);
        let layout = inner.layout();
        let hit = layout.hit_test(
            x,
            y,
            inner.monitors.len(),
            inner.refreshing,
            inner.scroll_offset,
        );
        inner.hovered = hit;

        if let Some(HitTarget::Button(button)) = pressed
            && hit == Some(HitTarget::Button(button))
            && inner.button_enabled(button)
        {
            pending = Some(inner.trigger_button(button));
        }
    }

    if release_capture {
        unsafe {
            ReleaseCapture();
        }
    }
    if let Some((handler, event)) = pending {
        handler(event);
    }
    if repaint {
        invalidate_hwnd(hwnd);
    }
}

fn handle_mouse_wheel(hwnd: HWND, wparam: WPARAM, lparam: LPARAM) {
    let delta = ((wparam >> 16) as u16 as i16) as i32;
    if delta == 0 {
        return;
    }

    let (screen_x, screen_y) = unpack_coords(lparam);
    let mut pt = POINT {
        x: screen_x,
        y: screen_y,
    };
    unsafe {
        ScreenToClient(hwnd, &mut pt);
    }

    let mut pending = None;
    let mut repaint = false;
    if let Some(popup) = active_popup_for(hwnd) {
        let mut inner = popup.borrow_mut();
        let (x, y) = inner.client_to_dip(pt.x, pt.y);
        let layout = inner.layout();
        let hit = layout.hit_test(
            x,
            y,
            inner.monitors.len(),
            inner.refreshing,
            inner.scroll_offset,
        );
        match hit {
            Some(HitTarget::Slider(index)) if !inner.refreshing && index < inner.monitors.len() => {
                if inner.slider_wheels.len() != inner.monitors.len() {
                    inner.slider_wheels = (0..inner.monitors.len())
                        .map(|_| WheelAccumulator::default())
                        .collect();
                }
                let steps = inner.slider_wheels[index].steps(delta);
                if steps != 0 {
                    let id = inner.monitors[index].id.clone();
                    pending = Some(inner.emit(PopupEvent::BrightnessScrolled(id, steps)));
                }
            }
            _ if !inner.refreshing && layout.max_scroll > 0.0 => {
                let over_list = layout.body_viewport.contains(x, y)
                    || layout
                        .scrollbar(inner.scroll_offset)
                        .is_some_and(|scrollbar| scrollbar.hit_rect.contains(x, y));
                if over_list {
                    let next = (inner.scroll_offset
                        - (delta as f32 / 120.0) * LIST_SCROLL_PIXELS_PER_NOTCH)
                        .clamp(0.0, layout.max_scroll);
                    if (next - inner.scroll_offset).abs() > 0.1 {
                        inner.scroll_offset = next;
                        inner.hovered = layout.hit_test(
                            x,
                            y,
                            inner.monitors.len(),
                            inner.refreshing,
                            inner.scroll_offset,
                        );
                        repaint = true;
                    }
                }
            }
            _ => {}
        }
    }

    if let Some((handler, event)) = pending {
        handler(event);
    }
    if repaint {
        invalidate_hwnd(hwnd);
    }
}

fn handle_key_down(hwnd: HWND, wparam: WPARAM) {
    let key = wparam as u16;
    let mut hide_window = false;
    let mut release_capture = false;
    let mut pending = None;
    let mut repaint = false;

    if let Some(popup) = active_popup_for(hwnd) {
        let mut inner = popup.borrow_mut();
        match key {
            VK_ESCAPE => {
                release_capture = inner.mark_hidden();
                hide_window = true;
                pending = Some(inner.emit(PopupEvent::Closed));
            }
            VK_TAB => {
                let backward = unsafe { GetKeyState(i32::from(VK_SHIFT)) } < 0;
                let targets = inner.focus_targets();
                if !targets.is_empty() {
                    let next = match inner
                        .focused
                        .and_then(|current| targets.iter().position(|&item| item == current))
                    {
                        Some(position) if backward => {
                            targets[(position + targets.len() - 1) % targets.len()]
                        }
                        Some(position) => targets[(position + 1) % targets.len()],
                        None if backward => *targets.last().expect("non-empty targets"),
                        None => targets[0],
                    };
                    inner.focused = Some(next);
                    inner.show_focus_ring = true;
                    if let FocusTarget::Slider(index) = next {
                        let layout = inner.layout();
                        inner.scroll_offset = scroll_offset_to_reveal_row(
                            index,
                            inner.scroll_offset,
                            layout.body_viewport.height(),
                            layout.max_scroll,
                        );
                    }
                    repaint = true;
                }
            }
            VK_LEFT | VK_DOWN | VK_RIGHT | VK_UP | VK_PRIOR | VK_NEXT | VK_HOME | VK_END => {
                if let Some(FocusTarget::Slider(index)) = inner.focused
                    && !inner.refreshing
                    && index < inner.monitors.len()
                {
                    inner.show_focus_ring = true;
                    let layout = inner.layout();
                    inner.scroll_offset = scroll_offset_to_reveal_row(
                        index,
                        inner.scroll_offset,
                        layout.body_viewport.height(),
                        layout.max_scroll,
                    );
                    let id = inner.monitors[index].id.clone();
                    let event = match key {
                        VK_LEFT | VK_DOWN => PopupEvent::BrightnessScrolled(id, -1),
                        VK_RIGHT | VK_UP => PopupEvent::BrightnessScrolled(id, 1),
                        VK_NEXT => PopupEvent::BrightnessScrolled(id, -2),
                        VK_PRIOR => PopupEvent::BrightnessScrolled(id, 2),
                        VK_HOME => PopupEvent::BrightnessChanged(id, 0),
                        VK_END => PopupEvent::BrightnessChanged(id, 100),
                        _ => unreachable!(),
                    };
                    pending = Some(inner.emit(event));
                    repaint = true;
                }
            }
            VK_SPACE | VK_RETURN => {
                if let Some(FocusTarget::Button(button)) = inner.focused
                    && inner.button_enabled(button)
                {
                    inner.show_focus_ring = true;
                    pending = Some(inner.trigger_button(button));
                    repaint = true;
                }
            }
            _ => {}
        }
    }

    if release_capture {
        unsafe {
            ReleaseCapture();
        }
    }
    if hide_window {
        unsafe {
            ShowWindow(hwnd, SW_HIDE);
        }
    }
    if let Some((handler, event)) = pending {
        handler(event);
    }
    if repaint {
        invalidate_hwnd(hwnd);
    }
}

fn handle_close(hwnd: HWND) {
    let (release_capture, pending) = active_popup_for(hwnd)
        .map(|popup| {
            let mut inner = popup.borrow_mut();
            let release_capture = inner.mark_hidden();
            (release_capture, Some(inner.emit(PopupEvent::Closed)))
        })
        .unwrap_or((false, None));

    if release_capture {
        unsafe {
            ReleaseCapture();
        }
    }
    unsafe {
        ShowWindow(hwnd, SW_HIDE);
    }
    if let Some((handler, event)) = pending {
        handler(event);
    }
}

fn invalidate_hwnd(hwnd: HWND) {
    unsafe {
        InvalidateRect(hwnd, ptr::null(), 0);
    }
}

fn apply_dwm_attributes(hwnd: HWND, dark_mode: bool) -> bool {
    let corner_preference = DWMWCP_ROUND;
    let rounded = unsafe {
        DwmSetWindowAttribute(
            hwnd,
            DWMWA_WINDOW_CORNER_PREFERENCE as u32,
            (&raw const corner_preference).cast(),
            mem::size_of_val(&corner_preference) as u32,
        )
    } >= 0;

    let dark_value: i32 = i32::from(dark_mode);
    unsafe {
        DwmSetWindowAttribute(
            hwnd,
            DWMWA_USE_IMMERSIVE_DARK_MODE as u32,
            (&raw const dark_value).cast(),
            mem::size_of_val(&dark_value) as u32,
        );
    }

    // Let our renderer draw a consistent 1px rounded border inside the DWM clip.
    const DWMWA_COLOR_NONE: u32 = 0xFFFF_FFFE;
    let border_color: u32 = DWMWA_COLOR_NONE;
    unsafe {
        DwmSetWindowAttribute(
            hwnd,
            DWMWA_BORDER_COLOR as u32,
            (&raw const border_color).cast(),
            mem::size_of_val(&border_color) as u32,
        );
    }

    rounded
}

fn unpack_coords(lparam: LPARAM) -> (i32, i32) {
    let x = (lparam & 0xFFFF) as u16 as i16 as i32;
    let y = ((lparam >> 16) & 0xFFFF) as u16 as i16 as i32;
    (x, y)
}

#[cfg(test)]
mod tests {
    use super::should_suppress_tray_toggle;

    #[test]
    fn tray_toggle_is_only_suppressed_for_the_click_that_hid_the_popup() {
        assert!(should_suppress_tray_toggle(Some(12), 12));
        assert!(!should_suppress_tray_toggle(Some(12), 13));
        assert!(!should_suppress_tray_toggle(None, 12));
    }
}
