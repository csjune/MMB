; 07_tray_main.ll -- System tray host (MmbTrayWindow, Shell_NotifyIconW,
; TaskbarCreated recovery, dark/light context menu, timers, cross-thread
; wakeup queue), AppController orchestration, and WinMainCRTStartup.

target datalayout = "e-m:w-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-pc-windows-msvc"

; ============================================================================
; Shared types
; ============================================================================

%struct.Rect = type { i32, i32, i32, i32 }
%struct.Point = type { i32, i32 }
%struct.MonitorItem = type { [160 x i16], [128 x i16], i32, i32, i32, i32 }
%struct.BrightnessUpdate = type { i64, [160 x i16], i32 }
%struct.ApplyOutcome = type { i64, [160 x i16], i32, i32, i32, i32 }
%struct.SnapshotItem = type { [160 x i16], [128 x i16], i32 }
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

; Cross-thread wakeup message slot
%struct.WakeItem = type { i32, i32, i32, i32 }

; ============================================================================
; External globals & functions from 01..06
; ============================================================================

@g_monitor_count = external global i32
@g_latest_refresh_id = external global i64
@g_refresh_in_flight = external global i32
@g_refresh_coalesced = external global i32

; 01_runtime.ll
declare void @mmb_free(ptr)
declare ptr @memset(ptr, i32, i64)
declare ptr @memcpy(ptr, ptr, i64)
declare i32 @mmb_iclamp(i32, i32, i32)
declare i32 @wstr_copy(ptr, i32, ptr)
declare i32 @wstr_eq(ptr, ptr)

; 02_state_layout.ll
declare i32 @state_brightness_after_scroll(i32, i32)
declare i32 @wheel_accumulate(ptr, i32)
declare void @state_replace_snapshots(i64, ptr, i32)
declare void @state_clear()
declare i32 @state_update_brightness(ptr, i32, i32)
declare i32 @state_scroll_all(i32, i32)
declare i32 @state_has_pending()
declare i32 @state_take_pending(ptr, i32)
declare void @state_restore_unsent(ptr, i32)
declare i32 @state_reconcile_apply(ptr, i32)
declare void @state_rollback_reset(ptr, i32)
declare i32 @state_brightness_for(ptr)
declare void @state_format_tooltip(ptr)
declare i32 @layout_point_in_rect(i32, i32, ptr)
declare i64 @req_alloc_id()
declare i32 @req_apply_now_or_when_idle()
declare i32 @req_request_refresh(ptr)
declare void @req_track(i64, ptr, i32)
declare void @req_mark_started(i64, i64)
declare i32 @req_check_timeout(i64)
declare i32 @req_next_timeout_ms(i64)
declare i64 @req_complete_refresh()
declare i32 @req_finish(i64)
declare i32 @req_collect_inflight(ptr, i32)
declare void @req_reset()

; 03_theme_hook.ll
declare i32 @single_instance_acquire()
declare void @desktop_enable_dpi()
declare void @desktop_icon_sizes(ptr, ptr)
declare i32 @theme_is_dark()
declare i32 @theme_accent_rgb(i32)
declare void @theme_set_menu_dark_mode(i32)
declare i32 @theme_run_helper_if_requested()
declare void @theme_start_workers()
declare void @theme_request_toggle()
declare void @mouse_watcher_init()

; 04_monitors.ll
declare i32 @monitor_worker_start()
declare void @monitor_worker_stop()
declare i32 @monitor_worker_restart()
declare i32 @monitor_worker_send_refresh(i64)
declare i32 @monitor_worker_send_apply(i64, ptr, i32)
declare i32 @monitor_worker_send_apply_then_refresh(i64, ptr, i32)
declare ptr @monitor_worker_try_recv(ptr)

; 06_popup.ll
declare void @popup_set_icons(ptr, ptr)
declare i32 @popup_is_open()
declare i32 @popup_should_toggle_on_tray_click()
declare i32 @popup_open(i32, i32, i32, i32, i32, ptr)
declare void @popup_hide()
declare void @popup_closed()
declare void @popup_relayout()
declare void @popup_poll_outside_click()
declare void @popup_release_if_hidden()
declare void @popup_destroy_now()
declare void @popup_sync_monitors()
declare void @popup_set_dark_mode(i32, i32)
declare void @popup_set_refreshing(i32)
declare void @popup_set_theme_changing(i32)
declare void @popup_set_status(ptr)

; Win32 external declarations
declare dllimport void @ExitProcess(i32)
declare dllimport i64 @GetTickCount64()
declare dllimport ptr @GetModuleHandleW(ptr)
declare dllimport void @InitializeCriticalSection(ptr)
declare dllimport void @EnterCriticalSection(ptr)
declare dllimport void @LeaveCriticalSection(ptr)
declare dllimport ptr @LoadImageW(ptr, ptr, i32, i32, i32, i32)
declare dllimport i32 @DestroyIcon(ptr)
declare dllimport i16 @RegisterClassW(ptr)
declare dllimport ptr @CreateWindowExW(i32, ptr, ptr, i32, i32, i32, i32, i32, ptr, ptr, ptr, ptr)
declare dllimport i32 @DestroyWindow(ptr)
declare dllimport i64 @DefWindowProcW(ptr, i32, i64, i64)
declare dllimport i32 @GetMessageW(ptr, ptr, i32, i32)
declare dllimport i32 @TranslateMessage(ptr)
declare dllimport i64 @DispatchMessageW(ptr)
declare dllimport i32 @PostMessageW(ptr, i32, i64, i64)
declare dllimport void @PostQuitMessage(i32)
declare dllimport i32 @RegisterWindowMessageW(ptr)
declare dllimport i32 @ChangeWindowMessageFilterEx(ptr, i32, i32, ptr)
declare dllimport i64 @SetTimer(ptr, i64, i32, ptr)
declare dllimport i32 @KillTimer(ptr, i64)
declare dllimport i32 @SetForegroundWindow(ptr)
declare dllimport i32 @GetCursorPos(ptr)
declare dllimport ptr @CreatePopupMenu()
declare dllimport i32 @AppendMenuW(ptr, i32, i64, ptr)
declare dllimport i32 @TrackPopupMenu(ptr, i32, i32, i32, i32, ptr, ptr)
declare dllimport i32 @DestroyMenu(ptr)
declare dllimport i32 @MessageBoxW(ptr, ptr, ptr, i32)
declare dllimport i32 @Shell_NotifyIconW(i32, ptr)
declare dllimport i32 @Shell_NotifyIconGetRect(ptr, ptr)

; ============================================================================
; Globals & UTF-16 constants
; ============================================================================

@w_tray_class = private unnamed_addr constant [14 x i16] [i16 77, i16 109, i16 98, i16 84, i16 114, i16 97, i16 121, i16 87, i16 105, i16 110, i16 100, i16 111, i16 119, i16 0], align 2 ; "MmbTrayWindow"
@w_app_title = private unnamed_addr constant [4 x i16] [i16 77, i16 77, i16 66, i16 0], align 2 ; "MMB"
@w_taskbar_created = private unnamed_addr constant [15 x i16] [i16 84, i16 97, i16 115, i16 107, i16 98, i16 97, i16 114, i16 67, i16 114, i16 101, i16 97, i16 116, i16 101, i16 100, i16 0], align 2 ; "TaskbarCreated"
@w_menu_toggle = private unnamed_addr constant [10 x i16] [i16 83, i16 104, i16 111, i16 119, i16 47, i16 72, i16 105, i16 100, i16 101, i16 0], align 2 ; "Show/Hide"
@w_menu_quit = private unnamed_addr constant [5 x i16] [i16 81, i16 117, i16 105, i16 116, i16 0], align 2 ; "Quit"
@w_empty = private unnamed_addr constant [1 x i16] [i16 0], align 2

