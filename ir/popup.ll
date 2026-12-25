; popup.ll -- Lazy Win32 WS_POPUP brightness window & PopupController.
; Handles DWM rounded corners/dark mode, DPI changes, mouse drag/hover/wheel,
; scrollbar drag, full keyboard navigation, outside-click dismissal, and
; lazy window/GDI teardown when hidden.

; ============================================================================
; Shared types
; ============================================================================

%struct.Rect = type { i32, i32, i32, i32 }
%struct.Point = type { i32, i32 }
%struct.RectF = type { float, float, float, float }
%struct.WorkArea = type { i32, i32, i32, i32, float, i32 }
%struct.PopupPlacement = type { i32, i32, i32, i32, float }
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

; Focus target pair (kind: 1=Slider, 2=Button; index)
%struct.FocusEntry = type { i32, i32 }

; ============================================================================
; External declarations
; ============================================================================

@g_monitors = external global [16 x %struct.MonitorItem]
@g_monitor_count = external global i32

declare float @llvm.fabs.f32(float)
declare float @lml_fmax(float, float)
declare float @lml_fclamp(float, float, float)
declare i32 @lml_iclamp(i32, i32, i32)
declare i32 @lml_ceil_f32_to_i32_saturating(float)
declare ptr @memset(ptr, i32, i64)
declare i32 @lml_wstr_copy(ptr, i32, ptr)
declare i32 @lml_wstr_eq(ptr, ptr)

declare i32 @wheel_accumulate(ptr, i32)
declare i32 @layout_rect_contains(ptr, float, float)
declare void @layout_popup_placement(i32, ptr, float, ptr)
declare void @layout_compute(float, i32, ptr)
declare void @layout_row(ptr, i32, float, ptr)
declare i32 @layout_scrollbar(ptr, float, ptr)
declare i32 @layout_hit_test(ptr, float, float, i32, i32, float, ptr)
declare i32 @layout_slider_value(float, float, float)
declare float @layout_scroll_for_thumb(float, ptr)
declare float @layout_scroll_reveal_row(i32, float, float, float)

declare float @lml_win_system_dpi_scale()
declare void @lml_work_area_near_cursor(ptr)
declare i32 @lml_dwm_apply_window(ptr, i32, i32, i32)
declare i32 @lml_point_in_rect(i32, i32, ptr)
declare i32 @mouse_watcher_needs_polling()
declare void @mouse_watcher_set_watching(i32)
declare i64 @mouse_watcher_latest_click_id()
declare i32 @mouse_watcher_try_recv(ptr, ptr, ptr)

declare void @render_destroy()
declare void @render_resize(i32, i32)
declare void @render_paint(ptr, i32, i32, float, ptr, ptr)

; App/tray callbacks defined in tray_main.ll (stubbed in test_runner.ll)
declare void @app_on_popup_closed()
declare void @app_on_brightness_changed(ptr, i32)
declare void @app_on_brightness_scrolled(ptr, i32)
declare void @app_on_sync_changed(i32)
declare void @app_on_refresh_requested()
declare void @app_on_theme_toggle_requested()
declare void @tray_post_release_popup()
declare void @tray_start_timer(i32, i32)
declare void @tray_stop_timer(i32)

declare dllimport ptr @GetModuleHandleW(ptr)
declare dllimport ptr @LoadCursorW(ptr, ptr)
declare dllimport i16 @RegisterClassW(ptr)
declare dllimport ptr @CreateWindowExW(i32, ptr, ptr, i32, i32, i32, i32, i32, ptr, ptr, ptr, ptr)
declare dllimport i32 @DestroyWindow(ptr)
declare dllimport i64 @DefWindowProcW(ptr, i32, i64, i64)
declare dllimport i64 @SendMessageW(ptr, i32, i64, i64)
declare dllimport i32 @ShowWindow(ptr, i32)
declare dllimport i32 @SetWindowPos(ptr, ptr, i32, i32, i32, i32, i32)
declare dllimport i32 @SetForegroundWindow(ptr)
declare dllimport i32 @GetClientRect(ptr, ptr)
declare dllimport i32 @GetWindowRect(ptr, ptr)
declare dllimport i32 @GetDpiForWindow(ptr)
declare dllimport ptr @BeginPaint(ptr, ptr)
declare dllimport i32 @EndPaint(ptr, ptr)
declare dllimport i32 @InvalidateRect(ptr, ptr, i32)
declare dllimport i32 @ScreenToClient(ptr, ptr)
declare dllimport ptr @SetCapture(ptr)
declare dllimport i32 @ReleaseCapture()
declare dllimport i32 @TrackMouseEvent(ptr)
declare dllimport i16 @GetKeyState(i32)

; ============================================================================
; Popup globals (UI thread owned) & string literals
; ============================================================================

@w_popup_class = private unnamed_addr constant [15 x i16] [i16 77, i16 109, i16 98, i16 80, i16 111, i16 112, i16 117, i16 112, i16 87, i16 105, i16 110, i16 100, i16 111, i16 119, i16 0], align 2 ; "MmbPopupWindow"
@w_popup_title = private unnamed_addr constant [4 x i16] [i16 77, i16 77, i16 66, i16 0], align 2 ; "MMB"

@g_popup_class_reg = internal global i32 0, align 4
@g_popup_icon_large = internal global ptr null, align 8
@g_popup_icon_small = internal global ptr null, align 8

@g_popup_hwnd = internal global ptr null, align 8
@g_popup_visible = internal global i32 0, align 4
@g_popup_dpi = internal global float 9.600000e+01, align 4
@g_popup_pw = internal global i32 348, align 4
@g_popup_ph = internal global i32 148, align 4
@g_popup_lh = internal global float 1.480000e+02, align 4
@g_popup_dwm_round = internal global i32 0, align 4

@g_popup_dark = internal global i32 1, align 4
@g_popup_accent = internal global i32 5027071, align 4 ; 0x4CB4FF
@g_popup_sync = internal global i32 0, align 4
@g_popup_refreshing = internal global i32 0, align 4
@g_popup_theme_ch = internal global i32 0, align 4
@g_popup_status = internal global [160 x i16] zeroinitializer, align 2

@g_popup_scroll = internal global float 0.0, align 4
@g_popup_sb_grab = internal global float 0.0, align 4
@g_popup_hov_k = internal global i32 0, align 4
@g_popup_hov_i = internal global i32 0, align 4
@g_popup_prs_k = internal global i32 0, align 4
@g_popup_prs_i = internal global i32 0, align 4
@g_popup_foc_k = internal global i32 0, align 4
@g_popup_foc_i = internal global i32 0, align 4
@g_popup_show_ring = internal global i32 0, align 4
@g_popup_trk_leave = internal global i32 0, align 4
@g_popup_wheels = internal global [16 x i32] zeroinitializer, align 4
@g_popup_prev_cnt = internal global i32 0, align 4

@g_popup_wa = internal global %struct.WorkArea zeroinitializer, align 4
@g_popup_has_hide_click = internal global i32 0, align 4
@g_popup_hide_click_id = internal global i64 0, align 8

; ============================================================================
; Internal Helpers
; ============================================================================

define internal void @popup_invalidate() nounwind {
entry:
  %h = load ptr, ptr @g_popup_hwnd, align 8
  %ok = icmp ne ptr %h, null
  br i1 %ok, label %inv, label %done
inv:
  %r = call i32 @InvalidateRect(ptr %h, ptr null, i32 0)
  br label %done
done:
  ret void
}

define internal void @popup_clamp_scroll(ptr %layout) nounwind {
  %msp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 9
  %ms = load float, ptr %msp, align 4
  %cur = load float, ptr @g_popup_scroll, align 4
  %cl = call float @lml_fclamp(float %cur, float 0.0, float %ms)
  store float %cl, ptr @g_popup_scroll, align 4
  ret void
}

define internal i32 @popup_mark_hidden() nounwind {
  store i32 0, ptr @g_popup_visible, align 4
  store i32 0, ptr @g_popup_hov_k, align 4
  store i32 0, ptr @g_popup_hov_i, align 4
  store i32 0, ptr @g_popup_foc_k, align 4
  store i32 0, ptr @g_popup_foc_i, align 4
  store i32 0, ptr @g_popup_show_ring, align 4
  store float 0.0, ptr @g_popup_scroll, align 4
  store i32 0, ptr @g_popup_trk_leave, align 4
  %pk = load i32, ptr @g_popup_prs_k, align 4
  store i32 0, ptr @g_popup_prs_k, align 4
  store i32 0, ptr @g_popup_prs_i, align 4
  %had = icmp ne i32 %pk, 0
  %r = zext i1 %had to i32
  ret i32 %r
}

define internal i32 @popup_button_enabled(i32 %btn_idx) nounwind {
entry:
  %is0 = icmp eq i32 %btn_idx, 0
  br i1 %is0, label %ret1, label %chk1
chk1:
  %is1 = icmp eq i32 %btn_idx, 1
  br i1 %is1, label %b1, label %b2
b1:
  %tc = load i32, ptr @g_popup_theme_ch, align 4
  %ok1 = icmp eq i32 %tc, 0
  %r1 = zext i1 %ok1 to i32
  ret i32 %r1
b2:
  %rf = load i32, ptr @g_popup_refreshing, align 4
  %ok2 = icmp eq i32 %rf, 0
  %r2 = zext i1 %ok2 to i32
  ret i32 %r2
ret1:
  ret i32 1
}

