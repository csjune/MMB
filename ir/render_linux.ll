; render_linux.ll -- Linux Cairo + lml-ext/gfx SDF + PangoCairo renderer for MMB.
; Matches the exact Windows Fluent 24-entry palette, slider geometry, 5% tick
; marks, scrollbar, focus rings, and crisp HiDPI Cairo vector footer icons
; (Sync link, Sun/Moon theme toggle, Refresh).

; ============================================================================
; Shared Types (must match state_layout.ll, render.ll & lml-ext/cairo)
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
%struct.RenderState = type {
  ptr, i32, i32, i32, i32, i32, i32, ptr,
  float, i32, i32, i32, i32, i32, i32, i32
}
%struct.Col = type { i32, float }
%struct.Palette = type { [24 x %struct.Col] }
%struct.LmlCanvas = type { ptr, i32, i32, i32, i32, i32, i32, i32 }
%struct.LmlCairoSurface = type { ptr, ptr, i32, i32, i32 }

; ============================================================================
; External Declarations
; ============================================================================

; lml/core
declare i32 @lml_iclamp(i32, i32, i32)
declare i32 @lml_floor_f32_to_i32_saturating(float)
declare i32 @lml_ceil_f32_to_i32_saturating(float)
declare i32 @lml_round_f32_to_i32_saturating(float)
declare i32 @lml_wstr_len(ptr)
declare i32 @lml_wstr_format_u32_dec(ptr, i32, i32)

; lml-ext/gfx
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

; lml-ext/cairo
declare void @lml_cairo_surface_init(ptr)
declare void @lml_cairo_surface_destroy(ptr)
declare ptr @lml_cairo_surface_begin(ptr, i32, i32, i32, ptr)
declare void @lml_cairo_surface_blit_rounded(ptr, ptr, i32, i32, double, i32)
declare void @lml_cairo_clip_push(ptr, i32, i32, i32, i32)
declare void @lml_cairo_clip_pop(ptr)
declare void @lml_cairo_draw_text_w(ptr, ptr, double, i32, ptr, i32, i32, i32, i32, i32, i32)
declare void @lml_cairo_shutdown()

; Cairo vector drawing (footer icons)
declare ptr @cairo_get_target(ptr)
declare void @cairo_surface_mark_dirty(ptr)
declare void @cairo_surface_flush(ptr)
declare void @cairo_save(ptr)
declare void @cairo_restore(ptr)
declare void @cairo_translate(ptr, double, double)
declare void @cairo_scale(ptr, double, double)
declare void @cairo_rotate(ptr, double)
declare void @cairo_set_source_rgb(ptr, double, double, double)
declare void @cairo_set_line_width(ptr, double)
declare void @cairo_set_line_cap(ptr, i32)
declare void @cairo_set_line_join(ptr, i32)
declare void @cairo_new_path(ptr)
declare void @cairo_new_sub_path(ptr)
declare void @cairo_close_path(ptr)
declare void @cairo_move_to(ptr, double, double)
declare void @cairo_line_to(ptr, double, double)
declare void @cairo_arc(ptr, double, double, double, double, double)
declare void @cairo_arc_negative(ptr, double, double, double, double, double)
declare void @cairo_stroke(ptr)

; state_layout.ll
declare void @layout_row(ptr, i32, float, ptr)
declare i32 @layout_scrollbar(ptr, float, ptr)
declare float @layout_slider_x(i32, float, float)

; ============================================================================
; Globals & Constants
; ============================================================================

@g_cs = internal global %struct.LmlCairoSurface zeroinitializer, align 8
@g_cs_inited = internal global i32 0, align 4
@g_pal_cache = internal global %struct.Palette zeroinitializer, align 4
@g_pal_valid = internal global i32 0, align 4
@g_pal_dark = internal global i32 0, align 4
@g_pal_accent = internal global i32 0, align 4

