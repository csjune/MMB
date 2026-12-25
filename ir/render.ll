; render.ll -- Pure Win32 GDI renderer for the brightness popup.
; Analytical SDF antialiasing into a 32-bit top-down DIB section + native
; ClearType DrawTextW + single flicker-free BitBlt. Zero Direct2D/D3D/DXGI.

; ============================================================================
; Shared types (must match lml/core / state_layout.ll)
; ============================================================================

%struct.Rect = type { i32, i32, i32, i32 }
%struct.RectF = type { float, float, float, float }
%struct.PopupLayout = type {
    float, float,
    %struct.RectF,
    %struct.RectF,
    %struct.RectF,
    %struct.RectF,
    %struct.RectF,
    %struct.RectF,
    float, float
}
%struct.RowLayout = type {
    %struct.RectF,
    %struct.RectF,
    %struct.RectF,
    float, float, float, float,
    %struct.RectF
}
%struct.ScrollbarLayout = type {
    %struct.RectF,
    %struct.RectF,
    %struct.RectF,
    float
}
%struct.MonitorItem = type { [160 x i16], [128 x i16], i32, i32, i32, i32 }

; Passed from popup.ll into render_paint
; 0: monitors_ptr, 1: monitor_count, 2: dark_mode, 3: accent_rgb (0x00RRGGBB),
; 4: sync_all, 5: refreshing, 6: theme_changing, 7: status_ptr (UTF-16),
; 8: scroll_offset, 9: hovered_kind, 10: hovered_idx, 11: pressed_kind,
; 12: pressed_idx, 13: focused_kind, 14: focused_idx, 15: has_dwm_rounding
%struct.RenderState = type {
    ptr, i32, i32, i32, i32, i32, i32, ptr,
    float, i32, i32, i32, i32, i32, i32, i32
}

; RGBA color as packed 0x00RRGGBB + float alpha
%struct.Col = type { i32, float }

; 24-entry Fluent palette (192 bytes)
; 0: window_bg, 1: window_border, 2: foreground, 3: muted_fg, 4: divider,
; 5: tick, 6: error_fg, 7: slider_track, 8: thumb_outer, 9: thumb_border,
; 10: button_bg, 11: button_hover, 12: button_pressed, 13: button_border,
; 14: button_disabled_bg, 15: button_disabled_fg, 16: scrollbar, 17: scrollbar_hover,
; 18: accent, 19: accent_hover, 20: accent_pressed, 21: accent_border,
; 22: accent_fg, 23: focus_ring
%struct.Palette = type { [24 x %struct.Col] }

; Software pixel canvas, DIB double-buffer, and font cache from lml-ext/gfx
%struct.LmlCanvas = type { ptr, i32, i32, i32, i32, i32, i32, i32 }
%struct.LmlDib = type { ptr, ptr, ptr, ptr, i32, i32 }
%struct.LmlFontSpec = type { ptr, float, i32 }
%struct.LmlFontSet = type { i32, [8 x ptr] }
%struct.LmlFontCache = type { i32, i32, [4 x %struct.LmlFontSet] }

; ============================================================================
; External declarations
; ============================================================================

declare float @lml_fmax(float, float)
declare i32 @lml_iclamp(i32, i32, i32)
declare i32 @lml_floor_f32_to_i32_saturating(float)
declare i32 @lml_ceil_f32_to_i32_saturating(float)
declare i32 @lml_round_f32_to_i32_saturating(float)
declare i32 @lml_wstr_len(ptr)
declare i32 @lml_wstr_format_u32_dec(ptr, i32, i32)

declare i32 @lml_color_to_colorref(i32)
declare i32 @lml_color_scaled(i32, float)
declare i32 @lml_color_over(i32, float, i32)
declare float @lml_gfx_srgb24_relative_luminance(i32)
declare void @lml_canvas_set_clip(ptr, i32, i32, i32, i32)
declare void @lml_canvas_reset_clip(ptr)
declare void @lml_canvas_clear(ptr, i32)
declare void @lml_canvas_fill_rect(ptr, float, float, float, float, i32, float)
declare void @lml_canvas_fill_rrect(ptr, float, float, float, float, float, i32, float)
declare void @lml_canvas_stroke_rrect(ptr, float, float, float, float, float, float, i32, float)
declare void @lml_canvas_fill_circle(ptr, float, float, float, i32, float)
declare void @lml_canvas_stroke_circle(ptr, float, float, float, float, i32, float)
declare void @lml_dib_destroy(ptr)
declare i32 @lml_dib_ensure(ptr, i32, i32, i32)
declare void @lml_dib_begin_canvas(ptr, ptr, i32, i32)
declare i32 @lml_dib_present(ptr, ptr, i32, i32)
declare void @lml_font_cache_destroy(ptr)
declare ptr @lml_font_cache_borrow(ptr, ptr, i32, ptr, i32, i32)

declare void @layout_row(ptr, i32, float, ptr)
declare i32 @layout_scrollbar(ptr, float, ptr)
declare float @layout_slider_x(i32, float, float)

declare dllimport ptr @SelectObject(ptr, ptr)
declare dllimport i32 @SetBkMode(ptr, i32)
declare dllimport i32 @SetTextColor(ptr, i32)
declare dllimport i32 @SaveDC(ptr)
declare dllimport i32 @RestoreDC(ptr, i32)
declare dllimport i32 @IntersectClipRect(ptr, i32, i32, i32, i32)
declare dllimport i32 @DrawTextW(ptr, ptr, i32, ptr, i32)

; ============================================================================
; Globals & UTF-16 constants
; ============================================================================

; Lazy DIB surface, GDI font cache, and cached Fluent palette
@g_dib = internal global %struct.LmlDib zeroinitializer, align 8
@g_font_cache = internal global %struct.LmlFontCache zeroinitializer, align 8
@g_pal_cache = internal global %struct.Palette zeroinitializer, align 4
@g_pal_valid = internal global i32 0, align 4
@g_pal_dark = internal global i32 0, align 4
@g_pal_accent = internal global i32 0, align 4

; 0: body (Segoe UI 14 DIP), 1: status (Segoe UI 12 DIP), 2: icon (Segoe Fluent/MDL2 20 DIP)
@g_font_specs = private unnamed_addr constant [3 x %struct.LmlFontSpec] [
    %struct.LmlFontSpec { ptr null, float 1.400000e+01, i32 400 },
    %struct.LmlFontSpec { ptr null, float 1.200000e+01, i32 400 },
    %struct.LmlFontSpec { ptr inttoptr (i64 1 to ptr), float 2.000000e+01, i32 400 }
], align 8

@w_refreshing = private unnamed_addr constant [23 x i16] [i16 82, i16 101, i16 102, i16 114, i16 101, i16 115, i16 104, i16 105, i16 110, i16 103, i16 32, i16 109, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 115, i16 46, i16 46, i16 46, i16 0], align 2 ; "Refreshing monitors..."
@w_no_monitors = private unnamed_addr constant [30 x i16] [i16 78, i16 111, i16 32, i16 97, i16 100, i16 106, i16 117, i16 115, i16 116, i16 97, i16 98, i16 108, i16 101, i16 32, i16 109, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 115, i16 32, i16 102, i16 111, i16 117, i16 110, i16 100, i16 46, i16 0], align 2 ; "No adjustable monitors found."

