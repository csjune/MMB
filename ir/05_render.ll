; 05_render.ll -- Pure Win32 GDI renderer for the brightness popup.
; Analytical SDF antialiasing into a 32-bit top-down DIB section + native
; ClearType DrawTextW + single flicker-free BitBlt. Zero Direct2D/D3D/DXGI.

target datalayout = "e-m:w-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-pc-windows-msvc"

; ============================================================================
; Shared types (must match 01_runtime.ll / 02_state_layout.ll)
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

; Passed from 06_popup.ll into render_paint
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

; Software pixel canvas
; 0: pixels (u32*), 1: width, 2: height, 3: clip_l, 4: clip_t, 5: clip_r, 6: clip_b
%struct.Canvas = type { ptr, i32, i32, i32, i32, i32, i32 }

; ============================================================================
; External declarations
; ============================================================================

declare float @llvm.sqrt.f32(float)
declare float @llvm.fabs.f32(float)
declare float @mmb_fmin(float, float)
declare float @mmb_fmax(float, float)
declare float @mmb_fclamp(float, float, float)
declare i32 @mmb_iclamp(i32, i32, i32)
declare i32 @mmb_floor_i32(float)
declare i32 @mmb_ceil_i32(float)
declare i32 @mmb_round_i32(float)
declare ptr @memset(ptr, i32, i64)
declare i32 @wstr_len(ptr)
declare i32 @wstr_copy(ptr, i32, ptr)
declare i32 @wstr_from_u32(ptr, i32, i32)

declare void @layout_row(ptr, i32, float, ptr)
declare i32 @layout_scrollbar(ptr, float, ptr)
declare float @layout_slider_x(i32, float, float)

declare dllimport ptr @CreateCompatibleDC(ptr)
declare dllimport i32 @DeleteDC(ptr)
declare dllimport ptr @CreateDIBSection(ptr, ptr, i32, ptr, ptr, i32)
declare dllimport ptr @SelectObject(ptr, ptr)
declare dllimport i32 @DeleteObject(ptr)
declare dllimport i32 @BitBlt(ptr, i32, i32, i32, i32, ptr, i32, i32, i32)
declare dllimport ptr @CreateFontW(i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, ptr)
declare dllimport i32 @EnumFontFamiliesExW(ptr, ptr, ptr, i64, i32)
declare dllimport i32 @GdiFlush()
declare dllimport i32 @SetBkMode(ptr, i32)
declare dllimport i32 @SetTextColor(ptr, i32)
declare dllimport i32 @SaveDC(ptr)
declare dllimport i32 @RestoreDC(ptr, i32)
declare dllimport i32 @IntersectClipRect(ptr, i32, i32, i32, i32)
declare dllimport i32 @DrawTextW(ptr, ptr, i32, ptr, i32)

; ============================================================================
; Globals & UTF-16 constants
; ============================================================================

; Lazy DIB surface (dropped when popup closes -> zero idle pixel memory)
@g_dib_dc = internal global ptr null, align 8
@g_dib_bmp = internal global ptr null, align 8
@g_dib_old = internal global ptr null, align 8
@g_dib_bits = internal global ptr null, align 8
@g_dib_w = internal global i32 0, align 4
@g_dib_h = internal global i32 0, align 4

; Lazy GDI fonts (dropped when popup closes)
@g_font_dpi = internal global i32 0, align 4
@g_font_body = internal global ptr null, align 8
@g_font_status = internal global ptr null, align 8
@g_font_icon = internal global ptr null, align 8

; One-time icon font check
@g_icon_font_checked = internal global i32 0, align 4
@g_icon_font_fluent = internal global i32 0, align 4

@w_segoe_ui = private unnamed_addr constant [9 x i16] [i16 83, i16 101, i16 103, i16 111, i16 101, i16 32, i16 85, i16 73, i16 0], align 2 ; "Segoe UI"
@w_fluent_icons = private unnamed_addr constant [19 x i16] [i16 83, i16 101, i16 103, i16 111, i16 101, i16 32, i16 70, i16 108, i16 117, i16 101, i16 110, i16 116, i16 32, i16 73, i16 99, i16 111, i16 110, i16 115, i16 0], align 2 ; "Segoe Fluent Icons"
@w_mdl2_icons = private unnamed_addr constant [18 x i16] [i16 83, i16 101, i16 103, i16 111, i16 101, i16 32, i16 77, i16 68, i16 76, i16 50, i16 32, i16 65, i16 115, i16 115, i16 101, i16 116, i16 115, i16 0], align 2 ; "Segoe MDL2 Assets"
@w_refreshing = private unnamed_addr constant [23 x i16] [i16 82, i16 101, i16 102, i16 114, i16 101, i16 115, i16 104, i16 105, i16 110, i16 103, i16 32, i16 109, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 115, i16 46, i16 46, i16 46, i16 0], align 2 ; "Refreshing monitors..."
@w_no_monitors = private unnamed_addr constant [30 x i16] [i16 78, i16 111, i16 32, i16 97, i16 100, i16 106, i16 117, i16 115, i16 116, i16 97, i16 98, i16 108, i16 101, i16 32, i16 109, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 115, i16 32, i16 102, i16 111, i16 117, i16 110, i16 100, i16 46, i16 0], align 2 ; "No adjustable monitors found."

@g_ticks = private unnamed_addr constant [5 x i32] [i32 0, i32 25, i32 50, i32 75, i32 100], align 4

; ============================================================================
; Color math & SDF primitives (exported helpers for unit tests)
; ============================================================================

define dso_local i32 @render_color_to_colorref(i32 %rgb) minsize optsize {
  %r = lshr i32 %rgb, 16
  %r8 = and i32 %r, 255
  %g = lshr i32 %rgb, 8
  %g8 = and i32 %g, 255
  %b8 = and i32 %rgb, 255
  %bs = shl i32 %b8, 16
  %gs = shl i32 %g8, 8
  %bg = or i32 %bs, %gs
  %res = or i32 %bg, %r8
  ret i32 %res
}

define internal i32 @color_scaled(i32 %rgb, float %factor) minsize optsize {
  %r0 = lshr i32 %rgb, 16
  %r8 = and i32 %r0, 255
  %g0 = lshr i32 %rgb, 8
  %g8 = and i32 %g0, 255
  %b8 = and i32 %rgb, 255

  %rf = sitofp i32 %r8 to float
  %gf = sitofp i32 %g8 to float
  %bf = sitofp i32 %b8 to float
  %rm = fmul float %rf, %factor
  %gm = fmul float %gf, %factor
  %bm = fmul float %bf, %factor
  %ri0 = call i32 @mmb_round_i32(float %rm)
  %gi0 = call i32 @mmb_round_i32(float %gm)
  %bi0 = call i32 @mmb_round_i32(float %bm)
  %ri = call i32 @mmb_iclamp(i32 %ri0, i32 0, i32 255)
  %gi = call i32 @mmb_iclamp(i32 %gi0, i32 0, i32 255)
  %bi = call i32 @mmb_iclamp(i32 %bi0, i32 0, i32 255)

  %rs = shl i32 %ri, 16
  %gs = shl i32 %gi, 8
  %rg = or i32 %rs, %gs
  %res = or i32 %rg, %bi
  ret i32 %res
}

define internal i32 @color_over_opaque(i32 %fg_rgb, float %fg_a, i32 %bg_rgb) minsize optsize {
  %a = call float @mmb_fclamp(float %fg_a, float 0.0, float 1.0)
  %inv = fsub float 1.0, %a

  %fr0 = lshr i32 %fg_rgb, 16
  %fr = and i32 %fr0, 255
  %fg0 = lshr i32 %fg_rgb, 8
  %fg = and i32 %fg0, 255
  %fb = and i32 %fg_rgb, 255

  %br0 = lshr i32 %bg_rgb, 16
  %br = and i32 %br0, 255
  %bg0 = lshr i32 %bg_rgb, 8
  %bg = and i32 %bg0, 255
  %bb = and i32 %bg_rgb, 255

  %frf = sitofp i32 %fr to float
  %fgf = sitofp i32 %fg to float
  %fbf = sitofp i32 %fb to float
  %brf = sitofp i32 %br to float
  %bgf = sitofp i32 %bg to float
  %bbf = sitofp i32 %bb to float

  %r1 = fmul float %frf, %a
  %r2 = fmul float %brf, %inv
  %r3 = fadd float %r1, %r2
  %r4 = fadd float %r3, 5.000000e-01
  %ri0 = fptosi float %r4 to i32
  %ri = call i32 @mmb_iclamp(i32 %ri0, i32 0, i32 255)

  %g1 = fmul float %fgf, %a
  %g2 = fmul float %bgf, %inv
  %g3 = fadd float %g1, %g2
  %g4 = fadd float %g3, 5.000000e-01
  %gi0 = fptosi float %g4 to i32
  %gi = call i32 @mmb_iclamp(i32 %gi0, i32 0, i32 255)

  %b1 = fmul float %fbf, %a
  %b2 = fmul float %bbf, %inv
  %b3 = fadd float %b1, %b2
  %b4 = fadd float %b3, 5.000000e-01
  %bi0 = fptosi float %b4 to i32
  %bi = call i32 @mmb_iclamp(i32 %bi0, i32 0, i32 255)

  %rs = shl i32 %ri, 16
  %gs = shl i32 %gi, 8
  %rg = or i32 %rs, %gs
  %res = or i32 %rg, %bi
  ret i32 %res
}

