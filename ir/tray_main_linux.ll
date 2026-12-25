; tray_main_linux.ll -- Linux GTK3/GLib system tray host (StatusNotifierItem +
; DBusMenu + SNI wheel scroll via lml-ext/tray), single-instance Unix socket IPC
; (--toggle / --quit via lml-ext/linux), KDE hotplug watcher, AppController
; orchestration, and main() entry point.

; ============================================================================
; Shared Types (must match state_layout.ll, monitors_linux.ll, lml-ext/tray)
; ============================================================================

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
%struct.WakeItem = type { i32, i32, i32, i32 }
%struct.LmlTrayMenuItem = type { i32, i32, ptr }

; ============================================================================
; External Globals & Declarations
; ============================================================================

@g_monitor_count = external global i32
@g_latest_refresh_id = external global i64
@g_refresh_in_flight = external global i32
@g_refresh_coalesced = external global i32

; lml/core
declare void @lml_linux_save_startup(i64, ptr, ptr)
declare void @lml_free(ptr)
declare i32 @lml_str_eq(ptr, ptr)
declare i32 @lml_wstr_len(ptr)
declare i32 @lml_wstr_copy(ptr, i32, ptr)
declare i32 @lml_utf16_to_utf8_buf(ptr, i32, ptr, i32)

; state_layout.ll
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

; lml-ext/linux, lml-ext/tray, lml-ext/portal
declare i32 @lml_linux_ipc_try_send(ptr, ptr)
declare i32 @lml_linux_ipc_listen(ptr, ptr, i32)
declare i32 @lml_linux_ipc_accept_cmd(i32, ptr, i32, i32)
declare void @lml_linux_ipc_close(i32, ptr)
declare ptr @lml_tray_linux_create(ptr, ptr, ptr, ptr, ptr)
declare void @lml_tray_linux_set_icon_argb_be(ptr, i32, i32, ptr)
declare void @lml_tray_linux_set_tooltip(ptr, ptr)
declare void @lml_tray_linux_set_menu(ptr, i32, ptr)
declare void @lml_tray_linux_set_scroll_callback(ptr, ptr)
declare void @lml_tray_linux_destroy(ptr)
declare void @lml_portal_stop()

; platform_linux.ll
declare i64 @platform_now_ms()
declare void @platform_build_tray_icon_argb_be(i32, ptr)
declare i32 @platform_theme_system_dark()
declare i32 @platform_theme_accent_rgb(i32)
declare void @platform_theme_start_watch()
declare void @theme_request_toggle(i32)

; monitors_linux.ll
declare i32 @monitor_worker_start()
declare void @monitor_worker_stop()
declare i32 @monitor_worker_restart()
declare i32 @monitor_worker_send_refresh(i64)
declare i32 @monitor_worker_send_apply(i64, ptr, i32)
declare i32 @monitor_worker_send_apply_then_refresh(i64, ptr, i32)
declare ptr @monitor_worker_try_recv(ptr)

; popup_linux.ll
declare i32 @popup_is_open()
declare i32 @popup_should_toggle_on_tray_click()
declare i32 @popup_open(i32, i32, i32, i32, i32, ptr)
declare void @popup_hide()
declare void @popup_closed()
declare void @popup_relayout()
declare void @popup_destroy_now()
declare void @popup_sync_monitors()
declare void @popup_set_dark_mode(i32, i32)
declare void @popup_set_refreshing(i32)
declare void @popup_set_theme_changing(i32)
declare void @popup_set_status(ptr)

; POSIX pthread & GTK3 / GLib / GIO
declare i32 @pthread_mutex_init(ptr, ptr)
declare i32 @pthread_mutex_lock(ptr)
declare i32 @pthread_mutex_unlock(ptr)
declare i32 @gtk_init_check(ptr, ptr)
declare void @gtk_main()
declare void @gtk_main_quit()
declare i32 @g_idle_add(ptr, ptr)
declare i32 @g_timeout_add(i32, ptr, ptr)
declare i32 @g_source_remove(i32)
declare ptr @g_io_channel_unix_new(i32)
declare i32 @g_io_add_watch(ptr, i32, ptr, ptr)
declare void @g_io_channel_unref(ptr)
declare ptr @g_bus_get_sync(i32, ptr, ptr)
declare i32 @g_dbus_connection_signal_subscribe(ptr, ptr, ptr, ptr, ptr, ptr, i32, ptr, ptr, ptr)
declare void @g_dbus_connection_signal_unsubscribe(ptr, i32)
declare void @g_object_unref(ptr)