; ============================================================================
; Palette construction
; ============================================================================

define internal void @pal_set(ptr %pal, i32 %idx, i32 %rgb, float %a) nounwind {
  %i64 = zext i32 %idx to i64
  %cp = getelementptr %struct.Palette, ptr %pal, i64 0, i32 0, i64 %i64, i32 0
  %ap = getelementptr %struct.Palette, ptr %pal, i64 0, i32 0, i64 %i64, i32 1
  store i32 %rgb, ptr %cp, align 4
  store float %a, ptr %ap, align 4
  ret void
}

define internal i32 @pal_rgb(ptr %pal, i32 %idx) nounwind {
  %i64 = zext i32 %idx to i64
  %cp = getelementptr %struct.Palette, ptr %pal, i64 0, i32 0, i64 %i64, i32 0
  %v = load i32, ptr %cp, align 4
  ret i32 %v
}

define internal float @pal_a(ptr %pal, i32 %idx) nounwind {
  %i64 = zext i32 %idx to i64
  %ap = getelementptr %struct.Palette, ptr %pal, i64 0, i32 0, i64 %i64, i32 1
  %v = load float, ptr %ap, align 4
  ret float %v
}

define internal void @palette_build(ptr %pal, i32 %dark_mode, i32 %accent_rgb) nounwind {
entry:
  %is_dark = icmp ne i32 %dark_mode, 0
  %hf = select i1 %is_dark, float 0x3FED70A3E0000000, float 0x3FECCCCCC0000000 ; 0.92 vs 0.90
  %pf = select i1 %is_dark, float 0x3FEA3D70A0000000, float 0x3FE99999A0000000 ; 0.82 vs 0.80
  %acc_h = call i32 @lml_color_scaled(i32 %accent_rgb, float %hf)
  %acc_p = call i32 @lml_color_scaled(i32 %accent_rgb, float %pf)
  %lum = call float @lml_gfx_srgb24_relative_luminance(i32 %accent_rgb)
  %bright = fcmp ogt float %lum, 0x3FDAE147A0000000 ; 0.42
  %acc_fg = select i1 %bright, i32 1052688, i32 16777215 ; 0x101010 vs 0xFFFFFF

  call void @pal_set(ptr %pal, i32 18, i32 %accent_rgb, float 1.0)
  call void @pal_set(ptr %pal, i32 19, i32 %acc_h, float 1.0)
  call void @pal_set(ptr %pal, i32 20, i32 %acc_p, float 1.0)
  call void @pal_set(ptr %pal, i32 22, i32 %acc_fg, float 1.0)

  br i1 %is_dark, label %dark, label %light

dark:
  call void @pal_set(ptr %pal, i32 0,  i32 2105376,  float 1.0)              ; 0x202020
  call void @pal_set(ptr %pal, i32 1,  i32 6316128,  float 1.0)              ; 0x606060
  call void @pal_set(ptr %pal, i32 2,  i32 16119285, float 1.0)              ; 0xF5F5F5
  call void @pal_set(ptr %pal, i32 3,  i32 13158600, float 1.0)              ; 0xC8C8C8
  call void @pal_set(ptr %pal, i32 4,  i32 3815994,  float 1.0)              ; 0x3A3A3A
  call void @pal_set(ptr %pal, i32 5,  i32 16777215, float 0x3FC1EB8520000000) ; white 0.14
  call void @pal_set(ptr %pal, i32 6,  i32 16757931, float 1.0)              ; 0xFFB4AB
  call void @pal_set(ptr %pal, i32 7,  i32 16777215, float 0x3FDAE147A0000000) ; white 0.42
  call void @pal_set(ptr %pal, i32 8,  i32 4539717,  float 1.0)              ; 0x454545
  call void @pal_set(ptr %pal, i32 9,  i32 16777215, float 0x3FBEB851E0000000) ; white 0.12
  call void @pal_set(ptr %pal, i32 10, i32 16777215, float 0x3FAEB851E0000000) ; white 0.06
  call void @pal_set(ptr %pal, i32 11, i32 16777215, float 0x3FB99999A0000000) ; white 0.10
  call void @pal_set(ptr %pal, i32 12, i32 16777215, float 0x3FA47AE140000000) ; white 0.04
  call void @pal_set(ptr %pal, i32 13, i32 16777215, float 0x3FB70A3D80000000) ; white 0.09
  call void @pal_set(ptr %pal, i32 14, i32 16777215, float 0x3F9EB851E0000000) ; white 0.03
  call void @pal_set(ptr %pal, i32 15, i32 16777215, float 0x3FD70A3D80000000) ; white 0.36
  call void @pal_set(ptr %pal, i32 16, i32 16777215, float 0x3FD47AE140000000) ; white 0.32
  call void @pal_set(ptr %pal, i32 17, i32 16777215, float 0x3FE147AE20000000) ; white 0.54
  call void @pal_set(ptr %pal, i32 21, i32 16777215, float 0x3FB99999A0000000) ; white 0.10
  call void @pal_set(ptr %pal, i32 23, i32 16777215, float 0x3FEC28F5C0000000) ; white 0.88
  ret void

light:
  call void @pal_set(ptr %pal, i32 0,  i32 15987699, float 1.0)              ; 0xF3F3F3
  call void @pal_set(ptr %pal, i32 1,  i32 9079434,  float 1.0)              ; 0x8A8A8A
  call void @pal_set(ptr %pal, i32 2,  i32 2039583,  float 1.0)              ; 0x1F1F1F
  call void @pal_set(ptr %pal, i32 3,  i32 6710886,  float 1.0)              ; 0x666666
  call void @pal_set(ptr %pal, i32 4,  i32 13684944, float 1.0)              ; 0xD0D0D0
  call void @pal_set(ptr %pal, i32 5,  i32 0,        float 0x3FDCCCCCC0000000) ; black 0.45
  call void @pal_set(ptr %pal, i32 6,  i32 11740702, float 1.0)              ; 0xB3261E
  call void @pal_set(ptr %pal, i32 7,  i32 0,        float 0x3FD851EB80000000) ; black 0.38
  call void @pal_set(ptr %pal, i32 8,  i32 16777215, float 1.0)              ; 0xFFFFFF
  call void @pal_set(ptr %pal, i32 9,  i32 0,        float 0x3FC70A3D80000000) ; black 0.18
  call void @pal_set(ptr %pal, i32 10, i32 16777215, float 0x3FE70A3D80000000) ; white 0.72
  call void @pal_set(ptr %pal, i32 11, i32 16382457, float 5.000000e-01)       ; 0xF9F9F9 0.50
  call void @pal_set(ptr %pal, i32 12, i32 0,        float 0x3FAEB851E0000000) ; black 0.06
  call void @pal_set(ptr %pal, i32 13, i32 0,        float 0x3FB70A3D80000000) ; black 0.09
  call void @pal_set(ptr %pal, i32 14, i32 0,        float 0x3F9EB851E0000000) ; black 0.03
  call void @pal_set(ptr %pal, i32 15, i32 0,        float 0x3FD70A3D80000000) ; black 0.36
  call void @pal_set(ptr %pal, i32 16, i32 0,        float 0x3FD47AE140000000) ; black 0.32
  call void @pal_set(ptr %pal, i32 17, i32 0,        float 0x3FE147AE20000000) ; black 0.54
  call void @pal_set(ptr %pal, i32 21, i32 0,        float 0x3FB99999A0000000) ; black 0.10
  call void @pal_set(ptr %pal, i32 23, i32 0,        float 0x3FEB333340000000) ; black 0.85
  ret void
}

