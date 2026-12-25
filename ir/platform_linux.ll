; platform_linux.ll -- Linux platform layer for MMB:
;   - Monotonic millisecond clock (clock_gettime CLOCK_MONOTONIC)
;   - Embedded 32x32 monitor tray icon alpha mask (extracted from assets/tray-dark.ico)
;     generating ARGB32 big-endian StatusNotifierItem IconPixmap for dark/light panels
;   - System color-scheme & accent color query + live SettingChanged watch (lml-ext/portal)
;   - Async desktop theme toggle worker (KDE plasma-apply-colorscheme / GNOME gsettings)
;   - GDK3 work-area lookup near cursor (for PopupPlacement)

; ============================================================================
; Shared Types
; ============================================================================

; Must match state_layout.ll (%struct.WorkArea = { left, top, right, bottom, scale, valid })
%struct.WorkArea = type { i32, i32, i32, i32, float, i32 }
%struct.GdkRect = type { i32, i32, i32, i32 }
%struct.Timespec = type { i64, i64 }

; ============================================================================
; External Declarations
; ============================================================================

; UI wakeup callback (defined in tray_main_linux.ll, stubbed in test_runner_linux.ll)
declare void @app_post_wake(i32, i32, i32, i32)

; lml-ext/portal
declare i32 @lml_portal_color_scheme_dark()
declare i32 @lml_portal_accent_color_rgb(i32)
declare void @lml_portal_watch_color_scheme(ptr, ptr)
declare void @lml_portal_watch_accent_color(ptr, ptr)

; POSIX libc & pthread
declare i32 @clock_gettime(i32, ptr)
declare i32 @pthread_create(ptr, ptr, ptr, ptr)
declare i32 @pthread_detach(i64)
declare i32 @fork()
declare i32 @execvp(ptr, ptr)
declare void @_exit(i32)
declare i32 @waitpid(i32, ptr, i32)
declare ptr @__errno_location()
declare i32 @open(ptr, i32, ...)
declare i32 @dup2(i32, i32)
declare i32 @close(i32)

; GDK3
declare ptr @gdk_display_get_default()
declare ptr @gdk_display_get_default_seat(ptr)
declare ptr @gdk_seat_get_pointer(ptr)
declare void @gdk_device_get_position(ptr, ptr, ptr, ptr)
declare ptr @gdk_display_get_monitor_at_point(ptr, i32, i32)
declare ptr @gdk_display_get_primary_monitor(ptr)
declare ptr @gdk_display_get_monitor(ptr, i32)
declare void @gdk_monitor_get_workarea(ptr, ptr)
declare i32 @gdk_monitor_get_scale_factor(ptr)

; ============================================================================
; Constants & Embedded 32x32 Tray Icon Alpha Mask
; ============================================================================

@s_dev_null = private unnamed_addr constant [10 x i8] c"/dev/null\00", align 1
@s_cmd_plasma = private unnamed_addr constant [25 x i8] c"plasma-apply-colorscheme\00", align 1
@s_kde_dark = private unnamed_addr constant [11 x i8] c"BreezeDark\00", align 1
@s_kde_light = private unnamed_addr constant [12 x i8] c"BreezeLight\00", align 1
@s_cmd_gset = private unnamed_addr constant [10 x i8] c"gsettings\00", align 1
@s_gset_set = private unnamed_addr constant [4 x i8] c"set\00", align 1
@s_gset_schema = private unnamed_addr constant [28 x i8] c"org.gnome.desktop.interface\00", align 1
@s_gset_key = private unnamed_addr constant [13 x i8] c"color-scheme\00", align 1
@s_gset_dark = private unnamed_addr constant [12 x i8] c"prefer-dark\00", align 1
@s_gset_light = private unnamed_addr constant [8 x i8] c"default\00", align 1