define internal i32 @popup_slider_already_at(i32 %index, i32 %val) nounwind {
entry:
  %cnt = load i32, ptr @g_monitor_count, align 4
  %sync = load i32, ptr @g_popup_sync, align 4
  %is_sync = icmp ne i32 %sync, 0
  br i1 %is_sync, label %sync_chk, label %single_chk
sync_chk:
  %empty = icmp sle i32 %cnt, 0
  br i1 %empty, label %yes, label %sloop
sloop:
  %i = phi i32 [ 0, %sync_chk ], [ %i1, %snext ]
  %i64 = zext i32 %i to i64
  %bp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %i64, i32 2
  %b = load i32, ptr %bp, align 4
  %eq = icmp eq i32 %b, %val
  br i1 %eq, label %snext, label %no
snext:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %sloop, label %yes
single_chk:
  %ok1 = icmp sge i32 %index, 0
  %ok2 = icmp slt i32 %index, %cnt
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %chk_one, label %no
chk_one:
  %idx64 = zext i32 %index to i64
  %bp2 = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx64, i32 2
  %b2 = load i32, ptr %bp2, align 4
  %eq2 = icmp eq i32 %b2, %val
  br i1 %eq2, label %yes, label %no
yes:
  ret i32 1
no:
  ret i32 0
}

define internal void @popup_trigger_button(i32 %btn_idx) nounwind {
entry:
  switch i32 %btn_idx, label %done [
    i32 0, label %b_sync
    i32 1, label %b_theme
    i32 2, label %b_ref
  ]
b_sync:
  %s0 = load i32, ptr @g_popup_sync, align 4
  %s1 = icmp eq i32 %s0, 0
  %snext = zext i1 %s1 to i32
  store i32 %snext, ptr @g_popup_sync, align 4
  call void @app_on_sync_changed(i32 %snext)
  br label %done
b_theme:
  call void @app_on_theme_toggle_requested()
  br label %done
b_ref:
  call void @app_on_refresh_requested()
  br label %done
done:
  ret void
}

define internal i32 @popup_build_focus_targets(ptr %out_arr) nounwind {
entry:
  %ref = load i32, ptr @g_popup_refreshing, align 4
  %cnt = load i32, ptr @g_monitor_count, align 4
  %is_ref = icmp ne i32 %ref, 0
  %has_m = icmp sgt i32 %cnt, 0
  %add_sl = and i1 %has_m, true
  %not_ref = xor i1 %is_ref, true
  %do_sl = and i1 %not_ref, %add_sl
  br i1 %do_sl, label %sloop, label %add_btns

sloop:
  %i = phi i32 [ 0, %entry ], [ %i1, %sloop ]
  %i64 = zext i32 %i to i64
  %kp = getelementptr %struct.FocusEntry, ptr %out_arr, i64 %i64, i32 0
  %ip = getelementptr %struct.FocusEntry, ptr %out_arr, i64 %i64, i32 1
  store i32 1, ptr %kp, align 4 ; Slider
  store i32 %i, ptr %ip, align 4
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %sloop, label %add_btns

add_btns:
  %n0 = phi i32 [ 0, %entry ], [ %cnt, %sloop ]
  br label %bloop

bloop:
  %bi = phi i32 [ 0, %add_btns ], [ %bi1, %bnext ]
  %n = phi i32 [ %n0, %add_btns ], [ %n_next, %bnext ]
  %en = call i32 @popup_button_enabled(i32 %bi)
  %ok = icmp ne i32 %en, 0
  br i1 %ok, label %add_b, label %bnext

add_b:
  %n64 = zext i32 %n to i64
  %bkp = getelementptr %struct.FocusEntry, ptr %out_arr, i64 %n64, i32 0
  %bip = getelementptr %struct.FocusEntry, ptr %out_arr, i64 %n64, i32 1
  store i32 2, ptr %bkp, align 4 ; Button
  store i32 %bi, ptr %bip, align 4
  %n1 = add i32 %n, 1
  br label %bnext

bnext:
  %n_next = phi i32 [ %n, %bloop ], [ %n1, %add_b ]
  %bi1 = add i32 %bi, 1
  %bmore = icmp slt i32 %bi1, 3
  br i1 %bmore, label %bloop, label %done

done:
  ret i32 %n_next
}

define internal i32 @unpack_x(i64 %lp) nounwind {
  %lo = trunc i64 %lp to i16
  %s = sext i16 %lo to i32
  ret i32 %s
}

define internal i32 @unpack_y(i64 %lp) nounwind {
  %hi = lshr i64 %lp, 16
  %lo = trunc i64 %hi to i16
  %s = sext i16 %lo to i32
  ret i32 %s
}

define internal float @px_to_dip(i32 %px) nounwind {
  %dpi0 = load float, ptr @g_popup_dpi, align 4
  %dpi = call float @lml_fmax(float %dpi0, float 9.600000e+01)
  %sc = fdiv float 9.600000e+01, %dpi
  %f = sitofp i32 %px to float
  %r = fmul float %f, %sc
  ret float %r
}

; ============================================================================
; Window Procedure Handlers
; ============================================================================

define internal void @on_paint(ptr %hwnd) nounwind {
entry:
  %ps = alloca [72 x i8], align 8
  %layout = alloca %struct.PopupLayout, align 4
  %rs = alloca %struct.RenderState, align 8
  %z = call ptr @memset(ptr %ps, i32 0, i64 72)
  %hdc = call ptr @BeginPaint(ptr %hwnd, ptr %ps)
  %ok = icmp ne ptr %hdc, null
  br i1 %ok, label %do_paint, label %end_p

do_paint:
  %lh = load float, ptr @g_popup_lh, align 4
  %cnt = load i32, ptr @g_monitor_count, align 4
  call void @layout_compute(float %lh, i32 %cnt, ptr %layout)
  call void @popup_clamp_scroll(ptr %layout)

  %p0 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 0
  %p1 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 1
  %p2 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 2
  %p3 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 3
  %p4 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 4
  %p5 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 5
  %p6 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 6
  %p7 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 7
  %p8 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 8
  %p9 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 9
  %p10 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 10
  %p11 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 11
  %p12 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 12
  %p13 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 13
  %p14 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 14
  %p15 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 15

  store ptr @g_monitors, ptr %p0, align 8
  store i32 %cnt, ptr %p1, align 4
  %dm = load i32, ptr @g_popup_dark, align 4
  %acc = load i32, ptr @g_popup_accent, align 4
  %sy = load i32, ptr @g_popup_sync, align 4
  %rf = load i32, ptr @g_popup_refreshing, align 4
  %tc = load i32, ptr @g_popup_theme_ch, align 4
  %sc = load float, ptr @g_popup_scroll, align 4
  %hk = load i32, ptr @g_popup_hov_k, align 4
  %hi = load i32, ptr @g_popup_hov_i, align 4
  %pk = load i32, ptr @g_popup_prs_k, align 4
  %pi = load i32, ptr @g_popup_prs_i, align 4
  %sr = load i32, ptr @g_popup_show_ring, align 4
  %fk0 = load i32, ptr @g_popup_foc_k, align 4
  %fi0 = load i32, ptr @g_popup_foc_i, align 4
  %sr_on = icmp ne i32 %sr, 0
  %fk = select i1 %sr_on, i32 %fk0, i32 0
  %dwm = load i32, ptr @g_popup_dwm_round, align 4

  store i32 %dm, ptr %p2, align 4
  store i32 %acc, ptr %p3, align 4
  store i32 %sy, ptr %p4, align 4
  store i32 %rf, ptr %p5, align 4
  store i32 %tc, ptr %p6, align 4
  store ptr @g_popup_status, ptr %p7, align 8
  store float %sc, ptr %p8, align 4
  store i32 %hk, ptr %p9, align 4
  store i32 %hi, ptr %p10, align 4
  store i32 %pk, ptr %p11, align 4
  store i32 %pi, ptr %p12, align 4
  store i32 %fk, ptr %p13, align 4
  store i32 %fi0, ptr %p14, align 4
  store i32 %dwm, ptr %p15, align 4

  %pw = load i32, ptr @g_popup_pw, align 4
  %ph = load i32, ptr @g_popup_ph, align 4
  %dpi = load float, ptr @g_popup_dpi, align 4
  call void @render_paint(ptr %hdc, i32 %pw, i32 %ph, float %dpi, ptr %layout, ptr %rs)
  br label %end_p

end_p:
  %ep = call i32 @EndPaint(ptr %hwnd, ptr %ps)
  ret void
}

