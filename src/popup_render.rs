//! Pure Win32 GDI renderer for the brightness popup.
//!
//! Renders antialiased Fluent shapes with an analytical SDF rasterizer into a
//! 32-bit top-down DIB section and draws crisp ClearType text with GDI
//! `DrawTextW`, then blits in one `BitBlt`. Because it never touches Direct2D,
//! Direct3D, or DXGI, no GPU driver heaps are loaded into the process, and
//! dropping the renderer when the popup closes returns all pixel memory
//! immediately to the OS.

use std::mem;
use std::ptr;
use std::sync::OnceLock;

use windows_sys::Win32::Foundation::{LPARAM, RECT};
use windows_sys::Win32::Graphics::Gdi::{
    BI_RGB, BITMAPINFO, BITMAPINFOHEADER, BitBlt, CLEARTYPE_QUALITY, CLIP_DEFAULT_PRECIS,
    CreateCompatibleDC, CreateDIBSection, CreateFontW, DEFAULT_CHARSET, DEFAULT_PITCH,
    DIB_RGB_COLORS, DT_CALCRECT, DT_CENTER, DT_END_ELLIPSIS, DT_LEFT, DT_NOPREFIX, DT_RIGHT,
    DT_SINGLELINE, DT_VCENTER, DT_WORDBREAK, DeleteDC, DeleteObject, DrawTextW,
    EnumFontFamiliesExW, FF_DONTCARE, FW_NORMAL, GdiFlush, HBITMAP, HDC, HFONT, HGDIOBJ,
    IntersectClipRect, LOGFONTW, OUT_DEFAULT_PRECIS, RestoreDC, SRCCOPY, SaveDC, SelectObject,
    SetBkMode, SetTextColor, TEXTMETRICW, TRANSPARENT,
};

use crate::monitor_state::MonitorEntry;
use crate::popup_layout::{
    FocusTarget, FooterButton, HitTarget, PopupLayout, RectF, SLIDER_TICKS, THUMB_SIZE,
    TICK_HEIGHT, TICK_WIDTH, slider_x_for_value, tick_x_for_value,
};
use crate::windows_integration::wide_null;

const BUTTON_RADIUS: f32 = 4.0;
const TRACK_HEIGHT: f32 = 4.0;
const TRACK_RADIUS: f32 = TRACK_HEIGHT * 0.5;
const THUMB_OUTER_RADIUS: f32 = THUMB_SIZE * 0.5;
const THUMB_INNER_RADIUS_DEFAULT: f32 = 5.0;
const THUMB_INNER_RADIUS_HOVER: f32 = 6.0;
const THUMB_INNER_RADIUS_PRESSED: f32 = 4.2;

pub(crate) struct PopupRenderState<'a> {
    pub(crate) monitors: &'a [MonitorEntry],
    pub(crate) dark_mode: bool,
    pub(crate) accent_rgb: [u8; 3],
    pub(crate) sync_all: bool,
    pub(crate) refreshing: bool,
    pub(crate) theme_changing: bool,
    pub(crate) status_message: &'a str,
    pub(crate) scroll_offset: f32,
    pub(crate) hovered: Option<HitTarget>,
    pub(crate) pressed: Option<HitTarget>,
    pub(crate) focused: Option<FocusTarget>,
    pub(crate) has_dwm_rounding: bool,
}

pub(crate) struct PopupRenderer {
    surface: Option<DibSurface>,
    fonts: Option<FontSet>,
}

impl PopupRenderer {
    pub(crate) fn new() -> Self {
        Self {
            surface: None,
            fonts: None,
        }
    }

    pub(crate) fn resize(&mut self, width: u32, height: u32) {
        if let Some(surface) = self.surface.as_ref()
            && (surface.width != width.max(1) || surface.height != height.max(1))
        {
            self.surface = None;
        }
    }

    pub(crate) fn paint(
        &mut self,
        target_hdc: HDC,
        pixel_width: u32,
        pixel_height: u32,
        dpi: f32,
        layout: &PopupLayout,
        state: &PopupRenderState<'_>,
    ) {
        let width = pixel_width.max(1);
        let height = pixel_height.max(1);
        let scale = (dpi / 96.0).max(1.0);
        let dpi_key = dpi.round().max(96.0) as u32;

        if self
            .surface
            .as_ref()
            .is_none_or(|surface| surface.width != width || surface.height != height)
        {
            self.surface = DibSurface::new(width, height);
        }
        let Some(surface) = self.surface.as_mut() else {
            return;
        };

        if self.fonts.as_ref().is_none_or(|fonts| fonts.dpi != dpi_key) {
            self.fonts = Some(FontSet::new(dpi_key, resolve_icon_font_family(surface.dc)));
        }
        let Some(fonts) = self.fonts.as_ref() else {
            return;
        };

        let palette = Palette::for_theme(state.dark_mode, state.accent_rgb);
        let buttons = footer_buttons(layout, state);

        // Flush any prior GDI commands before writing directly to the DIB bits.
        unsafe {
            GdiFlush();
        }

        // Pass 1: all antialiased shapes in physical pixels.
        {
            let mut canvas = Canvas::new(surface.pixels_mut(), width as usize, height as usize);
            canvas.clear(palette.window_bg);
            draw_body_shapes(&mut canvas, layout, state, &palette, scale);
            draw_divider_shape(&mut canvas, layout, &palette, scale);
            draw_footer_shapes(&mut canvas, &buttons, state, &palette, scale);
            draw_window_border(&mut canvas, layout, state, &palette, scale);
        }

        // Pass 2: native ClearType text via GDI directly onto the DIB's DC.
        unsafe {
            SetBkMode(surface.dc, TRANSPARENT as i32);
        }
        draw_body_text(surface.dc, fonts, layout, state, &palette, scale);
        draw_footer_text(surface.dc, fonts, layout, &buttons, state, &palette, scale);

        // Blit the finished frame to the window DC in one flicker-free step.
        unsafe {
            BitBlt(
                target_hdc,
                0,
                0,
                width as i32,
                height as i32,
                surface.dc,
                0,
                0,
                SRCCOPY,
            );
        }
    }
}