define dso_local i32 @render_blend_pixel(i32 %dst, i32 %rgb, float %col_a, float %cov) minsize optsize {
entry:
  %a0 = fmul float %col_a, %cov
  %a = call float @mmb_fclamp(float %a0, float 0.0, float 1.0)
  %z = fcmp ole float %a, 0.0
  br i1 %z, label %ret_dst, label %chk_full
ret_dst:
  ret i32 %dst
chk_full:
  %full = fcmp oge float %a, 0x3FEFF7CEE0000000 ; 0.999
  br i1 %full, label %ret_opaque, label %blend
ret_opaque:
  %op = or i32 %rgb, -16777216 ; 0xFF000000
  ret i32 %op
blend:
  %inv = fsub float 1.0, %a

  %sr0 = lshr i32 %rgb, 16
  %sr = and i32 %sr0, 255
  %sg0 = lshr i32 %rgb, 8
  %sg = and i32 %sg0, 255
  %sb = and i32 %rgb, 255

  %dr0 = lshr i32 %dst, 16
  %dr = and i32 %dr0, 255
  %dg0 = lshr i32 %dst, 8
  %dg = and i32 %dg0, 255
  %db = and i32 %dst, 255

  %srf = sitofp i32 %sr to float
  %sgf = sitofp i32 %sg to float
  %sbf = sitofp i32 %sb to float
  %drf = sitofp i32 %dr to float
  %dgf = sitofp i32 %dg to float
  %dbf = sitofp i32 %db to float

  %r1 = fmul float %srf, %a
  %r2 = fmul float %drf, %inv
  %r3 = fadd float %r1, %r2
  %r4 = fadd float %r3, 5.000000e-01
  %ri0 = fptosi float %r4 to i32
  %ri = call i32 @mmb_iclamp(i32 %ri0, i32 0, i32 255)

  %g1 = fmul float %sgf, %a
  %g2 = fmul float %dgf, %inv
  %g3 = fadd float %g1, %g2
  %g4 = fadd float %g3, 5.000000e-01
  %gi0 = fptosi float %g4 to i32
  %gi = call i32 @mmb_iclamp(i32 %gi0, i32 0, i32 255)

  %b1 = fmul float %sbf, %a
  %b2 = fmul float %dbf, %inv
  %b3 = fadd float %b1, %b2
  %b4 = fadd float %b3, 5.000000e-01
  %bi0 = fptosi float %b4 to i32
  %bi = call i32 @mmb_iclamp(i32 %bi0, i32 0, i32 255)

  %rs = shl i32 %ri, 16
  %gs = shl i32 %gi, 8
  %rg = or i32 %rs, %gs
  %rgb_out = or i32 %rg, %bi
  %out = or i32 %rgb_out, -16777216
  ret i32 %out
}

define dso_local float @render_rounded_box_sdf(float %dx, float %dy, float %radius) minsize optsize {
entry:
  %px = fcmp ogt float %dx, 0.0
  %py = fcmp ogt float %dy, 0.0
  %corner = and i1 %px, %py
  br i1 %corner, label %do_corner, label %do_edge
do_corner:
  %dx2 = fmul float %dx, %dx
  %dy2 = fmul float %dy, %dy
  %sum = fadd float %dx2, %dy2
  %len = call float @llvm.sqrt.f32(float %sum)
  %r1 = fsub float %len, %radius
  ret float %r1
do_edge:
  %m = call float @mmb_fmax(float %dx, float %dy)
  %r2 = fsub float %m, %radius
  ret float %r2
}

; CRT-free sRGB channel linearization using sqrtss (no powf)
define internal float @srgb_linear(i32 %c) minsize optsize {
entry:
  %cf = sitofp i32 %c to float
  %s = fdiv float %cf, 2.550000e+02
  %low = fcmp ole float %s, 0x3FA41C8220000000 ; 0.03928
  br i1 %low, label %lin, label %pow_approx
lin:
  %r1 = fdiv float %s, 0x4029D70A40000000 ; 12.92
  ret float %r1
pow_approx:
  %s1 = fadd float %s, 0x3FAC28F5C0000000 ; 0.055
  %x = fdiv float %s1, 0x3FF0E147A0000000 ; 1.055
  %x2 = fmul float %x, %x
  %xh = call float @llvm.sqrt.f32(float %x)
  %xq = call float @llvm.sqrt.f32(float %xh)
  %t1 = fmul float %xq, 0x3FD99999A0000000 ; 0.4
  %t2 = fmul float %xh, 0x3FE3333340000000 ; 0.6
  %t = fadd float %t1, %t2
  %r2 = fmul float %x2, %t
  ret float %r2
}

define internal float @relative_luminance(i32 %rgb) minsize optsize {
  %r0 = lshr i32 %rgb, 16
  %r = and i32 %r0, 255
  %g0 = lshr i32 %rgb, 8
  %g = and i32 %g0, 255
  %b = and i32 %rgb, 255
  %rl = call float @srgb_linear(i32 %r)
  %gl = call float @srgb_linear(i32 %g)
  %bl = call float @srgb_linear(i32 %b)
  %wr = fmul float %rl, 0x3FCB367A00000000 ; 0.2126
  %wg = fmul float %gl, 0x3FE6E2EB20000000 ; 0.7152
  %wb = fmul float %bl, 0x3FB27BB300000000 ; 0.0722
  %rg = fadd float %wr, %wg
  %res = fadd float %rg, %wb
  ret float %res
}

; ============================================================================
; Palette construction
; ============================================================================

define internal void @pal_set(ptr %pal, i32 %idx, i32 %rgb, float %a) minsize optsize {
  %i64 = zext i32 %idx to i64
  %cp = getelementptr %struct.Palette, ptr %pal, i64 0, i32 0, i64 %i64, i32 0
  %ap = getelementptr %struct.Palette, ptr %pal, i64 0, i32 0, i64 %i64, i32 1
  store i32 %rgb, ptr %cp, align 4
  store float %a, ptr %ap, align 4
  ret void
}

define internal i32 @pal_rgb(ptr %pal, i32 %idx) minsize optsize {
  %i64 = zext i32 %idx to i64
  %cp = getelementptr %struct.Palette, ptr %pal, i64 0, i32 0, i64 %i64, i32 0
  %v = load i32, ptr %cp, align 4
  ret i32 %v
}

define internal float @pal_a(ptr %pal, i32 %idx) minsize optsize {
  %i64 = zext i32 %idx to i64
  %ap = getelementptr %struct.Palette, ptr %pal, i64 0, i32 0, i64 %i64, i32 1
  %v = load float, ptr %ap, align 4
  ret float %v
}