; Status & error messages
@w_err_title = private unnamed_addr constant [19 x i16] [i16 77, i16 77, i16 66, i16 32, i16 99, i16 111, i16 117, i16 108, i16 100, i16 110, i16 39, i16 116, i16 32, i16 115, i16 116, i16 97, i16 114, i16 116, i16 0], align 2 ; "MMB couldn't start"
@w_err_tray = private unnamed_addr constant [35 x i16] [i16 77, i16 77, i16 66, i16 32, i16 99, i16 111, i16 117, i16 108, i16 100, i16 110, i16 39, i16 116, i16 32, i16 99, i16 114, i16 101, i16 97, i16 116, i16 101, i16 32, i16 116, i16 104, i16 101, i16 32, i16 116, i16 114, i16 97, i16 121, i16 32, i16 105, i16 99, i16 111, i16 110, i16 46, i16 0], align 2 ; "MMB couldn't create the tray icon."
@w_err_inst = private unnamed_addr constant [46 x i16] [i16 77, i16 77, i16 66, i16 32, i16 99, i16 111, i16 117, i16 108, i16 100, i16 110, i16 39, i16 116, i16 32, i16 105, i16 110, i16 105, i16 116, i16 105, i16 97, i16 108, i16 105, i16 122, i16 101, i16 32, i16 115, i16 105, i16 110, i16 103, i16 108, i16 101, i16 45, i16 105, i16 110, i16 115, i16 116, i16 97, i16 110, i16 99, i16 101, i16 32, i16 108, i16 111, i16 99, i16 107, i16 46, i16 0], align 2 ; "MMB couldn't initialize single-instance lock."
@w_st_busy = private unnamed_addr constant [31 x i16] [i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 32, i16 115, i16 101, i16 114, i16 118, i16 105, i16 99, i16 101, i16 32, i16 105, i16 115, i16 32, i16 115, i16 116, i16 105, i16 108, i16 108, i16 32, i16 98, i16 117, i16 115, i16 121, i16 46, i16 0], align 2 ; "Monitor service is still busy."
@w_st_ref_fail = private unnamed_addr constant [27 x i16] [i16 67, i16 111, i16 117, i16 108, i16 100, i16 110, i16 39, i16 116, i16 32, i16 114, i16 101, i16 102, i16 114, i16 101, i16 115, i16 104, i16 32, i16 109, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 115, i16 46, i16 0], align 2 ; "Couldn't refresh monitors."
@w_st_ref_warn = private unnamed_addr constant [37 x i16] [i16 83, i16 111, i16 109, i16 101, i16 32, i16 109, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 115, i16 32, i16 99, i16 111, i16 117, i16 108, i16 100, i16 110, i16 39, i16 116, i16 32, i16 98, i16 101, i16 32, i16 114, i16 101, i16 102, i16 114, i16 101, i16 115, i16 104, i16 101, i16 100, i16 46, i16 0], align 2 ; "Some monitors couldn't be refreshed."
@w_st_br_fail = private unnamed_addr constant [28 x i16] [i16 67, i16 111, i16 117, i16 108, i16 100, i16 110, i16 39, i16 116, i16 32, i16 99, i16 104, i16 97, i16 110, i16 103, i16 101, i16 32, i16 98, i16 114, i16 105, i16 103, i16 104, i16 116, i16 110, i16 101, i16 115, i16 115, i16 46, i16 0], align 2 ; "Couldn't change brightness."
@w_st_timeout = private unnamed_addr constant [27 x i16] [i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 32, i16 115, i16 101, i16 114, i16 118, i16 105, i16 99, i16 101, i16 32, i16 116, i16 105, i16 109, i16 101, i16 100, i16 32, i16 111, i16 117, i16 116, i16 46, i16 0], align 2 ; "Monitor service timed out."
@w_st_unresp = private unnamed_addr constant [36 x i16] [i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 32, i16 115, i16 101, i16 114, i16 118, i16 105, i16 99, i16 101, i16 32, i16 115, i16 116, i16 111, i16 112, i16 112, i16 101, i16 100, i16 32, i16 114, i16 101, i16 115, i16 112, i16 111, i16 110, i16 100, i16 105, i16 110, i16 103, i16 46, i16 0], align 2 ; "Monitor service stopped responding."
@w_st_stopped = private unnamed_addr constant [25 x i16] [i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 32, i16 115, i16 101, i16 114, i16 118, i16 105, i16 99, i16 101, i16 32, i16 115, i16 116, i16 111, i16 112, i16 112, i16 101, i16 100, i16 46, i16 0], align 2 ; "Monitor service stopped."
@w_st_theme_fail = private unnamed_addr constant [31 x i16] [i16 67, i16 111, i16 117, i16 108, i16 100, i16 110, i16 39, i16 116, i16 32, i16 99, i16 104, i16 97, i16 110, i16 103, i16 101, i16 32, i16 87, i16 105, i16 110, i16 100, i16 111, i16 119, i16 115, i16 32, i16 116, i16 104, i16 101, i16 109, i16 101, i16 46, i16 0], align 2 ; "Couldn't change Windows theme."

; Wakeup ring buffer (64 slots)
@g_wake_cs = internal global [40 x i8] zeroinitializer, align 8
@g_wake_ready = internal global i32 0, align 4
@g_wake_q = internal global [64 x %struct.WakeItem] zeroinitializer, align 4
@g_wake_head = internal global i32 0, align 4
@g_wake_tail = internal global i32 0, align 4

; Tray window & icon state
@g_tray_hwnd = internal global ptr null, align 8
@g_taskbar_msg = internal global i32 0, align 4
@g_tray_shown = internal global i32 0, align 4
@g_tray_v4 = internal global i32 0, align 4
@g_tray_cur_icon = internal global ptr null, align 8
@g_tray_tooltip = internal global [128 x i16] zeroinitializer, align 2

; Loaded HICON handles
@g_icon_app_large = internal global ptr null, align 8
@g_icon_app_small = internal global ptr null, align 8
@g_icon_tray_light = internal global ptr null, align 8
@g_icon_tray_dark = internal global ptr null, align 8

; AppController state (UI thread owned)
@g_app_dark = internal global i32 1, align 4
@g_app_sync = internal global i32 1, align 4 ; sync_all defaults to true
@g_app_refreshing = internal global i32 0, align 4
@g_app_theme_ch = internal global i32 0, align 4
@g_app_tray_wheel = internal global i32 0, align 4
@g_app_status = internal global [160 x i16] zeroinitializer, align 2

; Reusable global scratch arrays (avoid large stack allocas -> zero __chkstk)
@g_send_updates = internal global [16 x %struct.BrightnessUpdate] zeroinitializer, align 8
@g_saved_updates = internal global [16 x %struct.BrightnessUpdate] zeroinitializer, align 8
@g_nid_buf = internal global [976 x i8] zeroinitializer, align 8

