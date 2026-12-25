; monitors.ll -- Monitor discovery & brightness control (QueryDisplayConfig,
; pure COM WMI, DDC/CI via dxva2.dll) and background monitor worker thread.

; ============================================================================
; Shared types (must match lml/core / state_layout.ll)
; ============================================================================

; 0: id[160], 1: name[128], 2: pnp_id[160], 3: wmi_path[256]
; 4: h_phys(ptr), 5: min_raw(i32), 6: max_raw(i32), 7: brightness(i32), 8: kind(0=DDC,1=WMI)
%struct.HwMonitor = type { [160 x i16], [128 x i16], [160 x i16], [256 x i16], ptr, i32, i32, i32, i32 }
%struct.BrightnessUpdate = type { i64, [160 x i16], i32 }
%struct.ApplyOutcome = type { i64, [160 x i16], i32, i32, i32, i32 }
%struct.SnapshotItem = type { [160 x i16], [128 x i16], i32 }

; Event returned from monitor worker to UI thread (heap-allocated, caller frees via mmb_free)
; 0: kind (1=Started, 2=Refreshed, 3=Applied)
; 1: request_id
; 2: generation
; 3: has_apply_report
; 4: apply_count
; 5: apply_outcomes[16]
; 6: refresh_ok
; 7: snap_count
; 8: snaps[16]
; 9: warning_count
; 10: error_msg[160]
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

; Command queued to monitor worker (heap-allocated)
; 0: kind (1=Refresh, 2=Apply, 3=ApplyThenRefresh, 4=Stop)
; 1: request_id
; 2: count
; 3: updates[16]
%struct.MonitorCmd = type { i32, i64, i32, [16 x %struct.BrightnessUpdate] }

; Worker instance (heap-allocated so abandoned workers remain memory-safe)
%struct.MonitorWorker = type {
    [40 x i8],   ; 0: CRITICAL_SECTION
    [8 x i8],    ; 1: CONDITION_VARIABLE
    i32,         ; 2: abandoned
    i32,         ; 3: shutdown
    i32,         ; 4: cmd_head
    i32,         ; 5: cmd_tail
    [16 x ptr],  ; 6: cmd_queue
    i32,         ; 7: ev_head
    i32,         ; 8: ev_tail
    [32 x ptr]   ; 9: ev_queue
}

; Active display paths table (heap-allocated)
%struct.ActivePathEntry = type { [48 x i16], [160 x i16] } ; gdi_norm, pnp_norm
%struct.ActivePaths = type { i32, i32, [32 x %struct.ActivePathEntry] } ; count, complete, entries

; EnumDisplayMonitors collector
%struct.HmonList = type { i32, [16 x ptr] }

; DDC physical monitor probe item (heap-allocated array[16])
%struct.DdcProbe = type {
    ptr,          ; 0: hmonitor
    [48 x i16],   ; 1: gdi_raw
    [48 x i16],   ; 2: gdi_norm
    i32,          ; 3: phys_index
    ptr,          ; 4: h_phys
    [128 x i16],  ; 5: desc
    ptr,          ; 6: active_paths ptr
    i32,          ; 7: status (0=unsupported, 1=ok, -1=warning)
    %struct.HwMonitor ; 8: result monitor
}

; Parallel apply job item
%struct.ApplyJob = type {
    ptr,          ; 0: HwMonitor*
    i32,          ; 1: requested
    i32,          ; 2: prev_brightness
    i32           ; 3: ok
}

; WMI scratch lists (heap-allocated during discovery)
%struct.WmiBrightRow = type { [160 x i16], i32 } ; instance_name, current_brightness
%struct.WmiStrPair = type { [160 x i16], [256 x i16] } ; key, val
%struct.WmiScratch = type {
    i32, [16 x %struct.WmiBrightRow], ; 0,1: brightness rows
    i32, [16 x %struct.WmiStrPair],   ; 2,3: method paths (inst -> __PATH)
    i32, [16 x %struct.WmiStrPair]    ; 4,5: friendly names (inst -> name)
}

; Worker-owned PnP name cache (lazy-allocated per worker -> zero races)
; 0: loaded (i32), 1: count (i32), 2: entries[32]
%struct.PnpNameCache = type { i32, i32, [32 x %struct.WmiStrPair] }

; Worker-owned state (heap-allocated on worker thread)
%struct.WorkerState = type {
    i32,                  ; 0: count
    i64,                  ; 1: generation
    ptr,                  ; 2: cached IWbemServices* (ROOT\WMI)
    [16 x %struct.HwMonitor], ; 3: monitors
    ptr,                  ; 4: lazy PnpNameCache*
    ptr                   ; 5: cached IWbemClassObject* (WmiSetBrightness in-params schema)
}

; Discovery scratch result (heap-allocated)
%struct.DiscoveryResult = type {
    i32,                  ; 0: count
    i32,                  ; 1: warnings
    i32,                  ; 2: any_succeeded
    [16 x %struct.HwMonitor] ; 3: monitors
}

; ============================================================================
; External declarations (lml/core & Win32 / COM / DXVA2)
; ============================================================================

declare ptr @lml_alloc_zero(i64)
declare void @lml_free(ptr)
declare ptr @memset(ptr, i32, i64)
declare ptr @memcpy(ptr, ptr, i64)
declare i32 @lml_iclamp(i32, i32, i32)
declare i32 @lml_wstr_len(ptr)
declare i32 @lml_wstr_eq(ptr, ptr)
declare i32 @lml_wstr_eq_bmp_icase(ptr, ptr)
declare i16 @lml_wch_upper_ascii(i16)
declare i32 @lml_wstr_copy(ptr, i32, ptr)
declare i32 @lml_wstr_append(ptr, i32, ptr)
declare i32 @lml_wstr_append_ch(ptr, i32, i16)
declare i32 @wstr_append_u32(ptr, i32, i32)
declare void @wstr_normalize_pnp(ptr)
declare void @lml_wstr_trim_inplace(ptr)

; Defined in tray_main.ll (stubbed in test_runner.ll)
declare void @app_post_wake(i32, i32, i32, i32)

declare dllimport i32 @GetLastError()
declare dllimport ptr @CreateThread(ptr, i64, ptr, ptr, i32, ptr)
declare dllimport i32 @WaitForSingleObject(ptr, i32)
declare dllimport i32 @CloseHandle(ptr)
declare dllimport void @InitializeCriticalSection(ptr)
declare dllimport void @DeleteCriticalSection(ptr)
declare dllimport void @EnterCriticalSection(ptr)
declare dllimport void @LeaveCriticalSection(ptr)
declare dllimport void @InitializeConditionVariable(ptr)
declare dllimport void @WakeConditionVariable(ptr)
declare dllimport i32 @SleepConditionVariableCS(ptr, ptr, i32)

declare dllimport i32 @EnumDisplayMonitors(ptr, ptr, ptr, i64)
declare dllimport i32 @GetMonitorInfoW(ptr, ptr)
declare dllimport i32 @GetDisplayConfigBufferSizes(i32, ptr, ptr)
declare dllimport i32 @QueryDisplayConfig(i32, ptr, ptr, ptr, ptr, ptr)
declare dllimport i32 @DisplayConfigGetDeviceInfo(ptr)

declare dllimport i32 @GetNumberOfPhysicalMonitorsFromHMONITOR(ptr, ptr)
declare dllimport i32 @GetPhysicalMonitorsFromHMONITOR(ptr, i32, ptr)
declare dllimport i32 @DestroyPhysicalMonitors(i32, ptr)
declare dllimport i32 @GetMonitorBrightness(ptr, ptr, ptr, ptr)
declare dllimport i32 @SetMonitorBrightness(ptr, i32)
declare dllimport i32 @GetMonitorCapabilities(ptr, ptr, ptr)

declare dllimport i32 @CoInitializeEx(ptr, i32)
declare dllimport void @CoUninitialize()
declare dllimport i32 @CoCreateInstance(ptr, ptr, i32, ptr, ptr)
declare dllimport i32 @CoSetProxyBlanket(ptr, i32, i32, ptr, i32, i32, ptr, i32)
declare dllimport ptr @SysAllocString(ptr)
declare dllimport void @SysFreeString(ptr)
declare dllimport void @VariantInit(ptr)
declare dllimport i32 @VariantClear(ptr)
declare dllimport i32 @SafeArrayGetLBound(ptr, i32, ptr)
declare dllimport i32 @SafeArrayGetUBound(ptr, i32, ptr)
declare dllimport i32 @SafeArrayAccessData(ptr, ptr)
declare dllimport i32 @SafeArrayUnaccessData(ptr)

; ============================================================================
; Constants, GUIDs, and BSS caches
; ============================================================================

; CLSID_WbemLocator = {4590F811-1D3A-11D0-891F-00AA004B2E24}
@CLSID_WbemLocator = private unnamed_addr constant [16 x i8] [
    i8 17, i8 -8, i8 -112, i8 69,
    i8 58, i8 29, i8 -48, i8 17,
    i8 -119, i8 31, i8 0, i8 -86,
    i8 0, i8 75, i8 46, i8 36
], align 4

; IID_IWbemLocator = {DC12A687-737F-11CF-884D-00AA004B2E24}
@IID_IWbemLocator = private unnamed_addr constant [16 x i8] [
    i8 -121, i8 -90, i8 18, i8 -36,
    i8 127, i8 115, i8 -49, i8 17,
    i8 -120, i8 77, i8 0, i8 -86,
    i8 0, i8 75, i8 46, i8 36
], align 4

@w_display_hash = private unnamed_addr constant [9 x i16] [i16 68, i16 73, i16 83, i16 80, i16 76, i16 65, i16 89, i16 35, i16 0], align 2 ; "DISPLAY#"
@w_display_bs = private unnamed_addr constant [9 x i16] [i16 68, i16 73, i16 83, i16 80, i16 76, i16 65, i16 89, i16 92, i16 0], align 2 ; "DISPLAY\"
@w_unknown_disp = private unnamed_addr constant [16 x i16] [i16 85, i16 78, i16 75, i16 78, i16 79, i16 87, i16 78, i16 45, i16 68, i16 73, i16 83, i16 80, i16 76, i16 65, i16 89, i16 0], align 2 ; "UNKNOWN-DISPLAY"
@w_integ_mon = private unnamed_addr constant [19 x i16] [i16 73, i16 110, i16 116, i16 101, i16 103, i16 114, i16 97, i16 116, i16 101, i16 100, i16 32, i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 0], align 2 ; "Integrated Monitor"
@w_wmi_pref = private unnamed_addr constant [5 x i16] [i16 119, i16 109, i16 105, i16 58, i16 0], align 2 ; "wmi:"
@w_ddc_pref = private unnamed_addr constant [5 x i16] [i16 100, i16 100, i16 99, i16 58, i16 0], align 2 ; "ddc:"
@w_ddc_clone_pref = private unnamed_addr constant [11 x i16] [i16 100, i16 100, i16 99, i16 45, i16 99, i16 108, i16 111, i16 110, i16 101, i16 58, i16 0], align 2 ; "ddc-clone:"
@w_ddc_gdi_pref = private unnamed_addr constant [9 x i16] [i16 100, i16 100, i16 99, i16 45, i16 103, i16 100, i16 105, i16 58, i16 0], align 2 ; "ddc-gdi:"
@w_ddc_hmon_pref = private unnamed_addr constant [14 x i16] [i16 100, i16 100, i16 99, i16 45, i16 104, i16 109, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 58, i16 0], align 2 ; "ddc-hmonitor:"

@w_root_wmi = private unnamed_addr constant [9 x i16] [i16 82, i16 79, i16 79, i16 84, i16 92, i16 87, i16 77, i16 73, i16 0], align 2 ; "ROOT\WMI"
@w_root_cimv2 = private unnamed_addr constant [11 x i16] [i16 82, i16 79, i16 79, i16 84, i16 92, i16 67, i16 73, i16 77, i16 86, i16 50, i16 0], align 2 ; "ROOT\CIMV2"
@w_wql = private unnamed_addr constant [4 x i16] [i16 87, i16 81, i16 76, i16 0], align 2 ; "WQL"

@w_q_bright = private unnamed_addr constant [93 x i16] [
    i16 83, i16 69, i16 76, i16 69, i16 67, i16 84, i16 32,
    i16 73, i16 110, i16 115, i16 116, i16 97, i16 110, i16 99, i16 101, i16 78, i16 97, i16 109, i16 101, i16 44, i16 32,
    i16 65, i16 99, i16 116, i16 105, i16 118, i16 101, i16 44, i16 32,
    i16 67, i16 117, i16 114, i16 114, i16 101, i16 110, i16 116, i16 66, i16 114, i16 105, i16 103, i16 104, i16 116, i16 110, i16 101, i16 115, i16 115, i16 32,
    i16 70, i16 82, i16 79, i16 77, i16 32,
    i16 87, i16 109, i16 105, i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 66, i16 114, i16 105, i16 103, i16 104, i16 116, i16 110, i16 101, i16 115, i16 115, i16 32,
    i16 87, i16 72, i16 69, i16 82, i16 69, i16 32,
    i16 65, i16 99, i16 116, i16 105, i16 118, i16 101, i16 32, i16 61, i16 32, i16 84, i16 82, i16 85, i16 69, i16 0
], align 2

@w_q_methods = private unnamed_addr constant [89 x i16] [
    i16 83, i16 69, i16 76, i16 69, i16 67, i16 84, i16 32,
    i16 73, i16 110, i16 115, i16 116, i16 97, i16 110, i16 99, i16 101, i16 78, i16 97, i16 109, i16 101, i16 44, i16 32,
    i16 65, i16 99, i16 116, i16 105, i16 118, i16 101, i16 44, i16 32,
    i16 95, i16 95, i16 80, i16 65, i16 84, i16 72, i16 32,
    i16 70, i16 82, i16 79, i16 77, i16 32,
    i16 87, i16 109, i16 105, i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 66, i16 114, i16 105, i16 103, i16 104, i16 116, i16 110, i16 101, i16 115, i16 115, i16 77, i16 101, i16 116, i16 104, i16 111, i16 100, i16 115, i16 32,
    i16 87, i16 72, i16 69, i16 82, i16 69, i16 32,
    i16 65, i16 99, i16 116, i16 105, i16 118, i16 101, i16 32, i16 61, i16 32, i16 84, i16 82, i16 85, i16 69, i16 0
], align 2

@w_q_id = private unnamed_addr constant [84 x i16] [
    i16 83, i16 69, i16 76, i16 69, i16 67, i16 84, i16 32,
    i16 73, i16 110, i16 115, i16 116, i16 97, i16 110, i16 99, i16 101, i16 78, i16 97, i16 109, i16 101, i16 44, i16 32,
    i16 65, i16 99, i16 116, i16 105, i16 118, i16 101, i16 44, i16 32,
    i16 85, i16 115, i16 101, i16 114, i16 70, i16 114, i16 105, i16 101, i16 110, i16 100, i16 108, i16 121, i16 78, i16 97, i16 109, i16 101, i16 32,
    i16 70, i16 82, i16 79, i16 77, i16 32,
    i16 87, i16 109, i16 105, i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 73, i16 68, i16 32,
    i16 87, i16 72, i16 69, i16 82, i16 69, i16 32,
    i16 65, i16 99, i16 116, i16 105, i16 118, i16 101, i16 32, i16 61, i16 32, i16 84, i16 82, i16 85, i16 69, i16 0
], align 2

@w_q_pnp = private unnamed_addr constant [73 x i16] [
    i16 83, i16 69, i16 76, i16 69, i16 67, i16 84, i16 32,
    i16 78, i16 97, i16 109, i16 101, i16 44, i16 32,
    i16 80, i16 78, i16 80, i16 68, i16 101, i16 118, i16 105, i16 99, i16 101, i16 73, i16 68, i16 32,
    i16 70, i16 82, i16 79, i16 77, i16 32,
    i16 87, i16 105, i16 110, i16 51, i16 50, i16 95, i16 80, i16 110, i16 80, i16 69, i16 110, i16 116, i16 105, i16 116, i16 121, i16 32,
    i16 87, i16 72, i16 69, i16 82, i16 69, i16 32,
    i16 80, i16 78, i16 80, i16 67, i16 108, i16 97, i16 115, i16 115, i16 32, i16 61, i16 32, i16 39, i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 39, i16 0
], align 2

@w_prop_inst = private unnamed_addr constant [13 x i16] [i16 73, i16 110, i16 115, i16 116, i16 97, i16 110, i16 99, i16 101, i16 78, i16 97, i16 109, i16 101, i16 0], align 2
@w_prop_active = private unnamed_addr constant [7 x i16] [i16 65, i16 99, i16 116, i16 105, i16 118, i16 101, i16 0], align 2
@w_prop_curbr = private unnamed_addr constant [18 x i16] [i16 67, i16 117, i16 114, i16 114, i16 101, i16 110, i16 116, i16 66, i16 114, i16 105, i16 103, i16 104, i16 116, i16 110, i16 101, i16 115, i16 115, i16 0], align 2
@w_prop_path = private unnamed_addr constant [7 x i16] [i16 95, i16 95, i16 80, i16 65, i16 84, i16 72, i16 0], align 2
@w_prop_ufn = private unnamed_addr constant [17 x i16] [i16 85, i16 115, i16 101, i16 114, i16 70, i16 114, i16 105, i16 101, i16 110, i16 100, i16 108, i16 121, i16 78, i16 97, i16 109, i16 101, i16 0], align 2
@w_prop_name = private unnamed_addr constant [5 x i16] [i16 78, i16 97, i16 109, i16 101, i16 0], align 2
@w_prop_pnpid = private unnamed_addr constant [12 x i16] [i16 80, i16 78, i16 80, i16 68, i16 101, i16 118, i16 105, i16 99, i16 101, i16 73, i16 68, i16 0], align 2
@w_cls_methods = private unnamed_addr constant [28 x i16] [i16 87, i16 109, i16 105, i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 66, i16 114, i16 105, i16 103, i16 104, i16 116, i16 110, i16 101, i16 115, i16 115, i16 77, i16 101, i16 116, i16 104, i16 111, i16 100, i16 115, i16 0], align 2
@w_meth_setbr = private unnamed_addr constant [17 x i16] [i16 87, i16 109, i16 105, i16 83, i16 101, i16 116, i16 66, i16 114, i16 105, i16 103, i16 104, i16 116, i16 110, i16 101, i16 115, i16 115, i16 0], align 2
@w_arg_timeout = private unnamed_addr constant [8 x i16] [i16 84, i16 105, i16 109, i16 101, i16 111, i16 117, i16 116, i16 0], align 2
@w_arg_bright = private unnamed_addr constant [11 x i16] [i16 66, i16 114, i16 105, i16 103, i16 104, i16 116, i16 110, i16 101, i16 115, i16 115, i16 0], align 2
@w_prop_retval = private unnamed_addr constant [12 x i16] [i16 82, i16 101, i16 116, i16 117, i16 114, i16 110, i16 86, i16 97, i16 108, i16 117, i16 101, i16 0], align 2
@w_err_disc = private unnamed_addr constant [25 x i16] [i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 32, i16 100, i16 105, i16 115, i16 99, i16 111, i16 118, i16 101, i16 114, i16 121, i16 32, i16 102, i16 97, i16 105, i16 108, i16 101, i16 100, i16 0], align 2

; Active monitor worker pointer (UI thread owned)
@g_active_worker = internal global ptr null, align 8

; ============================================================================
; Scaling & PnP/ID helpers (exported for unit tests)
; ============================================================================