define internal void @palette_build(ptr %pal, i32 %dark_mode, i32 %accent_rgb) minsize optsize {
entry:
  %is_dark = icmp ne i32 %dark_mode, 0
  %hf = select i1 %is_dark, float 0x3FED70A3E0000000, float 0x3FECCCCCC0000000 ; 0.92 vs 0.90
  %pf = select i1 %is_dark, float 0x3FEA3D70A0000000, float 0x3FE99999A0000000 ; 0.82 vs 0.80
  %acc_h = call i32 @color_scaled(i32 %accent_rgb, float %hf)
  %acc_p = call i32 @color_scaled(i32 %accent_rgb, float %pf)
  %lum = call float @relative_luminance(i32 %accent_rgb)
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
; Software SDF Canvas
; ============================================================================

define internal void @canvas_init(ptr %c, ptr %pixels, i32 %w, i32 %h) minsize optsize {
  %p0 = getelementptr %struct.Canvas, ptr %c, i64 0, i32 0
  %p1 = getelementptr %struct.Canvas, ptr %c, i64 0, i32 1
  %p2 = getelementptr %struct.Canvas, ptr %c, i64 0, i32 2
  %p3 = getelementptr %struct.Canvas, ptr %c, i64 0, i32 3
  %p4 = getelementptr %struct.Canvas, ptr %c, i64 0, i32 4
  %p5 = getelementptr %struct.Canvas, ptr %c, i64 0, i32 5
  %p6 = getelementptr %struct.Canvas, ptr %c, i64 0, i32 6
  store ptr %pixels, ptr %p0, align 8
  store i32 %w, ptr %p1, align 4
  store i32 %h, ptr %p2, align 4
  store i32 0, ptr %p3, align 4
  store i32 0, ptr %p4, align 4
  store i32 %w, ptr %p5, align 4
  store i32 %h, ptr %p6, align 4
  ret void
}

define internal void @canvas_set_clip(ptr %c, i32 %l, i32 %t, i32 %r, i32 %b) minsize optsize {
  %wp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 1
  %hp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 2
  %w = load i32, ptr %wp, align 4
  %h = load i32, ptr %hp, align 4
  %cl = call i32 @mmb_iclamp(i32 %l, i32 0, i32 %w)
  %ct = call i32 @mmb_iclamp(i32 %t, i32 0, i32 %h)
  %cr = call i32 @mmb_iclamp(i32 %r, i32 0, i32 %w)
  %cb = call i32 @mmb_iclamp(i32 %b, i32 0, i32 %h)
  %p3 = getelementptr %struct.Canvas, ptr %c, i64 0, i32 3
  %p4 = getelementptr %struct.Canvas, ptr %c, i64 0, i32 4
  %p5 = getelementptr %struct.Canvas, ptr %c, i64 0, i32 5
  %p6 = getelementptr %struct.Canvas, ptr %c, i64 0, i32 6
  store i32 %cl, ptr %p3, align 4
  store i32 %ct, ptr %p4, align 4
  store i32 %cr, ptr %p5, align 4
  store i32 %cb, ptr %p6, align 4
  ret void
}

define internal void @canvas_reset_clip(ptr %c) minsize optsize {
  %wp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 1
  %hp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 2
  %w = load i32, ptr %wp, align 4
  %h = load i32, ptr %hp, align 4
  call void @canvas_set_clip(ptr %c, i32 0, i32 0, i32 %w, i32 %h)
  ret void
}

define internal void @canvas_clear(ptr %c, i32 %rgb) minsize optsize {
entry:
  %pp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 0
  %wp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 1
  %hp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 2
  %pix = load ptr, ptr %pp, align 8
  %w = load i32, ptr %wp, align 4
  %h = load i32, ptr %hp, align 4
  %w64 = zext i32 %w to i64
  %h64 = zext i32 %h to i64
  %n = mul i64 %w64, %h64
  %packed = or i32 %rgb, -16777216
  %empty = icmp eq i64 %n, 0
  br i1 %empty, label %done, label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %i1, %loop ]
  %el = getelementptr i32, ptr %pix, i64 %i
  store i32 %packed, ptr %el, align 4
  %i1 = add nuw i64 %i, 1
  %more = icmp ult i64 %i1, %n
  br i1 %more, label %loop, label %done
done:
  ret void
}

define internal void @canvas_fill_rect(ptr %c, float %rl, float %rt, float %rr, float %rb, i32 %rgb, float %col_a) minsize optsize {
entry:
  %rw = fsub float %rr, %rl
  %rh = fsub float %rb, %rt
  %bad1 = fcmp ole float %rw, 0.0
  %bad2 = fcmp ole float %rh, 0.0
  %bad3 = fcmp ole float %col_a, 0.0
  %b12 = or i1 %bad1, %bad2
  %bad = or i1 %b12, %bad3
  br i1 %bad, label %done, label %bounds

bounds:
  %clp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 3
  %ctp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 4
  %crp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 5
  %cbp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 6
  %cl = load i32, ptr %clp, align 4
  %ct = load i32, ptr %ctp, align 4
  %cr = load i32, ptr %crp, align 4
  %cb = load i32, ptr %cbp, align 4

  %fx0 = call i32 @mmb_floor_i32(float %rl)
  %fy0 = call i32 @mmb_floor_i32(float %rt)
  %fx1 = call i32 @mmb_ceil_i32(float %rr)
  %fy1 = call i32 @mmb_ceil_i32(float %rb)
  %x0 = call i32 @mmb_iclamp(i32 %fx0, i32 %cl, i32 %cr)
  %y0 = call i32 @mmb_iclamp(i32 %fy0, i32 %ct, i32 %cb)
  %x1 = call i32 @mmb_iclamp(i32 %fx1, i32 %cl, i32 %cr)
  %y1 = call i32 @mmb_iclamp(i32 %fy1, i32 %ct, i32 %cb)
  %okx = icmp slt i32 %x0, %x1
  %oky = icmp slt i32 %y0, %y1
  %ok = and i1 %okx, %oky
  br i1 %ok, label %prep, label %done

prep:
  %pp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 0
  %wp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 1
  %pix = load ptr, ptr %pp, align 8
  %w = load i32, ptr %wp, align 4
  %w64 = zext i32 %w to i64
  br label %yloop

yloop:
  %y = phi i32 [ %y0, %prep ], [ %y_next, %ynext ]
  %yf = sitofp i32 %y to float
  %yf1 = fadd float %yf, 1.0
  %ymin = call float @mmb_fmin(float %yf1, float %rb)
  %ymax = call float @mmb_fmax(float %yf, float %rt)
  %cy0 = fsub float %ymin, %ymax
  %cy = call float @mmb_fclamp(float %cy0, float 0.0, float 1.0)
  %y64 = zext i32 %y to i64
  %row_off = mul i64 %y64, %w64
  br label %xloop

xloop:
  %x = phi i32 [ %x0, %yloop ], [ %x_next, %xloop ]
  %xf = sitofp i32 %x to float
  %xf1 = fadd float %xf, 1.0
  %xmin = call float @mmb_fmin(float %xf1, float %rr)
  %xmax = call float @mmb_fmax(float %xf, float %rl)
  %cx0 = fsub float %xmin, %xmax
  %cx = call float @mmb_fclamp(float %cx0, float 0.0, float 1.0)
  %cov = fmul float %cx, %cy
  %x64 = zext i32 %x to i64
  %idx = add i64 %row_off, %x64
  %el = getelementptr i32, ptr %pix, i64 %idx
  %dst = load i32, ptr %el, align 4
  %bl = call i32 @render_blend_pixel(i32 %dst, i32 %rgb, float %col_a, float %cov)
  store i32 %bl, ptr %el, align 4
  %x_next = add i32 %x, 1
  %xmore = icmp slt i32 %x_next, %x1
  br i1 %xmore, label %xloop, label %ynext

ynext:
  %y_next = add i32 %y, 1
  %ymore = icmp slt i32 %y_next, %y1
  br i1 %ymore, label %yloop, label %done

done:
  ret void
}

