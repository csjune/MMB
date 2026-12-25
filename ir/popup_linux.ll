; popup_linux.ll -- Linux GTK3 + Cairo/SDF custom Fluent brightness popup window.
; Frameless RGBA rounded HiDPI window with per-monitor brightness sliders,
; 5% tick marks, drag/click/wheel adjustment, smooth scrollbar, full keyboard
; navigation, focus-out dismissal with tray-click suppression, and lazy cleanup.

; ============================================================================
; Shared Types (must match state_layout.ll & render_linux.ll)
; ============================================================================

%struct.Rect = type { i32, i32, i32, i32 }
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
%struct.FocusEntry = type { i32, i32 } ; kind (1=slider, 2=button), index

; ============================================================================
; External Globals & Functions
; ============================================================================

@g_monitors = external global [16 x %struct.MonitorItem]
@g_monitor_count = external global i32

; LLVM intrinsics & lml/core
declare float @llvm.fabs.f32(float)
declare ptr @memset(ptr, i32, i64)
declare float @lml_fclamp(float, float, float)
declare i32 @lml_round_f32_to_i32_saturating(float)
declare i32 @lml_wstr_copy(ptr, i32, ptr)
declare i32 @lml_wstr_eq(ptr, ptr)

; state_layout.ll
declare i32 @wheel_accumulate(ptr, i32)
declare void @layout_popup_placement(i32, ptr, float, ptr)
declare void @layout_compute(float, i32, ptr)
declare void @layout_row(ptr, i32, float, ptr)
declare i32 @layout_scrollbar(ptr, float, ptr)
declare i32 @layout_slider_value(float, float, float)
declare i32 @layout_rect_contains(ptr, float, float)
declare i32 @layout_hit_test(ptr, float, float, i32, i32, float, ptr)
declare float @layout_scroll_for_thumb(float, ptr)
declare float @layout_scroll_reveal_row(i32, float, float, float)

; platform_linux.ll & render_linux.ll
declare i64 @platform_now_ms()
declare void @platform_work_area_near_cursor(ptr)
declare void @render_paint_linux(ptr, i32, i32, i32, ptr, ptr)
declare void @render_destroy()

; Callbacks into tray_main_linux.ll (stubbed in test_runner_linux.ll)
declare void @app_on_popup_closed()
declare void @app_on_brightness_changed(ptr, i32)
declare void @app_on_brightness_scrolled(ptr, i32)
declare void @app_on_sync_changed(i32)
declare void @app_on_refresh_requested()
declare void @app_on_theme_toggle_requested()

; GTK3 / GDK3 / GLib
declare ptr @gtk_window_new(i32)
declare void @gtk_window_set_title(ptr, ptr)
declare void @gtk_window_set_titlebar(ptr, ptr)
declare void @gtk_window_set_decorated(ptr, i32)
declare void @gtk_window_set_resizable(ptr, i32)
declare void @gtk_window_set_keep_above(ptr, i32)
declare void @gtk_window_set_skip_taskbar_hint(ptr, i32)
declare void @gtk_window_set_skip_pager_hint(ptr, i32)
declare void @gtk_window_set_type_hint(ptr, i32)
declare void @gtk_window_set_position(ptr, i32)
declare void @gtk_window_set_default_size(ptr, i32, i32)
declare void @gtk_window_resize(ptr, i32, i32)
declare void @gtk_window_move(ptr, i32, i32)
declare void @gtk_window_present(ptr)
declare i32 @gtk_window_is_active(ptr)
declare void @gtk_window_begin_move_drag(ptr, i32, i32, i32, i32)
declare ptr @gtk_box_new(i32, i32)
declare ptr @gtk_drawing_area_new()
declare void @gtk_container_add(ptr, ptr)
declare void @gtk_widget_show(ptr)
declare void @gtk_widget_hide(ptr)
declare void @gtk_widget_destroy(ptr)
declare void @gtk_widget_set_size_request(ptr, i32, i32)
declare void @gtk_widget_set_app_paintable(ptr, i32)
declare void @gtk_widget_set_visual(ptr, ptr)
declare ptr @gtk_widget_get_screen(ptr)
declare ptr @gtk_widget_get_display(ptr)
declare ptr @gtk_widget_get_window(ptr)
declare i32 @gtk_widget_get_scale_factor(ptr)
declare void @gtk_widget_get_allocation(ptr, ptr)
declare void @gtk_widget_add_events(ptr, i32)
declare void @gtk_widget_queue_draw(ptr)
declare void @gtk_widget_set_can_focus(ptr, i32)
declare void @gtk_widget_grab_focus(ptr)
declare ptr @gtk_widget_get_style_context(ptr)
declare void @gtk_style_context_add_class(ptr, ptr)
declare ptr @gtk_css_provider_new()
declare i32 @gtk_css_provider_load_from_data(ptr, ptr, i64, ptr)
declare void @gtk_style_context_add_provider_for_screen(ptr, ptr, i32)
declare ptr @gdk_screen_get_default()
declare ptr @gdk_screen_get_rgba_visual(ptr)
declare ptr @gdk_cursor_new_from_name(ptr, ptr)
declare void @gdk_window_set_cursor(ptr, ptr)
declare i64 @g_signal_connect_data(ptr, ptr, ptr, ptr, ptr, i32)
declare i32 @g_timeout_add(i32, ptr, ptr)
declare i32 @g_source_remove(i32)

; ============================================================================
; Constants & State
; ============================================================================

@s_popup_title = private unnamed_addr constant [4 x i8] c"MMB\00", align 1
@s_css = private unnamed_addr constant [263 x i8] c"window.mmb-transparent, window.mmb-transparent.csd, window.mmb-transparent decoration, window.mmb-transparent .titlebar { background-color: transparent; background-image: none; border: none; box-shadow: none; padding: 0; margin: 0; min-height: 0; min-width: 0; }\00", align 1
@s_cls_trans = private unnamed_addr constant [16 x i8] c"mmb-transparent\00", align 1
@s_sig_draw = private unnamed_addr constant [5 x i8] c"draw\00", align 1
@s_sig_del = private unnamed_addr constant [13 x i8] c"delete-event\00", align 1
@s_sig_mot = private unnamed_addr constant [20 x i8] c"motion-notify-event\00", align 1
@s_sig_lve = private unnamed_addr constant [19 x i8] c"leave-notify-event\00", align 1
@s_sig_bp = private unnamed_addr constant [19 x i8] c"button-press-event\00", align 1
@s_sig_br = private unnamed_addr constant [21 x i8] c"button-release-event\00", align 1
@s_sig_scr = private unnamed_addr constant [13 x i8] c"scroll-event\00", align 1
@s_sig_kp = private unnamed_addr constant [16 x i8] c"key-press-event\00", align 1
@s_sig_fi = private unnamed_addr constant [15 x i8] c"focus-in-event\00", align 1
@s_sig_fo = private unnamed_addr constant [16 x i8] c"focus-out-event\00", align 1
@s_cur_ptr = private unnamed_addr constant [8 x i8] c"pointer\00", align 1

@g_css_loaded = internal global i32 0, align 4
@g_cur_ptr = internal global ptr null, align 8
@g_cur_hand = internal global i32 0, align 4