define dso_local i32 @mon_raw_to_percent(i32 %value, i32 %min, i32 %max) nounwind {
entry:
  %bad = icmp ule i32 %max, %min
  br i1 %bad, label %ret100, label %calc
ret100:
  ret i32 100
calc:
  %ge = icmp uge i32 %value, %min
  %sub = sub i32 %value, %min
  %diff32 = select i1 %ge, i32 %sub, i32 0
  %range32 = sub i32 %max, %min
  %gt_max = icmp uge i32 %diff32, %range32
  br i1 %gt_max, label %ret100, label %div_calc
div_calc:
  %diff = zext i32 %diff32 to i64
  %range = zext i32 %range32 to i64
  %num0 = mul i64 %diff, 200
  %num = add i64 %num0, %range
  %den = shl i64 %range, 1
  %q = udiv i64 %num, %den
  %q32 = trunc i64 %q to i32
  %res = call i32 @lml_iclamp(i32 %q32, i32 0, i32 100)
  ret i32 %res
}

define dso_local i32 @mon_percent_to_raw(i32 %percent, i32 %min, i32 %max) nounwind {
entry:
  %p = call i32 @lml_iclamp(i32 %percent, i32 0, i32 100)
  %gt = icmp ugt i32 %max, %min
  %range32 = sub i32 %max, %min
  %r32 = select i1 %gt, i32 %range32, i32 0
  %p64 = zext i32 %p to i64
  %r64 = zext i32 %r32 to i64
  %mul = mul i64 %p64, %r64
  %add = add i64 %mul, 50
  %div = udiv i64 %add, 100
  %off = trunc i64 %div to i32
  %res = add i32 %min, %off
  ret i32 %res
}

define internal void @mon_normalize_gdi(ptr %dst, i32 %cap, ptr %src) nounwind {
entry:
  %n = call i32 @lml_wstr_copy(ptr %dst, i32 %cap, ptr %src)
  call void @lml_wstr_trim_inplace(ptr %dst)
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %up ]
  %p = getelementptr i16, ptr %dst, i64 %i
  %c = load i16, ptr %p, align 2
  %end = icmp eq i16 %c, 0
  br i1 %end, label %done, label %up
up:
  %u = call i16 @lml_wch_upper_ascii(i16 %c)
  store i16 %u, ptr %p, align 2
  %next = add i64 %i, 1
  br label %loop
done:
  ret void
}

; Extracts "DISPLAY\<hw>\<inst>" from "\\?\DISPLAY#<hw>#<inst>#{guid}"
define dso_local i32 @mon_pnp_from_device_path(ptr %path, ptr %out_pnp, i32 %cap) nounwind {
entry:
  %hw = alloca [64 x i16], align 2
  %inst = alloca [96 x i16], align 2
  %len = call i32 @lml_wstr_len(ptr %path)
  %too_short = icmp slt i32 %len, 10
  br i1 %too_short, label %fail, label %scan
scan:
  %i = phi i32 [ 0, %entry ], [ %i1, %scan_next ]
  %rem = sub i32 %len, %i
  %enough = icmp sge i32 %rem, 8
  br i1 %enough, label %cmp_loop, label %fail
cmp_loop:
  %k = phi i32 [ 0, %scan ], [ %k1, %cmp_ok ]
  %ik = add i32 %i, %k
  %ik64 = zext i32 %ik to i64
  %k64 = zext i32 %k to i64
  %pc = getelementptr i16, ptr %path, i64 %ik64
  %mc = getelementptr [9 x i16], ptr @w_display_hash, i64 0, i64 %k64
  %c0 = load i16, ptr %pc, align 2
  %cu = call i16 @lml_wch_upper_ascii(i16 %c0)
  %m = load i16, ptr %mc, align 2
  %eq = icmp eq i16 %cu, %m
  br i1 %eq, label %cmp_ok, label %scan_next
cmp_ok:
  %k1 = add i32 %k, 1
  %matched = icmp eq i32 %k1, 8
  br i1 %matched, label %found_marker, label %cmp_loop
scan_next:
  %i1 = add i32 %i, 1
  br label %scan

found_marker:
  %pos0 = add i32 %i, 8
  br label %hw_loop
hw_loop:
  %p1 = phi i32 [ %pos0, %found_marker ], [ %p1_next, %hw_step ]
  %hidx = phi i32 [ 0, %found_marker ], [ %hidx_next, %hw_step ]
  %p1_64 = zext i32 %p1 to i64
  %pp1 = getelementptr i16, ptr %path, i64 %p1_64
  %ch1 = load i16, ptr %pp1, align 2
  %is_z1 = icmp eq i16 %ch1, 0
  %is_h1 = icmp eq i16 %ch1, 35 ; '#'
  %stop1 = or i1 %is_z1, %is_h1
  br i1 %stop1, label %hw_done, label %hw_check
hw_check:
  %can_h = icmp slt i32 %hidx, 63
  br i1 %can_h, label %hw_wr, label %hw_step
hw_wr:
  %h64 = zext i32 %hidx to i64
  %hp = getelementptr [64 x i16], ptr %hw, i64 0, i64 %h64
  store i16 %ch1, ptr %hp, align 2
  %hidx_inc = add i32 %hidx, 1
  br label %hw_step
hw_step:
  %hidx_next = phi i32 [ %hidx_inc, %hw_wr ], [ %hidx, %hw_check ]
  %p1_next = add i32 %p1, 1
  br label %hw_loop

hw_done:
  %hend64 = zext i32 %hidx to i64
  %hnp = getelementptr [64 x i16], ptr %hw, i64 0, i64 %hend64
  store i16 0, ptr %hnp, align 2
  ; Must have stopped at '#' to have an instance_id
  br i1 %is_h1, label %inst_init, label %fail

inst_init:
  %pos1 = add i32 %p1, 1
  br label %inst_loop
inst_loop:
  %p2 = phi i32 [ %pos1, %inst_init ], [ %p2_next, %inst_step ]
  %jidx = phi i32 [ 0, %inst_init ], [ %jidx_next, %inst_step ]
  %p2_64 = zext i32 %p2 to i64
  %pp2 = getelementptr i16, ptr %path, i64 %p2_64
  %ch2 = load i16, ptr %pp2, align 2
  %is_z2 = icmp eq i16 %ch2, 0
  %is_h2 = icmp eq i16 %ch2, 35 ; '#'
  %stop2 = or i1 %is_z2, %is_h2
  br i1 %stop2, label %inst_done, label %inst_check
inst_check:
  %can_j = icmp slt i32 %jidx, 95
  br i1 %can_j, label %inst_wr, label %inst_step
inst_wr:
  %j64 = zext i32 %jidx to i64
  %jp = getelementptr [96 x i16], ptr %inst, i64 0, i64 %j64
  store i16 %ch2, ptr %jp, align 2
  %jidx_inc = add i32 %jidx, 1
  br label %inst_step
inst_step:
  %jidx_next = phi i32 [ %jidx_inc, %inst_wr ], [ %jidx, %inst_check ]
  %p2_next = add i32 %p2, 1
  br label %inst_loop

inst_done:
  %jend64 = zext i32 %jidx to i64
  %jnp = getelementptr [96 x i16], ptr %inst, i64 0, i64 %jend64
  store i16 0, ptr %jnp, align 2
  call void @lml_wstr_trim_inplace(ptr %hw)
  call void @lml_wstr_trim_inplace(ptr %inst)
  %hlen = call i32 @lml_wstr_len(ptr %hw)
  %jlen = call i32 @lml_wstr_len(ptr %inst)
  %h_ok = icmp sgt i32 %hlen, 0
  %j_ok = icmp sgt i32 %jlen, 0
  %both = and i1 %h_ok, %j_ok
  br i1 %both, label %build, label %fail

build:
  %c1 = call i32 @lml_wstr_copy(ptr %out_pnp, i32 %cap, ptr @w_display_bs)
  %c2 = call i32 @lml_wstr_append(ptr %out_pnp, i32 %cap, ptr %hw)
  %c3 = call i32 @lml_wstr_append_ch(ptr %out_pnp, i32 %cap, i16 92) ; '\'
  %c4 = call i32 @lml_wstr_append(ptr %out_pnp, i32 %cap, ptr %inst)
  call void @wstr_normalize_pnp(ptr %out_pnp)
  ret i32 1

fail:
  ret i32 0
}

; Strips trailing "_<digits>" from WMI InstanceName and normalizes PnP ID.
define dso_local i32 @mon_wmi_instance_to_pnp(ptr %inst, ptr %out_pnp, i32 %cap) nounwind {
entry:
  %len = call i32 @lml_wstr_copy(ptr %out_pnp, i32 %cap, ptr %inst)
  %empty = icmp sle i32 %len, 0
  br i1 %empty, label %fail, label %find_us
find_us:
  %i = phi i32 [ %len, %entry ], [ %i1, %find_us_next ]
  %i1 = sub i32 %i, 1
  %neg = icmp slt i32 %i1, 0
  br i1 %neg, label %norm, label %check_us
check_us:
  %idx64 = zext i32 %i1 to i64
  %p = getelementptr i16, ptr %out_pnp, i64 %idx64
  %ch = load i16, ptr %p, align 2
  %is_us = icmp eq i16 %ch, 95 ; '_'
  br i1 %is_us, label %check_digits_init, label %find_us_next
find_us_next:
  br label %find_us

check_digits_init:
  %start = add i32 %i1, 1
  %has_suf = icmp slt i32 %start, %len
  br i1 %has_suf, label %dig_loop, label %norm
dig_loop:
  %d = phi i32 [ %start, %check_digits_init ], [ %d1, %dig_ok ]
  %d64 = zext i32 %d to i64
  %dp = getelementptr i16, ptr %out_pnp, i64 %d64
  %dc = load i16, ptr %dp, align 2
  %ge0 = icmp uge i16 %dc, 48
  %le9 = icmp ule i16 %dc, 57
  %is_d = and i1 %ge0, %le9
  br i1 %is_d, label %dig_ok, label %norm
dig_ok:
  %d1 = add i32 %d, 1
  %done_d = icmp sge i32 %d1, %len
  br i1 %done_d, label %strip_us, label %dig_loop

strip_us:
  %u64 = zext i32 %i1 to i64
  %up = getelementptr i16, ptr %out_pnp, i64 %u64
  store i16 0, ptr %up, align 2
  br label %norm

norm:
  %nlen = call i32 @lml_wstr_len(ptr %out_pnp)
  %ok = icmp sgt i32 %nlen, 0
  br i1 %ok, label %do_norm, label %fail
do_norm:
  call void @wstr_normalize_pnp(ptr %out_pnp)
  ret i32 1
fail:
  ret i32 0
}

; ============================================================================
; QueryDisplayConfig Active Paths
; ============================================================================

define internal void @active_paths_add(ptr %ap, ptr %gdi_norm, ptr %pnp_norm) nounwind {
entry:
  %cntp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 0
  %cnt = load i32, ptr %cntp, align 4
  %empty = icmp sle i32 %cnt, 0
  br i1 %empty, label %insert, label %dedup
dedup:
  %i = phi i32 [ 0, %entry ], [ %i1, %dedup_next ]
  %i64 = zext i32 %i to i64
  %gp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 2, i64 %i64, i32 0, i64 0
  %pp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 2, i64 %i64, i32 1, i64 0
  %g_eq = call i32 @lml_wstr_eq(ptr %gp, ptr %gdi_norm)
  %p_eq = call i32 @lml_wstr_eq(ptr %pp, ptr %pnp_norm)
  %both = and i32 %g_eq, %p_eq
  %dup = icmp ne i32 %both, 0
  br i1 %dup, label %done, label %dedup_next
dedup_next:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %dedup, label %insert
insert:
  %full = icmp sge i32 %cnt, 32
  br i1 %full, label %done, label %store_it
store_it:
  %c64 = zext i32 %cnt to i64
  %dgp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 2, i64 %c64, i32 0, i64 0
  %dpp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 2, i64 %c64, i32 1, i64 0
  %n1 = call i32 @lml_wstr_copy(ptr %dgp, i32 48, ptr %gdi_norm)
  %n2 = call i32 @lml_wstr_copy(ptr %dpp, i32 160, ptr %pnp_norm)
  %cnt1 = add i32 %cnt, 1
  store i32 %cnt1, ptr %cntp, align 4
  br label %done
done:
  ret void
}

define internal i32 @active_paths_query(ptr %ap) nounwind {
entry:
  %path_cnt = alloca i32, align 4
  %mode_cnt = alloca i32, align 4
  %src_info = alloca [84 x i8], align 4
  %tgt_info = alloca [420 x i8], align 4
  %gdi_norm = alloca [48 x i16], align 2
  %pnp_norm = alloca [160 x i16], align 2

  %cntp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 0
  %compp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 1
  store i32 0, ptr %cntp, align 4
  store i32 0, ptr %compp, align 4
  br label %retry

retry:
  %attempt = phi i32 [ 0, %entry ], [ %att1, %retry_next ]
  store i32 0, ptr %path_cnt, align 4
  store i32 0, ptr %mode_cnt, align 4
  %st1 = call i32 @GetDisplayConfigBufferSizes(i32 2, ptr %path_cnt, ptr %mode_cnt) ; QDC_ONLY_ACTIVE_PATHS=2
  %ok1 = icmp eq i32 %st1, 0
  br i1 %ok1, label %alloc_bufs, label %fail

alloc_bufs:
  %pc = load i32, ptr %path_cnt, align 4
  %mc = load i32, ptr %mode_cnt, align 4
  %pc64 = zext i32 %pc to i64
  %mc64 = zext i32 %mc to i64
  %pbytes0 = mul i64 %pc64, 72
  %mbytes0 = mul i64 %mc64, 64
  %palloc = call i64 @mmb_max_i64(i64 %pbytes0, i64 72)
  %malloc = call i64 @mmb_max_i64(i64 %mbytes0, i64 64)
  %paths = call ptr @lml_alloc_zero(i64 %palloc)
  %modes = call ptr @lml_alloc_zero(i64 %malloc)
  %p_ok = icmp ne ptr %paths, null
  %m_ok = icmp ne ptr %modes, null
  %pm_ok = and i1 %p_ok, %m_ok
  br i1 %pm_ok, label %do_qdc, label %alloc_fail

alloc_fail:
  call void @lml_free(ptr %modes)
  call void @lml_free(ptr %paths)
  br label %fail

do_qdc:
  %st2 = call i32 @QueryDisplayConfig(i32 2, ptr %path_cnt, ptr %paths, ptr %mode_cnt, ptr %modes, ptr null)
  call void @lml_free(ptr %modes)
  %insuf = icmp eq i32 %st2, 122 ; ERROR_INSUFFICIENT_BUFFER
  br i1 %insuf, label %retry_free, label %check_st2

retry_free:
  call void @lml_free(ptr %paths)
  br label %retry_next

retry_next:
  %att1 = add i32 %attempt, 1
  %more_att = icmp slt i32 %att1, 3
  br i1 %more_att, label %retry, label %fail

check_st2:
  %ok2 = icmp eq i32 %st2, 0
  br i1 %ok2, label %parse_init, label %fail_free_paths

fail_free_paths:
  call void @lml_free(ptr %paths)
  br label %fail

parse_init:
  store i32 1, ptr %compp, align 4
  %actual_pc = load i32, ptr %path_cnt, align 4
  %no_paths = icmp eq i32 %actual_pc, 0
  br i1 %no_paths, label %parse_done, label %parse_loop

parse_loop:
  %pi = phi i32 [ 0, %parse_init ], [ %pi1, %parse_next ]
  %pi64 = zext i32 %pi to i64
  %poff = mul i64 %pi64, 72
  %pentry = getelementptr i8, ptr %paths, i64 %poff

  ; Read sourceInfo.adapterId@0 (8B), sourceInfo.id@8 (4B)
  %s_adap = load i64, ptr %pentry, align 4
  %s_idp = getelementptr i8, ptr %pentry, i64 8
  %s_id = load i32, ptr %s_idp, align 4

  ; Fill DISPLAYCONFIG_SOURCE_DEVICE_NAME (84B)
  %z1 = call ptr @memset(ptr %src_info, i32 0, i64 84)
  store i32 1, ptr %src_info, align 4 ; GET_SOURCE_NAME = 1
  %sszp = getelementptr i8, ptr %src_info, i64 4
  store i32 84, ptr %sszp, align 4
  %sadap_p = getelementptr i8, ptr %src_info, i64 8
  store i64 %s_adap, ptr %sadap_p, align 4
  %sid_p = getelementptr i8, ptr %src_info, i64 16
  store i32 %s_id, ptr %sid_p, align 4

  %rs = call i32 @DisplayConfigGetDeviceInfo(ptr %src_info)
  %rs_ok = icmp eq i32 %rs, 0
  br i1 %rs_ok, label %query_target, label %mark_incomplete

query_target:
  %gdi_raw = getelementptr i8, ptr %src_info, i64 20
  %glen = call i32 @lml_wstr_len(ptr %gdi_raw)
  %gok = icmp sgt i32 %glen, 0
  br i1 %gok, label %do_target, label %mark_incomplete

do_target:
  ; Read targetInfo.adapterId@20 (8B, align 4), targetInfo.id@28 (4B)
  %t_adapp = getelementptr i8, ptr %pentry, i64 20
  %t_adap = load i64, ptr %t_adapp, align 4
  %t_idp = getelementptr i8, ptr %pentry, i64 28
  %t_id = load i32, ptr %t_idp, align 4

  ; Fill DISPLAYCONFIG_TARGET_DEVICE_NAME (420B)
  %z2 = call ptr @memset(ptr %tgt_info, i32 0, i64 420)
  store i32 2, ptr %tgt_info, align 4 ; GET_TARGET_NAME = 2
  %tszp = getelementptr i8, ptr %tgt_info, i64 4
  store i32 420, ptr %tszp, align 4
  %tadap_p = getelementptr i8, ptr %tgt_info, i64 8
  store i64 %t_adap, ptr %tadap_p, align 4
  %tid_p = getelementptr i8, ptr %tgt_info, i64 16
  store i32 %t_id, ptr %tid_p, align 4

  %rt = call i32 @DisplayConfigGetDeviceInfo(ptr %tgt_info)
  %rt_ok = icmp eq i32 %rt, 0
  br i1 %rt_ok, label %extract_pnp, label %mark_incomplete

extract_pnp:
  %dev_path = getelementptr i8, ptr %tgt_info, i64 164
  %pnp_ok = call i32 @mon_pnp_from_device_path(ptr %dev_path, ptr %pnp_norm, i32 160)
  %p_good = icmp ne i32 %pnp_ok, 0
  br i1 %p_good, label %add_it, label %mark_incomplete

add_it:
  call void @mon_normalize_gdi(ptr %gdi_norm, i32 48, ptr %gdi_raw)
  call void @active_paths_add(ptr %ap, ptr %gdi_norm, ptr %pnp_norm)
  br label %parse_next

mark_incomplete:
  store i32 0, ptr %compp, align 4
  br label %parse_next

parse_next:
  %pi1 = add i32 %pi, 1
  %more = icmp ult i32 %pi1, %actual_pc
  br i1 %more, label %parse_loop, label %parse_done

parse_done:
  call void @lml_free(ptr %paths)
  ret i32 1

fail:
  ret i32 0
}

define internal i64 @mmb_max_i64(i64 %a, i64 %b) nounwind {
  %gt = icmp ugt i64 %a, %b
  %r = select i1 %gt, i64 %a, i64 %b
  ret i64 %r
}

define internal i32 @active_paths_contains_pnp(ptr %ap, ptr %pnp) nounwind {
entry:
  %cntp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 0
  %cnt = load i32, ptr %cntp, align 4
  %empty = icmp sle i32 %cnt, 0
  br i1 %empty, label %no, label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %i64 = zext i32 %i to i64
  %pp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 2, i64 %i64, i32 1, i64 0
  %eq = call i32 @lml_wstr_eq(ptr %pp, ptr %pnp)
  %hit = icmp ne i32 %eq, 0
  br i1 %hit, label %yes, label %next
next:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %loop, label %no
yes:
  ret i32 1
no:
  ret i32 0
}