@s_font_sans = private unnamed_addr constant [5 x i8] c"Sans\00", align 1
@w_refreshing = private unnamed_addr constant [23 x i16] [i16 82, i16 101, i16 102, i16 114, i16 101, i16 115, i16 104, i16 105, i16 110, i16 103, i16 32, i16 109, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 115, i16 46, i16 46, i16 46, i16 0], align 2
@w_no_monitors = private unnamed_addr constant [30 x i16] [i16 78, i16 111, i16 32, i16 97, i16 100, i16 106, i16 117, i16 115, i16 116, i16 97, i16 98, i16 108, i16 101, i16 32, i16 109, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 115, i16 32, i16 102, i16 111, i16 117, i16 110, i16 100, i16 46, i16 0], align 2

; ============================================================================
; Palette Construction (exact match to render.ll)
; ============================================================================

define internal void @pal_set(ptr %pal, i32 %idx, i32 %rgb, float %a) nounwind {
entry:
  %i64 = zext i32 %idx to i64
  %cp = getelementptr %struct.Palette, ptr %pal, i64 0, i32 0, i64 %i64, i32 0
  %ap = getelementptr %struct.Palette, ptr %pal, i64 0, i32 0, i64 %i64, i32 1
  store i32 %rgb, ptr %cp, align 4
  store float %a, ptr %ap, align 4
  ret void
}

define internal i32 @pal_rgb(ptr %pal, i32 %idx) nounwind {
entry:
  %i64 = zext i32 %idx to i64
  %cp = getelementptr %struct.Palette, ptr %pal, i64 0, i32 0, i64 %i64, i32 0
  %v = load i32, ptr %cp, align 4
  ret i32 %v
}

define internal float @pal_a(ptr %pal, i32 %idx) nounwind {
entry:
  %i64 = zext i32 %idx to i64
  %ap = getelementptr %struct.Palette, ptr %pal, i64 0, i32 0, i64 %i64, i32 1
  %v = load float, ptr %ap, align 4
  ret float %v
}

