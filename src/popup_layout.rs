use crate::windows_integration::WorkArea;

pub(crate) const WINDOW_WIDTH: f32 = 348.0;
pub(crate) const MIN_WINDOW_HEIGHT: f32 = 148.0;
pub(crate) const MAX_WINDOW_HEIGHT: f32 = 560.0;
pub(crate) const EMPTY_BODY_HEIGHT: f32 = 104.0;
pub(crate) const MONITOR_ROW_HEIGHT: f32 = 70.0;
pub(crate) const MONITOR_ROW_SPACING: f32 = 12.0;
pub(crate) const CONTENT_PADDING: f32 = 14.0;
pub(crate) const BODY_PADDING: f32 = 10.0;
pub(crate) const FOOTER_HEIGHT: f32 = 54.0;
pub(crate) const DIVIDER_HEIGHT: f32 = 1.0;
pub(crate) const BUTTON_SIZE: f32 = 32.0;
pub(crate) const BUTTON_SPACING: f32 = 8.0;
pub(crate) const CHROME_HEIGHT: f32 = BODY_PADDING * 2.0 + DIVIDER_HEIGHT + FOOTER_HEIGHT;
pub(crate) const CONTENT_WIDTH: f32 = WINDOW_WIDTH - CONTENT_PADDING * 2.0;

pub(crate) const TRACK_INSET: f32 = 10.0;
pub(crate) const HEADER_HEIGHT: f32 = 24.0;
pub(crate) const SLIDER_ROW_GAP: f32 = 6.0;
pub(crate) const SLIDER_TOTAL_HEIGHT: f32 = 34.0;
pub(crate) const SLIDER_HEIGHT: f32 = 24.0;
pub(crate) const THUMB_SIZE: f32 = 20.0;
pub(crate) const TICK_WIDTH: f32 = 2.0;
pub(crate) const TICK_HEIGHT: f32 = 7.0;
pub(crate) const TICK_Y_OFFSET: f32 = 26.0;
pub(crate) const VALUE_WIDTH: f32 = 30.0;
pub(crate) const SLIDER_VALUE_GAP: f32 = 8.0;
pub(crate) const SLIDER_TRAILING_GAP: f32 = 4.0;
pub(crate) const SLIDER_STEP: f32 = 5.0;
pub(crate) const SLIDER_TICKS: [i32; 5] = [0, 25, 50, 75, 100];

const SCROLLBAR_WIDTH: f32 = 4.0;
const SCROLLBAR_HIT_WIDTH: f32 = 10.0;
const SCROLLBAR_RIGHT_INSET: f32 = 3.0;
const SCROLLBAR_MIN_THUMB: f32 = 28.0;
const POPUP_MARGIN: i32 = 12;

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct RectF {
    pub(crate) left: f32,
    pub(crate) top: f32,
    pub(crate) right: f32,
    pub(crate) bottom: f32,
}

impl RectF {
    pub(crate) const fn from_xywh(x: f32, y: f32, width: f32, height: f32) -> Self {
        Self {
            left: x,
            top: y,
            right: x + width,
            bottom: y + height,
        }
    }

    pub(crate) fn width(self) -> f32 {
        (self.right - self.left).max(0.0)
    }

    pub(crate) fn height(self) -> f32 {
        (self.bottom - self.top).max(0.0)
    }