define dso_local void @canvas_fill_rounded_rect(ptr %c, float %rl, float %rt, float %rr, float %rb, float %radius, i32 %rgb, float %col_a) minsize optsize {
entry:
  %rw = fsub float %rr, %rl
  %rh = fsub float %rb, %rt
  %bad1 = fcmp ole float %rw, 0.0
  %bad2 = fcmp ole float %rh, 0.0
  %bad3 = fcmp ole float %col_a, 0.0
  %b12 = or i1 %bad1, %bad2
  %bad = or i1 %b12, %bad3
  br i1 %bad, label %done, label %bounds

bounds:
  %hx = fmul float %rw, 5.000000e-01
  %hy = fmul float %rh, 5.000000e-01
  %cx = fadd float %rl, %hx
  %cy = fadd float %rt, %hy
  %hmin = call float @mmb_fmin(float %hx, float %hy)
  %r = call float @mmb_fclamp(float %radius, float 0.0, float %hmin)
  %hxr = fsub float %hx, %r
  %hyr = fsub float %hy, %r

  %clp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 3
  %ctp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 4
  %crp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 5
  %cbp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 6
  %cl = load i32, ptr %clp, align 4
  %ct = load i32, ptr %ctp, align 4
  %cr = load i32, ptr %crp, align 4
  %cb = load i32, ptr %cbp, align 4

  %rlm = fsub float %rl, 1.0
  %rtm = fsub float %rt, 1.0
  %rrp = fadd float %rr, 1.0
  %rbp = fadd float %rb, 1.0
  %fx0 = call i32 @mmb_floor_i32(float %rlm)
  %fy0 = call i32 @mmb_floor_i32(float %rtm)
  %fx1 = call i32 @mmb_ceil_i32(float %rrp)
  %fy1 = call i32 @mmb_ceil_i32(float %rbp)
  %x0 = call i32 @mmb_iclamp(i32 %fx0, i32 %cl, i32 %cr)
  %y0 = call i32 @mmb_iclamp(i32 %fy0, i32 %ct, i32 %cb)
  %x1 = call i32 @mmb_iclamp(i32 %fx1, i32 %cl, i32 %cr)
  %y1 = call i32 @mmb_iclamp(i32 %fy1, i32 %ct, i32 %cb)
  %okx = icmp slt i32 %x0, %x1
  %oky = icmp slt i32 %y0, %y1
  %ok = and i1 %okx, %oky
  br i1 %ok, label %prep, label %done

prep:
  %pp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 0
  %wp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 1
  %pix = load ptr, ptr %pp, align 8
  %w = load i32, ptr %wp, align 4
  %w64 = zext i32 %w to i64
  br label %yloop

yloop:
  %y = phi i32 [ %y0, %prep ], [ %y_next, %ynext ]
  %yf = sitofp i32 %y to float
  %py = fadd float %yf, 5.000000e-01
  %py_cy = fsub float %py, %cy
  %ady = call float @llvm.fabs.f32(float %py_cy)
  %dy = fsub float %ady, %hyr
  %y64 = zext i32 %y to i64
  %row_off = mul i64 %y64, %w64
  br label %xloop

xloop:
  %x = phi i32 [ %x0, %yloop ], [ %x_next, %xnext ]
  %xf = sitofp i32 %x to float
  %px = fadd float %xf, 5.000000e-01
  %px_cx = fsub float %px, %cx
  %adx = call float @llvm.fabs.f32(float %px_cx)
  %dx = fsub float %adx, %hxr
  %sd = call float @render_rounded_box_sdf(float %dx, float %dy, float %r)
  %cov0 = fsub float 5.000000e-01, %sd
  %cov = call float @mmb_fclamp(float %cov0, float 0.0, float 1.0)
  %vis = fcmp ogt float %cov, 0.0
  br i1 %vis, label %put_px, label %xnext

put_px:
  %x64 = zext i32 %x to i64
  %idx = add i64 %row_off, %x64
  %el = getelementptr i32, ptr %pix, i64 %idx
  %dst = load i32, ptr %el, align 4
  %bl = call i32 @render_blend_pixel(i32 %dst, i32 %rgb, float %col_a, float %cov)
  store i32 %bl, ptr %el, align 4
  br label %xnext

xnext:
  %x_next = add i32 %x, 1
  %xmore = icmp slt i32 %x_next, %x1
  br i1 %xmore, label %xloop, label %ynext

ynext:
  %y_next = add i32 %y, 1
  %ymore = icmp slt i32 %y_next, %y1
  br i1 %ymore, label %yloop, label %done

done:
  ret void
}

; Fast perimeter-only rounded rect stroke (skips hollow interior bit-for-bit identical to full SDF)
define dso_local void @canvas_stroke_rounded_rect(ptr %c, float %rl, float %rt, float %rr, float %rb, float %radius, float %stroke_w, i32 %rgb, float %col_a) minsize optsize {
entry:
  %rw = fsub float %rr, %rl
  %rh = fsub float %rb, %rt
  %bad1 = fcmp ole float %rw, 0.0
  %bad2 = fcmp ole float %rh, 0.0
  %bad3 = fcmp ole float %stroke_w, 0.0
  %bad4 = fcmp ole float %col_a, 0.0
  %b12 = or i1 %bad1, %bad2
  %b34 = or i1 %bad3, %bad4
  %bad = or i1 %b12, %b34
  br i1 %bad, label %done, label %bounds

bounds:
  %hx = fmul float %rw, 5.000000e-01
  %hy = fmul float %rh, 5.000000e-01
  %cx = fadd float %rl, %hx
  %cy = fadd float %rt, %hy
  %hmin = call float @mmb_fmin(float %hx, float %hy)
  %r = call float @mmb_fclamp(float %radius, float 0.0, float %hmin)
  %hxr = fsub float %hx, %r
  %hyr = fsub float %hy, %r
  %hs = fmul float %stroke_w, 5.000000e-01
  %margin = fadd float %hs, 1.0

  %clp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 3
  %ctp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 4
  %crp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 5
  %cbp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 6
  %cl = load i32, ptr %clp, align 4
  %ct = load i32, ptr %ctp, align 4
  %cr = load i32, ptr %crp, align 4
  %cb = load i32, ptr %cbp, align 4

  %rlm = fsub float %rl, %margin
  %rtm = fsub float %rt, %margin
  %rrp = fadd float %rr, %margin
  %rbp = fadd float %rb, %margin
  %fx0 = call i32 @mmb_floor_i32(float %rlm)
  %fy0 = call i32 @mmb_floor_i32(float %rtm)
  %fx1 = call i32 @mmb_ceil_i32(float %rrp)
  %fy1 = call i32 @mmb_ceil_i32(float %rbp)
  %x0 = call i32 @mmb_iclamp(i32 %fx0, i32 %cl, i32 %cr)
  %y0 = call i32 @mmb_iclamp(i32 %fy0, i32 %ct, i32 %cb)
  %x1 = call i32 @mmb_iclamp(i32 %fx1, i32 %cl, i32 %cr)
  %y1 = call i32 @mmb_iclamp(i32 %fy1, i32 %ct, i32 %cb)
  %okx = icmp slt i32 %x0, %x1
  %oky = icmp slt i32 %y0, %y1
  %ok = and i1 %okx, %oky
  br i1 %ok, label %prep, label %done

prep:
  %pp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 0
  %wp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 1
  %pix = load ptr, ptr %pp, align 8
  %w = load i32, ptr %wp, align 4
  %w64 = zext i32 %w to i64

  %s_in0 = fadd float %rl, %margin
  %s_in1 = fsub float %rr, %margin
  %c_in0 = fadd float %rl, %r
  %c_in1 = fsub float %rr, %r
  %ssx0 = call i32 @mmb_ceil_i32(float %s_in0)
  %ssx1 = call i32 @mmb_floor_i32(float %s_in1)
  %csx0 = call i32 @mmb_ceil_i32(float %c_in0)
  %csx1 = call i32 @mmb_floor_i32(float %c_in1)
  %rt_r = fadd float %rt, %r
  %rb_r = fsub float %rb, %r
  %rt_m = fadd float %rt, %margin
  %rb_m = fsub float %rb, %margin
  br label %yloop

yloop:
  %y = phi i32 [ %y0, %prep ], [ %y_next, %ynext ]
  %yf = sitofp i32 %y to float
  %py = fadd float %yf, 5.000000e-01
  %py_cy = fsub float %py, %cy
  %ady = call float @llvm.fabs.f32(float %py_cy)
  %dy = fsub float %ady, %hyr
  %y64 = zext i32 %y to i64
  %row_off = mul i64 %y64, %w64

  %st1 = fcmp oge float %py, %rt_r
  %st2 = fcmp ole float %py, %rb_r
  %is_straight = and i1 %st1, %st2
  br i1 %is_straight, label %use_straight, label %chk_corner

use_straight:
  br label %have_skip

chk_corner:
  %cn1 = fcmp oge float %py, %rt_m
  %cn2 = fcmp ole float %py, %rb_m
  %is_corner = and i1 %cn1, %cn2
  %sx0_c = select i1 %is_corner, i32 %csx0, i32 %x1
  %sx1_c = select i1 %is_corner, i32 %csx1, i32 %x1
  br label %have_skip

have_skip:
  %skip_x0 = phi i32 [ %ssx0, %use_straight ], [ %sx0_c, %chk_corner ]
  %skip_x1 = phi i32 [ %ssx1, %use_straight ], [ %sx1_c, %chk_corner ]
  %left_end = call i32 @mmb_iclamp(i32 %skip_x0, i32 %x0, i32 %x1)
  %right_start = call i32 @mmb_iclamp(i32 %skip_x1, i32 %left_end, i32 %x1)
  %has_left = icmp slt i32 %x0, %left_end
  br i1 %has_left, label %left_loop, label %chk_right

left_loop:
  %lx = phi i32 [ %x0, %have_skip ], [ %lx1, %lnext ]
  %lxf = sitofp i32 %lx to float
  %lpx = fadd float %lxf, 5.000000e-01
  %lpx_cx = fsub float %lpx, %cx
  %ladx = call float @llvm.fabs.f32(float %lpx_cx)
  %ldx = fsub float %ladx, %hxr
  %lsd0 = call float @render_rounded_box_sdf(float %ldx, float %dy, float %r)
  %lsd = call float @llvm.fabs.f32(float %lsd0)
  %ldist = fsub float %lsd, %hs
  %lcov0 = fsub float 5.000000e-01, %ldist
  %lcov = call float @mmb_fclamp(float %lcov0, float 0.0, float 1.0)
  %lvis = fcmp ogt float %lcov, 0.0
  br i1 %lvis, label %lput, label %lnext
lput:
  %lx64 = zext i32 %lx to i64
  %lidx = add i64 %row_off, %lx64
  %lel = getelementptr i32, ptr %pix, i64 %lidx
  %ldst = load i32, ptr %lel, align 4
  %lbl = call i32 @render_blend_pixel(i32 %ldst, i32 %rgb, float %col_a, float %lcov)
  store i32 %lbl, ptr %lel, align 4
  br label %lnext
lnext:
  %lx1 = add i32 %lx, 1
  %lmore = icmp slt i32 %lx1, %left_end
  br i1 %lmore, label %left_loop, label %chk_right

chk_right:
  %has_right = icmp slt i32 %right_start, %x1
  br i1 %has_right, label %right_loop, label %ynext

right_loop:
  %rx = phi i32 [ %right_start, %chk_right ], [ %rx1, %rnext ]
  %rxf = sitofp i32 %rx to float
  %rpx = fadd float %rxf, 5.000000e-01
  %rpx_cx = fsub float %rpx, %cx
  %radx = call float @llvm.fabs.f32(float %rpx_cx)
  %rdx = fsub float %radx, %hxr
  %rsd0 = call float @render_rounded_box_sdf(float %rdx, float %dy, float %r)
  %rsd = call float @llvm.fabs.f32(float %rsd0)
  %rdist = fsub float %rsd, %hs
  %rcov0 = fsub float 5.000000e-01, %rdist
  %rcov = call float @mmb_fclamp(float %rcov0, float 0.0, float 1.0)
  %rvis = fcmp ogt float %rcov, 0.0
  br i1 %rvis, label %rput, label %rnext
rput:
  %rx64 = zext i32 %rx to i64
  %ridx = add i64 %row_off, %rx64
  %rel = getelementptr i32, ptr %pix, i64 %ridx
  %rdst = load i32, ptr %rel, align 4
  %rbl = call i32 @render_blend_pixel(i32 %rdst, i32 %rgb, float %col_a, float %rcov)
  store i32 %rbl, ptr %rel, align 4
  br label %rnext
rnext:
  %rx1 = add i32 %rx, 1
  %rmore = icmp slt i32 %rx1, %x1
  br i1 %rmore, label %right_loop, label %ynext

ynext:
  %y_next = add i32 %y, 1
  %ymore = icmp slt i32 %y_next, %y1
  br i1 %ymore, label %yloop, label %done

done:
  ret void
}

