#![cfg_attr(all(windows, not(debug_assertions)), windows_subsystem = "windows")]

mod icons;
mod log;
mod monitor_requests;
mod monitor_state;
mod monitor_worker;
mod notify;
mod popup;
mod popup_layout;
mod popup_render;
mod theme_worker;
mod windows_integration;

use std::cell::{Cell, RefCell};
use std::error::Error;
use std::process;
use std::rc::{Rc, Weak};
use std::sync::Arc;
use std::sync::mpsc::TryRecvError;
use std::time::Instant;

use icons::Icons;
use log::log;
use monbcon::{ApplyReport, BrightnessUpdate, RefreshResult};
use monitor_requests::{MonitorRequests, Recovery, RefreshDecision, Timeout};
use monitor_state::{MonitorState, WheelAccumulator, brightness_after_scroll};
use monitor_worker::{MonitorEvent, MonitorWorker};
use notify::Notify;
use popup::{PopupController, PopupError, PopupEvent, PopupInitState, PopupWindow};
use popup_layout::PopupPlacement;
use theme_worker::{ThemeEvent, ThemeWorker};
use windows_integration::{
    TIMER_MONITOR_TIMEOUT, TIMER_OUTSIDE_CLICK, TrayError, TrayHost, post_to_ui_thread,
    quit_event_loop,
};

thread_local! {
    /// The UI thread's controller, for callbacks that background threads
    /// post to the event loop.
    static APP: RefCell<Weak<AppController>> = const { RefCell::new(Weak::new()) };
}

/// Runs `action` with the controller on the UI thread. Callable from any thread.
fn run_on_app(action: impl FnOnce(&Rc<AppController>) + Send + 'static) {
    post_to_ui_thread(move || {
        if let Some(app) = APP.with(|app| app.borrow().upgrade()) {
            action(&app);
        }
    });
}

/// Builds a UI callback that holds only a weak reference to the controller
/// and does nothing once the controller is gone.
macro_rules! app_callback {
    ($app:expr, |$this:ident $(, $arg:ident)*| $body:expr) => {{
        let app = Rc::downgrade($app);
        move |$($arg),*| {
            if let Some($this) = app.upgrade() {
                $body
            }
        }
    }};
}

/// A notifier that background threads call to run `action` on the UI thread.
fn app_notifier(action: fn(&Rc<AppController>)) -> Notify {
    Arc::new(move || run_on_app(action))
}

fn main() {
    if let Some(exit_code) = theme_worker::run_theme_helper_if_requested() {
        process::exit(exit_code);
    }

    let _single_instance = match windows_integration::acquire_single_instance() {
        Ok(Some(guard)) => guard,
        Ok(None) => return,
        Err(error) => {
            windows_integration::show_error_message(
                "MMB couldn't start",
                &format!("MMB couldn't enforce single-instance mode.\n\n{error}"),
            );
            process::exit(1);
        }
    };

    if let Err(error) = run_app() {
        windows_integration::show_error_message(
            "MMB couldn't start",
            &format!("MMB couldn't start.\n\n{error}"),
        );
        process::exit(1);
    }
}

fn run_app() -> Result<(), Box<dyn Error>> {
    windows_integration::enable_dpi_awareness();
    let app = AppController::new()?;
    app.show_tray()?;
    app.request_refresh();
    app.run();
    Ok(())
}

struct AppController {
    tray: Rc<TrayHost>,
    popup: Rc<PopupController>,
    monitor_state: RefCell<MonitorState>,
    monitor_worker: RefCell<MonitorWorker>,
    theme_worker: ThemeWorker,
    requests: RefCell<MonitorRequests>,
    refreshing: Cell<bool>,
    sync_all: Cell<bool>,
    tray_wheel: RefCell<WheelAccumulator>,
    status_message: RefCell<String>,
    theme_change_in_flight: Cell<bool>,
    dark_mode: Cell<bool>,
    icons: Icons,
}