struct DibSurface {
    dc: HDC,
    bitmap: HBITMAP,
    old_bitmap: HGDIOBJ,
    bits: *mut u32,
    width: u32,
    height: u32,
}

impl DibSurface {
    fn new(width: u32, height: u32) -> Option<Self> {
        let dc = unsafe { CreateCompatibleDC(ptr::null_mut()) };
        if dc.is_null() {
            return None;
        }

        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: width as i32,
                // Negative height requests a top-down DIB.
                biHeight: -(height as i32),
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB,
                ..Default::default()
            },
            ..Default::default()
        };

        let mut raw_bits = ptr::null_mut();
        let bitmap = unsafe {
            CreateDIBSection(dc, &info, DIB_RGB_COLORS, &mut raw_bits, ptr::null_mut(), 0)
        };
        if bitmap.is_null() || raw_bits.is_null() {
            if !bitmap.is_null() {
                unsafe {
                    DeleteObject(bitmap);
                }
            }
            unsafe {
                DeleteDC(dc);
            }
            return None;
        }

        let old_bitmap = unsafe { SelectObject(dc, bitmap) };
        Some(Self {
            dc,
            bitmap,
            old_bitmap,
            bits: raw_bits.cast(),
            width,
            height,
        })
    }

    fn pixels_mut(&mut self) -> &mut [u32] {
        let len = self.width as usize * self.height as usize;
        unsafe { std::slice::from_raw_parts_mut(self.bits, len) }
    }
}

impl Drop for DibSurface {
    fn drop(&mut self) {
        unsafe {
            if !self.old_bitmap.is_null() {
                SelectObject(self.dc, self.old_bitmap);
            }
            if !self.bitmap.is_null() {
                DeleteObject(self.bitmap);
            }
            if !self.dc.is_null() {
                DeleteDC(self.dc);
            }
        }
    }
}

struct FontHandle(HFONT);

impl FontHandle {
    fn new(family: &str, dip_size: f32, dpi: u32) -> Self {
        let height = -((dip_size * dpi as f32 / 96.0).round() as i32).max(1);
        let wide_family = wide_null(family);
        let handle = unsafe {
            CreateFontW(
                height,
                0,
                0,
                0,
                FW_NORMAL as i32,
                0,
                0,
                0,
                u32::from(DEFAULT_CHARSET),
                u32::from(OUT_DEFAULT_PRECIS),
                u32::from(CLIP_DEFAULT_PRECIS),
                u32::from(CLEARTYPE_QUALITY),
                u32::from(DEFAULT_PITCH | FF_DONTCARE),
                wide_family.as_ptr(),
            )
        };
        Self(handle)
    }
}

impl Drop for FontHandle {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                DeleteObject(self.0);
            }
        }
    }
}

struct FontSet {
    dpi: u32,
    body: FontHandle,
    status: FontHandle,
    icon: FontHandle,
}

impl FontSet {
    fn new(dpi: u32, icon_family: &str) -> Self {
        Self {
            dpi,
            body: FontHandle::new("Segoe UI", 14.0, dpi),
            status: FontHandle::new("Segoe UI", 12.0, dpi),
            icon: FontHandle::new(icon_family, 20.0, dpi),
        }
    }
}

fn resolve_icon_font_family(dc: HDC) -> &'static str {
    static FAMILY: OnceLock<&'static str> = OnceLock::new();
    FAMILY.get_or_init(|| {
        if font_family_exists(dc, "Segoe Fluent Icons") {
            "Segoe Fluent Icons"
        } else {
            "Segoe MDL2 Assets"
        }
    })
}

fn font_family_exists(dc: HDC, family: &str) -> bool {
    let mut lf = LOGFONTW {
        lfCharSet: DEFAULT_CHARSET,
        ..Default::default()
    };
    for (dst, ch) in lf.lfFaceName.iter_mut().zip(family.encode_utf16()) {
        *dst = ch;
    }
    let mut found = false;
    unsafe extern "system" fn enum_proc(
        _: *const LOGFONTW,
        _: *const TEXTMETRICW,
        _: u32,
        lparam: LPARAM,
    ) -> i32 {
        unsafe {
            *(lparam as *mut bool) = true;
        }
        0
    }
    unsafe {
        EnumFontFamiliesExW(dc, &lf, Some(enum_proc), (&raw mut found) as LPARAM, 0);
    }
    found
}

#[derive(Clone, Copy)]
struct ButtonSpec {
    kind: FooterButton,
    rect: RectF,
    glyph: &'static str,
    offset_x: f32,
    offset_y: f32,
    enabled: bool,
    checked: bool,
}