; ============================================================================
; Constants & State
; ============================================================================

@s_app_id = private unnamed_addr constant [4 x i8] c"mmb\00", align 1
@s_app_title = private unnamed_addr constant [4 x i8] c"MMB\00", align 1
@s_cmd_toggle = private unnamed_addr constant [7 x i8] c"toggle\00", align 1
@s_cmd_quit = private unnamed_addr constant [5 x i8] c"quit\00", align 1
@s_arg_quit = private unnamed_addr constant [7 x i8] c"--quit\00", align 1
@s_menu_toggle = private unnamed_addr constant [10 x i8] c"Show/Hide\00", align 1
@s_menu_quit = private unnamed_addr constant [5 x i8] c"Quit\00", align 1

; KDE ScreenBrightness hotplug signal names
@s_kde_bus = private unnamed_addr constant [25 x i8] c"org.kde.ScreenBrightness\00", align 1
@s_kde_path = private unnamed_addr constant [26 x i8] c"/org/kde/ScreenBrightness\00", align 1
@s_sig_added = private unnamed_addr constant [13 x i8] c"DisplayAdded\00", align 1
@s_sig_removed = private unnamed_addr constant [15 x i8] c"DisplayRemoved\00", align 1

; UTF-16 status strings
@w_empty = private unnamed_addr constant [1 x i16] [i16 0], align 2
@w_st_busy = private unnamed_addr constant [31 x i16] [i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 32, i16 115, i16 101, i16 114, i16 118, i16 105, i16 99, i16 101, i16 32, i16 105, i16 115, i16 32, i16 115, i16 116, i16 105, i16 108, i16 108, i16 32, i16 98, i16 117, i16 115, i16 121, i16 46, i16 0], align 2
@w_st_ref_fail = private unnamed_addr constant [27 x i16] [i16 67, i16 111, i16 117, i16 108, i16 100, i16 110, i16 39, i16 116, i16 32, i16 114, i16 101, i16 102, i16 114, i16 101, i16 115, i16 104, i16 32, i16 109, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 115, i16 46, i16 0], align 2
@w_st_ref_warn = private unnamed_addr constant [37 x i16] [i16 83, i16 111, i16 109, i16 101, i16 32, i16 109, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 115, i16 32, i16 99, i16 111, i16 117, i16 108, i16 100, i16 110, i16 39, i16 116, i16 32, i16 98, i16 101, i16 32, i16 114, i16 101, i16 102, i16 114, i16 101, i16 115, i16 104, i16 101, i16 100, i16 46, i16 0], align 2
@w_st_br_fail = private unnamed_addr constant [28 x i16] [i16 67, i16 111, i16 117, i16 108, i16 100, i16 110, i16 39, i16 116, i16 32, i16 99, i16 104, i16 97, i16 110, i16 103, i16 101, i16 32, i16 98, i16 114, i16 105, i16 103, i16 104, i16 116, i16 110, i16 101, i16 115, i16 115, i16 46, i16 0], align 2
@w_st_timeout = private unnamed_addr constant [27 x i16] [i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 32, i16 115, i16 101, i16 114, i16 118, i16 105, i16 99, i16 101, i16 32, i16 116, i16 105, i16 109, i16 101, i16 100, i16 32, i16 111, i16 117, i16 116, i16 46, i16 0], align 2
@w_st_unresp = private unnamed_addr constant [36 x i16] [i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 32, i16 115, i16 101, i16 114, i16 118, i16 105, i16 99, i16 101, i16 32, i16 115, i16 116, i16 111, i16 112, i16 112, i16 101, i16 100, i16 32, i16 114, i16 101, i16 115, i16 112, i16 111, i16 110, i16 100, i16 105, i16 110, i16 103, i16 46, i16 0], align 2
@w_st_stopped = private unnamed_addr constant [25 x i16] [i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 32, i16 115, i16 101, i16 114, i16 118, i16 105, i16 99, i16 101, i16 32, i16 115, i16 116, i16 111, i16 112, i16 112, i16 101, i16 100, i16 46, i16 0], align 2
@w_st_theme_fail = private unnamed_addr constant [30 x i16] [i16 67, i16 111, i16 117, i16 108, i16 100, i16 110, i16 39, i16 116, i16 32, i16 99, i16 104, i16 97, i16 110, i16 103, i16 101, i16 32, i16 115, i16 121, i16 115, i16 116, i16 101, i16 109, i16 32, i16 116, i16 104, i16 101, i16 109, i16 101, i16 46, i16 0], align 2 ; "Couldn't change system theme."