define internal i32 @wmi_list_contains_pnp(ptr %wmi_mons, i32 %wmi_count, ptr %pnp) nounwind {
entry:
  %empty = icmp sle i32 %wmi_count, 0
  br i1 %empty, label %no, label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %i64 = zext i32 %i to i64
  %pp = getelementptr %struct.HwMonitor, ptr %wmi_mons, i64 %i64, i32 2, i64 0
  %eq = call i32 @lml_wstr_eq(ptr %pp, ptr %pnp)
  %hit = icmp ne i32 %eq, 0
  br i1 %hit, label %yes, label %next
next:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %wmi_count
  br i1 %more, label %loop, label %no
yes:
  ret i32 1
no:
  ret i32 0
}

define internal i32 @active_paths_gdi_covered_by_wmi(ptr %ap, ptr %gdi_norm, ptr %wmi_mons, i32 %wmi_count) nounwind {
entry:
  %cntp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 0
  %cnt = load i32, ptr %cntp, align 4
  %empty = icmp sle i32 %cnt, 0
  br i1 %empty, label %no, label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %seen = phi i32 [ 0, %entry ], [ %seen_next, %next ]
  %i64 = zext i32 %i to i64
  %gp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 2, i64 %i64, i32 0, i64 0
  %eq = call i32 @lml_wstr_eq(ptr %gp, ptr %gdi_norm)
  %match = icmp ne i32 %eq, 0
  br i1 %match, label %check_wmi, label %next
check_wmi:
  %pp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 2, i64 %i64, i32 1, i64 0
  %in_wmi = call i32 @wmi_list_contains_pnp(ptr %wmi_mons, i32 %wmi_count, ptr %pp)
  %cov = icmp ne i32 %in_wmi, 0
  br i1 %cov, label %next, label %no
next:
  %seen_next = phi i32 [ %seen, %loop ], [ 1, %check_wmi ]
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %loop, label %done
done:
  ret i32 %seen_next
no:
  ret i32 0
}

; Joins all PnP IDs matching gdi_norm with '|'. Returns match count.
define internal i32 @active_paths_collect_for_gdi(ptr %ap, ptr %gdi_norm, ptr %out_joined, i32 %cap) nounwind {
entry:
  store i16 0, ptr %out_joined, align 2
  %cntp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 0
  %cnt = load i32, ptr %cntp, align 4
  %empty = icmp sle i32 %cnt, 0
  br i1 %empty, label %done0, label %loop
done0:
  ret i32 0
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %found = phi i32 [ 0, %entry ], [ %found_next, %next ]
  %i64 = zext i32 %i to i64
  %gp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 2, i64 %i64, i32 0, i64 0
  %eq = call i32 @lml_wstr_eq(ptr %gp, ptr %gdi_norm)
  %match = icmp ne i32 %eq, 0
  br i1 %match, label %append_pnp, label %next
append_pnp:
  %has_prev = icmp sgt i32 %found, 0
  br i1 %has_prev, label %add_sep, label %add_val
add_sep:
  %s1 = call i32 @lml_wstr_append_ch(ptr %out_joined, i32 %cap, i16 124) ; '|'
  br label %add_val
add_val:
  %pp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 2, i64 %i64, i32 1, i64 0
  %s2 = call i32 @lml_wstr_append(ptr %out_joined, i32 %cap, ptr %pp)
  %found1 = add i32 %found, 1
  br label %next
next:
  %found_next = phi i32 [ %found, %loop ], [ %found1, %add_val ]
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %loop, label %done
done:
  ret i32 %found_next
}

; ============================================================================
; Pure COM WMI helpers
; ============================================================================

define internal void @com_release(ptr %obj) nounwind {
entry:
  %is_null = icmp eq ptr %obj, null
  br i1 %is_null, label %done, label %rel
rel:
  %vt = load ptr, ptr %obj, align 8
  %slot = getelementptr ptr, ptr %vt, i64 2 ; IUnknown::Release
  %fn = load ptr, ptr %slot, align 8
  %rc = call i32 %fn(ptr %obj)
  br label %done
done:
  ret void
}

define internal i32 @variant_get_bstr(ptr %var, ptr %dst, i32 %cap) nounwind {
entry:
  %vt = load i16, ptr %var, align 2
  %is_bstr = icmp eq i16 %vt, 8 ; VT_BSTR
  br i1 %is_bstr, label %read, label %fail
read:
  %p8 = getelementptr i8, ptr %var, i64 8
  %bstr = load ptr, ptr %p8, align 8
  %is_null = icmp eq ptr %bstr, null
  br i1 %is_null, label %fail, label %copy
copy:
  %n = call i32 @lml_wstr_copy(ptr %dst, i32 %cap, ptr %bstr)
  ret i32 1
fail:
  store i16 0, ptr %dst, align 2
  ret i32 0
}

define internal i32 @variant_get_bool(ptr %var) nounwind {
entry:
  %vt = load i16, ptr %var, align 2
  %is_bool = icmp eq i16 %vt, 11 ; VT_BOOL
  br i1 %is_bool, label %read, label %no
read:
  %p8 = getelementptr i8, ptr %var, i64 8
  %b = load i16, ptr %p8, align 2
  %nz = icmp ne i16 %b, 0
  %r = zext i1 %nz to i32
  ret i32 %r
no:
  ret i32 0
}

define internal i32 @variant_get_i32(ptr %var, ptr %out_val) nounwind {
entry:
  %vt = load i16, ptr %var, align 2
  %p8 = getelementptr i8, ptr %var, i64 8
  switch i16 %vt, label %fail [
    i16 17, label %ui1  ; VT_UI1
    i16 16, label %i1_v ; VT_I1
    i16 2,  label %i2_v ; VT_I2
    i16 18, label %ui2  ; VT_UI2
    i16 3,  label %i4_v ; VT_I4
    i16 19, label %ui4  ; VT_UI4
  ]
ui1:
  %v1 = load i8, ptr %p8, align 1
  %z1 = zext i8 %v1 to i32
  store i32 %z1, ptr %out_val, align 4
  ret i32 1
i1_v:
  %v1s = load i8, ptr %p8, align 1
  %s1 = sext i8 %v1s to i32
  store i32 %s1, ptr %out_val, align 4
  ret i32 1
i2_v:
  %v2s = load i16, ptr %p8, align 2
  %s2 = sext i16 %v2s to i32
  store i32 %s2, ptr %out_val, align 4
  ret i32 1
ui2:
  %v2 = load i16, ptr %p8, align 2
  %z2 = zext i16 %v2 to i32
  store i32 %z2, ptr %out_val, align 4
  ret i32 1
i4_v:
  %v4 = load i32, ptr %p8, align 4
  store i32 %v4, ptr %out_val, align 4
  ret i32 1
ui4:
  %v4u = load i32, ptr %p8, align 4
  store i32 %v4u, ptr %out_val, align 4
  ret i32 1
fail:
  ret i32 0
}

; Reads WmiMonitorID.UserFriendlyName SAFEARRAY (VT_ARRAY|VT_I4 or VT_UI2/VT_I2)
define internal i32 @variant_get_u16_array_str(ptr %var, ptr %dst, i32 %cap) nounwind {
entry:
  %lb = alloca i32, align 4
  %ub = alloca i32, align 4
  %data = alloca ptr, align 8
  store i16 0, ptr %dst, align 2
  %vt = load i16, ptr %var, align 2
  %is_arr = and i16 %vt, 8192 ; VT_ARRAY = 0x2000
  %has_arr = icmp ne i16 %is_arr, 0
  br i1 %has_arr, label %get_psa, label %fail
get_psa:
  %elem_vt = and i16 %vt, 4095
  %is_32 = icmp eq i16 %elem_vt, 3 ; VT_I4
  %is_u32 = icmp eq i16 %elem_vt, 19 ; VT_UI4
  %wide32 = or i1 %is_32, %is_u32
  %is_16 = icmp eq i16 %elem_vt, 2 ; VT_I2
  %is_u16 = icmp eq i16 %elem_vt, 18 ; VT_UI2
  %wide16 = or i1 %is_16, %is_u16
  %valid_t = or i1 %wide32, %wide16
  br i1 %valid_t, label %open_sa, label %fail
open_sa:
  %p8 = getelementptr i8, ptr %var, i64 8
  %psa = load ptr, ptr %p8, align 8
  %psa_null = icmp eq ptr %psa, null
  br i1 %psa_null, label %fail, label %bounds
bounds:
  %hr1 = call i32 @SafeArrayGetLBound(ptr %psa, i32 1, ptr %lb)
  %hr2 = call i32 @SafeArrayGetUBound(ptr %psa, i32 1, ptr %ub)
  %b_ok1 = icmp sge i32 %hr1, 0
  %b_ok2 = icmp sge i32 %hr2, 0
  %b_ok = and i1 %b_ok1, %b_ok2
  br i1 %b_ok, label %access, label %fail
access:
  %l = load i32, ptr %lb, align 4
  %u = load i32, ptr %ub, align 4
  %diff = sub i32 %u, %l
  %count = add i32 %diff, 1
  %has_el = icmp sgt i32 %count, 0
  br i1 %has_el, label %lock_sa, label %fail
lock_sa:
  store ptr null, ptr %data, align 8
  %hr3 = call i32 @SafeArrayAccessData(ptr %psa, ptr %data)
  %a_ok = icmp sge i32 %hr3, 0
  br i1 %a_ok, label %copy_init, label %fail
copy_init:
  %dptr = load ptr, ptr %data, align 8
  %max = sub i32 %cap, 1
  br label %loop
loop:
  %i = phi i32 [ 0, %copy_init ], [ %i1, %store_ch ]
  %c1 = icmp slt i32 %i, %count
  %c2 = icmp slt i32 %i, %max
  %cont = and i1 %c1, %c2
  br i1 %cont, label %read_el, label %unlock
read_el:
  %i64 = zext i32 %i to i64
  br i1 %wide32, label %read32, label %read16
read32:
  %p32 = getelementptr i32, ptr %dptr, i64 %i64
  %v32 = load i32, ptr %p32, align 4
  %c32 = trunc i32 %v32 to i16
  br label %got_ch
read16:
  %p16 = getelementptr i16, ptr %dptr, i64 %i64
  %c16 = load i16, ptr %p16, align 2
  br label %got_ch
got_ch:
  %ch = phi i16 [ %c32, %read32 ], [ %c16, %read16 ]
  %is_z = icmp eq i16 %ch, 0
  br i1 %is_z, label %unlock, label %store_ch
store_ch:
  %dp = getelementptr i16, ptr %dst, i64 %i64
  store i16 %ch, ptr %dp, align 2
  %i1 = add i32 %i, 1
  br label %loop
unlock:
  %n_written = phi i32 [ %i, %loop ], [ %i, %got_ch ]
  %e64 = zext i32 %n_written to i64
  %ep = getelementptr i16, ptr %dst, i64 %e64
  store i16 0, ptr %ep, align 2
  %hr4 = call i32 @SafeArrayUnaccessData(ptr %psa)
  call void @lml_wstr_trim_inplace(ptr %dst)
  %flen = call i32 @lml_wstr_len(ptr %dst)
  %non_empty = icmp sgt i32 %flen, 0
  %res = zext i1 %non_empty to i32
  ret i32 %res
fail:
  ret i32 0
}

define internal i32 @wmi_connect(ptr %ns_wstr, ptr %out_svc) nounwind {
entry:
  %loc = alloca ptr, align 8
  %svc = alloca ptr, align 8
  store ptr null, ptr %loc, align 8
  store ptr null, ptr %svc, align 8
  store ptr null, ptr %out_svc, align 8
  %hr1 = call i32 @CoCreateInstance(ptr @CLSID_WbemLocator, ptr null, i32 1, ptr @IID_IWbemLocator, ptr %loc)
  %ok1 = icmp sge i32 %hr1, 0
  br i1 %ok1, label %connect, label %ret_hr1
ret_hr1:
  ret i32 %hr1
connect:
  %loc_p = load ptr, ptr %loc, align 8
  %bstr_ns = call ptr @SysAllocString(ptr %ns_wstr)
  %vt = load ptr, ptr %loc_p, align 8
  %slot3 = getelementptr ptr, ptr %vt, i64 3 ; IWbemLocator::ConnectServer
  %fn_cs = load ptr, ptr %slot3, align 8
  %hr2 = call i32 %fn_cs(ptr %loc_p, ptr %bstr_ns, ptr null, ptr null, ptr null, i32 0, ptr null, ptr null, ptr %svc)
  call void @SysFreeString(ptr %bstr_ns)
  call void @com_release(ptr %loc_p)
  %ok2 = icmp sge i32 %hr2, 0
  br i1 %ok2, label %blanket, label %ret_hr2
ret_hr2:
  ret i32 %hr2
blanket:
  %svc_p = load ptr, ptr %svc, align 8
  %hr3 = call i32 @CoSetProxyBlanket(ptr %svc_p, i32 10, i32 0, ptr null, i32 3, i32 3, ptr null, i32 0)
  %ok3 = icmp sge i32 %hr3, 0
  br i1 %ok3, label %success, label %fail_blanket
fail_blanket:
  call void @com_release(ptr %svc_p)
  ret i32 %hr3
success:
  store ptr %svc_p, ptr %out_svc, align 8
  ret i32 0
}

define internal i32 @wmi_exec_query(ptr %svc, ptr %query_wstr, ptr %out_enum) nounwind {
entry:
  store ptr null, ptr %out_enum, align 8
  %b_wql = call ptr @SysAllocString(ptr @w_wql)
  %b_q = call ptr @SysAllocString(ptr %query_wstr)
  %vt = load ptr, ptr %svc, align 8
  %slot20 = getelementptr ptr, ptr %vt, i64 20 ; IWbemServices::ExecQuery
  %fn_eq = load ptr, ptr %slot20, align 8
  %hr = call i32 %fn_eq(ptr %svc, ptr %b_wql, ptr %b_q, i32 48, ptr null, ptr %out_enum)
  call void @SysFreeString(ptr %b_q)
  call void @SysFreeString(ptr %b_wql)
  ret i32 %hr
}

define internal i32 @wmi_enum_next(ptr %en, ptr %out_obj, ptr %out_hr) nounwind {
entry:
  %ret_cnt = alloca i32, align 4
  store i32 0, ptr %ret_cnt, align 4
  store ptr null, ptr %out_obj, align 8
  %vt = load ptr, ptr %en, align 8
  %slot4 = getelementptr ptr, ptr %vt, i64 4 ; IEnumWbemClassObject::Next
  %fn_nx = load ptr, ptr %slot4, align 8
  %hr = call i32 %fn_nx(ptr %en, i32 -1, i32 1, ptr %out_obj, ptr %ret_cnt)
  store i32 %hr, ptr %out_hr, align 4
  %rc = load i32, ptr %ret_cnt, align 4
  %ok_hr = icmp sge i32 %hr, 0
  %got = icmp ugt i32 %rc, 0
  %both = and i1 %ok_hr, %got
  %res = zext i1 %both to i32
  ret i32 %res
}

define internal i32 @wmi_obj_get(ptr %obj, ptr %prop, ptr %var) nounwind {
entry:
  call void @VariantInit(ptr %var)
  %vt = load ptr, ptr %obj, align 8
  %slot4 = getelementptr ptr, ptr %vt, i64 4 ; IWbemClassObject::Get
  %fn_g = load ptr, ptr %slot4, align 8
  %hr = call i32 %fn_g(ptr %obj, ptr %prop, i32 0, ptr %var, ptr null, ptr null)
  ret i32 %hr
}

define internal ptr @wmi_pair_find(ptr %arr, i32 %cnt, ptr %key) nounwind {
entry:
  %empty = icmp sle i32 %cnt, 0
  br i1 %empty, label %not_found, label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %i64 = zext i32 %i to i64
  %kp = getelementptr %struct.WmiStrPair, ptr %arr, i64 %i64, i32 0, i64 0
  %eq = call i32 @lml_wstr_eq_bmp_icase(ptr %kp, ptr %key)
  %hit = icmp ne i32 %eq, 0
  br i1 %hit, label %found, label %next
found:
  %vp = getelementptr %struct.WmiStrPair, ptr %arr, i64 %i64, i32 1, i64 0
  ret ptr %vp
next:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %loop, label %not_found
not_found:
  ret ptr null
}

; Populates per-worker Win32_PnPEntity monitor name cache on first need.
; Only marks loaded=1 after WMI connection & query succeed so transient failures retry.
define internal ptr @wmi_ensure_pnp_name_cache(ptr %cache_slot) nounwind {
entry:
  %svc = alloca ptr, align 8
  %en = alloca ptr, align 8
  %obj = alloca ptr, align 8
  %hr_nx = alloca i32, align 4
  %var = alloca [24 x i8], align 8
  %pnp = alloca [160 x i16], align 2
  %name = alloca [256 x i16], align 2

  %c0 = load ptr, ptr %cache_slot, align 8
  %has_c = icmp ne ptr %c0, null
  br i1 %has_c, label %check_loaded, label %alloc_cache
alloc_cache:
  %sz_c = ptrtoint ptr getelementptr (%struct.PnpNameCache, ptr null, i64 1) to i64
  %c_new = call ptr @lml_alloc_zero(i64 %sz_c)
  store ptr %c_new, ptr %cache_slot, align 8
  %alloc_ok = icmp ne ptr %c_new, null
  br i1 %alloc_ok, label %connect, label %ret_null
check_loaded:
  %ld_p = getelementptr %struct.PnpNameCache, ptr %c0, i64 0, i32 0
  %loaded = load i32, ptr %ld_p, align 4
  %already = icmp ne i32 %loaded, 0
  br i1 %already, label %ret_c0, label %connect
ret_c0:
  ret ptr %c0
ret_null:
  ret ptr null
connect:
  %cache = phi ptr [ %c_new, %alloc_cache ], [ %c0, %check_loaded ]
  %hr1 = call i32 @wmi_connect(ptr @w_root_cimv2, ptr %svc)
  %ok1 = icmp sge i32 %hr1, 0
  br i1 %ok1, label %query, label %done
query:
  %svc_p = load ptr, ptr %svc, align 8
  %hr2 = call i32 @wmi_exec_query(ptr %svc_p, ptr @w_q_pnp, ptr %en)
  %ok2 = icmp sge i32 %hr2, 0
  br i1 %ok2, label %reset_and_loop, label %rel_svc
reset_and_loop:
  %cnt_p = getelementptr %struct.PnpNameCache, ptr %cache, i64 0, i32 1
  store i32 0, ptr %cnt_p, align 4
  br label %loop
loop:
  %en_p = load ptr, ptr %en, align 8
  %got = call i32 @wmi_enum_next(ptr %en_p, ptr %obj, ptr %hr_nx)
  %has = icmp ne i32 %got, 0
  br i1 %has, label %read_row, label %mark_loaded
read_row:
  %obj_p = load ptr, ptr %obj, align 8
  %g1 = call i32 @wmi_obj_get(ptr %obj_p, ptr @w_prop_pnpid, ptr %var)
  %p_ok = call i32 @variant_get_bstr(ptr %var, ptr %pnp, i32 160)
  %vc1 = call i32 @VariantClear(ptr %var)
  %g2 = call i32 @wmi_obj_get(ptr %obj_p, ptr @w_prop_name, ptr %var)
  %n_ok = call i32 @variant_get_bstr(ptr %var, ptr %name, i32 256)
  %vc2 = call i32 @VariantClear(ptr %var)
  call void @com_release(ptr %obj_p)
  %both = and i32 %p_ok, %n_ok
  %ok_r = icmp ne i32 %both, 0
  br i1 %ok_r, label %add_row, label %loop
add_row:
  call void @wstr_normalize_pnp(ptr %pnp)
  call void @lml_wstr_trim_inplace(ptr %name)
  %nlen = call i32 @lml_wstr_len(ptr %name)
  %cnt = load i32, ptr %cnt_p, align 4
  %ok_n = icmp sgt i32 %nlen, 0
  %ok_c = icmp slt i32 %cnt, 32
  %can = and i1 %ok_n, %ok_c
  br i1 %can, label %store_row, label %loop
store_row:
  %c64 = zext i32 %cnt to i64
  %kp = getelementptr %struct.PnpNameCache, ptr %cache, i64 0, i32 2, i64 %c64, i32 0, i64 0
  %vp = getelementptr %struct.PnpNameCache, ptr %cache, i64 0, i32 2, i64 %c64, i32 1, i64 0
  %c1 = call i32 @lml_wstr_copy(ptr %kp, i32 160, ptr %pnp)
  %c2 = call i32 @lml_wstr_copy(ptr %vp, i32 256, ptr %name)
  %cnt1 = add i32 %cnt, 1
  store i32 %cnt1, ptr %cnt_p, align 4
  br label %loop
mark_loaded:
  %ld_p2 = getelementptr %struct.PnpNameCache, ptr %cache, i64 0, i32 0
  store i32 1, ptr %ld_p2, align 4
  %en_p2 = load ptr, ptr %en, align 8
  call void @com_release(ptr %en_p2)
  br label %rel_svc
rel_svc:
  call void @com_release(ptr %svc_p)
  br label %done
done:
  ret ptr %cache
}