define internal void @palette_build(ptr %pal, i32 %dark_mode, i32 %accent_rgb) nounwind {
entry:
  %is_dark = icmp ne i32 %dark_mode, 0
  %hf = select i1 %is_dark, float 0x3FED70A3E0000000, float 0x3FECCCCCC0000000
  %pf = select i1 %is_dark, float 0x3FEA3D70A0000000, float 0x3FE99999A0000000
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
  call void @pal_set(ptr %pal, i32 0,  i32 2105376,  float 1.0)
  call void @pal_set(ptr %pal, i32 1,  i32 6316128,  float 1.0)
  call void @pal_set(ptr %pal, i32 2,  i32 16119285, float 1.0)
  call void @pal_set(ptr %pal, i32 3,  i32 13158600, float 1.0)
  call void @pal_set(ptr %pal, i32 4,  i32 3815994,  float 1.0)
  call void @pal_set(ptr %pal, i32 5,  i32 16777215, float 0x3FC1EB8520000000)
  call void @pal_set(ptr %pal, i32 6,  i32 16757931, float 1.0)
  call void @pal_set(ptr %pal, i32 7,  i32 16777215, float 0x3FDAE147A0000000)
  call void @pal_set(ptr %pal, i32 8,  i32 4539717,  float 1.0)
  call void @pal_set(ptr %pal, i32 9,  i32 16777215, float 0x3FBEB851E0000000)
  call void @pal_set(ptr %pal, i32 10, i32 16777215, float 0x3FAEB851E0000000)
  call void @pal_set(ptr %pal, i32 11, i32 16777215, float 0x3FB99999A0000000)
  call void @pal_set(ptr %pal, i32 12, i32 16777215, float 0x3FA47AE140000000)
  call void @pal_set(ptr %pal, i32 13, i32 16777215, float 0x3FB70A3D80000000)
  call void @pal_set(ptr %pal, i32 14, i32 16777215, float 0x3F9EB851E0000000)
  call void @pal_set(ptr %pal, i32 15, i32 16777215, float 0x3FD70A3D80000000)
  call void @pal_set(ptr %pal, i32 16, i32 16777215, float 0x3FD47AE140000000)
  call void @pal_set(ptr %pal, i32 17, i32 16777215, float 0x3FE147AE20000000)
  call void @pal_set(ptr %pal, i32 21, i32 16777215, float 0x3FB99999A0000000)
  call void @pal_set(ptr %pal, i32 23, i32 16777215, float 0x3FEC28F5C0000000)
  ret void

light:
  call void @pal_set(ptr %pal, i32 0,  i32 15987699, float 1.0)
  call void @pal_set(ptr %pal, i32 1,  i32 9079434,  float 1.0)
  call void @pal_set(ptr %pal, i32 2,  i32 2039583,  float 1.0)
  call void @pal_set(ptr %pal, i32 3,  i32 6710886,  float 1.0)
  call void @pal_set(ptr %pal, i32 4,  i32 13684944, float 1.0)
  call void @pal_set(ptr %pal, i32 5,  i32 0,        float 0x3FDCCCCCC0000000)
  call void @pal_set(ptr %pal, i32 6,  i32 11740702, float 1.0)
  call void @pal_set(ptr %pal, i32 7,  i32 0,        float 0x3FD851EB80000000)
  call void @pal_set(ptr %pal, i32 8,  i32 16777215, float 1.0)
  call void @pal_set(ptr %pal, i32 9,  i32 0,        float 0x3FC70A3D80000000)
  call void @pal_set(ptr %pal, i32 10, i32 16777215, float 0x3FE70A3D80000000)
  call void @pal_set(ptr %pal, i32 11, i32 16382457, float 5.000000e-01)
  call void @pal_set(ptr %pal, i32 12, i32 0,        float 0x3FAEB851E0000000)
  call void @pal_set(ptr %pal, i32 13, i32 0,        float 0x3FB70A3D80000000)
  call void @pal_set(ptr %pal, i32 14, i32 0,        float 0x3F9EB851E0000000)
  call void @pal_set(ptr %pal, i32 15, i32 0,        float 0x3FD70A3D80000000)
  call void @pal_set(ptr %pal, i32 16, i32 0,        float 0x3FD47AE140000000)
  call void @pal_set(ptr %pal, i32 17, i32 0,        float 0x3FE147AE20000000)
  call void @pal_set(ptr %pal, i32 21, i32 0,        float 0x3FB99999A0000000)
  call void @pal_set(ptr %pal, i32 23, i32 0,        float 0x3FEB333340000000)
  ret void
}

; ============================================================================
; Helpers
; ============================================================================

