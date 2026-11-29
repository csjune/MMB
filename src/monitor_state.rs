use std::collections::HashMap;
use std::rc::Rc;

use slint::{Model, VecModel};

use crate::MonitorEntry;
use monbcon::{ApplyReport, BrightnessUpdate, MonitorId, MonitorSnapshot};

const TOOLTIP_NAME_MAX_CHARS: usize = 24;
const TOOLTIP_SUMMARY_MAX_CHARS: usize = 110;

pub(crate) struct MonitorState {
    generation: u64,
    model: Rc<VecModel<MonitorEntry>>,
    confirmed: HashMap<MonitorId, i32>,
    pending: HashMap<MonitorId, i32>,
}

impl MonitorState {
    pub(crate) fn new() -> Self {
        Self {
            generation: 0,
            model: Rc::new(VecModel::from(Vec::new())),
            confirmed: HashMap::new(),
            pending: HashMap::new(),
        }
    }

    pub(crate) fn model(&self) -> Rc<VecModel<MonitorEntry>> {
        Rc::clone(&self.model)
    }

    pub(crate) fn replace_snapshots(&mut self, generation: u64, snapshots: Vec<MonitorSnapshot>) {
        let confirmed = snapshots
            .iter()
            .map(|monitor| (monitor.id.clone(), monitor.brightness))
            .collect();
        let entries: Vec<MonitorEntry> = snapshots
            .into_iter()
            .map(|monitor| MonitorEntry {
                id: monitor.id.as_str().into(),
                name: monitor.name.into(),
                brightness: monitor.brightness,
            })
            .collect();

        self.generation = generation;
        self.confirmed = confirmed;
        self.pending.clear();
        self.model.set_vec(entries);
    }

    pub(crate) fn update_brightness(
        &mut self,
        monitor_id: &str,
        value: i32,
        sync_all: bool,
    ) -> bool {
        let value = value.clamp(0, 100);
        let mut changed = false;

        if sync_all {
            for row in 0..self.model.row_count() {
                if self.set_row_brightness(row, value) {
                    changed = true;
                }
            }
        } else if let Some(row) = self.row_for_monitor(monitor_id) {
            changed = self.set_row_brightness(row, value);
        }

        changed
    }

    /// Scrolls every monitor at once, as the tray icon has no single slider.
    /// With sync enabled all monitors follow the first one; otherwise each
    /// monitor steps from its own value.
    pub(crate) fn scroll_all(&mut self, steps: i32, sync_all: bool) -> bool {
        let Some(first) = self.model.row_data(0) else {
            return false;
        };
        let synced_value = brightness_after_scroll(first.brightness, steps);
        let mut changed = false;

        for row in 0..self.model.row_count() {
            let value = if sync_all {
                synced_value
            } else {
                let Some(entry) = self.model.row_data(row) else {
                    continue;
                };
                brightness_after_scroll(entry.brightness, steps)
            };
            if self.set_row_brightness(row, value) {
                changed = true;
            }
        }

        changed
    }

    /// Short brightness description for the tray tooltip, which Windows
    /// truncates to 127 characters.
    pub(crate) fn brightness_summary(&self) -> String {
        let entries: Vec<MonitorEntry> = self.model.iter().collect();
        let Some(first) = entries.first() else {
            return String::new();
        };

        if entries
            .iter()
            .all(|entry| entry.brightness == first.brightness)
        {
            return format!("Brightness: {}%", first.brightness);
        }

        let lines: Vec<String> = entries
            .iter()
            .map(|entry| {
                format!(
                    "{}: {}%",
                    elide(&entry.name, TOOLTIP_NAME_MAX_CHARS),
                    entry.brightness
                )
            })
            .collect();

        format_tooltip_lines(&lines, TOOLTIP_SUMMARY_MAX_CHARS)
    }

    pub(crate) fn rollback_for_worker_reset(&mut self, in_flight: &[BrightnessUpdate]) {
        let pending = self.take_pending();
        self.restore_unsent(&pending);
        self.restore_unsent(in_flight);
    }

    pub(crate) fn clear(&mut self) {
        self.replace_snapshots(0, Vec::new());
    }

    pub(crate) fn take_pending(&mut self) -> Vec<BrightnessUpdate> {
        std::mem::take(&mut self.pending)
            .into_iter()
            .map(|(id, value)| BrightnessUpdate {
                generation: self.generation,
                id,
                value,
            })
            .collect()
    }