define internal void @canvas_fill_circle(ptr %c, float %cx, float %cy, float %radius, i32 %rgb, float %col_a) minsize optsize {
entry:
  %bad1 = fcmp ole float %radius, 0.0
  %bad2 = fcmp ole float %col_a, 0.0
  %bad = or i1 %bad1, %bad2
  br i1 %bad, label %done, label %bounds

bounds:
  %margin = fadd float %radius, 1.0
  %clp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 3
  %ctp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 4
  %crp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 5
  %cbp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 6
  %cl = load i32, ptr %clp, align 4
  %ct = load i32, ptr %ctp, align 4
  %cr = load i32, ptr %crp, align 4
  %cb = load i32, ptr %cbp, align 4

  %cxl = fsub float %cx, %margin
  %cyt = fsub float %cy, %margin
  %cxr = fadd float %cx, %margin
  %cyb = fadd float %cy, %margin
  %fx0 = call i32 @mmb_floor_i32(float %cxl)
  %fy0 = call i32 @mmb_floor_i32(float %cyt)
  %fx1 = call i32 @mmb_ceil_i32(float %cxr)
  %fy1 = call i32 @mmb_ceil_i32(float %cyb)
  %x0 = call i32 @mmb_iclamp(i32 %fx0, i32 %cl, i32 %cr)
  %y0 = call i32 @mmb_iclamp(i32 %fy0, i32 %ct, i32 %cb)
  %x1 = call i32 @mmb_iclamp(i32 %fx1, i32 %cl, i32 %cr)
  %y1 = call i32 @mmb_iclamp(i32 %fy1, i32 %ct, i32 %cb)
  %okx = icmp slt i32 %x0, %x1
  %oky = icmp slt i32 %y0, %y1
  %ok = and i1 %okx, %oky
  br i1 %ok, label %prep, label %done

prep:
  %pp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 0
  %wp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 1
  %pix = load ptr, ptr %pp, align 8
  %w = load i32, ptr %wp, align 4
  %w64 = zext i32 %w to i64
  br label %yloop

yloop:
  %y = phi i32 [ %y0, %prep ], [ %y_next, %ynext ]
  %yf = sitofp i32 %y to float
  %py = fadd float %yf, 5.000000e-01
  %dy = fsub float %py, %cy
  %dy2 = fmul float %dy, %dy
  %y64 = zext i32 %y to i64
  %row_off = mul i64 %y64, %w64
  br label %xloop

xloop:
  %x = phi i32 [ %x0, %yloop ], [ %x_next, %xnext ]
  %xf = sitofp i32 %x to float
  %px = fadd float %xf, 5.000000e-01
  %dx = fsub float %px, %cx
  %dx2 = fmul float %dx, %dx
  %d2 = fadd float %dx2, %dy2
  %len = call float @llvm.sqrt.f32(float %d2)
  %sd = fsub float %len, %radius
  %cov0 = fsub float 5.000000e-01, %sd
  %cov = call float @mmb_fclamp(float %cov0, float 0.0, float 1.0)
  %vis = fcmp ogt float %cov, 0.0
  br i1 %vis, label %put_px, label %xnext

put_px:
  %x64 = zext i32 %x to i64
  %idx = add i64 %row_off, %x64
  %el = getelementptr i32, ptr %pix, i64 %idx
  %dst = load i32, ptr %el, align 4
  %bl = call i32 @render_blend_pixel(i32 %dst, i32 %rgb, float %col_a, float %cov)
  store i32 %bl, ptr %el, align 4
  br label %xnext

xnext:
  %x_next = add i32 %x, 1
  %xmore = icmp slt i32 %x_next, %x1
  br i1 %xmore, label %xloop, label %ynext

ynext:
  %y_next = add i32 %y, 1
  %ymore = icmp slt i32 %y_next, %y1
  br i1 %ymore, label %yloop, label %done

done:
  ret void
}