impl AppController {
    fn new() -> Result<Rc<Self>, Box<dyn Error>> {
        let icons = Icons::load();
        let initial_dark_mode = windows_integration::windows_main_dark_mode()?;
        windows_integration::set_process_menu_dark_mode(initial_dark_mode);
        let tray = Rc::new(TrayHost::new(
            icons.tray(initial_dark_mode),
            format_tray_tooltip(""),
        )?);

        let mouse_watcher = windows_integration::GlobalMouseWatcher::new(
            app_notifier(|app| app.popup.poll_outside_click()),
            Box::new(|x, y, delta| {
                // Called on the hook thread; the precise hit test talks to the
                // shell, so it runs on the UI thread instead.
                run_on_app(move |app| {
                    if windows_integration::point_is_over_tray_icon(x, y) {
                        app.scroll_tray(delta);
                    }
                });
            }),
        )
        .unwrap_or_else(|error| {
            log!("failed to install outside-click watcher: {error}; using polling fallback");
            windows_integration::GlobalMouseWatcher::polling()
        });
        let popup = PopupController::new(Rc::clone(&tray), mouse_watcher);
        let app = Rc::new(Self {
            tray,
            popup,
            monitor_state: RefCell::new(MonitorState::new()),
            monitor_worker: RefCell::new(MonitorWorker::new(app_notifier(
                AppController::drain_monitor_events,
            ))),
            theme_worker: ThemeWorker::new(app_notifier(|app| app.drain_theme_events())),
            requests: RefCell::new(MonitorRequests::new()),
            refreshing: Cell::new(false),
            sync_all: Cell::new(true),
            tray_wheel: RefCell::new(WheelAccumulator::default()),
            status_message: RefCell::new(String::new()),
            theme_change_in_flight: Cell::new(false),
            dark_mode: Cell::new(initial_dark_mode),
            icons,
        });
        // Posted callbacks only run once the event loop starts, so none of
        // the notifiers above can fire before this is set.
        APP.with(|slot| *slot.borrow_mut() = Rc::downgrade(&app));
        app.install_handlers();
        Ok(app)
    }

    fn install_handlers(self: &Rc<Self>) {
        self.tray.set_handlers(
            app_callback!(self, |app, from_menu| {
                if !from_menu && !app.popup.should_toggle_on_tray_click() {
                    return;
                }
                if let Err(error) = app.toggle_popup() {
                    log!("failed to toggle popup: {error}");
                }
            }),
            quit_event_loop,
            app_callback!(self, |app, timer_id| {
                match timer_id {
                    TIMER_MONITOR_TIMEOUT => {
                        app.tray.stop_timer(TIMER_MONITOR_TIMEOUT);
                        app.check_monitor_timeout();
                    }
                    TIMER_OUTSIDE_CLICK => {
                        app.popup.poll_outside_click();
                    }
                    _ => {}
                }
            }),
            app_callback!(self, |app| {
                app.popup.release_if_hidden();
            }),
        );
    }

    fn show_tray(&self) -> Result<(), TrayError> {
        self.tray.show()
    }

    fn run(&self) {
        self.tray.run_event_loop();
    }

    fn create_popup(
        self: &Rc<Self>,
        placement: PopupPlacement,
        accent_rgb: [u8; 3],
    ) -> Result<PopupWindow, PopupError> {
        let init = PopupInitState {
            app_icon_large: self.icons.app_large.as_raw(),
            app_icon_small: self.icons.app_small.as_raw(),
            monitors: self.monitor_state.borrow().entries().to_vec(),
            dark_mode: self.dark_mode.get(),
            accent_rgb,
            sync_all: self.sync_all.get(),
            refreshing: self.refreshing.get(),
            theme_changing: self.theme_change_in_flight.get(),
            status_message: self.status_message.borrow().clone(),
            placement,
        };
        let on_event = Rc::new(app_callback!(self, |app, event| {
            match event {
                PopupEvent::Closed => app.popup.closed(),
                PopupEvent::BrightnessChanged(monitor_id, value) => {
                    app.update_brightness(monitor_id, value);
                }
                PopupEvent::BrightnessScrolled(monitor_id, delta) => {
                    app.scroll_brightness(monitor_id, delta);
                }
                PopupEvent::SyncAllChanged(sync_all) => app.sync_all.set(sync_all),
                PopupEvent::RefreshRequested => app.request_refresh(),
                PopupEvent::ThemeToggleRequested => app.toggle_windows_theme(),
            }
        }));
        PopupWindow::new(init, on_event)
    }

    fn toggle_popup(self: &Rc<Self>) -> Result<(), PopupError> {
        if self.popup.is_open() {
            self.popup.hide();
            return Ok(());
        }

        // Keep the last known theme if it can't be read.
        match windows_integration::windows_main_dark_mode() {
            Ok(current_dark_mode) => self.apply_windows_theme(current_dark_mode),
            Err(error) => {
                log!("failed to read the Windows theme: {error}");
                self.set_status_message("Couldn't read the Windows theme.");
            }
        }

        let dark_mode = self.dark_mode.get();
        let accent_rgb = windows_integration::windows_accent_rgb(dark_mode);
        let monitor_count = self.monitor_state.borrow().monitor_count();
        self.popup
            .open(monitor_count, dark_mode, accent_rgb, |placement| {
                self.create_popup(placement, accent_rgb)
            })
    }

