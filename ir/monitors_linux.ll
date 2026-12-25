; monitors_linux.ll -- Linux multi-backend monitor discovery & brightness control:
;   1. KDE Plasma 6 PowerDevil D-Bus (org.kde.ScreenBrightness) -- primary on KDE,
;      supports internal & external DDC/CI monitors with zero I2C bus contention
;      and SuppressIndicator flag (1) so Plasma's OSD doesn't spam while sliding.
;   2. Linux sysfs backlight (/sys/class/backlight/*) with systemd-logind
;      Session.SetBrightness D-Bus (no root needed) + direct sysfs write fallback.
;   3. Direct Linux DDC/CI over /dev/i2c-* (EDID 0x50 probe + monitor name
;      descriptor 0xFC parsing + VCP 0x10 Luminance get/set) for GNOME/Sway/X11.
; Runs all hardware I/O on a dedicated POSIX pthread worker matching monitors.ll.

; ============================================================================
; Shared Types (must match state_layout.ll & monitors.ll)
; ============================================================================

%struct.LmlByteBuf = type { ptr, i32, i32 }
%struct.BrightnessUpdate = type { i64, [160 x i16], i32 }
%struct.ApplyOutcome = type { i64, [160 x i16], i32, i32, i32, i32 }
%struct.SnapshotItem = type { [160 x i16], [128 x i16], i32 }

; Event returned from monitor worker to UI thread (heap-allocated, caller frees via lml_free)
; 0: kind (1=Started, 2=Refreshed, 3=Applied)
; 1: request_id, 2: generation, 3: has_apply_report, 4: apply_count,
; 5: apply_outcomes[16], 6: refresh_ok, 7: snap_count, 8: snaps[16],
; 9: warning_count, 10: error_msg[160]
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

; Command queued to monitor worker (1=Refresh, 2=Apply, 3=ApplyThenRefresh, 4=Stop)
%struct.MonitorCmd = type { i32, i64, i32, [16 x %struct.BrightnessUpdate] }

; Linux hardware monitor record
; 0: id_w[160], 1: name_w[128], 2: path_u8[160], 3: sub_u8[64],
; 4: min_raw, 5: max_raw, 6: brightness (0..100), 7: kind (1=KDE, 2=Backlight, 3=DDC)
%struct.HwMonitorLinux = type {
  [160 x i16],
  [128 x i16],
  [160 x i8],
  [64 x i8],
  i32,
  i32,
  i32,
  i32
}

; Worker instance (heap-allocated so abandoned workers remain memory-safe)
; 0: pthread_mutex_t (64B), 1: pthread_cond_t (64B),
; 2: abandoned, 3: shutdown, 4: cmd_head, 5: cmd_tail, 6: cmd_queue[16],
; 7: ev_head, 8: ev_tail, 9: ev_queue[32]
%struct.MonitorWorker = type {
  [64 x i8],
  [64 x i8],
  i32,
  i32,
  i32,
  i32,
  [16 x ptr],
  i32,
  i32,
  [32 x ptr]
}

; Worker-owned state (heap-allocated on worker thread)
; 0: count, 1: generation, 2: session_bus (GDBusConnection*),
; 3: system_bus (GDBusConnection*), 4: monitors[16]
%struct.WorkerState = type {
  i32,
  i64,
  ptr,
  ptr,
  [16 x %struct.HwMonitorLinux]
}

; Parallel Linux DDC/CI apply job item
; 0: HwMonitorLinux*, 1: requested (0..100), 2: prev_brightness, 3: ok
%struct.DdcApplyJob = type { ptr, i32, i32, i32 }

; Discovery result scratch (heap-allocated)
; 0: count, 1: warnings, 2: any_succeeded, 3: monitors[16]
%struct.DiscoveryResult = type {
  i32,
  i32,
  i32,
  [16 x %struct.HwMonitorLinux]
}

; ============================================================================
; External Declarations
; ============================================================================

; lml/core & lml/fs
declare ptr @memset(ptr, i32, i64)
declare ptr @memcpy(ptr, ptr, i64)
declare ptr @lml_alloc_zero(i64)
declare void @lml_free(ptr)
declare i32 @lml_iclamp(i32, i32, i32)
declare i32 @lml_str_len(ptr)
declare i32 @lml_str_copy(ptr, i32, ptr)
declare i32 @lml_str_append(ptr, i32, ptr)
declare i32 @lml_wstr_copy(ptr, i32, ptr)
declare i32 @lml_wstr_eq(ptr, ptr)
declare i32 @lml_utf8_to_utf16_buf(ptr, i32, ptr, i32)
declare void @lml_buf_init(ptr)
declare void @lml_buf_free(ptr)
declare i32 @lml_buf_push_u32_dec(ptr, i32)
declare i32 @lml_fs_read_file_append_to_buf(ptr, ptr, i32, ptr)

; UI wakeup callback (defined in tray_main_linux.ll, stubbed in test_runner_linux.ll)
declare void @app_post_wake(i32, i32, i32, i32)

; POSIX libc & pthread
declare i32 @pthread_mutex_init(ptr, ptr)
declare i32 @pthread_mutex_destroy(ptr)
declare i32 @pthread_mutex_lock(ptr)
declare i32 @pthread_mutex_unlock(ptr)
declare i32 @pthread_cond_init(ptr, ptr)
declare i32 @pthread_cond_destroy(ptr)
declare i32 @pthread_cond_wait(ptr, ptr)
declare i32 @pthread_cond_signal(ptr)
declare i32 @pthread_create(ptr, ptr, ptr, ptr)
declare i32 @pthread_join(i64, ptr)
declare i32 @pthread_detach(i64)
declare ptr @opendir(ptr)
declare ptr @readdir(ptr)
declare i32 @closedir(ptr)
declare i32 @open(ptr, i32, ...)
declare i32 @close(i32)
declare i64 @read(i32, ptr, i64)
declare i64 @write(i32, ptr, i64)
declare i32 @ioctl(i32, i64, ...)
declare i32 @usleep(i32)

; GLib / GIO / GDBus
declare ptr @g_bus_get_sync(i32, ptr, ptr)
declare void @g_object_unref(ptr)
declare ptr @g_dbus_connection_call_sync(ptr, ptr, ptr, ptr, ptr, ptr, ptr, i32, i32, ptr, ptr)
declare ptr @g_variant_new_string(ptr)
declare ptr @g_variant_new_int32(i32)
declare ptr @g_variant_new_uint32(i32)
declare ptr @g_variant_new_tuple(ptr, i64)
declare ptr @g_variant_get_child_value(ptr, i64)
declare ptr @g_variant_get_variant(ptr)
declare ptr @g_variant_lookup_value(ptr, ptr, ptr)
declare i32 @g_variant_is_of_type(ptr, ptr)
declare i64 @g_variant_n_children(ptr)
declare ptr @g_variant_get_string(ptr, ptr)
declare i32 @g_variant_get_int32(ptr)
declare i32 @g_variant_get_boolean(ptr)
declare void @g_variant_unref(ptr)

; ============================================================================
; Constants & Globals
; ============================================================================

@g_active_worker = internal global ptr null, align 8

; KDE PowerDevil ScreenBrightness D-Bus
@s_kde_bus = private unnamed_addr constant [25 x i8] c"org.kde.ScreenBrightness\00", align 1
@s_kde_path = private unnamed_addr constant [26 x i8] c"/org/kde/ScreenBrightness\00", align 1
@s_kde_pfx = private unnamed_addr constant [27 x i8] c"/org/kde/ScreenBrightness/\00", align 1
@s_kde_disp_if = private unnamed_addr constant [33 x i8] c"org.kde.ScreenBrightness.Display\00", align 1
@s_dbus_props = private unnamed_addr constant [32 x i8] c"org.freedesktop.DBus.Properties\00", align 1
@s_m_get = private unnamed_addr constant [4 x i8] c"Get\00", align 1
@s_m_getall = private unnamed_addr constant [7 x i8] c"GetAll\00", align 1
@s_m_setbr = private unnamed_addr constant [14 x i8] c"SetBrightness\00", align 1
@s_p_names = private unnamed_addr constant [18 x i8] c"DisplaysDBusNames\00", align 1
@s_p_label = private unnamed_addr constant [6 x i8] c"Label\00", align 1
@s_p_br = private unnamed_addr constant [11 x i8] c"Brightness\00", align 1
@s_p_maxbr = private unnamed_addr constant [14 x i8] c"MaxBrightness\00", align 1
@s_p_int = private unnamed_addr constant [11 x i8] c"IsInternal\00", align 1

; systemd-logind D-Bus for backlight SetBrightness
@s_logind_bus = private unnamed_addr constant [23 x i8] c"org.freedesktop.login1\00", align 1
@s_logind_path = private unnamed_addr constant [37 x i8] c"/org/freedesktop/login1/session/auto\00", align 1
@s_logind_if = private unnamed_addr constant [31 x i8] c"org.freedesktop.login1.Session\00", align 1
@s_subsys_bl = private unnamed_addr constant [10 x i8] c"backlight\00", align 1

; GVariant type strings
@vt_v = private unnamed_addr constant [2 x i8] c"v\00", align 1
@vt_s = private unnamed_addr constant [2 x i8] c"s\00", align 1
@vt_i = private unnamed_addr constant [2 x i8] c"i\00", align 1
@vt_b = private unnamed_addr constant [2 x i8] c"b\00", align 1
@vt_as = private unnamed_addr constant [3 x i8] c"as\00", align 1

; Sysfs / dev paths & ID prefixes
@s_sys_bl = private unnamed_addr constant [21 x i8] c"/sys/class/backlight\00", align 1
@s_sys_bl_s = private unnamed_addr constant [22 x i8] c"/sys/class/backlight/\00", align 1
@s_f_maxbr = private unnamed_addr constant [16 x i8] c"/max_brightness\00", align 1
@s_f_actbr = private unnamed_addr constant [19 x i8] c"/actual_brightness\00", align 1
@s_f_br = private unnamed_addr constant [12 x i8] c"/brightness\00", align 1
@s_sys_i2c = private unnamed_addr constant [19 x i8] c"/sys/class/i2c-dev\00", align 1
@s_sys_i2c_s = private unnamed_addr constant [20 x i8] c"/sys/class/i2c-dev/\00", align 1
@s_f_name = private unnamed_addr constant [6 x i8] c"/name\00", align 1
@s_dev_pfx = private unnamed_addr constant [6 x i8] c"/dev/\00", align 1

@s_id_kde = private unnamed_addr constant [5 x i8] c"kde:\00", align 1
@s_id_bl = private unnamed_addr constant [4 x i8] c"bl:\00", align 1
@s_id_ddc = private unnamed_addr constant [5 x i8] c"ddc:\00", align 1
@s_builtin = private unnamed_addr constant [17 x i8] c"Built-in Display\00", align 1
@s_external = private unnamed_addr constant [17 x i8] c"External Display\00", align 1

; Non-display I2C adapter substrings to skip fast
@s_skip_smbus = private unnamed_addr constant [6 x i8] c"SMBus\00", align 1
@s_skip_syn = private unnamed_addr constant [9 x i8] c"Synopsys\00", align 1
@s_skip_dw = private unnamed_addr constant [11 x i8] c"DesignWare\00", align 1
@s_skip_hid = private unnamed_addr constant [4 x i8] c"HID\00", align 1

; ============================================================================
; Portable Math & EDID Helpers (exported for unit tests)
; ============================================================================

define dso_local i32 @mon_raw_to_percent(i32 %cur, i32 %min, i32 %max) nounwind {
entry:
  %le = icmp ule i32 %max, %min
  br i1 %le, label %deg, label %calc
deg:
  %gt0 = icmp ugt i32 %cur, 0
  %r0 = select i1 %gt0, i32 100, i32 0
  ret i32 %r0
calc:
  %lt_min = icmp ult i32 %cur, %min
  %c0 = select i1 %lt_min, i32 %min, i32 %cur
  %gt_max = icmp ugt i32 %c0, %max
  %c1 = select i1 %gt_max, i32 %max, i32 %c0
  %c64 = zext i32 %c1 to i64
  %mn64 = zext i32 %min to i64
  %mx64 = zext i32 %max to i64
  %span = sub i64 %mx64, %mn64
  %off = sub i64 %c64, %mn64
  %num0 = mul i64 %off, 100
  %half = lshr i64 %span, 1
  %num = add i64 %num0, %half
  %q = udiv i64 %num, %span
  %qi = trunc i64 %q to i32
  %cl = call i32 @lml_iclamp(i32 %qi, i32 0, i32 100)
  ret i32 %cl
}

define dso_local i32 @mon_percent_to_raw(i32 %pct_in, i32 %min, i32 %max) nounwind {
entry:
  %le = icmp ule i32 %max, %min
  br i1 %le, label %deg, label %calc
deg:
  ret i32 %min
calc:
  %pct = call i32 @lml_iclamp(i32 %pct_in, i32 0, i32 100)
  %p64 = zext i32 %pct to i64
  %mn64 = zext i32 %min to i64
  %mx64 = zext i32 %max to i64
  %span = sub i64 %mx64, %mn64
  %prod = mul i64 %span, %p64
  %rnd = add i64 %prod, 50
  %q = udiv i64 %rnd, 100
  %raw = add i64 %mn64, %q
  %r = trunc i64 %raw to i32
  ret i32 %r
}

; Extracts ASCII monitor name from EDID 1.3/1.4 descriptor tag 0xFC.
; Returns length written (>0) or 0 if not present / invalid EDID.
define dso_local i32 @mon_edid_extract_name(ptr %edid, i32 %len, ptr %out_u8, i32 %out_cap) nounwind {
entry:
  %ok1 = icmp ne ptr %edid, null
  %ok2 = icmp sge i32 %len, 128
  %ok3 = icmp ne ptr %out_u8, null
  %ok4 = icmp sgt i32 %out_cap, 1
  %a1 = and i1 %ok1, %ok2
  %a2 = and i1 %ok3, %ok4
  %ok = and i1 %a1, %a2
  br i1 %ok, label %chk_hdr, label %fail

chk_hdr:
  %b0 = load i8, ptr %edid, align 1
  %p1 = getelementptr i8, ptr %edid, i64 1
  %b1 = load i8, ptr %p1, align 1
  %p2 = getelementptr i8, ptr %edid, i64 2
  %b2 = load i8, ptr %p2, align 1
  %p3 = getelementptr i8, ptr %edid, i64 3
  %b3 = load i8, ptr %p3, align 1
  %p4 = getelementptr i8, ptr %edid, i64 4
  %b4 = load i8, ptr %p4, align 1
  %p5 = getelementptr i8, ptr %edid, i64 5
  %b5 = load i8, ptr %p5, align 1
  %p6 = getelementptr i8, ptr %edid, i64 6
  %b6 = load i8, ptr %p6, align 1
  %p7 = getelementptr i8, ptr %edid, i64 7
  %b7 = load i8, ptr %p7, align 1
  %h0 = icmp eq i8 %b0, 0
  %h1 = icmp eq i8 %b1, -1
  %h2 = icmp eq i8 %b2, -1
  %h3 = icmp eq i8 %b3, -1
  %h4 = icmp eq i8 %b4, -1
  %h5 = icmp eq i8 %b5, -1
  %h6 = icmp eq i8 %b6, -1
  %h7 = icmp eq i8 %b7, 0
  %ha = and i1 %h0, %h1
  %hb = and i1 %h2, %h3
  %hc = and i1 %h4, %h5
  %hd = and i1 %h6, %h7
  %hab = and i1 %ha, %hb
  %hcd = and i1 %hc, %hd
  %hdr_ok = and i1 %hab, %hcd
  br i1 %hdr_ok, label %slot_loop, label %fail

slot_loop:
  %slot = phi i32 [ 0, %chk_hdr ], [ %slot1, %slot_next ]
  %s18 = mul i32 %slot, 18
  %off = add i32 54, %s18
  %off64 = zext i32 %off to i64
  %d0p = getelementptr i8, ptr %edid, i64 %off64
  %d1p = getelementptr i8, ptr %d0p, i64 1
  %d2p = getelementptr i8, ptr %d0p, i64 2
  %d3p = getelementptr i8, ptr %d0p, i64 3
  %d0 = load i8, ptr %d0p, align 1
  %d1 = load i8, ptr %d1p, align 1
  %d2 = load i8, ptr %d2p, align 1
  %d3 = load i8, ptr %d3p, align 1
  %m0 = icmp eq i8 %d0, 0
  %m1 = icmp eq i8 %d1, 0
  %m2 = icmp eq i8 %d2, 0
  %m3 = icmp eq i8 %d3, -4 ; 0xFC
  %ma = and i1 %m0, %m1
  %mb = and i1 %m2, %m3
  %is_fc = and i1 %ma, %mb
  br i1 %is_fc, label %copy_init, label %slot_next

copy_init:
  %max_c0 = sub i32 %out_cap, 1
  %gt13 = icmp sgt i32 %max_c0, 13
  %max_c = select i1 %gt13, i32 13, i32 %max_c0
  br label %copy_loop

copy_loop:
  %k = phi i32 [ 0, %copy_init ], [ %k1, %copy_store ]
  %km = icmp slt i32 %k, %max_c
  br i1 %km, label %copy_rd, label %trim_loop

copy_rd:
  %src_off = add i32 5, %k
  %src64 = zext i32 %src_off to i64
  %cp = getelementptr i8, ptr %d0p, i64 %src64
  %ch = load i8, ptr %cp, align 1
  %is_nl = icmp eq i8 %ch, 10
  %is_z = icmp eq i8 %ch, 0
  %stop = or i1 %is_nl, %is_z
  br i1 %stop, label %trim_loop, label %copy_store

copy_store:
  %k64 = zext i32 %k to i64
  %dp = getelementptr i8, ptr %out_u8, i64 %k64
  store i8 %ch, ptr %dp, align 1
  %k1 = add i32 %k, 1
  br label %copy_loop

trim_loop:
  %n = phi i32 [ %k, %copy_loop ], [ %k, %copy_rd ], [ %n1, %trim_dec ]
  %pos = icmp sgt i32 %n, 0
  br i1 %pos, label %trim_chk, label %trim_done

trim_chk:
  %n1 = sub i32 %n, 1
  %n1_64 = zext i32 %n1 to i64
  %tp = getelementptr i8, ptr %out_u8, i64 %n1_64
  %tc = load i8, ptr %tp, align 1
  %is_sp = icmp ule i8 %tc, 32
  br i1 %is_sp, label %trim_dec, label %trim_done

trim_dec:
  br label %trim_loop

trim_done:
  %n64 = zext i32 %n to i64
  %zp = getelementptr i8, ptr %out_u8, i64 %n64
  store i8 0, ptr %zp, align 1
  %got = icmp sgt i32 %n, 0
  br i1 %got, label %ret_n, label %slot_next

ret_n:
  ret i32 %n

slot_next:
  %slot1 = add i32 %slot, 1
  %more = icmp slt i32 %slot1, 4
  br i1 %more, label %slot_loop, label %fail

fail:
  %can_z = icmp ne ptr %out_u8, null
  %can_z2 = icmp sgt i32 %out_cap, 0
  %cz = and i1 %can_z, %can_z2
  br i1 %cz, label %z_out, label %ret0
z_out:
  store i8 0, ptr %out_u8, align 1
  br label %ret0
ret0:
  ret i32 0
}

; ============================================================================
; Internal String / Parsing / Bus Helpers
; ============================================================================

define internal i32 @str_contains(ptr %hay, ptr %ndl) nounwind {
entry:
  %h0 = load i8, ptr %hay, align 1
  %n0 = load i8, ptr %ndl, align 1
  %nz = icmp eq i8 %n0, 0
  br i1 %nz, label %yes, label %chk_h
chk_h:
  %hz = icmp eq i8 %h0, 0
  br i1 %hz, label %no, label %outer
outer:
  %p = phi ptr [ %hay, %chk_h ], [ %p_next, %next_outer ]
  %c = load i8, ptr %p, align 1
  %end = icmp eq i8 %c, 0
  br i1 %end, label %no, label %inner
inner:
  %k = phi i64 [ 0, %outer ], [ %k1, %inner_next ]
  %np = getelementptr i8, ptr %ndl, i64 %k
  %nc = load i8, ptr %np, align 1
  %n_end = icmp eq i8 %nc, 0
  br i1 %n_end, label %yes, label %cmp_c
cmp_c:
  %hp = getelementptr i8, ptr %p, i64 %k
  %hc = load i8, ptr %hp, align 1
  %eq = icmp eq i8 %hc, %nc
  br i1 %eq, label %inner_next, label %next_outer
inner_next:
  %k1 = add i64 %k, 1
  br label %inner
next_outer:
  %p_next = getelementptr i8, ptr %p, i64 1
  br label %outer
yes:
  ret i32 1
no:
  ret i32 0
}

define internal i32 @read_sysfs_i32(ptr %path, ptr %out_val) nounwind {
entry:
  %buf = alloca %struct.LmlByteBuf, align 8
  %err = alloca i32, align 4
  call void @lml_buf_init(ptr %buf)
  %ok = call i32 @lml_fs_read_file_append_to_buf(ptr %path, ptr %buf, i32 64, ptr %err)
  %good = icmp ne i32 %ok, 0
  br i1 %good, label %parse, label %fail

parse:
  %dp = getelementptr %struct.LmlByteBuf, ptr %buf, i64 0, i32 0
  %lp = getelementptr %struct.LmlByteBuf, ptr %buf, i64 0, i32 1
  %data = load ptr, ptr %dp, align 8
  %len = load i32, ptr %lp, align 4
  %has = icmp sgt i32 %len, 0
  br i1 %has, label %skip_ws, label %fail

skip_ws:
  %i = phi i32 [ 0, %parse ], [ %i1, %ws_next ]
  %im = icmp slt i32 %i, %len
  br i1 %im, label %ws_rd, label %fail
ws_rd:
  %i64 = zext i32 %i to i64
  %cp = getelementptr i8, ptr %data, i64 %i64
  %ch = load i8, ptr %cp, align 1
  %is_ws = icmp ule i8 %ch, 32
  br i1 %is_ws, label %ws_next, label %dig_loop
ws_next:
  %i1 = add i32 %i, 1
  br label %skip_ws

dig_loop:
  %j = phi i32 [ %i, %ws_rd ], [ %j1, %dig_acc ]
  %acc = phi i32 [ 0, %ws_rd ], [ %acc1, %dig_acc ]
  %cnt = phi i32 [ 0, %ws_rd ], [ %cnt1, %dig_acc ]
  %jm = icmp slt i32 %j, %len
  br i1 %jm, label %dig_rd, label %dig_done
dig_rd:
  %j64 = zext i32 %j to i64
  %jp = getelementptr i8, ptr %data, i64 %j64
  %dc = load i8, ptr %jp, align 1
  %d0 = sub i8 %dc, 48
  %is_d = icmp ule i8 %d0, 9
  br i1 %is_d, label %dig_acc, label %dig_done
dig_acc:
  %di = zext i8 %d0 to i32
  %a10 = mul i32 %acc, 10
  %acc1 = add i32 %a10, %di
  %cnt1 = add i32 %cnt, 1
  %j1 = add i32 %j, 1
  br label %dig_loop

dig_done:
  call void @lml_buf_free(ptr %buf)
  %got = icmp sgt i32 %cnt, 0
  br i1 %got, label %ret_ok, label %ret0
ret_ok:
  store i32 %acc, ptr %out_val, align 4
  ret i32 1

fail:
  call void @lml_buf_free(ptr %buf)
  br label %ret0
ret0:
  ret i32 0
}

define internal void @set_wstr_from_u8(ptr %dst_w, i32 %dst_cap, ptr %src_u8) nounwind {
entry:
  %slen = call i32 @lml_str_len(ptr %src_u8)
  %n = call i32 @lml_utf8_to_utf16_buf(ptr %src_u8, i32 %slen, ptr %dst_w, i32 %dst_cap)
  ret void
}

define internal ptr @ensure_bus(ptr %slot, i32 %bus_type) nounwind {
entry:
  %c = load ptr, ptr %slot, align 8
  %has = icmp ne ptr %c, null
  br i1 %has, label %ret_c, label %open_b
open_b:
  %nc = call ptr @g_bus_get_sync(i32 %bus_type, ptr null, ptr null)
  store ptr %nc, ptr %slot, align 8
  ret ptr %nc
ret_c:
  ret ptr %c
}

; Unwraps any nested GVariant 'v' containers; returns a newly ref'd inner variant or null.
define internal ptr @unwrap_variant_owned(ptr %v_in) nounwind {
entry:
  br label %loop
loop:
  %cur = phi ptr [ %v_in, %entry ], [ %inner, %step ], [ %inner, %unref_prev ]
  %owned = phi i32 [ 0, %entry ], [ 1, %step ], [ 1, %unref_prev ]
  %is_v = call i32 @g_variant_is_of_type(ptr %cur, ptr @vt_v)
  %vb = icmp ne i32 %is_v, 0
  br i1 %vb, label %step, label %done
step:
  %inner = call ptr @g_variant_get_variant(ptr %cur)
  %was_own = icmp ne i32 %owned, 0
  br i1 %was_own, label %unref_prev, label %loop
unref_prev:
  call void @g_variant_unref(ptr %cur)
  br label %loop
done:
  %is_own = icmp ne i32 %owned, 0
  br i1 %is_own, label %ret_cur, label %ret_null
ret_cur:
  ret ptr %cur
ret_null:
  ret ptr null
}

; ============================================================================
; Backend 1: KDE Plasma 6 PowerDevil (org.kde.ScreenBrightness)
; ============================================================================

; Returns 1 if org.kde.ScreenBrightness responded (even if 0 displays), 0 if unavailable.
define internal i32 @kde_discover(ptr %sess_slot, ptr %res) nounwind {
entry:
  %args = alloca [2 x ptr], align 8
  %arg1 = alloca [1 x ptr], align 8
  %obj_path = alloca [160 x i8], align 1
  %id_u8 = alloca [160 x i8], align 1

  %conn = call ptr @ensure_bus(ptr %sess_slot, i32 2) ; G_BUS_TYPE_SESSION
  %cok = icmp ne ptr %conn, null
  br i1 %cok, label %get_names, label %ret0

get_names:
  %v_if = call ptr @g_variant_new_string(ptr @s_kde_bus)
  %v_pr = call ptr @g_variant_new_string(ptr @s_p_names)
  %a0 = getelementptr [2 x ptr], ptr %args, i64 0, i64 0
  %a1 = getelementptr [2 x ptr], ptr %args, i64 0, i64 1
  store ptr %v_if, ptr %a0, align 8
  store ptr %v_pr, ptr %a1, align 8
  %tup = call ptr @g_variant_new_tuple(ptr %args, i64 2)
  %rep = call ptr @g_dbus_connection_call_sync(ptr %conn, ptr @s_kde_bus, ptr @s_kde_path, ptr @s_dbus_props, ptr @s_m_get, ptr %tup, ptr null, i32 0, i32 2000, ptr null, ptr null)
  %rok = icmp ne ptr %rep, null
  br i1 %rok, label %unwrap_list, label %ret0

unwrap_list:
  %c0 = call ptr @g_variant_get_child_value(ptr %rep, i64 0)
  %arr = call ptr @unwrap_variant_owned(ptr %c0)
  call void @g_variant_unref(ptr %c0)
  call void @g_variant_unref(ptr %rep)
  %aok = icmp ne ptr %arr, null
  br i1 %aok, label %chk_as, label %ret0

chk_as:
  %is_as = call i32 @g_variant_is_of_type(ptr %arr, ptr @vt_as)
  %as_b = icmp ne i32 %is_as, 0
  br i1 %as_b, label %iter_init, label %unref_fail

iter_init:
  %nc = call i64 @g_variant_n_children(ptr %arr)
  %has_any = icmp ugt i64 %nc, 0
  br i1 %has_any, label %loop, label %done_ok

loop:
  %i = phi i64 [ 0, %iter_init ], [ %i1, %next ]
  %cntp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 0
  %cnt = load i32, ptr %cntp, align 4
  %full = icmp sge i32 %cnt, 16
  br i1 %full, label %done_ok, label %probe_one

probe_one:
  %cname = call ptr @g_variant_get_child_value(ptr %arr, i64 %i)
  %dname = call ptr @g_variant_get_string(ptr %cname, ptr null)
  %p1 = call i32 @lml_str_copy(ptr %obj_path, i32 160, ptr @s_kde_pfx)
  %p2 = call i32 @lml_str_append(ptr %obj_path, i32 160, ptr %dname)

  %v_dif = call ptr @g_variant_new_string(ptr @s_kde_disp_if)
  %g0 = getelementptr [1 x ptr], ptr %arg1, i64 0, i64 0
  store ptr %v_dif, ptr %g0, align 8
  %gtup = call ptr @g_variant_new_tuple(ptr %arg1, i64 1)
  %drep = call ptr @g_dbus_connection_call_sync(ptr %conn, ptr @s_kde_bus, ptr %obj_path, ptr @s_dbus_props, ptr @s_m_getall, ptr %gtup, ptr null, i32 0, i32 2000, ptr null, ptr null)
  %dok = icmp ne ptr %drep, null
  br i1 %dok, label %parse_disp, label %warn_one

warn_one:
  %wp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 1
  %w0 = load i32, ptr %wp, align 4
  %w1 = add i32 %w0, 1
  store i32 %w1, ptr %wp, align 4
  call void @g_variant_unref(ptr %cname)
  br label %next

parse_disp:
  %dict = call ptr @g_variant_get_child_value(ptr %drep, i64 0)
  %v_lbl = call ptr @g_variant_lookup_value(ptr %dict, ptr @s_p_label, ptr @vt_s)
  %v_br = call ptr @g_variant_lookup_value(ptr %dict, ptr @s_p_br, ptr @vt_i)
  %v_max = call ptr @g_variant_lookup_value(ptr %dict, ptr @s_p_maxbr, ptr @vt_i)
  %v_int = call ptr @g_variant_lookup_value(ptr %dict, ptr @s_p_int, ptr @vt_b)

  %h_br = icmp ne ptr %v_br, null
  %h_max = icmp ne ptr %v_max, null
  %h_bm = and i1 %h_br, %h_max
  br i1 %h_bm, label %read_nums, label %cleanup_disp

read_nums:
  %br_raw = call i32 @g_variant_get_int32(ptr %v_br)
  %max_raw = call i32 @g_variant_get_int32(ptr %v_max)
  %max_pos = icmp sgt i32 %max_raw, 0
  br i1 %max_pos, label %store_mon, label %cleanup_disp

store_mon:
  %br_nn = icmp slt i32 %br_raw, 0
  %br_cl = select i1 %br_nn, i32 0, i32 %br_raw
  %pct = call i32 @mon_raw_to_percent(i32 %br_cl, i32 0, i32 %max_raw)

  %c64 = zext i32 %cnt to i64
  %hw = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 3, i64 %c64
  %id_w = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 0, i64 0
  %nm_w = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 1, i64 0
  %pa_u = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 2, i64 0
  %mn_p = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 4
  %mx_p = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 5
  %bp_p = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 6
  %kd_p = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 7

  %i1c = call i32 @lml_str_copy(ptr %id_u8, i32 160, ptr @s_id_kde)
  %i2c = call i32 @lml_str_append(ptr %id_u8, i32 160, ptr %dname)
  call void @set_wstr_from_u8(ptr %id_w, i32 160, ptr %id_u8)
  %pc = call i32 @lml_str_copy(ptr %pa_u, i32 160, ptr %obj_path)

  ; Choose display name: Label if non-empty, else Built-in Display / dname
  %has_lbl = icmp ne ptr %v_lbl, null
  br i1 %has_lbl, label %chk_lbl_str, label %fb_name
chk_lbl_str:
  %ls = call ptr @g_variant_get_string(ptr %v_lbl, ptr null)
  %l0 = load i8, ptr %ls, align 1
  %l_nonempty = icmp ne i8 %l0, 0
  br i1 %l_nonempty, label %use_lbl, label %fb_name
use_lbl:
  call void @set_wstr_from_u8(ptr %nm_w, i32 128, ptr %ls)
  br label %finish_store
fb_name:
  %has_int = icmp ne ptr %v_int, null
  br i1 %has_int, label %rd_int, label %use_dname
rd_int:
  %is_i = call i32 @g_variant_get_boolean(ptr %v_int)
  %ib = icmp ne i32 %is_i, 0
  %fn = select i1 %ib, ptr @s_builtin, ptr %dname
  call void @set_wstr_from_u8(ptr %nm_w, i32 128, ptr %fn)
  br label %finish_store
use_dname:
  call void @set_wstr_from_u8(ptr %nm_w, i32 128, ptr %dname)
  br label %finish_store

finish_store:
  store i32 0, ptr %mn_p, align 4
  store i32 %max_raw, ptr %mx_p, align 4
  store i32 %pct, ptr %bp_p, align 4
  store i32 1, ptr %kd_p, align 4 ; KDE backend
  %cnt1 = add i32 %cnt, 1
  store i32 %cnt1, ptr %cntp, align 4
  br label %cleanup_disp

cleanup_disp:
  %u1 = icmp ne ptr %v_lbl, null
  br i1 %u1, label %ul1, label %cu2
ul1:
  call void @g_variant_unref(ptr %v_lbl)
  br label %cu2
cu2:
  %u2 = icmp ne ptr %v_br, null
  br i1 %u2, label %ul2, label %cu3
ul2:
  call void @g_variant_unref(ptr %v_br)
  br label %cu3
cu3:
  %u3 = icmp ne ptr %v_max, null
  br i1 %u3, label %ul3, label %cu4
ul3:
  call void @g_variant_unref(ptr %v_max)
  br label %cu4
cu4:
  %u4 = icmp ne ptr %v_int, null
  br i1 %u4, label %ul4, label %cu5
ul4:
  call void @g_variant_unref(ptr %v_int)
  br label %cu5
cu5:
  call void @g_variant_unref(ptr %dict)
  call void @g_variant_unref(ptr %drep)
  call void @g_variant_unref(ptr %cname)
  br label %next

next:
  %i1 = add i64 %i, 1
  %more = icmp ult i64 %i1, %nc
  br i1 %more, label %loop, label %done_ok

done_ok:
  call void @g_variant_unref(ptr %arr)
  ret i32 1

unref_fail:
  call void @g_variant_unref(ptr %arr)
  br label %ret0
ret0:
  ret i32 0
}

define internal i32 @kde_apply_one(ptr %sess_slot, ptr %hw, i32 %pct) nounwind {
entry:
  %args = alloca [2 x ptr], align 8
  %conn = call ptr @ensure_bus(ptr %sess_slot, i32 2)
  %cok = icmp ne ptr %conn, null
  br i1 %cok, label %send, label %ret0
send:
  %mxp = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 5
  %mx = load i32, ptr %mxp, align 4
  %raw = call i32 @mon_percent_to_raw(i32 %pct, i32 0, i32 %mx)
  %pa = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 2, i64 0
  %v0 = call ptr @g_variant_new_int32(i32 %raw)
  %v1 = call ptr @g_variant_new_uint32(i32 1) ; SuppressIndicator = 1
  %a0 = getelementptr [2 x ptr], ptr %args, i64 0, i64 0
  %a1 = getelementptr [2 x ptr], ptr %args, i64 0, i64 1
  store ptr %v0, ptr %a0, align 8
  store ptr %v1, ptr %a1, align 8
  %tup = call ptr @g_variant_new_tuple(ptr %args, i64 2)
  %rep = call ptr @g_dbus_connection_call_sync(ptr %conn, ptr @s_kde_bus, ptr %pa, ptr @s_kde_disp_if, ptr @s_m_setbr, ptr %tup, ptr null, i32 0, i32 3000, ptr null, ptr null)
  %ok = icmp ne ptr %rep, null
  br i1 %ok, label %good, label %ret0
good:
  call void @g_variant_unref(ptr %rep)
  ret i32 1
ret0:
  ret i32 0
}

; ============================================================================
; Backend 2: Linux Sysfs Backlight (/sys/class/backlight/* + logind)
; ============================================================================

define internal i32 @backlight_discover(ptr %res) nounwind {
entry:
  %pbuf = alloca [256 x i8], align 1
  %id_u8 = alloca [160 x i8], align 1
  %max_v = alloca i32, align 4
  %cur_v = alloca i32, align 4

  %dir = call ptr @opendir(ptr @s_sys_bl)
  %dok = icmp ne ptr %dir, null
  br i1 %dok, label %loop, label %ret0

loop:
  %ent = call ptr @readdir(ptr %dir)
  %has = icmp ne ptr %ent, null
  br i1 %has, label %chk_name, label %done_dir

chk_name:
  %dname = getelementptr i8, ptr %ent, i64 19 ; struct dirent.d_name
  %c0 = load i8, ptr %dname, align 1
  %is_dot = icmp eq i8 %c0, 46 ; '.'
  br i1 %is_dot, label %loop, label %chk_room

chk_room:
  %cntp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 0
  %cnt = load i32, ptr %cntp, align 4
  %full = icmp sge i32 %cnt, 16
  br i1 %full, label %done_dir, label %read_bl

read_bl:
  %c1 = call i32 @lml_str_copy(ptr %pbuf, i32 256, ptr @s_sys_bl_s)
  %c2 = call i32 @lml_str_append(ptr %pbuf, i32 256, ptr %dname)
  %c3 = call i32 @lml_str_append(ptr %pbuf, i32 256, ptr @s_f_maxbr)
  %ok_m = call i32 @read_sysfs_i32(ptr %pbuf, ptr %max_v)
  %mv = load i32, ptr %max_v, align 4
  %m_ok = icmp ne i32 %ok_m, 0
  %m_pos = icmp sgt i32 %mv, 0
  %m_good = and i1 %m_ok, %m_pos
  br i1 %m_good, label %read_cur, label %loop

read_cur:
  %c4 = call i32 @lml_str_copy(ptr %pbuf, i32 256, ptr @s_sys_bl_s)
  %c5 = call i32 @lml_str_append(ptr %pbuf, i32 256, ptr %dname)
  %c6 = call i32 @lml_str_append(ptr %pbuf, i32 256, ptr @s_f_actbr)
  %ok_a = call i32 @read_sysfs_i32(ptr %pbuf, ptr %cur_v)
  %a_ok = icmp ne i32 %ok_a, 0
  br i1 %a_ok, label %add_bl, label %try_br

try_br:
  %c7 = call i32 @lml_str_copy(ptr %pbuf, i32 256, ptr @s_sys_bl_s)
  %c8 = call i32 @lml_str_append(ptr %pbuf, i32 256, ptr %dname)
  %c9 = call i32 @lml_str_append(ptr %pbuf, i32 256, ptr @s_f_br)
  %ok_b = call i32 @read_sysfs_i32(ptr %pbuf, ptr %cur_v)
  %b_ok = icmp ne i32 %ok_b, 0
  br i1 %b_ok, label %add_bl, label %loop

add_bl:
  %cv = load i32, ptr %cur_v, align 4
  %pct = call i32 @mon_raw_to_percent(i32 %cv, i32 0, i32 %mv)
  %c64 = zext i32 %cnt to i64
  %hw = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 3, i64 %c64
  %id_w = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 0, i64 0
  %nm_w = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 1, i64 0
  %pa_u = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 2, i64 0
  %sb_u = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 3, i64 0
  %mn_p = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 4
  %mx_p = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 5
  %bp_p = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 6
  %kd_p = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 7

  %ic1 = call i32 @lml_str_copy(ptr %id_u8, i32 160, ptr @s_id_bl)
  %ic2 = call i32 @lml_str_append(ptr %id_u8, i32 160, ptr %dname)
  call void @set_wstr_from_u8(ptr %id_w, i32 160, ptr %id_u8)
  call void @set_wstr_from_u8(ptr %nm_w, i32 128, ptr @s_builtin)
  %pc1 = call i32 @lml_str_copy(ptr %pa_u, i32 160, ptr @s_sys_bl_s)
  %pc2 = call i32 @lml_str_append(ptr %pa_u, i32 160, ptr %dname)
  %pc3 = call i32 @lml_str_append(ptr %pa_u, i32 160, ptr @s_f_br)
  %sc1 = call i32 @lml_str_copy(ptr %sb_u, i32 64, ptr %dname)
  store i32 0, ptr %mn_p, align 4
  store i32 %mv, ptr %mx_p, align 4
  store i32 %pct, ptr %bp_p, align 4
  store i32 2, ptr %kd_p, align 4 ; Backlight backend
  %cnt1 = add i32 %cnt, 1
  store i32 %cnt1, ptr %cntp, align 4
  br label %loop

done_dir:
  %cd = call i32 @closedir(ptr %dir)
  ret i32 1
ret0:
  ret i32 0
}

define internal i32 @backlight_apply_one(ptr %sys_slot, ptr %hw, i32 %pct) nounwind {
entry:
  %args = alloca [3 x ptr], align 8
  %nbuf = alloca %struct.LmlByteBuf, align 8
  %mxp = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 5
  %mx = load i32, ptr %mxp, align 4
  %raw = call i32 @mon_percent_to_raw(i32 %pct, i32 0, i32 %mx)

  ; 1. Try systemd-logind Session.SetBrightness("backlight", sub_name, raw)
  %conn = call ptr @ensure_bus(ptr %sys_slot, i32 1) ; G_BUS_TYPE_SYSTEM
  %cok = icmp ne ptr %conn, null
  br i1 %cok, label %try_logind, label %try_sysfs

try_logind:
  %sb_u = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 3, i64 0
  %v0 = call ptr @g_variant_new_string(ptr @s_subsys_bl)
  %v1 = call ptr @g_variant_new_string(ptr %sb_u)
  %v2 = call ptr @g_variant_new_uint32(i32 %raw)
  %a0 = getelementptr [3 x ptr], ptr %args, i64 0, i64 0
  %a1 = getelementptr [3 x ptr], ptr %args, i64 0, i64 1
  %a2 = getelementptr [3 x ptr], ptr %args, i64 0, i64 2
  store ptr %v0, ptr %a0, align 8
  store ptr %v1, ptr %a1, align 8
  store ptr %v2, ptr %a2, align 8
  %tup = call ptr @g_variant_new_tuple(ptr %args, i64 3)
  %rep = call ptr @g_dbus_connection_call_sync(ptr %conn, ptr @s_logind_bus, ptr @s_logind_path, ptr @s_logind_if, ptr @s_m_setbr, ptr %tup, ptr null, i32 0, i32 2000, ptr null, ptr null)
  %rok = icmp ne ptr %rep, null
  br i1 %rok, label %logind_ok, label %try_sysfs

logind_ok:
  call void @g_variant_unref(ptr %rep)
  ret i32 1

try_sysfs:
  %pa_u = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 2, i64 0
  %fd = call i32 (ptr, i32, ...) @open(ptr %pa_u, i32 524289) ; O_WRONLY | O_CLOEXEC
  %fok = icmp sge i32 %fd, 0
  br i1 %fok, label %do_write, label %ret0
do_write:
  call void @lml_buf_init(ptr %nbuf)
  %bp = call i32 @lml_buf_push_u32_dec(ptr %nbuf, i32 %raw)
  %dp = getelementptr %struct.LmlByteBuf, ptr %nbuf, i64 0, i32 0
  %lp = getelementptr %struct.LmlByteBuf, ptr %nbuf, i64 0, i32 1
  %ds = load ptr, ptr %dp, align 8
  %dl = load i32, ptr %lp, align 4
  %ok_b1 = icmp ne i32 %bp, 0
  %ok_b2 = icmp sgt i32 %dl, 0
  %ok_b = and i1 %ok_b1, %ok_b2
  br i1 %ok_b, label %write_fd, label %fail_buf
write_fd:
  %dl64 = sext i32 %dl to i64
  %nw = call i64 @write(i32 %fd, ptr %ds, i64 %dl64)
  %cl = call i32 @close(i32 %fd)
  call void @lml_buf_free(ptr %nbuf)
  %wok = icmp eq i64 %nw, %dl64
  %r = zext i1 %wok to i32
  ret i32 %r
fail_buf:
  %cl_f = call i32 @close(i32 %fd)
  call void @lml_buf_free(ptr %nbuf)
  br label %ret0
ret0:
  ret i32 0
}

; ============================================================================
; Backend 3: Direct Linux DDC/CI over /dev/i2c-* (VCP 0x10 Luminance)
; ============================================================================

; Validates an 11-byte VESA DDC/CI VCP 0x10 reply packet and extracts cur/max.
; Exported for unit tests. Returns 1 on valid reply, 0 otherwise.
define dso_local i32 @mon_ddc_parse_vcp10_reply(ptr %rsp, i32 %len, ptr %out_cur, ptr %out_max) nounwind {
entry:
  %ok1 = icmp ne ptr %rsp, null
  %ok2 = icmp sge i32 %len, 11
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %chk_rsp, label %ret0

chk_rsp:
  ; [0x6E, 0x88, 0x02, result(0), vcp(0x10), type, mh, ml, sh, sl, chk]
  %b0 = load i8, ptr %rsp, align 1
  %p1 = getelementptr i8, ptr %rsp, i64 1
  %p2 = getelementptr i8, ptr %rsp, i64 2
  %p3 = getelementptr i8, ptr %rsp, i64 3
  %p4 = getelementptr i8, ptr %rsp, i64 4
  %p5 = getelementptr i8, ptr %rsp, i64 5
  %b1 = load i8, ptr %p1, align 1
  %b2 = load i8, ptr %p2, align 1
  %b3 = load i8, ptr %p3, align 1
  %b4 = load i8, ptr %p4, align 1
  %b5 = load i8, ptr %p5, align 1
  %m0 = icmp eq i8 %b0, 110  ; 0x6E
  %m1 = icmp eq i8 %b1, -120 ; 0x88 (8 payload bytes)
  %m2 = icmp eq i8 %b2, 2
  %m3 = icmp eq i8 %b3, 0
  %m4 = icmp eq i8 %b4, 16   ; 0x10
  %ma = and i1 %m0, %m1
  %mb = and i1 %m2, %m3
  %mab = and i1 %ma, %mb
  %hdr_ok = and i1 %mab, %m4
  br i1 %hdr_ok, label %parse_val, label %ret0

parse_val:
  %p6 = getelementptr i8, ptr %rsp, i64 6
  %p7 = getelementptr i8, ptr %rsp, i64 7
  %p8 = getelementptr i8, ptr %rsp, i64 8
  %p9 = getelementptr i8, ptr %rsp, i64 9
  %p10 = getelementptr i8, ptr %rsp, i64 10
  %mh = load i8, ptr %p6, align 1
  %ml = load i8, ptr %p7, align 1
  %sh = load i8, ptr %p8, align 1
  %slb = load i8, ptr %p9, align 1
  %b10 = load i8, ptr %p10, align 1
  ; VESA DDC/CI reply checksum: 0x50 ^ b0 ^ b1 ^ ... ^ b10 == 0
  %x0 = xor i8 80, %b0
  %x1 = xor i8 %x0, %b1
  %x2 = xor i8 %x1, %b2
  %x3 = xor i8 %x2, %b3
  %x4 = xor i8 %x3, %b4
  %x5 = xor i8 %x4, %b5
  %x6 = xor i8 %x5, %mh
  %x7 = xor i8 %x6, %ml
  %x8 = xor i8 %x7, %sh
  %x9 = xor i8 %x8, %slb
  %x10 = xor i8 %x9, %b10
  %chk_ok = icmp eq i8 %x10, 0
  br i1 %chk_ok, label %decode_val, label %ret0

decode_val:
  %mhi = zext i8 %mh to i32
  %mli = zext i8 %ml to i32
  %shi = zext i8 %sh to i32
  %sli = zext i8 %slb to i32
  %mh8 = shl i32 %mhi, 8
  %mx = or i32 %mh8, %mli
  %sh8 = shl i32 %shi, 8
  %cur = or i32 %sh8, %sli
  %pos = icmp sgt i32 %mx, 0
  br i1 %pos, label %good, label %ret0

good:
  store i32 %cur, ptr %out_cur, align 4
  store i32 %mx, ptr %out_max, align 4
  ret i32 1

ret0:
  ret i32 0
}

define internal i32 @ddc_i2c_get_vcp10(i32 %fd, ptr %out_cur, ptr %out_max) nounwind {
entry:
  %req = alloca [5 x i8], align 1
  %rsp = alloca [12 x i8], align 1
  %ic = call i32 (i32, i64, ...) @ioctl(i32 %fd, i64 1795, i64 55) ; I2C_SLAVE=0x0703, addr=0x37
  %iok = icmp eq i32 %ic, 0
  br i1 %iok, label %prep, label %ret0

prep:
  ; [0x51, 0x82, 0x01, 0x10, 0xAC] (chk = 0x6E^0x51^0x82^0x01^0x10 = 0xAC)
  store i8 81, ptr %req, align 1
  %r1 = getelementptr [5 x i8], ptr %req, i64 0, i64 1
  %r2 = getelementptr [5 x i8], ptr %req, i64 0, i64 2
  %r3 = getelementptr [5 x i8], ptr %req, i64 0, i64 3
  %r4 = getelementptr [5 x i8], ptr %req, i64 0, i64 4
  store i8 -126, ptr %r1, align 1 ; 0x82
  store i8 1, ptr %r2, align 1
  store i8 16, ptr %r3, align 1   ; VCP 0x10
  store i8 -84, ptr %r4, align 1  ; 0xAC
  br label %try_loop

try_loop:
  %att = phi i32 [ 0, %prep ], [ %att1, %retry_wait ]
  %nw = call i64 @write(i32 %fd, ptr %req, i64 5)
  %wok = icmp eq i64 %nw, 5
  br i1 %wok, label %wait_rd, label %retry

wait_rd:
  %sl = call i32 @usleep(i32 45000)
  %z = call ptr @memset(ptr %rsp, i32 0, i64 12)
  %nr = call i64 @read(i32 %fd, ptr %rsp, i64 11)
  %rok = icmp eq i64 %nr, 11
  br i1 %rok, label %parse_rsp, label %retry

parse_rsp:
  %pok = call i32 @mon_ddc_parse_vcp10_reply(ptr %rsp, i32 11, ptr %out_cur, ptr %out_max)
  %p_good = icmp ne i32 %pok, 0
  br i1 %p_good, label %ret1, label %retry

ret1:
  ret i32 1

retry:
  %att1 = add i32 %att, 1
  %more = icmp slt i32 %att1, 2
  br i1 %more, label %retry_wait, label %ret0

retry_wait:
  %sl_r = call i32 @usleep(i32 40000)
  br label %try_loop

ret0:
  ret i32 0
}

define internal i32 @ddc_i2c_set_vcp10(ptr %dev_path, i32 %raw) nounwind {
entry:
  %pkt = alloca [7 x i8], align 1
  %fd = call i32 (ptr, i32, ...) @open(ptr %dev_path, i32 524290) ; O_RDWR | O_CLOEXEC
  %fok = icmp sge i32 %fd, 0
  br i1 %fok, label %set_addr, label %ret0

set_addr:
  %ic = call i32 (i32, i64, ...) @ioctl(i32 %fd, i64 1795, i64 55) ; I2C_SLAVE, 0x37
  %iok = icmp eq i32 %ic, 0
  br i1 %iok, label %build_pkt, label %fail_close

build_pkt:
  %hi_i = lshr i32 %raw, 8
  %hi = trunc i32 %hi_i to i8
  %lo = trunc i32 %raw to i8
  ; chk = 0x6E ^ 0x51 ^ 0x84 ^ 0x03 ^ 0x10 ^ hi ^ lo = 0xA8 ^ hi ^ lo
  %x0 = xor i8 -88, %hi ; 0xA8 = -88
  %chk = xor i8 %x0, %lo
  store i8 81, ptr %pkt, align 1
  %p1 = getelementptr [7 x i8], ptr %pkt, i64 0, i64 1
  %p2 = getelementptr [7 x i8], ptr %pkt, i64 0, i64 2
  %p3 = getelementptr [7 x i8], ptr %pkt, i64 0, i64 3
  %p4 = getelementptr [7 x i8], ptr %pkt, i64 0, i64 4
  %p5 = getelementptr [7 x i8], ptr %pkt, i64 0, i64 5
  %p6 = getelementptr [7 x i8], ptr %pkt, i64 0, i64 6
  store i8 -124, ptr %p1, align 1 ; 0x84
  store i8 3, ptr %p2, align 1
  store i8 16, ptr %p3, align 1   ; VCP 0x10
  store i8 %hi, ptr %p4, align 1
  store i8 %lo, ptr %p5, align 1
  store i8 %chk, ptr %p6, align 1
  br label %try_loop

try_loop:
  %att = phi i32 [ 0, %build_pkt ], [ %att1, %retry ]
  %nw = call i64 @write(i32 %fd, ptr %pkt, i64 7)
  %wok = icmp eq i64 %nw, 7
  br i1 %wok, label %ok_close, label %retry

retry:
  %sl1 = call i32 @usleep(i32 40000)
  %att1 = add i32 %att, 1
  %more = icmp slt i32 %att1, 2
  br i1 %more, label %try_loop, label %fail_close

ok_close:
  %sl2 = call i32 @usleep(i32 50000)
  %cl1 = call i32 @close(i32 %fd)
  ret i32 1

fail_close:
  %cl2 = call i32 @close(i32 %fd)
  br label %ret0
ret0:
  ret i32 0
}

define internal i32 @ddc_discover(ptr %res) nounwind {
entry:
  %nbuf = alloca %struct.LmlByteBuf, align 8
  %err = alloca i32, align 4
  %npath = alloca [160 x i8], align 1
  %dpath = alloca [160 x i8], align 1
  %id_u8 = alloca [160 x i8], align 1
  %mname = alloca [128 x i8], align 1
  %edid = alloca [128 x i8], align 1
  %zbyte = alloca i8, align 1
  %cur_v = alloca i32, align 4
  %max_v = alloca i32, align 4

  store i8 0, ptr %zbyte, align 1
  %dir = call ptr @opendir(ptr @s_sys_i2c)
  %dok = icmp ne ptr %dir, null
  br i1 %dok, label %loop, label %ret0

loop:
  %ent = call ptr @readdir(ptr %dir)
  %has = icmp ne ptr %ent, null
  br i1 %has, label %chk_pfx, label %done_dir

chk_pfx:
  %dname = getelementptr i8, ptr %ent, i64 19 ; struct dirent.d_name
  %e0 = load i8, ptr %dname, align 1
  %ep1 = getelementptr i8, ptr %dname, i64 1
  %ep2 = getelementptr i8, ptr %dname, i64 2
  %ep3 = getelementptr i8, ptr %dname, i64 3
  %e1 = load i8, ptr %ep1, align 1
  %e2 = load i8, ptr %ep2, align 1
  %e3 = load i8, ptr %ep3, align 1
  %m0 = icmp eq i8 %e0, 105 ; 'i'
  %m1 = icmp eq i8 %e1, 50  ; '2'
  %m2 = icmp eq i8 %e2, 99  ; 'c'
  %m3 = icmp eq i8 %e3, 45  ; '-'
  %ma = and i1 %m0, %m1
  %mb = and i1 %m2, %m3
  %is_i2c = and i1 %ma, %mb
  br i1 %is_i2c, label %chk_room, label %loop

chk_room:
  %cntp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 0
  %cnt = load i32, ptr %cntp, align 4
  %full = icmp sge i32 %cnt, 16
  br i1 %full, label %done_dir, label %chk_adapter

chk_adapter:
  %c1 = call i32 @lml_str_copy(ptr %npath, i32 160, ptr @s_sys_i2c_s)
  %c2 = call i32 @lml_str_append(ptr %npath, i32 160, ptr %dname)
  %c3 = call i32 @lml_str_append(ptr %npath, i32 160, ptr @s_f_name)
  call void @lml_buf_init(ptr %nbuf)
  %rok = call i32 @lml_fs_read_file_append_to_buf(ptr %npath, ptr %nbuf, i32 128, ptr %err)
  %r_ok = icmp ne i32 %rok, 0
  br i1 %r_ok, label %filter_name, label %free_adp_ok

filter_name:
  %adp_p = getelementptr %struct.LmlByteBuf, ptr %nbuf, i64 0, i32 0
  %adp = load ptr, ptr %adp_p, align 8
  %has_adp = icmp ne ptr %adp, null
  br i1 %has_adp, label %check_adp_str, label %free_adp_ok

check_adp_str:
  %s1 = call i32 @str_contains(ptr %adp, ptr @s_skip_smbus)
  %s2 = call i32 @str_contains(ptr %adp, ptr @s_skip_syn)
  %s3 = call i32 @str_contains(ptr %adp, ptr @s_skip_dw)
  %s4 = call i32 @str_contains(ptr %adp, ptr @s_skip_hid)
  %s12 = or i32 %s1, %s2
  %s34 = or i32 %s3, %s4
  %skip_i = or i32 %s12, %s34
  call void @lml_buf_free(ptr %nbuf)
  %skip = icmp ne i32 %skip_i, 0
  br i1 %skip, label %loop, label %open_dev

free_adp_ok:
  call void @lml_buf_free(ptr %nbuf)
  br label %open_dev

open_dev:
  %d1 = call i32 @lml_str_copy(ptr %dpath, i32 160, ptr @s_dev_pfx)
  %d2 = call i32 @lml_str_append(ptr %dpath, i32 160, ptr %dname)
  %fd = call i32 (ptr, i32, ...) @open(ptr %dpath, i32 524290) ; O_RDWR | O_CLOEXEC
  %fok = icmp sge i32 %fd, 0
  br i1 %fok, label %probe_edid, label %loop

probe_edid:
  %ic50 = call i32 (i32, i64, ...) @ioctl(i32 %fd, i64 1795, i64 80) ; I2C_SLAVE, 0x50
  %ok50 = icmp eq i32 %ic50, 0
  br i1 %ok50, label %rw_edid, label %close_next

rw_edid:
  %ew = call i64 @write(i32 %fd, ptr %zbyte, i64 1)
  %ew_ok = icmp eq i64 %ew, 1
  br i1 %ew_ok, label %rd_edid, label %close_next

rd_edid:
  %er = call i64 @read(i32 %fd, ptr %edid, i64 128)
  %er_ok = icmp eq i64 %er, 128
  br i1 %er_ok, label %chk_edid_hdr, label %close_next

chk_edid_hdr:
  %eh0 = load i8, ptr %edid, align 1
  %ep_1 = getelementptr [128 x i8], ptr %edid, i64 0, i64 1
  %ep_7 = getelementptr [128 x i8], ptr %edid, i64 0, i64 7
  %eh1 = load i8, ptr %ep_1, align 1
  %eh7 = load i8, ptr %ep_7, align 1
  %k0 = icmp eq i8 %eh0, 0
  %k1 = icmp eq i8 %eh1, -1
  %k7 = icmp eq i8 %eh7, 0
  %ka = and i1 %k0, %k1
  %edid_ok = and i1 %ka, %k7
  br i1 %edid_ok, label %probe_vcp, label %close_next

probe_vcp:
  %vok = call i32 @ddc_i2c_get_vcp10(i32 %fd, ptr %cur_v, ptr %max_v)
  %v_good = icmp ne i32 %vok, 0
  br i1 %v_good, label %add_ddc, label %close_next

add_ddc:
  %cv = load i32, ptr %cur_v, align 4
  %mv = load i32, ptr %max_v, align 4
  %pct = call i32 @mon_raw_to_percent(i32 %cv, i32 0, i32 %mv)
  %nlen = call i32 @mon_edid_extract_name(ptr %edid, i32 128, ptr %mname, i32 128)
  %has_nm = icmp sgt i32 %nlen, 0
  %use_nm = select i1 %has_nm, ptr %mname, ptr @s_external

  %c64 = zext i32 %cnt to i64
  %hw = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 3, i64 %c64
  %id_w = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 0, i64 0
  %nm_w = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 1, i64 0
  %pa_u = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 2, i64 0
  %mn_p = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 4
  %mx_p = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 5
  %bp_p = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 6
  %kd_p = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 7

  %ic1 = call i32 @lml_str_copy(ptr %id_u8, i32 160, ptr @s_id_ddc)
  %ic2 = call i32 @lml_str_append(ptr %id_u8, i32 160, ptr %dname)
  call void @set_wstr_from_u8(ptr %id_w, i32 160, ptr %id_u8)
  call void @set_wstr_from_u8(ptr %nm_w, i32 128, ptr %use_nm)
  %pc1 = call i32 @lml_str_copy(ptr %pa_u, i32 160, ptr %dpath)
  store i32 0, ptr %mn_p, align 4
  store i32 %mv, ptr %mx_p, align 4
  store i32 %pct, ptr %bp_p, align 4
  store i32 3, ptr %kd_p, align 4 ; DDC/CI backend
  %cnt1 = add i32 %cnt, 1
  store i32 %cnt1, ptr %cntp, align 4
  br label %close_next

close_next:
  %cl = call i32 @close(i32 %fd)
  br label %loop

done_dir:
  %cd = call i32 @closedir(ptr %dir)
  ret i32 1
ret0:
  ret i32 0
}

; ============================================================================
; Unified Discovery & Apply
; ============================================================================

define internal void @discover_all(ptr %sess_slot, ptr %res) nounwind {
entry:
  %sz_res = ptrtoint ptr getelementptr (%struct.DiscoveryResult, ptr null, i64 1) to i64
  %z0 = call ptr @memset(ptr %res, i32 0, i64 %sz_res)

  ; 1. Prefer KDE PowerDevil org.kde.ScreenBrightness when present & populated
  %kde_ok = call i32 @kde_discover(ptr %sess_slot, ptr %res)
  %cntp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 0
  %kcnt = load i32, ptr %cntp, align 4
  %has_kde = icmp ne i32 %kde_ok, 0
  %has_kmon = icmp sgt i32 %kcnt, 0
  %kde_done = and i1 %has_kde, %has_kmon
  br i1 %kde_done, label %mark_ok, label %fallback

fallback:
  %bl_ok = call i32 @backlight_discover(ptr %res)
  %ddc_ok = call i32 @ddc_discover(ptr %res)
  %any1 = or i32 %kde_ok, %bl_ok
  %any2 = or i32 %any1, %ddc_ok
  %sp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 2
  store i32 %any2, ptr %sp, align 4
  ret void

mark_ok:
  %sp2 = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 2
  store i32 1, ptr %sp2, align 4
  ret void
}

define dso_local i32 @mon_discover_once(ptr %out_snaps, ptr %out_count) nounwind {
entry:
  %sess = alloca ptr, align 8
  store ptr null, ptr %sess, align 8
  %sz_res = ptrtoint ptr getelementptr (%struct.DiscoveryResult, ptr null, i64 1) to i64
  %res = call ptr @lml_alloc_zero(i64 %sz_res)
  %res_ok = icmp ne ptr %res, null
  br i1 %res_ok, label %run_disc, label %oom_ret

oom_ret:
  store i32 0, ptr %out_count, align 4
  ret i32 0

run_disc:
  call void @discover_all(ptr %sess, ptr %res)

  %cntp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 0
  %okp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 2
  %cnt = load i32, ptr %cntp, align 4
  %any_ok = load i32, ptr %okp, align 4
  store i32 %cnt, ptr %out_count, align 4
  %has = icmp sgt i32 %cnt, 0
  br i1 %has, label %copy_loop, label %cleanup

copy_loop:
  %i = phi i32 [ 0, %run_disc ], [ %i1, %copy_loop ]
  %i64 = zext i32 %i to i64
  %hw = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 3, i64 %i64
  %sid = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 0, i64 0
  %snm = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 1, i64 0
  %sbrp = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 6
  %sbr = load i32, ptr %sbrp, align 4
  %did = getelementptr %struct.SnapshotItem, ptr %out_snaps, i64 %i64, i32 0, i64 0
  %dnm = getelementptr %struct.SnapshotItem, ptr %out_snaps, i64 %i64, i32 1, i64 0
  %dbrp = getelementptr %struct.SnapshotItem, ptr %out_snaps, i64 %i64, i32 2
  %c1 = call i32 @lml_wstr_copy(ptr %did, i32 160, ptr %sid)
  %c2 = call i32 @lml_wstr_copy(ptr %dnm, i32 128, ptr %snm)
  store i32 %sbr, ptr %dbrp, align 4
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %copy_loop, label %cleanup

cleanup:
  call void @lml_free(ptr %res)
  %sc = load ptr, ptr %sess, align 8
  %hsc = icmp ne ptr %sc, null
  br i1 %hsc, label %unref_s, label %ret_ok
unref_s:
  call void @g_object_unref(ptr %sc)
  br label %ret_ok
ret_ok:
  ret i32 %any_ok
}

define internal void @worker_do_refresh(ptr %st, ptr %ev) nounwind {
entry:
  %sz_res = ptrtoint ptr getelementptr (%struct.DiscoveryResult, ptr null, i64 1) to i64
  %res = call ptr @lml_alloc_zero(i64 %sz_res)
  %res_ok = icmp ne ptr %res, null
  br i1 %res_ok, label %run_disc, label %fail_oom

fail_oom:
  %ev_rokp0 = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 6
  store i32 0, ptr %ev_rokp0, align 4
  %ev_err0 = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 10, i64 0
  %ce0 = call i32 @lml_wstr_copy(ptr %ev_err0, i32 160, ptr @w_err_disc)
  ret void

run_disc:
  %sess_slot = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 2
  call void @discover_all(ptr %sess_slot, ptr %res)

  %cntp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 0
  %wp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 1
  %okp = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 2
  %cnt0 = load i32, ptr %cntp, align 4
  %cnt = call i32 @lml_iclamp(i32 %cnt0, i32 0, i32 16)
  %warns = load i32, ptr %wp, align 4
  %any_ok = load i32, ptr %okp, align 4
  %ok_b = icmp ne i32 %any_ok, 0
  br i1 %ok_b, label %commit, label %fail_ref

commit:
  %st_cntp = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 0
  %st_genp = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 1
  %st_mons = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 4, i64 0
  %src_mons = getelementptr %struct.DiscoveryResult, ptr %res, i64 0, i32 3, i64 0
  %gen0 = load i64, ptr %st_genp, align 8
  %gen1 = add i64 %gen0, 1
  store i64 %gen1, ptr %st_genp, align 8
  store i32 %cnt, ptr %st_cntp, align 4
  %has = icmp sgt i32 %cnt, 0
  br i1 %has, label %copy_mons, label %fill_ev

copy_mons:
  %sz_one = ptrtoint ptr getelementptr (%struct.HwMonitorLinux, ptr null, i64 1) to i64
  %c64 = zext i32 %cnt to i64
  %cp_bytes = mul i64 %sz_one, %c64
  %mc = call ptr @memcpy(ptr %st_mons, ptr %src_mons, i64 %cp_bytes)
  br label %fill_ev

fill_ev:
  %ev_genp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 2
  %ev_rokp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 6
  %ev_scp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 7
  %ev_wcp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 9
  store i64 %gen1, ptr %ev_genp, align 8
  store i32 1, ptr %ev_rokp, align 4
  store i32 %cnt, ptr %ev_scp, align 4
  store i32 %warns, ptr %ev_wcp, align 4
  br i1 %has, label %snap_loop, label %done

snap_loop:
  %i = phi i32 [ 0, %fill_ev ], [ %i1, %snap_loop ]
  %i64 = zext i32 %i to i64
  %hw = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 4, i64 %i64
  %sid = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 0, i64 0
  %snm = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 1, i64 0
  %sbrp = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 6
  %sbr = load i32, ptr %sbrp, align 4
  %did = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 8, i64 %i64, i32 0, i64 0
  %dnm = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 8, i64 %i64, i32 1, i64 0
  %dbrp = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 8, i64 %i64, i32 2
  %c1 = call i32 @lml_wstr_copy(ptr %did, i32 160, ptr %sid)
  %c2 = call i32 @lml_wstr_copy(ptr %dnm, i32 128, ptr %snm)
  store i32 %sbr, ptr %dbrp, align 4
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %snap_loop, label %done

fail_ref:
  %ev_rokp2 = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 6
  store i32 0, ptr %ev_rokp2, align 4
  %ev_err = getelementptr %struct.MonitorEvent, ptr %ev, i64 0, i32 10, i64 0
  %ce = call i32 @lml_wstr_copy(ptr %ev_err, i32 160, ptr @w_err_disc)
  br label %done

done:
  call void @lml_free(ptr %res)
  ret void
}

define internal ptr @worker_find_mon(ptr %st, ptr %id_w) nounwind {
entry:
  %cntp = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 0
  %cnt = load i32, ptr %cntp, align 4
  %has = icmp sgt i32 %cnt, 0
  br i1 %has, label %loop, label %not_found
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %i64 = zext i32 %i to i64
  %hw = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 4, i64 %i64
  %idp = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 0, i64 0
  %eq = call i32 @lml_wstr_eq(ptr %idp, ptr %id_w)
  %m = icmp ne i32 %eq, 0
  br i1 %m, label %found, label %next
found:
  ret ptr %hw
next:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %cnt
  br i1 %more, label %loop, label %not_found
not_found:
  ret ptr null
}

@w_err_disc = private unnamed_addr constant [25 x i16] [
  i16 77, i16 111, i16 110, i16 105, i16 116, i16 111, i16 114, i16 32,
  i16 100, i16 105, i16 115, i16 99, i16 111, i16 118, i16 101, i16 114, i16 121, i16 32,
  i16 102, i16 97, i16 105, i16 108, i16 101, i16 100, i16 0
], align 2 ; "Monitor discovery failed"

define internal ptr @ddc_apply_job_proc(ptr %arg) nounwind {
entry:
  %hwp = getelementptr %struct.DdcApplyJob, ptr %arg, i64 0, i32 0
  %reqp = getelementptr %struct.DdcApplyJob, ptr %arg, i64 0, i32 1
  %prvp = getelementptr %struct.DdcApplyJob, ptr %arg, i64 0, i32 2
  %okp = getelementptr %struct.DdcApplyJob, ptr %arg, i64 0, i32 3
  %hw = load ptr, ptr %hwp, align 8
  %ureq = load i32, ptr %reqp, align 4
  %brp = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 6
  %cur_br = load i32, ptr %brp, align 4
  store i32 %cur_br, ptr %prvp, align 4
  %mxp = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 5
  %mx = load i32, ptr %mxp, align 4
  %raw = call i32 @mon_percent_to_raw(i32 %ureq, i32 0, i32 %mx)
  %pa = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 2, i64 0
  %ok_d = call i32 @ddc_i2c_set_vcp10(ptr %pa, i32 %raw)
  store i32 %ok_d, ptr %okp, align 4
  %good = icmp ne i32 %ok_d, 0
  br i1 %good, label %upd_br, label %done
upd_br:
  store i32 %ureq, ptr %brp, align 4
  br label %done
done:
  ret ptr null
}

define internal void @worker_do_apply(ptr %st, ptr %updates, i32 %ucnt_in, ptr %out_outcomes, ptr %out_count) nounwind {
entry:
  %jobs = alloca [16 x %struct.DdcApplyJob], align 8
  %job_idx = alloca [16 x i32], align 4
  %tids = alloca [16 x i64], align 8
  %t_ok = alloca [16 x i32], align 4

  %ucnt = call i32 @lml_iclamp(i32 %ucnt_in, i32 0, i32 16)
  store i32 %ucnt, ptr %out_count, align 4
  %has = icmp sgt i32 %ucnt, 0
  br i1 %has, label %loop, label %done

loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %ddc_n = phi i32 [ 0, %entry ], [ %ddc_next, %next ]
  %has_dup = phi i1 [ false, %entry ], [ %dup_next, %next ]
  %i64 = zext i32 %i to i64
  %u = getelementptr %struct.BrightnessUpdate, ptr %updates, i64 %i64
  %ugp = getelementptr %struct.BrightnessUpdate, ptr %u, i64 0, i32 0
  %uid = getelementptr %struct.BrightnessUpdate, ptr %u, i64 0, i32 1, i64 0
  %ubp = getelementptr %struct.BrightnessUpdate, ptr %u, i64 0, i32 2
  %ugen = load i64, ptr %ugp, align 8
  %ureq0 = load i32, ptr %ubp, align 4
  %ureq = call i32 @lml_iclamp(i32 %ureq0, i32 0, i32 100)

  %o = getelementptr %struct.ApplyOutcome, ptr %out_outcomes, i64 %i64
  %ogp = getelementptr %struct.ApplyOutcome, ptr %o, i64 0, i32 0
  %oid = getelementptr %struct.ApplyOutcome, ptr %o, i64 0, i32 1, i64 0
  %orq = getelementptr %struct.ApplyOutcome, ptr %o, i64 0, i32 2
  %oef = getelementptr %struct.ApplyOutcome, ptr %o, i64 0, i32 3
  %ohe = getelementptr %struct.ApplyOutcome, ptr %o, i64 0, i32 4
  %ofl = getelementptr %struct.ApplyOutcome, ptr %o, i64 0, i32 5
  store i64 %ugen, ptr %ogp, align 8
  %cid = call i32 @lml_wstr_copy(ptr %oid, i32 160, ptr %uid)
  store i32 %ureq, ptr %orq, align 4

  %st_genp = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 1
  %sgen = load i64, ptr %st_genp, align 8
  %g_eq = icmp eq i64 %ugen, %sgen
  br i1 %g_eq, label %find_hw, label %stale

stale:
  store i32 0, ptr %oef, align 4
  store i32 0, ptr %ohe, align 4
  store i32 0, ptr %ofl, align 4
  br label %next

find_hw:
  %hw = call ptr @worker_find_mon(ptr %st, ptr %uid)
  %found = icmp ne ptr %hw, null
  br i1 %found, label %apply_hw, label %missing

missing:
  store i32 0, ptr %oef, align 4
  store i32 0, ptr %ohe, align 4
  store i32 1, ptr %ofl, align 4
  br label %next

apply_hw:
  %brp = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 6
  %prev = load i32, ptr %brp, align 4
  %kdp = getelementptr %struct.HwMonitorLinux, ptr %hw, i64 0, i32 7
  %kd = load i32, ptr %kdp, align 4
  %is_kde = icmp eq i32 %kd, 1
  br i1 %is_kde, label %do_kde, label %chk_bl

do_kde:
  %sess_slot = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 2
  %ok_k = call i32 @kde_apply_one(ptr %sess_slot, ptr %hw, i32 %ureq)
  br label %record_hw

chk_bl:
  %is_bl = icmp eq i32 %kd, 2
  br i1 %is_bl, label %do_bl, label %queue_ddc

do_bl:
  %sys_slot = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 3
  %ok_b = call i32 @backlight_apply_one(ptr %sys_slot, ptr %hw, i32 %ureq)
  br label %record_hw

record_hw:
  %ok = phi i32 [ %ok_k, %do_kde ], [ %ok_b, %do_bl ]
  %good = icmp ne i32 %ok, 0
  %eff = select i1 %good, i32 %ureq, i32 %prev
  %fl = select i1 %good, i32 0, i32 1
  store i32 %eff, ptr %brp, align 4
  store i32 %eff, ptr %oef, align 4
  store i32 1, ptr %ohe, align 4
  store i32 %fl, ptr %ofl, align 4
  br label %next

queue_ddc:
  %has_prev_d = icmp sgt i32 %ddc_n, 0
  %no_dup_yet = xor i1 %has_dup, true
  %chk_dup = and i1 %has_prev_d, %no_dup_yet
  br i1 %chk_dup, label %dup_loop, label %store_ddc_job

dup_loop:
  %dk = phi i32 [ 0, %queue_ddc ], [ %dk1, %dup_next_it ]
  %dk64 = zext i32 %dk to i64
  %dhwp = getelementptr [16 x %struct.DdcApplyJob], ptr %jobs, i64 0, i64 %dk64, i32 0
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
  %jp = getelementptr [16 x %struct.DdcApplyJob], ptr %jobs, i64 0, i64 %d64
  %j_hw = getelementptr %struct.DdcApplyJob, ptr %jp, i64 0, i32 0
  %j_req = getelementptr %struct.DdcApplyJob, ptr %jp, i64 0, i32 1
  %j_prv = getelementptr %struct.DdcApplyJob, ptr %jp, i64 0, i32 2
  %j_ok = getelementptr %struct.DdcApplyJob, ptr %jp, i64 0, i32 3
  store ptr %hw, ptr %j_hw, align 8
  store i32 %ureq, ptr %j_req, align 4
  store i32 %prev, ptr %j_prv, align 4
  store i32 0, ptr %j_ok, align 4
  %jip = getelementptr [16 x i32], ptr %job_idx, i64 0, i64 %d64
  store i32 %i, ptr %jip, align 4
  %ddc_inc = add i32 %ddc_n, 1
  br label %next

next:
  %ddc_next = phi i32 [ %ddc_n, %stale ], [ %ddc_n, %missing ], [ %ddc_n, %record_hw ], [ %ddc_inc, %store_ddc_job ]
  %dup_next = phi i1 [ %has_dup, %stale ], [ %has_dup, %missing ], [ %has_dup, %record_hw ], [ %dup_after, %store_ddc_job ]
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %ucnt
  br i1 %more, label %loop, label %run_ddc

run_ddc:
  %has_ddc = icmp sgt i32 %ddc_next, 0
  br i1 %has_ddc, label %chk_par, label %done

chk_par:
  %multi = icmp sgt i32 %ddc_next, 1
  %no_dup = xor i1 %dup_next, true
  %do_par = and i1 %multi, %no_dup
  br i1 %do_par, label %spawn_loop, label %seq_ddc

seq_ddc:
  %sq = phi i32 [ 0, %chk_par ], [ %sq1, %seq_ddc ]
  %sq64 = zext i32 %sq to i64
  %jsq = getelementptr [16 x %struct.DdcApplyJob], ptr %jobs, i64 0, i64 %sq64
  %srq = call ptr @ddc_apply_job_proc(ptr %jsq)
  %sq1 = add i32 %sq, 1
  %sqmore = icmp slt i32 %sq1, %ddc_next
  br i1 %sqmore, label %seq_ddc, label %collect_ddc

spawn_loop:
  %si = phi i32 [ 1, %chk_par ], [ %si1, %spawn_next ]
  %s64 = zext i32 %si to i64
  %sjp = getelementptr [16 x %struct.DdcApplyJob], ptr %jobs, i64 0, i64 %s64
  %stp = getelementptr [16 x i64], ptr %tids, i64 0, i64 %s64
  %sokp = getelementptr [16 x i32], ptr %t_ok, i64 0, i64 %s64
  %cr = call i32 @pthread_create(ptr %stp, ptr null, ptr @ddc_apply_job_proc, ptr %sjp)
  %cr_ok = icmp eq i32 %cr, 0
  br i1 %cr_ok, label %spawn_good, label %spawn_sync

spawn_good:
  store i32 1, ptr %sokp, align 4
  br label %spawn_next

spawn_sync:
  store i32 0, ptr %sokp, align 4
  %sr_fb = call ptr @ddc_apply_job_proc(ptr %sjp)
  br label %spawn_next

spawn_next:
  %si1 = add i32 %si, 1
  %smore = icmp slt i32 %si1, %ddc_next
  br i1 %smore, label %spawn_loop, label %run_job0

run_job0:
  %j0 = getelementptr [16 x %struct.DdcApplyJob], ptr %jobs, i64 0, i64 0
  %sr0 = call ptr @ddc_apply_job_proc(ptr %j0)
  br label %join_loop

join_loop:
  %ji = phi i32 [ 1, %run_job0 ], [ %ji1, %join_next ]
  %j64 = zext i32 %ji to i64
  %jokp = getelementptr [16 x i32], ptr %t_ok, i64 0, i64 %j64
  %jok = load i32, ptr %jokp, align 4
  %need_j = icmp ne i32 %jok, 0
  br i1 %need_j, label %do_join, label %join_next

do_join:
  %jtp = getelementptr [16 x i64], ptr %tids, i64 0, i64 %j64
  %jt = load i64, ptr %jtp, align 8
  %jr = call i32 @pthread_join(i64 %jt, ptr null)
  br label %join_next

join_next:
  %ji1 = add i32 %ji, 1
  %jmore = icmp slt i32 %ji1, %ddc_next
  br i1 %jmore, label %join_loop, label %collect_ddc

collect_ddc:
  %ci = phi i32 [ 0, %seq_ddc ], [ 0, %join_next ], [ %ci1, %collect_ddc ]
  %c64 = zext i32 %ci to i64
  %cjp = getelementptr [16 x %struct.DdcApplyJob], ptr %jobs, i64 0, i64 %c64
  %creqp = getelementptr %struct.DdcApplyJob, ptr %cjp, i64 0, i32 1
  %cprvp = getelementptr %struct.DdcApplyJob, ptr %cjp, i64 0, i32 2
  %cokp = getelementptr %struct.DdcApplyJob, ptr %cjp, i64 0, i32 3
  %creq = load i32, ptr %creqp, align 4
  %cprv = load i32, ptr %cprvp, align 4
  %cok = load i32, ptr %cokp, align 4
  %cgood = icmp ne i32 %cok, 0
  %ceff = select i1 %cgood, i32 %creq, i32 %cprv
  %cfl = select i1 %cgood, i32 0, i32 1

  %cidxp = getelementptr [16 x i32], ptr %job_idx, i64 0, i64 %c64
  %cidx = load i32, ptr %cidxp, align 4
  %co64 = zext i32 %cidx to i64
  %co = getelementptr %struct.ApplyOutcome, ptr %out_outcomes, i64 %co64
  %coef = getelementptr %struct.ApplyOutcome, ptr %co, i64 0, i32 3
  %cohe = getelementptr %struct.ApplyOutcome, ptr %co, i64 0, i32 4
  %cofl = getelementptr %struct.ApplyOutcome, ptr %co, i64 0, i32 5
  store i32 %ceff, ptr %coef, align 4
  store i32 1, ptr %cohe, align 4
  store i32 %cfl, ptr %cofl, align 4

  %ci1 = add i32 %ci, 1
  %cmore = icmp slt i32 %ci1, %ddc_next
  br i1 %cmore, label %collect_ddc, label %done

done:
  ret void
}

; ============================================================================
; Background Monitor Worker Thread & Queue API (POSIX pthread)
; ============================================================================

define internal void @worker_push_event(ptr %w, ptr %ev) nounwind {
entry:
  %mtx = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 0
  %lk = call i32 @pthread_mutex_lock(ptr %mtx)
  %ab_p = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 2
  %ab = load i32, ptr %ab_p, align 4
  %is_ab = icmp ne i32 %ab, 0
  br i1 %is_ab, label %drop_ab, label %push

drop_ab:
  %u1 = call i32 @pthread_mutex_unlock(ptr %mtx)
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
  %u2 = call i32 @pthread_mutex_unlock(ptr %mtx)
  call void @lml_free(ptr %ev)
  ret void

enqueue:
  %t64 = zext i32 %tail to i64
  %qslot = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 9, i64 %t64
  store ptr %ev, ptr %qslot, align 8
  store i32 %tail_next, ptr %tp, align 4
  %u3 = call i32 @pthread_mutex_unlock(ptr %mtx)
  call void @app_post_wake(i32 5, i32 0, i32 0, i32 0) ; WAKE_MONITOR_EVENT = 5
  ret void
}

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
  br i1 %e_empty, label %del_sync, label %ev_free
ev_free:
  %e64 = zext i32 %eh to i64
  %eslot = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 9, i64 %e64
  %ev = load ptr, ptr %eslot, align 8
  call void @lml_free(ptr %ev)
  %eh1 = add i32 %eh, 1
  %eh_next = and i32 %eh1, 31
  br label %ev_loop
del_sync:
  %mtx = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 0
  %cv = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 1
  %d1 = call i32 @pthread_cond_destroy(ptr %cv)
  %d2 = call i32 @pthread_mutex_destroy(ptr %mtx)
  call void @lml_free(ptr %w)
  ret void
}

define internal ptr @monitor_worker_thread(ptr %w) nounwind {
entry:
  %sz_st = ptrtoint ptr getelementptr (%struct.WorkerState, ptr null, i64 1) to i64
  %st = call ptr @lml_alloc_zero(i64 %sz_st)
  %mtx = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 0
  %cv = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 1
  %ab_p = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 2
  %chp = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 4
  %ctp = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 5
  %st_ok = icmp ne ptr %st, null
  br i1 %st_ok, label %wait_loop, label %mark_down

wait_loop:
  %lk = call i32 @pthread_mutex_lock(ptr %mtx)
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
  %cw = call i32 @pthread_cond_wait(ptr %cv, ptr %mtx)
  br label %check_cond

pop_cmd:
  %h64 = zext i32 %ch to i64
  %cslot = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 6, i64 %h64
  %cmd = load ptr, ptr %cslot, align 8
  store ptr null, ptr %cslot, align 8
  %ch1 = add i32 %ch, 1
  %ch_next = and i32 %ch1, 15
  store i32 %ch_next, ptr %chp, align 4
  %ul = call i32 @pthread_mutex_unlock(ptr %mtx)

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
  %ue = call i32 @pthread_mutex_unlock(ptr %mtx)
  br label %cleanup

cleanup:
  %s1p = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 2
  %s2p = getelementptr %struct.WorkerState, ptr %st, i64 0, i32 3
  %s1 = load ptr, ptr %s1p, align 8
  %s2 = load ptr, ptr %s2p, align 8
  %hs1 = icmp ne ptr %s1, null
  br i1 %hs1, label %u_s1, label %chk_s2
u_s1:
  call void @g_object_unref(ptr %s1)
  br label %chk_s2
chk_s2:
  %hs2 = icmp ne ptr %s2, null
  br i1 %hs2, label %u_s2, label %free_st
u_s2:
  call void @g_object_unref(ptr %s2)
  br label %free_st
free_st:
  call void @lml_free(ptr %st)
  br label %mark_down

mark_down:
  %lk2 = call i32 @pthread_mutex_lock(ptr %mtx)
  %sd_p = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 3
  store i32 1, ptr %sd_p, align 4
  %ab_end = load i32, ptr %ab_p, align 4
  %ul2 = call i32 @pthread_mutex_unlock(ptr %mtx)
  %is_ab_end = icmp ne i32 %ab_end, 0
  br i1 %is_ab_end, label %free_abandoned, label %wake_end
free_abandoned:
  call void @worker_destroy_and_free(ptr %w)
  br label %ret_null
wake_end:
  call void @app_post_wake(i32 5, i32 0, i32 0, i32 0)
  br label %ret_null
ret_null:
  ret ptr null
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
  %mtx = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 0
  %cv = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 1
  %lk = call i32 @pthread_mutex_lock(ptr %mtx)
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
  %sg = call i32 @pthread_cond_signal(ptr %cv)
  %ul = call i32 @pthread_mutex_unlock(ptr %mtx)
  ret i32 1

fail_unlock:
  %ul2 = call i32 @pthread_mutex_unlock(ptr %mtx)
  call void @lml_free(ptr %cmd)
  br label %fail
fail:
  ret i32 0
}

define dso_local i32 @monitor_worker_start() nounwind {
entry:
  %tid = alloca i64, align 8
  %sz_w = ptrtoint ptr getelementptr (%struct.MonitorWorker, ptr null, i64 1) to i64
  %w = call ptr @lml_alloc_zero(i64 %sz_w)
  %w_ok = icmp ne ptr %w, null
  br i1 %w_ok, label %init_w, label %ret0
ret0:
  ret i32 0
init_w:
  %mtx = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 0
  %cv = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 1
  %i1 = call i32 @pthread_mutex_init(ptr %mtx, ptr null)
  %i2 = call i32 @pthread_cond_init(ptr %cv, ptr null)
  store ptr %w, ptr @g_active_worker, align 8
  store i64 0, ptr %tid, align 8
  %rc = call i32 @pthread_create(ptr %tid, ptr null, ptr @monitor_worker_thread, ptr %w)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %good, label %bad
good:
  %t = load i64, ptr %tid, align 8
  %dt = call i32 @pthread_detach(i64 %t)
  ret i32 1
bad:
  store ptr null, ptr @g_active_worker, align 8
  %d1 = call i32 @pthread_cond_destroy(ptr %cv)
  %d2 = call i32 @pthread_mutex_destroy(ptr %mtx)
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
  %mtx = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 0
  %cv = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 1
  %ab_p = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 2
  %sd_p = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 3
  %lk = call i32 @pthread_mutex_lock(ptr %mtx)
  store i32 1, ptr %ab_p, align 4
  %was_sd = load i32, ptr %sd_p, align 4
  %sg = call i32 @pthread_cond_signal(ptr %cv)
  %ul = call i32 @pthread_mutex_unlock(ptr %mtx)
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
entry:
  %r = call i32 @worker_push_cmd(i32 1, i64 %req_id, ptr null, i32 0)
  ret i32 %r
}

define dso_local i32 @monitor_worker_send_apply(i64 %req_id, ptr %updates, i32 %count) nounwind {
entry:
  %r = call i32 @worker_push_cmd(i32 2, i64 %req_id, ptr %updates, i32 %count)
  ret i32 %r
}

define dso_local i32 @monitor_worker_send_apply_then_refresh(i64 %req_id, ptr %updates, i32 %count) nounwind {
entry:
  %r = call i32 @worker_push_cmd(i32 3, i64 %req_id, ptr %updates, i32 %count)
  ret i32 %r
}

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
  %mtx = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 0
  %lk = call i32 @pthread_mutex_lock(ptr %mtx)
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
  %ul1 = call i32 @pthread_mutex_unlock(ptr %mtx)
  ret ptr %ev

check_sd:
  %sd_p = getelementptr %struct.MonitorWorker, ptr %w, i64 0, i32 3
  %sd = load i32, ptr %sd_p, align 4
  %ul2 = call i32 @pthread_mutex_unlock(ptr %mtx)
  %is_sd = icmp ne i32 %sd, 0
  br i1 %is_sd, label %disc, label %ret_null

ret_null:
  ret ptr null
}