; ============================================================================
; Text helpers (ClearType DrawTextW)
; ============================================================================

define internal void @to_win32_rect(ptr %rf, float %scale, ptr %out) nounwind {
  %lp = getelementptr %struct.RectF, ptr %rf, i64 0, i32 0
  %tp = getelementptr %struct.RectF, ptr %rf, i64 0, i32 1
  %rp = getelementptr %struct.RectF, ptr %rf, i64 0, i32 2
  %bp = getelementptr %struct.RectF, ptr %rf, i64 0, i32 3
  %l = load float, ptr %lp, align 4
  %t = load float, ptr %tp, align 4
  %r = load float, ptr %rp, align 4
  %b = load float, ptr %bp, align 4
  %ls = fmul float %l, %scale
  %ts = fmul float %t, %scale
  %rs = fmul float %r, %scale
  %bs = fmul float %b, %scale
  %li = call i32 @lml_round_f32_to_i32_saturating(float %ls)
  %ti = call i32 @lml_round_f32_to_i32_saturating(float %ts)
  %ri = call i32 @lml_round_f32_to_i32_saturating(float %rs)
  %bi = call i32 @lml_round_f32_to_i32_saturating(float %bs)
  %ol = getelementptr %struct.Rect, ptr %out, i64 0, i32 0
  %ot = getelementptr %struct.Rect, ptr %out, i64 0, i32 1
  %or = getelementptr %struct.Rect, ptr %out, i64 0, i32 2
  %ob = getelementptr %struct.Rect, ptr %out, i64 0, i32 3
  store i32 %li, ptr %ol, align 4
  store i32 %ti, ptr %ot, align 4
  store i32 %ri, ptr %or, align 4
  store i32 %bi, ptr %ob, align 4
  ret void
}

define internal void @draw_text_line(ptr %dc, ptr %wstr, i32 %len, ptr %rc, i32 %rgb, i32 %flags) nounwind {
entry:
  %has_len = icmp sgt i32 %len, 0
  %lp = getelementptr %struct.Rect, ptr %rc, i64 0, i32 0
  %tp = getelementptr %struct.Rect, ptr %rc, i64 0, i32 1
  %rp = getelementptr %struct.Rect, ptr %rc, i64 0, i32 2
  %bp = getelementptr %struct.Rect, ptr %rc, i64 0, i32 3
  %l = load i32, ptr %lp, align 4
  %t = load i32, ptr %tp, align 4
  %r = load i32, ptr %rp, align 4
  %b = load i32, ptr %bp, align 4
  %okw = icmp sgt i32 %r, %l
  %okh = icmp sgt i32 %b, %t
  %ok1 = and i1 %has_len, %okw
  %ok = and i1 %ok1, %okh
  br i1 %ok, label %draw, label %done
draw:
  %cref = call i32 @lml_color_to_colorref(i32 %rgb)
  %prev = call i32 @SetTextColor(ptr %dc, i32 %cref)
  %dt = call i32 @DrawTextW(ptr %dc, ptr %wstr, i32 %len, ptr %rc, i32 %flags)
  br label %done
done:
  ret void
}

define internal void @draw_text_centered_wrap(ptr %dc, ptr %wstr, i32 %len, ptr %rc, i32 %rgb) nounwind {
entry:
  %meas = alloca %struct.Rect, align 4
  %tgt = alloca %struct.Rect, align 4
  %lp = getelementptr %struct.Rect, ptr %rc, i64 0, i32 0
  %tp = getelementptr %struct.Rect, ptr %rc, i64 0, i32 1
  %rp = getelementptr %struct.Rect, ptr %rc, i64 0, i32 2
  %bp = getelementptr %struct.Rect, ptr %rc, i64 0, i32 3
  %l = load i32, ptr %lp, align 4
  %t = load i32, ptr %tp, align 4
  %r = load i32, ptr %rp, align 4
  %b = load i32, ptr %bp, align 4
  %ok1 = icmp sgt i32 %len, 0
  %ok2 = icmp sgt i32 %r, %l
  %ok3 = icmp sgt i32 %b, %t
  %ok12 = and i1 %ok1, %ok2
  %ok = and i1 %ok12, %ok3
  br i1 %ok, label %measure, label %done
measure:
  store i32 %l, ptr %meas, align 4
  %mt = getelementptr %struct.Rect, ptr %meas, i64 0, i32 1
  %mr = getelementptr %struct.Rect, ptr %meas, i64 0, i32 2
  %mb = getelementptr %struct.Rect, ptr %meas, i64 0, i32 3
  store i32 %t, ptr %mt, align 4
  store i32 %r, ptr %mr, align 4
  store i32 %b, ptr %mb, align 4
  ; DT_CENTER|DT_WORDBREAK|DT_NOPREFIX|DT_CALCRECT = 3089
  %th = call i32 @DrawTextW(ptr %dc, ptr %wstr, i32 %len, ptr %meas, i32 3089)
  %bh = sub i32 %b, %t
  %diff = sub i32 %bh, %th
  %half = sdiv i32 %diff, 2
  %pos = icmp sgt i32 %half, 0
  %off = select i1 %pos, i32 %half, i32 0
  %top = add i32 %t, %off
  store i32 %l, ptr %tgt, align 4
  %tt = getelementptr %struct.Rect, ptr %tgt, i64 0, i32 1
  %tr = getelementptr %struct.Rect, ptr %tgt, i64 0, i32 2
  %tb = getelementptr %struct.Rect, ptr %tgt, i64 0, i32 3
  store i32 %top, ptr %tt, align 4
  store i32 %r, ptr %tr, align 4
  store i32 %b, ptr %tb, align 4
  %cref = call i32 @lml_color_to_colorref(i32 %rgb)
  %prev = call i32 @SetTextColor(ptr %dc, i32 %cref)
  ; DT_CENTER|DT_WORDBREAK|DT_NOPREFIX = 2065
  %dt = call i32 @DrawTextW(ptr %dc, ptr %wstr, i32 %len, ptr %tgt, i32 2065)
  br label %done
done:
  ret void
}

; ============================================================================
; Footer button color lookup helper
; ============================================================================