define internal void @on_size(ptr %hwnd, i64 %lparam) nounwind {
  %w0 = and i64 %lparam, 65535
  %h0 = lshr i64 %lparam, 16
  %h1 = and i64 %h0, 65535
  %w32 = trunc i64 %w0 to i32
  %h32 = trunc i64 %h1 to i32
  %w = call i32 @lml_iclamp(i32 %w32, i32 1, i32 10000)
  %h = call i32 @lml_iclamp(i32 %h32, i32 1, i32 10000)
  store i32 %w, ptr @g_popup_pw, align 4
  store i32 %h, ptr @g_popup_ph, align 4
  %dpi_i = call i32 @GetDpiForWindow(ptr %hwnd)
  %dpi_c = call i32 @lml_iclamp(i32 %dpi_i, i32 96, i32 960)
  %dpi_f = sitofp i32 %dpi_c to float
  store float %dpi_f, ptr @g_popup_dpi, align 4
  call void @render_resize(i32 %w, i32 %h)
  ret void
}

define internal void @on_dpi_changed(ptr %hwnd, i64 %wparam, i64 %lparam) nounwind {
  %d0 = and i64 %wparam, 65535
  %d32 = trunc i64 %d0 to i32
  %dc = call i32 @lml_iclamp(i32 %d32, i32 96, i32 960)
  %df = sitofp i32 %dc to float
  store float %df, ptr @g_popup_dpi, align 4
  %sc = fdiv float %df, 9.600000e+01
  %wf = fmul float 3.480000e+02, %sc
  %lh = load float, ptr @g_popup_lh, align 4
  %hf = fmul float %lh, %sc
  %w0 = call i32 @lml_ceil_f32_to_i32_saturating(float %wf)
  %h0 = call i32 @lml_ceil_f32_to_i32_saturating(float %hf)
  %w = call i32 @lml_iclamp(i32 %w0, i32 1, i32 10000)
  %h = call i32 @lml_iclamp(i32 %h0, i32 1, i32 10000)
  call void @render_resize(i32 %w, i32 %h)

  %sug = inttoptr i64 %lparam to ptr
  %xp = getelementptr %struct.Rect, ptr %sug, i64 0, i32 0
  %yp = getelementptr %struct.Rect, ptr %sug, i64 0, i32 1
  %x = load i32, ptr %xp, align 4
  %y = load i32, ptr %yp, align 4
  %swp = call i32 @SetWindowPos(ptr %hwnd, ptr null, i32 %x, i32 %y, i32 %w, i32 %h, i32 20) ; SWP_NOZORDER|SWP_NOACTIVATE
  call void @popup_invalidate()
  ret void
}

define internal void @on_lbutton_down(ptr %hwnd, i64 %lparam) nounwind {
entry:
  %layout = alloca %struct.PopupLayout, align 4
  %row = alloca %struct.RowLayout, align 4
  %sbl = alloca %struct.ScrollbarLayout, align 4
  %hit_idx = alloca i32, align 4
  %id_copy = alloca [160 x i16], align 2

  %x_px = call i32 @unpack_x(i64 %lparam)
  %y_px = call i32 @unpack_y(i64 %lparam)
  %x = call float @px_to_dip(i32 %x_px)
  %y = call float @px_to_dip(i32 %y_px)

  %lh = load float, ptr @g_popup_lh, align 4
  %cnt = load i32, ptr @g_monitor_count, align 4
  %rf = load i32, ptr @g_popup_refreshing, align 4
  %scr = load float, ptr @g_popup_scroll, align 4
  call void @layout_compute(float %lh, i32 %cnt, ptr %layout)
  %hk = call i32 @layout_hit_test(ptr %layout, float %x, float %y, i32 %cnt, i32 %rf, float %scr, ptr %hit_idx)
  %hi = load i32, ptr %hit_idx, align 4
  store i32 0, ptr @g_popup_show_ring, align 4

  switch i32 %hk, label %done [
    i32 1, label %hit_slider
    i32 2, label %hit_button
    i32 3, label %hit_sb
  ]

hit_slider:
  %valid_s = icmp slt i32 %hi, %cnt
  br i1 %valid_s, label %do_slider, label %done
do_slider:
  store i32 1, ptr @g_popup_prs_k, align 4
  store i32 %hi, ptr @g_popup_prs_i, align 4
  store i32 1, ptr @g_popup_hov_k, align 4
  store i32 %hi, ptr @g_popup_hov_i, align 4
  store i32 1, ptr @g_popup_foc_k, align 4
  store i32 %hi, ptr @g_popup_foc_i, align 4
  call void @layout_row(ptr %layout, i32 %hi, float %scr, ptr %row)
  %tlp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 3
  %trp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 4
  %tl = load float, ptr %tlp, align 4
  %tr = load float, ptr %trp, align 4
  %val = call i32 @layout_slider_value(float %x, float %tl, float %tr)
  %cap1 = call ptr @SetCapture(ptr %hwnd)
  %same = call i32 @popup_slider_already_at(i32 %hi, i32 %val)
  %chg = icmp eq i32 %same, 0
  br i1 %chg, label %emit_br, label %rep_sl
emit_br:
  %hi64 = zext i32 %hi to i64
  %idp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %hi64, i32 0, i64 0
  %cp = call i32 @lml_wstr_copy(ptr %id_copy, i32 160, ptr %idp)
  call void @app_on_brightness_changed(ptr %id_copy, i32 %val)
  br label %rep_sl
rep_sl:
  call void @popup_invalidate()
  ret void

hit_button:
  %en = call i32 @popup_button_enabled(i32 %hi)
  %is_en = icmp ne i32 %en, 0
  br i1 %is_en, label %do_btn, label %done
do_btn:
  store i32 2, ptr @g_popup_prs_k, align 4
  store i32 %hi, ptr @g_popup_prs_i, align 4
  store i32 2, ptr @g_popup_hov_k, align 4
  store i32 %hi, ptr @g_popup_hov_i, align 4
  store i32 2, ptr @g_popup_foc_k, align 4
  store i32 %hi, ptr @g_popup_foc_i, align 4
  %cap2 = call ptr @SetCapture(ptr %hwnd)
  call void @popup_invalidate()
  ret void

hit_sb:
  %has_sb = call i32 @layout_scrollbar(ptr %layout, float %scr, ptr %sbl)
  %sb_ok = icmp ne i32 %has_sb, 0
  br i1 %sb_ok, label %do_sb, label %done
do_sb:
  store i32 3, ptr @g_popup_prs_k, align 4
  store i32 0, ptr @g_popup_prs_i, align 4
  store i32 3, ptr @g_popup_hov_k, align 4
  store i32 0, ptr @g_popup_hov_i, align 4
  %thm = getelementptr %struct.ScrollbarLayout, ptr %sbl, i64 0, i32 2
  %th_l = load float, ptr %thm, align 4
  %th_tp = getelementptr %struct.RectF, ptr %thm, i64 0, i32 1
  %th_bp = getelementptr %struct.RectF, ptr %thm, i64 0, i32 3
  %th_t = load float, ptr %th_tp, align 4
  %th_b = load float, ptr %th_bp, align 4
  %in_thm = call i32 @layout_rect_contains(ptr %thm, float %th_l, float %y)
  %on_thm = icmp ne i32 %in_thm, 0
  br i1 %on_thm, label %grab_in, label %grab_jump
grab_in:
  %off = fsub float %y, %th_t
  store float %off, ptr @g_popup_sb_grab, align 4
  br label %sb_fin
grab_jump:
  %th_h = fsub float %th_b, %th_t
  %half = fmul float %th_h, 5.000000e-01
  store float %half, ptr @g_popup_sb_grab, align 4
  %want_top = fsub float %y, %half
  %nscr = call float @layout_scroll_for_thumb(float %want_top, ptr %sbl)
  store float %nscr, ptr @g_popup_scroll, align 4
  br label %sb_fin
sb_fin:
  %cap3 = call ptr @SetCapture(ptr %hwnd)
  call void @popup_invalidate()
  ret void

done:
  ret void
}