; Extracted verbatim from assets/tray-dark.ico (32x32 PNG alpha channel; identical in tray-light.ico)
@g_tray_alpha_32 = private unnamed_addr constant [1024 x i8] [
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 60, i8 78, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76,
  i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 76, i8 78, i8 61, i8 1,
  i8 -98, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1,
  i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -92,
  i8 -11, i8 -2, i8 -5, i8 -3, i8 -2, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3,
  i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -2, i8 -3, i8 -5, i8 -2, i8 -9,
  i8 -17, i8 -1, i8 -2, i8 -3, i8 -5, i8 -4, i8 -4, i8 -4, i8 -4, i8 -4, i8 -4, i8 -4, i8 -4, i8 -4, i8 -4, i8 -4,
  i8 -4, i8 -4, i8 -4, i8 -4, i8 -4, i8 -4, i8 -4, i8 -4, i8 -4, i8 -4, i8 -4, i8 -5, i8 -3, i8 -2, i8 -1, i8 -18,
  i8 -16, i8 -2, i8 -1, i8 -112, i8 36, i8 42, i8 39, i8 39, i8 39, i8 39, i8 39, i8 39, i8 39, i8 39, i8 39, i8 39,
  i8 39, i8 39, i8 39, i8 39, i8 39, i8 39, i8 39, i8 39, i8 39, i8 39, i8 42, i8 36, i8 -112, i8 -1, i8 -2, i8 -16,
  i8 -16, i8 -2, i8 -1, i8 120, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 120, i8 -1, i8 -2, i8 -16,
  i8 -16, i8 -2, i8 -1, i8 125, i8 2, i8 6, i8 2, i8 2, i8 2, i8 2, i8 2, i8 2, i8 2, i8 2, i8 2, i8 2,
  i8 2, i8 2, i8 2, i8 2, i8 2, i8 2, i8 2, i8 2, i8 2, i8 2, i8 6, i8 2, i8 125, i8 -1, i8 -2, i8 -16,
  i8 -16, i8 -2, i8 -1, i8 124, i8 0, i8 4, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 4, i8 0, i8 124, i8 -1, i8 -2, i8 -16,
  i8 -16, i8 -2, i8 -1, i8 124, i8 0, i8 4, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 4, i8 0, i8 124, i8 -1, i8 -2, i8 -16,
  i8 -16, i8 -2, i8 -1, i8 124, i8 0, i8 4, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 4, i8 0, i8 124, i8 -1, i8 -2, i8 -16,
  i8 -16, i8 -2, i8 -1, i8 124, i8 0, i8 4, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 4, i8 0, i8 124, i8 -1, i8 -2, i8 -16,
  i8 -16, i8 -2, i8 -1, i8 124, i8 0, i8 4, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 4, i8 0, i8 124, i8 -1, i8 -2, i8 -16,
  i8 -16, i8 -2, i8 -1, i8 124, i8 0, i8 4, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 4, i8 0, i8 124, i8 -1, i8 -2, i8 -16,
  i8 -16, i8 -2, i8 -1, i8 124, i8 0, i8 4, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 4, i8 0, i8 124, i8 -1, i8 -2, i8 -16,
  i8 -16, i8 -2, i8 -1, i8 124, i8 0, i8 4, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 4, i8 0, i8 124, i8 -1, i8 -2, i8 -16,
  i8 -16, i8 -2, i8 -1, i8 124, i8 0, i8 4, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 4, i8 0, i8 124, i8 -1, i8 -2, i8 -16,
  i8 -16, i8 -2, i8 -1, i8 124, i8 0, i8 4, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 4, i8 0, i8 124, i8 -1, i8 -2, i8 -16,
  i8 -16, i8 -2, i8 -1, i8 126, i8 4, i8 8, i8 4, i8 4, i8 4, i8 4, i8 4, i8 4, i8 4, i8 4, i8 4, i8 4,
  i8 4, i8 4, i8 4, i8 4, i8 4, i8 4, i8 4, i8 4, i8 4, i8 4, i8 8, i8 4, i8 126, i8 -1, i8 -2, i8 -16,
  i8 -16, i8 -2, i8 -1, i8 115, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 115, i8 -1, i8 -2, i8 -16,
  i8 -17, i8 -1, i8 -1, i8 -66, i8 126, i8 -125, i8 -127, i8 -127, i8 -127, i8 -127, i8 -127, i8 -127, i8 -127, i8 -127, i8 -128, i8 -125,
  i8 -125, i8 -128, i8 -127, i8 -127, i8 -127, i8 -127, i8 -127, i8 -127, i8 -127, i8 -127, i8 -125, i8 126, i8 -66, i8 -1, i8 -1, i8 -16,
  i8 -16, i8 -3, i8 -4, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1,
  i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -4, i8 -3, i8 -16,
  i8 -19, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -3, i8 -5,
  i8 -5, i8 -3, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -16,
  i8 89, i8 -44, i8 -34, i8 -35, i8 -34, i8 -34, i8 -34, i8 -34, i8 -34, i8 -34, i8 -34, i8 -34, i8 -34, i8 -35, i8 -11, i8 -1,
  i8 -1, i8 -11, i8 -35, i8 -34, i8 -34, i8 -34, i8 -34, i8 -34, i8 -34, i8 -34, i8 -34, i8 -34, i8 -35, i8 -34, i8 -43, i8 94,
  i8 0, i8 1, i8 7, i8 6, i8 6, i8 6, i8 7, i8 9, i8 9, i8 9, i8 9, i8 9, i8 12, i8 8, i8 -75, i8 -1,
  i8 -1, i8 -75, i8 8, i8 12, i8 9, i8 9, i8 9, i8 9, i8 9, i8 7, i8 6, i8 6, i8 6, i8 7, i8 1, i8 0,
  i8 3, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 -81, i8 -1,
  i8 -1, i8 -81, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 3,
  i8 0, i8 1, i8 1, i8 1, i8 2, i8 0, i8 9, i8 60, i8 66, i8 65, i8 65, i8 65, i8 68, i8 63, i8 -58, i8 -1,
  i8 -1, i8 -58, i8 63, i8 68, i8 65, i8 65, i8 65, i8 66, i8 60, i8 10, i8 0, i8 2, i8 1, i8 1, i8 1, i8 0,
  i8 0, i8 0, i8 0, i8 1, i8 1, i8 14, i8 -57, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1,
  i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -53, i8 16, i8 1, i8 1, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 3, i8 0, i8 58, i8 -1, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -2, i8 -1,
  i8 -1, i8 -2, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -3, i8 -4, i8 -1, i8 62, i8 0, i8 3, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 1, i8 1, i8 14, i8 -60, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1,
  i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -1, i8 -57, i8 15, i8 1, i8 1, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 1, i8 0, i8 6, i8 48, i8 49, i8 49, i8 49, i8 49, i8 49, i8 49, i8 49, i8 49,
  i8 49, i8 49, i8 49, i8 49, i8 49, i8 49, i8 49, i8 49, i8 48, i8 7, i8 0, i8 1, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 1, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0,
  i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 0, i8 1, i8 0, i8 0, i8 0, i8 0, i8 0
], align 1