fn footer_buttons(layout: &PopupLayout, state: &PopupRenderState<'_>) -> [ButtonSpec; 3] {
    [
        ButtonSpec {
            kind: FooterButton::Sync,
            rect: layout.sync_button,
            glyph: "\u{e71b}",
            offset_x: 1.0,
            offset_y: 1.0,
            enabled: true,
            checked: state.sync_all,
        },
        ButtonSpec {
            kind: FooterButton::Theme,
            rect: layout.theme_button,
            glyph: if state.dark_mode {
                "\u{e706}"
            } else {
                "\u{e708}"
            },
            offset_x: 1.0,
            offset_y: 0.0,
            enabled: !state.theme_changing,
            checked: false,
        },
        ButtonSpec {
            kind: FooterButton::Refresh,
            rect: layout.refresh_button,
            glyph: "\u{e72c}",
            offset_x: 1.0,
            offset_y: 1.0,
            enabled: !state.refreshing,
            checked: false,
        },
    ]
}

#[derive(Clone, Copy, Debug)]
struct Color {
    r: u8,
    g: u8,
    b: u8,
    a: f32,
}

impl Color {
    const fn rgb(r: u8, g: u8, b: u8) -> Self {
        Self { r, g, b, a: 1.0 }
    }

    const fn rgba(r: u8, g: u8, b: u8, a: f32) -> Self {
        Self { r, g, b, a }
    }

    fn packed_opaque(self) -> u32 {
        0xFF00_0000 | (u32::from(self.r) << 16) | (u32::from(self.g) << 8) | u32::from(self.b)
    }

    fn scaled(self, factor: f32) -> Self {
        let scale = |channel: u8| (f32::from(channel) * factor).round().clamp(0.0, 255.0) as u8;
        Self {
            r: scale(self.r),
            g: scale(self.g),
            b: scale(self.b),
            a: self.a,
        }
    }

    /// Blends `self` over an opaque background color so GDI `SetTextColor`
    /// (which requires an opaque `COLORREF`) reproduces translucent text hues.
    fn over_opaque(self, bg: Self) -> Self {
        let alpha = self.a.clamp(0.0, 1.0);
        let inv = 1.0 - alpha;
        let mix = |fg: u8, bg: u8| {
            (f32::from(fg) * alpha + f32::from(bg) * inv + 0.5).clamp(0.0, 255.0) as u8
        };
        Self::rgb(mix(self.r, bg.r), mix(self.g, bg.g), mix(self.b, bg.b))
    }

    fn to_colorref(self) -> u32 {
        (u32::from(self.b) << 16) | (u32::from(self.g) << 8) | u32::from(self.r)
    }
}

#[derive(Clone, Copy)]
struct ClipRect {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
}

struct Canvas<'a> {
    pixels: &'a mut [u32],
    width: usize,
    height: usize,
    clip: ClipRect,
}

impl<'a> Canvas<'a> {
    fn new(pixels: &'a mut [u32], width: usize, height: usize) -> Self {
        Self {
            pixels,
            width,
            height,
            clip: ClipRect {
                left: 0,
                top: 0,
                right: width as i32,
                bottom: height as i32,
            },
        }
    }

    fn clear(&mut self, color: Color) {
        self.pixels.fill(color.packed_opaque());
    }

    fn set_clip(&mut self, left: i32, top: i32, right: i32, bottom: i32) {
        self.clip = ClipRect {
            left: left.clamp(0, self.width as i32),
            top: top.clamp(0, self.height as i32),
            right: right.clamp(0, self.width as i32),
            bottom: bottom.clamp(0, self.height as i32),
        };
    }

    fn reset_clip(&mut self) {
        self.clip = ClipRect {
            left: 0,
            top: 0,
            right: self.width as i32,
            bottom: self.height as i32,
        };
    }

    fn fill_rect(&mut self, rect: RectF, color: Color) {
        if rect.width() <= 0.0 || rect.height() <= 0.0 || color.a <= 0.0 {
            return;
        }
        let x0 = (rect.left.floor() as i32).max(self.clip.left);
        let y0 = (rect.top.floor() as i32).max(self.clip.top);
        let x1 = (rect.right.ceil() as i32).min(self.clip.right);
        let y1 = (rect.bottom.ceil() as i32).min(self.clip.bottom);
        if x0 >= x1 || y0 >= y1 {
            return;
        }

        for y in y0..y1 {
            let cy = ((y as f32 + 1.0).min(rect.bottom) - (y as f32).max(rect.top)).clamp(0.0, 1.0);
            let row_offset = y as usize * self.width;
            for x in x0..x1 {
                let cx =
                    ((x as f32 + 1.0).min(rect.right) - (x as f32).max(rect.left)).clamp(0.0, 1.0);
                let idx = row_offset + x as usize;
                self.pixels[idx] = blend_pixel(self.pixels[idx], color, cx * cy);
            }
        }
    }

    fn fill_rounded_rect(&mut self, rect: RectF, radius: f32, color: Color) {
        if rect.width() <= 0.0 || rect.height() <= 0.0 || color.a <= 0.0 {
            return;
        }
        let hx = rect.width() * 0.5;
        let hy = rect.height() * 0.5;
        let cx = rect.left + hx;
        let cy = rect.top + hy;
        let r = radius.clamp(0.0, hx.min(hy));

        let x0 = ((rect.left - 1.0).floor() as i32).max(self.clip.left);
        let y0 = ((rect.top - 1.0).floor() as i32).max(self.clip.top);
        let x1 = ((rect.right + 1.0).ceil() as i32).min(self.clip.right);
        let y1 = ((rect.bottom + 1.0).ceil() as i32).min(self.clip.bottom);
        if x0 >= x1 || y0 >= y1 {
            return;
        }

        for y in y0..y1 {
            let py = y as f32 + 0.5;
            let dy = (py - cy).abs() - (hy - r);
            let row_offset = y as usize * self.width;
            for x in x0..x1 {
                let px = x as f32 + 0.5;
                let dx = (px - cx).abs() - (hx - r);
                let sd = rounded_box_sdf(dx, dy, r);
                let coverage = (0.5 - sd).clamp(0.0, 1.0);
                if coverage > 0.0 {
                    let idx = row_offset + x as usize;
                    self.pixels[idx] = blend_pixel(self.pixels[idx], color, coverage);
                }
            }
        }
    }