define internal void @wmi_drop_cached(ptr %svc_slot, ptr %insig_slot) nounwind {
entry:
  %has_is = icmp ne ptr %insig_slot, null
  br i1 %has_is, label %drop_is, label %drop_svc
drop_is:
  %is = load ptr, ptr %insig_slot, align 8
  call void @com_release(ptr %is)
  store ptr null, ptr %insig_slot, align 8
  br label %drop_svc
drop_svc:
  %svc = load ptr, ptr %svc_slot, align 8
  call void @com_release(ptr %svc)
  store ptr null, ptr %svc_slot, align 8
  ret void
}

; Discovers WMI integrated panels. Returns 1 if backend succeeded (including 0 panels), 0 on error.
define internal i32 @wmi_discover(ptr %svc_slot, ptr %insig_slot, ptr %pnp_cache_slot, ptr %ap, ptr %out_mons, ptr %out_count, ptr %out_warnings) nounwind {
entry:
  %en = alloca ptr, align 8
  %obj = alloca ptr, align 8
  %hr_nx = alloca i32, align 4
  %var = alloca [24 x i8], align 8
  %br_val = alloca i32, align 4
  %pnp_buf = alloca [160 x i16], align 2
  %norm_inst = alloca [160 x i16], align 2
  store i32 0, ptr %out_count, align 4

  ; Ensure ROOT\WMI IWbemServices* is connected (remember if cached for 1x retry after sleep/wake)
  %svc0 = load ptr, ptr %svc_slot, align 8
  %had_cached = icmp ne ptr %svc0, null
  br i1 %had_cached, label %alloc_scratch, label %do_conn
do_conn:
  %hrc = call i32 @wmi_connect(ptr @w_root_wmi, ptr %svc_slot)
  %okc = icmp sge i32 %hrc, 0
  br i1 %okc, label %alloc_scratch, label %fail_ret

alloc_scratch:
  %sz_sc = ptrtoint ptr getelementptr (%struct.WmiScratch, ptr null, i64 1) to i64
  %sc = call ptr @lml_alloc_zero(i64 %sz_sc)
  %sc_ok = icmp ne ptr %sc, null
  br i1 %sc_ok, label %query_b, label %fail_ret

query_b:
  %retried = phi i1 [ false, %alloc_scratch ], [ true, %do_retry ]
  %svc = load ptr, ptr %svc_slot, align 8

  ; 1. Query WmiMonitorBrightness
  %hr_b = call i32 @wmi_exec_query(ptr %svc, ptr @w_q_bright, ptr %en)
  %b_not_sup0 = icmp eq i32 %hr_b, -2147217396 ; WBEM_E_NOT_SUPPORTED (0x8004100C)
  br i1 %b_not_sup0, label %ok_empty, label %check_hr_b
check_hr_b:
  %b_ok = icmp sge i32 %hr_b, 0
  br i1 %b_ok, label %loop_b, label %reconnect_or_fail
reconnect_or_fail:
  ; Drop stale connection + cached method schema; if it was cached and we haven't retried yet, reconnect once
  call void @wmi_drop_cached(ptr %svc_slot, ptr %insig_slot)
  %not_retried = xor i1 %retried, true
  %can_retry = and i1 %had_cached, %not_retried
  br i1 %can_retry, label %do_retry, label %free_and_fail
do_retry:
  %z_sc = call ptr @memset(ptr %sc, i32 0, i64 %sz_sc)
  %hrc2 = call i32 @wmi_connect(ptr @w_root_wmi, ptr %svc_slot)
  %okc2 = icmp sge i32 %hrc2, 0
  br i1 %okc2, label %query_b, label %free_and_fail
free_and_fail:
  call void @lml_free(ptr %sc)
  ret i32 0

loop_b:
  %en_b = load ptr, ptr %en, align 8
  %got_b = call i32 @wmi_enum_next(ptr %en_b, ptr %obj, ptr %hr_nx)
  %has_b = icmp ne i32 %got_b, 0
  br i1 %has_b, label %read_b, label %after_b
read_b:
  %ob = load ptr, ptr %obj, align 8
  %gb_act = call i32 @wmi_obj_get(ptr %ob, ptr @w_prop_active, ptr %var)
  %act = call i32 @variant_get_bool(ptr %var)
  %vc_a = call i32 @VariantClear(ptr %var)
  %is_act = icmp ne i32 %act, 0
  br i1 %is_act, label %read_b_fields, label %rel_ob
read_b_fields:
  %bcntp = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 0
  %bcnt = load i32, ptr %bcntp, align 4
  %can_b = icmp slt i32 %bcnt, 16
  br i1 %can_b, label %read_b_data, label %rel_ob
read_b_data:
  %b64 = zext i32 %bcnt to i64
  %inst_dst = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 1, i64 %b64, i32 0, i64 0
  %br_dst = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 1, i64 %b64, i32 1
  %gb1 = call i32 @wmi_obj_get(ptr %ob, ptr @w_prop_inst, ptr %var)
  %ok_in = call i32 @variant_get_bstr(ptr %var, ptr %inst_dst, i32 160)
  %vc_b1 = call i32 @VariantClear(ptr %var)
  %gb2 = call i32 @wmi_obj_get(ptr %ob, ptr @w_prop_curbr, ptr %var)
  store i32 50, ptr %br_val, align 4
  %ok_br = call i32 @variant_get_i32(ptr %var, ptr %br_val)
  %vc_b2 = call i32 @VariantClear(ptr %var)
  %both_b = and i32 %ok_in, %ok_br
  %good_b = icmp ne i32 %both_b, 0
  br i1 %good_b, label %save_b, label %rel_ob
save_b:
  %bv0 = load i32, ptr %br_val, align 4
  %bv = call i32 @lml_iclamp(i32 %bv0, i32 0, i32 100)
  store i32 %bv, ptr %br_dst, align 4
  %bcnt1 = add i32 %bcnt, 1
  store i32 %bcnt1, ptr %bcntp, align 4
  br label %rel_ob
rel_ob:
  call void @com_release(ptr %ob)
  br label %loop_b

after_b:
  %en_b2 = load ptr, ptr %en, align 8
  call void @com_release(ptr %en_b2)
  %nhr = load i32, ptr %hr_nx, align 4
  %is_ns = icmp eq i32 %nhr, -2147217396 ; WBEM_E_NOT_SUPPORTED
  br i1 %is_ns, label %ok_empty, label %check_b_err
check_b_err:
  %is_err = icmp slt i32 %nhr, 0
  br i1 %is_err, label %reconnect_or_fail, label %check_b_count
check_b_count:
  %bcntp2 = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 0
  %total_b = load i32, ptr %bcntp2, align 4
  %zero_b = icmp eq i32 %total_b, 0
  br i1 %zero_b, label %ok_empty, label %query_methods

; 2. Query WmiMonitorBrightnessMethods
query_methods:
  %hr_m = call i32 @wmi_exec_query(ptr %svc, ptr @w_q_methods, ptr %en)
  %m_ok = icmp sge i32 %hr_m, 0
  br i1 %m_ok, label %loop_m, label %reconnect_or_fail
loop_m:
  %en_m = load ptr, ptr %en, align 8
  %got_m = call i32 @wmi_enum_next(ptr %en_m, ptr %obj, ptr %hr_nx)
  %has_m = icmp ne i32 %got_m, 0
  br i1 %has_m, label %read_m, label %after_m
read_m:
  %om = load ptr, ptr %obj, align 8
  %gm_act = call i32 @wmi_obj_get(ptr %om, ptr @w_prop_active, ptr %var)
  %mact = call i32 @variant_get_bool(ptr %var)
  %vcm0 = call i32 @VariantClear(ptr %var)
  %is_mact = icmp ne i32 %mact, 0
  br i1 %is_mact, label %read_m_data, label %rel_om
read_m_data:
  %mcntp = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 2
  %mcnt = load i32, ptr %mcntp, align 4
  %can_m = icmp slt i32 %mcnt, 16
  br i1 %can_m, label %read_m_fields, label %rel_om
read_m_fields:
  %m64 = zext i32 %mcnt to i64
  %mkp = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 3, i64 %m64, i32 0, i64 0
  %mvp = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 3, i64 %m64, i32 1, i64 0
  %gm1 = call i32 @wmi_obj_get(ptr %om, ptr @w_prop_inst, ptr %var)
  %ok_mk = call i32 @variant_get_bstr(ptr %var, ptr %mkp, i32 160)
  %vcm1 = call i32 @VariantClear(ptr %var)
  %gm2 = call i32 @wmi_obj_get(ptr %om, ptr @w_prop_path, ptr %var)
  %ok_mv = call i32 @variant_get_bstr(ptr %var, ptr %mvp, i32 256)
  %vcm2 = call i32 @VariantClear(ptr %var)
  %both_m = and i32 %ok_mk, %ok_mv
  %good_m = icmp ne i32 %both_m, 0
  br i1 %good_m, label %save_m, label %rel_om
save_m:
  %mcnt1 = add i32 %mcnt, 1
  store i32 %mcnt1, ptr %mcntp, align 4
  br label %rel_om
rel_om:
  call void @com_release(ptr %om)
  br label %loop_m
after_m:
  %en_m2 = load ptr, ptr %en, align 8
  call void @com_release(ptr %en_m2)
  %nhr_m = load i32, ptr %hr_nx, align 4
  %m_is_ns = icmp eq i32 %nhr_m, -2147217396 ; WBEM_E_NOT_SUPPORTED
  %m_is_err = icmp slt i32 %nhr_m, 0
  %m_not_ns = xor i1 %m_is_ns, true
  %m_fail = and i1 %m_is_err, %m_not_ns
  br i1 %m_fail, label %reconnect_or_fail, label %query_id

; 3. Query WmiMonitorID for UserFriendlyName (best-effort)
query_id:
  %hr_id = call i32 @wmi_exec_query(ptr %svc, ptr @w_q_id, ptr %en)
  %id_ok = icmp sge i32 %hr_id, 0
  br i1 %id_ok, label %loop_id, label %build_mons
loop_id:
  %en_id = load ptr, ptr %en, align 8
  %got_id = call i32 @wmi_enum_next(ptr %en_id, ptr %obj, ptr %hr_nx)
  %has_id = icmp ne i32 %got_id, 0
  br i1 %has_id, label %read_id, label %after_id
read_id:
  %oi = load ptr, ptr %obj, align 8
  %gi_act = call i32 @wmi_obj_get(ptr %oi, ptr @w_prop_active, ptr %var)
  %iact = call i32 @variant_get_bool(ptr %var)
  %vci0 = call i32 @VariantClear(ptr %var)
  %is_iact = icmp ne i32 %iact, 0
  br i1 %is_iact, label %read_id_data, label %rel_oi
read_id_data:
  %ncntp = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 4
  %ncnt = load i32, ptr %ncntp, align 4
  %can_n = icmp slt i32 %ncnt, 16
  br i1 %can_n, label %read_id_fields, label %rel_oi
read_id_fields:
  %n64 = zext i32 %ncnt to i64
  %nkp = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 5, i64 %n64, i32 0, i64 0
  %nvp = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 5, i64 %n64, i32 1, i64 0
  %gi1 = call i32 @wmi_obj_get(ptr %oi, ptr @w_prop_inst, ptr %var)
  %ok_nk = call i32 @variant_get_bstr(ptr %var, ptr %nkp, i32 160)
  %vci1 = call i32 @VariantClear(ptr %var)
  %gi2 = call i32 @wmi_obj_get(ptr %oi, ptr @w_prop_ufn, ptr %var)
  %ok_nv = call i32 @variant_get_u16_array_str(ptr %var, ptr %nvp, i32 256)
  %vci2 = call i32 @VariantClear(ptr %var)
  %both_n = and i32 %ok_nk, %ok_nv
  %good_n = icmp ne i32 %both_n, 0
  br i1 %good_n, label %save_n, label %rel_oi
save_n:
  %ncnt1 = add i32 %ncnt, 1
  store i32 %ncnt1, ptr %ncntp, align 4
  br label %rel_oi
rel_oi:
  call void @com_release(ptr %oi)
  br label %loop_id
after_id:
  %en_id2 = load ptr, ptr %en, align 8
  call void @com_release(ptr %en_id2)
  br label %build_mons

; 4. Assemble HwMonitor entries
build_mons:
  %ap_compp = getelementptr %struct.ActivePaths, ptr %ap, i64 0, i32 1
  %ap_comp = load i32, ptr %ap_compp, align 4
  %m_cntp2 = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 2
  %m_cnt = load i32, ptr %m_cntp2, align 4
  %m_arr = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 3, i64 0
  %n_cntp2 = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 4
  %n_cnt = load i32, ptr %n_cntp2, align 4
  %n_arr = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 5, i64 0
  br label %bloop

bloop:
  %bi = phi i32 [ 0, %build_mons ], [ %bi1, %bnext ]
  %bi64 = zext i32 %bi to i64
  %b_inst = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 1, i64 %bi64, i32 0, i64 0
  %b_brp = getelementptr %struct.WmiScratch, ptr %sc, i64 0, i32 1, i64 %bi64, i32 1
  %b_br = load i32, ptr %b_brp, align 4

  ; Find WmiMonitorBrightnessMethods.__PATH for this InstanceName
  %mpath = call ptr @wmi_pair_find(ptr %m_arr, i32 %m_cnt, ptr %b_inst)
  %has_mp = icmp ne ptr %mpath, null
  br i1 %has_mp, label %make_pnp, label %warn_skip

make_pnp:
  %pnp_ok = call i32 @mon_wmi_instance_to_pnp(ptr %b_inst, ptr %pnp_buf, i32 160)
  %has_pnp = icmp ne i32 %pnp_ok, 0
  br i1 %has_pnp, label %filter_active, label %warn_skip

filter_active:
  %use_filter = icmp ne i32 %ap_comp, 0
  br i1 %use_filter, label %check_active, label %resolve_name

check_active:
  %is_act_p = call i32 @active_paths_contains_pnp(ptr %ap, ptr %pnp_buf)
  %act_ok = icmp ne i32 %is_act_p, 0
  br i1 %act_ok, label %resolve_name, label %bnext

resolve_name:
  %ocnt = load i32, ptr %out_count, align 4
  %room = icmp slt i32 %ocnt, 16
  br i1 %room, label %fill_mon, label %bnext

fill_mon:
  %o64 = zext i32 %ocnt to i64
  %dst_id = getelementptr %struct.HwMonitor, ptr %out_mons, i64 %o64, i32 0, i64 0
  %dst_nm = getelementptr %struct.HwMonitor, ptr %out_mons, i64 %o64, i32 1, i64 0
  %dst_pnp = getelementptr %struct.HwMonitor, ptr %out_mons, i64 %o64, i32 2, i64 0
  %dst_wp = getelementptr %struct.HwMonitor, ptr %out_mons, i64 %o64, i32 3, i64 0
  %dst_hp = getelementptr %struct.HwMonitor, ptr %out_mons, i64 %o64, i32 4
  %dst_min = getelementptr %struct.HwMonitor, ptr %out_mons, i64 %o64, i32 5
  %dst_max = getelementptr %struct.HwMonitor, ptr %out_mons, i64 %o64, i32 6
  %dst_br = getelementptr %struct.HwMonitor, ptr %out_mons, i64 %o64, i32 7
  %dst_kd = getelementptr %struct.HwMonitor, ptr %out_mons, i64 %o64, i32 8

  ; id = "wmi:" + normalize_pnp(InstanceName)
  %ni1 = call i32 @lml_wstr_copy(ptr %norm_inst, i32 160, ptr %b_inst)
  call void @wstr_normalize_pnp(ptr %norm_inst)
  %id1 = call i32 @lml_wstr_copy(ptr %dst_id, i32 160, ptr @w_wmi_pref)
  %id2 = call i32 @lml_wstr_append(ptr %dst_id, i32 160, ptr %norm_inst)

  ; name: WmiMonitorID -> Win32_PnPEntity cache -> "Integrated Monitor"
  %fn_ptr = call ptr @wmi_pair_find(ptr %n_arr, i32 %n_cnt, ptr %b_inst)
  %has_fn = icmp ne ptr %fn_ptr, null
  br i1 %has_fn, label %use_fn, label %try_pnp_name

use_fn:
  %cn1 = call i32 @lml_wstr_copy(ptr %dst_nm, i32 128, ptr %fn_ptr)
  br label %finish_mon

try_pnp_name:
  %pcache = call ptr @wmi_ensure_pnp_name_cache(ptr %pnp_cache_slot)
  %has_pc = icmp ne ptr %pcache, null
  br i1 %has_pc, label %lookup_pnp_name, label %use_default_name
lookup_pnp_name:
  %pcnt_p = getelementptr %struct.PnpNameCache, ptr %pcache, i64 0, i32 1
  %pcnt = load i32, ptr %pcnt_p, align 4
  %parr = getelementptr %struct.PnpNameCache, ptr %pcache, i64 0, i32 2, i64 0
  %pn_ptr = call ptr @wmi_pair_find(ptr %parr, i32 %pcnt, ptr %pnp_buf)
  %has_pn = icmp ne ptr %pn_ptr, null
  br i1 %has_pn, label %use_pn, label %use_default_name

use_pn:
  %cn2 = call i32 @lml_wstr_copy(ptr %dst_nm, i32 128, ptr %pn_ptr)
  br label %finish_mon

use_default_name:
  %cn3 = call i32 @lml_wstr_copy(ptr %dst_nm, i32 128, ptr @w_integ_mon)
  br label %finish_mon

finish_mon:
  %cp1 = call i32 @lml_wstr_copy(ptr %dst_pnp, i32 160, ptr %pnp_buf)
  %cw1 = call i32 @lml_wstr_copy(ptr %dst_wp, i32 256, ptr %mpath)
  store ptr null, ptr %dst_hp, align 8
  store i32 0, ptr %dst_min, align 4
  store i32 100, ptr %dst_max, align 4
  store i32 %b_br, ptr %dst_br, align 4
  store i32 1, ptr %dst_kd, align 4 ; WMI = 1
  %ocnt1 = add i32 %ocnt, 1
  store i32 %ocnt1, ptr %out_count, align 4
  br label %bnext

warn_skip:
  %w0 = load i32, ptr %out_warnings, align 4
  %w1 = add i32 %w0, 1
  store i32 %w1, ptr %out_warnings, align 4
  br label %bnext

bnext:
  %bi1 = add i32 %bi, 1
  %more_b = icmp slt i32 %bi1, %total_b
  br i1 %more_b, label %bloop, label %ok_empty

ok_empty:
  call void @lml_free(ptr %sc)
  ret i32 1
fail_ret:
  ret i32 0
}