    pub(crate) fn contains(self, x: f32, y: f32) -> bool {
        x >= self.left && x < self.right && y >= self.top && y < self.bottom
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum FooterButton {
    Sync,
    Theme,
    Refresh,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum HitTarget {
    Slider(usize),
    Button(FooterButton),
    Scrollbar,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum FocusTarget {
    Slider(usize),
    Button(FooterButton),
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct RowLayout {
    pub(crate) row_rect: RectF,
    pub(crate) title_rect: RectF,
    pub(crate) slider_hit_rect: RectF,
    pub(crate) track_left: f32,
    pub(crate) track_right: f32,
    pub(crate) track_center_y: f32,
    pub(crate) tick_top: f32,
    pub(crate) value_rect: RectF,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct ScrollbarLayout {
    pub(crate) track_rect: RectF,
    pub(crate) hit_rect: RectF,
    pub(crate) thumb_rect: RectF,
    pub(crate) max_scroll: f32,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct PopupLayout {
    pub(crate) width: f32,
    pub(crate) height: f32,
    pub(crate) body_viewport: RectF,
    pub(crate) divider_rect: RectF,
    pub(crate) status_rect: RectF,
    pub(crate) sync_button: RectF,
    pub(crate) theme_button: RectF,
    pub(crate) refresh_button: RectF,
    pub(crate) content_height: f32,
    pub(crate) max_scroll: f32,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct PopupPlacement {
    pub(crate) x: i32,
    pub(crate) y: i32,
    pub(crate) width: i32,
    pub(crate) height: i32,
    pub(crate) logical_height: f32,
}

impl PopupLayout {
    pub(crate) fn compute(logical_height: f32, monitor_count: usize) -> Self {
        let height = logical_height.max(MIN_WINDOW_HEIGHT);
        let body_height = (height - CHROME_HEIGHT).max(0.0);
        let body_viewport =
            RectF::from_xywh(CONTENT_PADDING, BODY_PADDING, CONTENT_WIDTH, body_height);
        let divider_y = body_height + BODY_PADDING * 2.0;
        let divider_rect = RectF::from_xywh(0.0, divider_y, WINDOW_WIDTH, DIVIDER_HEIGHT);

        let footer_top = divider_y + DIVIDER_HEIGHT;
        let buttons_y = footer_top + BODY_PADDING;
        let refresh_x = WINDOW_WIDTH - CONTENT_PADDING - BUTTON_SIZE;
        let theme_x = refresh_x - BUTTON_SPACING - BUTTON_SIZE;
        let sync_x = theme_x - BUTTON_SPACING - BUTTON_SIZE;

        let refresh_button = RectF::from_xywh(refresh_x, buttons_y, BUTTON_SIZE, BUTTON_SIZE);
        let theme_button = RectF::from_xywh(theme_x, buttons_y, BUTTON_SIZE, BUTTON_SIZE);
        let sync_button = RectF::from_xywh(sync_x, buttons_y, BUTTON_SIZE, BUTTON_SIZE);
        let status_width = (sync_x - BUTTON_SPACING - CONTENT_PADDING).max(0.0);
        let status_rect = RectF::from_xywh(CONTENT_PADDING, buttons_y, status_width, BUTTON_SIZE);

        let content_height = monitor_list_content_height(monitor_count);
        let max_scroll = (content_height - body_height).max(0.0);

        Self {
            width: WINDOW_WIDTH,
            height,
            body_viewport,
            divider_rect,
            status_rect,
            sync_button,
            theme_button,
            refresh_button,
            content_height,
            max_scroll,
        }
    }

    pub(crate) fn button_rect(&self, button: FooterButton) -> RectF {
        match button {
            FooterButton::Sync => self.sync_button,
            FooterButton::Theme => self.theme_button,
            FooterButton::Refresh => self.refresh_button,
        }
    }

    pub(crate) fn row_layout(&self, index: usize, scroll_offset: f32) -> RowLayout {
        let row_y = self.body_viewport.top
            + index as f32 * (MONITOR_ROW_HEIGHT + MONITOR_ROW_SPACING)
            - scroll_offset;
        let row_rect = RectF::from_xywh(
            self.body_viewport.left,
            row_y,
            self.body_viewport.width(),
            MONITOR_ROW_HEIGHT,
        );
        let title_rect = RectF::from_xywh(
            row_rect.left + TRACK_INSET,
            row_y,
            (row_rect.width() - TRACK_INSET * 2.0).max(0.0),
            HEADER_HEIGHT,
        );

        let slider_top = row_y + HEADER_HEIGHT + SLIDER_ROW_GAP;
        let slider_width = (row_rect.width()
            - SLIDER_VALUE_GAP
            - VALUE_WIDTH
            - SLIDER_VALUE_GAP
            - SLIDER_TRAILING_GAP)
            .max(THUMB_SIZE + 1.0);
        let slider_hit_rect =
            RectF::from_xywh(row_rect.left, slider_top, slider_width, SLIDER_TOTAL_HEIGHT);
        let track_left = slider_hit_rect.left + THUMB_SIZE * 0.5;
        let track_right = (slider_hit_rect.right - THUMB_SIZE * 0.5).max(track_left + 1.0);
        let track_center_y = slider_top + SLIDER_HEIGHT * 0.5;
        let tick_top = slider_top + TICK_Y_OFFSET;

        let value_rect = RectF::from_xywh(
            slider_hit_rect.right + SLIDER_VALUE_GAP,
            slider_top,
            VALUE_WIDTH,
            SLIDER_HEIGHT,
        );

        RowLayout {
            row_rect,
            title_rect,
            slider_hit_rect,
            track_left,
            track_right,
            track_center_y,
            tick_top,
            value_rect,
        }
    }

    pub(crate) fn scrollbar(&self, scroll_offset: f32) -> Option<ScrollbarLayout> {
        if self.max_scroll <= 0.5 || self.content_height <= 0.0 {
            return None;
        }
        let track_height = self.body_viewport.height();
        if track_height <= 0.0 {
            return None;
        }
        let thumb_height = (track_height * (track_height / self.content_height))
            .clamp(SCROLLBAR_MIN_THUMB.min(track_height), track_height);
        let progress = (scroll_offset / self.max_scroll).clamp(0.0, 1.0);
        let thumb_top = self.body_viewport.top + progress * (track_height - thumb_height);
        let track_left = self.width - SCROLLBAR_RIGHT_INSET - SCROLLBAR_WIDTH;
        let track_rect = RectF::from_xywh(
            track_left,
            self.body_viewport.top,
            SCROLLBAR_WIDTH,
            track_height,
        );
        let hit_rect = RectF::from_xywh(
            self.width - SCROLLBAR_HIT_WIDTH,
            self.body_viewport.top,
            SCROLLBAR_HIT_WIDTH,
            track_height,
        );
        let thumb_rect = RectF::from_xywh(track_left, thumb_top, SCROLLBAR_WIDTH, thumb_height);

        Some(ScrollbarLayout {
            track_rect,
            hit_rect,
            thumb_rect,
            max_scroll: self.max_scroll,
        })
    }

    pub(crate) fn hit_test(
        &self,
        x: f32,
        y: f32,
        monitor_count: usize,
        refreshing: bool,
        scroll_offset: f32,
    ) -> Option<HitTarget> {
        for button in [
            FooterButton::Sync,
            FooterButton::Theme,
            FooterButton::Refresh,
        ] {
            if self.button_rect(button).contains(x, y) {
                return Some(HitTarget::Button(button));
            }
        }

        if refreshing {
            return None;
        }

        if let Some(scrollbar) = self.scrollbar(scroll_offset)
            && scrollbar.hit_rect.contains(x, y)
        {
            return Some(HitTarget::Scrollbar);
        }

        if !self.body_viewport.contains(x, y) {
            return None;
        }

        for index in 0..monitor_count {
            let row = self.row_layout(index, scroll_offset);
            if row.row_rect.bottom < self.body_viewport.top {
                continue;
            }
            if row.row_rect.top > self.body_viewport.bottom {
                break;
            }
            if row.slider_hit_rect.contains(x, y) {
                return Some(HitTarget::Slider(index));
            }
        }

        None
    }
}

pub(crate) fn monitor_list_content_height(monitor_count: usize) -> f32 {
    if monitor_count == 0 {
        0.0
    } else {
        let count = monitor_count as f32;
        count * MONITOR_ROW_HEIGHT + (count - 1.0) * MONITOR_ROW_SPACING
    }
}

pub(crate) fn popup_height_for_monitor_count(monitor_count: usize) -> f32 {
    let body_height = if monitor_count == 0 {
        EMPTY_BODY_HEIGHT
    } else {
        monitor_list_content_height(monitor_count)
    };
    (CHROME_HEIGHT + body_height).clamp(MIN_WINDOW_HEIGHT, MAX_WINDOW_HEIGHT)
}

pub(crate) fn clamped_popup_height_for_work_area(
    popup_height: f32,
    work_area: Option<WorkArea>,
) -> f32 {
    let Some(area) = work_area else {
        return popup_height;
    };

    let scale_factor = area.scale_factor.max(1.0);
    let available_height =
        ((area.bottom - area.top - POPUP_MARGIN * 2) as f32 / scale_factor).max(MIN_WINDOW_HEIGHT);
    popup_height.min(available_height)
}

pub(crate) fn popup_placement(
    monitor_count: usize,
    work_area: Option<WorkArea>,
    fallback_scale: f32,
) -> PopupPlacement {
    let logical_height = clamped_popup_height_for_work_area(
        popup_height_for_monitor_count(monitor_count),
        work_area,
    );
    let scale_factor = work_area
        .map(|area| area.scale_factor)
        .unwrap_or(fallback_scale)
        .max(1.0);
    let width = (WINDOW_WIDTH * scale_factor).ceil().max(1.0) as i32;
    let height = (logical_height * scale_factor).ceil().max(1.0) as i32;

    let (x, y) = if let Some(area) = work_area {
        let target_x = area.right - width - POPUP_MARGIN;
        let target_y = area.bottom - height - POPUP_MARGIN;
        (
            clamp_to_work_area(target_x, area.left, area.right, width),
            clamp_to_work_area(target_y, area.top, area.bottom, height),
        )
    } else {
        (POPUP_MARGIN, POPUP_MARGIN)
    };

    PopupPlacement {
        x,
        y,
        width,
        height,
        logical_height,
    }
}

pub(crate) fn slider_x_for_value(value: i32, track_left: f32, track_right: f32) -> f32 {
    let clamped = value.clamp(0, 100) as f32 / 100.0;
    track_left + (track_right - track_left).max(0.0) * clamped
}

pub(crate) fn tick_x_for_value(value: i32, track_left: f32, track_right: f32) -> f32 {
    slider_x_for_value(value, track_left, track_right) - TICK_WIDTH * 0.5
}

pub(crate) fn slider_value_from_x(mouse_x: f32, track_left: f32, track_right: f32) -> i32 {
    let range = track_right - track_left;
    if range <= 0.0 {
        return 0;
    }
    let ratio = (mouse_x - track_left) / range;
    let snapped = ((ratio * 100.0 / SLIDER_STEP).round() * SLIDER_STEP).clamp(0.0, 100.0);
    snapped as i32
}

pub(crate) fn scroll_offset_for_thumb_top(thumb_top: f32, scrollbar: ScrollbarLayout) -> f32 {
    let travel = scrollbar.track_rect.height() - scrollbar.thumb_rect.height();
    if travel <= 0.0 {
        return 0.0;
    }
    let progress = ((thumb_top - scrollbar.track_rect.top) / travel).clamp(0.0, 1.0);
    progress * scrollbar.max_scroll
}

pub(crate) fn scroll_offset_to_reveal_row(
    row_index: usize,
    current_scroll: f32,
    body_height: f32,
    max_scroll: f32,
) -> f32 {
    let row_top = row_index as f32 * (MONITOR_ROW_HEIGHT + MONITOR_ROW_SPACING);
    let row_bottom = row_top + MONITOR_ROW_HEIGHT;
    let next = if row_top < current_scroll {
        row_top
    } else if row_bottom > current_scroll + body_height {
        row_bottom - body_height
    } else {
        current_scroll
    };
    next.clamp(0.0, max_scroll)
}

pub(crate) fn clamp_to_work_area(value: i32, start: i32, end: i32, size: i32) -> i32 {
    let min = start + POPUP_MARGIN;
    let max = end - size - POPUP_MARGIN;

    if max < min {
        min
    } else {
        value.clamp(min, max)
    }
}

pub(crate) fn point_is_inside_rect(
    x: i32,
    y: i32,
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
) -> bool {
    x >= left && x < right && y >= top && y < bottom
}

#[cfg(test)]
mod tests {
    use super::{
        FooterButton, HitTarget, PopupLayout, clamp_to_work_area, popup_height_for_monitor_count,
        popup_placement, scroll_offset_to_reveal_row, slider_value_from_x, slider_x_for_value,
    };
    use crate::windows_integration::WorkArea;

    #[test]
    fn popup_height_tracks_monitor_rows_and_clamps_to_limits() {
        assert_eq!(popup_height_for_monitor_count(0), 179.0);
        assert_eq!(popup_height_for_monitor_count(1), 148.0);
        assert_eq!(popup_height_for_monitor_count(2), 227.0);
        assert_eq!(popup_height_for_monitor_count(6), 555.0);
        assert_eq!(popup_height_for_monitor_count(7), 560.0);
    }

    #[test]
    fn popup_position_stays_inside_the_work_area_margin() {
        assert_eq!(clamp_to_work_area(900, 0, 1000, 100), 888);
        assert_eq!(clamp_to_work_area(-50, 0, 1000, 100), 12);
        assert_eq!(clamp_to_work_area(400, 0, 1000, 100), 400);
    }

    #[test]
    fn popup_placement_anchors_to_bottom_right_scaled_for_dpi() {
        let area = WorkArea {
            left: 0,
            top: 0,
            right: 2560,
            bottom: 1392,
            scale_factor: 1.5,
        };
        let placement = popup_placement(2, Some(area), 1.0);
        assert_eq!(placement.logical_height, 227.0);
        assert_eq!(placement.width, 522);
        assert_eq!(placement.height, 341);
        assert_eq!(placement.x, 2560 - 522 - 12);
        assert_eq!(placement.y, 1392 - 341 - 12);
    }

    #[test]
    fn slider_mapping_snaps_to_five_percent_steps_and_clamps() {
        assert_eq!(slider_value_from_x(0.0, 24.0, 274.0), 0);
        assert_eq!(slider_value_from_x(24.0, 24.0, 274.0), 0);
        assert_eq!(slider_value_from_x(149.0, 24.0, 274.0), 50);
        assert_eq!(slider_value_from_x(154.0, 24.0, 274.0), 50);
        assert_eq!(slider_value_from_x(156.0, 24.0, 274.0), 55);
        assert_eq!(slider_value_from_x(300.0, 24.0, 274.0), 100);
        assert_eq!(slider_x_for_value(50, 24.0, 274.0), 149.0);
    }

    #[test]
    fn hit_testing_identifies_sliders_buttons_and_scrollbar() {
        let layout = PopupLayout::compute(popup_height_for_monitor_count(8), 8);
        assert!(layout.max_scroll > 0.0);

        let first_row = layout.row_layout(0, 0.0);
        assert_eq!(
            layout.hit_test(
                first_row.track_left + 10.0,
                first_row.track_center_y,
                8,
                false,
                0.0
            ),
            Some(HitTarget::Slider(0))
        );
        assert_eq!(
            layout.hit_test(
                first_row.track_left + 10.0,
                first_row.track_center_y,
                8,
                true,
                0.0
            ),
            None
        );

        assert_eq!(
            layout.hit_test(
                layout.sync_button.left + 4.0,
                layout.sync_button.top + 4.0,
                8,
                false,
                0.0
            ),
            Some(HitTarget::Button(FooterButton::Sync))
        );
        assert_eq!(
            layout.hit_test(
                layout.theme_button.left + 4.0,
                layout.theme_button.top + 4.0,
                8,
                false,
                0.0
            ),
            Some(HitTarget::Button(FooterButton::Theme))
        );
        assert_eq!(
            layout.hit_test(
                layout.refresh_button.left + 4.0,
                layout.refresh_button.top + 4.0,
                8,
                false,
                0.0
            ),
            Some(HitTarget::Button(FooterButton::Refresh))
        );

        let scrollbar = layout.scrollbar(0.0).expect("scrollbar should exist");
        assert_eq!(
            layout.hit_test(
                scrollbar.track_rect.left + 1.0,
                scrollbar.thumb_rect.top + 4.0,
                8,
                false,
                0.0
            ),
            Some(HitTarget::Scrollbar)
        );
    }

    #[test]
    fn revealing_an_offscreen_row_scrolls_just_enough() {
        let layout = PopupLayout::compute(popup_height_for_monitor_count(8), 8);
        let scrolled =
            scroll_offset_to_reveal_row(7, 0.0, layout.body_viewport.height(), layout.max_scroll);
        assert_eq!(scrolled, layout.max_scroll);

        let scrolled_back = scroll_offset_to_reveal_row(
            0,
            scrolled,
            layout.body_viewport.height(),
            layout.max_scroll,
        );
        assert_eq!(scrolled_back, 0.0);
    }
}