    fn stroke_rounded_rect(&mut self, rect: RectF, radius: f32, stroke_width: f32, color: Color) {
        if rect.width() <= 0.0 || rect.height() <= 0.0 || stroke_width <= 0.0 || color.a <= 0.0 {
            return;
        }
        let hx = rect.width() * 0.5;
        let hy = rect.height() * 0.5;
        let cx = rect.left + hx;
        let cy = rect.top + hy;
        let r = radius.clamp(0.0, hx.min(hy));
        let half_stroke = stroke_width * 0.5;
        let margin = half_stroke + 1.0;

        let x0 = ((rect.left - margin).floor() as i32).max(self.clip.left);
        let y0 = ((rect.top - margin).floor() as i32).max(self.clip.top);
        let x1 = ((rect.right + margin).ceil() as i32).min(self.clip.right);
        let y1 = ((rect.bottom + margin).ceil() as i32).min(self.clip.bottom);
        if x0 >= x1 || y0 >= y1 {
            return;
        }

        // Skip the hollow interior where SDF distance is guaranteed to be
        // strictly more negative than `-margin` (zero coverage).
        let straight_skip_x0 = (rect.left + margin).ceil() as i32;
        let straight_skip_x1 = (rect.right - margin).floor() as i32;
        let corner_skip_x0 = (rect.left + r).ceil() as i32;
        let corner_skip_x1 = (rect.right - r).floor() as i32;

        for y in y0..y1 {
            let py = y as f32 + 0.5;
            let dy = (py - cy).abs() - (hy - r);
            let row_offset = y as usize * self.width;

            let (skip_x0, skip_x1) = if py >= rect.top + r && py <= rect.bottom - r {
                (straight_skip_x0, straight_skip_x1)
            } else if py >= rect.top + margin && py <= rect.bottom - margin {
                (corner_skip_x0, corner_skip_x1)
            } else {
                (x1, x1)
            };

            let left_end = skip_x0.clamp(x0, x1);
            let right_start = skip_x1.clamp(left_end, x1);

            for x in x0..left_end {
                let px = x as f32 + 0.5;
                let dx = (px - cx).abs() - (hx - r);
                let dist = rounded_box_sdf(dx, dy, r).abs() - half_stroke;
                let coverage = (0.5 - dist).clamp(0.0, 1.0);
                if coverage > 0.0 {
                    let idx = row_offset + x as usize;
                    self.pixels[idx] = blend_pixel(self.pixels[idx], color, coverage);
                }
            }
            for x in right_start..x1 {
                let px = x as f32 + 0.5;
                let dx = (px - cx).abs() - (hx - r);
                let dist = rounded_box_sdf(dx, dy, r).abs() - half_stroke;
                let coverage = (0.5 - dist).clamp(0.0, 1.0);
                if coverage > 0.0 {
                    let idx = row_offset + x as usize;
                    self.pixels[idx] = blend_pixel(self.pixels[idx], color, coverage);
                }
            }
        }
    }

    fn fill_circle(&mut self, cx: f32, cy: f32, radius: f32, color: Color) {
        if radius <= 0.0 || color.a <= 0.0 {
            return;
        }
        let margin = radius + 1.0;
        let x0 = ((cx - margin).floor() as i32).max(self.clip.left);
        let y0 = ((cy - margin).floor() as i32).max(self.clip.top);
        let x1 = ((cx + margin).ceil() as i32).min(self.clip.right);
        let y1 = ((cy + margin).ceil() as i32).min(self.clip.bottom);
        if x0 >= x1 || y0 >= y1 {
            return;
        }

        for y in y0..y1 {
            let dy = y as f32 + 0.5 - cy;
            let dy2 = dy * dy;
            let row_offset = y as usize * self.width;
            for x in x0..x1 {
                let dx = x as f32 + 0.5 - cx;
                let sd = (dx * dx + dy2).sqrt() - radius;
                let coverage = (0.5 - sd).clamp(0.0, 1.0);
                if coverage > 0.0 {
                    let idx = row_offset + x as usize;
                    self.pixels[idx] = blend_pixel(self.pixels[idx], color, coverage);
                }
            }
        }
    }

    fn stroke_circle(&mut self, cx: f32, cy: f32, radius: f32, stroke_width: f32, color: Color) {
        if radius <= 0.0 || stroke_width <= 0.0 || color.a <= 0.0 {
            return;
        }
        let half_stroke = stroke_width * 0.5;
        let margin = radius + half_stroke + 1.0;
        let x0 = ((cx - margin).floor() as i32).max(self.clip.left);
        let y0 = ((cy - margin).floor() as i32).max(self.clip.top);
        let x1 = ((cx + margin).ceil() as i32).min(self.clip.right);
        let y1 = ((cy + margin).ceil() as i32).min(self.clip.bottom);
        if x0 >= x1 || y0 >= y1 {
            return;
        }

        for y in y0..y1 {
            let dy = y as f32 + 0.5 - cy;
            let dy2 = dy * dy;
            let row_offset = y as usize * self.width;
            for x in x0..x1 {
                let dx = x as f32 + 0.5 - cx;
                let dist = ((dx * dx + dy2).sqrt() - radius).abs() - half_stroke;
                let coverage = (0.5 - dist).clamp(0.0, 1.0);
                if coverage > 0.0 {
                    let idx = row_offset + x as usize;
                    self.pixels[idx] = blend_pixel(self.pixels[idx], color, coverage);
                }
            }
        }
    }
}