; ============================================================================
; Cross-thread wakeup queue (called from hook / theme / monitor threads)
; ============================================================================

define dso_local void @app_post_wake(i32 %kind, i32 %a1, i32 %a2, i32 %a3) minsize optsize {
entry:
  %rdy = load i32, ptr @g_wake_ready, align 4
  %hwnd = load ptr, ptr @g_tray_hwnd, align 8
  %ok1 = icmp ne i32 %rdy, 0
  %ok2 = icmp ne ptr %hwnd, null
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %push, label %done

push:
  call void @EnterCriticalSection(ptr @g_wake_cs)
  %h = load i32, ptr @g_wake_head, align 4
  %t = load i32, ptr @g_wake_tail, align 4
  %t1 = add i32 %t, 1
  %tn = and i32 %t1, 63
  %full = icmp eq i32 %tn, %h
  br i1 %full, label %unlock, label %store_item

store_item:
  %t64 = zext i32 %t to i64
  %p0 = getelementptr [64 x %struct.WakeItem], ptr @g_wake_q, i64 0, i64 %t64, i32 0
  %p1 = getelementptr [64 x %struct.WakeItem], ptr @g_wake_q, i64 0, i64 %t64, i32 1
  %p2 = getelementptr [64 x %struct.WakeItem], ptr @g_wake_q, i64 0, i64 %t64, i32 2
  %p3 = getelementptr [64 x %struct.WakeItem], ptr @g_wake_q, i64 0, i64 %t64, i32 3
  store i32 %kind, ptr %p0, align 4
  store i32 %a1, ptr %p1, align 4
  store i32 %a2, ptr %p2, align 4
  store i32 %a3, ptr %p3, align 4
  store i32 %tn, ptr @g_wake_tail, align 4
  br label %unlock

unlock:
  call void @LeaveCriticalSection(ptr @g_wake_cs)
  %pm = call i32 @PostMessageW(ptr %hwnd, i32 32770, i64 0, i64 0) ; WM_APP + 2
  br label %done

done:
  ret void
}

define internal void @app_drain_wakes() minsize optsize {
entry:
  br label %loop
loop:
  call void @EnterCriticalSection(ptr @g_wake_cs)
  %h = load i32, ptr @g_wake_head, align 4
  %t = load i32, ptr @g_wake_tail, align 4
  %empty = icmp eq i32 %h, %t
  br i1 %empty, label %done_unlock, label %pop

pop:
  %h64 = zext i32 %h to i64
  %p0 = getelementptr [64 x %struct.WakeItem], ptr @g_wake_q, i64 0, i64 %h64, i32 0
  %p1 = getelementptr [64 x %struct.WakeItem], ptr @g_wake_q, i64 0, i64 %h64, i32 1
  %p2 = getelementptr [64 x %struct.WakeItem], ptr @g_wake_q, i64 0, i64 %h64, i32 2
  %p3 = getelementptr [64 x %struct.WakeItem], ptr @g_wake_q, i64 0, i64 %h64, i32 3
  %kind = load i32, ptr %p0, align 4
  %a1 = load i32, ptr %p1, align 4
  %a2 = load i32, ptr %p2, align 4
  %a3 = load i32, ptr %p3, align 4
  %h1 = add i32 %h, 1
  %hn = and i32 %h1, 63
  store i32 %hn, ptr @g_wake_head, align 4
  call void @LeaveCriticalSection(ptr @g_wake_cs)

  switch i32 %kind, label %loop [
    i32 1, label %w_outside
    i32 2, label %w_wheel
    i32 3, label %w_theme_ch
    i32 4, label %w_theme_tog
    i32 5, label %w_monitor
  ]

w_outside:
  call void @popup_poll_outside_click()
  br label %loop

w_wheel:
  %over = call i32 @tray_point_is_over_icon(i32 %a1, i32 %a2)
  %is_over = icmp ne i32 %over, 0
  br i1 %is_over, label %do_wheel, label %loop
do_wheel:
  call void @app_scroll_tray(i32 %a3)
  br label %loop

w_theme_ch:
  call void @app_apply_windows_theme(i32 %a1)
  br label %loop

w_theme_tog:
  call void @app_on_theme_toggled(i32 %a1, i32 %a2)
  br label %loop

w_monitor:
  call void @app_drain_monitor_events()
  br label %loop

done_unlock:
  call void @LeaveCriticalSection(ptr @g_wake_cs)
  ret void
}

; ============================================================================
; Tray Host Helpers (Shell_NotifyIconW, Timers, Context Menu)
; ============================================================================

define internal void @tray_init_nid(ptr %hwnd) minsize optsize {
  %z = call ptr @memset(ptr @g_nid_buf, i32 0, i64 976)
  store i32 976, ptr @g_nid_buf, align 4
  %p8 = getelementptr i8, ptr @g_nid_buf, i64 8
  store ptr %hwnd, ptr %p8, align 8
  %p16 = getelementptr i8, ptr @g_nid_buf, i64 16
  store i32 1, ptr %p16, align 4 ; uID = 1
  ret void
}

define internal i32 @tray_add_icon(ptr %hwnd, ptr %icon, ptr %tip) minsize optsize {
entry:
  call void @tray_init_nid(ptr %hwnd)
  %p20 = getelementptr i8, ptr @g_nid_buf, i64 20
  store i32 135, ptr %p20, align 4 ; NIF_MESSAGE|NIF_ICON|NIF_TIP|NIF_SHOWTIP
  %p24 = getelementptr i8, ptr @g_nid_buf, i64 24
  store i32 32769, ptr %p24, align 4 ; WM_APP_TRAY = WM_APP + 1
  %p32 = getelementptr i8, ptr @g_nid_buf, i64 32
  store ptr %icon, ptr %p32, align 8
  %p40 = getelementptr i8, ptr @g_nid_buf, i64 40
  %ct = call i32 @wstr_copy(ptr %p40, i32 128, ptr %tip)
  %ok = call i32 @Shell_NotifyIconW(i32 0, ptr @g_nid_buf) ; NIM_ADD = 0
  %added = icmp ne i32 %ok, 0
  br i1 %added, label %set_ver, label %fail

set_ver:
  call void @tray_init_nid(ptr %hwnd)
  %p816 = getelementptr i8, ptr @g_nid_buf, i64 816
  store i32 4, ptr %p816, align 4 ; NOTIFYICON_VERSION_4 = 4
  %v4 = call i32 @Shell_NotifyIconW(i32 4, ptr @g_nid_buf) ; NIM_SETVERSION = 4
  %is_v4 = icmp ne i32 %v4, 0
  %v4_i = zext i1 %is_v4 to i32
  store i32 %v4_i, ptr @g_tray_v4, align 4
  store i32 1, ptr @g_tray_shown, align 4
  ret i32 1

fail:
  ret i32 0
}