; ============================================================================
; Monotonic Clock & Tray Icon
; ============================================================================

define dso_local i64 @platform_now_ms() nounwind {
entry:
  %ts = alloca %struct.Timespec, align 8
  %r = call i32 @clock_gettime(i32 1, ptr %ts) ; CLOCK_MONOTONIC = 1
  %sp = getelementptr %struct.Timespec, ptr %ts, i64 0, i32 0
  %np = getelementptr %struct.Timespec, ptr %ts, i64 0, i32 1
  %sec = load i64, ptr %sp, align 8
  %nsec = load i64, ptr %np, align 8
  %ms1 = mul i64 %sec, 1000
  %ms2 = sdiv i64 %nsec, 1000000
  %ms = add i64 %ms1, %ms2
  ret i64 %ms
}

; Renders 32x32 ARGB32 big-endian tray icon (4096 bytes) tinted for dark or light panel.
define dso_local void @platform_build_tray_icon_argb_be(i32 %dark_mode, ptr %out_4096) nounwind {
entry:
  %is_dark = icmp ne i32 %dark_mode, 0
  %col = select i1 %is_dark, i8 -11, i8 28 ; 0xF5 white on dark panel / 0x1C charcoal on light panel
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %i1, %loop ]
  %ap = getelementptr [1024 x i8], ptr @g_tray_alpha_32, i64 0, i64 %i
  %a = load i8, ptr %ap, align 1
  %nz = icmp ne i8 %a, 0
  %rgb = select i1 %nz, i8 %col, i8 0
  %off = shl i64 %i, 2
  %p0 = getelementptr i8, ptr %out_4096, i64 %off
  %p1 = getelementptr i8, ptr %p0, i64 1
  %p2 = getelementptr i8, ptr %p0, i64 2
  %p3 = getelementptr i8, ptr %p0, i64 3
  store i8 %a, ptr %p0, align 1
  store i8 %rgb, ptr %p1, align 1
  store i8 %rgb, ptr %p2, align 1
  store i8 %rgb, ptr %p3, align 1
  %i1 = add i64 %i, 1
  %more = icmp ult i64 %i1, 1024
  br i1 %more, label %loop, label %done