; Resolves button (idx: 0=Sync, 1=Theme, 2=Refresh) palette indices into out[0..2] (fill, border, fg)
define internal void @button_palette_indices(i32 %btn_idx, ptr %state, ptr %out_fill, ptr %out_border, ptr %out_fg) nounwind {
entry:
  %sync_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 4
  %ref_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 5
  %thc_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 6
  %hk_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 9
  %hi_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 10
  %pk_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 11
  %pi_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 12

  %sync = load i32, ptr %sync_p, align 4
  %ref = load i32, ptr %ref_p, align 4
  %thc = load i32, ptr %thc_p, align 4
  %hk = load i32, ptr %hk_p, align 4
  %hi = load i32, ptr %hi_p, align 4
  %pk = load i32, ptr %pk_p, align 4
  %pi = load i32, ptr %pi_p, align 4

  %is0 = icmp eq i32 %btn_idx, 0
  %is1 = icmp eq i32 %btn_idx, 1
  %dis1 = icmp ne i32 %thc, 0
  %dis2 = icmp ne i32 %ref, 0
  %en_b1 = xor i1 %dis1, true
  %en_b2 = xor i1 %dis2, true
  %en_12 = select i1 %is1, i1 %en_b1, i1 %en_b2
  %enabled = select i1 %is0, i1 true, i1 %en_12
  %is_sync_on = icmp ne i32 %sync, 0
  %checked = and i1 %is0, %is_sync_on

  %hov_k = icmp eq i32 %hk, 2
  %hov_i = icmp eq i32 %hi, %btn_idx
  %hov0 = and i1 %hov_k, %hov_i
  %hovered = and i1 %enabled, %hov0

  %prs_k = icmp eq i32 %pk, 2
  %prs_i = icmp eq i32 %pi, %btn_idx
  %prs0 = and i1 %prs_k, %prs_i
  %pressed = and i1 %enabled, %prs0

  br i1 %enabled, label %chk_checked, label %disabled

disabled:
  store i32 14, ptr %out_fill, align 4   ; button_disabled_bg
  store i32 13, ptr %out_border, align 4 ; button_border
  store i32 15, ptr %out_fg, align 4     ; button_disabled_fg
  ret void

chk_checked:
  br i1 %checked, label %checked_st, label %normal_st

checked_st:
  %f_ch1 = select i1 %hovered, i32 19, i32 18 ; accent_hover vs accent
  %f_ch = select i1 %pressed, i32 20, i32 %f_ch1 ; accent_pressed
  store i32 %f_ch, ptr %out_fill, align 4
  store i32 21, ptr %out_border, align 4 ; accent_border
  store i32 22, ptr %out_fg, align 4     ; accent_fg
  ret void

normal_st:
  %f_n1 = select i1 %hovered, i32 11, i32 10 ; button_hover vs button_bg
  %f_n = select i1 %pressed, i32 12, i32 %f_n1 ; button_pressed
  store i32 %f_n, ptr %out_fill, align 4
  store i32 13, ptr %out_border, align 4 ; button_border
  store i32 2, ptr %out_fg, align 4      ; foreground
  ret void
}

; ============================================================================
; Pass 1: Shape Drawing
; ============================================================================