define internal void @tray_set_icon(ptr %icon) minsize optsize {
entry:
  store ptr %icon, ptr @g_tray_cur_icon, align 8
  %shown = load i32, ptr @g_tray_shown, align 4
  %h = load ptr, ptr @g_tray_hwnd, align 8
  %ok1 = icmp ne i32 %shown, 0
  %ok2 = icmp ne ptr %h, null
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %mod, label %done
mod:
  call void @tray_init_nid(ptr %h)
  %v4 = load i32, ptr @g_tray_v4, align 4
  %is_v4 = icmp ne i32 %v4, 0
  %flags = select i1 %is_v4, i32 130, i32 2 ; NIF_ICON | (NIF_SHOWTIP if v4)
  %p20 = getelementptr i8, ptr @g_nid_buf, i64 20
  store i32 %flags, ptr %p20, align 4
  %p32 = getelementptr i8, ptr @g_nid_buf, i64 32
  store ptr %icon, ptr %p32, align 8
  %r = call i32 @Shell_NotifyIconW(i32 1, ptr @g_nid_buf) ; NIM_MODIFY = 1
  br label %done
done:
  ret void
}

define internal void @tray_set_tooltip(ptr %tip) minsize optsize {
entry:
  %same = call i32 @wstr_eq(ptr @g_tray_tooltip, ptr %tip)
  %is_same = icmp ne i32 %same, 0
  br i1 %is_same, label %done, label %upd
upd:
  %cp = call i32 @wstr_copy(ptr @g_tray_tooltip, i32 128, ptr %tip)
  %shown = load i32, ptr @g_tray_shown, align 4
  %h = load ptr, ptr @g_tray_hwnd, align 8
  %ok1 = icmp ne i32 %shown, 0
  %ok2 = icmp ne ptr %h, null
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %mod, label %done
mod:
  call void @tray_init_nid(ptr %h)
  %v4 = load i32, ptr @g_tray_v4, align 4
  %is_v4 = icmp ne i32 %v4, 0
  %flags = select i1 %is_v4, i32 132, i32 4 ; NIF_TIP | (NIF_SHOWTIP if v4)
  %p20 = getelementptr i8, ptr @g_nid_buf, i64 20
  store i32 %flags, ptr %p20, align 4
  %p40 = getelementptr i8, ptr @g_nid_buf, i64 40
  %c2 = call i32 @wstr_copy(ptr %p40, i32 128, ptr @g_tray_tooltip)
  %r = call i32 @Shell_NotifyIconW(i32 1, ptr @g_nid_buf) ; NIM_MODIFY = 1
  br label %done
done:
  ret void
}

define internal i32 @tray_point_is_over_icon(i32 %x, i32 %y) minsize optsize {
entry:
  %id = alloca [40 x i8], align 8
  %rc = alloca %struct.Rect, align 4
  %h = load ptr, ptr @g_tray_hwnd, align 8
  %ok = icmp ne ptr %h, null
  br i1 %ok, label %query, label %no
query:
  %z = call ptr @memset(ptr %id, i32 0, i64 40)
  store i32 40, ptr %id, align 4
  %p8 = getelementptr i8, ptr %id, i64 8
  store ptr %h, ptr %p8, align 8
  %p16 = getelementptr i8, ptr %id, i64 16
  store i32 1, ptr %p16, align 4 ; uID = 1
  %hr = call i32 @Shell_NotifyIconGetRect(ptr %id, ptr %rc)
  %good = icmp sge i32 %hr, 0
  br i1 %good, label %chk, label %no
chk:
  %in = call i32 @layout_point_in_rect(i32 %x, i32 %y, ptr %rc)
  ret i32 %in
no:
  ret i32 0
}

define dso_local void @tray_start_timer(i32 %timer_id, i32 %ms_in) minsize optsize {
entry:
  %h = load ptr, ptr @g_tray_hwnd, align 8
  %ok = icmp ne ptr %h, null
  br i1 %ok, label %set, label %done
set:
  %ms = call i32 @mmb_iclamp(i32 %ms_in, i32 1, i32 600000)
  %tid = zext i32 %timer_id to i64
  %r = call i64 @SetTimer(ptr %h, i64 %tid, i32 %ms, ptr null)
  br label %done
done:
  ret void
}

define dso_local void @tray_stop_timer(i32 %timer_id) minsize optsize {
entry:
  %h = load ptr, ptr @g_tray_hwnd, align 8
  %ok = icmp ne ptr %h, null
  br i1 %ok, label %kill, label %done
kill:
  %tid = zext i32 %timer_id to i64
  %r = call i32 @KillTimer(ptr %h, i64 %tid)
  br label %done
done:
  ret void
}

define dso_local void @tray_post_release_popup() minsize optsize {
entry:
  %h = load ptr, ptr @g_tray_hwnd, align 8
  %ok = icmp ne ptr %h, null
  br i1 %ok, label %post, label %done
post:
  %r = call i32 @PostMessageW(ptr %h, i32 32771, i64 0, i64 0) ; WM_APP + 3
  br label %done
done:
  ret void
}

define internal void @tray_show_context_menu(ptr %hwnd, i32 %has_anchor, i32 %ax, i32 %ay) minsize optsize {
entry:
  %pt = alloca %struct.Point, align 4
  %menu = call ptr @CreatePopupMenu()
  %ok = icmp ne ptr %menu, null
  br i1 %ok, label %build, label %done

build:
  %a1 = call i32 @AppendMenuW(ptr %menu, i32 0, i64 1001, ptr @w_menu_toggle)
  %a2 = call i32 @AppendMenuW(ptr %menu, i32 2048, i64 0, ptr null) ; MF_SEPARATOR
  %a3 = call i32 @AppendMenuW(ptr %menu, i32 0, i64 1002, ptr @w_menu_quit)

  %use_a = icmp ne i32 %has_anchor, 0
  br i1 %use_a, label %track, label %get_cur

get_cur:
  %gc = call i32 @GetCursorPos(ptr %pt)
  %cx = load i32, ptr %pt, align 4
  %cyp = getelementptr %struct.Point, ptr %pt, i64 0, i32 1
  %cy = load i32, ptr %cyp, align 4
  br label %track

track:
  %x = phi i32 [ %ax, %build ], [ %cx, %get_cur ]
  %y = phi i32 [ %ay, %build ], [ %cy, %get_cur ]
  %fg = call i32 @SetForegroundWindow(ptr %hwnd)
  ; TPM_RETURNCMD(256) | TPM_RIGHTBUTTON(2) | TPM_BOTTOMALIGN(32) | TPM_LEFTALIGN(0) = 290
  %cmd = call i32 @TrackPopupMenu(ptr %menu, i32 290, i32 %x, i32 %y, i32 0, ptr %hwnd, ptr null)
  %pm = call i32 @PostMessageW(ptr %hwnd, i32 0, i64 0, i64 0) ; WM_NULL
  %dm = call i32 @DestroyMenu(ptr %menu)

  %is_tog = icmp eq i32 %cmd, 1001
  br i1 %is_tog, label %do_tog, label %chk_quit
do_tog:
  call void @app_toggle_popup(i32 1)
  ret void
chk_quit:
  %is_q = icmp eq i32 %cmd, 1002
  br i1 %is_q, label %do_quit, label %done
do_quit:
  call void @PostQuitMessage(i32 0)
  br label %done
done:
  ret void
}