define internal void @canvas_stroke_circle(ptr %c, float %cx, float %cy, float %radius, float %stroke_w, i32 %rgb, float %col_a) minsize optsize {
entry:
  %bad1 = fcmp ole float %radius, 0.0
  %bad2 = fcmp ole float %stroke_w, 0.0
  %bad3 = fcmp ole float %col_a, 0.0
  %b12 = or i1 %bad1, %bad2
  %bad = or i1 %b12, %bad3
  br i1 %bad, label %done, label %bounds

bounds:
  %hs = fmul float %stroke_w, 5.000000e-01
  %m0 = fadd float %radius, %hs
  %margin = fadd float %m0, 1.0
  %clp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 3
  %ctp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 4
  %crp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 5
  %cbp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 6
  %cl = load i32, ptr %clp, align 4
  %ct = load i32, ptr %ctp, align 4
  %cr = load i32, ptr %crp, align 4
  %cb = load i32, ptr %cbp, align 4

  %cxl = fsub float %cx, %margin
  %cyt = fsub float %cy, %margin
  %cxr = fadd float %cx, %margin
  %cyb = fadd float %cy, %margin
  %fx0 = call i32 @mmb_floor_i32(float %cxl)
  %fy0 = call i32 @mmb_floor_i32(float %cyt)
  %fx1 = call i32 @mmb_ceil_i32(float %cxr)
  %fy1 = call i32 @mmb_ceil_i32(float %cyb)
  %x0 = call i32 @mmb_iclamp(i32 %fx0, i32 %cl, i32 %cr)
  %y0 = call i32 @mmb_iclamp(i32 %fy0, i32 %ct, i32 %cb)
  %x1 = call i32 @mmb_iclamp(i32 %fx1, i32 %cl, i32 %cr)
  %y1 = call i32 @mmb_iclamp(i32 %fy1, i32 %ct, i32 %cb)
  %okx = icmp slt i32 %x0, %x1
  %oky = icmp slt i32 %y0, %y1
  %ok = and i1 %okx, %oky
  br i1 %ok, label %prep, label %done

prep:
  %pp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 0
  %wp = getelementptr %struct.Canvas, ptr %c, i64 0, i32 1
  %pix = load ptr, ptr %pp, align 8
  %w = load i32, ptr %wp, align 4
  %w64 = zext i32 %w to i64
  br label %yloop

yloop:
  %y = phi i32 [ %y0, %prep ], [ %y_next, %ynext ]
  %yf = sitofp i32 %y to float
  %py = fadd float %yf, 5.000000e-01
  %dy = fsub float %py, %cy
  %dy2 = fmul float %dy, %dy
  %y64 = zext i32 %y to i64
  %row_off = mul i64 %y64, %w64
  br label %xloop

xloop:
  %x = phi i32 [ %x0, %yloop ], [ %x_next, %xnext ]
  %xf = sitofp i32 %x to float
  %px = fadd float %xf, 5.000000e-01
  %dx = fsub float %px, %cx
  %dx2 = fmul float %dx, %dx
  %d2 = fadd float %dx2, %dy2
  %len = call float @llvm.sqrt.f32(float %d2)
  %sd0 = fsub float %len, %radius
  %sd = call float @llvm.fabs.f32(float %sd0)
  %dist = fsub float %sd, %hs
  %cov0 = fsub float 5.000000e-01, %dist
  %cov = call float @mmb_fclamp(float %cov0, float 0.0, float 1.0)
  %vis = fcmp ogt float %cov, 0.0
  br i1 %vis, label %put_px, label %xnext

put_px:
  %x64 = zext i32 %x to i64
  %idx = add i64 %row_off, %x64
  %el = getelementptr i32, ptr %pix, i64 %idx
  %dst = load i32, ptr %el, align 4
  %bl = call i32 @render_blend_pixel(i32 %dst, i32 %rgb, float %col_a, float %cov)
  store i32 %bl, ptr %el, align 4
  br label %xnext

xnext:
  %x_next = add i32 %x, 1
  %xmore = icmp slt i32 %x_next, %x1
  br i1 %xmore, label %xloop, label %ynext

ynext:
  %y_next = add i32 %y, 1
  %ymore = icmp slt i32 %y_next, %y1
  br i1 %ymore, label %yloop, label %done

done:
  ret void
}

; ============================================================================
; Lazy DIB Surface & GDI FontSet management
; ============================================================================

define internal void @dib_destroy() minsize optsize {
entry:
  %dc = load ptr, ptr @g_dib_dc, align 8
  %bmp = load ptr, ptr @g_dib_bmp, align 8
  %old = load ptr, ptr @g_dib_old, align 8
  %has_dc = icmp ne ptr %dc, null
  %has_old = icmp ne ptr %old, null
  %do_sel = and i1 %has_dc, %has_old
  br i1 %do_sel, label %sel_old, label %del_bmp
sel_old:
  %s = call ptr @SelectObject(ptr %dc, ptr %old)
  br label %del_bmp
del_bmp:
  %has_bmp = icmp ne ptr %bmp, null
  br i1 %has_bmp, label %do_del_bmp, label %del_dc
do_del_bmp:
  %db = call i32 @DeleteObject(ptr %bmp)
  br label %del_dc
del_dc:
  br i1 %has_dc, label %do_del_dc, label %clear
do_del_dc:
  %dd = call i32 @DeleteDC(ptr %dc)
  br label %clear
clear:
  store ptr null, ptr @g_dib_dc, align 8
  store ptr null, ptr @g_dib_bmp, align 8
  store ptr null, ptr @g_dib_old, align 8
  store ptr null, ptr @g_dib_bits, align 8
  store i32 0, ptr @g_dib_w, align 4
  store i32 0, ptr @g_dib_h, align 4
  ret void
}

define internal i32 @dib_ensure(i32 %w, i32 %h) minsize optsize {
entry:
  %bmi = alloca [44 x i8], align 4
  %raw_bits = alloca ptr, align 8
  %cur_dc = load ptr, ptr @g_dib_dc, align 8
  %cur_w = load i32, ptr @g_dib_w, align 4
  %cur_h = load i32, ptr @g_dib_h, align 4
  %ok1 = icmp ne ptr %cur_dc, null
  %ok2 = icmp eq i32 %cur_w, %w
  %ok3 = icmp eq i32 %cur_h, %h
  %ok12 = and i1 %ok1, %ok2
  %same = and i1 %ok12, %ok3
  br i1 %same, label %ret1, label %recreate

recreate:
  call void @dib_destroy()
  %dc = call ptr @CreateCompatibleDC(ptr null)
  %dc_null = icmp eq ptr %dc, null
  br i1 %dc_null, label %ret0, label %create_dib

create_dib:
  %z = call ptr @memset(ptr %bmi, i32 0, i64 44)
  ; BITMAPINFOHEADER: biSize@0=40, biWidth@4=w, biHeight@8=-h, biPlanes@12=1, biBitCount@14=32, biCompression@16=0
  store i32 40, ptr %bmi, align 4
  %p4 = getelementptr i8, ptr %bmi, i64 4
  store i32 %w, ptr %p4, align 4
  %neg_h = sub i32 0, %h
  %p8 = getelementptr i8, ptr %bmi, i64 8
  store i32 %neg_h, ptr %p8, align 4
  %p12 = getelementptr i8, ptr %bmi, i64 12
  store i16 1, ptr %p12, align 2
  %p14 = getelementptr i8, ptr %bmi, i64 14
  store i16 32, ptr %p14, align 2

  store ptr null, ptr %raw_bits, align 8
  %bmp = call ptr @CreateDIBSection(ptr %dc, ptr %bmi, i32 0, ptr %raw_bits, ptr null, i32 0)
  %bits = load ptr, ptr %raw_bits, align 8
  %b_ok = icmp ne ptr %bmp, null
  %p_ok = icmp ne ptr %bits, null
  %both = and i1 %b_ok, %p_ok
  br i1 %both, label %bind, label %fail_dib

fail_dib:
  br i1 %b_ok, label %del_b, label %del_d
del_b:
  %db = call i32 @DeleteObject(ptr %bmp)
  br label %del_d
del_d:
  %dd = call i32 @DeleteDC(ptr %dc)
  ret i32 0

bind:
  %old = call ptr @SelectObject(ptr %dc, ptr %bmp)
  store ptr %dc, ptr @g_dib_dc, align 8
  store ptr %bmp, ptr @g_dib_bmp, align 8
  store ptr %old, ptr @g_dib_old, align 8
  store ptr %bits, ptr @g_dib_bits, align 8
  store i32 %w, ptr @g_dib_w, align 4
  store i32 %h, ptr @g_dib_h, align 4
  br label %ret1

ret1:
  ret i32 1
ret0:
  ret i32 0
}

define internal i32 @enum_font_cb(ptr %lf, ptr %tm, i32 %ft, i64 %lparam) minsize optsize {
  %p = inttoptr i64 %lparam to ptr
  store i32 1, ptr %p, align 4
  ret i32 0
}