define internal void @draw_body_shapes(ptr %canvas, ptr %layout, ptr %state, ptr %pal, float %scale) nounwind {
entry:
  %row = alloca %struct.RowLayout, align 4
  %sbl = alloca %struct.ScrollbarLayout, align 4

  %ref_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 5
  %cnt_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 1
  %ref = load i32, ptr %ref_p, align 4
  %cnt = load i32, ptr %cnt_p, align 4
  %skip1 = icmp ne i32 %ref, 0
  %skip2 = icmp sle i32 %cnt, 0
  %skip = or i1 %skip1, %skip2
  br i1 %skip, label %done, label %clip_setup

clip_setup:
  %lwp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 0
  %vtp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2, i32 1
  %vbp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2, i32 3
  %lw = load float, ptr %lwp, align 4
  %vt = load float, ptr %vtp, align 4
  %vb = load float, ptr %vbp, align 4

  %vt_s = fmul float %vt, %scale
  %lw_s = fmul float %lw, %scale
  %vb_s = fmul float %vb, %scale
  %ct = call i32 @lml_floor_f32_to_i32_saturating(float %vt_s)
  %cr = call i32 @lml_ceil_f32_to_i32_saturating(float %lw_s)
  %cb = call i32 @lml_ceil_f32_to_i32_saturating(float %vb_s)
  call void @lml_canvas_set_clip(ptr %canvas, i32 0, i32 %ct, i32 %cr, i32 %cb)

  %mons_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 0
  %scr_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 8
  %hk_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 9
  %hi_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 10
  %pk_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 11
  %pi_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 12
  %fk_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 13
  %fi_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 14

  %mons = load ptr, ptr %mons_p, align 8
  %scroll = load float, ptr %scr_p, align 4
  %hk = load i32, ptr %hk_p, align 4
  %hi = load i32, ptr %hi_p, align 4
  %pk = load i32, ptr %pk_p, align 4
  %pi = load i32, ptr %pi_p, align 4
  %fk = load i32, ptr %fk_p, align 4
  %fi = load i32, ptr %fi_p, align 4

  %tick_rgb = call i32 @pal_rgb(ptr %pal, i32 5)
  %tick_a = call float @pal_a(ptr %pal, i32 5)
  %trk_rgb = call i32 @pal_rgb(ptr %pal, i32 7)
  %trk_a = call float @pal_a(ptr %pal, i32 7)
  %to_rgb = call i32 @pal_rgb(ptr %pal, i32 8)
  %to_a = call float @pal_a(ptr %pal, i32 8)
  %tb_rgb = call i32 @pal_rgb(ptr %pal, i32 9)
  %tb_a = call float @pal_a(ptr %pal, i32 9)
  %fr_rgb = call i32 @pal_rgb(ptr %pal, i32 23)
  %fr_a = call float @pal_a(ptr %pal, i32 23)

  ; Hoist scale-derived loop-invariant constants
  %trk_rad = fmul float 2.0, %scale
  %outer_r = fmul float 1.000000e+01, %scale ; THUMB_OUTER_RADIUS = 10.0
  %frad = fmul float 4.0, %scale
  %fsw = fmul float 1.5, %scale

  br label %rloop

rloop:
  %i = phi i32 [ 0, %clip_setup ], [ %i1, %rnext ]
  call void @layout_row(ptr %layout, i32 %i, float %scroll, ptr %row)
  %rtp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 0, i32 1
  %rbp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 0, i32 3
  %rt = load float, ptr %rtp, align 4
  %rb = load float, ptr %rbp, align 4
  %above = fcmp olt float %rb, %vt
  br i1 %above, label %rnext, label %chk_below

chk_below:
  %below = fcmp ogt float %rt, %vb
  br i1 %below, label %draw_sb, label %draw_row

draw_row:
  %tlp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 3
  %trp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 4
  %tcyp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 5
  %ttp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 6
  %tl = load float, ptr %tlp, align 4
  %tr = load float, ptr %trp, align 4
  %tcy = load float, ptr %tcyp, align 4
  %ttop = load float, ptr %ttp, align 4
  %ty_b = fadd float %ttop, 7.0
  %tys = fmul float %ttop, %scale
  %tybs = fmul float %ty_b, %scale
  %tspan = fsub float %tr, %tl
  %tstep = fmul float %tspan, 2.500000e-01
  br label %tick_loop

tick_loop:
  %ti = phi i32 [ 0, %draw_row ], [ %ti1, %tick_loop ]
  %tx0 = phi float [ %tl, %draw_row ], [ %tx_next, %tick_loop ]
  %tx = fsub float %tx0, 1.0 ; TICK_WIDTH * 0.5 = 1.0
  %tx_r = fadd float %tx, 2.0
  %txs = fmul float %tx, %scale
  %txrs = fmul float %tx_r, %scale
  call void @lml_canvas_fill_rect(ptr %canvas, float %txs, float %tys, float %txrs, float %tybs, i32 %tick_rgb, float %tick_a)
  %tx_next = fadd float %tx0, %tstep
  %ti1 = add i32 %ti, 1
  %tmore = icmp slt i32 %ti1, 5
  br i1 %tmore, label %tick_loop, label %draw_slider

draw_slider:
  %i64 = zext i32 %i to i64
  %brp = getelementptr %struct.MonitorItem, ptr %mons, i64 %i64, i32 2
  %br = load i32, ptr %brp, align 4
  %thumb_x = call float @layout_slider_x(i32 %br, float %tl, float %tr)
  %trk_top = fsub float %tcy, 2.0
  %trk_bot = fadd float %tcy, 2.0

  %is_pk = icmp eq i32 %pk, 1
  %is_pi = icmp eq i32 %pi, %i
  %is_prs = and i1 %is_pk, %is_pi
  %is_hk = icmp eq i32 %hk, 1
  %is_hi = icmp eq i32 %hi, %i
  %is_hov = and i1 %is_hk, %is_hi
  %acc_i1 = select i1 %is_hov, i32 19, i32 18
  %acc_i = select i1 %is_prs, i32 20, i32 %acc_i1
  %acc_rgb = call i32 @pal_rgb(ptr %pal, i32 %acc_i)

  ; Background track
  %tls = fmul float %tl, %scale
  %trs = fmul float %tr, %scale
  %tts = fmul float %trk_top, %scale
  %tbs = fmul float %trk_bot, %scale
  call void @lml_canvas_fill_rrect(ptr %canvas, float %tls, float %tts, float %trs, float %tbs, float %trk_rad, i32 %trk_rgb, float %trk_a)

  ; Active accent track
  %has_act = fcmp ogt float %thumb_x, %tl
  br i1 %has_act, label %draw_act, label %draw_thumb

draw_act:
  %thxs = fmul float %thumb_x, %scale
  call void @lml_canvas_fill_rrect(ptr %canvas, float %tls, float %tts, float %thxs, float %tbs, float %trk_rad, i32 %acc_rgb, float 1.0)
  br label %draw_thumb

draw_thumb:
  %cx = fmul float %thumb_x, %scale
  %cy = fmul float %tcy, %scale
  call void @lml_canvas_fill_circle(ptr %canvas, float %cx, float %cy, float %outer_r, i32 %to_rgb, float %to_a)
  call void @lml_canvas_stroke_circle(ptr %canvas, float %cx, float %cy, float %outer_r, float %scale, i32 %tb_rgb, float %tb_a)

  %ir1 = select i1 %is_hov, float 6.0, float 5.0
  %ir0 = select i1 %is_prs, float 0x4010CCCCC0000000, float %ir1 ; 4.2
  %ir = fmul float %ir0, %scale
  call void @lml_canvas_fill_circle(ptr %canvas, float %cx, float %cy, float %ir, i32 %acc_rgb, float 1.0)

  ; Focus ring around slider if focused
  %is_fk = icmp eq i32 %fk, 1
  %is_fi = icmp eq i32 %fi, %i
  %is_foc = and i1 %is_fk, %is_fi
  br i1 %is_foc, label %draw_foc, label %rnext

draw_foc:
  %shl_p = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 2, i32 0
  %sht_p = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 2, i32 1
  %shr_p = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 2, i32 2
  %shl = load float, ptr %shl_p, align 4
  %sht = load float, ptr %sht_p, align 4
  %shr = load float, ptr %shr_p, align 4
  %fl = fadd float %shl, 1.0
  %ft = fadd float %sht, 1.0
  %fr = fsub float %shr, 1.0
  %fb = fadd float %sht, 2.300000e+01
  %fls = fmul float %fl, %scale
  %fts = fmul float %ft, %scale
  %frs = fmul float %fr, %scale
  %fbs = fmul float %fb, %scale
  call void @lml_canvas_stroke_rrect(ptr %canvas, float %fls, float %fts, float %frs, float %fbs, float %frad, float %fsw, i32 %fr_rgb, float %fr_a)
  br label %rnext

rnext:
  %i1 = add i32 %i, 1
  %rmore = icmp slt i32 %i1, %cnt
  br i1 %rmore, label %rloop, label %draw_sb

draw_sb:
  %has_sb = call i32 @layout_scrollbar(ptr %layout, float %scroll, ptr %sbl)
  %sb_ok = icmp ne i32 %has_sb, 0
  br i1 %sb_ok, label %paint_sb, label %end_clip

paint_sb:
  %sbh1 = icmp eq i32 %hk, 3
  %sbh2 = icmp eq i32 %pk, 3
  %sb_hi = or i1 %sbh1, %sbh2
  %sb_ci = select i1 %sb_hi, i32 17, i32 16
  %sb_rgb = call i32 @pal_rgb(ptr %pal, i32 %sb_ci)
  %sb_a = call float @pal_a(ptr %pal, i32 %sb_ci)

  %stlp = getelementptr %struct.ScrollbarLayout, ptr %sbl, i64 0, i32 2, i32 0
  %sttp = getelementptr %struct.ScrollbarLayout, ptr %sbl, i64 0, i32 2, i32 1
  %strp = getelementptr %struct.ScrollbarLayout, ptr %sbl, i64 0, i32 2, i32 2
  %stbp = getelementptr %struct.ScrollbarLayout, ptr %sbl, i64 0, i32 2, i32 3
  %stl = load float, ptr %stlp, align 4
  %stt = load float, ptr %sttp, align 4
  %str = load float, ptr %strp, align 4
  %stb = load float, ptr %stbp, align 4
  %stw = fsub float %str, %stl
  %srad0 = fmul float %stw, 5.000000e-01
  %srad = fmul float %srad0, %scale
  %stls = fmul float %stl, %scale
  %stts = fmul float %stt, %scale
  %strs = fmul float %str, %scale
  %stbs = fmul float %stb, %scale
  call void @lml_canvas_fill_rrect(ptr %canvas, float %stls, float %stts, float %strs, float %stbs, float %srad, i32 %sb_rgb, float %sb_a)
  br label %end_clip

end_clip:
  call void @lml_canvas_reset_clip(ptr %canvas)
  br label %done

done:
  ret void
}

define internal void @draw_divider_shape(ptr %canvas, ptr %layout, ptr %pal, float %scale) nounwind {
  %lp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 3, i32 0
  %tp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 3, i32 1
  %rp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 3, i32 2
  %bp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 3, i32 3
  %l = load float, ptr %lp, align 4
  %t = load float, ptr %tp, align 4
  %r = load float, ptr %rp, align 4
  %b = load float, ptr %bp, align 4
  %ls = fmul float %l, %scale
  %ts = fmul float %t, %scale
  %rs = fmul float %r, %scale
  %bs = fmul float %b, %scale
  %rgb = call i32 @pal_rgb(ptr %pal, i32 4)
  %a = call float @pal_a(ptr %pal, i32 4)
  call void @lml_canvas_fill_rect(ptr %canvas, float %ls, float %ts, float %rs, float %bs, i32 %rgb, float %a)
  ret void
}