define internal i64 @tray_wnd_proc(ptr %hwnd, i32 %msg, i64 %wparam, i64 %lparam) minsize optsize {
entry:
  switch i32 %msg, label %chk_tb [
    i32 32770, label %m_wake    ; WM_APP + 2
    i32 32771, label %m_release ; WM_APP + 3
    i32 275,   label %m_timer   ; WM_TIMER
    i32 32769, label %m_tray    ; WM_APP + 1
    i32 16,    label %m_quit    ; WM_CLOSE
    i32 22,    label %m_quit    ; WM_ENDSESSION
    i32 2,     label %ret0      ; WM_DESTROY
  ]

m_wake:
  call void @app_drain_wakes()
  ret i64 0

m_release:
  call void @popup_release_if_hidden()
  ret i64 0

m_timer:
  %tid = trunc i64 %wparam to i32
  %is_t1 = icmp eq i32 %tid, 1
  br i1 %is_t1, label %t_mon, label %chk_t2
t_mon:
  call void @tray_stop_timer(i32 1)
  call void @app_check_monitor_timeout()
  ret i64 0
chk_t2:
  %is_t2 = icmp eq i32 %tid, 2
  br i1 %is_t2, label %t_out, label %ret0
t_out:
  call void @popup_poll_outside_click()
  ret i64 0

m_tray:
  %v4 = load i32, ptr @g_tray_v4, align 4
  %is_v4 = icmp ne i32 %v4, 0
  %lp32 = trunc i64 %lparam to i32
  %lp16 = and i32 %lp32, 65535
  %ev = select i1 %is_v4, i32 %lp16, i32 %lp32
  br i1 %is_v4, label %tray_v4, label %tray_legacy

tray_v4:
  %is_sel1 = icmp eq i32 %ev, 1024 ; NIN_SELECT
  %is_sel2 = icmp eq i32 %ev, 1025 ; NIN_KEYSELECT
  %is_sel = or i1 %is_sel1, %is_sel2
  br i1 %is_sel, label %tray_click, label %chk_ctx
chk_ctx:
  %is_ctx = icmp eq i32 %ev, 123 ; WM_CONTEXTMENU
  br i1 %is_ctx, label %do_ctx, label %ret0
do_ctx:
  %wx0 = trunc i64 %wparam to i16
  %wx = sext i16 %wx0 to i32
  %wy_s = lshr i64 %wparam, 16
  %wy0 = trunc i64 %wy_s to i16
  %wy = sext i16 %wy0 to i32
  %bad1a = icmp eq i32 %wx, -1
  %bad1b = icmp eq i32 %wy, -1
  %bad1 = and i1 %bad1a, %bad1b
  %bad2a = icmp eq i32 %wx, 0
  %bad2b = icmp eq i32 %wy, 0
  %bad2 = and i1 %bad2a, %bad2b
  %no_anc = or i1 %bad1, %bad2
  %has_anc = xor i1 %no_anc, true
  %has_a32 = zext i1 %has_anc to i32
  call void @tray_show_context_menu(ptr %hwnd, i32 %has_a32, i32 %wx, i32 %wy)
  ret i64 0

tray_legacy:
  %is_lu = icmp eq i32 %ev, 514 ; WM_LBUTTONUP
  br i1 %is_lu, label %tray_click, label %chk_ru
chk_ru:
  %is_ru = icmp eq i32 %ev, 517 ; WM_RBUTTONUP
  br i1 %is_ru, label %do_ctx_cur, label %ret0
do_ctx_cur:
  call void @tray_show_context_menu(ptr %hwnd, i32 0, i32 0, i32 0)
  ret i64 0

tray_click:
  call void @app_toggle_popup(i32 0)
  ret i64 0

m_quit:
  call void @PostQuitMessage(i32 0)
  ret i64 0

chk_tb:
  %tb_msg = load i32, ptr @g_taskbar_msg, align 4
  %shown = load i32, ptr @g_tray_shown, align 4
  %tb_ok1 = icmp ne i32 %tb_msg, 0
  %tb_ok2 = icmp eq i32 %msg, %tb_msg
  %tb_ok3 = icmp ne i32 %shown, 0
  %tb12 = and i1 %tb_ok1, %tb_ok2
  %is_tb = and i1 %tb12, %tb_ok3
  br i1 %is_tb, label %readd_tray, label %def

readd_tray:
  %ic = load ptr, ptr @g_tray_cur_icon, align 8
  %re = call i32 @tray_add_icon(ptr %hwnd, ptr %ic, ptr @g_tray_tooltip)
  ret i64 0

ret0:
  ret i64 0

def:
  %r = call i64 @DefWindowProcW(ptr %hwnd, i32 %msg, i64 %wparam, i64 %lparam)
  ret i64 %r
}

; ============================================================================
; AppController Logic
; ============================================================================

define internal void @app_set_status(ptr %msg_w) minsize optsize {
  %cp = call i32 @wstr_copy(ptr @g_app_status, i32 160, ptr %msg_w)
  call void @popup_set_status(ptr @g_app_status)
  ret void
}

define internal void @app_set_refreshing(i32 %rf) minsize optsize {
  store i32 %rf, ptr @g_app_refreshing, align 4
  call void @popup_set_refreshing(i32 %rf)
  ret void
}

define internal void @app_sync_monitor_views() minsize optsize {
  %tip = alloca [128 x i16], align 2
  call void @state_format_tooltip(ptr %tip)
  call void @tray_set_tooltip(ptr %tip)
  call void @popup_sync_monitors()
  ret void
}

define internal void @app_apply_windows_theme(i32 %dark_mode) minsize optsize {
entry:
  %norm = icmp ne i32 %dark_mode, 0
  %dm = zext i1 %norm to i32
  %prev = load i32, ptr @g_app_dark, align 4
  %same = icmp eq i32 %prev, %dm
  br i1 %same, label %done, label %upd
upd:
  store i32 %dm, ptr @g_app_dark, align 4
  call void @theme_set_menu_dark_mode(i32 %dm)
  %ic_dark = load ptr, ptr @g_icon_tray_dark, align 8
  %ic_light = load ptr, ptr @g_icon_tray_light, align 8
  %ic = select i1 %norm, ptr %ic_dark, ptr %ic_light
  call void @tray_set_icon(ptr %ic)
  %acc = call i32 @theme_accent_rgb(i32 %dm)
  call void @popup_set_dark_mode(i32 %dm, i32 %acc)
  br label %done
done:
  ret void
}

define internal void @app_finish_theme_change() minsize optsize {
  store i32 0, ptr @g_app_theme_ch, align 4
  call void @popup_set_theme_changing(i32 0)
  ret void
}

define internal void @app_on_theme_toggled(i32 %ok_flag, i32 %target_dark) minsize optsize {
entry:
  %ok = icmp ne i32 %ok_flag, 0
  br i1 %ok, label %succ, label %fail
succ:
  call void @app_apply_windows_theme(i32 %target_dark)
  call void @app_finish_theme_change()
  ret void
fail:
  %cur = call i32 @theme_is_dark()
  call void @app_apply_windows_theme(i32 %cur)
  call void @app_finish_theme_change()
  call void @app_set_status(ptr @w_st_theme_fail)
  ret void
}