@g_popup_win = internal global ptr null, align 8
@g_popup_da = internal global ptr null, align 8
@g_popup_visible = internal global i32 0, align 4
@g_popup_lw = internal global i32 348, align 4
@g_popup_lh = internal global float 1.790000e+02, align 4
@g_popup_wa = internal global %struct.WorkArea zeroinitializer, align 4

@g_popup_dark = internal global i32 1, align 4
@g_popup_accent = internal global i32 5030655, align 4
@g_popup_sync = internal global i32 1, align 4
@g_popup_refreshing = internal global i32 0, align 4
@g_popup_theme_ch = internal global i32 0, align 4
@g_popup_status = internal global [160 x i16] zeroinitializer, align 2

@g_popup_scroll = internal global float 0.0, align 4
@g_popup_hov_k = internal global i32 0, align 4
@g_popup_hov_i = internal global i32 0, align 4
@g_popup_prs_k = internal global i32 0, align 4
@g_popup_prs_i = internal global i32 0, align 4
@g_popup_foc_k = internal global i32 0, align 4
@g_popup_foc_i = internal global i32 0, align 4
@g_popup_show_ring = internal global i32 0, align 4
@g_popup_sb_grab = internal global float 0.0, align 4
@g_popup_wheels = internal global [16 x i32] zeroinitializer, align 4
@g_popup_prev_cnt = internal global i32 0, align 4

@g_tm_focus = internal global i32 0, align 4
@g_last_focus_hide_ms = internal global i64 0, align 8

; ============================================================================
; Internal Helpers
; ============================================================================

define internal void @kill_focus_timer() nounwind {
entry:
  %t = load i32, ptr @g_tm_focus, align 4
  %has = icmp ne i32 %t, 0
  br i1 %has, label %rm, label %done
rm:
  store i32 0, ptr @g_tm_focus, align 4
  %r = call i32 @g_source_remove(i32 %t)
  br label %done
done:
  ret void
}

define internal void @popup_invalidate() nounwind {
entry:
  %da = load ptr, ptr @g_popup_da, align 8
  %ok = icmp ne ptr %da, null
  br i1 %ok, label %inv, label %done
inv:
  call void @gtk_widget_queue_draw(ptr %da)
  br label %done
done:
  ret void
}

define internal void @popup_clamp_scroll(ptr %layout) nounwind {
entry:
  %msp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 9
  %ms = load float, ptr %msp, align 4
  %cur = load float, ptr @g_popup_scroll, align 4
  %cl = call float @lml_fclamp(float %cur, float 0.0, float %ms)
  store float %cl, ptr @g_popup_scroll, align 4
  ret void
}

define internal i32 @popup_button_enabled(i32 %btn_idx) nounwind {
entry:
  switch i32 %btn_idx, label %yes [
    i32 0, label %yes
    i32 1, label %b1
    i32 2, label %b2
  ]
b1:
  %tc = load i32, ptr @g_popup_theme_ch, align 4
  %en1 = icmp eq i32 %tc, 0
  %r1 = zext i1 %en1 to i32
  ret i32 %r1
b2:
  %rf = load i32, ptr @g_popup_refreshing, align 4
  %en2 = icmp eq i32 %rf, 0
  %r2 = zext i1 %en2 to i32
  ret i32 %r2
yes:
  ret i32 1
}

define internal void @popup_trigger_button(i32 %btn_idx) nounwind {
entry:
  switch i32 %btn_idx, label %done [
    i32 0, label %b0
    i32 1, label %b1
    i32 2, label %b2
  ]
b0:
  %s0 = load i32, ptr @g_popup_sync, align 4
  %is0 = icmp eq i32 %s0, 0
  %s1 = zext i1 %is0 to i32
  store i32 %s1, ptr @g_popup_sync, align 4
  call void @app_on_sync_changed(i32 %s1)
  call void @popup_invalidate()
  ret void
b1:
  call void @app_on_theme_toggle_requested()
  ret void
b2:
  call void @app_on_refresh_requested()
  ret void
done:
  ret void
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

define internal void @popup_update_slider_from_x(i32 %idx, float %x, ptr %layout) nounwind {
entry:
  %row = alloca %struct.RowLayout, align 4
  %id_copy = alloca [160 x i16], align 2
  %cnt = load i32, ptr @g_monitor_count, align 4
  %in_b = icmp slt i32 %idx, %cnt
  %ge0 = icmp sge i32 %idx, 0
  %ok = and i1 %in_b, %ge0
  br i1 %ok, label %calc, label %done
calc:
  %scr = load float, ptr @g_popup_scroll, align 4
  call void @layout_row(ptr %layout, i32 %idx, float %scr, ptr %row)
  %tlp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 3
  %trp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 4
  %tl = load float, ptr %tlp, align 4
  %tr = load float, ptr %trp, align 4
  %val = call i32 @layout_slider_value(float %x, float %tl, float %tr)
  %same = call i32 @popup_slider_already_at(i32 %idx, i32 %val)
  %chg = icmp eq i32 %same, 0
  br i1 %chg, label %emit, label %done
emit:
  %i64 = zext i32 %idx to i64
  %idp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %i64, i32 0, i64 0
  %cp = call i32 @lml_wstr_copy(ptr %id_copy, i32 160, ptr %idp)
  call void @app_on_brightness_changed(ptr %id_copy, i32 %val)
  br label %done
done:
  ret void
}

define internal void @popup_update_scroll_from_y(float %y, ptr %layout) nounwind {
entry:
  %sbl = alloca %struct.ScrollbarLayout, align 4
  %scr = load float, ptr @g_popup_scroll, align 4
  %has = call i32 @layout_scrollbar(ptr %layout, float %scr, ptr %sbl)
  %ok = icmp ne i32 %has, 0
  br i1 %ok, label %apply, label %done
apply:
  %grab = load float, ptr @g_popup_sb_grab, align 4
  %want_top = fsub float %y, %grab
  %next = call float @layout_scroll_for_thumb(float %want_top, ptr %sbl)
  %diff = fsub float %next, %scr
  %ad = call float @llvm.fabs.f32(float %diff)
  %moved = fcmp ogt float %ad, 0x3FB99999A0000000 ; 0.1
  br i1 %moved, label %store_s, label %done
store_s:
  store float %next, ptr @g_popup_scroll, align 4
  call void @popup_invalidate()
  br label %done
done:
  ret void
}

define internal i32 @popup_build_focus_targets(ptr %out_arr) nounwind {
entry:
  %rf = load i32, ptr @g_popup_refreshing, align 4
  %cnt = load i32, ptr @g_monitor_count, align 4
  %not_rf = icmp eq i32 %rf, 0
  %has_m = icmp sgt i32 %cnt, 0
  %do_sl = and i1 %not_rf, %has_m
  br i1 %do_sl, label %sl_loop, label %btn_init

sl_loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %sl_loop ]
  %i64 = zext i32 %i to i64
  %kp = getelementptr %struct.FocusEntry, ptr %out_arr, i64 %i64, i32 0
  %ip = getelementptr %struct.FocusEntry, ptr %out_arr, i64 %i64, i32 1
  store i32 1, ptr %kp, align 4
  store i32 %i, ptr %ip, align 4
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %sl_loop, label %btn_init

btn_init:
  %n0 = phi i32 [ 0, %entry ], [ %cnt, %sl_loop ]
  br label %btn_loop

btn_loop:
  %bi = phi i32 [ 0, %btn_init ], [ %bi1, %btn_next ]
  %n = phi i32 [ %n0, %btn_init ], [ %n_next, %btn_next ]
  %en = call i32 @popup_button_enabled(i32 %bi)
  %is_en = icmp ne i32 %en, 0
  br i1 %is_en, label %add_btn, label %btn_next

add_btn:
  %n64 = zext i32 %n to i64
  %bkp = getelementptr %struct.FocusEntry, ptr %out_arr, i64 %n64, i32 0
  %bip = getelementptr %struct.FocusEntry, ptr %out_arr, i64 %n64, i32 1
  store i32 2, ptr %bkp, align 4
  store i32 %bi, ptr %bip, align 4
  %n1 = add i32 %n, 1
  br label %btn_next

btn_next:
  %n_next = phi i32 [ %n, %btn_loop ], [ %n1, %add_btn ]
  %bi1 = add i32 %bi, 1
  %bmore = icmp slt i32 %bi1, 3
  br i1 %bmore, label %btn_loop, label %done

done:
  ret i32 %n_next
}