fn rounded_box_sdf(dx: f32, dy: f32, radius: f32) -> f32 {
    if dx > 0.0 && dy > 0.0 {
        (dx * dx + dy * dy).sqrt() - radius
    } else {
        dx.max(dy) - radius
    }
}

fn blend_pixel(dst: u32, color: Color, coverage: f32) -> u32 {
    let alpha = (color.a * coverage).clamp(0.0, 1.0);
    if alpha <= 0.0 {
        return dst;
    }
    if alpha >= 0.999 {
        return color.packed_opaque();
    }
    let inv = 1.0 - alpha;
    let dr = ((dst >> 16) & 0xFF) as f32;
    let dg = ((dst >> 8) & 0xFF) as f32;
    let db = (dst & 0xFF) as f32;
    let r = (f32::from(color.r) * alpha + dr * inv + 0.5) as u32;
    let g = (f32::from(color.g) * alpha + dg * inv + 0.5) as u32;
    let b = (f32::from(color.b) * alpha + db * inv + 0.5) as u32;
    0xFF00_0000 | (r.min(255) << 16) | (g.min(255) << 8) | b.min(255)
}

fn scale_rect(rect: RectF, scale: f32) -> RectF {
    RectF {
        left: rect.left * scale,
        top: rect.top * scale,
        right: rect.right * scale,
        bottom: rect.bottom * scale,
    }
}

fn to_win32_rect(rect: RectF, scale: f32) -> RECT {
    RECT {
        left: (rect.left * scale).round() as i32,
        top: (rect.top * scale).round() as i32,
        right: (rect.right * scale).round() as i32,
        bottom: (rect.bottom * scale).round() as i32,
    }
}

fn draw_body_shapes(
    canvas: &mut Canvas<'_>,
    layout: &PopupLayout,
    state: &PopupRenderState<'_>,
    palette: &Palette,
    scale: f32,
) {
    if state.refreshing || state.monitors.is_empty() {
        return;
    }

    canvas.set_clip(
        0,
        (layout.body_viewport.top * scale).floor() as i32,
        (layout.width * scale).ceil() as i32,
        (layout.body_viewport.bottom * scale).ceil() as i32,
    );

    for (index, monitor) in state.monitors.iter().enumerate() {
        let row = layout.row_layout(index, state.scroll_offset);
        if row.row_rect.bottom < layout.body_viewport.top {
            continue;
        }
        if row.row_rect.top > layout.body_viewport.bottom {
            break;
        }

        // Tick marks at 0, 25, 50, 75, 100.
        for tick_value in SLIDER_TICKS {
            let tx = tick_x_for_value(tick_value, row.track_left, row.track_right);
            let tick_rect = RectF::from_xywh(tx, row.tick_top, TICK_WIDTH, TICK_HEIGHT);
            canvas.fill_rect(scale_rect(tick_rect, scale), palette.tick);
        }

        let thumb_x = slider_x_for_value(monitor.brightness, row.track_left, row.track_right);
        let track_top = row.track_center_y - TRACK_HEIGHT * 0.5;
        let is_pressed = state.pressed == Some(HitTarget::Slider(index));
        let is_hovered = state.hovered == Some(HitTarget::Slider(index));
        let accent = if is_pressed {
            palette.accent_pressed
        } else if is_hovered {
            palette.accent_hover
        } else {
            palette.accent
        };

        // Background track.
        let bg_track = RectF::from_xywh(
            row.track_left,
            track_top,
            row.track_right - row.track_left,
            TRACK_HEIGHT,
        );
        canvas.fill_rounded_rect(
            scale_rect(bg_track, scale),
            TRACK_RADIUS * scale,
            palette.slider_track,
        );

        // Active accent fill.
        if thumb_x > row.track_left {
            let active_track = RectF::from_xywh(
                row.track_left,
                track_top,
                thumb_x - row.track_left,
                TRACK_HEIGHT,
            );
            canvas.fill_rounded_rect(
                scale_rect(active_track, scale),
                TRACK_RADIUS * scale,
                accent,
            );
        }

        // Fluent double-circle slider thumb.
        let cx = thumb_x * scale;
        let cy = row.track_center_y * scale;
        canvas.fill_circle(cx, cy, THUMB_OUTER_RADIUS * scale, palette.thumb_outer);
        canvas.stroke_circle(
            cx,
            cy,
            THUMB_OUTER_RADIUS * scale,
            1.0 * scale,
            palette.thumb_border,
        );

        let inner_radius = if is_pressed {
            THUMB_INNER_RADIUS_PRESSED
        } else if is_hovered {
            THUMB_INNER_RADIUS_HOVER
        } else {
            THUMB_INNER_RADIUS_DEFAULT
        };
        canvas.fill_circle(cx, cy, inner_radius * scale, accent);

        if state.focused == Some(FocusTarget::Slider(index)) {
            let focus_rect = RectF {
                left: row.slider_hit_rect.left + 1.0,
                top: row.slider_hit_rect.top + 1.0,
                right: row.slider_hit_rect.right - 1.0,
                bottom: row.slider_hit_rect.top + 23.0,
            };
            canvas.stroke_rounded_rect(
                scale_rect(focus_rect, scale),
                4.0 * scale,
                1.5 * scale,
                palette.focus_ring,
            );
        }
    }

    if let Some(scrollbar) = layout.scrollbar(state.scroll_offset) {
        let color = if state.pressed == Some(HitTarget::Scrollbar)
            || state.hovered == Some(HitTarget::Scrollbar)
        {
            palette.scrollbar_hover
        } else {
            palette.scrollbar
        };
        canvas.fill_rounded_rect(
            scale_rect(scrollbar.thumb_rect, scale),
            scrollbar.thumb_rect.width() * 0.5 * scale,
            color,
        );
    }

    canvas.reset_clip();
}