; Executes WmiSetBrightness(Timeout=0, Brightness=percent) on instance_path.
; Reuses cached in-parameter schema in *insig_slot when available.
; Returns 1 on success, 0 on failure.
define internal i32 @wmi_set_brightness_once(ptr %svc, ptr %insig_slot, ptr %inst_path, i32 %percent) nounwind {
entry:
  %cls = alloca ptr, align 8
  %insig = alloca ptr, align 8
  %inpar = alloca ptr, align 8
  %outpar = alloca ptr, align 8
  %var = alloca [24 x i8], align 8
  %rv = alloca i32, align 4
  store ptr null, ptr %cls, align 8
  store ptr null, ptr %insig, align 8
  store ptr null, ptr %inpar, align 8
  store ptr null, ptr %outpar, align 8

  %svt = load ptr, ptr %svc, align 8
  %cached_is = load ptr, ptr %insig_slot, align 8
  %has_cached = icmp ne ptr %cached_is, null
  br i1 %has_cached, label %spawn, label %fetch_schema

fetch_schema:
  %b_cls = call ptr @SysAllocString(ptr @w_cls_methods)
  %slot6 = getelementptr ptr, ptr %svt, i64 6 ; IWbemServices::GetObject
  %fn_go = load ptr, ptr %slot6, align 8
  %hr1 = call i32 %fn_go(ptr %svc, ptr %b_cls, i32 0, ptr null, ptr %cls, ptr null)
  call void @SysFreeString(ptr %b_cls)
  %ok1 = icmp sge i32 %hr1, 0
  br i1 %ok1, label %get_meth, label %cleanup_fail

get_meth:
  %cls_p = load ptr, ptr %cls, align 8
  %cvt = load ptr, ptr %cls_p, align 8
  %slot19 = getelementptr ptr, ptr %cvt, i64 19 ; IWbemClassObject::GetMethod
  %fn_gm = load ptr, ptr %slot19, align 8
  %hr2 = call i32 %fn_gm(ptr %cls_p, ptr @w_meth_setbr, i32 0, ptr %insig, ptr null)
  call void @com_release(ptr %cls_p)
  store ptr null, ptr %cls, align 8
  %insig_new = load ptr, ptr %insig, align 8
  %ok2a = icmp sge i32 %hr2, 0
  %ok2b = icmp ne ptr %insig_new, null
  %ok2 = and i1 %ok2a, %ok2b
  br i1 %ok2, label %cache_schema, label %cleanup_fail

cache_schema:
  store ptr %insig_new, ptr %insig_slot, align 8
  br label %spawn

spawn:
  %insig_p = phi ptr [ %cached_is, %entry ], [ %insig_new, %cache_schema ]
  %ivt = load ptr, ptr %insig_p, align 8
  %slot15 = getelementptr ptr, ptr %ivt, i64 15 ; IWbemClassObject::SpawnInstance
  %fn_sp = load ptr, ptr %slot15, align 8
  %hr3 = call i32 %fn_sp(ptr %insig_p, i32 0, ptr %inpar)
  %inpar_p = load ptr, ptr %inpar, align 8
  %ok3a = icmp sge i32 %hr3, 0
  %ok3b = icmp ne ptr %inpar_p, null
  %ok3 = and i1 %ok3a, %ok3b
  br i1 %ok3, label %put_args, label %cleanup_fail

put_args:
  %pvt = load ptr, ptr %inpar_p, align 8
  %slot5 = getelementptr ptr, ptr %pvt, i64 5 ; IWbemClassObject::Put
  %fn_put = load ptr, ptr %slot5, align 8

  ; Timeout = VT_I4 (3), value = 0
  call void @VariantInit(ptr %var)
  store i16 3, ptr %var, align 2
  %vp8 = getelementptr i8, ptr %var, i64 8
  store i32 0, ptr %vp8, align 4
  %hr4 = call i32 %fn_put(ptr %inpar_p, ptr @w_arg_timeout, i32 0, ptr %var, i32 0)
  %vc4 = call i32 @VariantClear(ptr %var)
  %ok4 = icmp sge i32 %hr4, 0
  br i1 %ok4, label %put_br, label %cleanup_fail

put_br:
  ; Brightness = VT_UI1 (17), value = (u8)percent
  call void @VariantInit(ptr %var)
  store i16 17, ptr %var, align 2
  %b8 = trunc i32 %percent to i8
  store i8 %b8, ptr %vp8, align 1
  %hr5 = call i32 %fn_put(ptr %inpar_p, ptr @w_arg_bright, i32 0, ptr %var, i32 0)
  %vc5 = call i32 @VariantClear(ptr %var)
  %ok5 = icmp sge i32 %hr5, 0
  br i1 %ok5, label %exec_m, label %cleanup_fail

exec_m:
  %b_inst = call ptr @SysAllocString(ptr %inst_path)
  %b_meth = call ptr @SysAllocString(ptr @w_meth_setbr)
  %slot24 = getelementptr ptr, ptr %svt, i64 24 ; IWbemServices::ExecMethod
  %fn_ex = load ptr, ptr %slot24, align 8
  %hr6 = call i32 %fn_ex(ptr %svc, ptr %b_inst, ptr %b_meth, i32 0, ptr null, ptr %inpar_p, ptr %outpar, ptr null)
  call void @SysFreeString(ptr %b_meth)
  call void @SysFreeString(ptr %b_inst)
  %ok6 = icmp sge i32 %hr6, 0
  br i1 %ok6, label %check_out, label %cleanup_fail

check_out:
  %op = load ptr, ptr %outpar, align 8
  %has_op = icmp ne ptr %op, null
  br i1 %has_op, label %read_rv, label %cleanup_ok

read_rv:
  %hr7 = call i32 @wmi_obj_get(ptr %op, ptr @w_prop_retval, ptr %var)
  %ok7 = icmp sge i32 %hr7, 0
  br i1 %ok7, label %parse_rv, label %clear_and_ok

parse_rv:
  store i32 0, ptr %rv, align 4
  %got_rv = call i32 @variant_get_i32(ptr %var, ptr %rv)
  %vc7 = call i32 @VariantClear(ptr %var)
  %has_rv = icmp ne i32 %got_rv, 0
  %rv_v = load i32, ptr %rv, align 4
  %failed_rv = icmp ne i32 %rv_v, 0
  %bad_rv = and i1 %has_rv, %failed_rv
  br i1 %bad_rv, label %cleanup_fail, label %cleanup_ok

clear_and_ok:
  %vc8 = call i32 @VariantClear(ptr %var)
  br label %cleanup_ok

cleanup_ok:
  br label %cleanup
cleanup_fail:
  br label %cleanup
cleanup:
  %res = phi i32 [ 1, %cleanup_ok ], [ 0, %cleanup_fail ]
  %p_op = load ptr, ptr %outpar, align 8
  %p_ip = load ptr, ptr %inpar, align 8
  %p_cl = load ptr, ptr %cls, align 8
  call void @com_release(ptr %p_op)
  call void @com_release(ptr %p_ip)
  call void @com_release(ptr %p_cl)
  ret i32 %res
}

define internal i32 @wmi_set_brightness(ptr %svc_slot, ptr %insig_slot, ptr %inst_path, i32 %percent) nounwind {
entry:
  %svc0 = load ptr, ptr %svc_slot, align 8
  %has = icmp ne ptr %svc0, null
  br i1 %has, label %try1, label %conn1
conn1:
  %hr1 = call i32 @wmi_connect(ptr @w_root_wmi, ptr %svc_slot)
  %ok1 = icmp sge i32 %hr1, 0
  br i1 %ok1, label %try1, label %fail
try1:
  %svc1 = load ptr, ptr %svc_slot, align 8
  %r1 = call i32 @wmi_set_brightness_once(ptr %svc1, ptr %insig_slot, ptr %inst_path, i32 %percent)
  %ok_r1 = icmp ne i32 %r1, 0
  br i1 %ok_r1, label %success, label %retry_conn
retry_conn:
  ; Reconnect once in case cached IWbemServices proxy expired
  call void @wmi_drop_cached(ptr %svc_slot, ptr %insig_slot)
  %hr2 = call i32 @wmi_connect(ptr @w_root_wmi, ptr %svc_slot)
  %ok2 = icmp sge i32 %hr2, 0
  br i1 %ok2, label %try2, label %fail
try2:
  %svc2 = load ptr, ptr %svc_slot, align 8
  %r2 = call i32 @wmi_set_brightness_once(ptr %svc2, ptr %insig_slot, ptr %inst_path, i32 %percent)
  ret i32 %r2
success:
  ret i32 1
fail:
  ret i32 0
}

; ============================================================================
; DDC/CI backend (dxva2.dll)
; ============================================================================

define internal void @ddc_destroy_handle(ptr %h_phys) nounwind {
entry:
  %pm = alloca [264 x i8], align 8
  %is_null = icmp eq ptr %h_phys, null
  br i1 %is_null, label %done, label %do_del
do_del:
  %z = call ptr @memset(ptr %pm, i32 0, i64 264)
  store ptr %h_phys, ptr %pm, align 8
  %ok = call i32 @DestroyPhysicalMonitors(i32 1, ptr %pm)
  br label %done
done:
  ret void
}

define internal void @hw_monitors_destroy(ptr %mons, i32 %count) nounwind {
entry:
  %empty = icmp sle i32 %count, 0
  br i1 %empty, label %done, label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %i64 = zext i32 %i to i64
  %kp = getelementptr %struct.HwMonitor, ptr %mons, i64 %i64, i32 8
  %kind = load i32, ptr %kp, align 4
  %is_ddc = icmp eq i32 %kind, 0
  br i1 %is_ddc, label %rel_ddc, label %next
rel_ddc:
  %hp = getelementptr %struct.HwMonitor, ptr %mons, i64 %i64, i32 4
  %h = load ptr, ptr %hp, align 8
  call void @ddc_destroy_handle(ptr %h)
  store ptr null, ptr %hp, align 8
  br label %next
next:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %count
  br i1 %more, label %loop, label %done
done:
  ret void
}

define internal i32 @ddc_enum_cb(ptr %hmon, ptr %hdc, ptr %rect, i64 %lparam) nounwind {
entry:
  %list = inttoptr i64 %lparam to ptr
  %cntp = getelementptr %struct.HmonList, ptr %list, i64 0, i32 0
  %cnt = load i32, ptr %cntp, align 4
  %room = icmp slt i32 %cnt, 16
  br i1 %room, label %add, label %done
add:
  %c64 = zext i32 %cnt to i64
  %slot = getelementptr %struct.HmonList, ptr %list, i64 0, i32 1, i64 %c64
  store ptr %hmon, ptr %slot, align 8
  %cnt1 = add i32 %cnt, 1
  store i32 %cnt1, ptr %cntp, align 4
  br label %done
done:
  ret i32 1
}

; Thread proc & direct helper: probes one physical monitor over DDC/CI.
define internal i32 @ddc_probe_one(ptr %probe) nounwind {
entry:
  %min_v = alloca i32, align 4
  %cur_v = alloca i32, align 4
  %max_v = alloca i32, align 4
  %caps = alloca i32, align 4
  %ct = alloca i32, align 4
  %pnp_join = alloca [160 x i16], align 2
  %upper_name = alloca [128 x i16], align 2

  %hp_ptr = getelementptr %struct.DdcProbe, ptr %probe, i64 0, i32 4
  %h_phys = load ptr, ptr %hp_ptr, align 8
  %st_ptr = getelementptr %struct.DdcProbe, ptr %probe, i64 0, i32 7
  store i32 0, ptr %st_ptr, align 4

  store i32 0, ptr %min_v, align 4
  store i32 0, ptr %cur_v, align 4
  store i32 0, ptr %max_v, align 4
  %ok = call i32 @GetMonitorBrightness(ptr %h_phys, ptr %min_v, ptr %cur_v, ptr %max_v)
  %got = icmp ne i32 %ok, 0
  br i1 %got, label %check_range, label %err_path

err_path:
  %err = call i32 @GetLastError()
  %e1 = icmp eq i32 %err, 1  ; ERROR_INVALID_FUNCTION
  %e2 = icmp eq i32 %err, 50 ; ERROR_NOT_SUPPORTED
  %unsup = or i1 %e1, %e2
  br i1 %unsup, label %drop_unsup, label %check_caps

check_caps:
  store i32 0, ptr %caps, align 4
  store i32 0, ptr %ct, align 4
  %cok = call i32 @GetMonitorCapabilities(ptr %h_phys, ptr %caps, ptr %ct)
  %c_got = icmp ne i32 %cok, 0
  %cv = load i32, ptr %caps, align 4
  %has_br = and i32 %cv, 2 ; MC_CAPS_BRIGHTNESS
  %lacks = icmp eq i32 %has_br, 0
  %is_unsup_cap = and i1 %c_got, %lacks
  br i1 %is_unsup_cap, label %drop_unsup, label %drop_warn

drop_unsup:
  call void @ddc_destroy_handle(ptr %h_phys)
  store ptr null, ptr %hp_ptr, align 8
  store i32 0, ptr %st_ptr, align 4
  ret i32 0

drop_warn:
  call void @ddc_destroy_handle(ptr %h_phys)
  store ptr null, ptr %hp_ptr, align 8
  store i32 -1, ptr %st_ptr, align 4
  ret i32 0

check_range:
  %mn = load i32, ptr %min_v, align 4
  %cu = load i32, ptr %cur_v, align 4
  %mx = load i32, ptr %max_v, align 4
  %valid_rng = icmp ugt i32 %mx, %mn
  br i1 %valid_rng, label %build_hw, label %drop_warn

build_hw:
  %hw = getelementptr %struct.DdcProbe, ptr %probe, i64 0, i32 8
  %dst_id = getelementptr %struct.HwMonitor, ptr %hw, i64 0, i32 0, i64 0
  %dst_nm = getelementptr %struct.HwMonitor, ptr %hw, i64 0, i32 1, i64 0
  %dst_pnp = getelementptr %struct.HwMonitor, ptr %hw, i64 0, i32 2, i64 0
  %dst_wp = getelementptr %struct.HwMonitor, ptr %hw, i64 0, i32 3, i64 0
  %dst_hp = getelementptr %struct.HwMonitor, ptr %hw, i64 0, i32 4
  %dst_min = getelementptr %struct.HwMonitor, ptr %hw, i64 0, i32 5
  %dst_max = getelementptr %struct.HwMonitor, ptr %hw, i64 0, i32 6
  %dst_br = getelementptr %struct.HwMonitor, ptr %hw, i64 0, i32 7
  %dst_kd = getelementptr %struct.HwMonitor, ptr %hw, i64 0, i32 8

  ; Resolve monitor name: description -> gdi_raw -> "UNKNOWN-DISPLAY"
  %desc_p = getelementptr %struct.DdcProbe, ptr %probe, i64 0, i32 5, i64 0
  %dlen = call i32 @lml_wstr_len(ptr %desc_p)
  %has_desc = icmp sgt i32 %dlen, 0
  br i1 %has_desc, label %nm_desc, label %nm_check_gdi
nm_desc:
  %c1 = call i32 @lml_wstr_copy(ptr %dst_nm, i32 128, ptr %desc_p)
  br label %nm_done
nm_check_gdi:
  %graw_p = getelementptr %struct.DdcProbe, ptr %probe, i64 0, i32 1, i64 0
  %glen = call i32 @lml_wstr_len(ptr %graw_p)
  %has_gdi = icmp sgt i32 %glen, 0
  br i1 %has_gdi, label %nm_gdi, label %nm_unk
nm_gdi:
  %c2 = call i32 @lml_wstr_copy(ptr %dst_nm, i32 128, ptr %graw_p)
  br label %nm_done
nm_unk:
  %c3 = call i32 @lml_wstr_copy(ptr %dst_nm, i32 128, ptr @w_unknown_disp)
  br label %nm_done

nm_done:
  ; Prepare uppercased name for fallback IDs
  call void @mon_normalize_gdi(ptr %upper_name, i32 128, ptr %dst_nm)

  ; Build stable ID matching monbcon:
  ; 1 pnp -> "ddc:<pnp>:<idx>"
  ; >1 pnp -> "ddc-clone:<pnp1|pnp2>:<idx>:<NAME>"
  ; 0 pnp & has gdi -> "ddc-gdi:<GDI_UPPER>:<idx>:<NAME>"
  ; 0 pnp & no gdi -> "ddc-hmonitor:<hmon_u32>:<idx>:<NAME>"
  %ap_ptr_p = getelementptr %struct.DdcProbe, ptr %probe, i64 0, i32 6
  %ap = load ptr, ptr %ap_ptr_p, align 8
  %gnorm_p = getelementptr %struct.DdcProbe, ptr %probe, i64 0, i32 2, i64 0
  %pidx_p = getelementptr %struct.DdcProbe, ptr %probe, i64 0, i32 3
  %pidx = load i32, ptr %pidx_p, align 4
  %pnp_cnt = call i32 @active_paths_collect_for_gdi(ptr %ap, ptr %gnorm_p, ptr %pnp_join, i32 160)
  %is_one = icmp eq i32 %pnp_cnt, 1
  br i1 %is_one, label %id_single, label %id_multi_or_zero

id_single:
  %i1 = call i32 @lml_wstr_copy(ptr %dst_id, i32 160, ptr @w_ddc_pref)
  %i2 = call i32 @lml_wstr_append(ptr %dst_id, i32 160, ptr %pnp_join)
  %i3 = call i32 @lml_wstr_append_ch(ptr %dst_id, i32 160, i16 58) ; ':'
  %i4 = call i32 @wstr_append_u32(ptr %dst_id, i32 160, i32 %pidx)
  br label %id_done

id_multi_or_zero:
  %is_multi = icmp sgt i32 %pnp_cnt, 1
  br i1 %is_multi, label %id_clone, label %id_no_pnp

id_clone:
  %k1 = call i32 @lml_wstr_copy(ptr %dst_id, i32 160, ptr @w_ddc_clone_pref)
  %k2 = call i32 @lml_wstr_append(ptr %dst_id, i32 160, ptr %pnp_join)
  %k3 = call i32 @lml_wstr_append_ch(ptr %dst_id, i32 160, i16 58)
  %k4 = call i32 @wstr_append_u32(ptr %dst_id, i32 160, i32 %pidx)
  %k5 = call i32 @lml_wstr_append_ch(ptr %dst_id, i32 160, i16 58)
  %k6 = call i32 @lml_wstr_append(ptr %dst_id, i32 160, ptr %upper_name)
  br label %id_done

id_no_pnp:
  %gn_len = call i32 @lml_wstr_len(ptr %gnorm_p)
  %has_gn = icmp sgt i32 %gn_len, 0
  br i1 %has_gn, label %id_gdi, label %id_hmon

id_gdi:
  %g1 = call i32 @lml_wstr_copy(ptr %dst_id, i32 160, ptr @w_ddc_gdi_pref)
  %g2 = call i32 @lml_wstr_append(ptr %dst_id, i32 160, ptr %gnorm_p)
  %g3 = call i32 @lml_wstr_append_ch(ptr %dst_id, i32 160, i16 58)
  %g4 = call i32 @wstr_append_u32(ptr %dst_id, i32 160, i32 %pidx)
  %g5 = call i32 @lml_wstr_append_ch(ptr %dst_id, i32 160, i16 58)
  %g6 = call i32 @lml_wstr_append(ptr %dst_id, i32 160, ptr %upper_name)
  br label %id_done

id_hmon:
  %hmp = getelementptr %struct.DdcProbe, ptr %probe, i64 0, i32 0
  %hm = load ptr, ptr %hmp, align 8
  %hm64 = ptrtoint ptr %hm to i64
  %hm32 = trunc i64 %hm64 to i32
  %h1 = call i32 @lml_wstr_copy(ptr %dst_id, i32 160, ptr @w_ddc_hmon_pref)
  %h2 = call i32 @wstr_append_u32(ptr %dst_id, i32 160, i32 %hm32)
  %h3 = call i32 @lml_wstr_append_ch(ptr %dst_id, i32 160, i16 58)
  %h4 = call i32 @wstr_append_u32(ptr %dst_id, i32 160, i32 %pidx)
  %h5 = call i32 @lml_wstr_append_ch(ptr %dst_id, i32 160, i16 58)
  %h6 = call i32 @lml_wstr_append(ptr %dst_id, i32 160, ptr %upper_name)
  br label %id_done

id_done:
  %cp_p = call i32 @lml_wstr_copy(ptr %dst_pnp, i32 160, ptr %pnp_join)
  store i16 0, ptr %dst_wp, align 2
  store ptr %h_phys, ptr %dst_hp, align 8
  store i32 %mn, ptr %dst_min, align 4
  store i32 %mx, ptr %dst_max, align 4
  %pct = call i32 @mon_raw_to_percent(i32 %cu, i32 %mn, i32 %mx)
  store i32 %pct, ptr %dst_br, align 4
  store i32 0, ptr %dst_kd, align 4 ; DDC = 0
  store i32 1, ptr %st_ptr, align 4
  ret i32 0
}