define internal void @popup_update_cursor(ptr %da, i32 %hk, i32 %hi) nounwind {
entry:
  %is_sl = icmp eq i32 %hk, 1
  %is_sb = icmp eq i32 %hk, 3
  %is_btn = icmp eq i32 %hk, 2
  br i1 %is_btn, label %chk_be, label %calc_h
chk_be:
  %en = call i32 @popup_button_enabled(i32 %hi)
  %eb = icmp ne i32 %en, 0
  br label %calc_h
calc_h:
  %btn_h = phi i1 [ false, %entry ], [ %eb, %chk_be ]
  %h1 = or i1 %is_sl, %is_sb
  %want_b = or i1 %h1, %btn_h
  %want = zext i1 %want_b to i32
  %cur = load i32, ptr @g_cur_hand, align 4
  %chg = icmp ne i32 %want, %cur
  br i1 %chg, label %apply, label %done
apply:
  store i32 %want, ptr @g_cur_hand, align 4
  %gw = call ptr @gtk_widget_get_window(ptr %da)
  %hgw = icmp ne ptr %gw, null
  br i1 %hgw, label %set_c, label %done
set_c:
  %use_ptr = icmp ne i32 %want, 0
  br i1 %use_ptr, label %get_ptr, label %clr_cur
get_ptr:
  %c0 = load ptr, ptr @g_cur_ptr, align 8
  %hc = icmp ne ptr %c0, null
  br i1 %hc, label %put_c, label %mk_c
mk_c:
  %disp = call ptr @gtk_widget_get_display(ptr %da)
  %nc = call ptr @gdk_cursor_new_from_name(ptr %disp, ptr @s_cur_ptr)
  store ptr %nc, ptr @g_cur_ptr, align 8
  br label %put_c
put_c:
  %c = phi ptr [ %c0, %get_ptr ], [ %nc, %mk_c ]
  call void @gdk_window_set_cursor(ptr %gw, ptr %c)
  ret void
clr_cur:
  call void @gdk_window_set_cursor(ptr %gw, ptr null)
  br label %done
done:
  ret void
}

define internal void @popup_mark_hidden() nounwind {
entry:
  call void @kill_focus_timer()
  store i32 0, ptr @g_popup_visible, align 4
  store i32 0, ptr @g_popup_hov_k, align 4
  store i32 0, ptr @g_popup_hov_i, align 4
  store i32 0, ptr @g_popup_prs_k, align 4
  store i32 0, ptr @g_popup_prs_i, align 4
  store i32 0, ptr @g_popup_foc_k, align 4
  store i32 0, ptr @g_popup_foc_i, align 4
  store i32 0, ptr @g_popup_show_ring, align 4
  store float 0.0, ptr @g_popup_scroll, align 4
  %da = load ptr, ptr @g_popup_da, align 8
  %has_da = icmp ne ptr %da, null
  br i1 %has_da, label %clr_cur, label %clr_flag
clr_cur:
  call void @popup_update_cursor(ptr %da, i32 0, i32 0)
  ret void
clr_flag:
  store i32 0, ptr @g_cur_hand, align 4
  ret void
}

define internal void @ensure_css() nounwind {
entry:
  %ld = load i32, ptr @g_css_loaded, align 4
  %ok = icmp ne i32 %ld, 0
  br i1 %ok, label %done, label %load_it
load_it:
  store i32 1, ptr @g_css_loaded, align 4
  %scr = call ptr @gdk_screen_get_default()
  %hs = icmp ne ptr %scr, null
  br i1 %hs, label %add_p, label %done
add_p:
  %prov = call ptr @gtk_css_provider_new()
  %r = call i32 @gtk_css_provider_load_from_data(ptr %prov, ptr @s_css, i64 -1, ptr null)
  call void @gtk_style_context_add_provider_for_screen(ptr %scr, ptr %prov, i32 800) ; USER priority
  br label %done
done:
  ret void
}

; ============================================================================
; GTK3 Signal Callbacks
; ============================================================================

define internal i32 @on_tm_focus_lost(ptr %data) nounwind {
entry:
  store i32 0, ptr @g_tm_focus, align 4
  %vis = load i32, ptr @g_popup_visible, align 4
  %ok = icmp ne i32 %vis, 0
  br i1 %ok, label %chk_act, label %done
chk_act:
  %win = load ptr, ptr @g_popup_win, align 8
  %hw = icmp ne ptr %win, null
  br i1 %hw, label %do_chk, label %done
do_chk:
  %act = call i32 @gtk_window_is_active(ptr %win)
  %inact = icmp eq i32 %act, 0
  br i1 %inact, label %do_hide, label %done
do_hide:
  %now = call i64 @platform_now_ms()
  store i64 %now, ptr @g_last_focus_hide_ms, align 8
  call void @popup_mark_hidden()
  call void @gtk_widget_hide(ptr %win)
  call void @app_on_popup_closed()
  br label %done
done:
  ret i32 0
}