    fn update_brightness(self: &Rc<Self>, monitor_id: String, value: i32) {
        let sync_all = self.sync_all.get();
        let changed =
            self.monitor_state
                .borrow_mut()
                .update_brightness(monitor_id.as_str(), value, sync_all);
        if changed {
            self.sync_monitor_views();
            self.apply_immediately();
        }
    }

    fn scroll_brightness(self: &Rc<Self>, monitor_id: String, steps: i32) {
        let current = self
            .monitor_state
            .borrow()
            .brightness_for_monitor(monitor_id.as_str())
            .unwrap_or(50);
        self.update_brightness(monitor_id, brightness_after_scroll(current, steps));
    }

    /// Handles a raw wheel delta over the tray icon.
    fn scroll_tray(self: &Rc<Self>, delta: i32) {
        let steps = self.tray_wheel.borrow_mut().steps(delta);
        // A refresh replaces every row and drops pending changes, and the
        // popup hides its sliders meanwhile, so ignore the wheel as well.
        if steps == 0 || self.refreshing.get() {
            return;
        }
        let sync_all = self.sync_all.get();
        let changed = self.monitor_state.borrow_mut().scroll_all(steps, sync_all);
        if changed {
            self.sync_monitor_views();
            self.apply_immediately();
        }
    }

    /// Changes the monitor state and keeps the tray tooltip and open popup in
    /// step with it.
    fn update_monitor_state<R>(&self, update: impl FnOnce(&mut MonitorState) -> R) -> R {
        let result = update(&mut self.monitor_state.borrow_mut());
        self.sync_monitor_views();
        result
    }

    fn sync_monitor_views(&self) {
        let state = self.monitor_state.borrow();
        let summary = state.brightness_summary();
        self.tray.set_tooltip(format_tray_tooltip(&summary));
        self.popup.with(|popup| popup.set_monitors(state.entries()));
    }

    /// Applies pending brightness changes now, or as soon as the worker
    /// finishes what it is doing. While a slider is dragged or the wheel
    /// spins, changes made in the meantime collapse into one apply of the
    /// latest values.
    fn apply_immediately(self: &Rc<Self>) {
        if self.requests.borrow_mut().apply_now_or_when_idle() {
            self.send_pending_apply();
        }
    }

    fn send_pending_apply(self: &Rc<Self>) {
        let updates = self.monitor_state.borrow_mut().take_pending();
        if !updates.is_empty() {
            self.request_apply(updates);
        }
    }

    fn request_refresh(self: &Rc<Self>) {
        self.request_refresh_with_status(true);
    }

    fn request_refresh_with_status(self: &Rc<Self>, clear_status: bool) {
        let decision = self.requests.borrow_mut().request_refresh();
        match decision {
            RefreshDecision::Send { request_id } => self.send_refresh(request_id, clear_status),
            RefreshDecision::Coalesced => {}
            RefreshDecision::Deferred => self.set_status_message("Monitor service is still busy."),
        }
    }

    /// Sends a refresh, carrying any brightness changes not applied yet.
    fn send_refresh(self: &Rc<Self>, request_id: u64, clear_status: bool) {
        let updates = self.monitor_state.borrow_mut().take_pending();
        self.set_refreshing(true);
        if clear_status {
            self.set_status_message("");
        }

        let tracked_updates = updates.clone();
        let queued = if updates.is_empty() {
            self.monitor_worker.borrow().refresh(request_id)
        } else {
            self.monitor_worker
                .borrow()
                .apply_then_refresh(request_id, updates)
        };
        match queued {
            Ok(()) => self
                .requests
                .borrow_mut()
                .track(request_id, tracked_updates),
            Err(error) => {
                log!("failed to queue monitor refresh: {}", error.message);
                self.update_monitor_state(|state| state.restore_unsent(&error.updates));
                self.requests.borrow_mut().cancel_refresh();
                self.set_refreshing(false);
                self.set_status_message("Couldn't refresh monitors.");
            }
        }
    }