define internal void @app_toggle_popup(i32 %from_menu) minsize optsize {
entry:
  %is_menu = icmp ne i32 %from_menu, 0
  br i1 %is_menu, label %do_toggle, label %chk_sup
chk_sup:
  %ok_tog = call i32 @popup_should_toggle_on_tray_click()
  %can = icmp ne i32 %ok_tog, 0
  br i1 %can, label %do_toggle, label %done

do_toggle:
  %open = call i32 @popup_is_open()
  %is_open = icmp ne i32 %open, 0
  br i1 %is_open, label %hide_it, label %open_it

hide_it:
  call void @popup_hide()
  ret void

open_it:
  %cur_dark = call i32 @theme_is_dark()
  call void @app_apply_windows_theme(i32 %cur_dark)
  %dm = load i32, ptr @g_app_dark, align 4
  %acc = call i32 @theme_accent_rgb(i32 %dm)
  %sy = load i32, ptr @g_app_sync, align 4
  %rf = load i32, ptr @g_app_refreshing, align 4
  %tc = load i32, ptr @g_app_theme_ch, align 4
  %res = call i32 @popup_open(i32 %dm, i32 %acc, i32 %sy, i32 %rf, i32 %tc, ptr @g_app_status)
  br label %done

done:
  ret void
}

define internal void @app_arm_monitor_timeout() minsize optsize {
entry:
  %now = call i64 @GetTickCount64()
  %ms = call i32 @req_next_timeout_ms(i64 %now)
  %has = icmp sgt i32 %ms, 0
  br i1 %has, label %start_tm, label %stop_tm
start_tm:
  call void @tray_start_timer(i32 1, i32 %ms) ; TIMER_MONITOR_TIMEOUT = 1
  ret void
stop_tm:
  call void @tray_stop_timer(i32 1)
  ret void
}

define internal void @app_send_refresh(i64 %req_id, i32 %clear_status) minsize optsize {
entry:
  %cnt = call i32 @state_take_pending(ptr @g_send_updates, i32 16)
  call void @app_set_refreshing(i32 1)
  %clr = icmp ne i32 %clear_status, 0
  br i1 %clr, label %do_clr, label %send
do_clr:
  call void @app_set_status(ptr @w_empty)
  br label %send
send:
  %has_u = icmp sgt i32 %cnt, 0
  br i1 %has_u, label %s_both, label %s_ref
s_both:
  %ok1 = call i32 @monitor_worker_send_apply_then_refresh(i64 %req_id, ptr @g_send_updates, i32 %cnt)
  br label %chk_ok
s_ref:
  %ok2 = call i32 @monitor_worker_send_refresh(i64 %req_id)
  br label %chk_ok
chk_ok:
  %ok = phi i32 [ %ok1, %s_both ], [ %ok2, %s_ref ]
  %good = icmp ne i32 %ok, 0
  br i1 %good, label %track, label %failed
track:
  call void @req_track(i64 %req_id, ptr @g_send_updates, i32 %cnt)
  ret void
failed:
  call void @state_restore_unsent(ptr @g_send_updates, i32 %cnt)
  call void @app_sync_monitor_views()
  store i32 0, ptr @g_refresh_in_flight, align 4
  store i32 0, ptr @g_refresh_coalesced, align 4
  call void @app_set_refreshing(i32 0)
  call void @app_set_status(ptr @w_st_ref_fail)
  ret void
}

define internal void @app_request_refresh_with_status(i32 %clear_status) minsize optsize {
entry:
  %req_id = alloca i64, align 8
  %dec = call i32 @req_request_refresh(ptr %req_id)
  %is_send = icmp eq i32 %dec, 0
  br i1 %is_send, label %do_send, label %chk_def
do_send:
  %id = load i64, ptr %req_id, align 8
  call void @app_send_refresh(i64 %id, i32 %clear_status)
  ret void
chk_def:
  %is_def = icmp eq i32 %dec, 2
  br i1 %is_def, label %busy, label %done
busy:
  call void @app_set_status(ptr @w_st_busy)
  br label %done
done:
  ret void
}

define internal void @app_send_pending_apply() minsize optsize {
entry:
  %cnt = call i32 @state_take_pending(ptr @g_send_updates, i32 16)
  %has = icmp sgt i32 %cnt, 0
  br i1 %has, label %send, label %done
send:
  %req_id = call i64 @req_alloc_id()
  %ok = call i32 @monitor_worker_send_apply(i64 %req_id, ptr @g_send_updates, i32 %cnt)
  %good = icmp ne i32 %ok, 0
  br i1 %good, label %track, label %failed
track:
  call void @req_track(i64 %req_id, ptr @g_send_updates, i32 %cnt)
  ret void
failed:
  call void @state_restore_unsent(ptr @g_send_updates, i32 %cnt)
  call void @app_sync_monitor_views()
  call void @app_set_status(ptr @w_st_br_fail)
  br label %done
done:
  ret void
}

define internal void @app_apply_immediately() minsize optsize {
entry:
  %now = call i32 @req_apply_now_or_when_idle()
  %go = icmp ne i32 %now, 0
  br i1 %go, label %do_send, label %done
do_send:
  call void @app_send_pending_apply()
  br label %done
done:
  ret void
}

define internal void @app_handle_apply_report(ptr %outcomes, i32 %count) minsize optsize {
entry:
  %errs = call i32 @state_reconcile_apply(ptr %outcomes, i32 %count)
  call void @app_sync_monitor_views()
  %has_err = icmp sgt i32 %errs, 0
  br i1 %has_err, label %set_err, label %set_ok
set_ok:
  call void @app_set_status(ptr @w_empty)
  ret void
set_err:
  call void @app_set_status(ptr @w_st_br_fail)
  ret void
}

define internal void @app_finish_worker_request(i64 %req_id) minsize optsize {
entry:
  %flags = call i32 @req_finish(i64 %req_id)
  %b0 = and i32 %flags, 1
  %need_rf = icmp ne i32 %b0, 0
  br i1 %need_rf, label %do_rf, label %chk_app
do_rf:
  call void @app_request_refresh_with_status(i32 1)
  br label %chk_app
chk_app:
  %b1 = and i32 %flags, 2
  %want_app = icmp ne i32 %b1, 0
  br i1 %want_app, label %chk_pend, label %done
chk_pend:
  %hp = call i32 @state_has_pending()
  %has_p = icmp ne i32 %hp, 0
  br i1 %has_p, label %do_app, label %done
do_app:
  call void @app_apply_immediately()
  br label %done
done:
  ret void
}

define internal void @app_replace_monitor_worker(ptr %status_w, i32 %auto_refresh) minsize optsize {
entry:
  %scnt = call i32 @req_collect_inflight(ptr @g_saved_updates, i32 16)
  call void @req_reset()
  %rw = call i32 @monitor_worker_restart()
  call void @tray_stop_timer(i32 1)
  call void @app_set_refreshing(i32 0)
  call void @app_set_status(ptr %status_w)

  %do_ar = icmp ne i32 %auto_refresh, 0
  br i1 %do_ar, label %rollback, label %clear_all
rollback:
  call void @state_rollback_reset(ptr @g_saved_updates, i32 %scnt)
  call void @app_sync_monitor_views()
  call void @app_request_refresh_with_status(i32 0)
  ret void
clear_all:
  call void @state_clear()
  call void @app_sync_monitor_views()
  call void @popup_relayout()
  ret void
}