define internal i32 @on_draw(ptr %da, ptr %cr, ptr %data) nounwind {
entry:
  %alloc = alloca %struct.Rect, align 4
  %layout = alloca %struct.PopupLayout, align 4
  %rs = alloca %struct.RenderState, align 8

  call void @gtk_widget_get_allocation(ptr %da, ptr %alloc)
  %wp = getelementptr %struct.Rect, ptr %alloc, i64 0, i32 2
  %hp = getelementptr %struct.Rect, ptr %alloc, i64 0, i32 3
  %w = load i32, ptr %wp, align 4
  %h = load i32, ptr %hp, align 4
  %okw = icmp sgt i32 %w, 0
  %okh = icmp sgt i32 %h, 0
  %ok = and i1 %okw, %okh
  br i1 %ok, label %paint, label %done

paint:
  %sf0 = call i32 @gtk_widget_get_scale_factor(ptr %da)
  %sf_ok = icmp sgt i32 %sf0, 0
  %sf = select i1 %sf_ok, i32 %sf0, i32 1
  %hf = sitofp i32 %h to float
  store float %hf, ptr @g_popup_lh, align 4
  %cnt = load i32, ptr @g_monitor_count, align 4
  call void @layout_compute(float %hf, i32 %cnt, ptr %layout)
  call void @popup_clamp_scroll(ptr %layout)

  %dm = load i32, ptr @g_popup_dark, align 4
  %acc = load i32, ptr @g_popup_accent, align 4
  %sy = load i32, ptr @g_popup_sync, align 4
  %rf = load i32, ptr @g_popup_refreshing, align 4
  %tc = load i32, ptr @g_popup_theme_ch, align 4
  %scr = load float, ptr @g_popup_scroll, align 4
  %hk = load i32, ptr @g_popup_hov_k, align 4
  %hi = load i32, ptr @g_popup_hov_i, align 4
  %pk = load i32, ptr @g_popup_prs_k, align 4
  %pi = load i32, ptr @g_popup_prs_i, align 4
  %sr = load i32, ptr @g_popup_show_ring, align 4
  %fk0 = load i32, ptr @g_popup_foc_k, align 4
  %fi0 = load i32, ptr @g_popup_foc_i, align 4
  %show_r = icmp ne i32 %sr, 0
  %fk = select i1 %show_r, i32 %fk0, i32 0
  %fi = select i1 %show_r, i32 %fi0, i32 0

  %r0 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 0
  %r1 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 1
  %r2 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 2
  %r3 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 3
  %r4 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 4
  %r5 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 5
  %r6 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 6
  %r7 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 7
  %r8 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 8
  %r9 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 9
  %r10 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 10
  %r11 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 11
  %r12 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 12
  %r13 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 13
  %r14 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 14
  %r15 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 15
  store ptr @g_monitors, ptr %r0, align 8
  store i32 %cnt, ptr %r1, align 4
  store i32 %dm, ptr %r2, align 4
  store i32 %acc, ptr %r3, align 4
  store i32 %sy, ptr %r4, align 4
  store i32 %rf, ptr %r5, align 4
  store i32 %tc, ptr %r6, align 4
  store ptr @g_popup_status, ptr %r7, align 8
  store float %scr, ptr %r8, align 4
  store i32 %hk, ptr %r9, align 4
  store i32 %hi, ptr %r10, align 4
  store i32 %pk, ptr %r11, align 4
  store i32 %pi, ptr %r12, align 4
  store i32 %fk, ptr %r13, align 4
  store i32 %fi, ptr %r14, align 4
  store i32 1, ptr %r15, align 4

  call void @render_paint_linux(ptr %cr, i32 %w, i32 %h, i32 %sf, ptr %layout, ptr %rs)
  br label %done
done:
  ret i32 0
}

define internal i32 @on_delete(ptr %win, ptr %ev, ptr %data) nounwind {
entry:
  call void @popup_mark_hidden()
  call void @gtk_widget_hide(ptr %win)
  call void @app_on_popup_closed()
  ret i32 1
}

define internal i32 @on_focus_in(ptr %win, ptr %ev, ptr %data) nounwind {
entry:
  call void @kill_focus_timer()
  ret i32 0
}

define internal i32 @on_focus_out(ptr %win, ptr %ev, ptr %data) nounwind {
entry:
  %vis = load i32, ptr @g_popup_visible, align 4
  %ok = icmp ne i32 %vis, 0
  br i1 %ok, label %arm, label %done
arm:
  call void @kill_focus_timer()
  %id = call i32 @g_timeout_add(i32 60, ptr @on_tm_focus_lost, ptr null)
  store i32 %id, ptr @g_tm_focus, align 4
  br label %done
done:
  ret i32 0
}

define internal i32 @on_leave(ptr %da, ptr %ev, ptr %data) nounwind {
entry:
  %hk = load i32, ptr @g_popup_hov_k, align 4
  store i32 0, ptr @g_popup_hov_k, align 4
  store i32 0, ptr @g_popup_hov_i, align 4
  call void @popup_update_cursor(ptr %da, i32 0, i32 0)
  %had = icmp ne i32 %hk, 0
  br i1 %had, label %inv, label %done
inv:
  call void @popup_invalidate()
  br label %done
done:
  ret i32 0
}

define internal i32 @on_motion(ptr %da, ptr %ev, ptr %data) nounwind {
entry:
  %layout = alloca %struct.PopupLayout, align 4
  %hit_idx = alloca i32, align 4
  %xp = getelementptr i8, ptr %ev, i64 24
  %yp = getelementptr i8, ptr %ev, i64 32
  %xd = load double, ptr %xp, align 8
  %yd = load double, ptr %yp, align 8
  %x = fptrunc double %xd to float
  %y = fptrunc double %yd to float

  %lh = load float, ptr @g_popup_lh, align 4
  %cnt = load i32, ptr @g_monitor_count, align 4
  call void @layout_compute(float %lh, i32 %cnt, ptr %layout)

  %pk = load i32, ptr @g_popup_prs_k, align 4
  %pi = load i32, ptr @g_popup_prs_i, align 4
  %is_psl = icmp eq i32 %pk, 1
  br i1 %is_psl, label %drag_sl, label %chk_psb

drag_sl:
  %rf_sl = load i32, ptr @g_popup_refreshing, align 4
  %not_rf_sl = icmp eq i32 %rf_sl, 0
  br i1 %not_rf_sl, label %do_drag_sl, label %done
do_drag_sl:
  call void @popup_update_slider_from_x(i32 %pi, float %x, ptr %layout)
  ret i32 0

chk_psb:
  %is_psb = icmp eq i32 %pk, 3
  br i1 %is_psb, label %drag_sb, label %upd_hov

drag_sb:
  call void @popup_update_scroll_from_y(float %y, ptr %layout)
  ret i32 0

upd_hov:
  %rf = load i32, ptr @g_popup_refreshing, align 4
  %scr = load float, ptr @g_popup_scroll, align 4
  %hk = call i32 @layout_hit_test(ptr %layout, float %x, float %y, i32 %cnt, i32 %rf, float %scr, ptr %hit_idx)
  %hi = load i32, ptr %hit_idx, align 4
  call void @popup_update_cursor(ptr %da, i32 %hk, i32 %hi)
  %ohk = load i32, ptr @g_popup_hov_k, align 4
  %ohi = load i32, ptr @g_popup_hov_i, align 4
  %d1 = icmp ne i32 %hk, %ohk
  %d2 = icmp ne i32 %hi, %ohi
  %diff = or i1 %d1, %d2
  br i1 %diff, label %store_h, label %done
store_h:
  store i32 %hk, ptr @g_popup_hov_k, align 4
  store i32 %hi, ptr @g_popup_hov_i, align 4
  call void @popup_invalidate()
  br label %done
done:
  ret i32 0
}