; Wakeup ring buffer (64 slots)
@g_wake_mtx = internal global [64 x i8] zeroinitializer, align 8
@g_wake_ready = internal global i32 0, align 4
@g_wake_idle_armed = internal global i32 0, align 4
@g_wake_q = internal global [64 x %struct.WakeItem] zeroinitializer, align 4
@g_wake_head = internal global i32 0, align 4
@g_wake_tail = internal global i32 0, align 4

; Linux tray, IPC, timers & hotplug state
@g_tray = internal global ptr null, align 8
@g_ipc_fd = internal global i32 -1, align 4
@g_ipc_watch = internal global i32 0, align 4
@g_ipc_sock = internal global [256 x i8] zeroinitializer, align 1
@g_tm_monitor = internal global i32 0, align 4
@g_kde_bus_conn = internal global ptr null, align 8
@g_kde_sub_add = internal global i32 0, align 4
@g_kde_sub_rem = internal global i32 0, align 4

; AppController state (UI thread owned)
@g_app_dark = internal global i32 1, align 4
@g_app_accent = internal global i32 5030655, align 4
@g_app_sync = internal global i32 1, align 4
@g_app_refreshing = internal global i32 0, align 4
@g_app_theme_ch = internal global i32 0, align 4
@g_app_tray_wheel = internal global i32 0, align 4
@g_app_status = internal global [160 x i16] zeroinitializer, align 2

; Scratch arrays
@g_send_updates = internal global [16 x %struct.BrightnessUpdate] zeroinitializer, align 8
@g_saved_updates = internal global [16 x %struct.BrightnessUpdate] zeroinitializer, align 8
@g_icon_buf = internal global [4096 x i8] zeroinitializer, align 4

; ============================================================================
; Cross-Thread Wakeup Queue (GLib g_idle_add)
; ============================================================================

define internal i32 @on_wake_idle(ptr %ud) nounwind {
entry:
  call void @app_drain_wakes()
  ret i32 0 ; G_SOURCE_REMOVE
}

define dso_local void @app_post_wake(i32 %kind, i32 %a1, i32 %a2, i32 %a3) nounwind {
entry:
  %rdy = load atomic i32, ptr @g_wake_ready acquire, align 4
  %ok = icmp ne i32 %rdy, 0
  br i1 %ok, label %push, label %done

push:
  %lk = call i32 @pthread_mutex_lock(ptr @g_wake_mtx)
  %rdy2 = load atomic i32, ptr @g_wake_ready acquire, align 4
  %still_ok = icmp ne i32 %rdy2, 0
  br i1 %still_ok, label %chk_full, label %unlock_only

chk_full:
  %h = load i32, ptr @g_wake_head, align 4
  %t = load i32, ptr @g_wake_tail, align 4
  %t1 = add i32 %t, 1
  %tn = and i32 %t1, 63
  %full = icmp eq i32 %tn, %h
  br i1 %full, label %chk_arm, label %store_item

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
  br label %chk_arm

chk_arm:
  %armed = load i32, ptr @g_wake_idle_armed, align 4
  %need_arm = icmp eq i32 %armed, 0
  br i1 %need_arm, label %do_arm, label %unlock_only

do_arm:
  store i32 1, ptr @g_wake_idle_armed, align 4
  %ul1 = call i32 @pthread_mutex_unlock(ptr @g_wake_mtx)
  %gid = call i32 @g_idle_add(ptr @on_wake_idle, ptr null)
  %gid_fail = icmp eq i32 %gid, 0
  br i1 %gid_fail, label %reset_arm, label %done

reset_arm:
  %lk_r = call i32 @pthread_mutex_lock(ptr @g_wake_mtx)
  store i32 0, ptr @g_wake_idle_armed, align 4
  %ul_r = call i32 @pthread_mutex_unlock(ptr @g_wake_mtx)
  br label %done

unlock_only:
  %ul2 = call i32 @pthread_mutex_unlock(ptr @g_wake_mtx)
  br label %done

done:
  ret void
}