    pub(crate) fn restore_unsent(&mut self, updates: &[BrightnessUpdate]) {
        for update in updates {
            if update.generation != self.generation || self.pending.contains_key(&update.id) {
                continue;
            }
            let Some(confirmed) = self.confirmed.get(&update.id).copied() else {
                continue;
            };
            let Some(row) = self.row_for_monitor(update.id.as_str()) else {
                continue;
            };
            let Some(mut entry) = self.model.row_data(row) else {
                continue;
            };
            if entry.brightness == update.value {
                entry.brightness = confirmed;
                self.model.set_row_data(row, entry);
            }
        }
    }

    pub(crate) fn reconcile_apply_report(&mut self, report: ApplyReport) -> Vec<String> {
        let mut errors = Vec::new();

        for outcome in report.outcomes {
            if outcome.generation != self.generation {
                continue;
            }

            let Some(error) = outcome.error else {
                if let Some(effective) = outcome.effective {
                    self.confirmed.insert(outcome.id, effective);
                }
                continue;
            };

            errors.push(format!(
                "failed to apply brightness for monitor {}: {error}",
                outcome.id
            ));

            if self.pending.contains_key(&outcome.id) {
                continue;
            }

            let Some(row) = self.row_for_monitor(outcome.id.as_str()) else {
                continue;
            };
            let Some(mut entry) = self.model.row_data(row) else {
                continue;
            };

            if entry.brightness == outcome.requested
                && let Some(effective) = outcome.effective
            {
                entry.brightness = effective;
                self.model.set_row_data(row, entry);
            }
        }

        errors
    }

    pub(crate) fn has_monitors(&self) -> bool {
        self.model.row_count() > 0
    }

    pub(crate) fn has_pending(&self) -> bool {
        !self.pending.is_empty()
    }

    pub(crate) fn monitor_count(&self) -> usize {
        self.model.row_count()
    }

    pub(crate) fn brightness_for_monitor(&self, monitor_id: &str) -> Option<i32> {
        self.row_for_monitor(monitor_id)
            .and_then(|row| self.model.row_data(row))
            .map(|entry| entry.brightness)
    }

    fn row_for_monitor(&self, monitor_id: &str) -> Option<usize> {
        (0..self.model.row_count()).find(|&row| {
            self.model
                .row_data(row)
                .is_some_and(|entry| entry.id.as_str() == monitor_id)
        })
    }

    fn set_row_brightness(&mut self, row: usize, value: i32) -> bool {
        let Some(mut entry) = self.model.row_data(row) else {
            return false;
        };
        if entry.brightness == value {
            return false;
        }
        entry.brightness = value;
        let monitor_id = MonitorId::new(entry.id.as_str());
        self.model.set_row_data(row, entry);
        self.pending.insert(monitor_id, value);
        true
    }
}

fn format_tooltip_lines(lines: &[String], max_chars: usize) -> String {
    let full_chars: usize = lines.iter().map(|line| line.chars().count()).sum::<usize>()
        + lines.len().saturating_sub(1);
    if full_chars <= max_chars {
        return lines.join("\n");
    }

    let mut kept = 0;
    let mut used_chars = 0;
    for (index, line) in lines.iter().enumerate() {
        let shown = index + 1;
        let remaining = lines.len() - shown;
        let suffix_chars = if remaining == 0 {
            0
        } else {
            format!("\n+{remaining} more").chars().count()
        };
        let line_chars = line.chars().count();
        let next_used = if index == 0 {
            line_chars
        } else {
            used_chars + 1 + line_chars
        };
        if next_used + suffix_chars <= max_chars {
            kept = shown;
            used_chars = next_used;
        } else {
            break;
        }
    }

    if kept == 0 {
        return elide(&lines[0], max_chars);
    }

    let mut result = lines[..kept].join("\n");
    let remaining = lines.len() - kept;
    if remaining > 0 {
        result.push_str(&format!("\n+{remaining} more"));
    }
    result
}

fn elide(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_owned();
    }
    let mut elided: String = text.chars().take(max_chars - 1).collect();
    elided.push('…');
    elided
}

/// Moves `current` by `steps` five-percent steps, snapping to the 5% grid
/// first. Positive steps brighten.
pub(crate) fn brightness_after_scroll(current: i32, steps: i32) -> i32 {
    (0..steps.unsigned_abs()).fold(current, |value, _| {
        if steps > 0 {
            ((value / 5) + 1) * 5
        } else {
            (((value + 4) / 5) - 1) * 5
        }
        .clamp(0, 100)
    })
}