define internal i32 @on_btn_press(ptr %da, ptr %ev, ptr %data) nounwind {
entry:
  %layout = alloca %struct.PopupLayout, align 4
  %sbl = alloca %struct.ScrollbarLayout, align 4
  %hit_idx = alloca i32, align 4

  %ev_ty = load i32, ptr %ev, align 4
  %is_press = icmp eq i32 %ev_ty, 4 ; GDK_BUTTON_PRESS (ignore 2BUTTON/3BUTTON)
  %bp = getelementptr i8, ptr %ev, i64 52
  %btn = load i32, ptr %bp, align 4
  %is_l = icmp eq i32 %btn, 1
  %ok_btn = and i1 %is_press, %is_l
  br i1 %ok_btn, label %handle, label %ret0

handle:
  call void @gtk_widget_grab_focus(ptr %da)
  %tp = getelementptr i8, ptr %ev, i64 20
  %xp = getelementptr i8, ptr %ev, i64 24
  %yp = getelementptr i8, ptr %ev, i64 32
  %xrp = getelementptr i8, ptr %ev, i64 64
  %yrp = getelementptr i8, ptr %ev, i64 72
  %tm = load i32, ptr %tp, align 4
  %xd = load double, ptr %xp, align 8
  %yd = load double, ptr %yp, align 8
  %xrd = load double, ptr %xrp, align 8
  %yrd = load double, ptr %yrp, align 8
  %x = fptrunc double %xd to float
  %y = fptrunc double %yd to float

  %lh = load float, ptr @g_popup_lh, align 4
  %cnt = load i32, ptr @g_monitor_count, align 4
  %rf = load i32, ptr @g_popup_refreshing, align 4
  %scr = load float, ptr @g_popup_scroll, align 4
  call void @layout_compute(float %lh, i32 %cnt, ptr %layout)
  %hk = call i32 @layout_hit_test(ptr %layout, float %x, float %y, i32 %cnt, i32 %rf, float %scr, ptr %hit_idx)
  %hi = load i32, ptr %hit_idx, align 4

  store i32 0, ptr @g_popup_show_ring, align 4
  store i32 %hk, ptr @g_popup_hov_k, align 4
  store i32 %hi, ptr @g_popup_hov_i, align 4

  switch i32 %hk, label %drag_win [
    i32 1, label %hit_sl
    i32 2, label %hit_btn
    i32 3, label %hit_sb
  ]

hit_sl:
  store i32 1, ptr @g_popup_prs_k, align 4
  store i32 %hi, ptr @g_popup_prs_i, align 4
  store i32 1, ptr @g_popup_foc_k, align 4
  store i32 %hi, ptr @g_popup_foc_i, align 4
  call void @popup_update_slider_from_x(i32 %hi, float %x, ptr %layout)
  call void @popup_invalidate()
  ret i32 1

hit_btn:
  %en = call i32 @popup_button_enabled(i32 %hi)
  %is_en = icmp ne i32 %en, 0
  br i1 %is_en, label %do_btn, label %ret1
do_btn:
  store i32 2, ptr @g_popup_prs_k, align 4
  store i32 %hi, ptr @g_popup_prs_i, align 4
  store i32 2, ptr @g_popup_foc_k, align 4
  store i32 %hi, ptr @g_popup_foc_i, align 4
  call void @popup_invalidate()
  ret i32 1

hit_sb:
  %has_sb = call i32 @layout_scrollbar(ptr %layout, float %scr, ptr %sbl)
  %sb_ok = icmp ne i32 %has_sb, 0
  br i1 %sb_ok, label %do_sb, label %ret1
do_sb:
  store i32 3, ptr @g_popup_prs_k, align 4
  store i32 0, ptr @g_popup_prs_i, align 4
  %stp = getelementptr %struct.ScrollbarLayout, ptr %sbl, i64 0, i32 2
  %th_l = load float, ptr %stp, align 4
  %ttp = getelementptr %struct.RectF, ptr %stp, i64 0, i32 1
  %tbp = getelementptr %struct.RectF, ptr %stp, i64 0, i32 3
  %tt = load float, ptr %ttp, align 4
  %tb = load float, ptr %tbp, align 4
  %in_th = call i32 @layout_rect_contains(ptr %stp, float %th_l, float %y)
  %on_th = icmp ne i32 %in_th, 0
  br i1 %on_th, label %grab_th, label %jump_th
grab_th:
  %g1 = fsub float %y, %tt
  store float %g1, ptr @g_popup_sb_grab, align 4
  call void @popup_invalidate()
  ret i32 1
jump_th:
  %th_h = fsub float %tb, %tt
  %half = fmul float %th_h, 5.000000e-01
  store float %half, ptr @g_popup_sb_grab, align 4
  call void @popup_update_scroll_from_y(float %y, ptr %layout)
  call void @popup_invalidate()
  ret i32 1

drag_win:
  %win = load ptr, ptr @g_popup_win, align 8
  %rx = fptosi double %xrd to i32
  %ry = fptosi double %yrd to i32
  call void @gtk_window_begin_move_drag(ptr %win, i32 1, i32 %rx, i32 %ry, i32 %tm)
  ret i32 1

ret1:
  ret i32 1
ret0:
  ret i32 0
}

define internal i32 @on_btn_release(ptr %da, ptr %ev, ptr %data) nounwind {
entry:
  %layout = alloca %struct.PopupLayout, align 4
  %hit_idx = alloca i32, align 4
  %bp = getelementptr i8, ptr %ev, i64 52
  %btn = load i32, ptr %bp, align 4
  %is_l = icmp eq i32 %btn, 1
  br i1 %is_l, label %chk_prs, label %ret0

chk_prs:
  %pk = load i32, ptr @g_popup_prs_k, align 4
  %pi = load i32, ptr @g_popup_prs_i, align 4
  %had = icmp ne i32 %pk, 0
  br i1 %had, label %finish, label %ret0

finish:
  store i32 0, ptr @g_popup_prs_k, align 4
  store i32 0, ptr @g_popup_prs_i, align 4
  %xp = getelementptr i8, ptr %ev, i64 24
  %yp = getelementptr i8, ptr %ev, i64 32
  %xd = load double, ptr %xp, align 8
  %yd = load double, ptr %yp, align 8
  %x = fptrunc double %xd to float
  %y = fptrunc double %yd to float

  %lh = load float, ptr @g_popup_lh, align 4
  %cnt = load i32, ptr @g_monitor_count, align 4
  %rf = load i32, ptr @g_popup_refreshing, align 4
  %scr = load float, ptr @g_popup_scroll, align 4
  call void @layout_compute(float %lh, i32 %cnt, ptr %layout)
  %hk = call i32 @layout_hit_test(ptr %layout, float %x, float %y, i32 %cnt, i32 %rf, float %scr, ptr %hit_idx)
  %hi = load i32, ptr %hit_idx, align 4
  store i32 %hk, ptr @g_popup_hov_k, align 4
  store i32 %hi, ptr @g_popup_hov_i, align 4
  call void @popup_update_cursor(ptr %da, i32 %hk, i32 %hi)
  call void @popup_invalidate()

  %was_btn = icmp eq i32 %pk, 2
  %still_btn = icmp eq i32 %hk, 2
  %same_i = icmp eq i32 %hi, %pi
  %a1 = and i1 %was_btn, %still_btn
  %fire = and i1 %a1, %same_i
  br i1 %fire, label %chk_en, label %ret1
chk_en:
  %en = call i32 @popup_button_enabled(i32 %pi)
  %ok_e = icmp ne i32 %en, 0
  br i1 %ok_e, label %do_fire, label %ret1
do_fire:
  call void @popup_trigger_button(i32 %pi)
  br label %ret1
ret1:
  ret i32 1
ret0:
  ret i32 0
}

