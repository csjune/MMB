; test_runner.ll — Console test suite verifying all LLVM IR modules:
; UTF-16/math runtime, monitor state, 5% snap scroll, WheelAccumulator,
; tooltip formatting, request timeout/coalescing, popup layout & hit-test,
; SDF AA renderer bit-for-bit parity, monbcon DDC/WMI scaling & PnP parsing,
; .rsrc icon loading, Windows theme read, and live DDC/WMI discovery smoke test.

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
%struct.ScrollbarLayout = type {
    %struct.RectF,
    %struct.RectF,
    %struct.RectF,
    float
}
%struct.MonitorItem = type { [160 x i16], [128 x i16], i32, i32, i32, i32 }
%struct.BrightnessUpdate = type { i64, [160 x i16], i32 }
%struct.ApplyOutcome = type { i64, [160 x i16], i32, i32, i32, i32 }
%struct.SnapshotItem = type { [160 x i16], [128 x i16], i32 }
%struct.LmlCanvas = type { ptr, i32, i32, i32, i32, i32, i32, i32 }
%struct.LmlByteBuf = type { ptr, i32, i32 }
%struct.RenderState = type {
    ptr, i32, i32, i32, i32, i32, i32, ptr,
    float, i32, i32, i32, i32, i32, i32, i32
}
%struct.MonitorEvent = type {
    i32,
    i64,
    i64,
    i32,
    i32,
    [16 x %struct.ApplyOutcome],
    i32,
    i32,
    [16 x %struct.SnapshotItem],
    i32,
    [160 x i16]
}

; ============================================================================
; Stubs for tray_main.ll callbacks (not linked into mmb_test.exe)
; ============================================================================

define dso_local void @app_post_wake(i32 %k, i32 %a1, i32 %a2, i32 %a3) { ret void }
define dso_local void @app_on_popup_closed() { ret void }
define dso_local void @app_on_brightness_changed(ptr %id, i32 %v) { ret void }
define dso_local void @app_on_brightness_scrolled(ptr %id, i32 %s) { ret void }
define dso_local void @app_on_sync_changed(i32 %s) { ret void }
define dso_local void @app_on_refresh_requested() { ret void }
define dso_local void @app_on_theme_toggle_requested() { ret void }
define dso_local void @tray_post_release_popup() { ret void }
define dso_local void @tray_start_timer(i32 %id, i32 %ms) { ret void }
define dso_local void @tray_stop_timer(i32 %id) { ret void }

; ============================================================================
; External declarations under test
; ============================================================================

@g_monitors = external global [16 x %struct.MonitorItem]
@g_monitor_count = external global i32

declare float @llvm.fabs.f32(float)
declare ptr @lml_alloc_zero(i64)
declare void @lml_free(ptr)
declare i32 @lml_floor_f32_to_i32_saturating(float)
declare i32 @lml_ceil_f32_to_i32_saturating(float)
declare i32 @lml_round_f32_to_i32_saturating(float)
declare float @lml_fclamp(float, float, float)
declare i32 @lml_wstr_len(ptr)
declare i32 @lml_wstr_eq(ptr, ptr)
declare i32 @lml_wstr_eq_bmp_icase(ptr, ptr)
declare i32 @lml_wstr_copy(ptr, i32, ptr)
declare i32 @lml_wstr_format_u32_dec(ptr, i32, i32)
declare void @wstr_normalize_pnp(ptr)
declare void @lml_wstr_trim_inplace(ptr)

declare i32 @state_brightness_after_scroll(i32, i32)
declare i32 @wheel_accumulate(ptr, i32)
declare void @state_replace_snapshots(i64, ptr, i32)
declare void @state_clear()
declare i32 @state_update_brightness(ptr, i32, i32)
declare i32 @state_scroll_all(i32, i32)
declare i32 @state_take_pending(ptr, i32)
declare i32 @state_reconcile_apply(ptr, i32)
declare i32 @state_brightness_for(ptr)
declare void @state_format_tooltip(ptr)

declare float @layout_popup_height_for_count(i32)
declare void @layout_compute(float, i32, ptr)
declare i32 @layout_scrollbar(ptr, float, ptr)
declare i32 @layout_hit_test(ptr, float, float, i32, i32, float, ptr)
declare i32 @layout_slider_value(float, float, float)
declare float @layout_scroll_for_thumb(float, ptr)
declare float @layout_scroll_reveal_row(i32, float, float, float)

declare i32 @req_request_refresh(ptr)
declare void @req_track(i64, ptr, i32)
declare void @req_mark_started(i64, i64)
declare i32 @req_check_timeout(i64)
declare i32 @req_next_timeout_ms(i64)
declare i64 @req_complete_refresh()
declare i32 @req_finish(i64)
declare i32 @req_collect_inflight(ptr, i32)
declare void @req_reset()

declare i32 @lml_theme_system_dark()
declare i32 @lml_theme_accent_rgb(i32)
declare i32 @theme_parse_helper_args(ptr)

declare i32 @mon_raw_to_percent(i32, i32, i32)
declare i32 @mon_percent_to_raw(i32, i32, i32)
declare i32 @mon_pnp_from_device_path(ptr, ptr, i32)
declare i32 @mon_wmi_instance_to_pnp(ptr, ptr, i32)
declare i32 @mon_discover_once(ptr, ptr)

declare i32 @lml_color_to_colorref(i32)
declare i32 @lml_blend_pixel(i32, i32, float, float)
declare float @lml_rounded_box_sdf(float, float, float)
declare void @lml_canvas_init(ptr, ptr, i32, i32, i32)
declare void @lml_canvas_fill_rrect(ptr, float, float, float, float, float, i32, float)
declare void @lml_canvas_stroke_rrect(ptr, float, float, float, float, float, float, i32, float)
declare void @render_paint(ptr, i32, i32, float, ptr, ptr)
declare void @render_destroy()
declare i32 @monitor_worker_start()
declare void @monitor_worker_stop()
declare i32 @monitor_worker_send_refresh(i64)
declare ptr @monitor_worker_try_recv(ptr)
declare ptr @memset(ptr, i32, i64)

declare void @lml_buf_init(ptr)
declare void @lml_buf_free(ptr)
declare i32 @lml_buf_push_cstr(ptr, ptr)
declare i32 @lml_buf_push_u32_dec(ptr, i32)
declare void @lml_test_print(ptr)
declare void @lml_test_reset()
declare void @lml_test_record(ptr, i32)
declare i32 @lml_test_finish()

declare i32 @popup_should_suppress_tray_toggle(i32, i64, i64)

declare dllimport void @ExitProcess(i32)
declare dllimport ptr @GetModuleHandleW(ptr)
declare dllimport ptr @LoadImageW(ptr, ptr, i32, i32, i32, i32)
declare dllimport i32 @DestroyIcon(ptr)
declare dllimport ptr @CreateCompatibleDC(ptr)
declare dllimport i32 @DeleteDC(ptr)
declare dllimport ptr @CreateDIBSection(ptr, ptr, i32, ptr, ptr, i32)
declare dllimport ptr @SelectObject(ptr, ptr)
declare dllimport i32 @DeleteObject(ptr)
declare dllimport i32 @GdiFlush()
declare dllimport void @Sleep(i32)

; ============================================================================
; Test harness globals & messages
; ============================================================================

@g_snaps = internal global [16 x %struct.SnapshotItem] zeroinitializer, align 8
@g_upds = internal global [16 x %struct.BrightnessUpdate] zeroinitializer, align 8
@g_outs = internal global [16 x %struct.ApplyOutcome] zeroinitializer, align 8

@msg_nl = private unnamed_addr constant [3 x i8] c"\0D\0A\00"
@msg_t1 = private unnamed_addr constant [25 x i8] c"runtime & UTF-16 helpers\00"
@msg_t2 = private unnamed_addr constant [26 x i8] c"5% scroll snap & clamping\00"
@msg_t3 = private unnamed_addr constant [17 x i8] c"WheelAccumulator\00"
@msg_t4 = private unnamed_addr constant [33 x i8] c"monitor state & tooltip (<=127u)\00"
@msg_t5 = private unnamed_addr constant [27 x i8] c"request timeout & coalesce\00"
@msg_t6 = private unnamed_addr constant [32 x i8] c"popup layout, slider & hit-test\00"
@msg_t7 = private unnamed_addr constant [36 x i8] c"GDI SDF AA bit-for-bit stroke match\00"
@msg_t8 = private unnamed_addr constant [30 x i8] c"monbcon scaling & PnP parsing\00"
@msg_t9 = private unnamed_addr constant [29 x i8] c"embedded .rsrc icons (1,2,3)\00"
@msg_t10 = private unnamed_addr constant [35 x i8] c"live theme & DDC/WMI monitor probe\00"
@msg_t11 = private unnamed_addr constant [37 x i8] c"end-to-end GDI ClearType popup paint\00"
@msg_t12 = private unnamed_addr constant [33 x i8] c"background monitor worker thread\00"
@msg_t13 = private unnamed_addr constant [34 x i8] c"theme helper CLI argument parsing\00"
@msg_t14 = private unnamed_addr constant [38 x i8] c"edge cases: scroll, queue & scrollbar\00"
@msg_mon_cnt = private unnamed_addr constant [24 x i8] c"  discovered monitors: \00"