define internal void @app_check_monitor_timeout() minsize optsize {
entry:
  %now = call i64 @GetTickCount64()
  %to = call i32 @req_check_timeout(i64 %now)
  %is_st = icmp eq i32 %to, 1
  br i1 %is_st, label %stalled, label %chk_ab
stalled:
  call void @app_set_refreshing(i32 0)
  call void @app_set_status(ptr @w_st_timeout)
  call void @app_arm_monitor_timeout()
  ret void
chk_ab:
  %is_ab = icmp eq i32 %to, 2
  br i1 %is_ab, label %abandon, label %rearm
abandon:
  %rf1 = load i32, ptr @g_refresh_in_flight, align 4
  %rf2 = load i32, ptr @g_refresh_coalesced, align 4
  %auto_rf = or i32 %rf1, %rf2
  call void @app_replace_monitor_worker(ptr @w_st_unresp, i32 %auto_rf)
  ret void
rearm:
  call void @app_arm_monitor_timeout()
  ret void
}

define internal void @app_drain_monitor_events() minsize optsize {
entry:
  %disc = alloca i32, align 4
  br label %loop

loop:
  store i32 0, ptr %disc, align 4
  %ev = call ptr @monitor_worker_try_recv(ptr %disc)
  %has_ev = icmp ne ptr %ev, null
  br i1 %has_ev, label %dispatch, label %chk_disc

dispatch:
  %kind = load i32, ptr %ev, align 4
  %reqp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 1
  %req_id = load i64, ptr %reqp, align 8
  switch i32 %kind, label %free_ev [
    i32 1, label %ev_started
    i32 2, label %ev_refreshed
    i32 3, label %ev_applied
  ]

ev_started:
  %now = call i64 @GetTickCount64()
  call void @req_mark_started(i64 %req_id, i64 %now)
  br label %free_ev

ev_refreshed:
  %latest = load i64, ptr @g_latest_refresh_id, align 8
  %is_latest = icmp eq i64 %req_id, %latest
  br i1 %is_latest, label %proc_ref, label %fin_ref

proc_ref:
  %harp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 3
  %har = load i32, ptr %harp, align 4
  %has_ar = icmp ne i32 %har, 0
  br i1 %has_ar, label %do_ref_ar, label %chk_rok
do_ref_ar:
  %acntp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 4
  %acnt = load i32, ptr %acntp, align 4
  %outs = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 5, i64 0
  call void @app_handle_apply_report(ptr %outs, i32 %acnt)
  br label %chk_rok

chk_rok:
  %rokp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 6
  %rok = load i32, ptr %rokp, align 4
  %ok_r = icmp ne i32 %rok, 0
  br i1 %ok_r, label %ref_ok, label %ref_fail

ref_ok:
  %genp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 2
  %gen = load i64, ptr %genp, align 8
  %scp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 7
  %sc = load i32, ptr %scp, align 4
  %snaps = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 8, i64 0
  call void @state_replace_snapshots(i64 %gen, ptr %snaps, i32 %sc)
  call void @app_sync_monitor_views()
  %wcp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 9
  %wc = load i32, ptr %wcp, align 4
  %has_w = icmp sgt i32 %wc, 0
  %st_msg = select i1 %has_w, ptr @w_st_ref_warn, ptr @w_empty
  call void @app_set_status(ptr %st_msg)
  br label %ref_after

ref_fail:
  call void @app_set_status(ptr @w_st_ref_fail)
  br label %ref_after

ref_after:
  call void @popup_relayout()
  %next_rf = call i64 @req_complete_refresh()
  %has_next = icmp ne i64 %next_rf, 0
  br i1 %has_next, label %send_fu, label %done_rf
send_fu:
  call void @app_send_refresh(i64 %next_rf, i32 1)
  br label %fin_ref
done_rf:
  call void @app_set_refreshing(i32 0)
  br label %fin_ref

fin_ref:
  call void @app_finish_worker_request(i64 %req_id)
  br label %free_ev

ev_applied:
  %acntp2 = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 4
  %acnt2 = load i32, ptr %acntp2, align 4
  %outs2 = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 5, i64 0
  call void @app_handle_apply_report(ptr %outs2, i32 %acnt2)
  call void @app_finish_worker_request(i64 %req_id)
  br label %free_ev

free_ev:
  call void @mmb_free(ptr %ev)
  br label %loop

chk_disc:
  %d = load i32, ptr %disc, align 4
  %is_d = icmp ne i32 %d, 0
  br i1 %is_d, label %restart_w, label %arm

restart_w:
  call void @app_replace_monitor_worker(ptr @w_st_stopped, i32 1)
  ret void

arm:
  call void @app_arm_monitor_timeout()
  ret void
}

define internal void @app_scroll_tray(i32 %delta) minsize optsize {
entry:
  %steps = call i32 @wheel_accumulate(ptr @g_app_tray_wheel, i32 %delta)
  %rf = load i32, ptr @g_app_refreshing, align 4
  %z = icmp eq i32 %steps, 0
  %is_rf = icmp ne i32 %rf, 0
  %skip = or i1 %z, %is_rf
  br i1 %skip, label %done, label %apply
apply:
  %sy = load i32, ptr @g_app_sync, align 4
  %chg = call i32 @state_scroll_all(i32 %steps, i32 %sy)
  %did = icmp ne i32 %chg, 0
  br i1 %did, label %sync, label %done
sync:
  call void @app_sync_monitor_views()
  call void @app_apply_immediately()
  br label %done
done:
  ret void
}

; ============================================================================
; Popup Callbacks (called from 06_popup.ll)
; ============================================================================

define dso_local void @app_on_popup_closed() minsize optsize {
  call void @popup_closed()
  ret void
}

define dso_local void @app_on_brightness_changed(ptr %id_w, i32 %value) minsize optsize {
entry:
  %sy = load i32, ptr @g_app_sync, align 4
  %chg = call i32 @state_update_brightness(ptr %id_w, i32 %value, i32 %sy)
  %did = icmp ne i32 %chg, 0
  br i1 %did, label %sync, label %done
sync:
  call void @app_sync_monitor_views()
  call void @app_apply_immediately()
  br label %done
done:
  ret void
}

define dso_local void @app_on_brightness_scrolled(ptr %id_w, i32 %steps) minsize optsize {
  %cur = call i32 @state_brightness_for(ptr %id_w)
  %next = call i32 @state_brightness_after_scroll(i32 %cur, i32 %steps)
  call void @app_on_brightness_changed(ptr %id_w, i32 %next)
  ret void
}

define dso_local void @app_on_sync_changed(i32 %sync_all) minsize optsize {
  store i32 %sync_all, ptr @g_app_sync, align 4
  ret void
}

define dso_local void @app_on_refresh_requested() minsize optsize {
  call void @app_request_refresh_with_status(i32 1)
  ret void
}

define dso_local void @app_on_theme_toggle_requested() minsize optsize {
entry:
  %busy = load i32, ptr @g_app_theme_ch, align 4
  %is_b = icmp ne i32 %busy, 0
  br i1 %is_b, label %done, label %go
go:
  store i32 1, ptr @g_app_theme_ch, align 4
  call void @popup_set_theme_changing(i32 1)
  call void @app_set_status(ptr @w_empty)
  call void @theme_request_toggle()
  br label %done
done:
  ret void
}

; ============================================================================
; Process Entry Point (WinMainCRTStartup -- zero CRT!)
; ============================================================================