define internal i32 @on_scroll(ptr %da, ptr %ev, ptr %data) nounwind {
entry:
  %layout = alloca %struct.PopupLayout, align 4
  %sbl = alloca %struct.ScrollbarLayout, align 4
  %hit_idx = alloca i32, align 4
  %id_copy = alloca [160 x i16], align 2

  %xp = getelementptr i8, ptr %ev, i64 24
  %yp = getelementptr i8, ptr %ev, i64 32
  %dp = getelementptr i8, ptr %ev, i64 44
  %xd = load double, ptr %xp, align 8
  %yd = load double, ptr %yp, align 8
  %dir = load i32, ptr %dp, align 4
  %x = fptrunc double %xd to float
  %y = fptrunc double %yd to float

  switch i32 %dir, label %ret0 [
    i32 0, label %d_up
    i32 1, label %d_dn
    i32 4, label %d_smooth
  ]
d_up:
  br label %got_delta
d_dn:
  br label %got_delta
d_smooth:
  %dyp = getelementptr i8, ptr %ev, i64 80
  %dyd = load double, ptr %dyp, align 8
  %neg = fneg double %dyd
  %sc = fmul double %neg, 1.200000e+02
  %scf = fptrunc double %sc to float
  %dsi = call i32 @lml_round_f32_to_i32_saturating(float %scf)
  br label %got_delta

got_delta:
  %delta = phi i32 [ 120, %d_up ], [ -120, %d_dn ], [ %dsi, %d_smooth ]
  %is_z = icmp eq i32 %delta, 0
  br i1 %is_z, label %ret0, label %dispatch

dispatch:
  %lh = load float, ptr @g_popup_lh, align 4
  %cnt = load i32, ptr @g_monitor_count, align 4
  %rf = load i32, ptr @g_popup_refreshing, align 4
  %scr = load float, ptr @g_popup_scroll, align 4
  call void @layout_compute(float %lh, i32 %cnt, ptr %layout)
  %hk = call i32 @layout_hit_test(ptr %layout, float %x, float %y, i32 %cnt, i32 %rf, float %scr, ptr %hit_idx)
  %hi = load i32, ptr %hit_idx, align 4

  %not_rf = icmp eq i32 %rf, 0
  %is_sl = icmp eq i32 %hk, 1
  %in_b = icmp slt i32 %hi, %cnt
  %c1 = and i1 %not_rf, %is_sl
  %do_sl = and i1 %c1, %in_b
  br i1 %do_sl, label %sl_wheel, label %chk_list

sl_wheel:
  %hi64 = zext i32 %hi to i64
  %rem_p = getelementptr [16 x i32], ptr @g_popup_wheels, i64 0, i64 %hi64
  %steps = call i32 @wheel_accumulate(ptr %rem_p, i32 %delta)
  %has_st = icmp ne i32 %steps, 0
  br i1 %has_st, label %emit_wh, label %ret1
emit_wh:
  %idp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %hi64, i32 0, i64 0
  %cp = call i32 @lml_wstr_copy(ptr %id_copy, i32 160, ptr %idp)
  call void @app_on_brightness_scrolled(ptr %id_copy, i32 %steps)
  ret i32 1

chk_list:
  %msp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 9
  %ms = load float, ptr %msp, align 4
  %has_scr = fcmp ogt float %ms, 0.0
  %can_list = and i1 %not_rf, %has_scr
  br i1 %can_list, label %chk_over, label %ret0

chk_over:
  %vp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2
  %in_vp = call i32 @layout_rect_contains(ptr %vp, float %x, float %y)
  %over_vp = icmp ne i32 %in_vp, 0
  br i1 %over_vp, label %do_scroll, label %chk_sb
chk_sb:
  %has_sb = call i32 @layout_scrollbar(ptr %layout, float %scr, ptr %sbl)
  %sb_ok = icmp ne i32 %has_sb, 0
  br i1 %sb_ok, label %chk_sbh, label %ret0
chk_sbh:
  %sbh = getelementptr %struct.ScrollbarLayout, ptr %sbl, i64 0, i32 1
  %in_sb = call i32 @layout_rect_contains(ptr %sbh, float %x, float %y)
  %over_sb = icmp ne i32 %in_sb, 0
  br i1 %over_sb, label %do_scroll, label %ret0

do_scroll:
  %df = sitofp i32 %delta to float
  %notches = fdiv float %df, 1.200000e+02
  %step = fmul float %notches, 4.100000e+01
  %raw = fsub float %scr, %step
  %next = call float @lml_fclamp(float %raw, float 0.0, float %ms)
  %diff = fsub float %next, %scr
  %ad = call float @llvm.fabs.f32(float %diff)
  %moved = fcmp ogt float %ad, 0x3FB99999A0000000
  br i1 %moved, label %apply_scr, label %ret1
apply_scr:
  store float %next, ptr @g_popup_scroll, align 4
  %nhk = call i32 @layout_hit_test(ptr %layout, float %x, float %y, i32 %cnt, i32 %rf, float %next, ptr %hit_idx)
  %nhi = load i32, ptr %hit_idx, align 4
  store i32 %nhk, ptr @g_popup_hov_k, align 4
  store i32 %nhi, ptr @g_popup_hov_i, align 4
  call void @popup_update_cursor(ptr %da, i32 %nhk, i32 %nhi)
  call void @popup_invalidate()
  br label %ret1
ret1:
  ret i32 1
ret0:
  ret i32 0
}