; Discovers DDC/CI monitors in parallel, skipping displays covered by WMI.
define internal i32 @ddc_discover(ptr %ap, ptr %wmi_mons, i32 %wmi_count, ptr %out_mons, ptr %out_count, ptr %out_warnings) nounwind {
entry:
  %hlist = alloca %struct.HmonList, align 8
  %mi = alloca [104 x i8], align 4
  %gdi_norm = alloca [48 x i16], align 2
  %phys_cnt = alloca i32, align 4
  %threads = alloca [16 x ptr], align 8

  store i32 0, ptr %out_count, align 4
  %z0 = call ptr @memset(ptr %hlist, i32 0, i64 136)
  %hl_int = ptrtoint ptr %hlist to i64
  %eok = call i32 @EnumDisplayMonitors(ptr null, ptr null, ptr @ddc_enum_cb, i64 %hl_int)
  %ok_e = icmp ne i32 %eok, 0
  br i1 %ok_e, label %collect_init, label %fail

collect_init:
  %hcntp = getelementptr %struct.HmonList, ptr %hlist, i64 0, i32 0
  %hcnt = load i32, ptr %hcntp, align 4
  %no_hm = icmp sle i32 %hcnt, 0
  br i1 %no_hm, label %ret_ok, label %alloc_probes

alloc_probes:
  %sz_probes = ptrtoint ptr getelementptr ([16 x %struct.DdcProbe], ptr null, i64 1) to i64
  %probes = call ptr @lml_alloc_zero(i64 %sz_probes)
  %pr_ok = icmp ne ptr %probes, null
  br i1 %pr_ok, label %hloop, label %fail

hloop:
  %hi = phi i32 [ 0, %alloc_probes ], [ %hi1, %hnext ]
  %pcnt = phi i32 [ 0, %alloc_probes ], [ %pcnt_next, %hnext ]
  %hi64 = zext i32 %hi to i64
  %hmp = getelementptr %struct.HmonList, ptr %hlist, i64 0, i32 1, i64 %hi64
  %hm = load ptr, ptr %hmp, align 8

  ; Read GDI device name via GetMonitorInfoW(MONITORINFOEXW, cbSize=104)
  %zm = call ptr @memset(ptr %mi, i32 0, i64 104)
  store i32 104, ptr %mi, align 4
  %gmi = call i32 @GetMonitorInfoW(ptr %hm, ptr %mi)
  %has_mi = icmp ne i32 %gmi, 0
  %szdev = getelementptr i8, ptr %mi, i64 40
  store i16 0, ptr %gdi_norm, align 2
  br i1 %has_mi, label %norm_gdi, label %query_phys

norm_gdi:
  call void @mon_normalize_gdi(ptr %gdi_norm, i32 48, ptr %szdev)
  %cov = call i32 @active_paths_gdi_covered_by_wmi(ptr %ap, ptr %gdi_norm, ptr %wmi_mons, i32 %wmi_count)
  %is_cov = icmp ne i32 %cov, 0
  br i1 %is_cov, label %hnext_skip, label %query_phys

hnext_skip:
  br label %hnext

query_phys:
  store i32 0, ptr %phys_cnt, align 4
  %gn_ok = call i32 @GetNumberOfPhysicalMonitorsFromHMONITOR(ptr %hm, ptr %phys_cnt)
  %gn_good = icmp ne i32 %gn_ok, 0
  br i1 %gn_good, label %check_nphys, label %warn_h

warn_h:
  %w0 = load i32, ptr %out_warnings, align 4
  %w1 = add i32 %w0, 1
  store i32 %w1, ptr %out_warnings, align 4
  br label %hnext

check_nphys:
  %np0 = load i32, ptr %phys_cnt, align 4
  %np_z = icmp eq i32 %np0, 0
  br i1 %np_z, label %hnext, label %get_phys

get_phys:
  %np64 = zext i32 %np0 to i64
  %pbytes = mul i64 %np64, 264
  %pm_arr = call ptr @lml_alloc_zero(i64 %pbytes)
  %pm_ok = icmp ne ptr %pm_arr, null
  br i1 %pm_ok, label %call_gp, label %warn_h
call_gp:
  %gp_ok = call i32 @GetPhysicalMonitorsFromHMONITOR(ptr %hm, i32 %np0, ptr %pm_arr)
  %gp_good = icmp ne i32 %gp_ok, 0
  br i1 %gp_good, label %ploop, label %gp_fail

gp_fail:
  call void @lml_free(ptr %pm_arr)
  br label %warn_h

ploop:
  %pj = phi i32 [ 0, %call_gp ], [ %pj1, %pnext ]
  %cur_pc = phi i32 [ %pcnt, %call_gp ], [ %cur_pc_next, %pnext ]
  %pj64 = zext i32 %pj to i64
  %pmoff = mul i64 %pj64, 264
  %pm_el = getelementptr i8, ptr %pm_arr, i64 %pmoff
  %hphys = load ptr, ptr %pm_el, align 8
  %pdesc = getelementptr i8, ptr %pm_el, i64 8

  %can_add = icmp slt i32 %cur_pc, 16
  br i1 %can_add, label %fill_probe, label %drop_extra

drop_extra:
  call void @ddc_destroy_handle(ptr %hphys)
  br label %pnext

fill_probe:
  %cp64 = zext i32 %cur_pc to i64
  %pr = getelementptr %struct.DdcProbe, ptr %probes, i64 %cp64
  %pr_hm = getelementptr %struct.DdcProbe, ptr %pr, i64 0, i32 0
  %pr_gr = getelementptr %struct.DdcProbe, ptr %pr, i64 0, i32 1, i64 0
  %pr_gn = getelementptr %struct.DdcProbe, ptr %pr, i64 0, i32 2, i64 0
  %pr_ix = getelementptr %struct.DdcProbe, ptr %pr, i64 0, i32 3
  %pr_hp = getelementptr %struct.DdcProbe, ptr %pr, i64 0, i32 4
  %pr_ds = getelementptr %struct.DdcProbe, ptr %pr, i64 0, i32 5, i64 0
  %pr_ap = getelementptr %struct.DdcProbe, ptr %pr, i64 0, i32 6

  store ptr %hm, ptr %pr_hm, align 8
  br i1 %has_mi, label %cp_graw, label %clr_graw
cp_graw:
  %cg1 = call i32 @lml_wstr_copy(ptr %pr_gr, i32 48, ptr %szdev)
  br label %cp_rest
clr_graw:
  store i16 0, ptr %pr_gr, align 2
  br label %cp_rest
cp_rest:
  %cg2 = call i32 @lml_wstr_copy(ptr %pr_gn, i32 48, ptr %gdi_norm)
  store i32 %pj, ptr %pr_ix, align 4
  store ptr %hphys, ptr %pr_hp, align 8
  %cg3 = call i32 @lml_wstr_copy(ptr %pr_ds, i32 128, ptr %pdesc)
  store ptr %ap, ptr %pr_ap, align 8
  %cur_pc1 = add i32 %cur_pc, 1
  br label %pnext

pnext:
  %cur_pc_next = phi i32 [ %cur_pc, %drop_extra ], [ %cur_pc1, %cp_rest ]
  %pj1 = add i32 %pj, 1
  %more_p = icmp ult i32 %pj1, %np0
  br i1 %more_p, label %ploop, label %free_pm

free_pm:
  call void @lml_free(ptr %pm_arr)
  br label %hnext

hnext:
  %pcnt_next = phi i32 [ %pcnt, %hnext_skip ], [ %pcnt, %warn_h ], [ %pcnt, %check_nphys ], [ %cur_pc_next, %free_pm ]
  %hi1 = add i32 %hi, 1
  %more_h = icmp slt i32 %hi1, %hcnt
  br i1 %more_h, label %hloop, label %run_probes

run_probes:
  %no_probes = icmp sle i32 %pcnt_next, 0
  br i1 %no_probes, label %free_probes, label %check_par

check_par:
  %gt1 = icmp sgt i32 %pcnt_next, 1
  br i1 %gt1, label %spawn_init, label %run_zero

spawn_init:
  br label %spawn_loop
spawn_loop:
  %ti = phi i32 [ 1, %spawn_init ], [ %ti1, %spawn_next ]
  %ti64 = zext i32 %ti to i64
  %pr_t = getelementptr %struct.DdcProbe, ptr %probes, i64 %ti64
  %th = call ptr @CreateThread(ptr null, i64 0, ptr @ddc_probe_one, ptr %pr_t, i32 0, ptr null)
  %tslot = getelementptr [16 x ptr], ptr %threads, i64 0, i64 %ti64
  store ptr %th, ptr %tslot, align 8
  %th_null = icmp eq ptr %th, null
  br i1 %th_null, label %run_inline, label %spawn_next
run_inline:
  %ir = call i32 @ddc_probe_one(ptr %pr_t)
  br label %spawn_next
spawn_next:
  %ti1 = add i32 %ti, 1
  %more_t = icmp slt i32 %ti1, %pcnt_next
  br i1 %more_t, label %spawn_loop, label %run_zero

run_zero:
  %r0 = call i32 @ddc_probe_one(ptr %probes)
  br i1 %gt1, label %join_loop, label %collect_res

join_loop:
  %ji = phi i32 [ 1, %run_zero ], [ %ji1, %join_next ]
  %ji64 = zext i32 %ji to i64
  %jslot = getelementptr [16 x ptr], ptr %threads, i64 0, i64 %ji64
  %jh = load ptr, ptr %jslot, align 8
  %j_ok = icmp ne ptr %jh, null
  br i1 %j_ok, label %do_join, label %join_next
do_join:
  %wres = call i32 @WaitForSingleObject(ptr %jh, i32 -1)
  %cres = call i32 @CloseHandle(ptr %jh)
  br label %join_next
join_next:
  %ji1 = add i32 %ji, 1
  %more_j = icmp slt i32 %ji1, %pcnt_next
  br i1 %more_j, label %join_loop, label %collect_res

collect_res:
  br label %cloop
cloop:
  %ci = phi i32 [ 0, %collect_res ], [ %ci1, %cnext ]
  %ci64 = zext i32 %ci to i64
  %pr_c = getelementptr %struct.DdcProbe, ptr %probes, i64 %ci64
  %stp = getelementptr %struct.DdcProbe, ptr %pr_c, i64 0, i32 7
  %st = load i32, ptr %stp, align 4
  %is_ok = icmp eq i32 %st, 1
  br i1 %is_ok, label %add_mon, label %check_warn

add_mon:
  %oc = load i32, ptr %out_count, align 4
  %can_o = icmp slt i32 %oc, 16
  br i1 %can_o, label %copy_mon, label %drop_overflow
copy_mon:
  %o64 = zext i32 %oc to i64
  %dst_m = getelementptr %struct.HwMonitor, ptr %out_mons, i64 %o64
  %src_m = getelementptr %struct.DdcProbe, ptr %pr_c, i64 0, i32 8
  %sz_hw = ptrtoint ptr getelementptr (%struct.HwMonitor, ptr null, i64 1) to i64
  %cp = call ptr @memcpy(ptr %dst_m, ptr %src_m, i64 %sz_hw)
  %oc1 = add i32 %oc, 1
  store i32 %oc1, ptr %out_count, align 4
  br label %cnext
drop_overflow:
  %ov_hp = getelementptr %struct.DdcProbe, ptr %pr_c, i64 0, i32 8, i32 4
  %ov_h = load ptr, ptr %ov_hp, align 8
  call void @ddc_destroy_handle(ptr %ov_h)
  br label %cnext

check_warn:
  %is_w = icmp slt i32 %st, 0
  br i1 %is_w, label %inc_w, label %cnext
inc_w:
  %wc0 = load i32, ptr %out_warnings, align 4
  %wc1 = add i32 %wc0, 1
  store i32 %wc1, ptr %out_warnings, align 4
  br label %cnext

cnext:
  %ci1 = add i32 %ci, 1
  %more_c = icmp slt i32 %ci1, %pcnt_next
  br i1 %more_c, label %cloop, label %free_probes

free_probes:
  call void @lml_free(ptr %probes)
  br label %ret_ok
ret_ok:
  ret i32 1
fail:
  ret i32 0
}

define internal i32 @ddc_set_brightness(ptr %hw_mon, i32 %percent) nounwind {
entry:
  %hp_p = getelementptr %struct.HwMonitor, ptr %hw_mon, i64 0, i32 4
  %min_p = getelementptr %struct.HwMonitor, ptr %hw_mon, i64 0, i32 5
  %max_p = getelementptr %struct.HwMonitor, ptr %hw_mon, i64 0, i32 6
  %h = load ptr, ptr %hp_p, align 8
  %mn = load i32, ptr %min_p, align 4
  %mx = load i32, ptr %max_p, align 4
  %raw = call i32 @mon_percent_to_raw(i32 %percent, i32 %mn, i32 %mx)
  %ok = call i32 @SetMonitorBrightness(ptr %h, i32 %raw)
  %good = icmp ne i32 %ok, 0
  %r = zext i1 %good to i32
  ret i32 %r
}

; ============================================================================
; Combined Discovery & Parallel Apply
; ============================================================================

define internal i32 @disc_contains_id(ptr %res, ptr %id_w) nounwind {
entry:
  %cntp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 0
  %cnt = load i32, ptr %cntp, align 4
  %empty = icmp sle i32 %cnt, 0
  br i1 %empty, label %no, label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %i64 = zext i32 %i to i64
  %idp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 3, i64 %i64, i32 0, i64 0
  %eq = call i32 @lml_wstr_eq(ptr %idp, ptr %id_w)
  %hit = icmp ne i32 %eq, 0
  br i1 %hit, label %yes, label %next
next:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %loop, label %no
yes:
  ret i32 1
no:
  ret i32 0
}

define internal void @disc_merge_list(ptr %res, ptr %src_mons, i32 %src_cnt) nounwind {
entry:
  %empty = icmp sle i32 %src_cnt, 0
  br i1 %empty, label %done, label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %i64 = zext i32 %i to i64
  %m = getelementptr %struct.HwMonitor, ptr %src_mons, i64 %i64
  %idp = getelementptr %struct.HwMonitor, ptr %m, i64 0, i32 0, i64 0
  %dup = call i32 @disc_contains_id(ptr %res, ptr %idp)
  %cntp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 0
  %cnt = load i32, ptr %cntp, align 4
  %not_dup = icmp eq i32 %dup, 0
  %room = icmp slt i32 %cnt, 16
  %can = and i1 %not_dup, %room
  br i1 %can, label %copy_it, label %drop_it
copy_it:
  %c64 = zext i32 %cnt to i64
  %dst = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 3, i64 %c64
  %sz_hw = ptrtoint ptr getelementptr (%struct.HwMonitor, ptr null, i64 1) to i64
  %cp = call ptr @memcpy(ptr %dst, ptr %m, i64 %sz_hw)
  %cnt1 = add i32 %cnt, 1
  store i32 %cnt1, ptr %cntp, align 4
  br label %next
drop_it:
  ; Destroy duplicate/overflow DDC handle if any
  %kp = getelementptr %struct.HwMonitor, ptr %m, i64 0, i32 8
  %kd = load i32, ptr %kp, align 4
  %is_ddc = icmp eq i32 %kd, 0
  br i1 %is_ddc, label %rel_h, label %next
rel_h:
  %hp = getelementptr %struct.HwMonitor, ptr %m, i64 0, i32 4
  %h = load ptr, ptr %hp, align 8
  call void @ddc_destroy_handle(ptr %h)
  br label %next
next:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %src_cnt
  br i1 %more, label %loop, label %done
done:
  ret void
}

define internal void @discover_all(ptr %svc_slot, ptr %insig_slot, ptr %pnp_cache_slot, ptr %res) nounwind {
entry:
  %wmi_cnt = alloca i32, align 4
  %ddc_cnt = alloca i32, align 4
  %warns = alloca i32, align 4
  store i32 0, ptr %wmi_cnt, align 4
  store i32 0, ptr %ddc_cnt, align 4
  store i32 0, ptr %warns, align 4

  %sz_res = ptrtoint ptr getelementptr (%struct.DiscoveryResult, ptr null, i64 1) to i64
  %z0 = call ptr @memset(ptr %res, i32 0, i64 %sz_res)

  %sz_ap = ptrtoint ptr getelementptr (%struct.ActivePaths, ptr null, i64 1) to i64
  %ap = call ptr @lml_alloc_zero(i64 %sz_ap)
  %sz_hw16 = ptrtoint ptr getelementptr ([16 x %struct.HwMonitor], ptr null, i64 1) to i64
  %wmi_mons = call ptr @lml_alloc_zero(i64 %sz_hw16)
  %ddc_mons = call ptr @lml_alloc_zero(i64 %sz_hw16)
  %ok_ap_p = icmp ne ptr %ap, null
  %ok_wm_p = icmp ne ptr %wmi_mons, null
  %ok_dm_p = icmp ne ptr %ddc_mons, null
  %ok_p12 = and i1 %ok_ap_p, %ok_wm_p
  %ok_all_p = and i1 %ok_p12, %ok_dm_p
  br i1 %ok_all_p, label %query_ap, label %oom_free

oom_free:
  call void @lml_free(ptr %ddc_mons)
  call void @lml_free(ptr %wmi_mons)
  call void @lml_free(ptr %ap)
  ret void

query_ap:
  %ap_ok = call i32 @active_paths_query(ptr %ap)
  %ap_bad = icmp eq i32 %ap_ok, 0
  br i1 %ap_bad, label %inc_ap_w, label %run_backends
inc_ap_w:
  store i32 1, ptr %warns, align 4
  br label %run_backends

run_backends:
  ; 1. WMI first so DDC skips panels controlled by WMI
  %w_ok = call i32 @wmi_discover(ptr %svc_slot, ptr %insig_slot, ptr %pnp_cache_slot, ptr %ap, ptr %wmi_mons, ptr %wmi_cnt, ptr %warns)
  %wc = load i32, ptr %wmi_cnt, align 4

  ; 2. DDC/CI second
  %d_ok = call i32 @ddc_discover(ptr %ap, ptr %wmi_mons, i32 %wc, ptr %ddc_mons, ptr %ddc_cnt, ptr %warns)
  %dc = load i32, ptr %ddc_cnt, align 4

  ; Merge DDC first, then WMI (matches monbcon ordering)
  call void @disc_merge_list(ptr %res, ptr %ddc_mons, i32 %dc)
  call void @disc_merge_list(ptr %res, ptr %wmi_mons, i32 %wc)

  %any_ok = or i32 %w_ok, %d_ok
  %w_total = load i32, ptr %warns, align 4
  %w_fail_add = icmp eq i32 %w_ok, 0
  %d_fail_add = icmp eq i32 %d_ok, 0
  %wf1 = zext i1 %w_fail_add to i32
  %df1 = zext i1 %d_fail_add to i32
  %w_sum1 = add i32 %w_total, %wf1
  %w_sum2 = add i32 %w_sum1, %df1

  %wp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 1
  %sp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 2
  store i32 %w_sum2, ptr %wp, align 4
  store i32 %any_ok, ptr %sp, align 4

  call void @lml_free(ptr %ddc_mons)
  call void @lml_free(ptr %wmi_mons)
  call void @lml_free(ptr %ap)
  ret void
}