define internal void @app_drain_wakes() nounwind {
entry:
  br label %loop

loop:
  %lk = call i32 @pthread_mutex_lock(ptr @g_wake_mtx)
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
  %ul1 = call i32 @pthread_mutex_unlock(ptr @g_wake_mtx)

  switch i32 %kind, label %loop [
    i32 3, label %w_theme_ch
    i32 4, label %w_theme_tog
    i32 5, label %w_monitor
    i32 6, label %w_accent
  ]

w_theme_ch:
  call void @app_apply_system_theme(i32 %a1)
  br label %loop

w_theme_tog:
  call void @app_on_theme_toggled(i32 %a1, i32 %a2)
  br label %loop

w_monitor:
  call void @app_drain_monitor_events()
  br label %loop

w_accent:
  store i32 %a1, ptr @g_app_accent, align 4
  %dm = load i32, ptr @g_app_dark, align 4
  call void @popup_set_dark_mode(i32 %dm, i32 %a1)
  br label %loop

done_unlock:
  store i32 0, ptr @g_wake_idle_armed, align 4
  %ul2 = call i32 @pthread_mutex_unlock(ptr @g_wake_mtx)
  ret void
}

; ============================================================================
; Tray & Timer Helpers
; ============================================================================

define internal void @stop_monitor_timer() nounwind {
entry:
  %t = load i32, ptr @g_tm_monitor, align 4
  %has = icmp ne i32 %t, 0
  br i1 %has, label %rm, label %done
rm:
  store i32 0, ptr @g_tm_monitor, align 4
  %r = call i32 @g_source_remove(i32 %t)
  br label %done
done:
  ret void
}

define internal i32 @on_monitor_timeout(ptr %ud) nounwind {
entry:
  store i32 0, ptr @g_tm_monitor, align 4
  call void @app_check_monitor_timeout()
  ret i32 0
}

define internal void @tray_update_icon(i32 %dark_mode) nounwind {
entry:
  %tr = load ptr, ptr @g_tray, align 8
  %ok = icmp ne ptr %tr, null
  br i1 %ok, label %upd, label %done
upd:
  call void @platform_build_tray_icon_argb_be(i32 %dark_mode, ptr @g_icon_buf)
  call void @lml_tray_linux_set_icon_argb_be(ptr %tr, i32 32, i32 32, ptr @g_icon_buf)
  br label %done
done:
  ret void
}

define internal void @tray_update_tooltip() nounwind {
entry:
  %tip_w = alloca [128 x i16], align 2
  %tip_u8 = alloca [256 x i8], align 1
  %tr = load ptr, ptr @g_tray, align 8
  %ok = icmp ne ptr %tr, null
  br i1 %ok, label %upd, label %done
upd:
  call void @state_format_tooltip(ptr %tip_w)
  %wl = call i32 @lml_wstr_len(ptr %tip_w)
  %ul = call i32 @lml_utf16_to_utf8_buf(ptr %tip_w, i32 %wl, ptr %tip_u8, i32 256)
  call void @lml_tray_linux_set_tooltip(ptr %tr, ptr %tip_u8)
  br label %done
done:
  ret void
}

; ============================================================================
; AppController Logic (exact match to tray_main.ll)
; ============================================================================

define internal void @app_set_status(ptr %msg_w) nounwind {
entry:
  %cp = call i32 @lml_wstr_copy(ptr @g_app_status, i32 160, ptr %msg_w)
  call void @popup_set_status(ptr @g_app_status)
  ret void
}

define internal void @app_set_refreshing(i32 %rf) nounwind {
entry:
  store i32 %rf, ptr @g_app_refreshing, align 4
  call void @popup_set_refreshing(i32 %rf)
  ret void
}

define internal void @app_sync_monitor_views() nounwind {
entry:
  call void @tray_update_tooltip()
  call void @popup_sync_monitors()
  ret void
}

define internal void @app_apply_system_theme(i32 %dark_mode) nounwind {
entry:
  %norm = icmp ne i32 %dark_mode, 0
  %dm = zext i1 %norm to i32
  %prev = load i32, ptr @g_app_dark, align 4
  %same = icmp eq i32 %prev, %dm
  br i1 %same, label %done, label %upd
upd:
  store i32 %dm, ptr @g_app_dark, align 4
  call void @tray_update_icon(i32 %dm)
  %acc = call i32 @platform_theme_accent_rgb(i32 %dm)
  store i32 %acc, ptr @g_app_accent, align 4
  call void @popup_set_dark_mode(i32 %dm, i32 %acc)
  br label %done
done:
  ret void
}