done:
  ret void
}

; ============================================================================
; System Theme & Accent Color (lml-ext/portal) + Async Theme Toggle
; ============================================================================

define dso_local i32 @platform_theme_system_dark() nounwind {
entry:
  %d = call i32 @lml_portal_color_scheme_dark()
  ret i32 %d
}

define dso_local i32 @platform_theme_accent_rgb(i32 %dark_mode) nounwind {
entry:
  %rgb = call i32 @lml_portal_accent_color_rgb(i32 %dark_mode)
  ret i32 %rgb
}

define internal void @on_portal_dark(i32 %is_dark, ptr %ud) nounwind {
entry:
  call void @app_post_wake(i32 3, i32 %is_dark, i32 0, i32 0) ; WAKE_THEME_CHANGED = 3
  ret void
}

define internal void @on_portal_accent(i32 %rgb, ptr %ud) nounwind {
entry:
  call void @app_post_wake(i32 6, i32 %rgb, i32 0, i32 0) ; WAKE_ACCENT_CHANGED = 6
  ret void
}

define dso_local void @platform_theme_start_watch() nounwind {
entry:
  call void @lml_portal_watch_color_scheme(ptr @on_portal_dark, ptr null)
  call void @lml_portal_watch_accent_color(ptr @on_portal_accent, ptr null)
  ret void
}

define internal i32 @run_cmd_quiet(ptr %argv) nounwind {
entry:
  %status = alloca i32, align 4
  %pid = call i32 @fork()
  %lt0 = icmp slt i32 %pid, 0
  br i1 %lt0, label %ret0, label %chk_child

chk_child:
  %is_ch = icmp eq i32 %pid, 0
  br i1 %is_ch, label %child, label %parent

child:
  %dn = call i32 (ptr, i32, ...) @open(ptr @s_dev_null, i32 2) ; O_RDWR
  %dok = icmp sge i32 %dn, 0
  br i1 %dok, label %redir, label %do_exec
redir:
  %d0 = call i32 @dup2(i32 %dn, i32 0)
  %d1 = call i32 @dup2(i32 %dn, i32 1)
  %d2 = call i32 @dup2(i32 %dn, i32 2)
  %gt2 = icmp sgt i32 %dn, 2
  br i1 %gt2, label %cls_dn, label %do_exec
cls_dn:
  %cd = call i32 @close(i32 %dn)
  br label %do_exec
do_exec:
  %cmd = load ptr, ptr %argv, align 8
  %ex = call i32 @execvp(ptr %cmd, ptr %argv)
  call void @_exit(i32 127)
  unreachable

parent:
  store i32 -1, ptr %status, align 4
  br label %wait_loop
wait_loop:
  %wp = call i32 @waitpid(i32 %pid, ptr %status, i32 0)
  %wok = icmp eq i32 %wp, %pid
  br i1 %wok, label %chk_st, label %chk_eintr
chk_eintr:
  %is_m1 = icmp eq i32 %wp, -1
  br i1 %is_m1, label %load_err, label %ret0
load_err:
  %ep = call ptr @__errno_location()
  %ev = load i32, ptr %ep, align 4
  %is_intr = icmp eq i32 %ev, 4 ; EINTR
  br i1 %is_intr, label %wait_loop, label %ret0
chk_st:
  %st = load i32, ptr %status, align 4
  %sig = and i32 %st, 127
  %exited = icmp eq i32 %sig, 0
  %code0 = lshr i32 %st, 8
  %code = and i32 %code0, 255
  %zero = icmp eq i32 %code, 0
  %ok = and i1 %exited, %zero
  %r = zext i1 %ok to i32
  ret i32 %r

ret0:
  ret i32 0
}