define internal i32 @on_key_press(ptr %widget, ptr %ev, ptr %data) nounwind {
entry:
  %targets = alloca [20 x %struct.FocusEntry], align 4
  %layout = alloca %struct.PopupLayout, align 4
  %id_copy = alloca [160 x i16], align 2

  %sp = getelementptr i8, ptr %ev, i64 24
  %kp = getelementptr i8, ptr %ev, i64 28
  %st = load i32, ptr %sp, align 4
  %kv = load i32, ptr %kp, align 4
  %sh_m = and i32 %st, 1
  %back_tab = icmp ne i32 %sh_m, 0

  switch i32 %kv, label %ret0 [
    i32 65307, label %k_esc   ; Escape
    i32 65289, label %k_tab   ; Tab
    i32 65056, label %k_stab  ; ISO_Left_Tab (Shift+Tab)
    i32 65361, label %k_sl    ; Left
    i32 65362, label %k_sl    ; Up
    i32 65363, label %k_sl    ; Right
    i32 65364, label %k_sl    ; Down
    i32 65365, label %k_sl    ; Page_Up
    i32 65366, label %k_sl    ; Page_Down
    i32 65360, label %k_sl    ; Home
    i32 65367, label %k_sl    ; End
    i32 32,    label %k_act   ; Space
    i32 65293, label %k_act   ; Return
    i32 65421, label %k_act   ; KP_Enter
  ]

k_esc:
  call void @popup_mark_hidden()
  %win = load ptr, ptr @g_popup_win, align 8
  %hw = icmp ne ptr %win, null
  br i1 %hw, label %hide_w, label %esc_done
hide_w:
  call void @gtk_widget_hide(ptr %win)
  br label %esc_done
esc_done:
  call void @app_on_popup_closed()
  ret i32 1

k_stab:
  br label %do_tab
k_tab:
  br label %do_tab
do_tab:
  %back = phi i1 [ true, %k_stab ], [ %back_tab, %k_tab ]
  %nt = call i32 @popup_build_focus_targets(ptr %targets)
  %empty = icmp sle i32 %nt, 0
  br i1 %empty, label %ret1, label %find_cur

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
  ret i32 1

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
  br i1 %ok_sl, label %do_k_sl, label %ret0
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
  switch i32 %kv, label %rep_ksl [
    i32 65361, label %ks_m1 ; Left
    i32 65364, label %ks_m1 ; Down
    i32 65363, label %ks_p1 ; Right
    i32 65362, label %ks_p1 ; Up
    i32 65366, label %ks_m2 ; Page_Down
    i32 65365, label %ks_p2 ; Page_Up
    i32 65360, label %ks_0  ; Home
    i32 65367, label %ks_100 ; End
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
  ret i32 1

k_act:
  %afk = load i32, ptr @g_popup_foc_k, align 4
  %afi = load i32, ptr @g_popup_foc_i, align 4
  %is_fb = icmp eq i32 %afk, 2
  br i1 %is_fb, label %chk_act_en, label %ret0
chk_act_en:
  %en = call i32 @popup_button_enabled(i32 %afi)
  %ok_en = icmp ne i32 %en, 0
  br i1 %ok_en, label %do_act, label %ret1
do_act:
  store i32 1, ptr @g_popup_show_ring, align 4
  call void @popup_trigger_button(i32 %afi)
  call void @popup_invalidate()
  ret i32 1

ret1:
  ret i32 1
ret0:
  ret i32 0
}

; ============================================================================
; Window Creation & Placement
; ============================================================================

define internal i32 @popup_create_window(ptr %pl) nounwind {
entry:
  call void @ensure_css()
  %win = call ptr @gtk_window_new(i32 0) ; GTK_WINDOW_TOPLEVEL
  %ok = icmp ne ptr %win, null
  br i1 %ok, label %setup, label %fail

setup:
  store ptr %win, ptr @g_popup_win, align 8
  call void @gtk_window_set_title(ptr %win, ptr @s_popup_title)
  ; Attach a hidden 0x0 titlebar before decorated=0 so GTK3 Wayland negotiates
  ; client-side mode (mode=1) with KWin instead of requesting server borders.
  %tb = call ptr @gtk_box_new(i32 0, i32 0)
  call void @gtk_widget_set_size_request(ptr %tb, i32 0, i32 0)
  call void @gtk_window_set_titlebar(ptr %win, ptr %tb)
  call void @gtk_window_set_decorated(ptr %win, i32 0)
  call void @gtk_window_set_resizable(ptr %win, i32 0)
  call void @gtk_window_set_keep_above(ptr %win, i32 1)
  call void @gtk_window_set_skip_taskbar_hint(ptr %win, i32 1)
  call void @gtk_window_set_skip_pager_hint(ptr %win, i32 1)
  call void @gtk_window_set_type_hint(ptr %win, i32 1) ; GDK_WINDOW_TYPE_HINT_DIALOG
  call void @gtk_window_set_position(ptr %win, i32 2) ; GTK_WIN_POS_MOUSE

  call void @gtk_widget_set_app_paintable(ptr %win, i32 1)
  %scr = call ptr @gtk_widget_get_screen(ptr %win)
  %vis = call ptr @gdk_screen_get_rgba_visual(ptr %scr)
  %hv = icmp ne ptr %vis, null
  br i1 %hv, label %set_v, label %after_v
set_v:
  call void @gtk_widget_set_visual(ptr %win, ptr %vis)
  br label %after_v

after_v:
  %ctx = call ptr @gtk_widget_get_style_context(ptr %win)
  call void @gtk_style_context_add_class(ptr %ctx, ptr @s_cls_trans)

  %lhp = getelementptr %struct.PopupPlacement, ptr %pl, i64 0, i32 4
  %lh = load float, ptr %lhp, align 4
  %lhi = call i32 @lml_round_f32_to_i32_saturating(float %lh)
  store i32 348, ptr @g_popup_lw, align 4
  store float %lh, ptr @g_popup_lh, align 4
  call void @gtk_window_set_default_size(ptr %win, i32 348, i32 %lhi)

  %da = call ptr @gtk_drawing_area_new()
  store ptr %da, ptr @g_popup_da, align 8
  call void @gtk_widget_set_size_request(ptr %da, i32 348, i32 %lhi)
  call void @gtk_widget_set_can_focus(ptr %da, i32 1)
  call void @gtk_widget_add_events(ptr %da, i32 10518276)
  call void @gtk_container_add(ptr %win, ptr %da)
  call void @gtk_widget_show(ptr %da)

  %s1 = call i64 @g_signal_connect_data(ptr %da, ptr @s_sig_draw, ptr @on_draw, ptr null, ptr null, i32 0)
  %s2 = call i64 @g_signal_connect_data(ptr %da, ptr @s_sig_mot, ptr @on_motion, ptr null, ptr null, i32 0)
  %s3 = call i64 @g_signal_connect_data(ptr %da, ptr @s_sig_lve, ptr @on_leave, ptr null, ptr null, i32 0)
  %s4 = call i64 @g_signal_connect_data(ptr %da, ptr @s_sig_bp, ptr @on_btn_press, ptr null, ptr null, i32 0)
  %s5 = call i64 @g_signal_connect_data(ptr %da, ptr @s_sig_br, ptr @on_btn_release, ptr null, ptr null, i32 0)
  %s6 = call i64 @g_signal_connect_data(ptr %da, ptr @s_sig_scr, ptr @on_scroll, ptr null, ptr null, i32 0)
  %s7 = call i64 @g_signal_connect_data(ptr %win, ptr @s_sig_kp, ptr @on_key_press, ptr null, ptr null, i32 0)
  %s8 = call i64 @g_signal_connect_data(ptr %win, ptr @s_sig_del, ptr @on_delete, ptr null, ptr null, i32 0)
  %s9 = call i64 @g_signal_connect_data(ptr %win, ptr @s_sig_fi, ptr @on_focus_in, ptr null, ptr null, i32 0)
  %s10 = call i64 @g_signal_connect_data(ptr %win, ptr @s_sig_fo, ptr @on_focus_out, ptr null, ptr null, i32 0)

  %zwh = call ptr @memset(ptr @g_popup_wheels, i32 0, i64 64)
  %cnt = load i32, ptr @g_monitor_count, align 4
  store i32 %cnt, ptr @g_popup_prev_cnt, align 4
  store float 0.0, ptr @g_popup_scroll, align 4
  store i32 0, ptr @g_popup_hov_k, align 4
  store i32 0, ptr @g_popup_prs_k, align 4
  store i32 0, ptr @g_popup_foc_k, align 4
  store i32 0, ptr @g_popup_show_ring, align 4
  ret i32 1

fail:
  ret i32 0
}

define internal void @popup_apply_placement(ptr %pl) nounwind {
entry:
  %layout = alloca %struct.PopupLayout, align 4
  %win = load ptr, ptr @g_popup_win, align 8
  %da = load ptr, ptr @g_popup_da, align 8
  %ok = icmp ne ptr %win, null
  br i1 %ok, label %apply, label %done
apply:
  %xp = getelementptr %struct.PopupPlacement, ptr %pl, i64 0, i32 0
  %yp = getelementptr %struct.PopupPlacement, ptr %pl, i64 0, i32 1
  %lhp = getelementptr %struct.PopupPlacement, ptr %pl, i64 0, i32 4
  %x = load i32, ptr %xp, align 4
  %y = load i32, ptr %yp, align 4
  %lh = load float, ptr %lhp, align 4
  %lhi = call i32 @lml_round_f32_to_i32_saturating(float %lh)
  store float %lh, ptr @g_popup_lh, align 4
  %cnt = load i32, ptr @g_monitor_count, align 4
  call void @layout_compute(float %lh, i32 %cnt, ptr %layout)
  call void @popup_clamp_scroll(ptr %layout)
  call void @gtk_widget_set_size_request(ptr %da, i32 348, i32 %lhi)
  call void @gtk_window_resize(ptr %win, i32 348, i32 %lhi)
  ; On X11 this positions the popup near bottom-right; on Wayland compositors ignore move gracefully.
  call void @gtk_window_move(ptr %win, i32 %x, i32 %y)
  call void @popup_invalidate()
  br label %done
done:
  ret void
}

; ============================================================================
; Public PopupController API (matches popup.ll)
; ============================================================================

define dso_local i32 @popup_is_open() nounwind {
entry:
  %w = load ptr, ptr @g_popup_win, align 8
  %v = load i32, ptr @g_popup_visible, align 4
  %ok1 = icmp ne ptr %w, null
  %ok2 = icmp ne i32 %v, 0
  %ok = and i1 %ok1, %ok2
  %r = zext i1 %ok to i32
  ret i32 %r
}

define dso_local i32 @popup_should_suppress_tray_toggle(i32 %has_hide, i64 %hide_id, i64 %latest_id) nounwind {
entry:
  %h = icmp ne i32 %has_hide, 0
  %eq = icmp eq i64 %hide_id, %latest_id
  %s = and i1 %h, %eq
  %r = zext i1 %s to i32
  ret i32 %r
}

; Suppresses immediate re-open if clicking the tray icon just dismissed the popup via focus-out (<250ms).
define dso_local i32 @popup_should_toggle_on_tray_click() nounwind {
entry:
  %open = call i32 @popup_is_open()
  %is_open = icmp ne i32 %open, 0
  br i1 %is_open, label %allow, label %chk_recent
chk_recent:
  %last = load i64, ptr @g_last_focus_hide_ms, align 8
  %has_last = icmp sgt i64 %last, 0
  br i1 %has_last, label %cmp_ms, label %allow
cmp_ms:
  store i64 0, ptr @g_last_focus_hide_ms, align 8
  %now = call i64 @platform_now_ms()
  %dt = sub i64 %now, %last
  %too_soon = icmp slt i64 %dt, 250
  %ge0 = icmp sge i64 %dt, 0
  %sup = and i1 %too_soon, %ge0
  %tog = xor i1 %sup, true
  %r = zext i1 %tog to i32
  ret i32 %r
allow:
  ret i32 1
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
  store i64 0, ptr @g_last_focus_hide_ms, align 8

  call void @platform_work_area_near_cursor(ptr @g_popup_wa)
  %cnt = load i32, ptr @g_monitor_count, align 4
  ; Use logical coordinates (scale=1.0) because GTK3 window sizes/positions are in DIP
  call void @layout_popup_placement(i32 %cnt, ptr @g_popup_wa, float 1.0, ptr %pl)

  %w0 = load ptr, ptr @g_popup_win, align 8
  %exists = icmp ne ptr %w0, null
  br i1 %exists, label %show_win, label %create_new

create_new:
  %ok = call i32 @popup_create_window(ptr %pl)
  %good = icmp ne i32 %ok, 0
  br i1 %good, label %show_win, label %fail

show_win:
  %win = load ptr, ptr @g_popup_win, align 8
  %da = load ptr, ptr @g_popup_da, align 8
  call void @kill_focus_timer()
  store i32 1, ptr @g_popup_visible, align 4
  call void @popup_apply_placement(ptr %pl)
  call void @gtk_widget_show(ptr %win)
  call void @gtk_window_present(ptr %win)
  call void @gtk_widget_grab_focus(ptr %da)
  call void @popup_invalidate()
  ret i32 1

fail:
  ret i32 0
}

define dso_local void @popup_hide() nounwind {
entry:
  %win = load ptr, ptr @g_popup_win, align 8
  %ok = icmp ne ptr %win, null
  br i1 %ok, label %do_hide, label %after
do_hide:
  call void @popup_mark_hidden()
  call void @gtk_widget_hide(ptr %win)
  br label %after
after:
  call void @popup_closed()
  ret void
}

define dso_local void @popup_closed() nounwind {
entry:
  call void @kill_focus_timer()
  ; Drop Cairo pixel buffer immediately when hidden (zero idle pixel memory)
  call void @render_destroy()
  ret void
}

define dso_local void @popup_relayout() nounwind {
entry:
  %pl = alloca %struct.PopupPlacement, align 4
  %win = load ptr, ptr @g_popup_win, align 8
  %ok = icmp ne ptr %win, null
  br i1 %ok, label %do_rel, label %done
do_rel:
  %cnt = load i32, ptr @g_monitor_count, align 4
  call void @layout_popup_placement(i32 %cnt, ptr @g_popup_wa, float 1.0, ptr %pl)
  call void @popup_apply_placement(ptr %pl)
  br label %done
done:
  ret void
}

define dso_local void @popup_destroy_now() nounwind {
entry:
  call void @kill_focus_timer()
  call void @render_destroy()
  %w = load ptr, ptr @g_popup_win, align 8
  store ptr null, ptr @g_popup_win, align 8
  store ptr null, ptr @g_popup_da, align 8
  store i32 0, ptr @g_popup_visible, align 4
  %ok = icmp ne ptr %w, null
  br i1 %ok, label %dest, label %done
dest:
  call void @gtk_widget_destroy(ptr %w)
  br label %done
done:
  ret void
}

define dso_local void @popup_sync_monitors() nounwind {
entry:
  %layout = alloca %struct.PopupLayout, align 4
  %win = load ptr, ptr @g_popup_win, align 8
  %exists = icmp ne ptr %win, null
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
  %da_h = load ptr, ptr @g_popup_da, align 8
  %has_da = icmp ne ptr %da_h, null
  br i1 %has_da, label %clr_cur, label %clamp_and_inv
clr_cur:
  call void @popup_update_cursor(ptr %da_h, i32 0, i32 0)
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
  br label %chk_sb_hov
chk_sb_hov:
  %hk_sb = load i32, ptr @g_popup_hov_k, align 4
  %is_hsb = icmp eq i32 %hk_sb, 3
  br i1 %is_hsb, label %clr_hsb, label %do_inv
clr_hsb:
  store i32 0, ptr @g_popup_hov_k, align 4
  store i32 0, ptr @g_popup_hov_i, align 4
  %da_sb = load ptr, ptr @g_popup_da, align 8
  %has_da_sb = icmp ne ptr %da_sb, null
  br i1 %has_da_sb, label %clr_cur_sb, label %do_inv
clr_cur_sb:
  call void @popup_update_cursor(ptr %da_sb, i32 0, i32 0)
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
  %w = load ptr, ptr @g_popup_win, align 8
  %exists = icmp ne ptr %w, null
  br i1 %exists, label %inv, label %done
inv:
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
  %da_r = load ptr, ptr @g_popup_da, align 8
  %has_da_r = icmp ne ptr %da_r, null
  br i1 %has_da_r, label %clr_cur_r, label %inv
clr_cur_r:
  call void @popup_update_cursor(ptr %da_r, i32 0, i32 0)
  br label %inv
inv:
  call void @popup_invalidate()
  br label %done
done:
  ret void
}

define dso_local void @popup_set_theme_changing(i32 %theme_changing) nounwind {
entry:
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
entry:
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