define internal ptr @layout_button_rect_ptr(ptr %layout, i32 %btn_idx) nounwind {
entry:
  %is0 = icmp eq i32 %btn_idx, 0
  br i1 %is0, label %b0, label %chk1
b0:
  %p0 = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 5
  ret ptr %p0
chk1:
  %is1 = icmp eq i32 %btn_idx, 1
  br i1 %is1, label %b1, label %b2
b1:
  %p1 = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 6
  ret ptr %p1
b2:
  %p2 = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 7
  ret ptr %p2
}

define internal void @draw_footer_shapes(ptr %canvas, ptr %layout, ptr %state, ptr %pal, float %scale) nounwind {
entry:
  %fi_p = alloca i32, align 4
  %bi_p = alloca i32, align 4
  %fgi_p = alloca i32, align 4
  %fk_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 13
  %fidx_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 14
  %fk = load i32, ptr %fk_p, align 4
  %fidx = load i32, ptr %fidx_p, align 4
  %fr_rgb = call i32 @pal_rgb(ptr %pal, i32 23)
  %fr_a = call float @pal_a(ptr %pal, i32 23)
  %brad = fmul float 4.0, %scale
  %frad = fmul float 5.5, %scale
  %fsw = fmul float 1.5, %scale
  br label %bloop

bloop:
  %i = phi i32 [ 0, %entry ], [ %i1, %bnext ]
  %brp = call ptr @layout_button_rect_ptr(ptr %layout, i32 %i)
  %lp = getelementptr %struct.RectF, ptr %brp, i64 0, i32 0
  %tp = getelementptr %struct.RectF, ptr %brp, i64 0, i32 1
  %rp = getelementptr %struct.RectF, ptr %brp, i64 0, i32 2
  %bp = getelementptr %struct.RectF, ptr %brp, i64 0, i32 3
  %bl = load float, ptr %lp, align 4
  %bt = load float, ptr %tp, align 4
  %br = load float, ptr %rp, align 4
  %bb = load float, ptr %bp, align 4

  call void @button_palette_indices(i32 %i, ptr %state, ptr %fi_p, ptr %bi_p, ptr %fgi_p)
  %fi = load i32, ptr %fi_p, align 4
  %bi = load i32, ptr %bi_p, align 4
  %fill_rgb = call i32 @pal_rgb(ptr %pal, i32 %fi)
  %fill_a = call float @pal_a(ptr %pal, i32 %fi)
  %brd_rgb = call i32 @pal_rgb(ptr %pal, i32 %bi)
  %brd_a = call float @pal_a(ptr %pal, i32 %bi)

  %il = fadd float %bl, 5.000000e-01
  %it = fadd float %bt, 5.000000e-01
  %ir = fsub float %br, 5.000000e-01
  %ib = fsub float %bb, 5.000000e-01
  %ils = fmul float %il, %scale
  %its = fmul float %it, %scale
  %irs = fmul float %ir, %scale
  %ibs = fmul float %ib, %scale
  call void @lml_canvas_fill_rrect(ptr %canvas, float %ils, float %its, float %irs, float %ibs, float %brad, i32 %fill_rgb, float %fill_a)
  call void @lml_canvas_stroke_rrect(ptr %canvas, float %ils, float %its, float %irs, float %ibs, float %brad, float %scale, i32 %brd_rgb, float %brd_a)

  %is_fk = icmp eq i32 %fk, 2
  %is_fi = icmp eq i32 %fidx, %i
  %is_foc = and i1 %is_fk, %is_fi
  br i1 %is_foc, label %draw_bfoc, label %bnext

draw_bfoc:
  %fl = fsub float %bl, 1.5
  %ft = fsub float %bt, 1.5
  %fr = fadd float %br, 1.5
  %fb = fadd float %bb, 1.5
  %fls = fmul float %fl, %scale
  %fts = fmul float %ft, %scale
  %frs = fmul float %fr, %scale
  %fbs = fmul float %fb, %scale
  call void @lml_canvas_stroke_rrect(ptr %canvas, float %fls, float %fts, float %frs, float %fbs, float %frad, float %fsw, i32 %fr_rgb, float %fr_a)
  br label %bnext

bnext:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, 3
  br i1 %more, label %bloop, label %done

done:
  ret void
}

define internal void @draw_window_border(ptr %canvas, ptr %layout, ptr %state, ptr %pal, float %scale) nounwind {
  %wp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 0
  %hp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 1
  %w = load float, ptr %wp, align 4
  %h = load float, ptr %hp, align 4
  %dwmp = getelementptr %struct.RenderState, ptr %state, i64 0, i32 15
  %dwm = load i32, ptr %dwmp, align 4
  %has_dwm = icmp ne i32 %dwm, 0
  %r_dwm = fmul float 7.5, %scale
  %rad = select i1 %has_dwm, float %r_dwm, float 0.0

  %rl = fmul float 5.000000e-01, %scale
  %rt = fmul float 5.000000e-01, %scale
  %rr0 = fsub float %w, 5.000000e-01
  %rb0 = fsub float %h, 5.000000e-01
  %rr = fmul float %rr0, %scale
  %rb = fmul float %rb0, %scale
  %rgb = call i32 @pal_rgb(ptr %pal, i32 1)
  %a = call float @pal_a(ptr %pal, i32 1)
  call void @lml_canvas_stroke_rrect(ptr %canvas, float %rl, float %rt, float %rr, float %rb, float %rad, float %scale, i32 %rgb, float %a)
  ret void
}

; ============================================================================
; Pass 2: ClearType Text Drawing
; ============================================================================