define internal void @to_px_rect(ptr %rf, float %scale, ptr %out) nounwind {
entry:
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
  store i32 14, ptr %out_fill, align 4
  store i32 13, ptr %out_border, align 4
  store i32 15, ptr %out_fg, align 4
  ret void

chk_checked:
  br i1 %checked, label %checked_st, label %normal_st

checked_st:
  %f_ch1 = select i1 %hovered, i32 19, i32 18
  %f_ch = select i1 %pressed, i32 20, i32 %f_ch1
  store i32 %f_ch, ptr %out_fill, align 4
  store i32 21, ptr %out_border, align 4
  store i32 22, ptr %out_fg, align 4
  ret void

normal_st:
  %f_n1 = select i1 %hovered, i32 11, i32 10
  %f_n = select i1 %pressed, i32 12, i32 %f_n1
  store i32 %f_n, ptr %out_fill, align 4
  store i32 13, ptr %out_border, align 4
  store i32 2, ptr %out_fg, align 4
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

; ============================================================================
; Pass 1: SDF Shape Drawing (lml-ext/gfx)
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
  %outer_r = fmul float 1.000000e+01, %scale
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
  %tx = fsub float %tx0, 1.0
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

  %tls = fmul float %tl, %scale
  %trs = fmul float %tr, %scale
  %tts = fmul float %trk_top, %scale
  %tbs = fmul float %trk_bot, %scale
  call void @lml_canvas_fill_rrect(ptr %canvas, float %tls, float %tts, float %trs, float %tbs, float %trk_rad, i32 %trk_rgb, float %trk_a)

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
entry:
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

; ============================================================================
; Pass 2: PangoCairo Text & Crisp Cairo Vector Footer Icons
; ============================================================================

define internal void @set_cr_rgb(ptr %cr, i32 %rgb) nounwind {
entry:
  %r8 = lshr i32 %rgb, 16
  %rv = and i32 %r8, 255
  %g8 = lshr i32 %rgb, 8
  %gv = and i32 %g8, 255
  %bv = and i32 %rgb, 255
  %rd0 = sitofp i32 %rv to double
  %gd0 = sitofp i32 %gv to double
  %bd0 = sitofp i32 %bv to double
  %rd = fdiv double %rd0, 2.550000e+02
  %gd = fdiv double %gd0, 2.550000e+02
  %bd = fdiv double %bd0, 2.550000e+02
  call void @cairo_set_source_rgb(ptr %cr, double %rd, double %gd, double %bd)
  ret void
}

; Draws vector footer icon centered in button rect (kind: 0=Sync link, 1=Sun, 2=Moon, 3=Refresh)
define internal void @draw_vector_icon(ptr %cr, double %cx, double %cy, double %sc, i32 %kind, i32 %rgb) nounwind {
entry:
  call void @cairo_save(ptr %cr)
  call void @cairo_translate(ptr %cr, double %cx, double %cy)
  call void @cairo_scale(ptr %cr, double %sc, double %sc)
  call void @set_cr_rgb(ptr %cr, i32 %rgb)
  call void @cairo_set_line_width(ptr %cr, double 1.45)
  call void @cairo_set_line_cap(ptr %cr, i32 1)  ; CAIRO_LINE_CAP_ROUND
  call void @cairo_set_line_join(ptr %cr, i32 1) ; CAIRO_LINE_JOIN_ROUND
  switch i32 %kind, label %done [
    i32 0, label %ic_sync
    i32 1, label %ic_sun
    i32 2, label %ic_moon
    i32 3, label %ic_refresh
  ]

ic_sync:
  ; Diagonal chain link (45 deg counter-clockwise)
  call void @cairo_rotate(ptr %cr, double -0.7853981633974483)
  ; Left capsule half
  call void @cairo_new_path(ptr %cr)
  call void @cairo_move_to(ptr %cr, double -1.4, double -2.5)
  call void @cairo_line_to(ptr %cr, double -3.8, double -2.5)
  call void @cairo_arc_negative(ptr %cr, double -3.8, double 0.0, double 2.5, double -1.5707963267948966, double 1.5707963267948966)
  call void @cairo_line_to(ptr %cr, double -1.4, double 2.5)
  call void @cairo_stroke(ptr %cr)
  ; Right capsule half
  call void @cairo_new_path(ptr %cr)
  call void @cairo_move_to(ptr %cr, double 1.4, double -2.5)
  call void @cairo_line_to(ptr %cr, double 3.8, double -2.5)
  call void @cairo_arc(ptr %cr, double 3.8, double 0.0, double 2.5, double -1.5707963267948966, double 1.5707963267948966)
  call void @cairo_line_to(ptr %cr, double 1.4, double 2.5)
  call void @cairo_stroke(ptr %cr)
  ; Center bar
  call void @cairo_new_path(ptr %cr)
  call void @cairo_move_to(ptr %cr, double -2.4, double 0.0)
  call void @cairo_line_to(ptr %cr, double 2.4, double 0.0)
  call void @cairo_stroke(ptr %cr)
  br label %done

ic_sun:
  ; Sun center circle + 8 rays
  call void @cairo_new_path(ptr %cr)
  call void @cairo_arc(ptr %cr, double 0.0, double 0.0, double 3.2, double 0.0, double 6.283185307179586)
  call void @cairo_stroke(ptr %cr)
  ; Cardinal rays (N, S, W, E)
  call void @cairo_new_path(ptr %cr)
  call void @cairo_move_to(ptr %cr, double 0.0, double -5.4)
  call void @cairo_line_to(ptr %cr, double 0.0, double -7.2)
  call void @cairo_move_to(ptr %cr, double 0.0, double 5.4)
  call void @cairo_line_to(ptr %cr, double 0.0, double 7.2)
  call void @cairo_move_to(ptr %cr, double -5.4, double 0.0)
  call void @cairo_line_to(ptr %cr, double -7.2, double 0.0)
  call void @cairo_move_to(ptr %cr, double 5.4, double 0.0)
  call void @cairo_line_to(ptr %cr, double 7.2, double 0.0)
  ; Diagonal rays (NW, NE, SW, SE)
  call void @cairo_move_to(ptr %cr, double -3.82, double -3.82)
  call void @cairo_line_to(ptr %cr, double -5.09, double -5.09)
  call void @cairo_move_to(ptr %cr, double 3.82, double -3.82)
  call void @cairo_line_to(ptr %cr, double 5.09, double -5.09)
  call void @cairo_move_to(ptr %cr, double -3.82, double 3.82)
  call void @cairo_line_to(ptr %cr, double -5.09, double 5.09)
  call void @cairo_move_to(ptr %cr, double 3.82, double 3.82)
  call void @cairo_line_to(ptr %cr, double 5.09, double 5.09)
  call void @cairo_stroke(ptr %cr)
  br label %done

ic_moon:
  ; Exact closed crescent moon (outer R=6.0 at (0,0), inner r=5.2 at (3.2,-2.0))
  call void @cairo_new_path(ptr %cr)
  call void @cairo_arc(ptr %cr, double 0.0, double 0.0, double 6.0, double 0.4742985978832723, double 4.691688078609189)
  call void @cairo_arc_negative(ptr %cr, double 3.2, double -2.0, double 5.2, double 4.018842261961948, double 1.1471444145305132)
  call void @cairo_close_path(ptr %cr)
  call void @cairo_stroke(ptr %cr)
  br label %done

ic_refresh:
  ; Clockwise circular arrow (295 deg) + arrowhead at upper right
  call void @cairo_new_path(ptr %cr)
  call void @cairo_arc(ptr %cr, double 0.0, double 0.0, double 5.6, double 0.55, double 5.60)
  call void @cairo_stroke(ptr %cr)
  call void @cairo_new_path(ptr %cr)
  call void @cairo_move_to(ptr %cr, double 4.45, double -6.2)
  call void @cairo_line_to(ptr %cr, double 4.35, double -3.45)
  call void @cairo_line_to(ptr %cr, double 1.6, double -3.55)
  call void @cairo_stroke(ptr %cr)
  br label %done

done:
  call void @cairo_restore(ptr %cr)
  ret void
}

define internal void @draw_body_text(ptr %cr, ptr %layout, ptr %state, ptr %pal, float %scale) nounwind {
entry:
  %rc = alloca %struct.Rect, align 4
  %row = alloca %struct.RowLayout, align 4
  %val_buf = alloca [16 x i16], align 2

  %sc_d = fpext float %scale to double
  %body_px = fmul double 1.400000e+01, %sc_d
  %ref_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 5
  %cnt_p = getelementptr %struct.RenderState, ptr %state, i64 0, i32 1
  %ref = load i32, ptr %ref_p, align 4
  %cnt = load i32, ptr %cnt_p, align 4
  %vp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2
  %muted_rgb = call i32 @pal_rgb(ptr %pal, i32 3)

  %is_ref = icmp ne i32 %ref, 0
  br i1 %is_ref, label %draw_ref, label %chk_empty

draw_ref:
  call void @to_px_rect(ptr %vp, float %scale, ptr %rc)
  %rl0 = load i32, ptr %rc, align 4
  %rt0p = getelementptr %struct.Rect, ptr %rc, i64 0, i32 1
  %rr0p = getelementptr %struct.Rect, ptr %rc, i64 0, i32 2
  %rb0p = getelementptr %struct.Rect, ptr %rc, i64 0, i32 3
  %rt0 = load i32, ptr %rt0p, align 4
  %rr0 = load i32, ptr %rr0p, align 4
  %rb0 = load i32, ptr %rb0p, align 4
  ; DT_CENTER | DT_VCENTER = 5
  call void @lml_cairo_draw_text_w(ptr %cr, ptr @s_font_sans, double %body_px, i32 400, ptr @w_refreshing, i32 %rl0, i32 %rt0, i32 %rr0, i32 %rb0, i32 %muted_rgb, i32 5)
  ret void

chk_empty:
  %is_empty = icmp sle i32 %cnt, 0
  br i1 %is_empty, label %draw_empty, label %draw_rows

draw_empty:
  call void @to_px_rect(ptr %vp, float %scale, ptr %rc)
  %el0 = load i32, ptr %rc, align 4
  %et0p = getelementptr %struct.Rect, ptr %rc, i64 0, i32 1
  %er0p = getelementptr %struct.Rect, ptr %rc, i64 0, i32 2
  %eb0p = getelementptr %struct.Rect, ptr %rc, i64 0, i32 3
  %et0 = load i32, ptr %et0p, align 4
  %er0 = load i32, ptr %er0p, align 4
  %eb0 = load i32, ptr %eb0p, align 4
  ; DT_CENTER | DT_VCENTER | DT_WORDBREAK = 21
  call void @lml_cairo_draw_text_w(ptr %cr, ptr @s_font_sans, double %body_px, i32 400, ptr @w_no_monitors, i32 %el0, i32 %et0, i32 %er0, i32 %eb0, i32 %muted_rgb, i32 21)
  ret void

draw_rows:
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
  %cr_x = call i32 @lml_ceil_f32_to_i32_saturating(float %lws)
  %cb = call i32 @lml_ceil_f32_to_i32_saturating(float %vbs)
  call void @lml_cairo_clip_push(ptr %cr, i32 0, i32 %ct, i32 %cr_x, i32 %cb)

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
  %tr = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 1
  call void @to_px_rect(ptr %tr, float %scale, ptr %rc)
  %nl = load i32, ptr %rc, align 4
  %ntp = getelementptr %struct.Rect, ptr %rc, i64 0, i32 1
  %nrp = getelementptr %struct.Rect, ptr %rc, i64 0, i32 2
  %nbp = getelementptr %struct.Rect, ptr %rc, i64 0, i32 3
  %nt = load i32, ptr %ntp, align 4
  %nr = load i32, ptr %nrp, align 4
  %nb = load i32, ptr %nbp, align 4
  ; DT_VCENTER | DT_END_ELLIPSIS = 32772
  call void @lml_cairo_draw_text_w(ptr %cr, ptr @s_font_sans, double %body_px, i32 400, ptr %nm_p, i32 %nl, i32 %nt, i32 %nr, i32 %nb, i32 %fg_rgb, i32 32772)

  %brp = getelementptr %struct.MonitorItem, ptr %mons, i64 %i64, i32 2
  %br = load i32, ptr %brp, align 4
  %vlen = call i32 @lml_wstr_format_u32_dec(ptr %val_buf, i32 16, i32 %br)
  %vr = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 7
  call void @to_px_rect(ptr %vr, float %scale, ptr %rc)
  %vl = load i32, ptr %rc, align 4
  %vtp2 = getelementptr %struct.Rect, ptr %rc, i64 0, i32 1
  %vrp2 = getelementptr %struct.Rect, ptr %rc, i64 0, i32 2
  %vbp2 = getelementptr %struct.Rect, ptr %rc, i64 0, i32 3
  %vt2 = load i32, ptr %vtp2, align 4
  %vr2 = load i32, ptr %vrp2, align 4
  %vb2 = load i32, ptr %vbp2, align 4
  ; DT_RIGHT | DT_VCENTER = 6
  call void @lml_cairo_draw_text_w(ptr %cr, ptr @s_font_sans, double %body_px, i32 400, ptr %val_buf, i32 %vl, i32 %vt2, i32 %vr2, i32 %vb2, i32 %fg_rgb, i32 6)
  br label %rnext

rnext:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %rloop, label %end_rows

end_rows:
  call void @lml_cairo_clip_pop(ptr %cr)
  ret void
}

define internal void @draw_footer_text_and_icons(ptr %cr, ptr %layout, ptr %state, ptr %pal, float %scale) nounwind {
entry:
  %rc = alloca %struct.Rect, align 4
  %fi_p = alloca i32, align 4
  %bi_p = alloca i32, align 4
  %fgi_p = alloca i32, align 4

  %sc_d = fpext float %scale to double
  %st_px = fmul double 1.200000e+01, %sc_d
  %stp = getelementptr %struct.RenderState, ptr %state, i64 0, i32 7
  %st_str = load ptr, ptr %stp, align 8
  %has_p = icmp ne ptr %st_str, null
  br i1 %has_p, label %chk_st_len, label %draw_icons

chk_st_len:
  %st_len = call i32 @lml_wstr_len(ptr %st_str)
  %has_st = icmp sgt i32 %st_len, 0
  br i1 %has_st, label %draw_st, label %draw_icons

draw_st:
  %strc = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 4
  call void @to_px_rect(ptr %strc, float %scale, ptr %rc)
  %sl = load i32, ptr %rc, align 4
  %stp2 = getelementptr %struct.Rect, ptr %rc, i64 0, i32 1
  %srp2 = getelementptr %struct.Rect, ptr %rc, i64 0, i32 2
  %sbp2 = getelementptr %struct.Rect, ptr %rc, i64 0, i32 3
  %st = load i32, ptr %stp2, align 4
  %sr = load i32, ptr %srp2, align 4
  %sb = load i32, ptr %sbp2, align 4
  %err_rgb = call i32 @pal_rgb(ptr %pal, i32 6)
  call void @lml_cairo_draw_text_w(ptr %cr, ptr @s_font_sans, double %st_px, i32 400, ptr %st_str, i32 %sl, i32 %st, i32 %sr, i32 %sb, i32 %err_rgb, i32 32772)
  br label %draw_icons

draw_icons:
  %surf = call ptr @cairo_get_target(ptr %cr)
  %hs = icmp ne ptr %surf, null
  br i1 %hs, label %mark_d, label %icon_prep
mark_d:
  call void @cairo_surface_mark_dirty(ptr %surf)
  br label %icon_prep

icon_prep:
  %wbg_rgb = call i32 @pal_rgb(ptr %pal, i32 0)
  %dmp = getelementptr %struct.RenderState, ptr %state, i64 0, i32 2
  %dm = load i32, ptr %dmp, align 4
  %is_dark = icmp ne i32 %dm, 0
  %theme_kind = select i1 %is_dark, i32 1, i32 2 ; 1=Sun when dark, 2=Moon when light
  br label %iloop

iloop:
  %i = phi i32 [ 0, %icon_prep ], [ %i1, %iloop ]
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

  %lp = getelementptr %struct.RectF, ptr %brp, i64 0, i32 0
  %tp = getelementptr %struct.RectF, ptr %brp, i64 0, i32 1
  %rp = getelementptr %struct.RectF, ptr %brp, i64 0, i32 2
  %bp = getelementptr %struct.RectF, ptr %brp, i64 0, i32 3
  %bl = load float, ptr %lp, align 4
  %bt = load float, ptr %tp, align 4
  %br = load float, ptr %rp, align 4
  %bb = load float, ptr %bp, align 4
  %cx0 = fadd float %bl, %br
  %cy0 = fadd float %bt, %bb
  %cx1 = fmul float %cx0, 5.000000e-01
  %cy1 = fmul float %cy0, 5.000000e-01
  %cxs = fmul float %cx1, %scale
  %cys = fmul float %cy1, %scale
  %cxd = fpext float %cxs to double
  %cyd = fpext float %cys to double

  %is0 = icmp eq i32 %i, 0
  %is1 = icmp eq i32 %i, 1
  %k12 = select i1 %is1, i32 %theme_kind, i32 3
  %kind = select i1 %is0, i32 0, i32 %k12
  call void @draw_vector_icon(ptr %cr, double %cxd, double %cyd, double %sc_d, i32 %kind, i32 %eff_fg)

  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, 3
  br i1 %more, label %iloop, label %end_icons

end_icons:
  br i1 %hs, label %do_flush, label %done
do_flush:
  call void @cairo_surface_flush(ptr %surf)
  br label %done
done:
  ret void
}

; ============================================================================
; Public Renderer Entry Points
; ============================================================================

define dso_local void @render_destroy() nounwind {
entry:
  %in = load i32, ptr @g_cs_inited, align 4
  %ok = icmp ne i32 %in, 0
  br i1 %ok, label %do_d, label %done
do_d:
  call void @lml_cairo_surface_destroy(ptr @g_cs)
  br label %done
done:
  call void @lml_cairo_shutdown()
  ret void
}

define dso_local void @render_paint_linux(ptr %target_cr, i32 %log_w_in, i32 %log_h_in, i32 %scale_in, ptr %layout, ptr %state) nounwind {
entry:
  %canvas = alloca %struct.LmlCanvas, align 8

  %in = load i32, ptr @g_cs_inited, align 4
  %is_in = icmp ne i32 %in, 0
  br i1 %is_in, label %begin, label %init_cs

init_cs:
  call void @lml_cairo_surface_init(ptr @g_cs)
  store i32 1, ptr @g_cs_inited, align 4
  br label %begin

begin:
  %log_w = call i32 @lml_iclamp(i32 %log_w_in, i32 1, i32 4096)
  %log_h = call i32 @lml_iclamp(i32 %log_h_in, i32 1, i32 4096)
  %sf = call i32 @lml_iclamp(i32 %scale_in, i32 1, i32 4)
  %pw = mul i32 %log_w, %sf
  %ph = mul i32 %log_h, %sf
  %dpi = mul i32 %sf, 96
  %scale = sitofp i32 %sf to float

  %cr = call ptr @lml_cairo_surface_begin(ptr @g_cs, i32 %pw, i32 %ph, i32 %dpi, ptr %canvas)
  %ok_cr = icmp ne ptr %cr, null
  br i1 %ok_cr, label %paint, label %done

paint:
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
  ; Pass 1: SDF antialiased shapes
  %wbg = call i32 @pal_rgb(ptr @g_pal_cache, i32 0)
  call void @lml_canvas_clear(ptr %canvas, i32 %wbg)
  call void @draw_body_shapes(ptr %canvas, ptr %layout, ptr %state, ptr @g_pal_cache, float %scale)
  call void @draw_divider_shape(ptr %canvas, ptr %layout, ptr @g_pal_cache, float %scale)
  call void @draw_footer_shapes(ptr %canvas, ptr %layout, ptr %state, ptr @g_pal_cache, float %scale)

  ; Pass 2: PangoCairo text + crisp Cairo vector footer icons
  call void @draw_body_text(ptr %cr, ptr %layout, ptr %state, ptr @g_pal_cache, float %scale)
  call void @draw_footer_text_and_icons(ptr %cr, ptr %layout, ptr %state, ptr @g_pal_cache, float %scale)

  ; Blit onto transparent GTK3 window with 8 DIP rounded corners + 1 DIP Fluent border
  %brd_rgb = call i32 @pal_rgb(ptr @g_pal_cache, i32 1)
  call void @lml_cairo_surface_blit_rounded(ptr @g_cs, ptr %target_cr, i32 %log_w, i32 %log_h, double 8.0, i32 %brd_rgb)
  br label %done

done:
  ret void
}