; Smoke test / standalone helper: discovers monitors, populates snaps, and destroys handles.
define dso_local i32 @mon_discover_once(ptr %out_snaps, ptr %out_count) nounwind {
entry:
  %svc = alloca ptr, align 8
  %pnp_cache = alloca ptr, align 8
  store ptr null, ptr %svc, align 8
  store ptr null, ptr %pnp_cache, align 8
  %co = call i32 @CoInitializeEx(ptr null, i32 0)
  %sz_res = ptrtoint ptr getelementptr (%struct.DiscoveryResult, ptr null, i64 1) to i64
  %res = call ptr @lml_alloc_zero(i64 %sz_res)
  %res_ok = icmp ne ptr %res, null
  br i1 %res_ok, label %run_disc, label %oom_ret

oom_ret:
  store i32 0, ptr %out_count, align 4
  %co_oom = icmp sge i32 %co, 0
  br i1 %co_oom, label %oom_uninit, label %oom_ret0
oom_uninit:
  call void @CoUninitialize()
  br label %oom_ret0
oom_ret0:
  ret i32 0

run_disc:
  call void @discover_all(ptr %svc, ptr null, ptr %pnp_cache, ptr %res)

  %cntp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 0
  %cnt = load i32, ptr %cntp, align 4
  %okp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 2
  %any_ok = load i32, ptr %okp, align 4
  store i32 %cnt, ptr %out_count, align 4
  %empty = icmp sle i32 %cnt, 0
  br i1 %empty, label %cleanup, label %copy_loop

copy_loop:
  %i = phi i32 [ 0, %run_disc ], [ %i1, %copy_loop ]
  %i64 = zext i32 %i to i64
  %src_id = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 3, i64 %i64, i32 0, i64 0
  %src_nm = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 3, i64 %i64, i32 1, i64 0
  %src_br = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 3, i64 %i64, i32 7
  %dst_id = getelementptr %struct.SnapshotItem, ptr %out_snaps, i64 %i64, i32 0, i64 0
  %dst_nm = getelementptr %struct.SnapshotItem, ptr %out_snaps, i64 %i64, i32 1, i64 0
  %dst_br = getelementptr %struct.SnapshotItem, ptr %out_snaps, i64 %i64, i32 2
  %c1 = call i32 @lml_wstr_copy(ptr %dst_id, i32 160, ptr %src_id)
  %c2 = call i32 @lml_wstr_copy(ptr %dst_nm, i32 128, ptr %src_nm)
  %bv = load i32, ptr %src_br, align 4
  store i32 %bv, ptr %dst_br, align 4
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %copy_loop, label %cleanup

cleanup:
  %mons_p = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 3, i64 0
  call void @hw_monitors_destroy(ptr %mons_p, i32 %cnt)
  call void @lml_free(ptr %res)
  %pc_p = load ptr, ptr %pnp_cache, align 8
  call void @lml_free(ptr %pc_p)
  %svc_p = load ptr, ptr %svc, align 8
  call void @com_release(ptr %svc_p)
  %co_ok = icmp sge i32 %co, 0
  br i1 %co_ok, label %do_uninit, label %ret_it
do_uninit:
  call void @CoUninitialize()
  br label %ret_it
ret_it:
  ret i32 %any_ok
}

; ============================================================================
; Worker State Refresh & Apply
; ============================================================================

define internal void @worker_do_refresh(ptr %st, ptr %ev) nounwind {
entry:
  %sz_res = ptrtoint ptr getelementptr (%struct.DiscoveryResult, ptr null, i64 1) to i64
  %res = call ptr @lml_alloc_zero(i64 %sz_res)
  %res_ok = icmp ne ptr %res, null
  br i1 %res_ok, label %run_disc, label %failed_oom

failed_oom:
  %ev_rok0 = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 6
  store i32 0, ptr %ev_rok0, align 4
  %ev_err0 = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 10, i64 0
  %ce0 = call i32 @lml_wstr_copy(ptr %ev_err0, i32 160, ptr @w_err_disc)
  ret void

run_disc:
  %svc_slot = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 2
  %insig_slot = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 5
  %pnp_slot = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 4
  call void @discover_all(ptr %svc_slot, ptr %insig_slot, ptr %pnp_slot, ptr %res)

  %okp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 2
  %any_ok = load i32, ptr %okp, align 4
  %succeeded = icmp ne i32 %any_ok, 0
  br i1 %succeeded, label %apply_new, label %failed

failed:
  %ev_rok = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 6
  store i32 0, ptr %ev_rok, align 4
  %ev_err = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 10, i64 0
  %ce = call i32 @lml_wstr_copy(ptr %ev_err, i32 160, ptr @w_err_disc)
  %new_cnt_f = load i32, ptr %res, align 4
  %new_mons_f = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 3, i64 0
  call void @hw_monitors_destroy(ptr %new_mons_f, i32 %new_cnt_f)
  call void @lml_free(ptr %res)
  ret void

apply_new:
  ; Destroy old monitors, swap in new ones (copy only active count)
  %old_cntp = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 0
  %old_cnt = load i32, ptr %old_cntp, align 4
  %old_mons = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 3, i64 0
  call void @hw_monitors_destroy(ptr %old_mons, i32 %old_cnt)

  %new_cntp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 0
  %new_cnt0 = load i32, ptr %new_cntp, align 4
  %new_cnt = call i32 @lml_iclamp(i32 %new_cnt0, i32 0, i32 16)
  %has_new = icmp sgt i32 %new_cnt, 0
  br i1 %has_new, label %copy_mons, label %after_copy

copy_mons:
  %new_mons = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 3, i64 0
  %sz_hw1 = ptrtoint ptr getelementptr (%struct.HwMonitor, ptr null, i64 1) to i64
  %nc64 = zext i32 %new_cnt to i64
  %cp_bytes = mul i64 %sz_hw1, %nc64
  %cp = call ptr @memcpy(ptr %old_mons, ptr %new_mons, i64 %cp_bytes)
  br label %after_copy

after_copy:
  store i32 %new_cnt, ptr %old_cntp, align 4

  ; Increment generation (minimum 1)
  %genp = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 1
  %gen0 = load i64, ptr %genp, align 8
  %gen1 = add i64 %gen0, 1
  %gen_z = icmp eq i64 %gen1, 0
  %gen2 = select i1 %gen_z, i64 1, i64 %gen1
  store i64 %gen2, ptr %genp, align 8

  ; Populate MonitorEvent
  %ev_gen = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 2
  %ev_rok2 = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 6
  %ev_sc = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 7
  %ev_wc = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 9
  store i64 %gen2, ptr %ev_gen, align 8
  store i32 1, ptr %ev_rok2, align 4
  store i32 %new_cnt, ptr %ev_sc, align 4
  %wp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 1
  %wc = load i32, ptr %wp, align 4
  store i32 %wc, ptr %ev_wc, align 4

  %empty = icmp sle i32 %new_cnt, 0
  br i1 %empty, label %done_free, label %sloop

sloop:
  %i = phi i32 [ 0, %after_copy ], [ %i1, %sloop ]
  %i64 = zext i32 %i to i64
  %sid = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 3, i64 %i64, i32 0, i64 0
  %snm = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 3, i64 %i64, i32 1, i64 0
  %sbr = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 3, i64 %i64, i32 7
  %did = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 8, i64 %i64, i32 0, i64 0
  %dnm = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 8, i64 %i64, i32 1, i64 0
  %dbr = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 8, i64 %i64, i32 2
  %c1 = call i32 @lml_wstr_copy(ptr %did, i32 160, ptr %sid)
  %c2 = call i32 @lml_wstr_copy(ptr %dnm, i32 128, ptr %snm)
  %bv = load i32, ptr %sbr, align 4
  store i32 %bv, ptr %dbr, align 4
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %new_cnt
  br i1 %more, label %sloop, label %done_free

done_free:
  call void @lml_free(ptr %res)
  ret void
}

define internal i32 @apply_ddc_job_proc(ptr %job) nounwind {
entry:
  %mp = getelementptr %struct.ApplyJob, ptr %job, i64 0, i32 0
  %rp = getelementptr %struct.ApplyJob, ptr %job, i64 0, i32 1
  %prvp = getelementptr %struct.ApplyJob, ptr %job, i64 0, i32 2
  %okp = getelementptr %struct.ApplyJob, ptr %job, i64 0, i32 3
  %hw = load ptr, ptr %mp, align 8
  %req = load i32, ptr %rp, align 4
  %brp = getelementptr %struct.HwMonitor, ptr %hw, i64 0, i32 7
  %cur_br = load i32, ptr %brp, align 4
  store i32 %cur_br, ptr %prvp, align 4
  %ok = call i32 @ddc_set_brightness(ptr %hw, i32 %req)
  store i32 %ok, ptr %okp, align 4
  %good = icmp ne i32 %ok, 0
  br i1 %good, label %upd_br, label %done
upd_br:
  store i32 %req, ptr %brp, align 4
  br label %done
done:
  ret i32 0
}

define internal i32 @worker_find_hw(ptr %st, ptr %id_w) nounwind {
entry:
  %cntp = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 0
  %cnt = load i32, ptr %cntp, align 4
  %empty = icmp sle i32 %cnt, 0
  br i1 %empty, label %nf, label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %i64 = zext i32 %i to i64
  %idp = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 3, i64 %i64, i32 0, i64 0
  %eq = call i32 @lml_wstr_eq(ptr %idp, ptr %id_w)
  %hit = icmp ne i32 %eq, 0
  br i1 %hit, label %found, label %next
found:
  ret i32 %i
next:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %loop, label %nf
nf:
  ret i32 -1
}

; Applies updates to current worker monitors (parallelizes DDC monitors when > 1).
define internal void @worker_do_apply(ptr %st, ptr %updates, i32 %ucnt_in, ptr %out_outcomes, ptr %out_count) nounwind {
entry:
  %jobs = alloca [16 x %struct.ApplyJob], align 8
  %job_idx = alloca [16 x i32], align 4
  %threads = alloca [16 x ptr], align 8

  %ucnt = call i32 @lml_iclamp(i32 %ucnt_in, i32 0, i32 16)
  store i32 %ucnt, ptr %out_count, align 4
  %empty = icmp sle i32 %ucnt, 0
  br i1 %empty, label %done, label %prep

prep:
  %genp = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 1
  %cur_gen = load i64, ptr %genp, align 8
  %svc_slot = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 2
  %insig_slot = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 5
  br label %loop

loop:
  %i = phi i32 [ 0, %prep ], [ %i1, %next ]
  %ddc_n = phi i32 [ 0, %prep ], [ %ddc_next, %next ]
  %has_dup = phi i1 [ false, %prep ], [ %dup_next, %next ]
  %i64 = zext i32 %i to i64
  %ugp = getelementptr %struct.BrightnessUpdate, ptr %updates, i64 %i64, i32 0
  %uid = getelementptr %struct.BrightnessUpdate, ptr %updates, i64 %i64, i32 1, i64 0
  %uvp = getelementptr %struct.BrightnessUpdate, ptr %updates, i64 %i64, i32 2
  %ugen = load i64, ptr %ugp, align 8
  %uval0 = load i32, ptr %uvp, align 4
  %uval = call i32 @lml_iclamp(i32 %uval0, i32 0, i32 100)

  ; Pre-fill outcome skeleton
  %ogp = getelementptr %struct.ApplyOutcome, ptr %out_outcomes, i64 %i64, i32 0
  %oid = getelementptr %struct.ApplyOutcome, ptr %out_outcomes, i64 %i64, i32 1, i64 0
  %oreq = getelementptr %struct.ApplyOutcome, ptr %out_outcomes, i64 %i64, i32 2
  %oeff = getelementptr %struct.ApplyOutcome, ptr %out_outcomes, i64 %i64, i32 3
  %oheff = getelementptr %struct.ApplyOutcome, ptr %out_outcomes, i64 %i64, i32 4
  %ofail = getelementptr %struct.ApplyOutcome, ptr %out_outcomes, i64 %i64, i32 5
  store i64 %ugen, ptr %ogp, align 8
  %c1 = call i32 @lml_wstr_copy(ptr %oid, i32 160, ptr %uid)
  store i32 %uval, ptr %oreq, align 4
  store i32 0, ptr %oeff, align 4
  store i32 0, ptr %oheff, align 4
  store i32 1, ptr %ofail, align 4

  ; Reject stale generation or unknown monitor
  %gen_ok = icmp eq i64 %ugen, %cur_gen
  br i1 %gen_ok, label %find_mon, label %next

find_mon:
  %row = call i32 @worker_find_hw(ptr %st, ptr %uid)
  %found = icmp sge i32 %row, 0
  br i1 %found, label %check_kind, label %next

check_kind:
  %r64 = zext i32 %row to i64
  %hw = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 3, i64 %r64
  %prev_p = getelementptr %struct.HwMonitor, ptr %hw, i64 0, i32 7
  %prev = load i32, ptr %prev_p, align 4
  %kp = getelementptr %struct.HwMonitor, ptr %hw, i64 0, i32 8
  %kind = load i32, ptr %kp, align 4
  %is_wmi = icmp ne i32 %kind, 0
  br i1 %is_wmi, label %do_wmi, label %queue_ddc

do_wmi:
  %wp = getelementptr %struct.HwMonitor, ptr %hw, i64 0, i32 3, i64 0
  %wok = call i32 @wmi_set_brightness(ptr %svc_slot, ptr %insig_slot, ptr %wp, i32 %uval)
  %wgood = icmp ne i32 %wok, 0
  %eff_w = select i1 %wgood, i32 %uval, i32 %prev
  %fail_w = select i1 %wgood, i32 0, i32 1
  br i1 %wgood, label %wmi_upd, label %wmi_store
wmi_upd:
  store i32 %uval, ptr %prev_p, align 4
  br label %wmi_store
wmi_store:
  store i32 %eff_w, ptr %oeff, align 4
  store i32 1, ptr %oheff, align 4
  store i32 %fail_w, ptr %ofail, align 4
  br label %next

queue_ddc:
  %has_prev_d = icmp sgt i32 %ddc_n, 0
  %no_dup_yet = xor i1 %has_dup, true
  %chk_dup = and i1 %has_prev_d, %no_dup_yet
  br i1 %chk_dup, label %dup_loop, label %store_ddc_job

dup_loop:
  %dk = phi i32 [ 0, %queue_ddc ], [ %dk1, %dup_next_it ]
  %dk64 = zext i32 %dk to i64
  %dhwp = getelementptr [16 x %struct.ApplyJob], ptr %jobs, i64 0, i64 %dk64, i32 0
  %dhw = load ptr, ptr %dhwp, align 8
  %same_hw = icmp eq ptr %dhw, %hw
  br i1 %same_hw, label %store_ddc_job, label %dup_next_it

dup_next_it:
  %dk1 = add i32 %dk, 1
  %dmore = icmp slt i32 %dk1, %ddc_n
  br i1 %dmore, label %dup_loop, label %store_ddc_job

store_ddc_job:
  %dup_after = phi i1 [ %has_dup, %queue_ddc ], [ true, %dup_loop ], [ false, %dup_next_it ]
  %d64 = zext i32 %ddc_n to i64
  %jp = getelementptr [16 x %struct.ApplyJob], ptr %jobs, i64 0, i64 %d64
  %j_hw = getelementptr %struct.ApplyJob, ptr %jp, i64 0, i32 0
  %j_req = getelementptr %struct.ApplyJob, ptr %jp, i64 0, i32 1
  %j_prv = getelementptr %struct.ApplyJob, ptr %jp, i64 0, i32 2
  %j_ok = getelementptr %struct.ApplyJob, ptr %jp, i64 0, i32 3
  store ptr %hw, ptr %j_hw, align 8
  store i32 %uval, ptr %j_req, align 4
  store i32 %prev, ptr %j_prv, align 4
  store i32 0, ptr %j_ok, align 4
  %ixp = getelementptr [16 x i32], ptr %job_idx, i64 0, i64 %d64
  store i32 %i, ptr %ixp, align 4
  %ddc_n1 = add i32 %ddc_n, 1
  br label %next

next:
  %ddc_next = phi i32 [ %ddc_n, %loop ], [ %ddc_n, %find_mon ], [ %ddc_n, %wmi_store ], [ %ddc_n1, %store_ddc_job ]
  %dup_next = phi i1 [ %has_dup, %loop ], [ %has_dup, %find_mon ], [ %has_dup, %wmi_store ], [ %dup_after, %store_ddc_job ]
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %ucnt
  br i1 %more, label %loop, label %run_ddc

run_ddc:
  %has_ddc = icmp sgt i32 %ddc_next, 0
  br i1 %has_ddc, label %check_ddc_par, label %done

check_ddc_par:
  %gt1 = icmp sgt i32 %ddc_next, 1
  %no_dup = xor i1 %dup_next, true
  %do_par = and i1 %gt1, %no_dup
  br i1 %do_par, label %d_spawn, label %d_seq

d_seq:
  %sq = phi i32 [ 0, %check_ddc_par ], [ %sq1, %d_seq ]
  %sq64 = zext i32 %sq to i64
  %jps = getelementptr [16 x %struct.ApplyJob], ptr %jobs, i64 0, i64 %sq64
  %rs = call i32 @apply_ddc_job_proc(ptr %jps)
  %sq1 = add i32 %sq, 1
  %smore = icmp slt i32 %sq1, %ddc_next
  br i1 %smore, label %d_seq, label %d_collect

d_spawn:
  %ti = phi i32 [ 1, %check_ddc_par ], [ %ti1, %d_snext ]
  %ti64 = zext i32 %ti to i64
  %jpt = getelementptr [16 x %struct.ApplyJob], ptr %jobs, i64 0, i64 %ti64
  %th = call ptr @CreateThread(ptr null, i64 0, ptr @apply_ddc_job_proc, ptr %jpt, i32 0, ptr null)
  %tsl = getelementptr [16 x ptr], ptr %threads, i64 0, i64 %ti64
  store ptr %th, ptr %tsl, align 8
  %tnull = icmp eq ptr %th, null
  br i1 %tnull, label %d_inline, label %d_snext
d_inline:
  %dr = call i32 @apply_ddc_job_proc(ptr %jpt)
  br label %d_snext
d_snext:
  %ti1 = add i32 %ti, 1
  %more_t = icmp slt i32 %ti1, %ddc_next
  br i1 %more_t, label %d_spawn, label %d_run0

d_run0:
  %r0 = call i32 @apply_ddc_job_proc(ptr %jobs)
  br label %d_join

d_join:
  %ji = phi i32 [ 1, %d_run0 ], [ %ji1, %d_jnext ]
  %ji64 = zext i32 %ji to i64
  %jsl = getelementptr [16 x ptr], ptr %threads, i64 0, i64 %ji64
  %jh = load ptr, ptr %jsl, align 8
  %jok = icmp ne ptr %jh, null
  br i1 %jok, label %do_dj, label %d_jnext
do_dj:
  %wr = call i32 @WaitForSingleObject(ptr %jh, i32 -1)
  %cr = call i32 @CloseHandle(ptr %jh)
  br label %d_jnext
d_jnext:
  %ji1 = add i32 %ji, 1
  %more_j = icmp slt i32 %ji1, %ddc_next
  br i1 %more_j, label %d_join, label %d_collect

d_collect:
  %ci = phi i32 [ 0, %d_seq ], [ 0, %d_jnext ], [ %ci1, %d_collect ]
  %ci64 = zext i32 %ci to i64
  %ixp2 = getelementptr [16 x i32], ptr %job_idx, i64 0, i64 %ci64
  %out_i = load i32, ptr %ixp2, align 4
  %oi64 = zext i32 %out_i to i64
  %jpc = getelementptr [16 x %struct.ApplyJob], ptr %jobs, i64 0, i64 %ci64
  %j_req_p = getelementptr %struct.ApplyJob, ptr %jpc, i64 0, i32 1
  %j_prv_p = getelementptr %struct.ApplyJob, ptr %jpc, i64 0, i32 2
  %j_ok_p = getelementptr %struct.ApplyJob, ptr %jpc, i64 0, i32 3
  %j_req2 = load i32, ptr %j_req_p, align 4
  %j_prv2 = load i32, ptr %j_prv_p, align 4
  %j_ok2 = load i32, ptr %j_ok_p, align 4
  %j_good = icmp ne i32 %j_ok2, 0
  %eff_d = select i1 %j_good, i32 %j_req2, i32 %j_prv2
  %fail_d = select i1 %j_good, i32 0, i32 1

  %oeff2 = getelementptr %struct.ApplyOutcome, ptr %out_outcomes, i64 %oi64, i32 3
  %oheff2 = getelementptr %struct.ApplyOutcome, ptr %out_outcomes, i64 %oi64, i32 4
  %ofail2 = getelementptr %struct.ApplyOutcome, ptr %out_outcomes, i64 %oi64, i32 5
  store i32 %eff_d, ptr %oeff2, align 4
  store i32 1, ptr %oheff2, align 4
  store i32 %fail_d, ptr %ofail2, align 4

  %ci1 = add i32 %ci, 1
  %more_c = icmp slt i32 %ci1, %ddc_next
  br i1 %more_c, label %d_collect, label %done

done:
  ret void
}

