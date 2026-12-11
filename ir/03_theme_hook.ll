; 03_theme_hook.ll -- Single-instance mutex, Per-Monitor V2 DPI, work area,
; Windows theme/accent/uxtheme dark menu, theme helper & watcher threads,
; and low-level mouse hook (outside-click + notification-area wheel) with polling fallback.

target datalayout = "e-m:w-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-pc-windows-msvc"

%struct.Rect = type { i32, i32, i32, i32 }
%struct.Point = type { i32, i32 }
%struct.WorkArea = type { i32, i32, i32, i32, float, i32 }

; Wake event kinds shared with 07_tray_main.ll
; 1 = WAKE_OUTSIDE_CLICK
; 2 = WAKE_TRAY_WHEEL (a1=x, a2=y, a3=delta)
; 3 = WAKE_THEME_CHANGED (a1=dark)
; 4 = WAKE_THEME_TOGGLED (a1=ok, a2=dark)
; 5 = WAKE_MONITOR_EVENT
declare void @app_post_wake(i32, i32, i32, i32)

; Runtime & Win32 imports
declare ptr @memset(ptr, i32, i64)
declare i32 @wstr_len(ptr)
declare i32 @wstr_eq(ptr, ptr)
declare i32 @wstr_copy(ptr, i32, ptr)
declare i32 @wstr_append(ptr, i32, ptr)
declare i64 @mmb_pack_point(i32, i32)

declare dllimport i32 @GetLastError()
declare dllimport i64 @GetTickCount64()
declare dllimport ptr @GetModuleHandleW(ptr)
declare dllimport i32 @GetModuleFileNameW(ptr, ptr, i32)
declare dllimport ptr @GetCommandLineW()
declare dllimport ptr @LoadLibraryW(ptr)
declare dllimport ptr @GetProcAddress(ptr, ptr)
declare dllimport ptr @CreateMutexW(ptr, i32, ptr)
declare dllimport i32 @CloseHandle(ptr)
declare dllimport ptr @CreateThread(ptr, i64, ptr, ptr, i32, ptr)
declare dllimport i32 @WaitForSingleObject(ptr, i32)
declare dllimport i32 @GetExitCodeProcess(ptr, ptr)
declare dllimport i32 @CreateProcessW(ptr, ptr, ptr, ptr, i32, i32, ptr, ptr, ptr, ptr)
declare dllimport void @InitializeCriticalSection(ptr)
declare dllimport void @EnterCriticalSection(ptr)
declare dllimport void @LeaveCriticalSection(ptr)
declare dllimport void @InitializeConditionVariable(ptr)
declare dllimport void @WakeConditionVariable(ptr)
declare dllimport i32 @SleepConditionVariableCS(ptr, ptr, i32)
declare dllimport i32 @SetProcessDpiAwarenessContext(ptr)
declare dllimport i32 @GetDpiForSystem()
declare dllimport i32 @GetSystemMetricsForDpi(i32, i32)
declare dllimport i32 @GetCursorPos(ptr)
declare dllimport ptr @MonitorFromPoint(i64, i32)
declare dllimport i32 @GetMonitorInfoW(ptr, ptr)
declare dllimport i32 @GetDpiForMonitor(ptr, i32, ptr, ptr)
declare dllimport ptr @WindowFromPoint(i64)
declare dllimport ptr @GetAncestor(ptr, i32)
declare dllimport i32 @GetClassNameW(ptr, ptr, i32)
declare dllimport ptr @FindWindowExW(ptr, ptr, ptr, ptr)
declare dllimport i64 @SendMessageTimeoutW(ptr, i32, i64, i64, i32, i32, ptr)
declare dllimport i32 @SendNotifyMessageW(ptr, i32, i64, i64)
declare dllimport i32 @PostMessageW(ptr, i32, i64, i64)
declare dllimport i32 @GetMessageW(ptr, ptr, i32, i32)
declare dllimport ptr @SetWindowsHookExW(i32, ptr, ptr, i32)
declare dllimport i32 @UnhookWindowsHookEx(ptr)
declare dllimport i64 @CallNextHookEx(ptr, i32, i64, i64)
declare dllimport i16 @GetAsyncKeyState(i32)
declare dllimport i32 @RegGetValueW(ptr, ptr, ptr, i32, ptr, ptr, ptr)
declare dllimport i32 @RegSetKeyValueW(ptr, ptr, ptr, i32, ptr, i32)
declare dllimport i32 @RegDeleteKeyValueW(ptr, ptr, ptr)
declare dllimport i32 @RegOpenKeyExW(ptr, ptr, i32, i32, ptr)
declare dllimport i32 @RegNotifyChangeKeyValue(ptr, i32, i32, ptr, i32)
declare dllimport i32 @RegCloseKey(ptr)

; ============================================================================
; UTF-16 & ASCII string constants
; ============================================================================

; "Local\MMB.SingleInstance"
@s_mutex_name = private unnamed_addr constant [25 x i16] [
    i16 76, i16 111, i16 99, i16 97, i16 108, i16 92,
    i16 77, i16 77, i16 66, i16 46,
    i16 83, i16 105, i16 110, i16 103, i16 108, i16 101,
    i16 73, i16 110, i16 115, i16 116, i16 97, i16 110, i16 99, i16 101, i16 0
], align 2

; "Software\Microsoft\Windows\CurrentVersion\Themes\Personalize"
@s_personalize = private unnamed_addr constant [61 x i16] [
    i16 83, i16 111, i16 102, i16 116, i16 119, i16 97, i16 114, i16 101, i16 92,
    i16 77, i16 105, i16 99, i16 114, i16 111, i16 115, i16 111, i16 102, i16 116, i16 92,
    i16 87, i16 105, i16 110, i16 100, i16 111, i16 119, i16 115, i16 92,
    i16 67, i16 117, i16 114, i16 114, i16 101, i16 110, i16 116, i16 86, i16 101, i16 114, i16 115, i16 105, i16 111, i16 110, i16 92,
    i16 84, i16 104, i16 101, i16 109, i16 101, i16 115, i16 92,
    i16 80, i16 101, i16 114, i16 115, i16 111, i16 110, i16 97, i16 108, i16 105, i16 122, i16 101, i16 0
], align 2

; "SystemUsesLightTheme"
@s_sys_light = private unnamed_addr constant [21 x i16] [
    i16 83, i16 121, i16 115, i16 116, i16 101, i16 109,
    i16 85, i16 115, i16 101, i16 115,
    i16 76, i16 105, i16 103, i16 104, i16 116,
    i16 84, i16 104, i16 101, i16 109, i16 101, i16 0
], align 2

; "AppsUseLightTheme"
@s_apps_light = private unnamed_addr constant [18 x i16] [
    i16 65, i16 112, i16 112, i16 115,
    i16 85, i16 115, i16 101,
    i16 76, i16 105, i16 103, i16 104, i16 116,
    i16 84, i16 104, i16 101, i16 109, i16 101, i16 0
], align 2