define internal void @on_mouse_move(ptr %hwnd, i64 %lparam) nounwind {
entry:
  %layout = alloca %struct.PopupLayout, align 4
  %row = alloca %struct.RowLayout, align 4
  %sbl = alloca %struct.ScrollbarLayout, align 4
  %tme = alloca [24 x i8], align 8
  %hit_idx = alloca i32, align 4
  %id_copy = alloca [160 x i16], align 2

  %trk = load i32, ptr @g_popup_trk_leave, align 4
  %need_trk = icmp eq i32 %trk, 0
  br i1 %need_trk, label %reg_leave, label %proc
reg_leave:
  store i32 1, ptr @g_popup_trk_leave, align 4
  %z = call ptr @memset(ptr %tme, i32 0, i64 24)
  store i32 24, ptr %tme, align 4
  %f4 = getelementptr i8, ptr %tme, i64 4
  store i32 2, ptr %f4, align 4 ; TME_LEAVE = 2
  %f8 = getelementptr i8, ptr %tme, i64 8
  store ptr %hwnd, ptr %f8, align 8
  %tme_res = call i32 @TrackMouseEvent(ptr %tme)
  br label %proc

proc:
  %x_px = call i32 @unpack_x(i64 %lparam)
  %y_px = call i32 @unpack_y(i64 %lparam)
  %x = call float @px_to_dip(i32 %x_px)
  %y = call float @px_to_dip(i32 %y_px)

  %lh = load float, ptr @g_popup_lh, align 4
  %cnt = load i32, ptr @g_monitor_count, align 4
  %rf = load i32, ptr @g_popup_refreshing, align 4
  %scr = load float, ptr @g_popup_scroll, align 4
  call void @layout_compute(float %lh, i32 %cnt, ptr %layout)

  %pk = load i32, ptr @g_popup_prs_k, align 4
  %pi = load i32, ptr @g_popup_prs_i, align 4
  %is_psl = icmp eq i32 %pk, 1
  br i1 %is_psl, label %drag_slider, label %chk_psb

drag_slider:
  %not_rf = icmp eq i32 %rf, 0
  %in_b = icmp slt i32 %pi, %cnt
  %ok_ds = and i1 %not_rf, %in_b
  br i1 %ok_ds, label %do_drag_sl, label %done
do_drag_sl:
  call void @layout_row(ptr %layout, i32 %pi, float %scr, ptr %row)
  %tlp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 3
  %trp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 4
  %tl = load float, ptr %tlp, align 4
  %tr = load float, ptr %trp, align 4
  %val = call i32 @layout_slider_value(float %x, float %tl, float %tr)
  %same = call i32 @popup_slider_already_at(i32 %pi, i32 %val)
  %chg = icmp eq i32 %same, 0
  br i1 %chg, label %emit_mv, label %done
emit_mv:
  %pi64 = zext i32 %pi to i64
  %idp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %pi64, i32 0, i64 0
  %cp = call i32 @lml_wstr_copy(ptr %id_copy, i32 160, ptr %idp)
  call void @app_on_brightness_changed(ptr %id_copy, i32 %val)
  ret void

chk_psb:
  %is_psb = icmp eq i32 %pk, 3
  br i1 %is_psb, label %drag_sb, label %update_hover

drag_sb:
  %has_sb = call i32 @layout_scrollbar(ptr %layout, float %scr, ptr %sbl)
  %sb_ok = icmp ne i32 %has_sb, 0
  br i1 %sb_ok, label %do_drag_sb, label %done
do_drag_sb:
  %grab = load float, ptr @g_popup_sb_grab, align 4
  %wt = fsub float %y, %grab
  %next = call float @layout_scroll_for_thumb(float %wt, ptr %sbl)
  %diff = fsub float %next, %scr
  %adiff = call float @llvm.fabs.f32(float %diff)
  %moved = fcmp ogt float %adiff, 0x3FB99999A0000000 ; 0.1
  br i1 %moved, label %set_scr, label %done
set_scr:
  store float %next, ptr @g_popup_scroll, align 4
  call void @popup_invalidate()
  ret void

update_hover:
  %nhk = call i32 @layout_hit_test(ptr %layout, float %x, float %y, i32 %cnt, i32 %rf, float %scr, ptr %hit_idx)
  %nhi = load i32, ptr %hit_idx, align 4
  %ohk = load i32, ptr @g_popup_hov_k, align 4
  %ohi = load i32, ptr @g_popup_hov_i, align 4
  %d1 = icmp ne i32 %nhk, %ohk
  %d2 = icmp ne i32 %nhi, %ohi
  %changed = or i1 %d1, %d2
  br i1 %changed, label %set_hov, label %done
set_hov:
  store i32 %nhk, ptr @g_popup_hov_k, align 4
  store i32 %nhi, ptr @g_popup_hov_i, align 4
  call void @popup_invalidate()
  br label %done
done:
  ret void
}

define internal void @on_lbutton_up(ptr %hwnd, i64 %lparam) nounwind {
entry:
  %layout = alloca %struct.PopupLayout, align 4
  %hit_idx = alloca i32, align 4

  %pk = load i32, ptr @g_popup_prs_k, align 4
  %pi = load i32, ptr @g_popup_prs_i, align 4
  store i32 0, ptr @g_popup_prs_k, align 4
  store i32 0, ptr @g_popup_prs_i, align 4

  %x_px = call i32 @unpack_x(i64 %lparam)
  %y_px = call i32 @unpack_y(i64 %lparam)
  %x = call float @px_to_dip(i32 %x_px)
  %y = call float @px_to_dip(i32 %y_px)

  %lh = load float, ptr @g_popup_lh, align 4
  %cnt = load i32, ptr @g_monitor_count, align 4
  %rf = load i32, ptr @g_popup_refreshing, align 4
  %scr = load float, ptr @g_popup_scroll, align 4
  call void @layout_compute(float %lh, i32 %cnt, ptr %layout)
  %hk = call i32 @layout_hit_test(ptr %layout, float %x, float %y, i32 %cnt, i32 %rf, float %scr, ptr %hit_idx)
  %hi = load i32, ptr %hit_idx, align 4
  store i32 %hk, ptr @g_popup_hov_k, align 4
  store i32 %hi, ptr @g_popup_hov_i, align 4

  %had_prs = icmp ne i32 %pk, 0
  br i1 %had_prs, label %rel_cap, label %check_btn
rel_cap:
  %rc = call i32 @ReleaseCapture()
  br label %check_btn

check_btn:
  %was_btn = icmp eq i32 %pk, 2
  %still_btn = icmp eq i32 %hk, 2
  %same_btn = icmp eq i32 %pi, %hi
  %b1 = and i1 %was_btn, %still_btn
  %b2 = and i1 %b1, %same_btn
  br i1 %b2, label %chk_en, label %fin
chk_en:
  %en = call i32 @popup_button_enabled(i32 %pi)
  %ok_en = icmp ne i32 %en, 0
  br i1 %ok_en, label %do_trig, label %fin
do_trig:
  call void @popup_trigger_button(i32 %pi)
  br label %fin

fin:
  br i1 %had_prs, label %rep, label %done
rep:
  call void @popup_invalidate()
  br label %done
done:
  ret void
}

define internal void @on_mouse_wheel(ptr %hwnd, i64 %wparam, i64 %lparam) nounwind {
entry:
  %pt = alloca %struct.Point, align 4
  %layout = alloca %struct.PopupLayout, align 4
  %sbl = alloca %struct.ScrollbarLayout, align 4
  %hit_idx = alloca i32, align 4
  %id_copy = alloca [160 x i16], align 2

  %w_hi = lshr i64 %wparam, 16
  %d16 = trunc i64 %w_hi to i16
  %delta = sext i16 %d16 to i32
  %is_z = icmp eq i32 %delta, 0
  br i1 %is_z, label %done, label %map_pt

map_pt:
  %sx = call i32 @unpack_x(i64 %lparam)
  %sy = call i32 @unpack_y(i64 %lparam)
  store i32 %sx, ptr %pt, align 4
  %pyp = getelementptr %struct.Point, ptr %pt, i64 0, i32 1
  store i32 %sy, ptr %pyp, align 4
  %sc = call i32 @ScreenToClient(ptr %hwnd, ptr %pt)
  %cx = load i32, ptr %pt, align 4
  %cy = load i32, ptr %pyp, align 4
  %x = call float @px_to_dip(i32 %cx)
  %y = call float @px_to_dip(i32 %cy)

  %lh = load float, ptr @g_popup_lh, align 4
  %cnt = load i32, ptr @g_monitor_count, align 4
  %rf = load i32, ptr @g_popup_refreshing, align 4
  %scr = load float, ptr @g_popup_scroll, align 4
  call void @layout_compute(float %lh, i32 %cnt, ptr %layout)
  %hk = call i32 @layout_hit_test(ptr %layout, float %x, float %y, i32 %cnt, i32 %rf, float %scr, ptr %hit_idx)
  %hi = load i32, ptr %hit_idx, align 4

  %is_sl = icmp eq i32 %hk, 1
  %not_rf = icmp eq i32 %rf, 0
  %in_b = icmp slt i32 %hi, %cnt
  %sl1 = and i1 %is_sl, %not_rf
  %do_sl = and i1 %sl1, %in_b
  br i1 %do_sl, label %wheel_slider, label %chk_list

wheel_slider:
  %hi64 = zext i32 %hi to i64
  %wp = getelementptr [16 x i32], ptr @g_popup_wheels, i64 0, i64 %hi64
  %steps = call i32 @wheel_accumulate(ptr %wp, i32 %delta)
  %has_st = icmp ne i32 %steps, 0
  br i1 %has_st, label %emit_wh, label %done
emit_wh:
  %idp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %hi64, i32 0, i64 0
  %cp = call i32 @lml_wstr_copy(ptr %id_copy, i32 160, ptr %idp)
  call void @app_on_brightness_scrolled(ptr %id_copy, i32 %steps)
  ret void

chk_list:
  %msp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 9
  %ms = load float, ptr %msp, align 4
  %has_scr = fcmp ogt float %ms, 0.0
  %can_list = and i1 %not_rf, %has_scr
  br i1 %can_list, label %chk_over, label %done

chk_over:
  %vp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2
  %in_vp = call i32 @layout_rect_contains(ptr %vp, float %x, float %y)
  %over_vp = icmp ne i32 %in_vp, 0
  br i1 %over_vp, label %do_scroll, label %chk_over_sb
chk_over_sb:
  %has_sb = call i32 @layout_scrollbar(ptr %layout, float %scr, ptr %sbl)
  %sb_ok = icmp ne i32 %has_sb, 0
  br i1 %sb_ok, label %chk_sb_hit, label %done
chk_sb_hit:
  %sbh = getelementptr %struct.ScrollbarLayout, ptr %sbl, i64 0, i32 1
  %in_sb = call i32 @layout_rect_contains(ptr %sbh, float %x, float %y)
  %over_sb = icmp ne i32 %in_sb, 0
  br i1 %over_sb, label %do_scroll, label %done

do_scroll:
  %df = sitofp i32 %delta to float
  %notches = fdiv float %df, 1.200000e+02
  %step = fmul float %notches, 4.100000e+01 ; LIST_SCROLL_PIXELS_PER_NOTCH
  %raw = fsub float %scr, %step
  %next = call float @lml_fclamp(float %raw, float 0.0, float %ms)
  %diff = fsub float %next, %scr
  %adiff = call float @llvm.fabs.f32(float %diff)
  %moved = fcmp ogt float %adiff, 0x3FB99999A0000000 ; 0.1
  br i1 %moved, label %apply_scr, label %done
apply_scr:
  store float %next, ptr @g_popup_scroll, align 4
  %nhk = call i32 @layout_hit_test(ptr %layout, float %x, float %y, i32 %cnt, i32 %rf, float %next, ptr %hit_idx)
  %nhi = load i32, ptr %hit_idx, align 4
  store i32 %nhk, ptr @g_popup_hov_k, align 4
  store i32 %nhi, ptr @g_popup_hov_i, align 4
  call void @popup_invalidate()
  br label %done
done:
  ret void
}