; UTF-16 test fixtures
@w_abc = private unnamed_addr constant [4 x i16] [i16 97, i16 98, i16 99, i16 0], align 2 ; "abc"
@w_ABC = private unnamed_addr constant [4 x i16] [i16 65, i16 66, i16 67, i16 0], align 2 ; "ABC"
@w_pad = private unnamed_addr constant [7 x i16] [i16 32, i16 9, i16 104, i16 105, i16 32, i16 10, i16 0], align 2 ; " \thi \n"
@w_hi = private unnamed_addr constant [3 x i16] [i16 104, i16 105, i16 0], align 2 ; "hi"
@w_12345 = private unnamed_addr constant [6 x i16] [i16 49, i16 50, i16 51, i16 52, i16 53, i16 0], align 2 ; "12345"
@w_surr = private unnamed_addr constant [4 x i16] [i16 65, i16 -10179, i16 -8704, i16 0], align 2 ; "A" + U+D83D + U+DE00
@w_A = private unnamed_addr constant [2 x i16] [i16 65, i16 0], align 2 ; "A"
@w_cli_path_trap = private unnamed_addr constant [37 x i16] [i16 34, i16 67, i16 58, i16 92, i16 45, i16 45, i16 109, i16 109, i16 98, i16 45, i16 116, i16 104, i16 101, i16 109, i16 101, i16 45, i16 104, i16 101, i16 108, i16 112, i16 101, i16 114, i16 32, i16 100, i16 97, i16 114, i16 107, i16 92, i16 109, i16 109, i16 98, i16 46, i16 101, i16 120, i16 101, i16 34, i16 0], align 2
@w_cli_dark = private unnamed_addr constant [37 x i16] [i16 34, i16 67, i16 58, i16 92, i16 109, i16 109, i16 98, i16 46, i16 101, i16 120, i16 101, i16 34, i16 32, i16 45, i16 45, i16 109, i16 109, i16 98, i16 45, i16 116, i16 104, i16 101, i16 109, i16 101, i16 45, i16 104, i16 101, i16 108, i16 112, i16 101, i16 114, i16 32, i16 100, i16 97, i16 114, i16 107, i16 0], align 2
@w_cli_light = private unnamed_addr constant [35 x i16] [i16 109, i16 109, i16 98, i16 46, i16 101, i16 120, i16 101, i16 32, i16 45, i16 45, i16 109, i16 109, i16 98, i16 45, i16 116, i16 104, i16 101, i16 109, i16 101, i16 45, i16 104, i16 101, i16 108, i16 112, i16 101, i16 114, i16 32, i16 108, i16 105, i16 103, i16 104, i16 116, i16 32, i16 32, i16 0], align 2
@w_cli_extra = private unnamed_addr constant [34 x i16] [i16 109, i16 109, i16 98, i16 46, i16 101, i16 120, i16 101, i16 32, i16 45, i16 45, i16 109, i16 109, i16 98, i16 45, i16 116, i16 104, i16 101, i16 109, i16 101, i16 45, i16 104, i16 101, i16 108, i16 112, i16 101, i16 114, i16 32, i16 100, i16 97, i16 114, i16 107, i16 32, i16 120, i16 0], align 2
@w_ver = private unnamed_addr constant [10 x i16] [i16 77, i16 77, i16 66, i16 32, i16 48, i16 46, i16 53, i16 46, i16 48, i16 0], align 2 ; "MMB 0.5.0"
@w_tip1 = private unnamed_addr constant [26 x i16] [i16 77, i16 77, i16 66, i16 32, i16 48, i16 46, i16 53, i16 46, i16 48, i16 10, i16 66, i16 114, i16 105, i16 103, i16 104, i16 116, i16 110, i16 101, i16 115, i16 115, i16 58, i16 32, i16 55, i16 48, i16 37, i16 0], align 2 ; "MMB 0.5.0\nBrightness: 70%"
@w_m1_id = private unnamed_addr constant [5 x i16] [i16 100, i16 100, i16 99, i16 49, i16 0], align 2 ; "ddc1"
@w_m2_id = private unnamed_addr constant [5 x i16] [i16 100, i16 100, i16 99, i16 50, i16 0], align 2 ; "ddc2"
@w_dell = private unnamed_addr constant [5 x i16] [i16 68, i16 101, i16 108, i16 108, i16 0], align 2 ; "Dell"
@w_lg = private unnamed_addr constant [3 x i16] [i16 76, i16 71, i16 0], align 2 ; "LG"
; "\\?\DISPLAY#DEL40A9#5&12345&0&UID4352#{guid}"
@w_devpath = private unnamed_addr constant [45 x i16] [i16 92, i16 92, i16 63, i16 92, i16 68, i16 73, i16 83, i16 80, i16 76, i16 65, i16 89, i16 35, i16 68, i16 69, i16 76, i16 52, i16 48, i16 65, i16 57, i16 35, i16 53, i16 38, i16 49, i16 50, i16 51, i16 52, i16 53, i16 38, i16 48, i16 38, i16 85, i16 73, i16 68, i16 52, i16 51, i16 53, i16 50, i16 35, i16 123, i16 103, i16 117, i16 105, i16 100, i16 125, i16 0], align 2
; "DISPLAY\DEL40A9\5&12345&0&UID4352"
@w_pnp_exp = private unnamed_addr constant [34 x i16] [i16 68, i16 73, i16 83, i16 80, i16 76, i16 65, i16 89, i16 92, i16 68, i16 69, i16 76, i16 52, i16 48, i16 65, i16 57, i16 92, i16 53, i16 38, i16 49, i16 50, i16 51, i16 52, i16 53, i16 38, i16 48, i16 38, i16 85, i16 73, i16 68, i16 52, i16 51, i16 53, i16 50, i16 0], align 2
; "DISPLAY\BOE1234\4&ABCD_0"
@w_wmi_in1 = private unnamed_addr constant [25 x i16] [i16 68, i16 73, i16 83, i16 80, i16 76, i16 65, i16 89, i16 92, i16 66, i16 79, i16 69, i16 49, i16 50, i16 51, i16 52, i16 92, i16 52, i16 38, i16 65, i16 66, i16 67, i16 68, i16 95, i16 48, i16 0], align 2
; "DISPLAY\BOE1234\4&ABCD"
@w_wmi_ex1 = private unnamed_addr constant [23 x i16] [i16 68, i16 73, i16 83, i16 80, i16 76, i16 65, i16 89, i16 92, i16 66, i16 79, i16 69, i16 49, i16 50, i16 51, i16 52, i16 92, i16 52, i16 38, i16 65, i16 66, i16 67, i16 68, i16 0], align 2
; "DISPLAY\BOE1234\4&ABCD_"
@w_wmi_in2 = private unnamed_addr constant [24 x i16] [i16 68, i16 73, i16 83, i16 80, i16 76, i16 65, i16 89, i16 92, i16 66, i16 79, i16 69, i16 49, i16 50, i16 51, i16 52, i16 92, i16 52, i16 38, i16 65, i16 66, i16 67, i16 68, i16 95, i16 0], align 2

; ============================================================================
; Test Cases 1..13 (reporting via lml/test)
; ============================================================================