; "Software\Microsoft\Windows\CurrentVersion\Explorer\Accent"
@s_accent_key = private unnamed_addr constant [58 x i16] [
    i16 83, i16 111, i16 102, i16 116, i16 119, i16 97, i16 114, i16 101, i16 92,
    i16 77, i16 105, i16 99, i16 114, i16 111, i16 115, i16 111, i16 102, i16 116, i16 92,
    i16 87, i16 105, i16 110, i16 100, i16 111, i16 119, i16 115, i16 92,
    i16 67, i16 117, i16 114, i16 114, i16 101, i16 110, i16 116, i16 86, i16 101, i16 114, i16 115, i16 105, i16 111, i16 110, i16 92,
    i16 69, i16 120, i16 112, i16 108, i16 111, i16 114, i16 101, i16 114, i16 92,
    i16 65, i16 99, i16 99, i16 101, i16 110, i16 116, i16 0
], align 2

; "AccentPalette"
@s_accent_pal = private unnamed_addr constant [14 x i16] [
    i16 65, i16 99, i16 99, i16 101, i16 110, i16 116,
    i16 80, i16 97, i16 108, i16 101, i16 116, i16 116, i16 101, i16 0
], align 2

; "uxtheme.dll"
@s_uxtheme = private unnamed_addr constant [12 x i16] [
    i16 117, i16 120, i16 116, i16 104, i16 101, i16 109, i16 101, i16 46, i16 100, i16 108, i16 108, i16 0
], align 2

; "user32.dll"
@s_user32 = private unnamed_addr constant [11 x i16] [
    i16 117, i16 115, i16 101, i16 114, i16 51, i16 50, i16 46, i16 100, i16 108, i16 108, i16 0
], align 2

@s_update_params_a = private unnamed_addr constant [30 x i8] c"UpdatePerUserSystemParameters\00", align 1

; "ImmersiveColorSet"
@s_immersive = private unnamed_addr constant [18 x i16] [
    i16 73, i16 109, i16 109, i16 101, i16 114, i16 115, i16 105, i16 118, i16 101,
    i16 67, i16 111, i16 108, i16 111, i16 114, i16 83, i16 101, i16 116, i16 0
], align 2

; "Shell_TrayWnd"
@s_shell_tray = private unnamed_addr constant [14 x i16] [
    i16 83, i16 104, i16 101, i16 108, i16 108, i16 95,
    i16 84, i16 114, i16 97, i16 121, i16 87, i16 110, i16 100, i16 0
], align 2

; "Shell_SecondaryTrayWnd"
@s_shell_tray2 = private unnamed_addr constant [23 x i16] [
    i16 83, i16 104, i16 101, i16 108, i16 108, i16 95,
    i16 83, i16 101, i16 99, i16 111, i16 110, i16 100, i16 97, i16 114, i16 121,
    i16 84, i16 114, i16 97, i16 121, i16 87, i16 110, i16 100, i16 0
], align 2

; "NotifyIconOverflowWindow"
@s_overflow_win = private unnamed_addr constant [25 x i16] [
    i16 78, i16 111, i16 116, i16 105, i16 102, i16 121,
    i16 73, i16 99, i16 111, i16 110,
    i16 79, i16 118, i16 101, i16 114, i16 102, i16 108, i16 111, i16 119,
    i16 87, i16 105, i16 110, i16 100, i16 111, i16 119, i16 0
], align 2

; "TopLevelWindowForOverflowXamlIsland"
@s_overflow_xaml = private unnamed_addr constant [36 x i16] [
    i16 84, i16 111, i16 112, i16 76, i16 101, i16 118, i16 101, i16 108,
    i16 87, i16 105, i16 110, i16 100, i16 111, i16 119,
    i16 70, i16 111, i16 114,
    i16 79, i16 118, i16 101, i16 114, i16 102, i16 108, i16 111, i16 119,
    i16 88, i16 97, i16 109, i16 108,
    i16 73, i16 115, i16 108, i16 97, i16 110, i16 100, i16 0
], align 2

; "--mmb-theme-helper dark" and "--mmb-theme-helper light"
@s_helper_dark = private unnamed_addr constant [24 x i16] [
    i16 45, i16 45, i16 109, i16 109, i16 98, i16 45,
    i16 116, i16 104, i16 101, i16 109, i16 101, i16 45,
    i16 104, i16 101, i16 108, i16 112, i16 101, i16 114, i16 32,
    i16 100, i16 97, i16 114, i16 107, i16 0
], align 2

@s_helper_light = private unnamed_addr constant [25 x i16] [
    i16 45, i16 45, i16 109, i16 109, i16 98, i16 45,
    i16 116, i16 104, i16 101, i16 109, i16 101, i16 45,
    i16 104, i16 101, i16 108, i16 112, i16 101, i16 114, i16 32,
    i16 108, i16 105, i16 103, i16 104, i16 116, i16 0
], align 2

@s_quote = private unnamed_addr constant [2 x i16] [i16 34, i16 0], align 2
@s_quote_sp = private unnamed_addr constant [3 x i16] [i16 34, i16 32, i16 0], align 2

; ============================================================================
; Single instance & Desktop DPI / Work area
; ============================================================================

@g_single_mutex = private global ptr null, align 8

; Returns: 1 = acquired (proceed), 0 = already running (exit 0), -1 = error
define dso_local i32 @single_instance_acquire() minsize optsize {
entry:
  %h = call ptr @CreateMutexW(ptr null, i32 0, ptr @s_mutex_name)
  %isnull = icmp eq ptr %h, null
  br i1 %isnull, label %err, label %chk
chk:
  %gle = call i32 @GetLastError()
  %exists = icmp eq i32 %gle, 183 ; ERROR_ALREADY_EXISTS
  br i1 %exists, label %dup, label %ok
dup:
  %c = call i32 @CloseHandle(ptr %h)
  ret i32 0
ok:
  store ptr %h, ptr @g_single_mutex, align 8
  ret i32 1
err:
  ret i32 -1
}

define dso_local void @desktop_enable_dpi() minsize optsize {
  %ctx = inttoptr i64 -4 to ptr ; DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2
  %ok = call i32 @SetProcessDpiAwarenessContext(ptr %ctx)
  ret void
}

define dso_local float @desktop_system_scale() minsize optsize {
  %dpi = call i32 @GetDpiForSystem()
  %ok = icmp ugt i32 %dpi, 0
  br i1 %ok, label %calc, label %def
calc:
  %df = uitofp i32 %dpi to float
  %s = fdiv float %df, 9.600000e+01
  ret float %s
def:
  ret float 1.0
}

define dso_local void @desktop_icon_sizes(ptr %out_small, ptr %out_large) minsize optsize {
  %dpi = call i32 @GetDpiForSystem()
  %sm0 = call i32 @GetSystemMetricsForDpi(i32 49, i32 %dpi) ; SM_CXSMICON
  %lg0 = call i32 @GetSystemMetricsForDpi(i32 11, i32 %dpi) ; SM_CXICON
  %sm_lt = icmp slt i32 %sm0, 16
  %sm = select i1 %sm_lt, i32 16, i32 %sm0
  %lg_lt = icmp slt i32 %lg0, 32
  %lg = select i1 %lg_lt, i32 32, i32 %lg0
  store i32 %sm, ptr %out_small, align 4
  store i32 %lg, ptr %out_large, align 4
  ret void
}