define internal void @on_key_down(ptr %hwnd, i64 %wparam) nounwind {
entry:
  %targets = alloca [20 x %struct.FocusEntry], align 4
  %layout = alloca %struct.PopupLayout, align 4
  %id_copy = alloca [160 x i16], align 2

  %key = trunc i64 %wparam to i32
  switch i32 %key, label %done [
    i32 27, label %k_esc
    i32 9,  label %k_tab
    i32 37, label %k_sl
    i32 38, label %k_sl
    i32 39, label %k_sl
    i32 40, label %k_sl
    i32 33, label %k_sl
    i32 34, label %k_sl
    i32 36, label %k_sl
    i32 35, label %k_sl
    i32 32, label %k_act
    i32 13, label %k_act
  ]

k_esc:
  %had_cap = call i32 @popup_mark_hidden()
  %rel = icmp ne i32 %had_cap, 0
  br i1 %rel, label %esc_rel, label %esc_hide
esc_rel:
  %rc = call i32 @ReleaseCapture()
  br label %esc_hide
esc_hide:
  %sw = call i32 @ShowWindow(ptr %hwnd, i32 0)
  call void @app_on_popup_closed()
  ret void

k_tab:
  %sh = call i16 @GetKeyState(i32 16) ; VK_SHIFT
  %back = icmp slt i16 %sh, 0
  %nt = call i32 @popup_build_focus_targets(ptr %targets)
  %empty = icmp sle i32 %nt, 0
  br i1 %empty, label %done, label %find_cur

find_cur:
  %cfk = load i32, ptr @g_popup_foc_k, align 4
  %cfi = load i32, ptr @g_popup_foc_i, align 4
  br label %floop
floop:
  %i = phi i32 [ 0, %find_cur ], [ %i1, %fnext ]
  %i64 = zext i32 %i to i64
  %tkp = getelementptr [20 x %struct.FocusEntry], ptr %targets, i64 0, i64 %i64, i32 0
  %tip = getelementptr [20 x %struct.FocusEntry], ptr %targets, i64 0, i64 %i64, i32 1
  %tk = load i32, ptr %tkp, align 4
  %ti = load i32, ptr %tip, align 4
  %mk = icmp eq i32 %tk, %cfk
  %mi = icmp eq i32 %ti, %cfi
  %hit = and i1 %mk, %mi
  br i1 %hit, label %got_pos, label %fnext
fnext:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %nt
  br i1 %more, label %floop, label %no_pos

got_pos:
  %p_fwd0 = add i32 %i, 1
  %p_fwd = srem i32 %p_fwd0, %nt
  %p_bwd0 = add i32 %i, %nt
  %p_bwd1 = sub i32 %p_bwd0, 1
  %p_bwd = srem i32 %p_bwd1, %nt
  %pos1 = select i1 %back, i32 %p_bwd, i32 %p_fwd
  br label %apply_tab

no_pos:
  %last = sub i32 %nt, 1
  %pos2 = select i1 %back, i32 %last, i32 0
  br label %apply_tab

apply_tab:
  %npos = phi i32 [ %pos1, %got_pos ], [ %pos2, %no_pos ]
  %np64 = zext i32 %npos to i64
  %nkp = getelementptr [20 x %struct.FocusEntry], ptr %targets, i64 0, i64 %np64, i32 0
  %nip = getelementptr [20 x %struct.FocusEntry], ptr %targets, i64 0, i64 %np64, i32 1
  %nk = load i32, ptr %nkp, align 4
  %ni = load i32, ptr %nip, align 4
  store i32 %nk, ptr @g_popup_foc_k, align 4
  store i32 %ni, ptr @g_popup_foc_i, align 4
  store i32 1, ptr @g_popup_show_ring, align 4
  %is_fsl = icmp eq i32 %nk, 1
  br i1 %is_fsl, label %rev_tab, label %rep_tab
rev_tab:
  %lh1 = load float, ptr @g_popup_lh, align 4
  %cnt1 = load i32, ptr @g_monitor_count, align 4
  call void @layout_compute(float %lh1, i32 %cnt1, ptr %layout)
  %vtp1 = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2, i32 1
  %vbp1 = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2, i32 3
  %msp1 = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 9
  %vt1 = load float, ptr %vtp1, align 4
  %vb1 = load float, ptr %vbp1, align 4
  %bh1 = fsub float %vb1, %vt1
  %ms1 = load float, ptr %msp1, align 4
  %cs1 = load float, ptr @g_popup_scroll, align 4
  %ns1 = call float @layout_scroll_reveal_row(i32 %ni, float %cs1, float %bh1, float %ms1)
  store float %ns1, ptr @g_popup_scroll, align 4
  br label %rep_tab
rep_tab:
  call void @popup_invalidate()
  ret void

k_sl:
  %sfk = load i32, ptr @g_popup_foc_k, align 4
  %sfi = load i32, ptr @g_popup_foc_i, align 4
  %rf = load i32, ptr @g_popup_refreshing, align 4
  %cnt2 = load i32, ptr @g_monitor_count, align 4
  %c1 = icmp eq i32 %sfk, 1
  %c2 = icmp eq i32 %rf, 0
  %c3 = icmp slt i32 %sfi, %cnt2
  %c12 = and i1 %c1, %c2
  %ok_sl = and i1 %c12, %c3
  br i1 %ok_sl, label %do_k_sl, label %done
do_k_sl:
  store i32 1, ptr @g_popup_show_ring, align 4
  %lh2 = load float, ptr @g_popup_lh, align 4
  call void @layout_compute(float %lh2, i32 %cnt2, ptr %layout)
  %vtp2 = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2, i32 1
  %vbp2 = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2, i32 3
  %msp2 = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 9
  %vt2 = load float, ptr %vtp2, align 4
  %vb2 = load float, ptr %vbp2, align 4
  %bh2 = fsub float %vb2, %vt2
  %ms2 = load float, ptr %msp2, align 4
  %cs2 = load float, ptr @g_popup_scroll, align 4
  %ns2 = call float @layout_scroll_reveal_row(i32 %sfi, float %cs2, float %bh2, float %ms2)
  store float %ns2, ptr @g_popup_scroll, align 4

  %sfi64 = zext i32 %sfi to i64
  %idp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %sfi64, i32 0, i64 0
  %cp = call i32 @lml_wstr_copy(ptr %id_copy, i32 160, ptr %idp)
  switch i32 %key, label %rep_ksl [
    i32 37, label %ks_m1 ; VK_LEFT
    i32 40, label %ks_m1 ; VK_DOWN
    i32 39, label %ks_p1 ; VK_RIGHT
    i32 38, label %ks_p1 ; VK_UP
    i32 34, label %ks_m2 ; VK_NEXT (PageDown)
    i32 33, label %ks_p2 ; VK_PRIOR (PageUp)
    i32 36, label %ks_0  ; VK_HOME
    i32 35, label %ks_100 ; VK_END
  ]
ks_m1:
  call void @app_on_brightness_scrolled(ptr %id_copy, i32 -1)
  br label %rep_ksl
ks_p1:
  call void @app_on_brightness_scrolled(ptr %id_copy, i32 1)
  br label %rep_ksl
ks_m2:
  call void @app_on_brightness_scrolled(ptr %id_copy, i32 -2)
  br label %rep_ksl
ks_p2:
  call void @app_on_brightness_scrolled(ptr %id_copy, i32 2)
  br label %rep_ksl
ks_0:
  call void @app_on_brightness_changed(ptr %id_copy, i32 0)
  br label %rep_ksl
ks_100:
  call void @app_on_brightness_changed(ptr %id_copy, i32 100)
  br label %rep_ksl
rep_ksl:
  call void @popup_invalidate()
  ret void

k_act:
  %afk = load i32, ptr @g_popup_foc_k, align 4
  %afi = load i32, ptr @g_popup_foc_i, align 4
  %is_fb = icmp eq i32 %afk, 2
  br i1 %is_fb, label %chk_act_en, label %done
chk_act_en:
  %en = call i32 @popup_button_enabled(i32 %afi)
  %ok_en = icmp ne i32 %en, 0
  br i1 %ok_en, label %do_act, label %done
do_act:
  store i32 1, ptr @g_popup_show_ring, align 4
  call void @popup_trigger_button(i32 %afi)
  call void @popup_invalidate()
  ret void

done:
  ret void
}