define internal void @draw_body_text(ptr %dc, ptr %fbody, ptr %layout, ptr %state, ptr %pal, float %scale) nounwind {
entry:
  %rc = alloca %struct.Rect, align 4
  %row = alloca %struct.RowLayout, align 4
  %val_buf = alloca [16 x i16], align 2

  %old_f = call ptr @SelectObject(ptr %dc, ptr %fbody)

  %ref_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 5
  %cnt_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 1
  %ref = load i32, ptr %ref_p, align 4
  %cnt = load i32, ptr %cnt_p, align 4
  %vp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2
  %muted_rgb = call i32 @pal_rgb(ptr %pal, i32 3)

  %is_ref = icmp ne i32 %ref, 0
  br i1 %is_ref, label %draw_ref, label %chk_empty

draw_ref:
  call void @to_win32_rect(ptr %vp, float %scale, ptr %rc)
  call void @draw_text_line(ptr %dc, ptr @w_refreshing, i32 22, ptr %rc, i32 %muted_rgb, i32 2085)
  br label %restore_font

chk_empty:
  %is_empty = icmp sle i32 %cnt, 0
  br i1 %is_empty, label %draw_empty, label %draw_rows

draw_empty:
  call void @to_win32_rect(ptr %vp, float %scale, ptr %rc)
  call void @draw_text_centered_wrap(ptr %dc, ptr @w_no_monitors, i32 29, ptr %rc, i32 %muted_rgb)
  br label %restore_font

draw_rows:
  %saved = call i32 @SaveDC(ptr %dc)
  %lwp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 0
  %vtp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2, i32 1
  %vbp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2, i32 3
  %lw = load float, ptr %lwp, align 4
  %vt = load float, ptr %vtp, align 4
  %vb = load float, ptr %vbp, align 4
  %vts = fmul float %vt, %scale
  %lws = fmul float %lw, %scale
  %vbs = fmul float %vb, %scale
  %ct = call i32 @lml_floor_f32_to_i32_saturating(float %vts)
  %cr = call i32 @lml_ceil_f32_to_i32_saturating(float %lws)
  %cb = call i32 @lml_ceil_f32_to_i32_saturating(float %vbs)
  %icr = call i32 @IntersectClipRect(ptr %dc, i32 0, i32 %ct, i32 %cr, i32 %cb)

  %mons_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 0
  %scr_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 8
  %mons = load ptr, ptr %mons_p, align 8
  %scroll = load float, ptr %scr_p, align 4
  %fg_rgb = call i32 @pal_rgb(ptr %pal, i32 2)
  br label %rloop

rloop:
  %i = phi i32 [ 0, %draw_rows ], [ %i1, %rnext ]
  call void @layout_row(ptr %layout, i32 %i, float %scroll, ptr %row)
  %rtp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 0, i32 1
  %rbp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 0, i32 3
  %rt = load float, ptr %rtp, align 4
  %rb = load float, ptr %rbp, align 4
  %above = fcmp olt float %rb, %vt
  br i1 %above, label %rnext, label %chk_below

chk_below:
  %below = fcmp ogt float %rt, %vb
  br i1 %below, label %end_rows, label %paint_row

paint_row:
  %i64 = zext i32 %i to i64
  %nm_p = getelementptr %struct.MonitorItem, ptr %mons, i64 %i64, i32 1, i64 0
  %nm_len = call i32 @lml_wstr_len(ptr %nm_p)
  %tr = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 1
  call void @to_win32_rect(ptr %tr, float %scale, ptr %rc)
  call void @draw_text_line(ptr %dc, ptr %nm_p, i32 %nm_len, ptr %rc, i32 %fg_rgb, i32 34852)

  %brp = getelementptr %struct.MonitorItem, ptr %mons, i64 %i64, i32 2
  %br = load i32, ptr %brp, align 4
  %vlen = call i32 @lml_wstr_format_u32_dec(ptr %val_buf, i32 16, i32 %br)
  %vr = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 7
  call void @to_win32_rect(ptr %vr, float %scale, ptr %rc)
  call void @draw_text_line(ptr %dc, ptr %val_buf, i32 %vlen, ptr %rc, i32 %fg_rgb, i32 2086)
  br label %rnext

rnext:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %rloop, label %end_rows

end_rows:
  %rdc = call i32 @RestoreDC(ptr %dc, i32 %saved)
  br label %restore_font

restore_font:
  %rf = call ptr @SelectObject(ptr %dc, ptr %old_f)
  ret void
}

define internal void @draw_footer_text(ptr %dc, ptr %fst, ptr %ficon, ptr %layout, ptr %state, ptr %pal, float %scale) nounwind {
entry:
  %rc = alloca %struct.Rect, align 4
  %grf = alloca %struct.RectF, align 4
  %fi_p = alloca i32, align 4
  %bi_p = alloca i32, align 4
  %fgi_p = alloca i32, align 4
  %glyph = alloca [2 x i16], align 2

  ; Optional status/error text on left of footer
  %stp = getelementptr %struct.RenderState, ptr %state, i64 0, i32 7
  %st_str = load ptr, ptr %stp, align 8
  %has_p = icmp ne ptr %st_str, null
  br i1 %has_p, label %chk_st_len, label %draw_icons

chk_st_len:
  %st_len = call i32 @lml_wstr_len(ptr %st_str)
  %has_st = icmp sgt i32 %st_len, 0
  br i1 %has_st, label %draw_st, label %draw_icons

draw_st:
  %old_sf = call ptr @SelectObject(ptr %dc, ptr %fst)
  %strc = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 4
  call void @to_win32_rect(ptr %strc, float %scale, ptr %rc)
  %err_rgb = call i32 @pal_rgb(ptr %pal, i32 6)
  call void @draw_text_line(ptr %dc, ptr %st_str, i32 %st_len, ptr %rc, i32 %err_rgb, i32 34852)
  %rsf = call ptr @SelectObject(ptr %dc, ptr %old_sf)
  br label %draw_icons

draw_icons:
  %old_if = call ptr @SelectObject(ptr %dc, ptr %ficon)
  %wbg_rgb = call i32 @pal_rgb(ptr %pal, i32 0)
  %dmp = getelementptr %struct.RenderState, ptr %state, i64 0, i32 2
  %dm = load i32, ptr %dmp, align 4
  %is_dark = icmp ne i32 %dm, 0
  %theme_g = select i1 %is_dark, i16 59142, i16 59144 ; 0xE706 sun vs 0xE708 moon
  %gp1 = getelementptr [2 x i16], ptr %glyph, i64 0, i64 1
  store i16 0, ptr %gp1, align 2
  br label %iloop

iloop:
  %i = phi i32 [ 0, %draw_icons ], [ %i1, %iloop ]
  %brp = call ptr @layout_button_rect_ptr(ptr %layout, i32 %i)
  call void @button_palette_indices(i32 %i, ptr %state, ptr %fi_p, ptr %bi_p, ptr %fgi_p)
  %fi = load i32, ptr %fi_p, align 4
  %fgi = load i32, ptr %fgi_p, align 4
  %fill_rgb = call i32 @pal_rgb(ptr %pal, i32 %fi)
  %fill_a = call float @pal_a(ptr %pal, i32 %fi)
  %fg_rgb = call i32 @pal_rgb(ptr %pal, i32 %fgi)
  %fg_a = call float @pal_a(ptr %pal, i32 %fgi)

  %eff_bg = call i32 @lml_color_over(i32 %fill_rgb, float %fill_a, i32 %wbg_rgb)
  %eff_fg = call i32 @lml_color_over(i32 %fg_rgb, float %fg_a, i32 %eff_bg)

  ; Pick glyph and optical nudge (offset_x=1.0 for all; offset_y=0.0 for theme, 1.0 for sync & refresh)
  %is0 = icmp eq i32 %i, 0
  %is1 = icmp eq i32 %i, 1
  %g12 = select i1 %is1, i16 %theme_g, i16 59180 ; 0xE72C refresh
  %g = select i1 %is0, i16 59163, i16 %g12       ; 0xE71B sync
  store i16 %g, ptr %glyph, align 2
  %oy = select i1 %is1, float 0.0, float 1.0

  %lp = getelementptr %struct.RectF, ptr %brp, i64 0, i32 0
  %tp = getelementptr %struct.RectF, ptr %brp, i64 0, i32 1
  %rp = getelementptr %struct.RectF, ptr %brp, i64 0, i32 2
  %bp = getelementptr %struct.RectF, ptr %brp, i64 0, i32 3
  %bl = load float, ptr %lp, align 4
  %bt = load float, ptr %tp, align 4
  %br = load float, ptr %rp, align 4
  %bb = load float, ptr %bp, align 4
  %gl = fadd float %bl, 1.0
  %gt = fadd float %bt, %oy
  %gr = fadd float %br, 1.0
  %gb = fadd float %bb, %oy
  %glp = getelementptr %struct.RectF, ptr %grf, i64 0, i32 0
  %gtp = getelementptr %struct.RectF, ptr %grf, i64 0, i32 1
  %grp = getelementptr %struct.RectF, ptr %grf, i64 0, i32 2
  %gbp = getelementptr %struct.RectF, ptr %grf, i64 0, i32 3
  store float %gl, ptr %glp, align 4
  store float %gt, ptr %gtp, align 4
  store float %gr, ptr %grp, align 4
  store float %gb, ptr %gbp, align 4
  call void @to_win32_rect(ptr %grf, float %scale, ptr %rc)
  call void @draw_text_line(ptr %dc, ptr %glyph, i32 1, ptr %rc, i32 %eff_fg, i32 2085)

  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, 3
  br i1 %more, label %iloop, label %end_icons

end_icons:
  %rif = call ptr @SelectObject(ptr %dc, ptr %old_if)
  ret void
}