define internal i1 @test_1_runtime() {
  %buf = alloca [32 x i16], align 2
  %l1 = call i32 @lml_wstr_len(ptr @w_abc)
  %ok1 = icmp eq i32 %l1, 3
  %e1 = call i32 @lml_wstr_eq_bmp_icase(ptr @w_abc, ptr @w_ABC)
  %ok2 = icmp ne i32 %e1, 0
  %c1 = call i32 @lml_wstr_copy(ptr %buf, i32 32, ptr @w_pad)
  call void @lml_wstr_trim_inplace(ptr %buf)
  %e2 = call i32 @lml_wstr_eq(ptr %buf, ptr @w_hi)
  %ok3 = icmp ne i32 %e2, 0
  %u1 = call i32 @lml_wstr_format_u32_dec(ptr %buf, i32 32, i32 12345)
  %e3 = call i32 @lml_wstr_eq(ptr %buf, ptr @w_12345)
  %ok4 = icmp ne i32 %e3, 0
  %fl = call i32 @lml_floor_f32_to_i32_saturating(float -1.25)
  %cl = call i32 @lml_ceil_f32_to_i32_saturating(float 1.25)
  %rn = call i32 @lml_round_f32_to_i32_saturating(float 0x4004CCCCC0000000) ; 2.6f
  %ok5 = icmp eq i32 %fl, -2
  %ok6 = icmp eq i32 %cl, 2
  %ok7 = icmp eq i32 %rn, 3
  ; UTF-16 surrogate pair truncation safety: cap=3 must drop dangling high surrogate
  %sl1 = call i32 @lml_wstr_copy(ptr %buf, i32 3, ptr @w_surr)
  %se1 = call i32 @lml_wstr_eq(ptr %buf, ptr @w_A)
  %sl2 = call i32 @lml_wstr_copy(ptr %buf, i32 4, ptr @w_surr)
  %se2 = call i32 @lml_wstr_eq(ptr %buf, ptr @w_surr)
  %ok8 = icmp eq i32 %sl1, 1
  %ok9 = icmp ne i32 %se1, 0
  %ok10 = icmp eq i32 %sl2, 3
  %ok11 = icmp ne i32 %se2, 0
  %a1 = and i1 %ok1, %ok2
  %a2 = and i1 %ok3, %ok4
  %a3 = and i1 %ok5, %ok6
  %a4 = and i1 %ok7, %ok8
  %a5 = and i1 %ok9, %ok10
  %a12 = and i1 %a1, %a2
  %a34 = and i1 %a3, %a4
  %a56 = and i1 %a5, %ok11
  %a14 = and i1 %a12, %a34
  %res = and i1 %a14, %a56
  ret i1 %res
}

define internal i1 @test_2_scroll() {
  %v1 = call i32 @state_brightness_after_scroll(i32 37, i32 1)  ; 40
  %v2 = call i32 @state_brightness_after_scroll(i32 37, i32 -1) ; 35
  %v3 = call i32 @state_brightness_after_scroll(i32 37, i32 2)  ; 45
  %v4 = call i32 @state_brightness_after_scroll(i32 37, i32 -2) ; 30
  %v5 = call i32 @state_brightness_after_scroll(i32 40, i32 1)  ; 45
  %v6 = call i32 @state_brightness_after_scroll(i32 40, i32 -1) ; 35
  %v7 = call i32 @state_brightness_after_scroll(i32 0, i32 -1)  ; 0
  %v8 = call i32 @state_brightness_after_scroll(i32 100, i32 1) ; 100
  %o1 = icmp eq i32 %v1, 40
  %o2 = icmp eq i32 %v2, 35
  %o3 = icmp eq i32 %v3, 45
  %o4 = icmp eq i32 %v4, 30
  %o5 = icmp eq i32 %v5, 45
  %o6 = icmp eq i32 %v6, 35
  %o7 = icmp eq i32 %v7, 0
  %o8 = icmp eq i32 %v8, 100
  %a = and i1 %o1, %o2
  %b = and i1 %o3, %o4
  %c = and i1 %o5, %o6
  %d = and i1 %o7, %o8
  %ab = and i1 %a, %b
  %cd = and i1 %c, %d
  %r = and i1 %ab, %cd
  ret i1 %r
}

define internal i1 @test_3_wheel() {
  %rem = alloca i32, align 4
  store i32 0, ptr %rem, align 4
  %s1 = call i32 @wheel_accumulate(ptr %rem, i32 60)   ; 0 (rem 60)
  %s2 = call i32 @wheel_accumulate(ptr %rem, i32 60)   ; 1 (rem 0)
  %s3 = call i32 @wheel_accumulate(ptr %rem, i32 180)  ; 1 (rem 60)
  %s4 = call i32 @wheel_accumulate(ptr %rem, i32 -60)  ; 0 (direction flip -> rem -60)
  %s5 = call i32 @wheel_accumulate(ptr %rem, i32 -60)  ; -1 (rem 0)
  %o1 = icmp eq i32 %s1, 0
  %o2 = icmp eq i32 %s2, 1
  %o3 = icmp eq i32 %s3, 1
  %o4 = icmp eq i32 %s4, 0
  %o5 = icmp eq i32 %s5, -1
  %a = and i1 %o1, %o2
  %b = and i1 %o3, %o4
  %ab = and i1 %a, %b
  %r = and i1 %ab, %o5
  ret i1 %r
}

define internal i1 @test_4_state_tooltip() {
  %tip = alloca [128 x i16], align 2
  call void @state_clear()
  call void @state_format_tooltip(ptr %tip)
  %e0 = call i32 @lml_wstr_eq(ptr %tip, ptr @w_ver)
  %ok0 = icmp ne i32 %e0, 0

  ; 1 monitor @ 70%
  %s0_id = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 0, i32 0, i64 0
  %s0_nm = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 0, i32 1, i64 0
  %s0_br = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 0, i32 2
  %c1 = call i32 @lml_wstr_copy(ptr %s0_id, i32 160, ptr @w_m1_id)
  %c2 = call i32 @lml_wstr_copy(ptr %s0_nm, i32 128, ptr @w_dell)
  store i32 70, ptr %s0_br, align 4
  call void @state_replace_snapshots(i64 1, ptr @g_snaps, i32 1)
  call void @state_format_tooltip(ptr %tip)
  %e1 = call i32 @lml_wstr_eq(ptr %tip, ptr @w_tip1)
  %ok1 = icmp ne i32 %e1, 0

  ; 2 monitors + sync_all update + pending + reconcile failure rollback
  %s1_id = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 1, i32 0, i64 0
  %s1_nm = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 1, i32 1, i64 0
  %s1_br = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 1, i32 2
  %c3 = call i32 @lml_wstr_copy(ptr %s1_id, i32 160, ptr @w_m2_id)
  %c4 = call i32 @lml_wstr_copy(ptr %s1_nm, i32 128, ptr @w_lg)
  store i32 40, ptr %s1_br, align 4
  call void @state_replace_snapshots(i64 2, ptr @g_snaps, i32 2)
  %chg = call i32 @state_update_brightness(ptr @w_m1_id, i32 85, i32 1)
  %b1 = call i32 @state_brightness_for(ptr @w_m1_id)
  %b2 = call i32 @state_brightness_for(ptr @w_m2_id)
  %ok2 = icmp eq i32 %b1, 85
  %ok3 = icmp eq i32 %b2, 85
  %np = call i32 @state_take_pending(ptr @g_upds, i32 16)
  %ok4 = icmp eq i32 %np, 2

  ; Reconcile failure on m2 -> reverts m2 to 40
  %o0_g = getelementptr [16 x %struct.ApplyOutcome], ptr @g_outs, i64 0, i64 0, i32 0
  %o0_id = getelementptr [16 x %struct.ApplyOutcome], ptr @g_outs, i64 0, i64 0, i32 1, i64 0
  %o0_rq = getelementptr [16 x %struct.ApplyOutcome], ptr @g_outs, i64 0, i64 0, i32 2
  %o0_ef = getelementptr [16 x %struct.ApplyOutcome], ptr @g_outs, i64 0, i64 0, i32 3
  %o0_he = getelementptr [16 x %struct.ApplyOutcome], ptr @g_outs, i64 0, i64 0, i32 4
  %o0_fl = getelementptr [16 x %struct.ApplyOutcome], ptr @g_outs, i64 0, i64 0, i32 5
  store i64 2, ptr %o0_g, align 8
  %c5 = call i32 @lml_wstr_copy(ptr %o0_id, i32 160, ptr @w_m2_id)
  store i32 85, ptr %o0_rq, align 4
  store i32 40, ptr %o0_ef, align 4
  store i32 1, ptr %o0_he, align 4
  store i32 1, ptr %o0_fl, align 4
  %errs = call i32 @state_reconcile_apply(ptr @g_outs, i32 1)
  %b2_after = call i32 @state_brightness_for(ptr @w_m2_id)
  %ok5 = icmp eq i32 %errs, 1
  %ok6 = icmp eq i32 %b2_after, 40

  call void @state_format_tooltip(ptr %tip)
  %tlen = call i32 @lml_wstr_len(ptr %tip)
  %ok7 = icmp ule i32 %tlen, 127

  call void @state_clear()
  %a1 = and i1 %ok0, %ok1
  %a2 = and i1 %ok2, %ok3
  %a3 = and i1 %ok4, %ok5
  %a4 = and i1 %ok6, %ok7
  %a12 = and i1 %a1, %a2
  %a34 = and i1 %a3, %a4
  %res = and i1 %a12, %a34
  ret i1 %res
}