define internal i64 @popup_wnd_proc(ptr %hwnd, i32 %msg, i64 %wparam, i64 %lparam) nounwind {
entry:
  switch i32 %msg, label %def [
    i32 20,  label %m_erase   ; WM_ERASEBKGND
    i32 15,  label %m_paint   ; WM_PAINT
    i32 5,   label %m_size    ; WM_SIZE
    i32 736, label %m_dpi     ; WM_DPICHANGED
    i32 513, label %m_ldn     ; WM_LBUTTONDOWN
    i32 512, label %m_mmv     ; WM_MOUSEMOVE
    i32 514, label %m_lup     ; WM_LBUTTONUP
    i32 533, label %m_cap     ; WM_CAPTURECHANGED
    i32 675, label %m_leave   ; WM_MOUSELEAVE
    i32 522, label %m_wheel   ; WM_MOUSEWHEEL
    i32 256, label %m_key     ; WM_KEYDOWN
    i32 16,  label %m_close   ; WM_CLOSE
  ]
m_erase:
  ret i64 1
m_paint:
  call void @on_paint(ptr %hwnd)
  ret i64 0
m_size:
  call void @on_size(ptr %hwnd, i64 %lparam)
  ret i64 0
m_dpi:
  call void @on_dpi_changed(ptr %hwnd, i64 %wparam, i64 %lparam)
  ret i64 0
m_ldn:
  call void @on_lbutton_down(ptr %hwnd, i64 %lparam)
  ret i64 0
m_mmv:
  call void @on_mouse_move(ptr %hwnd, i64 %lparam)
  ret i64 0
m_lup:
  call void @on_lbutton_up(ptr %hwnd, i64 %lparam)
  ret i64 0
m_cap:
  %pk = load i32, ptr @g_popup_prs_k, align 4
  store i32 0, ptr @g_popup_prs_k, align 4
  store i32 0, ptr @g_popup_prs_i, align 4
  %had_p = icmp ne i32 %pk, 0
  br i1 %had_p, label %cap_rep, label %ret0
cap_rep:
  call void @popup_invalidate()
  ret i64 0
m_leave:
  store i32 0, ptr @g_popup_trk_leave, align 4
  %hk = load i32, ptr @g_popup_hov_k, align 4
  store i32 0, ptr @g_popup_hov_k, align 4
  store i32 0, ptr @g_popup_hov_i, align 4
  %had_h = icmp ne i32 %hk, 0
  br i1 %had_h, label %lv_rep, label %ret0
lv_rep:
  call void @popup_invalidate()
  ret i64 0
m_wheel:
  call void @on_mouse_wheel(ptr %hwnd, i64 %wparam, i64 %lparam)
  ret i64 0
m_key:
  call void @on_key_down(ptr %hwnd, i64 %wparam)
  ret i64 0
m_close:
  %hc = call i32 @popup_mark_hidden()
  %rel = icmp ne i32 %hc, 0
  br i1 %rel, label %cl_rel, label %cl_hide
cl_rel:
  %rc = call i32 @ReleaseCapture()
  br label %cl_hide
cl_hide:
  %sw = call i32 @ShowWindow(ptr %hwnd, i32 0)
  call void @app_on_popup_closed()
  ret i64 0
ret0:
  ret i64 0
def:
  %r = call i64 @DefWindowProcW(ptr %hwnd, i32 %msg, i64 %wparam, i64 %lparam)
  ret i64 %r
}

; ============================================================================
; Public PopupController API
; ============================================================================

define dso_local void @popup_set_icons(ptr %large_ic, ptr %small_ic) nounwind {
  store ptr %large_ic, ptr @g_popup_icon_large, align 8
  store ptr %small_ic, ptr @g_popup_icon_small, align 8
  ret void
}

define dso_local i32 @popup_is_open() nounwind {
  %h = load ptr, ptr @g_popup_hwnd, align 8
  %v = load i32, ptr @g_popup_visible, align 4
  %ok1 = icmp ne ptr %h, null
  %ok2 = icmp ne i32 %v, 0
  %ok = and i1 %ok1, %ok2
  %r = zext i1 %ok to i32
  ret i32 %r
}

define dso_local i32 @popup_should_suppress_tray_toggle(i32 %has_hide, i64 %hide_id, i64 %latest_id) nounwind {
  %h = icmp ne i32 %has_hide, 0
  %eq = icmp eq i64 %hide_id, %latest_id
  %s = and i1 %h, %eq
  %r = zext i1 %s to i32
  ret i32 %r
}

define dso_local i32 @popup_should_toggle_on_tray_click() nounwind {
  call void @popup_poll_outside_click()
  %has = load i32, ptr @g_popup_has_hide_click, align 4
  %hid = load i64, ptr @g_popup_hide_click_id, align 8
  store i32 0, ptr @g_popup_has_hide_click, align 4
  %latest = call i64 @mouse_watcher_latest_click_id()
  %sup = call i32 @popup_should_suppress_tray_toggle(i32 %has, i64 %hid, i64 %latest)
  %tog = icmp eq i32 %sup, 0
  %r = zext i1 %tog to i32
  ret i32 %r
}

define internal void @start_outside_watcher() nounwind {
  store i32 0, ptr @g_popup_has_hide_click, align 4
  call void @mouse_watcher_set_watching(i32 1)
  %np = call i32 @mouse_watcher_needs_polling()
  %do_p = icmp ne i32 %np, 0
  br i1 %do_p, label %start_tm, label %done
start_tm:
  call void @tray_start_timer(i32 2, i32 16) ; TIMER_OUTSIDE_CLICK=2, 16ms
  br label %done
done:
  ret void
}

define internal void @stop_outside_watcher() nounwind {
  call void @tray_stop_timer(i32 2)
  call void @mouse_watcher_set_watching(i32 0)
  ret void
}