fn draw_divider_shape(
    canvas: &mut Canvas<'_>,
    layout: &PopupLayout,
    palette: &Palette,
    scale: f32,
) {
    canvas.fill_rect(scale_rect(layout.divider_rect, scale), palette.divider);
}

fn draw_footer_shapes(
    canvas: &mut Canvas<'_>,
    buttons: &[ButtonSpec; 3],
    state: &PopupRenderState<'_>,
    palette: &Palette,
    scale: f32,
) {
    for button in buttons {
        let (fill, border, _) = button_colors(button, state, palette);
        let inset = RectF {
            left: button.rect.left + 0.5,
            top: button.rect.top + 0.5,
            right: button.rect.right - 0.5,
            bottom: button.rect.bottom - 0.5,
        };
        canvas.fill_rounded_rect(scale_rect(inset, scale), BUTTON_RADIUS * scale, fill);
        canvas.stroke_rounded_rect(
            scale_rect(inset, scale),
            BUTTON_RADIUS * scale,
            1.0 * scale,
            border,
        );

        if state.focused == Some(FocusTarget::Button(button.kind)) {
            let focus = RectF {
                left: button.rect.left - 1.5,
                top: button.rect.top - 1.5,
                right: button.rect.right + 1.5,
                bottom: button.rect.bottom + 1.5,
            };
            canvas.stroke_rounded_rect(
                scale_rect(focus, scale),
                (BUTTON_RADIUS + 1.5) * scale,
                1.5 * scale,
                palette.focus_ring,
            );
        }
    }
}

fn draw_window_border(
    canvas: &mut Canvas<'_>,
    layout: &PopupLayout,
    state: &PopupRenderState<'_>,
    palette: &Palette,
    scale: f32,
) {
    let border = RectF {
        left: 0.5,
        top: 0.5,
        right: layout.width - 0.5,
        bottom: layout.height - 0.5,
    };
    let radius = if state.has_dwm_rounding {
        7.5 * scale
    } else {
        0.0
    };
    canvas.stroke_rounded_rect(
        scale_rect(border, scale),
        radius,
        1.0 * scale,
        palette.window_border,
    );
}

fn draw_body_text(
    dc: HDC,
    fonts: &FontSet,
    layout: &PopupLayout,
    state: &PopupRenderState<'_>,
    palette: &Palette,
    scale: f32,
) {
    let old_font = unsafe { SelectObject(dc, fonts.body.0) };

    if state.refreshing {
        draw_single_line_text(
            dc,
            "Refreshing monitors...",
            to_win32_rect(layout.body_viewport, scale),
            palette.muted_fg,
            DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
        );
        unsafe {
            SelectObject(dc, old_font);
        }
        return;
    }

    if state.monitors.is_empty() {
        draw_centered_wrapped_text(
            dc,
            "No adjustable monitors found.",
            to_win32_rect(layout.body_viewport, scale),
            palette.muted_fg,
        );
        unsafe {
            SelectObject(dc, old_font);
        }
        return;
    }

    let saved = unsafe { SaveDC(dc) };
    unsafe {
        IntersectClipRect(
            dc,
            0,
            (layout.body_viewport.top * scale).floor() as i32,
            (layout.width * scale).ceil() as i32,
            (layout.body_viewport.bottom * scale).ceil() as i32,
        );
    }

    for (index, monitor) in state.monitors.iter().enumerate() {
        let row = layout.row_layout(index, state.scroll_offset);
        if row.row_rect.bottom < layout.body_viewport.top {
            continue;
        }
        if row.row_rect.top > layout.body_viewport.bottom {
            break;
        }

        draw_single_line_text(
            dc,
            &monitor.name,
            to_win32_rect(row.title_rect, scale),
            palette.foreground,
            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
        );

        let value_text = monitor.brightness.to_string();
        draw_single_line_text(
            dc,
            &value_text,
            to_win32_rect(row.value_rect, scale),
            palette.foreground,
            DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
        );
    }

    unsafe {
        RestoreDC(dc, saved);
        SelectObject(dc, old_font);
    }
}