define internal ptr @theme_toggle_thread(ptr %arg) nounwind {
entry:
  %argv_kde = alloca [3 x ptr], align 8
  %argv_gnm = alloca [5 x ptr], align 8
  %target_i = ptrtoint ptr %arg to i64
  %target_dark = trunc i64 %target_i to i32
  %to_dark = icmp ne i32 %target_dark, 0

  ; 1. Try KDE Plasma: plasma-apply-colorscheme BreezeDark / BreezeLight
  %kde_arg = select i1 %to_dark, ptr @s_kde_dark, ptr @s_kde_light
  %k0 = getelementptr [3 x ptr], ptr %argv_kde, i64 0, i64 0
  %k1 = getelementptr [3 x ptr], ptr %argv_kde, i64 0, i64 1
  %k2 = getelementptr [3 x ptr], ptr %argv_kde, i64 0, i64 2
  store ptr @s_cmd_plasma, ptr %k0, align 8
  store ptr %kde_arg, ptr %k1, align 8
  store ptr null, ptr %k2, align 8
  %ok_k = call i32 @run_cmd_quiet(ptr %argv_kde)
  %k_good = icmp ne i32 %ok_k, 0
  br i1 %k_good, label %finish, label %try_gnome

try_gnome:
  ; 2. Fallback GNOME: gsettings set org.gnome.desktop.interface color-scheme prefer-dark|default
  %g_val = select i1 %to_dark, ptr @s_gset_dark, ptr @s_gset_light
  %g0 = getelementptr [5 x ptr], ptr %argv_gnm, i64 0, i64 0
  %g1 = getelementptr [5 x ptr], ptr %argv_gnm, i64 0, i64 1
  %g2 = getelementptr [5 x ptr], ptr %argv_gnm, i64 0, i64 2
  %g3 = getelementptr [5 x ptr], ptr %argv_gnm, i64 0, i64 3
  %g4 = getelementptr [5 x ptr], ptr %argv_gnm, i64 0, i64 4
  store ptr @s_cmd_gset, ptr %g0, align 8
  store ptr @s_gset_set, ptr %g1, align 8
  store ptr @s_gset_schema, ptr %g2, align 8
  store ptr @s_gset_key, ptr %g3, align 8
  store ptr %g_val, ptr %g4, align 8
  %ok_g = call i32 @run_cmd_quiet(ptr %argv_gnm)
  br label %finish

finish:
  %ok = phi i32 [ 1, %entry ], [ %ok_g, %try_gnome ]
  call void @app_post_wake(i32 4, i32 %ok, i32 %target_dark, i32 0) ; WAKE_THEME_TOGGLED = 4
  ret ptr null
}

define dso_local void @theme_request_toggle(i32 %cur_dark) nounwind {
entry:
  %tid = alloca i64, align 8
  %is_d = icmp ne i32 %cur_dark, 0
  %next = select i1 %is_d, i64 0, i64 1
  %arg = inttoptr i64 %next to ptr
  store i64 0, ptr %tid, align 8
  %rc = call i32 @pthread_create(ptr %tid, ptr null, ptr @theme_toggle_thread, ptr %arg)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %det, label %fail
det:
  %t = load i64, ptr %tid, align 8
  %dt = call i32 @pthread_detach(i64 %t)
  ret void
fail:
  %next_i = trunc i64 %next to i32
  call void @app_post_wake(i32 4, i32 0, i32 %next_i, i32 0)
  ret void
}

; ============================================================================
; GDK3 Work Area Lookup
; ============================================================================