define dso_local void @desktop_work_area_near_cursor(ptr %out_wa) minsize optsize {
entry:
  %pt = alloca %struct.Point, align 4
  %mi = alloca [104 x i8], align 4
  %dx = alloca i32, align 4
  %dy = alloca i32, align 4
  %z = call ptr @memset(ptr %out_wa, i32 0, i64 24)
  %okp = call i32 @GetCursorPos(ptr %pt)
  %pfail = icmp eq i32 %okp, 0
  br i1 %pfail, label %done, label %mon
mon:
  %xp = getelementptr %struct.Point, ptr %pt, i64 0, i32 0
  %yp = getelementptr %struct.Point, ptr %pt, i64 0, i32 1
  %x = load i32, ptr %xp, align 4
  %y = load i32, ptr %yp, align 4
  %packed = call i64 @mmb_pack_point(i32 %x, i32 %y)
  %hmon = call ptr @MonitorFromPoint(i64 %packed, i32 2) ; MONITOR_DEFAULTTONEAREST
  %mnull = icmp eq ptr %hmon, null
  br i1 %mnull, label %done, label %info
info:
  ; MONITORINFOEXW: 104 bytes; cbSize @ 0, rcWork @ 20 (16 bytes)
  %mz = call ptr @memset(ptr %mi, i32 0, i64 104)
  store i32 104, ptr %mi, align 4
  %okm = call i32 @GetMonitorInfoW(ptr %hmon, ptr %mi)
  %mfail = icmp eq i32 %okm, 0
  br i1 %mfail, label %done, label %dpi
dpi:
  store i32 96, ptr %dx, align 4
  store i32 96, ptr %dy, align 4
  %hr = call i32 @GetDpiForMonitor(ptr %hmon, i32 0, ptr %dx, ptr %dy)
  %dval = load i32, ptr %dx, align 4
  %dok1 = icmp sge i32 %hr, 0
  %dok2 = icmp ugt i32 %dval, 0
  %dok = and i1 %dok1, %dok2
  %df = uitofp i32 %dval to float
  %sc_calc = fdiv float %df, 9.600000e+01
  %scale = select i1 %dok, float %sc_calc, float 1.0

  %wlp = getelementptr i8, ptr %mi, i64 20
  %wtp = getelementptr i8, ptr %mi, i64 24
  %wrp = getelementptr i8, ptr %mi, i64 28
  %wbp = getelementptr i8, ptr %mi, i64 32
  %wl = load i32, ptr %wlp, align 4
  %wt = load i32, ptr %wtp, align 4
  %wr = load i32, ptr %wrp, align 4
  %wb = load i32, ptr %wbp, align 4

  %o0 = getelementptr %struct.WorkArea, ptr %out_wa, i64 0, i32 0
  %o1 = getelementptr %struct.WorkArea, ptr %out_wa, i64 0, i32 1
  %o2 = getelementptr %struct.WorkArea, ptr %out_wa, i64 0, i32 2
  %o3 = getelementptr %struct.WorkArea, ptr %out_wa, i64 0, i32 3
  %o4 = getelementptr %struct.WorkArea, ptr %out_wa, i64 0, i32 4
  %o5 = getelementptr %struct.WorkArea, ptr %out_wa, i64 0, i32 5
  store i32 %wl, ptr %o0, align 4
  store i32 %wt, ptr %o1, align 4
  store i32 %wr, ptr %o2, align 4
  store i32 %wb, ptr %o3, align 4
  store float %scale, ptr %o4, align 4
  store i32 1, ptr %o5, align 4
  br label %done
done:
  ret void
}

; ============================================================================
; Windows Theme, Accent Palette, uxtheme dark menus, helper & watcher
; ============================================================================

@g_ux_loaded = private global i32 0, align 4
@g_fn_set_app_mode = private global ptr null, align 8
@g_fn_flush_menus = private global ptr null, align 8

define private i32 @read_personalize_dark(ptr %val_name) minsize optsize {
  %val = alloca i32, align 4
  %sz = alloca i32, align 4
  store i32 1, ptr %val, align 4
  store i32 4, ptr %sz, align 4
  %hkcu = inttoptr i64 -2147483647 to ptr ; HKEY_CURRENT_USER = 0x80000001
  %st = call i32 @RegGetValueW(ptr %hkcu, ptr @s_personalize, ptr %val_name, i32 16, ptr null, ptr %val, ptr %sz)
  %ok = icmp eq i32 %st, 0
  %v = load i32, ptr %val, align 4
  %eff = select i1 %ok, i32 %v, i32 1
  %dark = icmp eq i32 %eff, 0
  %r = zext i1 %dark to i32
  ret i32 %r
}

define dso_local i32 @theme_is_dark() minsize optsize {
  %r = call i32 @read_personalize_dark(ptr @s_sys_light)
  ret i32 %r
}

define dso_local i32 @theme_next_dark() minsize optsize {
  %sys = call i32 @read_personalize_dark(ptr @s_sys_light)
  %apps = call i32 @read_personalize_dark(ptr @s_apps_light)
  %same = icmp eq i32 %sys, %apps
  %flipped = xor i32 %sys, 1
  %r = select i1 %same, i32 %flipped, i32 %sys
  ret i32 %r
}

; Returns packed 0x00RRGGBB accent color from Explorer\Accent\AccentPalette.
define dso_local i32 @theme_accent_rgb(i32 %dark_mode) minsize optsize {
  %buf = alloca [32 x i8], align 4
  %sz = alloca i32, align 4
  store i32 32, ptr %sz, align 4
  %hkcu = inttoptr i64 -2147483647 to ptr
  %st = call i32 @RegGetValueW(ptr %hkcu, ptr @s_accent_key, ptr @s_accent_pal, i32 8, ptr null, ptr %buf, ptr %sz)
  %len = load i32, ptr %sz, align 4
  %ok1 = icmp eq i32 %st, 0
  %ok2 = icmp eq i32 %len, 32
  %ok = and i1 %ok1, %ok2
  %is_dark = icmp ne i32 %dark_mode, 0
  br i1 %ok, label %from_pal, label %fallback
from_pal:
  %off = select i1 %is_dark, i64 4, i64 16
  %p0 = getelementptr [32 x i8], ptr %buf, i64 0, i64 %off
  %off1 = add i64 %off, 1
  %off2 = add i64 %off, 2
  %p1 = getelementptr [32 x i8], ptr %buf, i64 0, i64 %off1
  %p2 = getelementptr [32 x i8], ptr %buf, i64 0, i64 %off2
  %r8 = load i8, ptr %p0, align 1
  %g8 = load i8, ptr %p1, align 1
  %b8 = load i8, ptr %p2, align 1
  %r32 = zext i8 %r8 to i32
  %g32 = zext i8 %g8 to i32
  %b32 = zext i8 %b8 to i32
  %rs = shl i32 %r32, 16
  %gs = shl i32 %g32, 8
  %rg = or i32 %rs, %gs
  %rgb = or i32 %rg, %b32
  ret i32 %rgb
fallback:
  ; Dark fallback #4CC2FF = 0x4CC2FF (5030655), Light fallback #0067C0 = 0x0067C0 (26560)
  %def = select i1 %is_dark, i32 5030655, i32 26560
  ret i32 %def
}