fn draw_footer_text(
    dc: HDC,
    fonts: &FontSet,
    layout: &PopupLayout,
    buttons: &[ButtonSpec; 3],
    state: &PopupRenderState<'_>,
    palette: &Palette,
    scale: f32,
) {
    if !state.status_message.is_empty() {
        let old_font = unsafe { SelectObject(dc, fonts.status.0) };
        draw_single_line_text(
            dc,
            state.status_message,
            to_win32_rect(layout.status_rect, scale),
            palette.error_fg,
            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
        );
        unsafe {
            SelectObject(dc, old_font);
        }
    }

    let old_font = unsafe { SelectObject(dc, fonts.icon.0) };
    for button in buttons {
        let (fill, _, fg) = button_colors(button, state, palette);
        let effective_bg = fill.over_opaque(palette.window_bg);
        let effective_fg = fg.over_opaque(effective_bg);
        let glyph_rect = RectF {
            left: button.rect.left + button.offset_x,
            top: button.rect.top + button.offset_y,
            right: button.rect.right + button.offset_x,
            bottom: button.rect.bottom + button.offset_y,
        };
        draw_single_line_text(
            dc,
            button.glyph,
            to_win32_rect(glyph_rect, scale),
            effective_fg,
            DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
        );
    }
    unsafe {
        SelectObject(dc, old_font);
    }
}

fn draw_single_line_text(dc: HDC, text: &str, mut rect: RECT, color: Color, flags: u32) {
    if text.is_empty() || rect.right <= rect.left || rect.bottom <= rect.top {
        return;
    }
    let utf16: Vec<u16> = text.encode_utf16().collect();
    unsafe {
        SetTextColor(dc, color.to_colorref());
        DrawTextW(dc, utf16.as_ptr(), utf16.len() as i32, &mut rect, flags);
    }
}

fn draw_centered_wrapped_text(dc: HDC, text: &str, rect: RECT, color: Color) {
    if text.is_empty() || rect.right <= rect.left || rect.bottom <= rect.top {
        return;
    }
    let utf16: Vec<u16> = text.encode_utf16().collect();
    let mut measured = rect;
    let flags = DT_CENTER | DT_WORDBREAK | DT_NOPREFIX;
    let text_height = unsafe {
        DrawTextW(
            dc,
            utf16.as_ptr(),
            utf16.len() as i32,
            &mut measured,
            flags | DT_CALCRECT,
        )
    };
    let box_height = rect.bottom - rect.top;
    let top = rect.top + ((box_height - text_height) / 2).max(0);
    let mut target = RECT {
        left: rect.left,
        top,
        right: rect.right,
        bottom: rect.bottom,
    };
    unsafe {
        SetTextColor(dc, color.to_colorref());
        DrawTextW(dc, utf16.as_ptr(), utf16.len() as i32, &mut target, flags);
    }
}

fn button_colors(
    button: &ButtonSpec,
    state: &PopupRenderState<'_>,
    palette: &Palette,
) -> (Color, Color, Color) {
    let is_hovered = button.enabled && state.hovered == Some(HitTarget::Button(button.kind));
    let is_pressed = button.enabled && state.pressed == Some(HitTarget::Button(button.kind));

    if !button.enabled {
        (
            palette.button_disabled_bg,
            palette.button_border,
            palette.button_disabled_fg,
        )
    } else if button.checked {
        let bg = if is_pressed {
            palette.accent_pressed
        } else if is_hovered {
            palette.accent_hover
        } else {
            palette.accent
        };
        (bg, palette.accent_border, palette.accent_fg)
    } else {
        let bg = if is_pressed {
            palette.button_pressed
        } else if is_hovered {
            palette.button_hover
        } else {
            palette.button_bg
        };
        (bg, palette.button_border, palette.foreground)
    }
}

struct Palette {
    window_bg: Color,
    window_border: Color,
    foreground: Color,
    muted_fg: Color,
    divider: Color,
    tick: Color,
    error_fg: Color,
    slider_track: Color,
    thumb_outer: Color,
    thumb_border: Color,
    button_bg: Color,
    button_hover: Color,
    button_pressed: Color,
    button_border: Color,
    button_disabled_bg: Color,
    button_disabled_fg: Color,
    scrollbar: Color,
    scrollbar_hover: Color,
    accent: Color,
    accent_hover: Color,
    accent_pressed: Color,
    accent_border: Color,
    accent_fg: Color,
    focus_ring: Color,
}