define internal ptr @resolve_icon_font_family(ptr %dc) minsize optsize {
entry:
  %lf = alloca [92 x i8], align 4
  %found = alloca i32, align 4
  %chk = load i32, ptr @g_icon_font_checked, align 4
  %done = icmp ne i32 %chk, 0
  br i1 %done, label %pick, label %probe
probe:
  store i32 1, ptr @g_icon_font_checked, align 4
  %z = call ptr @memset(ptr %lf, i32 0, i64 92)
  %csp = getelementptr i8, ptr %lf, i64 23
  store i8 1, ptr %csp, align 1 ; DEFAULT_CHARSET
  %face = getelementptr i8, ptr %lf, i64 28
  %c = call i32 @wstr_copy(ptr %face, i32 32, ptr @w_fluent_icons)
  store i32 0, ptr %found, align 4
  %fp = ptrtoint ptr %found to i64
  %er = call i32 @EnumFontFamiliesExW(ptr %dc, ptr %lf, ptr @enum_font_cb, i64 %fp, i32 0)
  %f = load i32, ptr %found, align 4
  store i32 %f, ptr @g_icon_font_fluent, align 4
  br label %pick
pick:
  %fl = load i32, ptr @g_icon_font_fluent, align 4
  %has = icmp ne i32 %fl, 0
  %fam = select i1 %has, ptr @w_fluent_icons, ptr @w_mdl2_icons
  ret ptr %fam
}

define internal ptr @create_ui_font(ptr %family, float %dip_size, i32 %dpi) minsize optsize {
  %dpif = sitofp i32 %dpi to float
  %sc = fdiv float %dpif, 9.600000e+01
  %px = fmul float %dip_size, %sc
  %ri0 = call i32 @mmb_round_i32(float %px)
  %ri = call i32 @mmb_iclamp(i32 %ri0, i32 1, i32 400)
  %neg = sub i32 0, %ri
  %f = call ptr @CreateFontW(i32 %neg, i32 0, i32 0, i32 0, i32 400, i32 0, i32 0, i32 0, i32 1, i32 0, i32 0, i32 5, i32 0, ptr %family)
  ret ptr %f
}

define internal void @fonts_destroy() minsize optsize {
entry:
  %f1 = load ptr, ptr @g_font_body, align 8
  %f2 = load ptr, ptr @g_font_status, align 8
  %f3 = load ptr, ptr @g_font_icon, align 8
  %h1 = icmp ne ptr %f1, null
  br i1 %h1, label %d1, label %c2
d1:
  %r1 = call i32 @DeleteObject(ptr %f1)
  br label %c2
c2:
  %h2 = icmp ne ptr %f2, null
  br i1 %h2, label %d2, label %c3
d2:
  %r2 = call i32 @DeleteObject(ptr %f2)
  br label %c3
c3:
  %h3 = icmp ne ptr %f3, null
  br i1 %h3, label %d3, label %clear
d3:
  %r3 = call i32 @DeleteObject(ptr %f3)
  br label %clear
clear:
  store ptr null, ptr @g_font_body, align 8
  store ptr null, ptr @g_font_status, align 8
  store ptr null, ptr @g_font_icon, align 8
  store i32 0, ptr @g_font_dpi, align 4
  ret void
}

define internal void @fonts_ensure(ptr %dc, i32 %dpi_key) minsize optsize {
entry:
  %cur = load i32, ptr @g_font_dpi, align 4
  %f1 = load ptr, ptr @g_font_body, align 8
  %ok1 = icmp eq i32 %cur, %dpi_key
  %ok2 = icmp ne ptr %f1, null
  %same = and i1 %ok1, %ok2
  br i1 %same, label %done, label %rebuild
rebuild:
  call void @fonts_destroy()
  %icon_fam = call ptr @resolve_icon_font_family(ptr %dc)
  %fb = call ptr @create_ui_font(ptr @w_segoe_ui, float 1.400000e+01, i32 %dpi_key)
  %fs = call ptr @create_ui_font(ptr @w_segoe_ui, float 1.200000e+01, i32 %dpi_key)
  %fi = call ptr @create_ui_font(ptr %icon_fam, float 2.000000e+01, i32 %dpi_key)
  store ptr %fb, ptr @g_font_body, align 8
  store ptr %fs, ptr @g_font_status, align 8
  store ptr %fi, ptr @g_font_icon, align 8
  store i32 %dpi_key, ptr @g_font_dpi, align 4
  br label %done
done:
  ret void
}

; ============================================================================
; Text helpers (ClearType DrawTextW)
; ============================================================================