/// One notch of a standard mouse wheel, in `WM_MOUSEWHEEL` units.
const WHEEL_DELTA: i32 = 120;

/// Turns raw wheel deltas into whole brightness steps. Precision touchpads
/// and free-spinning wheels send many small deltas, which would otherwise
/// each move a full step.
#[derive(Default)]
pub(crate) struct WheelAccumulator {
    remainder: i32,
}

impl WheelAccumulator {
    pub(crate) fn steps(&mut self, delta: i32) -> i32 {
        // Turning the wheel back starts over instead of first cancelling out
        // the partial notch.
        if delta.signum() != self.remainder.signum() {
            self.remainder = 0;
        }
        self.remainder += delta;
        let steps = self.remainder / WHEEL_DELTA;
        self.remainder %= WHEEL_DELTA;
        steps
    }
}

#[cfg(test)]
mod tests {
    use slint::Model;

    use super::{MonitorState, WheelAccumulator, brightness_after_scroll};
    use monbcon::{ApplyError, ApplyOutcome, ApplyReport, MonitorId, MonitorSnapshot};

    fn failed_report(
        generation: u64,
        id: MonitorId,
        requested: i32,
        effective: i32,
    ) -> ApplyReport {
        ApplyReport::new(vec![ApplyOutcome::new(
            generation,
            id,
            requested,
            Some(effective),
            Some(ApplyError::Backend("test failure".into())),
        )])
    }

    #[test]
    fn scroll_snaps_to_the_next_five_percent_step() {
        assert_eq!(brightness_after_scroll(73, 1), 75);
        assert_eq!(brightness_after_scroll(73, -1), 70);
        assert_eq!(brightness_after_scroll(75, 1), 80);
        assert_eq!(brightness_after_scroll(75, -1), 70);
    }

    #[test]
    fn scroll_moves_one_step_per_notch() {
        assert_eq!(brightness_after_scroll(73, 3), 85);
        assert_eq!(brightness_after_scroll(73, -2), 65);
        assert_eq!(brightness_after_scroll(73, 0), 73);
    }

    #[test]
    fn scroll_clamps_to_the_brightness_range() {
        assert_eq!(brightness_after_scroll(100, 1), 100);
        assert_eq!(brightness_after_scroll(0, -1), 0);
        assert_eq!(brightness_after_scroll(90, 5), 100);
    }

    #[test]
    fn small_wheel_deltas_add_up_to_whole_notches() {
        let mut wheel = WheelAccumulator::default();
        assert_eq!(wheel.steps(40), 0);
        assert_eq!(wheel.steps(40), 0);
        assert_eq!(wheel.steps(40), 1);
        assert_eq!(wheel.steps(-120), -1);
    }

    #[test]
    fn a_big_wheel_delta_moves_several_steps_and_keeps_the_rest() {
        let mut wheel = WheelAccumulator::default();
        assert_eq!(wheel.steps(300), 2);
        assert_eq!(wheel.steps(60), 1);
    }

    #[test]
    fn turning_the_wheel_back_drops_the_partial_notch() {
        let mut wheel = WheelAccumulator::default();
        assert_eq!(wheel.steps(100), 0);
        assert_eq!(wheel.steps(-30), 0);
        assert_eq!(wheel.steps(-90), -1);
    }

    fn state_with(brightness: &[(&str, i32)]) -> MonitorState {
        let mut state = MonitorState::new();
        state.replace_snapshots(
            1,
            brightness
                .iter()
                .map(|&(name, brightness)| {
                    MonitorSnapshot::new(MonitorId::new(format!("wmi:{name}")), name, brightness)
                })
                .collect(),
        );
        state
    }

    fn brightness_values(state: &MonitorState) -> Vec<i32> {
        state.model().iter().map(|entry| entry.brightness).collect()
    }

    #[test]
    fn tray_scroll_with_sync_moves_every_monitor_to_the_first_monitors_step() {
        let mut state = state_with(&[("A", 40), ("B", 73)]);
        state.scroll_all(1, true);
        assert_eq!(brightness_values(&state), vec![45, 45]);
        assert_eq!(state.take_pending().len(), 2);
    }

    #[test]
    fn tray_scroll_without_sync_steps_each_monitor_from_its_own_value() {
        let mut state = state_with(&[("A", 40), ("B", 73)]);
        state.scroll_all(-1, false);
        assert_eq!(brightness_values(&state), vec![35, 70]);
    }