    fn request_apply(self: &Rc<Self>, updates: Vec<BrightnessUpdate>) {
        let request_id = self.requests.borrow_mut().begin_apply();
        let tracked_updates = updates.clone();
        match self.monitor_worker.borrow().apply(request_id, updates) {
            Ok(()) => self
                .requests
                .borrow_mut()
                .track(request_id, tracked_updates),
            Err(error) => {
                log!("failed to queue brightness update: {}", error.message);
                self.update_monitor_state(|state| state.restore_unsent(&error.updates));
                self.set_status_message("Couldn't change brightness.");
            }
        }
    }

    fn drain_monitor_events(self: &Rc<Self>) {
        loop {
            let event = self.monitor_worker.borrow().try_recv();
            match event {
                Ok(MonitorEvent::Started { request_id }) => {
                    self.requests
                        .borrow_mut()
                        .mark_started(request_id, Instant::now());
                }
                Ok(MonitorEvent::Refreshed {
                    request_id,
                    apply_report,
                    result,
                }) => {
                    self.handle_refresh_result(request_id, apply_report, result);
                    self.finish_worker_request(request_id);
                }
                Ok(MonitorEvent::Applied { request_id, report }) => {
                    self.handle_apply_report(report);
                    self.finish_worker_request(request_id);
                }
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => {
                    log!("monitor worker disconnected");
                    self.restart_monitor_worker("Monitor service stopped.");
                    return;
                }
            }
        }

        self.arm_monitor_timeout();
    }

    /// Wakes up when the oldest running worker request would time out.
    fn arm_monitor_timeout(&self) {
        let deadline = self.requests.borrow().next_deadline();
        let Some(deadline) = deadline else {
            self.tray.stop_timer(TIMER_MONITOR_TIMEOUT);
            return;
        };

        self.tray.start_timer(
            TIMER_MONITOR_TIMEOUT,
            deadline.saturating_duration_since(Instant::now()),
        );
    }

    fn check_monitor_timeout(self: &Rc<Self>) {
        let timeout = self.requests.borrow_mut().check_timeout(Instant::now());
        match timeout {
            Timeout::None => {}
            Timeout::Stalled => {
                log!("monitor worker timed out");
                self.set_refreshing(false);
                self.set_status_message("Monitor service timed out.");
            }
            Timeout::Abandon => {
                self.abandon_monitor_worker();
                return;
            }
        }
        self.arm_monitor_timeout();
    }

    /// Replaces a worker stuck in a hardware call. Its thread can't be
    /// stopped, so it is left behind and ends once the call returns.
    fn abandon_monitor_worker(self: &Rc<Self>) {
        log!("monitor worker stopped responding; replacing it");
        let abandoned = self.requests.borrow_mut().abandon();
        self.replace_monitor_worker(
            &abandoned.updates,
            "Monitor service stopped responding.",
            abandoned.refresh,
        );
    }

    fn handle_refresh_result(
        self: &Rc<Self>,
        request_id: u64,
        apply_report: Option<ApplyReport>,
        result: Result<RefreshResult, String>,
    ) {
        if !self.requests.borrow().is_latest_refresh(request_id) {
            return;
        }

        if let Some(report) = apply_report {
            self.handle_apply_report(report);
        }
        match result {
            Ok(result) => {
                let has_warnings = !result.warnings.is_empty();
                for warning in result.warnings {
                    log!("{warning}");
                }
                self.update_monitor_state(|state| {
                    state.replace_snapshots(result.generation, result.snapshots)
                });
                self.set_status_message(if has_warnings {
                    "Some monitors couldn't be refreshed."
                } else {
                    ""
                });
            }
            Err(error) => {
                log!("failed to refresh monitors: {error}");
                self.set_status_message("Couldn't refresh monitors.");
            }
        }

        let monitor_count = self.monitor_state.borrow().monitor_count();
        self.popup.relayout(monitor_count);

        let follow_up = self.requests.borrow_mut().complete_refresh();
        match follow_up {
            Some(request_id) => self.send_refresh(request_id, true),
            None => self.set_refreshing(false),
        }
    }

    fn handle_apply_report(&self, report: ApplyReport) {
        let errors = self.update_monitor_state(|state| state.reconcile_apply_report(report));
        if errors.is_empty() {
            self.set_status_message("");
        } else {
            for error in errors {
                log!("{error}");
            }
            self.set_status_message("Couldn't change brightness.");
        }
    }

    fn finish_worker_request(self: &Rc<Self>, request_id: u64) {
        let recovery = self.requests.borrow_mut().finish(request_id);
        match recovery {
            Some(Recovery::Refresh) => self.request_refresh(),
            Some(Recovery::ResumeApply) if self.monitor_state.borrow().has_pending() => {
                self.apply_immediately();
            }
            Some(Recovery::ResumeApply) | None => {}
        }
        if self.requests.borrow_mut().take_apply_when_idle() {
            self.apply_immediately();
        }
    }