define internal i32 @popup_create_window(ptr %pl) nounwind {
entry:
  %wc = alloca [72 x i8], align 8
  %client = alloca %struct.Rect, align 4
  %inst = call ptr @GetModuleHandleW(ptr null)
  %reg = load i32, ptr @g_popup_class_reg, align 4
  %is_reg = icmp ne i32 %reg, 0
  br i1 %is_reg, label %create, label %do_reg

do_reg:
  %z = call ptr @memset(ptr %wc, i32 0, i64 72)
  store i32 3, ptr %wc, align 4 ; CS_HREDRAW | CS_VREDRAW
  %p8 = getelementptr i8, ptr %wc, i64 8
  store ptr @popup_wnd_proc, ptr %p8, align 8
  %p24 = getelementptr i8, ptr %wc, i64 24
  store ptr %inst, ptr %p24, align 8
  %cur = call ptr @LoadCursorW(ptr null, ptr inttoptr (i64 32512 to ptr)) ; IDC_ARROW
  %p40 = getelementptr i8, ptr %wc, i64 40
  store ptr %cur, ptr %p40, align 8
  %p64 = getelementptr i8, ptr %wc, i64 64
  store ptr @w_popup_class, ptr %p64, align 8
  %atom = call i16 @RegisterClassW(ptr %wc)
  store i32 1, ptr @g_popup_class_reg, align 4
  br label %create

create:
  %xp = getelementptr %struct.PopupPlacement, ptr %pl, i64 0, i32 0
  %yp = getelementptr %struct.PopupPlacement, ptr %pl, i64 0, i32 1
  %wp = getelementptr %struct.PopupPlacement, ptr %pl, i64 0, i32 2
  %hp = getelementptr %struct.PopupPlacement, ptr %pl, i64 0, i32 3
  %lhp = getelementptr %struct.PopupPlacement, ptr %pl, i64 0, i32 4
  %x = load i32, ptr %xp, align 4
  %y = load i32, ptr %yp, align 4
  %w = load i32, ptr %wp, align 4
  %h = load i32, ptr %hp, align 4
  %lh = load float, ptr %lhp, align 4

  ; WS_EX_TOPMOST|WS_EX_TOOLWINDOW = 136, WS_POPUP = -2147483648
  %hwnd = call ptr @CreateWindowExW(i32 136, ptr @w_popup_class, ptr @w_popup_title, i32 -2147483648, i32 %x, i32 %y, i32 %w, i32 %h, ptr null, ptr null, ptr %inst, ptr null)
  %ok = icmp ne ptr %hwnd, null
  br i1 %ok, label %init_win, label %fail

init_win:
  store ptr %hwnd, ptr @g_popup_hwnd, align 8
  %il = load ptr, ptr @g_popup_icon_large, align 8
  %is = load ptr, ptr @g_popup_icon_small, align 8
  %hil = icmp ne ptr %il, null
  br i1 %hil, label %set_il, label %chk_is
set_il:
  %il_i = ptrtoint ptr %il to i64
  %m1 = call i64 @SendMessageW(ptr %hwnd, i32 128, i64 1, i64 %il_i) ; WM_SETICON, ICON_BIG
  br label %chk_is
chk_is:
  %his = icmp ne ptr %is, null
  br i1 %his, label %set_is, label %set_dwm
set_is:
  %is_i = ptrtoint ptr %is to i64
  %m2 = call i64 @SendMessageW(ptr %hwnd, i32 128, i64 0, i64 %is_i) ; WM_SETICON, ICON_SMALL
  br label %set_dwm

set_dwm:
  %dm = load i32, ptr @g_popup_dark, align 4
  %rnd = call i32 @lml_dwm_apply_window(ptr %hwnd, i32 %dm, i32 2, i32 -2)
  store i32 %rnd, ptr @g_popup_dwm_round, align 4

  %dpi_i = call i32 @GetDpiForWindow(ptr %hwnd)
  %dpi_c = call i32 @lml_iclamp(i32 %dpi_i, i32 96, i32 960)
  %dpi_f = sitofp i32 %dpi_c to float
  store float %dpi_f, ptr @g_popup_dpi, align 4

  %gc = call i32 @GetClientRect(ptr %hwnd, ptr %client)
  %cl = load i32, ptr %client, align 4
  %ctp = getelementptr %struct.Rect, ptr %client, i64 0, i32 1
  %crp = getelementptr %struct.Rect, ptr %client, i64 0, i32 2
  %cbp = getelementptr %struct.Rect, ptr %client, i64 0, i32 3
  %ct = load i32, ptr %ctp, align 4
  %cr = load i32, ptr %crp, align 4
  %cb = load i32, ptr %cbp, align 4
  %cw0 = sub i32 %cr, %cl
  %ch0 = sub i32 %cb, %ct
  %cw = call i32 @lml_iclamp(i32 %cw0, i32 1, i32 10000)
  %ch = call i32 @lml_iclamp(i32 %ch0, i32 1, i32 10000)
  store i32 %cw, ptr @g_popup_pw, align 4
  store i32 %ch, ptr @g_popup_ph, align 4
  store float %lh, ptr @g_popup_lh, align 4

  %zwh = call ptr @memset(ptr @g_popup_wheels, i32 0, i64 64)
  %cnt = load i32, ptr @g_monitor_count, align 4
  store i32 %cnt, ptr @g_popup_prev_cnt, align 4
  store float 0.0, ptr @g_popup_scroll, align 4
  store i32 0, ptr @g_popup_hov_k, align 4
  store i32 0, ptr @g_popup_prs_k, align 4
  store i32 0, ptr @g_popup_foc_k, align 4
  store i32 0, ptr @g_popup_show_ring, align 4
  store i32 0, ptr @g_popup_trk_leave, align 4
  ret i32 1

fail:
  ret i32 0
}

define internal void @popup_apply_placement(ptr %pl) nounwind {
entry:
  %layout = alloca %struct.PopupLayout, align 4
  %h = load ptr, ptr @g_popup_hwnd, align 8
  %ok = icmp ne ptr %h, null
  br i1 %ok, label %apply, label %done
apply:
  %xp = getelementptr %struct.PopupPlacement, ptr %pl, i64 0, i32 0
  %yp = getelementptr %struct.PopupPlacement, ptr %pl, i64 0, i32 1
  %wp = getelementptr %struct.PopupPlacement, ptr %pl, i64 0, i32 2
  %hp = getelementptr %struct.PopupPlacement, ptr %pl, i64 0, i32 3
  %lhp = getelementptr %struct.PopupPlacement, ptr %pl, i64 0, i32 4
  %x = load i32, ptr %xp, align 4
  %y = load i32, ptr %yp, align 4
  %w = load i32, ptr %wp, align 4
  %ht = load i32, ptr %hp, align 4
  %lh = load float, ptr %lhp, align 4
  store float %lh, ptr @g_popup_lh, align 4
  %cnt = load i32, ptr @g_monitor_count, align 4
  call void @layout_compute(float %lh, i32 %cnt, ptr %layout)
  call void @popup_clamp_scroll(ptr %layout)
  ; HWND_TOPMOST = -1, SWP_NOACTIVATE = 16
  %swp = call i32 @SetWindowPos(ptr %h, ptr inttoptr (i64 -1 to ptr), i32 %x, i32 %y, i32 %w, i32 %ht, i32 16)
  call void @popup_invalidate()
  br label %done
done:
  ret void
}

define dso_local i32 @popup_open(i32 %dark_mode, i32 %accent_rgb, i32 %sync_all, i32 %refreshing, i32 %theme_changing, ptr %status_w) nounwind {
entry:
  %pl = alloca %struct.PopupPlacement, align 4
  store i32 %dark_mode, ptr @g_popup_dark, align 4
  store i32 %accent_rgb, ptr @g_popup_accent, align 4
  store i32 %sync_all, ptr @g_popup_sync, align 4
  store i32 %refreshing, ptr @g_popup_refreshing, align 4
  store i32 %theme_changing, ptr @g_popup_theme_ch, align 4
  %cs = call i32 @lml_wstr_copy(ptr @g_popup_status, i32 160, ptr %status_w)

  call void @lml_work_area_near_cursor(ptr @g_popup_wa)
  %h0 = load ptr, ptr @g_popup_hwnd, align 8
  %exists = icmp ne ptr %h0, null
  br i1 %exists, label %sc_win, label %sc_sys
sc_win:
  %dpi0 = load float, ptr @g_popup_dpi, align 4
  %scw0 = fdiv float %dpi0, 9.600000e+01
  %scw = call float @lml_fmax(float %scw0, float 1.0)
  br label %got_sc
sc_sys:
  %scs = call float @lml_win_system_dpi_scale()
  br label %got_sc
got_sc:
  %fb_sc = phi float [ %scw, %sc_win ], [ %scs, %sc_sys ]
  %cnt = load i32, ptr @g_monitor_count, align 4
  call void @layout_popup_placement(i32 %cnt, ptr @g_popup_wa, float %fb_sc, ptr %pl)

  br i1 %exists, label %reuse, label %create_new

create_new:
  %ok = call i32 @popup_create_window(ptr %pl)
  %good = icmp ne i32 %ok, 0
  br i1 %good, label %show_win, label %fail

reuse:
  %rnd = call i32 @lml_dwm_apply_window(ptr %h0, i32 %dark_mode, i32 2, i32 -2)
  store i32 %rnd, ptr @g_popup_dwm_round, align 4
  call void @popup_apply_placement(ptr %pl)
  br label %show_win

show_win:
  %h = load ptr, ptr @g_popup_hwnd, align 8
  store i32 1, ptr @g_popup_visible, align 4
  %sw = call i32 @ShowWindow(ptr %h, i32 5) ; SW_SHOW
  %fg = call i32 @SetForegroundWindow(ptr %h)
  call void @popup_invalidate()
  call void @start_outside_watcher()
  ret i32 1

fail:
  ret i32 0
}

define dso_local void @popup_hide() nounwind {
entry:
  %h = load ptr, ptr @g_popup_hwnd, align 8
  %ok = icmp ne ptr %h, null
  br i1 %ok, label %do_hide, label %after
do_hide:
  %had_cap = call i32 @popup_mark_hidden()
  %rel = icmp ne i32 %had_cap, 0
  br i1 %rel, label %do_rel, label %do_sw
do_rel:
  %rc = call i32 @ReleaseCapture()
  br label %do_sw
do_sw:
  %sw = call i32 @ShowWindow(ptr %h, i32 0) ; SW_HIDE
  br label %after
after:
  call void @popup_closed()
  ret void
}

define dso_local void @popup_closed() nounwind {
  call void @stop_outside_watcher()
  call void @tray_post_release_popup()
  ret void
}

define dso_local void @popup_relayout() nounwind {
entry:
  %pl = alloca %struct.PopupPlacement, align 4
  %h = load ptr, ptr @g_popup_hwnd, align 8
  %ok = icmp ne ptr %h, null
  br i1 %ok, label %do_rel, label %done
do_rel:
  %dpi0 = load float, ptr @g_popup_dpi, align 4
  %sc0 = fdiv float %dpi0, 9.600000e+01
  %sc = call float @lml_fmax(float %sc0, float 1.0)
  %cnt = load i32, ptr @g_monitor_count, align 4
  call void @layout_popup_placement(i32 %cnt, ptr @g_popup_wa, float %sc, ptr %pl)
  call void @popup_apply_placement(ptr %pl)
  br label %done
done:
  ret void
}