define dso_local void @WinMainCRTStartup() minsize optsize {
entry:
  %sm_sz = alloca i32, align 4
  %lg_sz = alloca i32, align 4
  %wc = alloca [72 x i8], align 8
  %msg = alloca [48 x i8], align 8

  ; 1. Check if spawned as --mmb-theme-helper subprocess
  %helper = call i32 @theme_run_helper_if_requested()
  %is_helper = icmp sge i32 %helper, 0
  br i1 %is_helper, label %exit_helper, label %check_inst

exit_helper:
  call void @ExitProcess(i32 %helper)
  unreachable

check_inst:
  ; 2. Enforce single-instance mutex (1=ok, 0=already running, -1=error)
  %inst_st = call i32 @single_instance_acquire()
  %already = icmp eq i32 %inst_st, 0
  br i1 %already, label %exit_ok, label %check_inst_err

check_inst_err:
  %inst_err = icmp slt i32 %inst_st, 0
  br i1 %inst_err, label %inst_fail, label %init_app

inst_fail:
  %mbi = call i32 @MessageBoxW(ptr null, ptr @w_err_inst, ptr @w_err_title, i32 16)
  call void @ExitProcess(i32 1)
  unreachable

init_app:
  call void @desktop_enable_dpi()
  call void @InitializeCriticalSection(ptr @g_wake_cs)
  store i32 1, ptr @g_wake_ready, align 4

  ; 3. Load embedded icons from .rsrc (1=app, 2=tray-light, 3=tray-dark)
  store i32 16, ptr %sm_sz, align 4
  store i32 32, ptr %lg_sz, align 4
  call void @desktop_icon_sizes(ptr %sm_sz, ptr %lg_sz)
  %ssz = load i32, ptr %sm_sz, align 4
  %lsz = load i32, ptr %lg_sz, align 4
  %hinst = call ptr @GetModuleHandleW(ptr null)

  %ic_lg = call ptr @LoadImageW(ptr %hinst, ptr inttoptr (i64 1 to ptr), i32 1, i32 %lsz, i32 %lsz, i32 0)
  %ic_sm = call ptr @LoadImageW(ptr %hinst, ptr inttoptr (i64 1 to ptr), i32 1, i32 %ssz, i32 %ssz, i32 0)
  %ic_tl = call ptr @LoadImageW(ptr %hinst, ptr inttoptr (i64 2 to ptr), i32 1, i32 %ssz, i32 %ssz, i32 0)
  %ic_td = call ptr @LoadImageW(ptr %hinst, ptr inttoptr (i64 3 to ptr), i32 1, i32 %ssz, i32 %ssz, i32 0)
  store ptr %ic_lg, ptr @g_icon_app_large, align 8
  store ptr %ic_sm, ptr @g_icon_app_small, align 8
  store ptr %ic_tl, ptr @g_icon_tray_light, align 8
  store ptr %ic_td, ptr @g_icon_tray_dark, align 8
  call void @popup_set_icons(ptr %ic_lg, ptr %ic_sm)

  ; 4. Read initial Windows theme & configure dark/light menus
  %init_dark = call i32 @theme_is_dark()
  store i32 %init_dark, ptr @g_app_dark, align 4
  call void @theme_set_menu_dark_mode(i32 %init_dark)
  %is_dark = icmp ne i32 %init_dark, 0
  %init_ic = select i1 %is_dark, ptr %ic_td, ptr %ic_tl
  store ptr %init_ic, ptr @g_tray_cur_icon, align 8
  call void @state_format_tooltip(ptr @g_tray_tooltip)

  ; 5. Register & create hidden MmbTrayWindow
  %zw = call ptr @memset(ptr %wc, i32 0, i64 72)
  %wp8 = getelementptr i8, ptr %wc, i64 8
  store ptr @tray_wnd_proc, ptr %wp8, align 8
  %wp24 = getelementptr i8, ptr %wc, i64 24
  store ptr %hinst, ptr %wp24, align 8
  %wp64 = getelementptr i8, ptr %wc, i64 64
  store ptr @w_tray_class, ptr %wp64, align 8
  %atom = call i16 @RegisterClassW(ptr %wc)

  %thwnd = call ptr @CreateWindowExW(i32 0, ptr @w_tray_class, ptr @w_app_title, i32 0, i32 0, i32 0, i32 0, i32 0, ptr null, ptr null, ptr %hinst, ptr null)
  %h_ok = icmp ne ptr %thwnd, null
  br i1 %h_ok, label %setup_tb, label %start_err

setup_tb:
  store ptr %thwnd, ptr @g_tray_hwnd, align 8
  %tb = call i32 @RegisterWindowMessageW(ptr @w_taskbar_created)
  store i32 %tb, ptr @g_taskbar_msg, align 4
  %has_tb = icmp ne i32 %tb, 0
  br i1 %has_tb, label %allow_tb, label %add_icon
allow_tb:
  %flt = call i32 @ChangeWindowMessageFilterEx(ptr %thwnd, i32 %tb, i32 1, ptr null)
  br label %add_icon

add_icon:
  %added = call i32 @tray_add_icon(ptr %thwnd, ptr %init_ic, ptr @g_tray_tooltip)
  %a_ok = icmp ne i32 %added, 0
  br i1 %a_ok, label %start_bg, label %start_err

start_bg:
  ; 6. Start global mouse hook, theme watcher/toggler, monitor worker, initial refresh
  call void @mouse_watcher_init()
  call void @theme_start_workers()
  %mw = call i32 @monitor_worker_start()
  call void @app_request_refresh_with_status(i32 1)

  ; 7. Drain any early wakeups & run Win32 message loop
  call void @app_drain_wakes()
  br label %msg_loop

msg_loop:
  %gm = call i32 @GetMessageW(ptr %msg, ptr null, i32 0, i32 0)
  %cont = icmp sgt i32 %gm, 0
  br i1 %cont, label %disp, label %shutdown

disp:
  %tm = call i32 @TranslateMessage(ptr %msg)
  %dm = call i64 @DispatchMessageW(ptr %msg)
  br label %msg_loop

shutdown:
  call void @popup_destroy_now()
  call void @monitor_worker_stop()
  %was_sh = load i32, ptr @g_tray_shown, align 4
  %sh_ok = icmp ne i32 %was_sh, 0
  br i1 %sh_ok, label %del_tray, label %dest_tray
del_tray:
  call void @tray_init_nid(ptr %thwnd)
  %dn = call i32 @Shell_NotifyIconW(i32 2, ptr @g_nid_buf) ; NIM_DELETE = 2
  br label %dest_tray
dest_tray:
  store ptr null, ptr @g_tray_hwnd, align 8
  %dw = call i32 @DestroyWindow(ptr %thwnd)
  %d1 = call i32 @DestroyIcon(ptr %ic_lg)
  %d2 = call i32 @DestroyIcon(ptr %ic_sm)
  %d3 = call i32 @DestroyIcon(ptr %ic_tl)
  %d4 = call i32 @DestroyIcon(ptr %ic_td)
  br label %exit_ok

start_err:
  %mb = call i32 @MessageBoxW(ptr null, ptr @w_err_tray, ptr @w_err_title, i32 16)
  call void @ExitProcess(i32 1)
  unreachable

exit_ok:
  call void @ExitProcess(i32 0)
  unreachable
}