    #[test]
    fn tray_scroll_without_monitors_does_nothing() {
        let mut state = MonitorState::new();
        state.scroll_all(1, true);
        assert!(!state.has_pending());
    }

    #[test]
    fn brightness_summary_collapses_equal_values() {
        assert_eq!(MonitorState::new().brightness_summary(), "");
        assert_eq!(
            state_with(&[("A", 70), ("B", 70)]).brightness_summary(),
            "Brightness: 70%"
        );
    }

    #[test]
    fn brightness_summary_lists_monitors_with_different_values() {
        assert_eq!(
            state_with(&[("A very long monitor name here", 40), ("B", 75)]).brightness_summary(),
            "A very long monitor nam…: 40%\nB: 75%"
        );
    }

    #[test]
    fn failed_apply_restores_the_previous_value() {
        let id = MonitorId::new("wmi:test");
        let mut state = MonitorState::new();
        state.replace_snapshots(1, vec![MonitorSnapshot::new(id.clone(), "Test", 40)]);
        state.update_brightness(id.as_str(), 75, false);
        state.take_pending();

        let errors = state.reconcile_apply_report(failed_report(1, id, 75, 40));

        assert_eq!(errors.len(), 1);
        assert_eq!(state.model().row_data(0).unwrap().brightness, 40);
    }

    #[test]
    fn failed_old_apply_does_not_overwrite_a_newer_change() {
        let id = MonitorId::new("wmi:test");
        let mut state = MonitorState::new();
        state.replace_snapshots(1, vec![MonitorSnapshot::new(id.clone(), "Test", 40)]);
        state.update_brightness(id.as_str(), 75, false);
        state.take_pending();
        state.update_brightness(id.as_str(), 80, false);

        state.reconcile_apply_report(failed_report(1, id, 75, 40));

        assert_eq!(state.model().row_data(0).unwrap().brightness, 80);
    }

    #[test]
    fn unsent_apply_restores_the_last_confirmed_value() {
        let id = MonitorId::new("wmi:test");
        let mut state = MonitorState::new();
        state.replace_snapshots(1, vec![MonitorSnapshot::new(id.clone(), "Test", 40)]);
        state.update_brightness(id.as_str(), 75, false);
        let updates = state.take_pending();

        state.restore_unsent(&updates);

        assert_eq!(state.model().row_data(0).unwrap().brightness, 40);
    }

    #[test]
    fn stale_apply_report_does_not_modify_a_new_generation() {
        let id = MonitorId::new("wmi:test");
        let mut state = MonitorState::new();
        state.replace_snapshots(2, vec![MonitorSnapshot::new(id.clone(), "Test", 60)]);

        state.reconcile_apply_report(failed_report(1, id, 60, 20));

        assert_eq!(state.model().row_data(0).unwrap().brightness, 60);
    }

    #[test]
    fn unchanged_brightness_updates_do_not_queue_pending_writes() {
        let mut state = state_with(&[("A", 0), ("B", 50)]);
        assert!(!state.update_brightness("wmi:A", 0, false));
        assert!(!state.has_pending());

        assert!(state.update_brightness("wmi:A", 50, true));
        assert_eq!(state.take_pending().len(), 1);

        let mut at_bounds = state_with(&[("A", 100)]);
        assert!(!at_bounds.scroll_all(1, true));
        assert!(!at_bounds.has_pending());
    }

    #[test]
    fn worker_reset_rollback_restores_pending_and_inflight_changes() {
        let mut state = state_with(&[("A", 40), ("B", 60)]);
        assert!(state.update_brightness("wmi:A", 75, false));
        let in_flight = state.take_pending();
        assert!(state.update_brightness("wmi:B", 85, false));

        state.rollback_for_worker_reset(&in_flight);

        assert!(!state.has_pending());
        assert_eq!(brightness_values(&state), vec![40, 60]);
    }

    #[test]
    fn brightness_summary_caps_many_monitors_within_tooltip_budget() {
        let state = state_with(&[
            ("Monitor One Long Display Name", 10),
            ("Monitor Two Long Display Name", 20),
            ("Monitor Three Long Display Name", 30),
            ("Monitor Four Long Display Name", 40),
            ("Monitor Five Long Display Name", 50),
        ]);
        let summary = state.brightness_summary();
        assert!(summary.chars().count() <= super::TOOLTIP_SUMMARY_MAX_CHARS);
        assert!(summary.ends_with(" more"));
    }
}