define dso_local void @theme_set_menu_dark_mode(i32 %dark_mode) minsize optsize {
entry:
  %loaded = load i32, ptr @g_ux_loaded, align 4
  %need = icmp eq i32 %loaded, 0
  br i1 %need, label %init, label %call_api
init:
  store i32 1, ptr @g_ux_loaded, align 4
  %mod = call ptr @LoadLibraryW(ptr @s_uxtheme)
  %okm = icmp ne ptr %mod, null
  br i1 %okm, label %get_procs, label %call_api
get_procs:
  %ord135 = inttoptr i64 135 to ptr
  %ord136 = inttoptr i64 136 to ptr
  %f1 = call ptr @GetProcAddress(ptr %mod, ptr %ord135)
  %f2 = call ptr @GetProcAddress(ptr %mod, ptr %ord136)
  store ptr %f1, ptr @g_fn_set_app_mode, align 8
  store ptr %f2, ptr @g_fn_flush_menus, align 8
  br label %call_api
call_api:
  %fn1 = load ptr, ptr @g_fn_set_app_mode, align 8
  %fn2 = load ptr, ptr @g_fn_flush_menus, align 8
  %ok1 = icmp ne ptr %fn1, null
  %ok2 = icmp ne ptr %fn2, null
  %both = and i1 %ok1, %ok2
  br i1 %both, label %invoke, label %done
invoke:
  %is_dark = icmp ne i32 %dark_mode, 0
  %mode = select i1 %is_dark, i32 2, i32 3 ; ForceDark=2, ForceLight=3
  %r = call i32 %fn1(i32 %mode)
  call void %fn2()
  br label %done
done:
  ret void
}

define private void @broadcast_theme_to_window(ptr %hwnd) minsize optsize {
  %lp_imm = ptrtoint ptr @s_immersive to i64
  %lp_sys = ptrtoint ptr @s_sys_light to i64
  %lp_app = ptrtoint ptr @s_apps_light to i64
  %r1 = call i64 @SendMessageTimeoutW(ptr %hwnd, i32 26, i64 0, i64 %lp_imm, i32 2, i32 500, ptr null) ; WM_SETTINGCHANGE=26
  %r2 = call i64 @SendMessageTimeoutW(ptr %hwnd, i32 26, i64 0, i64 %lp_sys, i32 2, i32 500, ptr null)
  %r3 = call i64 @SendMessageTimeoutW(ptr %hwnd, i32 26, i64 0, i64 %lp_app, i32 2, i32 500, ptr null)
  %r4 = call i64 @SendMessageTimeoutW(ptr %hwnd, i32 26, i64 0, i64 0, i32 2, i32 500, ptr null)
  %r5 = call i64 @SendMessageTimeoutW(ptr %hwnd, i32 794, i64 0, i64 0, i32 2, i32 500, ptr null) ; WM_THEMECHANGED=794
  %r6 = call i32 @SendNotifyMessageW(ptr %hwnd, i32 794, i64 0, i64 0)
  %r7 = call i32 @PostMessageW(ptr %hwnd, i32 794, i64 0, i64 0)
  %r8 = call i64 @SendMessageTimeoutW(ptr %hwnd, i32 21, i64 0, i64 0, i32 2, i32 500, ptr null) ; WM_SYSCOLORCHANGE=21
  %r9 = call i64 @SendMessageTimeoutW(ptr %hwnd, i32 800, i64 0, i64 0, i32 2, i32 500, ptr null) ; WM_DWMCOLORIZATIONCOLORCHANGED=800
  ret void
}

define private void @update_per_user_params() minsize optsize {
  %mod = call ptr @GetModuleHandleW(ptr @s_user32)
  %ok = icmp ne ptr %mod, null
  br i1 %ok, label %lookup, label %done
lookup:
  %fn = call ptr @GetProcAddress(ptr %mod, ptr @s_update_params_a)
  %fok = icmp ne ptr %fn, null
  br i1 %fok, label %invoke, label %done
invoke:
  %r = call i32 %fn(i32 1, i32 1)
  br label %done
done:
  ret void
}

define dso_local i32 @theme_apply_windows(i32 %dark_mode) minsize optsize {
entry:
  %val = alloca i32, align 4
  %prev_sys = alloca i32, align 4
  %prev_sz = alloca i32, align 4
  %is_dark = icmp ne i32 %dark_mode, 0
  %v = select i1 %is_dark, i32 0, i32 1
  store i32 %v, ptr %val, align 4
  store i32 0, ptr %prev_sys, align 4
  store i32 4, ptr %prev_sz, align 4
  %hkcu = inttoptr i64 -2147483647 to ptr
  ; Snapshot previous SystemUsesLightTheme so partial failure can roll back
  %pst = call i32 @RegGetValueW(ptr %hkcu, ptr @s_personalize, ptr @s_sys_light, i32 16, ptr null, ptr %prev_sys, ptr %prev_sz) ; RRF_RT_REG_DWORD=16
  %had_prev = icmp eq i32 %pst, 0
  %st1 = call i32 @RegSetKeyValueW(ptr %hkcu, ptr @s_personalize, ptr @s_sys_light, i32 4, ptr %val, i32 4)
  %ok1 = icmp eq i32 %st1, 0
  br i1 %ok1, label %set2, label %fail
set2:
  %st2 = call i32 @RegSetKeyValueW(ptr %hkcu, ptr @s_personalize, ptr @s_apps_light, i32 4, ptr %val, i32 4)
  %ok2 = icmp eq i32 %st2, 0
  br i1 %ok2, label %broadcast, label %rollback_sys
rollback_sys:
  br i1 %had_prev, label %restore_prev, label %delete_new
restore_prev:
  %rb1 = call i32 @RegSetKeyValueW(ptr %hkcu, ptr @s_personalize, ptr @s_sys_light, i32 4, ptr %prev_sys, i32 4)
  br label %fail
delete_new:
  %rb2 = call i32 @RegDeleteKeyValueW(ptr %hkcu, ptr @s_personalize, ptr @s_sys_light)
  br label %fail
broadcast:
  call void @update_per_user_params()
  %bcast = inttoptr i64 65535 to ptr ; HWND_BROADCAST
  call void @broadcast_theme_to_window(ptr %bcast)
  ; Also poke taskbar windows directly
  %tb1 = call ptr @FindWindowExW(ptr null, ptr null, ptr @s_shell_tray, ptr null)
  %has1 = icmp ne ptr %tb1, null
  br i1 %has1, label %poke1, label %chk_tb2
poke1:
  call void @broadcast_theme_to_window(ptr %tb1)
  br label %chk_tb2
chk_tb2:
  br label %tb2_loop
tb2_loop:
  %prev_tb2 = phi ptr [ null, %chk_tb2 ], [ %tb2, %poke2 ]
  %tb2 = call ptr @FindWindowExW(ptr null, ptr %prev_tb2, ptr @s_shell_tray2, ptr null)
  %has2 = icmp ne ptr %tb2, null
  br i1 %has2, label %poke2, label %fin
poke2:
  call void @broadcast_theme_to_window(ptr %tb2)
  br label %tb2_loop
fin:
  call void @update_per_user_params()
  ret i32 1
fail:
  ret i32 0
}