define internal i1 @test_5_requests() {
  %id1 = alloca i64, align 8
  %id2 = alloca i64, align 8
  %u1 = alloca %struct.BrightnessUpdate, align 8
  %u2 = alloca %struct.BrightnessUpdate, align 8
  call void @req_reset()

  ; Part 1: Coalescing & stalled -> follow-up refresh must still clear stall on old req finish
  %d1 = call i32 @req_request_refresh(ptr %id1) ; 0 = Send
  %r1 = load i64, ptr %id1, align 8
  %d2 = call i32 @req_request_refresh(ptr %id2) ; 1 = Coalesced
  call void @req_track(i64 %r1, ptr null, i32 0)
  call void @req_mark_started(i64 %r1, i64 1000)
  %t0 = call i32 @req_check_timeout(i64 10999) ; 0
  %t1 = call i32 @req_check_timeout(i64 11000) ; 1 = Stalled
  %t2 = call i32 @req_check_timeout(i64 15000) ; 0 (already stalled)
  %t3 = call i32 @req_check_timeout(i64 31000) ; 2 = Abandon
  %fu = call i64 @req_complete_refresh()       ; >0 (coalesced follow-up)
  ; Enqueue follow-up BEFORE finishing old req (matches ev_refreshed send_fu -> fin_ref)
  call void @req_track(i64 %fu, ptr null, i32 0)
  %f_old = call i32 @req_finish(i64 %r1)       ; must clear stall!
  %d_after = call i32 @req_request_refresh(ptr %id2) ; must be 1 (Coalesced), NOT 2 (Deferred/stalled)

  ; Part 2: Refresh queued behind active apply must NOT erase apply timeout or updates
  call void @req_reset()
  %u1_id = getelementptr %struct.BrightnessUpdate, ptr %u1, i64 0, i32 1, i64 0
  %u2_id = getelementptr %struct.BrightnessUpdate, ptr %u2, i64 0, i32 1, i64 0
  %cu1 = call i32 @lml_wstr_copy(ptr %u1_id, i32 160, ptr @w_m1_id)
  %cu2 = call i32 @lml_wstr_copy(ptr %u2_id, i32 160, ptr @w_m2_id)
  call void @req_track(i64 100, ptr %u1, i32 1)
  call void @req_mark_started(i64 100, i64 5000)
  %d3 = call i32 @req_request_refresh(ptr %id1) ; 0 = Send
  %r3 = load i64, ptr %id1, align 8
  call void @req_track(i64 %r3, ptr %u2, i32 1)
  %ta1 = call i32 @req_check_timeout(i64 15000) ; 1 = Stalled (front apply still tracked!)
  %ta2 = call i32 @req_check_timeout(i64 35000) ; 2 = Abandon
  %coll = call i32 @req_collect_inflight(ptr @g_upds, i32 16) ; 2 updates collected
  call void @req_reset()

  %o1 = icmp eq i32 %d1, 0
  %o2 = icmp eq i32 %d2, 1
  %o3 = icmp eq i32 %t0, 0
  %o4 = icmp eq i32 %t1, 1
  %o5 = icmp eq i32 %t2, 0
  %o6 = icmp eq i32 %t3, 2
  %o7 = icmp ugt i64 %fu, %r1
  %o8 = icmp eq i32 %d_after, 1
  %o9 = icmp eq i32 %d3, 0
  %o10 = icmp eq i32 %ta1, 1
  %o11 = icmp eq i32 %ta2, 2
  %o12 = icmp eq i32 %coll, 2
  %a = and i1 %o1, %o2
  %b = and i1 %o3, %o4
  %c = and i1 %o5, %o6
  %d = and i1 %o7, %o8
  %e = and i1 %o9, %o10
  %f = and i1 %o11, %o12
  %ab = and i1 %a, %b
  %cd = and i1 %c, %d
  %ef = and i1 %e, %f
  %abcd = and i1 %ab, %cd
  %r = and i1 %abcd, %ef
  ret i1 %r
}

define internal i1 @test_6_layout_popup() {
  %layout = alloca %struct.PopupLayout, align 4
  %hidx = alloca i32, align 4
  %h0 = call float @layout_popup_height_for_count(i32 0)  ; 179.0
  %h1 = call float @layout_popup_height_for_count(i32 1)  ; 148.0 (min clamp: 75+70=145 -> 148)
  %h2 = call float @layout_popup_height_for_count(i32 2)  ; 227.0 (75 + 152)
  %h10 = call float @layout_popup_height_for_count(i32 10) ; 560.0 (max clamp)
  %o1 = fcmp oeq float %h0, 1.790000e+02
  %o2 = fcmp oeq float %h1, 1.480000e+02
  %o3 = fcmp oeq float %h2, 2.270000e+02
  %o4 = fcmp oeq float %h10, 5.600000e+02

  ; Slider snapping
  %sv0 = call i32 @layout_slider_value(float 24.0, float 24.0, float 274.0)  ; 0
  %sv50 = call i32 @layout_slider_value(float 149.0, float 24.0, float 274.0) ; 50
  %sv100 = call i32 @layout_slider_value(float 274.0, float 24.0, float 274.0) ; 100
  %o5 = icmp eq i32 %sv0, 0
  %o6 = icmp eq i32 %sv50, 50
  %o7 = icmp eq i32 %sv100, 100

  ; Hit-test button Sync (222..254, btn_y for h2=227: body=152, div=172, footer=173, btn_y=183..215)
  call void @layout_compute(float 2.270000e+02, i32 2, ptr %layout)
  %hk = call i32 @layout_hit_test(ptr %layout, float 2.300000e+02, float 1.950000e+02, i32 2, i32 0, float 0.0, ptr %hidx)
  %hi = load i32, ptr %hidx, align 4
  %o8 = icmp eq i32 %hk, 2
  %o9 = icmp eq i32 %hi, 0

  ; Tray toggle suppression
  %sp1 = call i32 @popup_should_suppress_tray_toggle(i32 1, i64 12, i64 12) ; 1
  %sp2 = call i32 @popup_should_suppress_tray_toggle(i32 1, i64 12, i64 13) ; 0
  %sp3 = call i32 @popup_should_suppress_tray_toggle(i32 0, i64 12, i64 12) ; 0
  %o10 = icmp eq i32 %sp1, 1
  %o11 = icmp eq i32 %sp2, 0
  %o12 = icmp eq i32 %sp3, 0

  %g1 = and i1 %o1, %o2
  %g2 = and i1 %o3, %o4
  %g3 = and i1 %o5, %o6
  %g4 = and i1 %o7, %o8
  %g5 = and i1 %o9, %o10
  %g6 = and i1 %o11, %o12
  %g12 = and i1 %g1, %g2
  %g34 = and i1 %g3, %g4
  %g56 = and i1 %g5, %g6
  %ga = and i1 %g12, %g34
  %r = and i1 %ga, %g56
  ret i1 %r
}