define dso_local void @popup_poll_outside_click() nounwind {
entry:
  %cid = alloca i64, align 8
  %mx = alloca i32, align 4
  %my = alloca i32, align 4
  %wrc = alloca %struct.Rect, align 4

  %open = call i32 @popup_is_open()
  %is_open = icmp ne i32 %open, 0
  br i1 %is_open, label %drain, label %stop_it

stop_it:
  call void @stop_outside_watcher()
  ret void

drain:
  %h = load ptr, ptr @g_popup_hwnd, align 8
  br label %loop

loop:
  %got = call i32 @mouse_watcher_try_recv(ptr %cid, ptr %mx, ptr %my)
  %has = icmp ne i32 %got, 0
  br i1 %has, label %check_pt, label %done

check_pt:
  %gr = call i32 @GetWindowRect(ptr %h, ptr %wrc)
  %ok_r = icmp ne i32 %gr, 0
  br i1 %ok_r, label %test_in, label %outside

test_in:
  %x = load i32, ptr %mx, align 4
  %y = load i32, ptr %my, align 4
  %in = call i32 @lml_point_in_rect(i32 %x, i32 %y, ptr %wrc)
  %inside = icmp ne i32 %in, 0
  br i1 %inside, label %loop, label %outside

outside:
  %id = load i64, ptr %cid, align 8
  call void @popup_hide()
  store i32 1, ptr @g_popup_has_hide_click, align 4
  store i64 %id, ptr @g_popup_hide_click_id, align 8
  ret void

done:
  ret void
}

define dso_local void @popup_destroy_now() nounwind {
entry:
  call void @stop_outside_watcher()
  ; Drop GDI surface & fonts BEFORE destroying HWND
  call void @render_destroy()
  %h = load ptr, ptr @g_popup_hwnd, align 8
  store ptr null, ptr @g_popup_hwnd, align 8
  store i32 0, ptr @g_popup_visible, align 4
  %ok = icmp ne ptr %h, null
  br i1 %ok, label %dest, label %done
dest:
  %dw = call i32 @DestroyWindow(ptr %h)
  br label %done
done:
  ret void
}

define dso_local void @popup_release_if_hidden() nounwind {
entry:
  %h = load ptr, ptr @g_popup_hwnd, align 8
  %v = load i32, ptr @g_popup_visible, align 4
  %has = icmp ne ptr %h, null
  %hid = icmp eq i32 %v, 0
  %drop = and i1 %has, %hid
  br i1 %drop, label %do_drop, label %done
do_drop:
  call void @popup_destroy_now()
  br label %done
done:
  ret void
}

define dso_local void @popup_sync_monitors() nounwind {
entry:
  %layout = alloca %struct.PopupLayout, align 4
  %h = load ptr, ptr @g_popup_hwnd, align 8
  %exists = icmp ne ptr %h, null
  br i1 %exists, label %sync, label %done

sync:
  %cnt = load i32, ptr @g_monitor_count, align 4
  %prev = load i32, ptr @g_popup_prev_cnt, align 4
  %diff = icmp ne i32 %cnt, %prev
  br i1 %diff, label %cnt_changed, label %clamp_and_inv

cnt_changed:
  store i32 %cnt, ptr @g_popup_prev_cnt, align 4
  %zw = call ptr @memset(ptr @g_popup_wheels, i32 0, i64 64)
  %fk = load i32, ptr @g_popup_foc_k, align 4
  %fi = load i32, ptr @g_popup_foc_i, align 4
  %f1 = icmp eq i32 %fk, 1
  %f2 = icmp sge i32 %fi, %cnt
  %clr_f = and i1 %f1, %f2
  br i1 %clr_f, label %do_clrf, label %chk_prs
do_clrf:
  store i32 0, ptr @g_popup_foc_k, align 4
  store i32 0, ptr @g_popup_foc_i, align 4
  br label %chk_prs
chk_prs:
  %pk = load i32, ptr @g_popup_prs_k, align 4
  %pi = load i32, ptr @g_popup_prs_i, align 4
  %p1 = icmp eq i32 %pk, 1
  %p2 = icmp sge i32 %pi, %cnt
  %clr_p = and i1 %p1, %p2
  br i1 %clr_p, label %do_clrp, label %chk_hov
do_clrp:
  store i32 0, ptr @g_popup_prs_k, align 4
  store i32 0, ptr @g_popup_prs_i, align 4
  %rc = call i32 @ReleaseCapture()
  br label %chk_hov
chk_hov:
  %hk = load i32, ptr @g_popup_hov_k, align 4
  %hi = load i32, ptr @g_popup_hov_i, align 4
  %h1 = icmp eq i32 %hk, 1
  %h2 = icmp sge i32 %hi, %cnt
  %clr_h = and i1 %h1, %h2
  br i1 %clr_h, label %do_clrh, label %clamp_and_inv
do_clrh:
  store i32 0, ptr @g_popup_hov_k, align 4
  store i32 0, ptr @g_popup_hov_i, align 4
  br label %clamp_and_inv

clamp_and_inv:
  %lh = load float, ptr @g_popup_lh, align 4
  call void @layout_compute(float %lh, i32 %cnt, ptr %layout)
  call void @popup_clamp_scroll(ptr %layout)
  %msp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 9
  %ms = load float, ptr %msp, align 4
  %no_sb = fcmp ole float %ms, 5.000000e-01
  br i1 %no_sb, label %chk_sb_prs, label %do_inv
chk_sb_prs:
  %pk_sb = load i32, ptr @g_popup_prs_k, align 4
  %is_psb = icmp eq i32 %pk_sb, 3
  br i1 %is_psb, label %clr_psb, label %chk_sb_hov
clr_psb:
  store i32 0, ptr @g_popup_prs_k, align 4
  store i32 0, ptr @g_popup_prs_i, align 4
  %rc_sb = call i32 @ReleaseCapture()
  br label %chk_sb_hov
chk_sb_hov:
  %hk_sb = load i32, ptr @g_popup_hov_k, align 4
  %is_hsb = icmp eq i32 %hk_sb, 3
  br i1 %is_hsb, label %clr_hsb, label %do_inv
clr_hsb:
  store i32 0, ptr @g_popup_hov_k, align 4
  store i32 0, ptr @g_popup_hov_i, align 4
  br label %do_inv
do_inv:
  call void @popup_invalidate()
  br label %done
done:
  ret void
}

define dso_local void @popup_set_dark_mode(i32 %dark_mode, i32 %accent_rgb) nounwind {
entry:
  store i32 %dark_mode, ptr @g_popup_dark, align 4
  store i32 %accent_rgb, ptr @g_popup_accent, align 4
  %h = load ptr, ptr @g_popup_hwnd, align 8
  %exists = icmp ne ptr %h, null
  br i1 %exists, label %upd, label %done
upd:
  %rnd = call i32 @lml_dwm_apply_window(ptr %h, i32 %dark_mode, i32 2, i32 -2)
  store i32 %rnd, ptr @g_popup_dwm_round, align 4
  call void @popup_invalidate()
  br label %done
done:
  ret void
}

define dso_local void @popup_set_refreshing(i32 %refreshing) nounwind {
entry:
  %prev = load i32, ptr @g_popup_refreshing, align 4
  %same = icmp eq i32 %prev, %refreshing
  br i1 %same, label %done, label %upd
upd:
  store i32 %refreshing, ptr @g_popup_refreshing, align 4
  %is_rf = icmp ne i32 %refreshing, 0
  br i1 %is_rf, label %chk_prs, label %inv
chk_prs:
  %pk = load i32, ptr @g_popup_prs_k, align 4
  %had_p = icmp ne i32 %pk, 0
  br i1 %had_p, label %do_rel, label %chk_hov
do_rel:
  store i32 0, ptr @g_popup_prs_k, align 4
  store i32 0, ptr @g_popup_prs_i, align 4
  %rc = call i32 @ReleaseCapture()
  br label %chk_hov
chk_hov:
  %hk = load i32, ptr @g_popup_hov_k, align 4
  %h_sl = icmp eq i32 %hk, 1
  %h_sb = icmp eq i32 %hk, 3
  %clr_h = or i1 %h_sl, %h_sb
  br i1 %clr_h, label %do_clrh, label %inv
do_clrh:
  store i32 0, ptr @g_popup_hov_k, align 4
  store i32 0, ptr @g_popup_hov_i, align 4
  br label %inv
inv:
  call void @popup_invalidate()
  br label %done
done:
  ret void
}

define dso_local void @popup_set_theme_changing(i32 %theme_changing) nounwind {
  %prev = load i32, ptr @g_popup_theme_ch, align 4
  %same = icmp eq i32 %prev, %theme_changing
  br i1 %same, label %done, label %upd
upd:
  store i32 %theme_changing, ptr @g_popup_theme_ch, align 4
  call void @popup_invalidate()
  br label %done
done:
  ret void
}

define dso_local void @popup_set_status(ptr %status_w) nounwind {
  %eq = call i32 @lml_wstr_eq(ptr @g_popup_status, ptr %status_w)
  %same = icmp ne i32 %eq, 0
  br i1 %same, label %done, label %upd
upd:
  %cp = call i32 @lml_wstr_copy(ptr @g_popup_status, i32 160, ptr %status_w)
  call void @popup_invalidate()
  br label %done
done:
  ret void
}