; ============================================================================
; Background Monitor Worker Thread & Queue API
; ============================================================================

define internal void @worker_push_event(ptr %w, ptr %ev) nounwind {
entry:
  %cs = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 0
  call void @EnterCriticalSection(ptr %cs)
  %ab_p = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 2
  %ab = load i32, ptr %ab_p, align 4
  %is_ab = icmp ne i32 %ab, 0
  br i1 %is_ab, label %drop_ab, label %push

drop_ab:
  call void @LeaveCriticalSection(ptr %cs)
  call void @lml_free(ptr %ev)
  ret void

push:
  %hp = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 7
  %tp = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 8
  %head = load i32, ptr %hp, align 4
  %tail = load i32, ptr %tp, align 4
  %tail1 = add i32 %tail, 1
  %tail_next = and i32 %tail1, 31
  %full = icmp eq i32 %tail_next, %head
  br i1 %full, label %drop_full, label %enqueue

drop_full:
  call void @LeaveCriticalSection(ptr %cs)
  call void @lml_free(ptr %ev)
  ret void

enqueue:
  %t64 = zext i32 %tail to i64
  %qslot = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 9, i64 %t64
  store ptr %ev, ptr %qslot, align 8
  store i32 %tail_next, ptr %tp, align 4
  call void @LeaveCriticalSection(ptr %cs)
  call void @app_post_wake(i32 5, i32 0, i32 0, i32 0) ; WAKE_MONITOR_EVENT = 5
  ret void
}

; Frees any remaining queued cmds/events, deletes CS, and frees MonitorWorker.
; Called exactly once by whichever side (worker or UI stop) acquires the lock second.
define internal void @worker_destroy_and_free(ptr %w) nounwind {
entry:
  %chp = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 4
  %ctp = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 5
  %ch0 = load i32, ptr %chp, align 4
  %ct0 = load i32, ptr %ctp, align 4
  br label %cmd_loop
cmd_loop:
  %ch = phi i32 [ %ch0, %entry ], [ %ch_next, %cmd_free ]
  %c_empty = icmp eq i32 %ch, %ct0
  br i1 %c_empty, label %ev_init, label %cmd_free
cmd_free:
  %c64 = zext i32 %ch to i64
  %cslot = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 6, i64 %c64
  %cmd = load ptr, ptr %cslot, align 8
  call void @lml_free(ptr %cmd)
  %ch1 = add i32 %ch, 1
  %ch_next = and i32 %ch1, 15
  br label %cmd_loop
ev_init:
  %ehp = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 7
  %etp = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 8
  %eh0 = load i32, ptr %ehp, align 4
  %et0 = load i32, ptr %etp, align 4
  br label %ev_loop
ev_loop:
  %eh = phi i32 [ %eh0, %ev_init ], [ %eh_next, %ev_free ]
  %e_empty = icmp eq i32 %eh, %et0
  br i1 %e_empty, label %del_cs, label %ev_free
ev_free:
  %e64 = zext i32 %eh to i64
  %eslot = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 9, i64 %e64
  %ev = load ptr, ptr %eslot, align 8
  call void @lml_free(ptr %ev)
  %eh1 = add i32 %eh, 1
  %eh_next = and i32 %eh1, 31
  br label %ev_loop
del_cs:
  %cs = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 0
  call void @DeleteCriticalSection(ptr %cs)
  call void @lml_free(ptr %w)
  ret void
}

define internal i32 @monitor_worker_thread(ptr %w) nounwind {
entry:
  %co = call i32 @CoInitializeEx(ptr null, i32 0) ; COINIT_MULTITHREADED
  %sz_st = ptrtoint ptr getelementptr (%struct.WorkerState, ptr null, i64 1) to i64
  %st = call ptr @lml_alloc_zero(i64 %sz_st)
  %cs = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 0
  %cv = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 1
  %ab_p = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 2
  %chp = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 4
  %ctp = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 5
  %st_ok = icmp ne ptr %st, null
  br i1 %st_ok, label %wait_loop, label %uninit_com

wait_loop:
  call void @EnterCriticalSection(ptr %cs)
  br label %check_cond

check_cond:
  %ab = load i32, ptr %ab_p, align 4
  %is_ab = icmp ne i32 %ab, 0
  br i1 %is_ab, label %unlock_exit, label %check_q

check_q:
  %ch = load i32, ptr %chp, align 4
  %ct = load i32, ptr %ctp, align 4
  %empty = icmp eq i32 %ch, %ct
  br i1 %empty, label %sleep_cv, label %pop_cmd

sleep_cv:
  %sl = call i32 @SleepConditionVariableCS(ptr %cv, ptr %cs, i32 -1)
  br label %check_cond

pop_cmd:
  %h64 = zext i32 %ch to i64
  %cslot = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 6, i64 %h64
  %cmd = load ptr, ptr %cslot, align 8
  store ptr null, ptr %cslot, align 8
  %ch1 = add i32 %ch, 1
  %ch_next = and i32 %ch1, 15
  store i32 %ch_next, ptr %chp, align 4
  call void @LeaveCriticalSection(ptr %cs)

  %ck_p = getelementptr %struct.MonitorCmd, ptr %cmd, i64 0, i32 0
  %cr_p = getelementptr %struct.MonitorCmd, ptr %cmd, i64 0, i32 1
  %cc_p = getelementptr %struct.MonitorCmd, ptr %cmd, i64 0, i32 2
  %ck = load i32, ptr %ck_p, align 4
  %req_id = load i64, ptr %cr_p, align 8
  %ucnt = load i32, ptr %cc_p, align 4
  %is_stop = icmp eq i32 %ck, 4
  br i1 %is_stop, label %free_stop, label %send_started

free_stop:
  call void @lml_free(ptr %cmd)
  br label %cleanup

send_started:
  ; Started only carries kind + req_id (16 bytes instead of full 15.2 KB struct)
  %sz_st_ev = ptrtoint ptr getelementptr (%struct.MonitorEvent, ptr null, i64 0, i32 2) to i64
  %ev_st = call ptr @lml_alloc_zero(i64 %sz_st_ev)
  %ev_st_ok = icmp ne ptr %ev_st, null
  br i1 %ev_st_ok, label %push_st, label %alloc_res_ev

push_st:
  store i32 1, ptr %ev_st, align 4 ; Started = 1
  %st_req = getelementptr %struct.MonitorEvent, ptr %ev_st, i64 0, i32 1
  store i64 %req_id, ptr %st_req, align 8
  call void @worker_push_event(ptr %w, ptr %ev_st)
  br label %alloc_res_ev

alloc_res_ev:
  ; Applied only needs fields 0..5 (~5.6 KB); Refreshed/ApplyThenRefresh needs full struct
  %is_app_only = icmp eq i32 %ck, 2
  %sz_app_ev = ptrtoint ptr getelementptr (%struct.MonitorEvent, ptr null, i64 0, i32 6) to i64
  %sz_full_ev = ptrtoint ptr getelementptr (%struct.MonitorEvent, ptr null, i64 1) to i64
  %sz_res_ev = select i1 %is_app_only, i64 %sz_app_ev, i64 %sz_full_ev
  %ev = call ptr @lml_alloc_zero(i64 %sz_res_ev)
  %ev_ok = icmp ne ptr %ev, null
  br i1 %ev_ok, label %init_res_ev, label %drop_cmd

drop_cmd:
  call void @lml_free(ptr %cmd)
  br label %wait_loop

init_res_ev:
  %ev_req = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 1
  store i64 %req_id, ptr %ev_req, align 8

  %is_ref = icmp eq i32 %ck, 1
  br i1 %is_ref, label %do_ref, label %check_app

do_ref:
  store i32 2, ptr %ev, align 4 ; Refreshed = 2
  call void @worker_do_refresh(ptr %st, ptr %ev)
  br label %finish_cmd

check_app:
  %upds = getelementptr %struct.MonitorCmd, ptr %cmd, i64 0, i32 3, i64 0
  %outs = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 5, i64 0
  %acntp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 4
  br i1 %is_app_only, label %do_app, label %do_app_ref

do_app:
  store i32 3, ptr %ev, align 4 ; Applied = 3
  %har1 = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 3
  store i32 1, ptr %har1, align 4
  call void @worker_do_apply(ptr %st, ptr %upds, i32 %ucnt, ptr %outs, ptr %acntp)
  br label %finish_cmd

do_app_ref:
  store i32 2, ptr %ev, align 4 ; Refreshed = 2
  %har2 = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 3
  store i32 1, ptr %har2, align 4
  call void @worker_do_apply(ptr %st, ptr %upds, i32 %ucnt, ptr %outs, ptr %acntp)
  call void @worker_do_refresh(ptr %st, ptr %ev)
  br label %finish_cmd

finish_cmd:
  call void @lml_free(ptr %cmd)
  call void @worker_push_event(ptr %w, ptr %ev)
  br label %wait_loop

unlock_exit:
  call void @LeaveCriticalSection(ptr %cs)
  br label %cleanup

cleanup:
  ; Destroy all hardware handles, PnP name cache & COM resources
  %cnt_p = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 0
  %cnt = load i32, ptr %cnt_p, align 4
  %mons = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 3, i64 0
  call void @hw_monitors_destroy(ptr %mons, i32 %cnt)
  %pnp_p = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 4
  %pnp_c = load ptr, ptr %pnp_p, align 8
  call void @lml_free(ptr %pnp_c)
  %svc_p = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 2
  %insig_p = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 5
  call void @wmi_drop_cached(ptr %svc_p, ptr %insig_p)
  call void @lml_free(ptr %st)
  br label %uninit_com
uninit_com:
  %co_ok = icmp sge i32 %co, 0
  br i1 %co_ok, label %do_uninit, label %mark_down
do_uninit:
  call void @CoUninitialize()
  br label %mark_down

mark_down:
  call void @EnterCriticalSection(ptr %cs)
  %sd_p = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 3
  store i32 1, ptr %sd_p, align 4
  %ab_end = load i32, ptr %ab_p, align 4
  call void @LeaveCriticalSection(ptr %cs)
  %is_ab_end = icmp ne i32 %ab_end, 0
  br i1 %is_ab_end, label %free_abandoned, label %wake_end
free_abandoned:
  call void @worker_destroy_and_free(ptr %w)
  br label %ret0
wake_end:
  call void @app_post_wake(i32 5, i32 0, i32 0, i32 0)
  br label %ret0
ret0:
  ret i32 0
}

define internal i32 @worker_push_cmd(i32 %kind, i64 %req_id, ptr %updates, i32 %ucnt_in) nounwind {
entry:
  %w = load ptr, ptr @g_active_worker, align 8
  %no_w = icmp eq ptr %w, null
  br i1 %no_w, label %fail, label %alloc

alloc:
  %ucnt = call i32 @lml_iclamp(i32 %ucnt_in, i32 0, i32 16)
  %sz_hdr = ptrtoint ptr getelementptr (%struct.MonitorCmd, ptr null, i64 0, i32 3, i64 0) to i64
  %sz_one = ptrtoint ptr getelementptr (%struct.BrightnessUpdate, ptr null, i64 1) to i64
  %u64 = zext i32 %ucnt to i64
  %bytes = mul i64 %sz_one, %u64
  %sz_cmd = add i64 %sz_hdr, %bytes
  %cmd = call ptr @lml_alloc_zero(i64 %sz_cmd)
  %cmd_ok = icmp ne ptr %cmd, null
  br i1 %cmd_ok, label %fill_cmd, label %fail

fill_cmd:
  store i32 %kind, ptr %cmd, align 4
  %rp = getelementptr %struct.MonitorCmd, ptr %cmd, i64 0, i32 1
  store i64 %req_id, ptr %rp, align 8
  %cp = getelementptr %struct.MonitorCmd, ptr %cmd, i64 0, i32 2
  store i32 %ucnt, ptr %cp, align 4
  %has_u = icmp sgt i32 %ucnt, 0
  %non_null = icmp ne ptr %updates, null
  %do_cp = and i1 %has_u, %non_null
  br i1 %do_cp, label %copy_u, label %enqueue

copy_u:
  %dst_u = getelementptr %struct.MonitorCmd, ptr %cmd, i64 0, i32 3, i64 0
  %mc = call ptr @memcpy(ptr %dst_u, ptr %updates, i64 %bytes)
  br label %enqueue

enqueue:
  %cs = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 0
  %cv = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 1
  call void @EnterCriticalSection(ptr %cs)
  %sd_p = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 3
  %sd = load i32, ptr %sd_p, align 4
  %is_down = icmp ne i32 %sd, 0
  br i1 %is_down, label %fail_unlock, label %check_room

check_room:
  %hp = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 4
  %tp = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 5
  %head = load i32, ptr %hp, align 4
  %tail = load i32, ptr %tp, align 4
  %tail1 = add i32 %tail, 1
  %tail_next = and i32 %tail1, 15
  %full = icmp eq i32 %tail_next, %head
  br i1 %full, label %fail_unlock, label %push_it

push_it:
  %t64 = zext i32 %tail to i64
  %slot = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 6, i64 %t64
  store ptr %cmd, ptr %slot, align 8
  store i32 %tail_next, ptr %tp, align 4
  call void @WakeConditionVariable(ptr %cv)
  call void @LeaveCriticalSection(ptr %cs)
  ret i32 1

fail_unlock:
  call void @LeaveCriticalSection(ptr %cs)
  call void @lml_free(ptr %cmd)
  br label %fail
fail:
  ret i32 0
}

define dso_local i32 @monitor_worker_start() nounwind {
entry:
  %sz_w = ptrtoint ptr getelementptr (%struct.MonitorWorker, ptr null, i64 1) to i64
  %w = call ptr @lml_alloc_zero(i64 %sz_w)
  %w_ok = icmp ne ptr %w, null
  br i1 %w_ok, label %init_w, label %ret0
ret0:
  ret i32 0
init_w:
  %cs = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 0
  %cv = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 1
  call void @InitializeCriticalSection(ptr %cs)
  call void @InitializeConditionVariable(ptr %cv)
  store ptr %w, ptr @g_active_worker, align 8
  %th = call ptr @CreateThread(ptr null, i64 0, ptr @monitor_worker_thread, ptr %w, i32 0, ptr null)
  %ok = icmp ne ptr %th, null
  br i1 %ok, label %good, label %bad
good:
  %cl = call i32 @CloseHandle(ptr %th)
  ret i32 1
bad:
  store ptr null, ptr @g_active_worker, align 8
  call void @DeleteCriticalSection(ptr %cs)
  call void @lml_free(ptr %w)
  ret i32 0
}

define dso_local void @monitor_worker_stop() nounwind {
entry:
  %w = load ptr, ptr @g_active_worker, align 8
  %no_w = icmp eq ptr %w, null
  br i1 %no_w, label %done, label %do_stop
do_stop:
  store ptr null, ptr @g_active_worker, align 8
  %cs = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 0
  %cv = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 1
  %ab_p = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 2
  %sd_p = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 3
  call void @EnterCriticalSection(ptr %cs)
  store i32 1, ptr %ab_p, align 4
  %was_sd = load i32, ptr %sd_p, align 4
  call void @WakeConditionVariable(ptr %cv)
  call void @LeaveCriticalSection(ptr %cs)
  %already_down = icmp ne i32 %was_sd, 0
  br i1 %already_down, label %free_now, label %done
free_now:
  call void @worker_destroy_and_free(ptr %w)
  br label %done
done:
  ret void
}

define dso_local i32 @monitor_worker_restart() nounwind {
entry:
  call void @monitor_worker_stop()
  %r = call i32 @monitor_worker_start()
  ret i32 %r
}

define dso_local i32 @monitor_worker_send_refresh(i64 %req_id) nounwind {
  %r = call i32 @worker_push_cmd(i32 1, i64 %req_id, ptr null, i32 0)
  ret i32 %r
}

define dso_local i32 @monitor_worker_send_apply(i64 %req_id, ptr %updates, i32 %count) nounwind {
  %r = call i32 @worker_push_cmd(i32 2, i64 %req_id, ptr %updates, i32 %count)
  ret i32 %r
}

define dso_local i32 @monitor_worker_send_apply_then_refresh(i64 %req_id, ptr %updates, i32 %count) nounwind {
  %r = call i32 @worker_push_cmd(i32 3, i64 %req_id, ptr %updates, i32 %count)
  ret i32 %r
}

; Pops one MonitorEvent* from the active worker queue (caller frees via mmb_free).
; Sets *out_disconnected = 1 if worker thread exited and queue is empty.
define dso_local ptr @monitor_worker_try_recv(ptr %out_disconnected) nounwind {
entry:
  store i32 0, ptr %out_disconnected, align 4
  %w = load ptr, ptr @g_active_worker, align 8
  %no_w = icmp eq ptr %w, null
  br i1 %no_w, label %disc, label %lock

disc:
  store i32 1, ptr %out_disconnected, align 4
  ret ptr null

lock:
  %cs = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 0
  call void @EnterCriticalSection(ptr %cs)
  %hp = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 7
  %tp = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 8
  %head = load i32, ptr %hp, align 4
  %tail = load i32, ptr %tp, align 4
  %empty = icmp eq i32 %head, %tail
  br i1 %empty, label %check_sd, label %pop

pop:
  %h64 = zext i32 %head to i64
  %slot = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 9, i64 %h64
  %ev = load ptr, ptr %slot, align 8
  store ptr null, ptr %slot, align 8
  %h1 = add i32 %head, 1
  %h_next = and i32 %h1, 31
  store i32 %h_next, ptr %hp, align 4
  call void @LeaveCriticalSection(ptr %cs)
  ret ptr %ev

check_sd:
  %sd_p = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 3
  %sd = load i32, ptr %sd_p, align 4
  call void @LeaveCriticalSection(ptr %cs)
  %is_sd = icmp ne i32 %sd, 0
  br i1 %is_sd, label %disc, label %ret_null

ret_null:
  ret ptr null
}