; Exact match of UTF-16 string against expected, allowing trailing ASCII whitespace.
define private i32 @wstr_eq_trimmed_tail(ptr %s, ptr %expected) minsize optsize {
entry:
  br label %cmp_loop
cmp_loop:
  %i = phi i64 [ 0, %entry ], [ %i1, %cmp_next ]
  %ep = getelementptr i16, ptr %expected, i64 %i
  %ec = load i16, ptr %ep, align 2
  %e_end = icmp eq i16 %ec, 0
  br i1 %e_end, label %tail_loop, label %cmp_ch
cmp_ch:
  %sp = getelementptr i16, ptr %s, i64 %i
  %sc = load i16, ptr %sp, align 2
  %eq = icmp eq i16 %sc, %ec
  br i1 %eq, label %cmp_next, label %no
cmp_next:
  %i1 = add i64 %i, 1
  br label %cmp_loop
tail_loop:
  %j = phi i64 [ %i, %cmp_loop ], [ %j1, %tail_next ]
  %tp = getelementptr i16, ptr %s, i64 %j
  %tc = load i16, ptr %tp, align 2
  %t_end = icmp eq i16 %tc, 0
  br i1 %t_end, label %yes, label %tail_ws
tail_ws:
  %is_ws = icmp ule i16 %tc, 32
  br i1 %is_ws, label %tail_next, label %no
tail_next:
  %j1 = add i64 %j, 1
  br label %tail_loop
yes:
  ret i32 1
no:
  ret i32 0
}

; Parses Win32 command line (skipping argv[0]) for exact helper flag.
; Returns: 1 = dark, 0 = light, -1 = not helper mode.
define dso_local i32 @theme_parse_helper_args(ptr %cmdline) minsize optsize {
entry:
  %is_null = icmp eq ptr %cmdline, null
  br i1 %is_null, label %not_helper, label %skip_lead
skip_lead:
  %p0 = phi i64 [ 0, %entry ], [ %p0_n, %skip_lead_next ]
  %cp0 = getelementptr i16, ptr %cmdline, i64 %p0
  %c0 = load i16, ptr %cp0, align 2
  %end0 = icmp eq i16 %c0, 0
  br i1 %end0, label %not_helper, label %lead_ws
lead_ws:
  %ws0 = icmp ule i16 %c0, 32
  br i1 %ws0, label %skip_lead_next, label %check_quote
skip_lead_next:
  %p0_n = add i64 %p0, 1
  br label %skip_lead
check_quote:
  %is_q = icmp eq i16 %c0, 34 ; '"'
  br i1 %is_q, label %in_quote, label %unquoted
in_quote:
  %pq = phi i64 [ %p0, %check_quote ], [ %pq1, %in_quote_cont ]
  %pq1 = add i64 %pq, 1
  %cpq = getelementptr i16, ptr %cmdline, i64 %pq1
  %cq = load i16, ptr %cpq, align 2
  %q_end = icmp eq i16 %cq, 0
  br i1 %q_end, label %not_helper, label %q_chk
q_chk:
  %q_close = icmp eq i16 %cq, 34
  br i1 %q_close, label %after_quote, label %in_quote_cont
in_quote_cont:
  br label %in_quote
after_quote:
  %pq_after = add i64 %pq1, 1
  br label %skip_sep
unquoted:
  %pu = phi i64 [ %p0, %check_quote ], [ %pu1, %unquoted_cont ]
  %cpu = getelementptr i16, ptr %cmdline, i64 %pu
  %cu = load i16, ptr %cpu, align 2
  %u_end = icmp eq i16 %cu, 0
  br i1 %u_end, label %not_helper, label %u_ws
u_ws:
  %u_is_ws = icmp ule i16 %cu, 32
  br i1 %u_is_ws, label %skip_sep, label %unquoted_cont
unquoted_cont:
  %pu1 = add i64 %pu, 1
  br label %unquoted
skip_sep:
  %ps = phi i64 [ %pq_after, %after_quote ], [ %pu, %u_ws ], [ %ps1, %skip_sep_next ]
  %cps = getelementptr i16, ptr %cmdline, i64 %ps
  %cs = load i16, ptr %cps, align 2
  %s_end = icmp eq i16 %cs, 0
  br i1 %s_end, label %not_helper, label %sep_ws
sep_ws:
  %s_ws = icmp ule i16 %cs, 32
  br i1 %s_ws, label %skip_sep_next, label %match_args
skip_sep_next:
  %ps1 = add i64 %ps, 1
  br label %skip_sep
match_args:
  %arg_ptr = getelementptr i16, ptr %cmdline, i64 %ps
  %is_dark = call i32 @wstr_eq_trimmed_tail(ptr %arg_ptr, ptr @s_helper_dark)
  %d_b = icmp ne i32 %is_dark, 0
  br i1 %d_b, label %ret_dark, label %chk_light
ret_dark:
  ret i32 1
chk_light:
  %is_light = call i32 @wstr_eq_trimmed_tail(ptr %arg_ptr, ptr @s_helper_light)
  %l_b = icmp ne i32 %is_light, 0
  br i1 %l_b, label %ret_light, label %not_helper
ret_light:
  ret i32 0
not_helper:
  ret i32 -1
}

; Returns: -1 = not helper mode (run app), 0 = helper succeeded (exit 0), 1 = helper failed (exit 1)
define dso_local i32 @theme_run_helper_if_requested() minsize optsize {
entry:
  %cmd = call ptr @GetCommandLineW()
  %mode = call i32 @theme_parse_helper_args(ptr %cmd)
  %is_helper = icmp sge i32 %mode, 0
  br i1 %is_helper, label %apply, label %normal
apply:
  %ok = call i32 @theme_apply_windows(i32 %mode)
  %rc = icmp ne i32 %ok, 0
  %ex = select i1 %rc, i32 0, i32 1
  ret i32 %ex
normal:
  ret i32 -1
}

; Theme watcher & toggle worker threads
@g_theme_cs = private global [40 x i8] zeroinitializer, align 8
@g_theme_cv = private global [8 x i8] zeroinitializer, align 8
@g_theme_toggle_req = private global i32 0, align 4
@g_theme_toggle_ready = private global i32 0, align 4

define private i32 @theme_watch_thread(ptr %unused) minsize optsize {
entry:
  %key = alloca ptr, align 8
  %hkcu = inttoptr i64 -2147483647 to ptr
  %st = call i32 @RegOpenKeyExW(ptr %hkcu, ptr @s_personalize, i32 0, i32 16, ptr %key) ; KEY_NOTIFY=16
  %ok = icmp eq i32 %st, 0
  br i1 %ok, label %loop, label %done
loop:
  %hk = load ptr, ptr %key, align 8
  %ws = call i32 @RegNotifyChangeKeyValue(ptr %hk, i32 0, i32 4, ptr null, i32 0) ; REG_NOTIFY_CHANGE_LAST_SET=4
  %wok = icmp eq i32 %ws, 0
  br i1 %wok, label %notify, label %cleanup
notify:
  %dark = call i32 @theme_is_dark()
  call void @app_post_wake(i32 3, i32 %dark, i32 0, i32 0) ; WAKE_THEME_CHANGED
  br label %loop
cleanup:
  %hk2 = load ptr, ptr %key, align 8
  %cl = call i32 @RegCloseKey(ptr %hk2)
  br label %done
done:
  ret i32 0
}