define internal i1 @test_7_sdf_renderer() {
entry:
  %c = alloca %struct.LmlCanvas, align 8
  %cr = call i32 @lml_color_to_colorref(i32 1193046) ; 0x123456 -> 0x00563412 = 5649426
  %ok1 = icmp eq i32 %cr, 5649426
  %bl = call i32 @lml_blend_pixel(i32 -16777216, i32 16777215, float 5.000000e-01, float 1.0) ; 0xFF808080 = -8355712
  %ok2 = icmp eq i32 %bl, -8355712

  ; Fill rounded rect 20x20
  %buf20 = call ptr @lml_alloc_zero(i64 1600) ; 400 * 4
  br label %init20
init20:
  %k = phi i64 [ 0, %entry ], [ %k1, %init20 ]
  %p = getelementptr i32, ptr %buf20, i64 %k
  store i32 -14671840, ptr %p, align 4 ; 0xFF202020
  %k1 = add i64 %k, 1
  %m20 = icmp ult i64 %k1, 400
  br i1 %m20, label %init20, label %run20

run20:
  call void @lml_canvas_init(ptr %c, ptr %buf20, i32 20, i32 20, i32 20)
  call void @lml_canvas_fill_rrect(ptr %c, float 2.0, float 2.0, float 1.800000e+01, float 1.800000e+01, float 6.0, i32 16777215, float 1.0)
  %center_p = getelementptr i32, ptr %buf20, i64 210 ; 10*20+10
  %corner_p = getelementptr i32, ptr %buf20, i64 42  ; 2*20+2
  %center = load i32, ptr %center_p, align 4
  %corner = load i32, ptr %corner_p, align 4
  %ok3 = icmp eq i32 %center, -1        ; 0xFFFFFFFF
  %ok4 = icmp eq i32 %corner, -14671840 ; 0xFF202020
  call void @lml_free(ptr %buf20)

  ; Bit-for-bit stroke_rrect vs brute-force SDF on 64x48
  %fast = call ptr @lml_alloc_zero(i64 12288) ; 64*48*4
  %ref = call ptr @lml_alloc_zero(i64 12288)
  br label %init64
init64:
  %j = phi i64 [ 0, %run20 ], [ %j1, %init64 ]
  %fp = getelementptr i32, ptr %fast, i64 %j
  %rp = getelementptr i32, ptr %ref, i64 %j
  store i32 -14671840, ptr %fp, align 4
  store i32 -14671840, ptr %rp, align 4
  %j1 = add i64 %j, 1
  %m64 = icmp ult i64 %j1, 3072
  br i1 %m64, label %init64, label %run_stroke

run_stroke:
  call void @lml_canvas_init(ptr %c, ptr %fast, i32 64, i32 48, i32 64)
  call void @lml_canvas_stroke_rrect(ptr %c, float 5.000000e-01, float 5.000000e-01, float 6.350000e+01, float 4.750000e+01, float 1.125000e+01, float 1.5, i32 6316128, float 1.0)
  ; Brute-force reference: hx=31.5, hy=23.5, cx=32.0, cy=24.0, r=11.25, hs=0.75
  br label %bf_y
bf_y:
  %y = phi i32 [ 0, %run_stroke ], [ %y1, %bf_ynext ]
  %yf = sitofp i32 %y to float
  %py = fadd float %yf, 5.000000e-01
  %py_cy = fsub float %py, 2.400000e+01
  %ady = call float @llvm.fabs.f32(float %py_cy)
  %dy = fsub float %ady, 1.225000e+01 ; 23.5 - 11.25
  %y64 = zext i32 %y to i64
  %roff = mul i64 %y64, 64
  br label %bf_x
bf_x:
  %x = phi i32 [ 0, %bf_y ], [ %x1, %bf_xnext ]
  %xf = sitofp i32 %x to float
  %px = fadd float %xf, 5.000000e-01
  %px_cx = fsub float %px, 3.200000e+01
  %adx = call float @llvm.fabs.f32(float %px_cx)
  %dx = fsub float %adx, 2.025000e+01 ; 31.5 - 11.25
  %sd0 = call float @lml_rounded_box_sdf(float %dx, float %dy, float 1.125000e+01)
  %sd = call float @llvm.fabs.f32(float %sd0)
  %dist = fsub float %sd, 7.500000e-01
  %cov0 = fsub float 5.000000e-01, %dist
  %cov = call float @lml_fclamp(float %cov0, float 0.0, float 1.0)
  %vis = fcmp ogt float %cov, 0.0
  br i1 %vis, label %bf_put, label %bf_xnext
bf_put:
  %x64 = zext i32 %x to i64
  %idx = add i64 %roff, %x64
  %el = getelementptr i32, ptr %ref, i64 %idx
  %dst = load i32, ptr %el, align 4
  %nb = call i32 @lml_blend_pixel(i32 %dst, i32 6316128, float 1.0, float %cov)
  store i32 %nb, ptr %el, align 4
  br label %bf_xnext
bf_xnext:
  %x1 = add i32 %x, 1
  %xm = icmp slt i32 %x1, 64
  br i1 %xm, label %bf_x, label %bf_ynext
bf_ynext:
  %y1 = add i32 %y, 1
  %ym = icmp slt i32 %y1, 48
  br i1 %ym, label %bf_y, label %cmp_init

cmp_init:
  br label %cmp_loop
cmp_loop:
  %ci = phi i64 [ 0, %cmp_init ], [ %ci1, %cmp_next ]
  %p1 = getelementptr i32, ptr %fast, i64 %ci
  %p2 = getelementptr i32, ptr %ref, i64 %ci
  %v1 = load i32, ptr %p1, align 4
  %v2 = load i32, ptr %p2, align 4
  %eq = icmp eq i32 %v1, %v2
  br i1 %eq, label %cmp_next, label %cmp_done
cmp_next:
  %ci1 = add i64 %ci, 1
  %cm = icmp ult i64 %ci1, 3072
  br i1 %cm, label %cmp_loop, label %cmp_done
cmp_done:
  %match = phi i1 [ false, %cmp_loop ], [ true, %cmp_next ]
  call void @lml_free(ptr %fast)
  call void @lml_free(ptr %ref)

  %a1 = and i1 %ok1, %ok2
  %a2 = and i1 %ok3, %ok4
  %a12 = and i1 %a1, %a2
  %res = and i1 %a12, %match
  ret i1 %res
}

define internal i1 @test_8_monbcon_math() {
  %pnp = alloca [160 x i16], align 2
  %r1 = call i32 @mon_raw_to_percent(i32 10, i32 10, i32 90)      ; 0
  %r2 = call i32 @mon_raw_to_percent(i32 50, i32 10, i32 90)      ; 50
  %r3 = call i32 @mon_raw_to_percent(i32 90, i32 10, i32 90)      ; 100
  %r4 = call i32 @mon_raw_to_percent(i32 1, i32 1, i32 19200)     ; 0
  %r5 = call i32 @mon_raw_to_percent(i32 19200, i32 1, i32 19200) ; 100
  %r6 = call i32 @mon_raw_to_percent(i32 5, i32 5, i32 5)         ; 100
  %r7 = call i32 @mon_percent_to_raw(i32 50, i32 10, i32 90)      ; 50
  %r8 = call i32 @mon_percent_to_raw(i32 100, i32 0, i32 -1)      ; -1 (u32::MAX)

  %p1 = call i32 @mon_pnp_from_device_path(ptr @w_devpath, ptr %pnp, i32 160)
  %pe1 = call i32 @lml_wstr_eq(ptr %pnp, ptr @w_pnp_exp)
  %p2 = call i32 @mon_wmi_instance_to_pnp(ptr @w_wmi_in1, ptr %pnp, i32 160)
  %pe2 = call i32 @lml_wstr_eq(ptr %pnp, ptr @w_wmi_ex1)
  %p3 = call i32 @mon_wmi_instance_to_pnp(ptr @w_wmi_in2, ptr %pnp, i32 160)
  %pe3 = call i32 @lml_wstr_eq(ptr %pnp, ptr @w_wmi_in2)

  %o1 = icmp eq i32 %r1, 0
  %o2 = icmp eq i32 %r2, 50
  %o3 = icmp eq i32 %r3, 100
  %o4 = icmp eq i32 %r4, 0
  %o5 = icmp eq i32 %r5, 100
  %o6 = icmp eq i32 %r6, 100
  %o7 = icmp eq i32 %r7, 50
  %o8 = icmp eq i32 %r8, -1
  %o9 = icmp ne i32 %p1, 0
  %o10 = icmp ne i32 %pe1, 0
  %o11 = icmp ne i32 %p2, 0
  %o12 = icmp ne i32 %pe2, 0
  %o13 = icmp ne i32 %p3, 0
  %o14 = icmp ne i32 %pe3, 0

  %g1 = and i1 %o1, %o2
  %g2 = and i1 %o3, %o4
  %g3 = and i1 %o5, %o6
  %g4 = and i1 %o7, %o8
  %g5 = and i1 %o9, %o10
  %g6 = and i1 %o11, %o12
  %g7 = and i1 %o13, %o14
  %ga = and i1 %g1, %g2
  %gb = and i1 %g3, %g4
  %gc = and i1 %g5, %g6
  %gab = and i1 %ga, %gb
  %gcd = and i1 %gc, %g7
  %res = and i1 %gab, %gcd
  ret i1 %res
}

define internal i1 @test_9_rsrc_icons() {
  %hinst = call ptr @GetModuleHandleW(ptr null)
  %i1 = call ptr @LoadImageW(ptr %hinst, ptr inttoptr (i64 1 to ptr), i32 1, i32 32, i32 32, i32 0)
  %i2 = call ptr @LoadImageW(ptr %hinst, ptr inttoptr (i64 2 to ptr), i32 1, i32 16, i32 16, i32 0)
  %i3 = call ptr @LoadImageW(ptr %hinst, ptr inttoptr (i64 3 to ptr), i32 1, i32 16, i32 16, i32 0)
  %o1 = icmp ne ptr %i1, null
  %o2 = icmp ne ptr %i2, null
  %o3 = icmp ne ptr %i3, null
  %d1 = call i32 @DestroyIcon(ptr %i1)
  %d2 = call i32 @DestroyIcon(ptr %i2)
  %d3 = call i32 @DestroyIcon(ptr %i3)
  %a = and i1 %o1, %o2
  %r = and i1 %a, %o3
  ret i1 %r
}