impl Palette {
    fn for_theme(dark_mode: bool, accent_rgb: [u8; 3]) -> Self {
        let accent = Color::rgb(accent_rgb[0], accent_rgb[1], accent_rgb[2]);
        let accent_hover = accent.scaled(if dark_mode { 0.92 } else { 0.90 });
        let accent_pressed = accent.scaled(if dark_mode { 0.82 } else { 0.80 });
        let accent_fg = if relative_luminance(accent_rgb) > 0.42 {
            Color::rgb(0x10, 0x10, 0x10)
        } else {
            Color::rgb(0xff, 0xff, 0xff)
        };

        if dark_mode {
            Self {
                window_bg: Color::rgb(0x20, 0x20, 0x20),
                window_border: Color::rgb(0x60, 0x60, 0x60),
                foreground: Color::rgb(0xf5, 0xf5, 0xf5),
                muted_fg: Color::rgb(0xc8, 0xc8, 0xc8),
                divider: Color::rgb(0x3a, 0x3a, 0x3a),
                tick: Color::rgba(255, 255, 255, 0.14),
                error_fg: Color::rgb(0xff, 0xb4, 0xab),
                slider_track: Color::rgba(255, 255, 255, 0.42),
                thumb_outer: Color::rgb(0x45, 0x45, 0x45),
                thumb_border: Color::rgba(255, 255, 255, 0.12),
                button_bg: Color::rgba(255, 255, 255, 0.06),
                button_hover: Color::rgba(255, 255, 255, 0.10),
                button_pressed: Color::rgba(255, 255, 255, 0.04),
                button_border: Color::rgba(255, 255, 255, 0.09),
                button_disabled_bg: Color::rgba(255, 255, 255, 0.03),
                button_disabled_fg: Color::rgba(255, 255, 255, 0.36),
                scrollbar: Color::rgba(255, 255, 255, 0.32),
                scrollbar_hover: Color::rgba(255, 255, 255, 0.54),
                accent,
                accent_hover,
                accent_pressed,
                accent_border: Color::rgba(255, 255, 255, 0.10),
                accent_fg,
                focus_ring: Color::rgba(255, 255, 255, 0.88),
            }
        } else {
            Self {
                window_bg: Color::rgb(0xf3, 0xf3, 0xf3),
                window_border: Color::rgb(0x8a, 0x8a, 0x8a),
                foreground: Color::rgb(0x1f, 0x1f, 0x1f),
                muted_fg: Color::rgb(0x66, 0x66, 0x66),
                divider: Color::rgb(0xd0, 0xd0, 0xd0),
                tick: Color::rgba(0, 0, 0, 0.45),
                error_fg: Color::rgb(0xb3, 0x26, 0x1e),
                slider_track: Color::rgba(0, 0, 0, 0.38),
                thumb_outer: Color::rgb(0xff, 0xff, 0xff),
                thumb_border: Color::rgba(0, 0, 0, 0.18),
                button_bg: Color::rgba(255, 255, 255, 0.72),
                button_hover: Color::rgba(249, 249, 249, 0.50),
                button_pressed: Color::rgba(0, 0, 0, 0.06),
                button_border: Color::rgba(0, 0, 0, 0.09),
                button_disabled_bg: Color::rgba(0, 0, 0, 0.03),
                button_disabled_fg: Color::rgba(0, 0, 0, 0.36),
                scrollbar: Color::rgba(0, 0, 0, 0.32),
                scrollbar_hover: Color::rgba(0, 0, 0, 0.54),
                accent,
                accent_hover,
                accent_pressed,
                accent_border: Color::rgba(0, 0, 0, 0.10),
                accent_fg,
                focus_ring: Color::rgba(0, 0, 0, 0.85),
            }
        }
    }
}

fn relative_luminance(rgb: [u8; 3]) -> f32 {
    let channel = |c: u8| {
        let s = f32::from(c) / 255.0;
        if s <= 0.03928 {
            s / 12.92
        } else {
            ((s + 0.055) / 1.055).powf(2.4)
        }
    };
    0.2126 * channel(rgb[0]) + 0.7152 * channel(rgb[1]) + 0.0722 * channel(rgb[2])
}

#[cfg(test)]
mod tests {
    use super::{Canvas, Color, RectF, blend_pixel, rounded_box_sdf};

    #[test]
    fn colorref_uses_win32_bgr_byte_order() {
        assert_eq!(Color::rgb(0x12, 0x34, 0x56).to_colorref(), 0x0056_3412);
    }

    #[test]
    fn alpha_blend_interpolates_rgb_cleanly() {
        let black = Color::rgb(0, 0, 0).packed_opaque();
        let half_white = blend_pixel(black, Color::rgba(255, 255, 255, 0.5), 1.0);
        assert_eq!(half_white, 0xFF80_8080);
    }

    #[test]
    fn rounded_rect_paints_interior_and_leaves_outer_corner_untouched() {
        let bg = Color::rgb(0x20, 0x20, 0x20);
        let fg = Color::rgb(0xff, 0xff, 0xff);
        let mut pixels = vec![0u32; 20 * 20];
        let mut canvas = Canvas::new(&mut pixels, 20, 20);
        canvas.clear(bg);
        canvas.fill_rounded_rect(RectF::from_xywh(2.0, 2.0, 16.0, 16.0), 6.0, fg);

        // Center pixel is fully filled; far corner outside radius stays background.
        assert_eq!(pixels[10 * 20 + 10], fg.packed_opaque());
        assert_eq!(pixels[2 * 20 + 2], bg.packed_opaque());
    }

    #[test]
    fn stroke_rounded_rect_matches_bruteforce_sdf_pixel_for_pixel() {
        let bg = Color::rgb(0x20, 0x20, 0x20);
        let border = Color::rgb(0x60, 0x60, 0x60);
        let (w, h) = (64usize, 48usize);
        let rect = RectF::from_xywh(0.5, 0.5, w as f32 - 1.0, h as f32 - 1.0);
        let radius = 11.25;
        let stroke = 1.5;

        let mut fast = vec![bg.packed_opaque(); w * h];
        let mut canvas = Canvas::new(&mut fast, w, h);
        canvas.stroke_rounded_rect(rect, radius, stroke, border);

        let mut reference = vec![bg.packed_opaque(); w * h];
        let hx = rect.width() * 0.5;
        let hy = rect.height() * 0.5;
        let cx = rect.left + hx;
        let cy = rect.top + hy;
        let r = radius.clamp(0.0, hx.min(hy));
        let half_stroke = stroke * 0.5;
        for y in 0..h {
            let py = y as f32 + 0.5;
            let dy = (py - cy).abs() - (hy - r);
            for x in 0..w {
                let px = x as f32 + 0.5;
                let dx = (px - cx).abs() - (hx - r);
                let dist = rounded_box_sdf(dx, dy, r).abs() - half_stroke;
                let coverage = (0.5 - dist).clamp(0.0, 1.0);
                if coverage > 0.0 {
                    reference[y * w + x] = blend_pixel(reference[y * w + x], border, coverage);
                }
            }
        }

        assert_eq!(fast, reference);
    }
}