define internal void @app_finish_theme_change() nounwind {
entry:
  store i32 0, ptr @g_app_theme_ch, align 4
  call void @popup_set_theme_changing(i32 0)
  ret void
}

define internal void @app_on_theme_toggled(i32 %ok_flag, i32 %target_dark) nounwind {
entry:
  %ok = icmp ne i32 %ok_flag, 0
  br i1 %ok, label %succ, label %fail
succ:
  call void @app_apply_system_theme(i32 %target_dark)
  call void @app_finish_theme_change()
  ret void
fail:
  %cur = call i32 @platform_theme_system_dark()
  call void @app_apply_system_theme(i32 %cur)
  call void @app_finish_theme_change()
  call void @app_set_status(ptr @w_st_theme_fail)
  ret void
}

define internal void @app_toggle_popup(i32 %from_menu) nounwind {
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
  %cur_dark = call i32 @platform_theme_system_dark()
  call void @app_apply_system_theme(i32 %cur_dark)
  %dm = load i32, ptr @g_app_dark, align 4
  %acc = call i32 @platform_theme_accent_rgb(i32 %dm)
  store i32 %acc, ptr @g_app_accent, align 4
  %sy = load i32, ptr @g_app_sync, align 4
  %rf = load i32, ptr @g_app_refreshing, align 4
  %tc = load i32, ptr @g_app_theme_ch, align 4
  %res = call i32 @popup_open(i32 %dm, i32 %acc, i32 %sy, i32 %rf, i32 %tc, ptr @g_app_status)
  br label %done

done:
  ret void
}

define internal void @app_arm_monitor_timeout() nounwind {
entry:
  %now = call i64 @platform_now_ms()
  %ms = call i32 @req_next_timeout_ms(i64 %now)
  call void @stop_monitor_timer()
  %has = icmp sgt i32 %ms, 0
  br i1 %has, label %start_tm, label %done
start_tm:
  %tid = call i32 @g_timeout_add(i32 %ms, ptr @on_monitor_timeout, ptr null)
  store i32 %tid, ptr @g_tm_monitor, align 4
  br label %done
done:
  ret void
}