define private i32 @theme_toggle_thread(ptr %unused) minsize optsize {
entry:
  %exe = alloca [300 x i16], align 2
  %cmdline = alloca [360 x i16], align 2
  %si = alloca [104 x i8], align 8
  %pi = alloca [24 x i8], align 8
  %ec = alloca i32, align 4
  br label %wait_loop
wait_loop:
  call void @EnterCriticalSection(ptr @g_theme_cs)
  br label %cond_check
cond_check:
  %req = load i32, ptr @g_theme_toggle_req, align 4
  %has = icmp ne i32 %req, 0
  br i1 %has, label %take, label %sleep
sleep:
  %sl = call i32 @SleepConditionVariableCS(ptr @g_theme_cv, ptr @g_theme_cs, i32 -1)
  br label %cond_check
take:
  store i32 0, ptr @g_theme_toggle_req, align 4
  call void @LeaveCriticalSection(ptr @g_theme_cs)

  ; Compute target dark mode & spawn isolated helper subprocess
  %target_dark = call i32 @theme_next_dark()
  %exe_len = call i32 @GetModuleFileNameW(ptr null, ptr %exe, i32 300)
  %exe_ok = icmp ugt i32 %exe_len, 0
  br i1 %exe_ok, label %build_cmd, label %report_fail
build_cmd:
  %c1 = call i32 @wstr_copy(ptr %cmdline, i32 360, ptr @s_quote)
  %c2 = call i32 @wstr_append(ptr %cmdline, i32 360, ptr %exe)
  %c3 = call i32 @wstr_append(ptr %cmdline, i32 360, ptr @s_quote_sp)
  %td_b = icmp ne i32 %target_dark, 0
  %arg = select i1 %td_b, ptr @s_helper_dark, ptr @s_helper_light
  %c4 = call i32 @wstr_append(ptr %cmdline, i32 360, ptr %arg)

  %z1 = call ptr @memset(ptr %si, i32 0, i64 104)
  %z2 = call ptr @memset(ptr %pi, i32 0, i64 24)
  store i32 104, ptr %si, align 4
  %si_flags = getelementptr i8, ptr %si, i64 60
  store i32 1, ptr %si_flags, align 4 ; STARTF_USESHOWWINDOW, wShowWindow=0 (SW_HIDE)

  %cp = call i32 @CreateProcessW(ptr null, ptr %cmdline, ptr null, ptr null, i32 0, i32 134217728, ptr null, ptr null, ptr %si, ptr %pi) ; CREATE_NO_WINDOW
  %cp_ok = icmp ne i32 %cp, 0
  br i1 %cp_ok, label %wait_proc, label %report_fail
wait_proc:
  %hproc = load ptr, ptr %pi, align 8
  %hthr_p = getelementptr i8, ptr %pi, i64 8
  %hthr = load ptr, ptr %hthr_p, align 8
  %wr = call i32 @WaitForSingleObject(ptr %hproc, i32 15000)
  store i32 1, ptr %ec, align 4
  %w_ok = icmp eq i32 %wr, 0
  br i1 %w_ok, label %read_ec, label %close_proc
read_ec:
  %gec = call i32 @GetExitCodeProcess(ptr %hproc, ptr %ec)
  br label %close_proc
close_proc:
  %cl1 = call i32 @CloseHandle(ptr %hthr)
  %cl2 = call i32 @CloseHandle(ptr %hproc)
  %code = load i32, ptr %ec, align 4
  %succ = icmp eq i32 %code, 0
  %ok_flag = zext i1 %succ to i32
  call void @app_post_wake(i32 4, i32 %ok_flag, i32 %target_dark, i32 0) ; WAKE_THEME_TOGGLED
  br label %wait_loop
report_fail:
  call void @app_post_wake(i32 4, i32 0, i32 %target_dark, i32 0)
  br label %wait_loop
}

define dso_local void @theme_start_workers() minsize optsize {
  call void @InitializeCriticalSection(ptr @g_theme_cs)
  call void @InitializeConditionVariable(ptr @g_theme_cv)
  %t1 = call ptr @CreateThread(ptr null, i64 0, ptr @theme_watch_thread, ptr null, i32 0, ptr null)
  %ok1 = icmp ne ptr %t1, null
  br i1 %ok1, label %cl1, label %sp2
cl1:
  %c1 = call i32 @CloseHandle(ptr %t1)
  br label %sp2
sp2:
  %t2 = call ptr @CreateThread(ptr null, i64 0, ptr @theme_toggle_thread, ptr null, i32 0, ptr null)
  %ok2 = icmp ne ptr %t2, null
  br i1 %ok2, label %cl2, label %done
cl2:
  store i32 1, ptr @g_theme_toggle_ready, align 4
  %c2 = call i32 @CloseHandle(ptr %t2)
  br label %done
done:
  ret void
}

define dso_local void @theme_request_toggle() minsize optsize {
entry:
  %ready = load i32, ptr @g_theme_toggle_ready, align 4
  %ok = icmp ne i32 %ready, 0
  br i1 %ok, label %signal, label %fail_no_worker
signal:
  call void @EnterCriticalSection(ptr @g_theme_cs)
  store i32 1, ptr @g_theme_toggle_req, align 4
  call void @LeaveCriticalSection(ptr @g_theme_cs)
  call void @WakeConditionVariable(ptr @g_theme_cv)
  ret void
fail_no_worker:
  call void @app_post_wake(i32 4, i32 0, i32 0, i32 0) ; WAKE_THEME_TOGGLED failed
  ret void
}

; ============================================================================
; Global Mouse Watcher (WH_MOUSE_LL hook + polling fallback)
; ============================================================================

%struct.ClickEvent = type { i64, i32, i32 } ; click_id, x, y

@g_mouse_cs = private global [40 x i8] zeroinitializer, align 8
@g_mouse_clicks = private global [32 x %struct.ClickEvent] zeroinitializer, align 8
@g_mouse_head = private global i32 0, align 4
@g_mouse_tail = private global i32 0, align 4
@g_mouse_latest_id = private global i64 0, align 8
@g_mouse_watching = private global i32 0, align 4
@g_mouse_hook_ok = private global i32 0, align 4
@g_mouse_hook_done = private global i32 0, align 4
@g_mouse_init_cv = private global [8 x i8] zeroinitializer, align 8
@g_poll_prev = private global [3 x i32] zeroinitializer, align 4