    fn restart_monitor_worker(self: &Rc<Self>, status_message: &str) {
        let updates = self.requests.borrow_mut().reset();
        self.replace_monitor_worker(&updates, status_message, true);
    }

    /// Starts a fresh worker and rolls back the brightness changes the old
    /// one never confirmed.
    fn replace_monitor_worker(
        self: &Rc<Self>,
        unsent: &[BrightnessUpdate],
        status_message: &str,
        auto_refresh: bool,
    ) {
        self.monitor_worker.replace(MonitorWorker::new(app_notifier(
            AppController::drain_monitor_events,
        )));
        self.tray.stop_timer(TIMER_MONITOR_TIMEOUT);
        self.set_refreshing(false);
        self.set_status_message(status_message);

        if auto_refresh {
            self.update_monitor_state(|state| state.rollback_for_worker_reset(unsent));
            self.request_refresh_with_status(false);
        } else {
            self.update_monitor_state(MonitorState::clear);
            self.popup.relayout(0);
        }
    }

    fn set_status_message(&self, message: &str) {
        {
            let mut slot = self.status_message.borrow_mut();
            slot.clear();
            slot.push_str(message);
        }
        self.popup.with(|popup| popup.set_status_message(message));
    }

    fn set_refreshing(&self, refreshing: bool) {
        self.refreshing.set(refreshing);
        self.popup.with(|popup| popup.set_refreshing(refreshing));
    }

    fn toggle_windows_theme(self: &Rc<Self>) {
        if self.theme_change_in_flight.replace(true) {
            return;
        }
        self.popup.with(|popup| popup.set_theme_changing(true));
        self.set_status_message("");

        if let Err(error) = self.theme_worker.toggle() {
            log!("failed to queue Windows theme change: {error}");
            self.finish_theme_change();
            self.set_status_message("Couldn't change Windows theme.");
        }
    }

    fn drain_theme_events(&self) {
        while let Some(event) = self.theme_worker.try_recv() {
            match event {
                ThemeEvent::Changed(Ok(dark_mode)) => {
                    self.apply_windows_theme(dark_mode);
                }
                ThemeEvent::Changed(Err(error)) => {
                    log!("Windows theme watcher stopped: {error}");
                }
                ThemeEvent::Toggled(Ok(dark_mode)) => {
                    self.apply_windows_theme(dark_mode);
                    self.finish_theme_change();
                }
                ThemeEvent::Toggled(Err(error)) => {
                    log!("failed to change Windows theme: {error}");
                    if let Ok(dark_mode) = windows_integration::windows_main_dark_mode() {
                        self.apply_windows_theme(dark_mode);
                    }
                    self.finish_theme_change();
                    self.set_status_message("Couldn't change Windows theme.");
                }
                ThemeEvent::ToggleStopped => {
                    log!("theme worker stopped");
                    self.finish_theme_change();
                    self.set_status_message("Theme service stopped.");
                }
            }
        }
    }

    fn finish_theme_change(&self) {
        self.theme_change_in_flight.set(false);
        self.popup.with(|popup| popup.set_theme_changing(false));
    }

    fn apply_windows_theme(&self, dark_mode: bool) {
        if self.dark_mode.replace(dark_mode) == dark_mode {
            return;
        }
        windows_integration::set_process_menu_dark_mode(dark_mode);
        self.tray.set_icon(self.icons.tray(dark_mode));
        let accent_rgb = windows_integration::windows_accent_rgb(dark_mode);
        self.popup
            .with(|popup| popup.set_dark_mode(dark_mode, accent_rgb));
    }
}

fn format_tray_tooltip(brightness_summary: &str) -> String {
    let version = env!("CARGO_PKG_VERSION");
    if brightness_summary.is_empty() {
        format!("MMB {version}")
    } else {
        format!("MMB {version}\n{brightness_summary}")
    }
}

#[cfg(test)]
mod tests {
    use super::format_tray_tooltip;

    #[test]
    fn tray_tooltip_includes_version_and_optional_summary() {
        let version = env!("CARGO_PKG_VERSION");
        assert_eq!(format_tray_tooltip(""), format!("MMB {version}"));
        assert_eq!(
            format_tray_tooltip("Brightness: 70%"),
            format!("MMB {version}\nBrightness: 70%")
        );
    }
}