define internal i1 @test_10_live_hw() {
  %cnt = alloca i32, align 4
  %sb = alloca %struct.LmlByteBuf, align 8
  store i32 0, ptr %cnt, align 4
  %dark = call i32 @lml_theme_system_dark()
  %acc = call i32 @lml_theme_accent_rgb(i32 %dark)
  %ok_acc = icmp ne i32 %acc, 0
  %disc_ok = call i32 @mon_discover_once(ptr @g_snaps, ptr %cnt)
  %n = load i32, ptr %cnt, align 4
  call void @lml_buf_init(ptr %sb)
  %b1 = call i32 @lml_buf_push_cstr(ptr %sb, ptr @msg_mon_cnt)
  %b2 = call i32 @lml_buf_push_u32_dec(ptr %sb, i32 %n)
  %b3 = call i32 @lml_buf_push_cstr(ptr %sb, ptr @msg_nl)
  %sp = load ptr, ptr %sb, align 8
  call void @lml_test_print(ptr %sp)
  call void @lml_buf_free(ptr %sb)
  %ok_d = icmp ne i32 %disc_ok, 0
  %r = and i1 %ok_acc, %ok_d
  ret i1 %r
}

define internal i1 @test_11_full_render() {
entry:
  %bmi = alloca [44 x i8], align 4
  %bits = alloca ptr, align 8
  %layout = alloca %struct.PopupLayout, align 4
  %rs = alloca %struct.RenderState, align 8

  ; Prepare 1 sample monitor
  %s0_id = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 0, i32 0, i64 0
  %s0_nm = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 0, i32 1, i64 0
  %s0_br = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 0, i32 2
  %c1 = call i32 @lml_wstr_copy(ptr %s0_id, i32 160, ptr @w_m1_id)
  %c2 = call i32 @lml_wstr_copy(ptr %s0_nm, i32 128, ptr @w_dell)
  store i32 65, ptr %s0_br, align 4
  call void @state_replace_snapshots(i64 1, ptr @g_snaps, i32 1)

  ; Create 348x148 offscreen target DIB
  %dc = call ptr @CreateCompatibleDC(ptr null)
  %z0 = call ptr @memset(ptr %bmi, i32 0, i64 44)
  store i32 40, ptr %bmi, align 4
  %p4 = getelementptr i8, ptr %bmi, i64 4
  store i32 348, ptr %p4, align 4
  %p8 = getelementptr i8, ptr %bmi, i64 8
  store i32 -148, ptr %p8, align 4
  %p12 = getelementptr i8, ptr %bmi, i64 12
  store i16 1, ptr %p12, align 2
  %p14 = getelementptr i8, ptr %bmi, i64 14
  store i16 32, ptr %p14, align 2
  store ptr null, ptr %bits, align 8
  %bmp = call ptr @CreateDIBSection(ptr %dc, ptr %bmi, i32 0, ptr %bits, ptr null, i32 0)
  %old = call ptr @SelectObject(ptr %dc, ptr %bmp)

  call void @layout_compute(float 1.480000e+02, i32 1, ptr %layout)
  store %struct.RenderState zeroinitializer, ptr %rs, align 8
  %r0 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 0
  %r1 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 1
  %r2 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 2
  %r3 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 3
  %r4 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 4
  %r7 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 7
  %r15 = getelementptr %struct.RenderState, ptr %rs, i64 0, i32 15
  store ptr @g_monitors, ptr %r0, align 8
  store i32 1, ptr %r1, align 4
  store i32 1, ptr %r2, align 4        ; dark_mode = 1
  store i32 5030655, ptr %r3, align 4  ; #4CC2FF
  store i32 1, ptr %r4, align 4        ; sync_all = 1
  store ptr @w_ver, ptr %r7, align 8
  store i32 1, ptr %r15, align 4       ; has_dwm_rounding = 1

  call void @render_paint(ptr %dc, i32 348, i32 148, float 9.600000e+01, ptr %layout, ptr %rs)
  ; Second paint exercises palette cache hit path
  call void @render_paint(ptr %dc, i32 348, i32 148, float 9.600000e+01, ptr %layout, ptr %rs)
  %fl = call i32 @GdiFlush()

  ; Verify target DIB received dark bg (0xFF202020) AND non-bg accent/text pixels
  %px = load ptr, ptr %bits, align 8
  %n = mul i64 348, 148
  br label %scan
scan:
  %i = phi i64 [ 0, %entry ], [ %i1, %scan ]
  %bg_c = phi i32 [ 0, %entry ], [ %bg1, %scan ]
  %fg_c = phi i32 [ 0, %entry ], [ %fg1, %scan ]
  %ep = getelementptr i32, ptr %px, i64 %i
  %v = load i32, ptr %ep, align 4
  %v_rgb = and i32 %v, 16777215
  %is_bg = icmp eq i32 %v_rgb, 2105376 ; 0x202020
  %is_fg = icmp ne i32 %v_rgb, 2105376
  %ba = zext i1 %is_bg to i32
  %fa = zext i1 %is_fg to i32
  %bg1 = add i32 %bg_c, %ba
  %fg1 = add i32 %fg_c, %fa
  %i1 = add i64 %i, 1
  %more = icmp ult i64 %i1, %n
  br i1 %more, label %scan, label %paint_light

paint_light:
  ; Third paint switches to light mode + different accent + null status (verifies palette cache invalidation & null status guard)
  store i32 0, ptr %r2, align 4        ; dark_mode = 0
  store i32 26560, ptr %r3, align 4    ; #0067C0
  store ptr null, ptr %r7, align 8
  call void @render_paint(ptr %dc, i32 348, i32 148, float 9.600000e+01, ptr %layout, ptr %rs)
  %fl2 = call i32 @GdiFlush()
  br label %scan_light

scan_light:
  %li = phi i64 [ 0, %paint_light ], [ %li1, %scan_light ]
  %lbg_c = phi i32 [ 0, %paint_light ], [ %lbg1, %scan_light ]
  %lep = getelementptr i32, ptr %px, i64 %li
  %lv = load i32, ptr %lep, align 4
  %lv_rgb = and i32 %lv, 16777215
  %is_lbg = icmp eq i32 %lv_rgb, 15987699 ; 0xF3F3F3
  %lba = zext i1 %is_lbg to i32
  %lbg1 = add i32 %lbg_c, %lba
  %li1 = add i64 %li, 1
  %lmore = icmp ult i64 %li1, %n
  br i1 %lmore, label %scan_light, label %done_scan

done_scan:
  call void @render_destroy()
  %so = call ptr @SelectObject(ptr %dc, ptr %old)
  %db = call i32 @DeleteObject(ptr %bmp)
  %dd = call i32 @DeleteDC(ptr %dc)
  call void @state_clear()
  %ok1 = icmp sgt i32 %bg1, 10000
  %ok2 = icmp sgt i32 %fg1, 1000
  %ok3 = icmp sgt i32 %lbg1, 10000
  %ok12 = and i1 %ok1, %ok2
  %res = and i1 %ok12, %ok3
  ret i1 %res
}