define internal void @to_win32_rect(ptr %rf, float %scale, ptr %out) minsize optsize {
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
  %li = call i32 @mmb_round_i32(float %ls)
  %ti = call i32 @mmb_round_i32(float %ts)
  %ri = call i32 @mmb_round_i32(float %rs)
  %bi = call i32 @mmb_round_i32(float %bs)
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

define internal void @draw_text_line(ptr %dc, ptr %wstr, i32 %len, ptr %rc, i32 %rgb, i32 %flags) minsize optsize {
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
  %cref = call i32 @render_color_to_colorref(i32 %rgb)
  %prev = call i32 @SetTextColor(ptr %dc, i32 %cref)
  %dt = call i32 @DrawTextW(ptr %dc, ptr %wstr, i32 %len, ptr %rc, i32 %flags)
  br label %done
done:
  ret void
}

define internal void @draw_text_centered_wrap(ptr %dc, ptr %wstr, i32 %len, ptr %rc, i32 %rgb) minsize optsize {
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
  %cref = call i32 @render_color_to_colorref(i32 %rgb)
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
define internal void @button_palette_indices(i32 %btn_idx, ptr %state, ptr %out_fill, ptr %out_border, ptr %out_fg) minsize optsize {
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

define internal void @draw_body_shapes(ptr %canvas, ptr %layout, ptr %state, ptr %pal, float %scale) minsize optsize {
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
  %ct = call i32 @mmb_floor_i32(float %vt_s)
  %cr = call i32 @mmb_ceil_i32(float %lw_s)
  %cb = call i32 @mmb_ceil_i32(float %vb_s)
  call void @canvas_set_clip(ptr %canvas, i32 0, i32 %ct, i32 %cr, i32 %cb)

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
  br label %tick_loop

tick_loop:
  %ti = phi i32 [ 0, %draw_row ], [ %ti1, %tick_loop ]
  %ti64 = zext i32 %ti to i64
  %tvp = getelementptr [5 x i32], ptr @g_ticks, i64 0, i64 %ti64
  %tv = load i32, ptr %tvp, align 4
  %tx0 = call float @layout_slider_x(i32 %tv, float %tl, float %tr)
  %tx = fsub float %tx0, 1.0 ; TICK_WIDTH * 0.5 = 1.0
  %tx_r = fadd float %tx, 2.0
  %ty_b = fadd float %ttop, 7.0
  %txs = fmul float %tx, %scale
  %tys = fmul float %ttop, %scale
  %txrs = fmul float %tx_r, %scale
  %tybs = fmul float %ty_b, %scale
  call void @canvas_fill_rect(ptr %canvas, float %txs, float %tys, float %txrs, float %tybs, i32 %tick_rgb, float %tick_a)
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
  %trk_rad = fmul float 2.0, %scale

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
  call void @canvas_fill_rounded_rect(ptr %canvas, float %tls, float %tts, float %trs, float %tbs, float %trk_rad, i32 %trk_rgb, float %trk_a)

  ; Active accent track
  %has_act = fcmp ogt float %thumb_x, %tl
  br i1 %has_act, label %draw_act, label %draw_thumb

draw_act:
  %thxs = fmul float %thumb_x, %scale
  call void @canvas_fill_rounded_rect(ptr %canvas, float %tls, float %tts, float %thxs, float %tbs, float %trk_rad, i32 %acc_rgb, float 1.0)
  br label %draw_thumb

draw_thumb:
  %cx = fmul float %thumb_x, %scale
  %cy = fmul float %tcy, %scale
  %outer_r = fmul float 1.000000e+01, %scale ; THUMB_OUTER_RADIUS = 10.0
  call void @canvas_fill_circle(ptr %canvas, float %cx, float %cy, float %outer_r, i32 %to_rgb, float %to_a)
  call void @canvas_stroke_circle(ptr %canvas, float %cx, float %cy, float %outer_r, float %scale, i32 %tb_rgb, float %tb_a)

  %ir1 = select i1 %is_hov, float 6.0, float 5.0
  %ir0 = select i1 %is_prs, float 0x4010CCCCC0000000, float %ir1 ; 4.2
  %ir = fmul float %ir0, %scale
  call void @canvas_fill_circle(ptr %canvas, float %cx, float %cy, float %ir, i32 %acc_rgb, float 1.0)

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
  %frad = fmul float 4.0, %scale
  %fsw = fmul float 1.5, %scale
  call void @canvas_stroke_rounded_rect(ptr %canvas, float %fls, float %fts, float %frs, float %fbs, float %frad, float %fsw, i32 %fr_rgb, float %fr_a)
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
  call void @canvas_fill_rounded_rect(ptr %canvas, float %stls, float %stts, float %strs, float %stbs, float %srad, i32 %sb_rgb, float %sb_a)
  br label %end_clip

end_clip:
  call void @canvas_reset_clip(ptr %canvas)
  br label %done

done:
  ret void
}

define internal void @draw_divider_shape(ptr %canvas, ptr %layout, ptr %pal, float %scale) minsize optsize {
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
  call void @canvas_fill_rect(ptr %canvas, float %ls, float %ts, float %rs, float %bs, i32 %rgb, float %a)
  ret void
}

define internal ptr @layout_button_rect_ptr(ptr %layout, i32 %btn_idx) minsize optsize {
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

define internal void @draw_footer_shapes(ptr %canvas, ptr %layout, ptr %state, ptr %pal, float %scale) minsize optsize {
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
  call void @canvas_fill_rounded_rect(ptr %canvas, float %ils, float %its, float %irs, float %ibs, float %brad, i32 %fill_rgb, float %fill_a)
  call void @canvas_stroke_rounded_rect(ptr %canvas, float %ils, float %its, float %irs, float %ibs, float %brad, float %scale, i32 %brd_rgb, float %brd_a)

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
  call void @canvas_stroke_rounded_rect(ptr %canvas, float %fls, float %fts, float %frs, float %fbs, float %frad, float %fsw, i32 %fr_rgb, float %fr_a)
  br label %bnext

bnext:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, 3
  br i1 %more, label %bloop, label %done

done:
  ret void
}

define internal void @draw_window_border(ptr %canvas, ptr %layout, ptr %state, ptr %pal, float %scale) minsize optsize {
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
  call void @canvas_stroke_rounded_rect(ptr %canvas, float %rl, float %rt, float %rr, float %rb, float %rad, float %scale, i32 %rgb, float %a)
  ret void
}

; ============================================================================
; Pass 2: ClearType Text Drawing
; ============================================================================

define internal void @draw_body_text(ptr %dc, ptr %layout, ptr %state, ptr %pal, float %scale) minsize optsize {
entry:
  %rc = alloca %struct.Rect, align 4
  %row = alloca %struct.RowLayout, align 4
  %val_buf = alloca [16 x i16], align 2

  %fbody = load ptr, ptr @g_font_body, align 8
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
  %ct = call i32 @mmb_floor_i32(float %vts)
  %cr = call i32 @mmb_ceil_i32(float %lws)
  %cb = call i32 @mmb_ceil_i32(float %vbs)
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
  %nm_len = call i32 @wstr_len(ptr %nm_p)
  %tr = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 1
  call void @to_win32_rect(ptr %tr, float %scale, ptr %rc)
  call void @draw_text_line(ptr %dc, ptr %nm_p, i32 %nm_len, ptr %rc, i32 %fg_rgb, i32 34852)

  %brp = getelementptr %struct.MonitorItem, ptr %mons, i64 %i64, i32 2
  %br = load i32, ptr %brp, align 4
  %vlen = call i32 @wstr_from_u32(ptr %val_buf, i32 16, i32 %br)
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

define internal void @draw_footer_text(ptr %dc, ptr %layout, ptr %state, ptr %pal, float %scale) minsize optsize {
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
  %st_len = call i32 @wstr_len(ptr %st_str)
  %has_st = icmp sgt i32 %st_len, 0
  br i1 %has_st, label %draw_st, label %draw_icons

draw_st:
  %fst = load ptr, ptr @g_font_status, align 8
  %old_sf = call ptr @SelectObject(ptr %dc, ptr %fst)
  %strc = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 4
  call void @to_win32_rect(ptr %strc, float %scale, ptr %rc)
  %err_rgb = call i32 @pal_rgb(ptr %pal, i32 6)
  call void @draw_text_line(ptr %dc, ptr %st_str, i32 %st_len, ptr %rc, i32 %err_rgb, i32 34852)
  %rsf = call ptr @SelectObject(ptr %dc, ptr %old_sf)
  br label %draw_icons

draw_icons:
  %ficon = load ptr, ptr @g_font_icon, align 8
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

  %eff_bg = call i32 @color_over_opaque(i32 %fill_rgb, float %fill_a, i32 %wbg_rgb)
  %eff_fg = call i32 @color_over_opaque(i32 %fg_rgb, float %fg_a, i32 %eff_bg)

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

define dso_local void @render_destroy() minsize optsize {
  call void @dib_destroy()
  call void @fonts_destroy()
  ret void
}

define dso_local void @render_resize(i32 %w_in, i32 %h_in) minsize optsize {
entry:
  %w = call i32 @mmb_iclamp(i32 %w_in, i32 1, i32 10000)
  %h = call i32 @mmb_iclamp(i32 %h_in, i32 1, i32 10000)
  %cw = load i32, ptr @g_dib_w, align 4
  %ch = load i32, ptr @g_dib_h, align 4
  %diff1 = icmp ne i32 %cw, %w
  %diff2 = icmp ne i32 %ch, %h
  %diff = or i1 %diff1, %diff2
  br i1 %diff, label %drop, label %done
drop:
  call void @dib_destroy()
  br label %done
done:
  ret void
}

define dso_local void @render_paint(ptr %target_hdc, i32 %w_in, i32 %h_in, float %dpi, ptr %layout, ptr %state) minsize optsize {
entry:
  %pal = alloca %struct.Palette, align 4
  %canvas = alloca %struct.Canvas, align 8

  %w = call i32 @mmb_iclamp(i32 %w_in, i32 1, i32 10000)
  %h = call i32 @mmb_iclamp(i32 %h_in, i32 1, i32 10000)
  %sc0 = fdiv float %dpi, 9.600000e+01
  %scale = call float @mmb_fmax(float %sc0, float 1.0)
  %dpi0 = call i32 @mmb_round_i32(float %dpi)
  %dpi_key = call i32 @mmb_iclamp(i32 %dpi0, i32 96, i32 960)

  %ok_dib = call i32 @dib_ensure(i32 %w, i32 %h)
  %has_dib = icmp ne i32 %ok_dib, 0
  br i1 %has_dib, label %paint, label %done

paint:
  %dc = load ptr, ptr @g_dib_dc, align 8
  %bits = load ptr, ptr @g_dib_bits, align 8
  call void @fonts_ensure(ptr %dc, i32 %dpi_key)

  %dmp = getelementptr %struct.RenderState, ptr %state, i64 0, i32 2
  %accp = getelementptr %struct.RenderState, ptr %state, i64 0, i32 3
  %dm = load i32, ptr %dmp, align 4
  %acc = load i32, ptr %accp, align 4
  call void @palette_build(ptr %pal, i32 %dm, i32 %acc)

  %fl = call i32 @GdiFlush()

  ; Pass 1: SDF antialiased shapes
  call void @canvas_init(ptr %canvas, ptr %bits, i32 %w, i32 %h)
  %wbg = call i32 @pal_rgb(ptr %pal, i32 0)
  call void @canvas_clear(ptr %canvas, i32 %wbg)
  call void @draw_body_shapes(ptr %canvas, ptr %layout, ptr %state, ptr %pal, float %scale)
  call void @draw_divider_shape(ptr %canvas, ptr %layout, ptr %pal, float %scale)
  call void @draw_footer_shapes(ptr %canvas, ptr %layout, ptr %state, ptr %pal, float %scale)
  call void @draw_window_border(ptr %canvas, ptr %layout, ptr %state, ptr %pal, float %scale)

  ; Pass 2: ClearType text via GDI DrawTextW
  %bk = call i32 @SetBkMode(ptr %dc, i32 1) ; TRANSPARENT
  call void @draw_body_text(ptr %dc, ptr %layout, ptr %state, ptr %pal, float %scale)
  call void @draw_footer_text(ptr %dc, ptr %layout, ptr %state, ptr %pal, float %scale)

  ; Single flicker-free BitBlt to window DC
  %blt = call i32 @BitBlt(ptr %target_hdc, i32 0, i32 0, i32 %w, i32 %h, ptr %dc, i32 0, i32 0, i32 13369376) ; SRCCOPY
  br label %done

done:
  ret void
}