; ============================================================================
; Public Renderer Entry Points
; ============================================================================

define dso_local void @render_destroy() nounwind {
  call void @lml_dib_destroy(ptr @g_dib)
  call void @lml_font_cache_destroy(ptr @g_font_cache)
  ret void
}

define dso_local void @render_resize(i32 %w_in, i32 %h_in) nounwind {
entry:
  %w = call i32 @lml_iclamp(i32 %w_in, i32 1, i32 10000)
  %h = call i32 @lml_iclamp(i32 %h_in, i32 1, i32 10000)
  %cwp = getelementptr %struct.LmlDib, ptr @g_dib, i64 0, i32 4
  %chp = getelementptr %struct.LmlDib, ptr @g_dib, i64 0, i32 5
  %cw = load i32, ptr %cwp, align 4
  %ch = load i32, ptr %chp, align 4
  %diff1 = icmp ne i32 %cw, %w
  %diff2 = icmp ne i32 %ch, %h
  %diff = or i1 %diff1, %diff2
  br i1 %diff, label %drop, label %done
drop:
  call void @lml_dib_destroy(ptr @g_dib)
  br label %done
done:
  ret void
}

define dso_local void @render_paint(ptr %target_hdc, i32 %w_in, i32 %h_in, float %dpi, ptr %layout, ptr %state) nounwind {
entry:
  %canvas = alloca %struct.LmlCanvas, align 8

  %w = call i32 @lml_iclamp(i32 %w_in, i32 1, i32 10000)
  %h = call i32 @lml_iclamp(i32 %h_in, i32 1, i32 10000)
  %sc0 = fdiv float %dpi, 9.600000e+01
  %scale = call float @lml_fmax(float %sc0, float 1.0)
  %dpi0 = call i32 @lml_round_f32_to_i32_saturating(float %dpi)
  %dpi_key = call i32 @lml_iclamp(i32 %dpi0, i32 96, i32 384)

  %ok_dib = call i32 @lml_dib_ensure(ptr @g_dib, i32 %w, i32 %h, i32 0)
  %has_dib = icmp ne i32 %ok_dib, 0
  br i1 %has_dib, label %paint, label %done

paint:
  %dcp = getelementptr %struct.LmlDib, ptr @g_dib, i64 0, i32 0
  %dc = load ptr, ptr %dcp, align 8
  %fbody = call ptr @lml_font_cache_borrow(ptr @g_font_cache, ptr %dc, i32 %dpi_key, ptr @g_font_specs, i32 3, i32 0)
  %fstatus = call ptr @lml_font_cache_borrow(ptr @g_font_cache, ptr %dc, i32 %dpi_key, ptr @g_font_specs, i32 3, i32 1)
  %ficon = call ptr @lml_font_cache_borrow(ptr @g_font_cache, ptr %dc, i32 %dpi_key, ptr @g_font_specs, i32 3, i32 2)

  %dmp = getelementptr %struct.RenderState, ptr %state, i64 0, i32 2
  %accp = getelementptr %struct.RenderState, ptr %state, i64 0, i32 3
  %dm0 = load i32, ptr %dmp, align 4
  %dm_b = icmp ne i32 %dm0, 0
  %dm = zext i1 %dm_b to i32
  %acc = load i32, ptr %accp, align 4
  %pv = load i32, ptr @g_pal_valid, align 4
  %pd = load i32, ptr @g_pal_dark, align 4
  %pa = load i32, ptr @g_pal_accent, align 4
  %hit1 = icmp ne i32 %pv, 0
  %hit2 = icmp eq i32 %pd, %dm
  %hit3 = icmp eq i32 %pa, %acc
  %hit12 = and i1 %hit1, %hit2
  %pal_hit = and i1 %hit12, %hit3
  br i1 %pal_hit, label %draw_passes, label %rebuild_pal

rebuild_pal:
  call void @palette_build(ptr @g_pal_cache, i32 %dm, i32 %acc)
  store i32 1, ptr @g_pal_valid, align 4
  store i32 %dm, ptr @g_pal_dark, align 4
  store i32 %acc, ptr @g_pal_accent, align 4
  br label %draw_passes

draw_passes:
  ; Pass 1: SDF antialiased shapes (lml_dib_begin_canvas flushes GDI internally)
  call void @lml_dib_begin_canvas(ptr @g_dib, ptr %canvas, i32 %w, i32 %h)
  %wbg = call i32 @pal_rgb(ptr @g_pal_cache, i32 0)
  call void @lml_canvas_clear(ptr %canvas, i32 %wbg)
  call void @draw_body_shapes(ptr %canvas, ptr %layout, ptr %state, ptr @g_pal_cache, float %scale)
  call void @draw_divider_shape(ptr %canvas, ptr %layout, ptr @g_pal_cache, float %scale)
  call void @draw_footer_shapes(ptr %canvas, ptr %layout, ptr %state, ptr @g_pal_cache, float %scale)
  call void @draw_window_border(ptr %canvas, ptr %layout, ptr %state, ptr @g_pal_cache, float %scale)

  ; Pass 2: ClearType text via GDI DrawTextW
  %bk = call i32 @SetBkMode(ptr %dc, i32 1) ; TRANSPARENT
  call void @draw_body_text(ptr %dc, ptr %fbody, ptr %layout, ptr %state, ptr @g_pal_cache, float %scale)
  call void @draw_footer_text(ptr %dc, ptr %fstatus, ptr %ficon, ptr %layout, ptr %state, ptr @g_pal_cache, float %scale)

  ; Single flicker-free BitBlt to window DC
  %blt = call i32 @lml_dib_present(ptr @g_dib, ptr %target_hdc, i32 %w, i32 %h)
  br label %done

done:
  ret void
}