define internal i1 @test_12_worker_thread() {
entry:
  %disc = alloca i32, align 4
  %st = call i32 @monitor_worker_start()
  %ok_st = icmp ne i32 %st, 0
  br i1 %ok_st, label %send, label %fail
send:
  %sq = call i32 @monitor_worker_send_refresh(i64 42)
  %ok_sq = icmp ne i32 %sq, 0
  br i1 %ok_sq, label %poll, label %stop_fail
poll:
  %iter = phi i32 [ 0, %send ], [ %iter1, %poll_sleep ]
  %got_st = phi i32 [ 0, %send ], [ %got_st_next, %poll_sleep ]
  %got_rf = phi i32 [ 0, %send ], [ %got_rf_next, %poll_sleep ]
  %ev = call ptr @monitor_worker_try_recv(ptr %disc)
  %has = icmp ne ptr %ev, null
  br i1 %has, label %inspect, label %poll_sleep
inspect:
  %kind = load i32, ptr %ev, align 4
  %reqp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 1
  %rid = load i64, ptr %reqp, align 8
  %k1 = icmp eq i32 %kind, 1
  br i1 %k1, label %on_st, label %chk_rf
on_st:
  call void @lml_free(ptr %ev)
  %r42_s = icmp eq i64 %rid, 42
  %gs1_s = select i1 %r42_s, i32 1, i32 %got_st
  br label %after_ev
chk_rf:
  %k2 = icmp eq i32 %kind, 2
  br i1 %k2, label %on_rf, label %on_other
on_rf:
  %genp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 2
  %rokp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 6
  %gen = load i64, ptr %genp, align 8
  %rok = load i32, ptr %rokp, align 4
  call void @lml_free(ptr %ev)
  %r42_r = icmp eq i64 %rid, 42
  %g1 = icmp eq i64 %gen, 1
  %ro1 = icmp ne i32 %rok, 0
  %rf_h1 = and i1 %r42_r, %g1
  %rf_h = and i1 %rf_h1, %ro1
  %gr1_r = select i1 %rf_h, i32 1, i32 %got_rf
  br label %after_ev
on_other:
  call void @lml_free(ptr %ev)
  br label %after_ev
after_ev:
  %gs1 = phi i32 [ %gs1_s, %on_st ], [ %got_st, %on_rf ], [ %got_st, %on_other ]
  %gr1 = phi i32 [ %got_rf, %on_st ], [ %gr1_r, %on_rf ], [ %got_rf, %on_other ]
  %both = and i32 %gs1, %gr1
  %done_ok = icmp ne i32 %both, 0
  br i1 %done_ok, label %stop_ok, label %poll_sleep
poll_sleep:
  %got_st_next = phi i32 [ %got_st, %poll ], [ %gs1, %after_ev ]
  %got_rf_next = phi i32 [ %got_rf, %poll ], [ %gr1, %after_ev ]
  call void @Sleep(i32 20)
  %iter1 = add i32 %iter, 1
  %cont = icmp slt i32 %iter1, 250 ; up to 5 seconds
  br i1 %cont, label %poll, label %stop_fail
stop_ok:
  call void @monitor_worker_stop()
  ret i1 true
stop_fail:
  call void @monitor_worker_stop()
  br label %fail
fail:
  ret i1 false
}

define internal i1 @test_13_theme_cli() {
  %m1 = call i32 @theme_parse_helper_args(ptr @w_cli_path_trap) ; -1 (flag inside exe path)
  %m2 = call i32 @theme_parse_helper_args(ptr @w_cli_dark)      ; 1
  %m3 = call i32 @theme_parse_helper_args(ptr @w_cli_light)     ; 0
  %m4 = call i32 @theme_parse_helper_args(ptr @w_cli_extra)     ; -1 (trailing garbage)
  %o1 = icmp eq i32 %m1, -1
  %o2 = icmp eq i32 %m2, 1
  %o3 = icmp eq i32 %m3, 0
  %o4 = icmp eq i32 %m4, -1
  %a = and i1 %o1, %o2
  %b = and i1 %o3, %o4
  %r = and i1 %a, %b
  ret i1 %r
}

define internal i1 @test_14_edge_cases() {
entry:
  %layout = alloca %struct.PopupLayout, align 4
  %sbl = alloca %struct.ScrollbarLayout, align 4
  %wrem = alloca i32, align 4

  ; 1. O(1) scroll math edge cases: 0, INT_MIN, INT_MAX, extreme steps & out-of-range current
  %s0 = call i32 @state_brightness_after_scroll(i32 37, i32 0)            ; 37
  %smin = call i32 @state_brightness_after_scroll(i32 50, i32 -2147483648) ; 0
  %smax = call i32 @state_brightness_after_scroll(i32 50, i32 2147483647)  ; 100
  %sneg = call i32 @state_brightness_after_scroll(i32 -100, i32 2)        ; 5
  %shi = call i32 @state_brightness_after_scroll(i32 106, i32 -2)         ; 95
  %ok_s0 = icmp eq i32 %s0, 37
  %ok_smin = icmp eq i32 %smin, 0
  %ok_smax = icmp eq i32 %smax, 100
  %ok_sneg = icmp eq i32 %sneg, 5
  %ok_shi = icmp eq i32 %shi, 95

  ; 2. state_scroll_all sync vs independent + reconcile failure revert when has_effective=0
  %sn0_id = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 0, i32 0, i64 0
  %sn0_nm = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 0, i32 1, i64 0
  %sn0_br = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 0, i32 2
  %sn1_id = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 1, i32 0, i64 0
  %sn1_nm = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 1, i32 1, i64 0
  %sn1_br = getelementptr [16 x %struct.SnapshotItem], ptr @g_snaps, i64 0, i64 1, i32 2
  %c1 = call i32 @lml_wstr_copy(ptr %sn0_id, i32 160, ptr @w_m1_id)
  %c2 = call i32 @lml_wstr_copy(ptr %sn0_nm, i32 128, ptr @w_dell)
  store i32 70, ptr %sn0_br, align 4
  %c3 = call i32 @lml_wstr_copy(ptr %sn1_id, i32 160, ptr @w_m2_id)
  %c4 = call i32 @lml_wstr_copy(ptr %sn1_nm, i32 128, ptr @w_lg)
  store i32 40, ptr %sn1_br, align 4
  call void @state_replace_snapshots(i64 5, ptr @g_snaps, i32 2)

  %sa1 = call i32 @state_scroll_all(i32 1, i32 1) ; sync: both -> 75
  %b1_sy = call i32 @state_brightness_for(ptr @w_m1_id)
  %b2_sy = call i32 @state_brightness_for(ptr @w_m2_id)
  call void @state_replace_snapshots(i64 5, ptr @g_snaps, i32 2)
  %sa2 = call i32 @state_scroll_all(i32 -1, i32 0) ; ind: 70->65, 40->35
  %b1_in = call i32 @state_brightness_for(ptr @w_m1_id)
  %b2_in = call i32 @state_brightness_for(ptr @w_m2_id)
  %np = call i32 @state_take_pending(ptr @g_upds, i32 16)

  ; Reconcile failure on m1 with has_effective=0 -> must revert m1 to confirmed (70)
  %o0_g = getelementptr [16 x %struct.ApplyOutcome], ptr @g_outs, i64 0, i64 0, i32 0
  %o0_id = getelementptr [16 x %struct.ApplyOutcome], ptr @g_outs, i64 0, i64 0, i32 1, i64 0
  %o0_rq = getelementptr [16 x %struct.ApplyOutcome], ptr @g_outs, i64 0, i64 0, i32 2
  %o0_ef = getelementptr [16 x %struct.ApplyOutcome], ptr @g_outs, i64 0, i64 0, i32 3
  %o0_he = getelementptr [16 x %struct.ApplyOutcome], ptr @g_outs, i64 0, i64 0, i32 4
  %o0_fl = getelementptr [16 x %struct.ApplyOutcome], ptr @g_outs, i64 0, i64 0, i32 5
  store i64 5, ptr %o0_g, align 8
  %c5 = call i32 @lml_wstr_copy(ptr %o0_id, i32 160, ptr @w_m1_id)
  store i32 65, ptr %o0_rq, align 4
  store i32 0, ptr %o0_ef, align 4
  store i32 0, ptr %o0_he, align 4
  store i32 1, ptr %o0_fl, align 4
  %errs = call i32 @state_reconcile_apply(ptr @g_outs, i32 1)
  %b1_rev = call i32 @state_brightness_for(ptr @w_m1_id)
  call void @state_clear()

  %ok_sy = icmp eq i32 %b1_sy, 75
  %ok_sy2 = icmp eq i32 %b2_sy, 75
  %ok_in1 = icmp eq i32 %b1_in, 65
  %ok_in2 = icmp eq i32 %b2_in, 35
  %ok_rev = icmp eq i32 %b1_rev, 70
  %ok_errs = icmp eq i32 %errs, 1

  ; 3. req_check_timeout & req_next_timeout_ms unsigned underflow + 8-slot queue
  call void @req_reset()
  call void @req_track(i64 10, ptr null, i32 0)
  call void @req_mark_started(i64 10, i64 0) ; stores st=1
  %tu0 = call i32 @req_check_timeout(i64 0) ; must be 0, NOT 2!
  %tn0 = call i32 @req_next_timeout_ms(i64 0) ; must be 10000
  call void @req_reset()
  call void @req_track(i64 1, ptr null, i32 0)
  call void @req_track(i64 2, ptr null, i32 0)
  call void @req_track(i64 3, ptr null, i32 0)
  call void @req_track(i64 4, ptr null, i32 0)
  call void @req_track(i64 5, ptr null, i32 0)
  call void @req_track(i64 6, ptr null, i32 0)
  %f1 = call i32 @req_finish(i64 1)
  %f2 = call i32 @req_finish(i64 2)
  %f3 = call i32 @req_finish(i64 3)
  %f4 = call i32 @req_finish(i64 4)
  %f5 = call i32 @req_finish(i64 5)
  call void @req_mark_started(i64 6, i64 2000)
  %t6_st = call i32 @req_check_timeout(i64 12000) ; 1 = Stalled (req 6 preserved!)
  call void @req_reset()
  %ok_tu0 = icmp eq i32 %tu0, 0
  %ok_tn0 = icmp eq i32 %tn0, 10000
  %ok_q6 = icmp eq i32 %t6_st, 1

  ; 4. layout_scrollbar & layout_scroll_for_thumb accuracy
  call void @layout_compute(float 5.600000e+02, i32 10, ptr %layout)
  %has_sb = call i32 @layout_scrollbar(ptr %layout, float 0.0, ptr %sbl)
  %tt_p = getelementptr %struct.ScrollbarLayout, ptr %sbl, i64 0, i32 0, i32 1
  %tb_p = getelementptr %struct.ScrollbarLayout, ptr %sbl, i64 0, i32 0, i32 3
  %tht_p = getelementptr %struct.ScrollbarLayout, ptr %sbl, i64 0, i32 2, i32 1
  %thb_p = getelementptr %struct.ScrollbarLayout, ptr %sbl, i64 0, i32 2, i32 3
  %ms_p = getelementptr %struct.ScrollbarLayout, ptr %sbl, i64 0, i32 3
  %t_top = load float, ptr %tt_p, align 4
  %t_bot = load float, ptr %tb_p, align 4
  %th_t = load float, ptr %tht_p, align 4
  %th_b = load float, ptr %thb_p, align 4
  %ms = load float, ptr %ms_p, align 4
  %th_h = fsub float %th_b, %th_t
  %tr_h = fsub float %t_bot, %t_top
  %travel = fsub float %tr_h, %th_h
  %half_tr = fmul float %travel, 5.000000e-01
  %mid_y = fadd float %t_top, %half_tr
  %bot_y = fadd float %t_top, %travel
  %sc_top = call float @layout_scroll_for_thumb(float %t_top, ptr %sbl)
  %sc_mid = call float @layout_scroll_for_thumb(float %mid_y, ptr %sbl)
  %sc_bot = call float @layout_scroll_for_thumb(float %bot_y, ptr %sbl)
  %half_ms = fmul float %ms, 5.000000e-01
  %d_mid0 = fsub float %sc_mid, %half_ms
  %d_mid = call float @llvm.fabs.f32(float %d_mid0)
  %d_bot0 = fsub float %sc_bot, %ms
  %d_bot = call float @llvm.fabs.f32(float %d_bot0)
  %ok_sb0 = icmp eq i32 %has_sb, 1
  %ok_sb1 = fcmp oeq float %sc_top, 0.0
  %ok_sb2 = fcmp olt float %d_mid, 0x3F847AE140000000 ; 0.01
  %ok_sb3 = fcmp olt float %d_bot, 0x3F847AE140000000 ; 0.01

  ; 5. layout_slider_value i32 mul wraparound, wheel_accumulate i32 overflow, req_next_timeout_ms u64 wrap
  %sv_hi = call i32 @layout_slider_value(float 0x41C99999A0000000, float 0.0, float 2.000000e+01) ; 858993472.0 -> 100 (old wrapped to 64!)
  %sv_lo = call i32 @layout_slider_value(float 0xC1C9999980000000, float 0.0, float 2.000000e+01) ; -858993408.0 -> 0 (old wrapped to 100!)
  %ok_svh = icmp eq i32 %sv_hi, 100
  %ok_svl = icmp eq i32 %sv_lo, 0

  store i32 60, ptr %wrem, align 4
  %wp_st = call i32 @wheel_accumulate(ptr %wrem, i32 2147483647) ; 17895697, rem=67
  %wp_rm = load i32, ptr %wrem, align 4
  store i32 -60, ptr %wrem, align 4
  %wn_st = call i32 @wheel_accumulate(ptr %wrem, i32 -2147483648) ; -17895697, rem=-68
  %wn_rm = load i32, ptr %wrem, align 4
  %ok_wp = icmp eq i32 %wp_st, 17895697
  %ok_wpr = icmp eq i32 %wp_rm, 67
  %ok_wn = icmp eq i32 %wn_st, -17895697
  %ok_wnr = icmp eq i32 %wn_rm, -68

  call void @req_reset()
  call void @req_track(i64 99, ptr null, i32 0)
  call void @req_mark_started(i64 99, i64 -5) ; near UINT64_MAX
  %tw1 = call i32 @req_next_timeout_ms(i64 -5) ; 10000 (old wrapped deadline -> 1!)
  %tw2 = call i32 @req_next_timeout_ms(i64 -1) ; 9996
  call void @req_reset()
  %ok_tw1 = icmp eq i32 %tw1, 10000
  %ok_tw2 = icmp eq i32 %tw2, 9996

  %g1 = and i1 %ok_s0, %ok_smin
  %g2 = and i1 %ok_smax, %ok_sneg
  %g3 = and i1 %ok_shi, %ok_sy
  %g4 = and i1 %ok_sy2, %ok_in1
  %g5 = and i1 %ok_in2, %ok_rev
  %g6 = and i1 %ok_errs, %ok_tu0
  %g7 = and i1 %ok_tn0, %ok_q6
  %g8 = and i1 %ok_sb0, %ok_sb1
  %g9 = and i1 %ok_sb2, %ok_sb3
  %g10 = and i1 %ok_svh, %ok_svl
  %g11 = and i1 %ok_wp, %ok_wpr
  %g12 = and i1 %ok_wn, %ok_wnr
  %g13 = and i1 %ok_tw1, %ok_tw2
  %ga = and i1 %g1, %g2
  %gb = and i1 %g3, %g4
  %gc = and i1 %g5, %g6
  %gd = and i1 %g7, %g8
  %ge = and i1 %g9, %g10
  %gf = and i1 %g11, %g12
  %gab = and i1 %ga, %gb
  %gcd = and i1 %gc, %gd
  %gef = and i1 %ge, %gf
  %g18 = and i1 %gab, %gcd
  %g19 = and i1 %g18, %gef
  %res = and i1 %g19, %g13
  ret i1 %res
}

