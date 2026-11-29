use std::cell::Cell;
use std::env;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::sync::mpsc::{self, Receiver, Sender, TryRecvError};
use std::thread;
use std::time::{Duration, Instant};

use crate::notify::{Notify, NotifyOnExit};
use crate::windows_integration;

const THEME_HELPER_ARGUMENT: &str = "--mmb-theme-helper";
const THEME_HELPER_TIMEOUT: Duration = Duration::from_secs(10);
const THEME_HELPER_POLL_INTERVAL: Duration = Duration::from_millis(25);

enum ThemeCommand {
    Toggle,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum ThemeEvent {
    Changed(Result<bool, String>),
    Toggled(Result<bool, String>),
    ToggleStopped,
}

pub(crate) struct ThemeWorker {
    commands: Sender<ThemeCommand>,
    toggle_events: Receiver<Result<bool, String>>,
    watch_events: Receiver<Result<bool, String>>,
    toggle_disconnected: Cell<bool>,
    watch_disconnected: Cell<bool>,
}

impl ThemeWorker {
    pub(crate) fn new(notify: Notify) -> Self {
        let (command_sender, command_receiver) = mpsc::channel();
        let (toggle_sender, toggle_events) = mpsc::channel();
        let (watch_sender, watch_events) = mpsc::channel();
        let toggle_notify = Arc::clone(&notify);
        thread::spawn(move || {
            let _notify_on_exit = NotifyOnExit(Arc::clone(&toggle_notify));
            let toggle_sender = toggle_sender;
            while let Ok(ThemeCommand::Toggle) = command_receiver.recv() {
                let result = windows_integration::next_windows_dark_mode()
                    .map_err(|error| error.to_string())
                    .and_then(run_theme_helper)
                    .and_then(|()| {
                        windows_integration::windows_main_dark_mode()
                            .map_err(|error| error.to_string())
                    });
                let sent = toggle_sender.send(result).is_ok();
                toggle_notify();
                if !sent {
                    break;
                }
            }
        });
        spawn_theme_watcher(watch_sender, notify);

        Self {
            commands: command_sender,
            toggle_events,
            watch_events,
            toggle_disconnected: Cell::new(false),
            watch_disconnected: Cell::new(false),
        }
    }

    pub(crate) fn toggle(&self) -> Result<(), String> {
        self.commands
            .send(ThemeCommand::Toggle)
            .map_err(|error| error.to_string())
    }

    pub(crate) fn try_recv(&self) -> Option<ThemeEvent> {
        if !self.toggle_disconnected.get() {
            match self.toggle_events.try_recv() {
                Ok(result) => return Some(ThemeEvent::Toggled(result)),
                Err(TryRecvError::Empty) => {}
                Err(TryRecvError::Disconnected) => {
                    self.toggle_disconnected.set(true);
                    return Some(ThemeEvent::ToggleStopped);
                }
            }
        }
        if !self.watch_disconnected.get() {
            match self.watch_events.try_recv() {
                Ok(result) => return Some(ThemeEvent::Changed(result)),
                Err(TryRecvError::Empty) => {}
                Err(TryRecvError::Disconnected) => {
                    self.watch_disconnected.set(true);
                }
            }
        }
        None
    }
}

fn spawn_theme_watcher(event_sender: Sender<Result<bool, String>>, notify: Notify) {
    #[cfg(windows)]
    thread::spawn(move || {
        let _notify_on_exit = NotifyOnExit(Arc::clone(&notify));
        let event_sender = event_sender;
        let watcher = match windows_integration::WindowsThemeWatcher::new() {
            Ok(watcher) => watcher,
            Err(error) => {
                let _ = event_sender.send(Err(error.to_string()));
                return;
            }
        };

        loop {
            let result = watcher
                .wait_for_change()
                .and_then(|()| windows_integration::windows_main_dark_mode());
            let stop = result.is_err();
            let sent = event_sender
                .send(result.map_err(|error| error.to_string()))
                .is_ok();
            notify();
            if !sent || stop {
                break;
            }
        }
    });

    #[cfg(not(windows))]
    drop((event_sender, notify));
}

pub(crate) fn run_theme_helper_if_requested() -> Option<i32> {
    let arguments = env::args().skip(1).collect::<Vec<_>>();
    let dark_mode = match parse_theme_helper_arguments(&arguments)? {
        Ok(dark_mode) => dark_mode,
        Err(()) => return Some(2),
    };

    Some(
        windows_integration::set_windows_dark_mode(dark_mode)
            .map(|()| 0)
            .unwrap_or(1),
    )
}

fn parse_theme_helper_arguments(arguments: &[String]) -> Option<Result<bool, ()>> {
    if arguments.first().map(String::as_str) != Some(THEME_HELPER_ARGUMENT) {
        return None;
    }

    Some(match arguments {
        [_, mode] if mode == "dark" => Ok(true),
        [_, mode] if mode == "light" => Ok(false),
        _ => Err(()),
    })
}

fn run_theme_helper(dark_mode: bool) -> Result<(), String> {
    let executable = env::current_exe()
        .map_err(|error| format!("failed to locate the theme helper executable: {error}"))?;
    let mut child = Command::new(executable)
        .arg(THEME_HELPER_ARGUMENT)
        .arg(if dark_mode { "dark" } else { "light" })
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|error| format!("failed to start the theme helper: {error}"))?;
    let deadline = Instant::now() + THEME_HELPER_TIMEOUT;

    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => return Ok(()),
            Ok(Some(status)) => {
                return Err(format!("theme helper exited with status {status}"));
            }
            Ok(None) if Instant::now() < deadline => thread::sleep(THEME_HELPER_POLL_INTERVAL),
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("theme helper timed out".into());
            }
            Err(error) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("failed to wait for the theme helper: {error}"));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;
    use std::sync::mpsc;

    use super::{ThemeEvent, ThemeWorker, parse_theme_helper_arguments};

    fn arguments(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| (*value).into()).collect()
    }

    #[test]
    fn theme_helper_arguments_are_strictly_scoped() {
        assert_eq!(parse_theme_helper_arguments(&arguments(&[])), None);
        assert_eq!(
            parse_theme_helper_arguments(&arguments(&["--unrelated"])),
            None
        );
        assert_eq!(
            parse_theme_helper_arguments(&arguments(&["--mmb-theme-helper", "dark"])),
            Some(Ok(true))
        );
        assert_eq!(
            parse_theme_helper_arguments(&arguments(&["--mmb-theme-helper", "light"])),
            Some(Ok(false))
        );
        assert_eq!(
            parse_theme_helper_arguments(&arguments(&["--mmb-theme-helper"])),
            Some(Err(()))
        );
    }

    #[test]
    fn toggle_stop_is_reported_even_while_watcher_channel_is_open() {
        let (command_sender, _command_receiver) = mpsc::channel();
        let (toggle_sender, toggle_events) = mpsc::channel();
        let (watch_sender, watch_events) = mpsc::channel();
        let worker = ThemeWorker {
            commands: command_sender,
            toggle_events,
            watch_events,
            toggle_disconnected: Cell::new(false),
            watch_disconnected: Cell::new(false),
        };

        drop(toggle_sender);
        assert_eq!(worker.try_recv(), Some(ThemeEvent::ToggleStopped));
        assert_eq!(worker.try_recv(), None);

        watch_sender.send(Ok(true)).unwrap();
        assert_eq!(worker.try_recv(), Some(ThemeEvent::Changed(Ok(true))));
        assert_eq!(worker.try_recv(), None);
    }
}