define dso_local void @platform_work_area_near_cursor(ptr %out_wa) nounwind {
entry:
  %mx = alloca i32, align 4
  %my = alloca i32, align 4
  %gr = alloca %struct.GdkRect, align 4

  ; Default fallback: 1920x1080 logical DIP @ scale=1.0, valid=1
  %wl = getelementptr %struct.WorkArea, ptr %out_wa, i64 0, i32 0
  %wt = getelementptr %struct.WorkArea, ptr %out_wa, i64 0, i32 1
  %wr = getelementptr %struct.WorkArea, ptr %out_wa, i64 0, i32 2
  %wb = getelementptr %struct.WorkArea, ptr %out_wa, i64 0, i32 3
  %ws = getelementptr %struct.WorkArea, ptr %out_wa, i64 0, i32 4
  %wv = getelementptr %struct.WorkArea, ptr %out_wa, i64 0, i32 5
  store i32 0, ptr %wl, align 4
  store i32 0, ptr %wt, align 4
  store i32 1920, ptr %wr, align 4
  store i32 1080, ptr %wb, align 4
  store float 1.0, ptr %ws, align 4
  store i32 1, ptr %wv, align 4

  %disp = call ptr @gdk_display_get_default()
  %hd = icmp ne ptr %disp, null
  br i1 %hd, label %try_ptr, label %done

try_ptr:
  %seat = call ptr @gdk_display_get_default_seat(ptr %disp)
  %hs = icmp ne ptr %seat, null
  br i1 %hs, label %get_ptr, label %try_prim
get_ptr:
  %dev = call ptr @gdk_seat_get_pointer(ptr %seat)
  %hp = icmp ne ptr %dev, null
  br i1 %hp, label %get_pos, label %try_prim
get_pos:
  store i32 0, ptr %mx, align 4
  store i32 0, ptr %my, align 4
  call void @gdk_device_get_position(ptr %dev, ptr null, ptr %mx, ptr %my)
  %x = load i32, ptr %mx, align 4
  %y = load i32, ptr %my, align 4
  %m1 = call ptr @gdk_display_get_monitor_at_point(ptr %disp, i32 %x, i32 %y)
  %hm1 = icmp ne ptr %m1, null
  br i1 %hm1, label %got_mon, label %try_prim

try_prim:
  %m2 = call ptr @gdk_display_get_primary_monitor(ptr %disp)
  %hm2 = icmp ne ptr %m2, null
  br i1 %hm2, label %got_mon, label %try_m0

try_m0:
  %m3 = call ptr @gdk_display_get_monitor(ptr %disp, i32 0)
  %hm3 = icmp ne ptr %m3, null
  br i1 %hm3, label %got_mon, label %done

got_mon:
  %mon = phi ptr [ %m1, %get_pos ], [ %m2, %try_prim ], [ %m3, %try_m0 ]
  call void @gdk_monitor_get_workarea(ptr %mon, ptr %gr)
  %gx = load i32, ptr %gr, align 4
  %gyp = getelementptr %struct.GdkRect, ptr %gr, i64 0, i32 1
  %gwp = getelementptr %struct.GdkRect, ptr %gr, i64 0, i32 2
  %ghp = getelementptr %struct.GdkRect, ptr %gr, i64 0, i32 3
  %gy = load i32, ptr %gyp, align 4
  %gw = load i32, ptr %gwp, align 4
  %gh = load i32, ptr %ghp, align 4
  %ok_sz = icmp sgt i32 %gw, 0
  %ok_sh = icmp sgt i32 %gh, 0
  %sz_good = and i1 %ok_sz, %ok_sh
  br i1 %sz_good, label %store_wa, label %done

store_wa:
  ; GDK3 workarea coordinates are already in logical DIP; keep scale=1.0 for layout_popup_placement
  %rx = add i32 %gx, %gw
  %by = add i32 %gy, %gh
  store i32 %gx, ptr %wl, align 4
  store i32 %gy, ptr %wt, align 4
  store i32 %rx, ptr %wr, align 4
  store i32 %by, ptr %wb, align 4
  store float 1.0, ptr %ws, align 4
  store i32 1, ptr %wv, align 4
  br label %done

done:
  ret void
}