; ============================================================================
; Console Entry Point
; ============================================================================

define dso_local void @mainCRTStartup() {
entry:
  call void @lml_test_reset()
  %t1 = call i1 @test_1_runtime()
  %t1i = zext i1 %t1 to i32
  call void @lml_test_record(ptr @msg_t1, i32 %t1i)
  %t2 = call i1 @test_2_scroll()
  %t2i = zext i1 %t2 to i32
  call void @lml_test_record(ptr @msg_t2, i32 %t2i)
  %t3 = call i1 @test_3_wheel()
  %t3i = zext i1 %t3 to i32
  call void @lml_test_record(ptr @msg_t3, i32 %t3i)
  %t4 = call i1 @test_4_state_tooltip()
  %t4i = zext i1 %t4 to i32
  call void @lml_test_record(ptr @msg_t4, i32 %t4i)
  %t5 = call i1 @test_5_requests()
  %t5i = zext i1 %t5 to i32
  call void @lml_test_record(ptr @msg_t5, i32 %t5i)
  %t6 = call i1 @test_6_layout_popup()
  %t6i = zext i1 %t6 to i32
  call void @lml_test_record(ptr @msg_t6, i32 %t6i)
  %t7 = call i1 @test_7_sdf_renderer()
  %t7i = zext i1 %t7 to i32
  call void @lml_test_record(ptr @msg_t7, i32 %t7i)
  %t8 = call i1 @test_8_monbcon_math()
  %t8i = zext i1 %t8 to i32
  call void @lml_test_record(ptr @msg_t8, i32 %t8i)
  %t9 = call i1 @test_9_rsrc_icons()
  %t9i = zext i1 %t9 to i32
  call void @lml_test_record(ptr @msg_t9, i32 %t9i)
  %t10 = call i1 @test_10_live_hw()
  %t10i = zext i1 %t10 to i32
  call void @lml_test_record(ptr @msg_t10, i32 %t10i)
  %t11 = call i1 @test_11_full_render()
  %t11i = zext i1 %t11 to i32
  call void @lml_test_record(ptr @msg_t11, i32 %t11i)
  %t12 = call i1 @test_12_worker_thread()
  %t12i = zext i1 %t12 to i32
  call void @lml_test_record(ptr @msg_t12, i32 %t12i)
  %t13 = call i1 @test_13_theme_cli()
  %t13i = zext i1 %t13 to i32
  call void @lml_test_record(ptr @msg_t13, i32 %t13i)
  %t14 = call i1 @test_14_edge_cases()
  %t14i = zext i1 %t14 to i32
  call void @lml_test_record(ptr @msg_t14, i32 %t14i)

  %code = call i32 @lml_test_finish()
  call void @ExitProcess(i32 %code)
  unreachable
}