define internal void @app_send_refresh(i64 %req_id, i32 %clear_status) nounwind {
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

define internal void @app_request_refresh_with_status(i32 %clear_status) nounwind {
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

define internal void @app_send_pending_apply() nounwind {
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

define internal void @app_apply_immediately() nounwind {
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

define internal i32 @app_handle_apply_report(ptr %outcomes, i32 %count) nounwind {
entry:
  %errs = call i32 @state_reconcile_apply(ptr %outcomes, i32 %count)
  call void @app_sync_monitor_views()
  %has_err = icmp sgt i32 %errs, 0
  br i1 %has_err, label %set_err, label %set_ok
set_ok:
  call void @app_set_status(ptr @w_empty)
  ret i32 0
set_err:
  call void @app_set_status(ptr @w_st_br_fail)
  ret i32 %errs
}

define internal void @app_finish_worker_request(i64 %req_id) nounwind {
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

define internal void @app_replace_monitor_worker(ptr %status_w, i32 %auto_refresh) nounwind {
entry:
  %scnt = call i32 @req_collect_inflight(ptr @g_saved_updates, i32 16)
  call void @req_reset()
  %rw = call i32 @monitor_worker_restart()
  call void @stop_monitor_timer()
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

define internal void @app_check_monitor_timeout() nounwind {
entry:
  %now = call i64 @platform_now_ms()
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

define internal void @app_drain_monitor_events() nounwind {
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
  %now = call i64 @platform_now_ms()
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
  %aerrs = call i32 @app_handle_apply_report(ptr %outs, i32 %acnt)
  br label %chk_rok

chk_rok:
  %apply_errs = phi i32 [ 0, %proc_ref ], [ %aerrs, %do_ref_ar ]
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
  %has_ae = icmp sgt i32 %apply_errs, 0
  %st_no_w = select i1 %has_ae, ptr @w_st_br_fail, ptr @w_empty
  %st_msg = select i1 %has_w, ptr @w_st_ref_warn, ptr %st_no_w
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
  %ae2 = call i32 @app_handle_apply_report(ptr %outs2, i32 %acnt2)
  call void @app_finish_worker_request(i64 %req_id)
  br label %free_ev

free_ev:
  call void @lml_free(ptr %ev)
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

define internal void @app_scroll_tray(i32 %delta) nounwind {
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
; Tray, IPC, Hotplug & Popup Callbacks
; ============================================================================

define internal void @on_tray_activate(ptr %ud) nounwind {
entry:
  call void @app_toggle_popup(i32 0)
  ret void
}

define internal void @on_tray_menu(i32 %item_id, ptr %ud) nounwind {
entry:
  %is_tog = icmp eq i32 %item_id, 1
  br i1 %is_tog, label %do_tog, label %chk_q
do_tog:
  call void @app_toggle_popup(i32 1)
  ret void
chk_q:
  %is_q = icmp eq i32 %item_id, 3
  br i1 %is_q, label %do_q, label %done
do_q:
  call void @gtk_main_quit()
  br label %done
done:
  ret void
}

define internal void @on_tray_scroll(i32 %delta, i32 %is_vertical, ptr %ud) nounwind {
entry:
  %ok = icmp ne i32 %is_vertical, 0
  br i1 %ok, label %do_scr, label %done
do_scr:
  call void @app_scroll_tray(i32 %delta)
  br label %done
done:
  ret void
}

define internal i32 @on_ipc_readable(ptr %chan, i32 %cond, ptr %ud) nounwind {
entry:
  %buf = alloca [64 x i8], align 1
  %fd = load i32, ptr @g_ipc_fd, align 4
  %n = call i32 @lml_linux_ipc_accept_cmd(i32 %fd, ptr %buf, i32 64, i32 50)
  %has = icmp sgt i32 %n, 0
  br i1 %has, label %handle, label %cont

handle:
  %is_q = call i32 @lml_str_eq(ptr %buf, ptr @s_cmd_quit)
  %qb = icmp ne i32 %is_q, 0
  br i1 %qb, label %do_q, label %chk_tog
do_q:
  call void @gtk_main_quit()
  br label %cont
chk_tog:
  %is_t = call i32 @lml_str_eq(ptr %buf, ptr @s_cmd_toggle)
  %tb = icmp ne i32 %is_t, 0
  br i1 %tb, label %do_t, label %cont
do_t:
  call void @app_toggle_popup(i32 1)
  br label %cont

cont:
  ret i32 1 ; keep watching
}

define internal void @on_kde_display_hotplug(ptr %conn, ptr %sender, ptr %path, ptr %iface, ptr %sig, ptr %params, ptr %ud) nounwind {
entry:
  call void @app_request_refresh_with_status(i32 0)
  ret void
}

define dso_local void @app_on_popup_closed() nounwind {
entry:
  call void @popup_closed()
  ret void
}

define dso_local void @app_on_brightness_changed(ptr %id_w, i32 %value) nounwind {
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

define dso_local void @app_on_brightness_scrolled(ptr %id_w, i32 %steps) nounwind {
entry:
  %cur = call i32 @state_brightness_for(ptr %id_w)
  %next = call i32 @state_brightness_after_scroll(i32 %cur, i32 %steps)
  call void @app_on_brightness_changed(ptr %id_w, i32 %next)
  ret void
}

define dso_local void @app_on_sync_changed(i32 %sync_all) nounwind {
entry:
  store i32 %sync_all, ptr @g_app_sync, align 4
  ret void
}

define dso_local void @app_on_refresh_requested() nounwind {
entry:
  call void @app_request_refresh_with_status(i32 1)
  ret void
}

define dso_local void @app_on_theme_toggle_requested() nounwind {
entry:
  %busy = load i32, ptr @g_app_theme_ch, align 4
  %is_b = icmp ne i32 %busy, 0
  br i1 %is_b, label %done, label %go
go:
  store i32 1, ptr @g_app_theme_ch, align 4
  call void @popup_set_theme_changing(i32 1)
  call void @app_set_status(ptr @w_empty)
  %dm = load i32, ptr @g_app_dark, align 4
  call void @theme_request_toggle(i32 %dm)
  br label %done
done:
  ret void
}

; ============================================================================
; Process Entry Point (main)
; ============================================================================

define dso_local i32 @main(i32 %argc, ptr %argv, ptr %envp) nounwind {
entry:
  %argc_a = alloca i32, align 4
  %argv_a = alloca ptr, align 8
  %menu = alloca [3 x %struct.LmlTrayMenuItem], align 8

  %argc64 = sext i32 %argc to i64
  call void @lml_linux_save_startup(i64 %argc64, ptr %argv, ptr %envp)
  store i32 %argc, ptr %argc_a, align 4
  store ptr %argv, ptr %argv_a, align 8

  ; 1. Handle CLI --quit / --toggle & single-instance forwarding
  %has_arg = icmp sgt i32 %argc, 1
  br i1 %has_arg, label %chk_cli, label %try_existing

chk_cli:
  %a1p = getelementptr ptr, ptr %argv, i64 1
  %a1 = load ptr, ptr %a1p, align 8
  %is_q = call i32 @lml_str_eq(ptr %a1, ptr @s_arg_quit)
  %qb = icmp ne i32 %is_q, 0
  br i1 %qb, label %send_quit, label %try_existing

send_quit:
  %sq = call i32 @lml_linux_ipc_try_send(ptr @s_app_id, ptr @s_cmd_quit)
  ret i32 0

try_existing:
  %sent = call i32 @lml_linux_ipc_try_send(ptr @s_app_id, ptr @s_cmd_toggle)
  %already = icmp ne i32 %sent, 0
  br i1 %already, label %ret_ok, label %init_gtk

init_gtk:
  %gok = call i32 @gtk_init_check(ptr %argc_a, ptr %argv_a)
  %is_gok = icmp ne i32 %gok, 0
  br i1 %is_gok, label %init_app, label %ret_err

init_app:
  %mi = call i32 @pthread_mutex_init(ptr @g_wake_mtx, ptr null)
  store atomic i32 1, ptr @g_wake_ready release, align 4

  ; 2. Listen for single-instance IPC commands
  %lfd = call i32 @lml_linux_ipc_listen(ptr @s_app_id, ptr @g_ipc_sock, i32 256)
  store i32 %lfd, ptr @g_ipc_fd, align 4
  %has_ipc = icmp sge i32 %lfd, 0
  br i1 %has_ipc, label %watch_ipc, label %init_theme

watch_ipc:
  %chan = call ptr @g_io_channel_unix_new(i32 %lfd)
  %wid = call i32 @g_io_add_watch(ptr %chan, i32 1, ptr @on_ipc_readable, ptr null) ; G_IO_IN = 1
  store i32 %wid, ptr @g_ipc_watch, align 4
  call void @g_io_channel_unref(ptr %chan)
  br label %init_theme

init_theme:
  ; 3. Query initial system dark mode & accent color
  %init_dark = call i32 @platform_theme_system_dark()
  store i32 %init_dark, ptr @g_app_dark, align 4
  %init_acc = call i32 @platform_theme_accent_rgb(i32 %init_dark)
  store i32 %init_acc, ptr @g_app_accent, align 4

  ; 4. Create StatusNotifierItem tray icon + DBusMenu + scroll wheel callback
  %tr = call ptr @lml_tray_linux_create(ptr @s_app_id, ptr @s_app_title, ptr @on_tray_activate, ptr @on_tray_menu, ptr null)
  store ptr %tr, ptr @g_tray, align 8
  %has_tr = icmp ne ptr %tr, null
  br i1 %has_tr, label %setup_tray, label %start_bg

setup_tray:
  call void @lml_tray_linux_set_scroll_callback(ptr %tr, ptr @on_tray_scroll)
  call void @tray_update_icon(i32 %init_dark)
  call void @tray_update_tooltip()

  ; Menu: 1="Show/Hide", 2=separator, 3="Quit"
  %m0_id = getelementptr [3 x %struct.LmlTrayMenuItem], ptr %menu, i64 0, i64 0, i32 0
  %m0_sp = getelementptr [3 x %struct.LmlTrayMenuItem], ptr %menu, i64 0, i64 0, i32 1
  %m0_lb = getelementptr [3 x %struct.LmlTrayMenuItem], ptr %menu, i64 0, i64 0, i32 2
  %m1_id = getelementptr [3 x %struct.LmlTrayMenuItem], ptr %menu, i64 0, i64 1, i32 0
  %m1_sp = getelementptr [3 x %struct.LmlTrayMenuItem], ptr %menu, i64 0, i64 1, i32 1
  %m1_lb = getelementptr [3 x %struct.LmlTrayMenuItem], ptr %menu, i64 0, i64 1, i32 2
  %m2_id = getelementptr [3 x %struct.LmlTrayMenuItem], ptr %menu, i64 0, i64 2, i32 0
  %m2_sp = getelementptr [3 x %struct.LmlTrayMenuItem], ptr %menu, i64 0, i64 2, i32 1
  %m2_lb = getelementptr [3 x %struct.LmlTrayMenuItem], ptr %menu, i64 0, i64 2, i32 2
  store i32 1, ptr %m0_id, align 4
  store i32 0, ptr %m0_sp, align 4
  store ptr @s_menu_toggle, ptr %m0_lb, align 8
  store i32 2, ptr %m1_id, align 4
  store i32 1, ptr %m1_sp, align 4
  store ptr null, ptr %m1_lb, align 8
  store i32 3, ptr %m2_id, align 4
  store i32 0, ptr %m2_sp, align 4
  store ptr @s_menu_quit, ptr %m2_lb, align 8
  call void @lml_tray_linux_set_menu(ptr %tr, i32 3, ptr %menu)
  br label %start_bg

start_bg:
  ; 5. Subscribe to portal theme/accent changes & KDE display hotplug signals
  call void @platform_theme_start_watch()
  %kconn = call ptr @g_bus_get_sync(i32 2, ptr null, ptr null)
  store ptr %kconn, ptr @g_kde_bus_conn, align 8
  %hk = icmp ne ptr %kconn, null
  br i1 %hk, label %sub_kde, label %start_mon

sub_kde:
  %s1 = call i32 @g_dbus_connection_signal_subscribe(ptr %kconn, ptr @s_kde_bus, ptr @s_kde_bus, ptr @s_sig_added, ptr @s_kde_path, ptr null, i32 0, ptr @on_kde_display_hotplug, ptr null, ptr null)
  %s2 = call i32 @g_dbus_connection_signal_subscribe(ptr %kconn, ptr @s_kde_bus, ptr @s_kde_bus, ptr @s_sig_removed, ptr @s_kde_path, ptr null, i32 0, ptr @on_kde_display_hotplug, ptr null, ptr null)
  store i32 %s1, ptr @g_kde_sub_add, align 4
  store i32 %s2, ptr @g_kde_sub_rem, align 4
  br label %start_mon

start_mon:
  ; 6. Start monitor worker & run initial refresh
  %mw = call i32 @monitor_worker_start()
  call void @app_request_refresh_with_status(i32 1)
  call void @app_drain_wakes()

  ; 7. Run GTK main loop
  call void @gtk_main()

  ; 8. Clean shutdown (synchronize wake disable under mutex; keep mutex alive until exit)
  %lk_sd = call i32 @pthread_mutex_lock(ptr @g_wake_mtx)
  store atomic i32 0, ptr @g_wake_ready release, align 4
  %ul_sd = call i32 @pthread_mutex_unlock(ptr @g_wake_mtx)
  call void @stop_monitor_timer()
  call void @popup_destroy_now()
  call void @monitor_worker_stop()

  %tr_end = load ptr, ptr @g_tray, align 8
  store ptr null, ptr @g_tray, align 8
  call void @lml_tray_linux_destroy(ptr %tr_end)

  %kc_end = load ptr, ptr @g_kde_bus_conn, align 8
  %hk_end = icmp ne ptr %kc_end, null
  br i1 %hk_end, label %unsub_kde, label %clean_portal

unsub_kde:
  %sa = load i32, ptr @g_kde_sub_add, align 4
  %sr = load i32, ptr @g_kde_sub_rem, align 4
  %hsa = icmp ne i32 %sa, 0
  br i1 %hsa, label %u_sa, label %chk_sr
u_sa:
  call void @g_dbus_connection_signal_unsubscribe(ptr %kc_end, i32 %sa)
  br label %chk_sr
chk_sr:
  %hsr = icmp ne i32 %sr, 0
  br i1 %hsr, label %u_sr, label %unref_kc
u_sr:
  call void @g_dbus_connection_signal_unsubscribe(ptr %kc_end, i32 %sr)
  br label %unref_kc
unref_kc:
  call void @g_object_unref(ptr %kc_end)
  store ptr null, ptr @g_kde_bus_conn, align 8
  br label %clean_portal

clean_portal:
  call void @lml_portal_stop()
  %iw = load i32, ptr @g_ipc_watch, align 4
  %hiw = icmp ne i32 %iw, 0
  br i1 %hiw, label %rm_iw, label %cls_ipc
rm_iw:
  %riw = call i32 @g_source_remove(i32 %iw)
  br label %cls_ipc
cls_ipc:
  %ifd = load i32, ptr @g_ipc_fd, align 4
  call void @lml_linux_ipc_close(i32 %ifd, ptr @g_ipc_sock)
  br label %ret_ok

ret_ok:
  ret i32 0
ret_err:
  ret i32 1
}