define private i32 @point_in_notification_area(i32 %x, i32 %y) minsize optsize {
entry:
  %cls = alloca [64 x i16], align 2
  %pt = call i64 @mmb_pack_point(i32 %x, i32 %y)
  %w = call ptr @WindowFromPoint(i64 %pt)
  %wnull = icmp eq ptr %w, null
  br i1 %wnull, label %no, label %root
root:
  %r = call ptr @GetAncestor(ptr %w, i32 2) ; GA_ROOT
  %len = call i32 @GetClassNameW(ptr %r, ptr %cls, i32 64)
  %bad = icmp sle i32 %len, 0
  br i1 %bad, label %no, label %chk1
chk1:
  %e1 = call i32 @wstr_eq(ptr %cls, ptr @s_shell_tray)
  %b1 = icmp ne i32 %e1, 0
  br i1 %b1, label %yes, label %chk2
chk2:
  %e2 = call i32 @wstr_eq(ptr %cls, ptr @s_overflow_win)
  %b2 = icmp ne i32 %e2, 0
  br i1 %b2, label %yes, label %chk3
chk3:
  %e3 = call i32 @wstr_eq(ptr %cls, ptr @s_overflow_xaml)
  %b3 = icmp ne i32 %e3, 0
  br i1 %b3, label %yes, label %no
yes:
  ret i32 1
no:
  ret i32 0
}

define private i64 @mouse_hook_proc(i32 %code, i64 %wparam, i64 %lparam) minsize optsize {
entry:
  %neg = icmp slt i32 %code, 0
  br i1 %neg, label %chain, label %dispatch
dispatch:
  %msg = trunc i64 %wparam to i32
  %is_wheel = icmp eq i32 %msg, 522 ; WM_MOUSEWHEEL
  br i1 %is_wheel, label %on_wheel, label %chk_click
on_wheel:
  %ms = inttoptr i64 %lparam to ptr
  %xp = getelementptr i8, ptr %ms, i64 0
  %yp = getelementptr i8, ptr %ms, i64 4
  %dp = getelementptr i8, ptr %ms, i64 8
  %x = load i32, ptr %xp, align 4
  %y = load i32, ptr %yp, align 4
  %mdata = load i32, ptr %dp, align 4
  %hi = lshr i32 %mdata, 16
  %hi16 = trunc i32 %hi to i16
  %delta = sext i16 %hi16 to i32
  %nz = icmp ne i32 %delta, 0
  br i1 %nz, label %chk_area, label %chain
chk_area:
  %in_na = call i32 @point_in_notification_area(i32 %x, i32 %y)
  %in_b = icmp ne i32 %in_na, 0
  br i1 %in_b, label %post_wheel, label %chain
post_wheel:
  call void @app_post_wake(i32 2, i32 %x, i32 %y, i32 %delta) ; WAKE_TRAY_WHEEL
  br label %chain
chk_click:
  %c1 = icmp eq i32 %msg, 513 ; WM_LBUTTONDOWN
  %c2 = icmp eq i32 %msg, 516 ; WM_RBUTTONDOWN
  %c3 = icmp eq i32 %msg, 519 ; WM_MBUTTONDOWN
  %c12 = or i1 %c1, %c2
  %is_clk = or i1 %c12, %c3
  br i1 %is_clk, label %on_click, label %chain
on_click:
  %ms2 = inttoptr i64 %lparam to ptr
  %cx = load i32, ptr %ms2, align 4
  %cyp = getelementptr i8, ptr %ms2, i64 4
  %cy = load i32, ptr %cyp, align 4
  call void @EnterCriticalSection(ptr @g_mouse_cs)
  %old_id = load i64, ptr @g_mouse_latest_id, align 8
  %new_id = add i64 %old_id, 1
  store i64 %new_id, ptr @g_mouse_latest_id, align 8
  %watch = load i32, ptr @g_mouse_watching, align 4
  %is_w = icmp ne i32 %watch, 0
  br i1 %is_w, label %enqueue, label %unlock_only
enqueue:
  %tail = load i32, ptr @g_mouse_tail, align 4
  %next_tail0 = add i32 %tail, 1
  %next_tail = and i32 %next_tail0, 31
  %head = load i32, ptr @g_mouse_head, align 4
  %full = icmp eq i32 %next_tail, %head
  br i1 %full, label %unlock_only, label %push_ev
push_ev:
  %tidx = zext i32 %tail to i64
  %ep0 = getelementptr [32 x %struct.ClickEvent], ptr @g_mouse_clicks, i64 0, i64 %tidx, i32 0
  %ep1 = getelementptr [32 x %struct.ClickEvent], ptr @g_mouse_clicks, i64 0, i64 %tidx, i32 1
  %ep2 = getelementptr [32 x %struct.ClickEvent], ptr @g_mouse_clicks, i64 0, i64 %tidx, i32 2
  store i64 %new_id, ptr %ep0, align 8
  store i32 %cx, ptr %ep1, align 4
  store i32 %cy, ptr %ep2, align 4
  store i32 %next_tail, ptr @g_mouse_tail, align 4
  call void @LeaveCriticalSection(ptr @g_mouse_cs)
  call void @app_post_wake(i32 1, i32 0, i32 0, i32 0) ; WAKE_OUTSIDE_CLICK
  br label %chain
unlock_only:
  call void @LeaveCriticalSection(ptr @g_mouse_cs)
  br label %chain
chain:
  %res = call i64 @CallNextHookEx(ptr null, i32 %code, i64 %wparam, i64 %lparam)
  ret i64 %res
}

define private i32 @mouse_hook_thread(ptr %unused) minsize optsize {
entry:
  %msg = alloca [48 x i8], align 8
  %mod = call ptr @GetModuleHandleW(ptr null)
  %hk = call ptr @SetWindowsHookExW(i32 14, ptr @mouse_hook_proc, ptr %mod, i32 0) ; WH_MOUSE_LL=14
  %ok = icmp ne ptr %hk, null
  %ok_i = zext i1 %ok to i32
  call void @EnterCriticalSection(ptr @g_mouse_cs)
  store atomic i32 %ok_i, ptr @g_mouse_hook_ok release, align 4
  store atomic i32 1, ptr @g_mouse_hook_done release, align 4
  call void @WakeConditionVariable(ptr @g_mouse_init_cv)
  call void @LeaveCriticalSection(ptr @g_mouse_cs)
  br i1 %ok, label %mloop, label %done
mloop:
  %r = call i32 @GetMessageW(ptr %msg, ptr null, i32 0, i32 0)
  %more = icmp sgt i32 %r, 0
  br i1 %more, label %mloop, label %unhook
unhook:
  %u = call i32 @UnhookWindowsHookEx(ptr %hk)
  br label %done
done:
  ret i32 0
}

define dso_local void @mouse_watcher_init() minsize optsize {
entry:
  call void @InitializeCriticalSection(ptr @g_mouse_cs)
  call void @InitializeConditionVariable(ptr @g_mouse_init_cv)
  %t = call ptr @CreateThread(ptr null, i64 0, ptr @mouse_hook_thread, ptr null, i32 0, ptr null)
  %ok = icmp ne ptr %t, null
  br i1 %ok, label %wait_init, label %done
wait_init:
  %cl = call i32 @CloseHandle(ptr %t)
  %start_ms = call i64 @GetTickCount64()
  call void @EnterCriticalSection(ptr @g_mouse_cs)
  br label %wait_loop
wait_loop:
  %done_v = load atomic i32, ptr @g_mouse_hook_done acquire, align 4
  %is_done = icmp ne i32 %done_v, 0
  br i1 %is_done, label %unlock, label %check_time
check_time:
  %now_ms = call i64 @GetTickCount64()
  %elapsed = sub i64 %now_ms, %start_ms
  %expired = icmp uge i64 %elapsed, 500
  br i1 %expired, label %unlock, label %sleep_wait
sleep_wait:
  %rem64 = sub i64 500, %elapsed
  %rem32 = trunc i64 %rem64 to i32
  %sl = call i32 @SleepConditionVariableCS(ptr @g_mouse_init_cv, ptr @g_mouse_cs, i32 %rem32)
  br label %wait_loop
unlock:
  call void @LeaveCriticalSection(ptr @g_mouse_cs)
  br label %done
done:
  ret void
}

define dso_local i32 @mouse_watcher_needs_polling() minsize optsize {
  %ok = load atomic i32, ptr @g_mouse_hook_ok acquire, align 4
  %need = icmp eq i32 %ok, 0
  %r = zext i1 %need to i32
  ret i32 %r
}

define dso_local void @mouse_watcher_set_watching(i32 %watching) minsize optsize {
  call void @EnterCriticalSection(ptr @g_mouse_cs)
  store i32 %watching, ptr @g_mouse_watching, align 4
  ; Drain queued clicks
  store i32 0, ptr @g_mouse_head, align 4
  store i32 0, ptr @g_mouse_tail, align 4
  call void @LeaveCriticalSection(ptr @g_mouse_cs)
  ; Refresh polling prev states
  %k0 = call i16 @GetAsyncKeyState(i32 1) ; VK_LBUTTON
  %k1 = call i16 @GetAsyncKeyState(i32 2) ; VK_RBUTTON
  %k2 = call i16 @GetAsyncKeyState(i32 4) ; VK_MBUTTON
  %p0 = icmp slt i16 %k0, 0
  %p1 = icmp slt i16 %k1, 0
  %p2 = icmp slt i16 %k2, 0
  %i0 = zext i1 %p0 to i32
  %i1 = zext i1 %p1 to i32
  %i2 = zext i1 %p2 to i32
  store i32 %i0, ptr @g_poll_prev, align 4
  %gp1 = getelementptr [3 x i32], ptr @g_poll_prev, i64 0, i64 1
  %gp2 = getelementptr [3 x i32], ptr @g_poll_prev, i64 0, i64 2
  store i32 %i1, ptr %gp1, align 4
  store i32 %i2, ptr %gp2, align 4
  ret void
}

define dso_local i64 @mouse_watcher_latest_click_id() minsize optsize {
  call void @EnterCriticalSection(ptr @g_mouse_cs)
  %id = load i64, ptr @g_mouse_latest_id, align 8
  call void @LeaveCriticalSection(ptr @g_mouse_cs)
  ret i64 %id
}

; Pops next click into (out_id, out_x, out_y). Returns 1 if an event was returned, 0 otherwise.
define dso_local i32 @mouse_watcher_try_recv(ptr %out_id, ptr %out_x, ptr %out_y) minsize optsize {
entry:
  %vks = alloca [3 x i32], align 4
  %pt = alloca %struct.Point, align 4
  %hk_ok = load atomic i32, ptr @g_mouse_hook_ok acquire, align 4
  %use_hook = icmp ne i32 %hk_ok, 0
  br i1 %use_hook, label %hook_pop, label %poll_sample
hook_pop:
  call void @EnterCriticalSection(ptr @g_mouse_cs)
  %head = load i32, ptr @g_mouse_head, align 4
  %tail = load i32, ptr @g_mouse_tail, align 4
  %empty = icmp eq i32 %head, %tail
  br i1 %empty, label %hook_empty, label %hook_take
hook_empty:
  call void @LeaveCriticalSection(ptr @g_mouse_cs)
  ret i32 0
hook_take:
  %hidx = zext i32 %head to i64
  %ep0 = getelementptr [32 x %struct.ClickEvent], ptr @g_mouse_clicks, i64 0, i64 %hidx, i32 0
  %ep1 = getelementptr [32 x %struct.ClickEvent], ptr @g_mouse_clicks, i64 0, i64 %hidx, i32 1
  %ep2 = getelementptr [32 x %struct.ClickEvent], ptr @g_mouse_clicks, i64 0, i64 %hidx, i32 2
  %id = load i64, ptr %ep0, align 8
  %x = load i32, ptr %ep1, align 4
  %y = load i32, ptr %ep2, align 4
  %nh0 = add i32 %head, 1
  %nh = and i32 %nh0, 31
  store i32 %nh, ptr @g_mouse_head, align 4
  call void @LeaveCriticalSection(ptr @g_mouse_cs)
  store i64 %id, ptr %out_id, align 8
  store i32 %x, ptr %out_x, align 4
  store i32 %y, ptr %out_y, align 4
  ret i32 1
poll_sample:
  store i32 1, ptr %vks, align 4
  %vk1 = getelementptr [3 x i32], ptr %vks, i64 0, i64 1
  %vk2 = getelementptr [3 x i32], ptr %vks, i64 0, i64 2
  store i32 2, ptr %vk1, align 4
  store i32 4, ptr %vk2, align 4
  br label %ploop
ploop:
  %pi = phi i32 [ 0, %poll_sample ], [ %pi1, %pnext ]
  %pidx = zext i32 %pi to i64
  %vkp = getelementptr [3 x i32], ptr %vks, i64 0, i64 %pidx
  %vk = load i32, ptr %vkp, align 4
  %ks = call i16 @GetAsyncKeyState(i32 %vk)
  %down = icmp slt i16 %ks, 0
  %bit0 = and i16 %ks, 1
  %edge_bit = icmp ne i16 %bit0, 0
  %pp = getelementptr [3 x i32], ptr @g_poll_prev, i64 0, i64 %pidx
  %was = load i32, ptr %pp, align 4
  %was_b = icmp ne i32 %was, 0
  %not_was = xor i1 %was_b, true
  %rising = and i1 %down, %not_was
  %clicked = or i1 %rising, %edge_bit
  %down_i = zext i1 %down to i32
  store i32 %down_i, ptr %pp, align 4
  br i1 %clicked, label %got_poll, label %pnext
got_poll:
  %okpt = call i32 @GetCursorPos(ptr %pt)
  %ptok = icmp ne i32 %okpt, 0
  br i1 %ptok, label %emit_poll, label %pnext
emit_poll:
  %old = load i64, ptr @g_mouse_latest_id, align 8
  %nid = add i64 %old, 1
  store i64 %nid, ptr @g_mouse_latest_id, align 8
  %px = load i32, ptr %pt, align 4
  %pyp = getelementptr %struct.Point, ptr %pt, i64 0, i32 1
  %py = load i32, ptr %pyp, align 4
  store i64 %nid, ptr %out_id, align 8
  store i32 %px, ptr %out_x, align 4
  store i32 %py, ptr %out_y, align 4
  ret i32 1
pnext:
  %pi1 = add i32 %pi, 1
  %pmore = icmp slt i32 %pi1, 3
  br i1 %pmore, label %ploop, label %poll_none
poll_none:
  ret i32 0
}
