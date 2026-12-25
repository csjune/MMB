; state_layout.ll -- Monitor state, 5% snap scroll, WheelAccumulator,
; tooltip formatter, worker request tracker, and popup layout/hit-testing.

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
%struct.BrightnessUpdate = type { i64, [160 x i16], i32 }
%struct.ApplyOutcome = type { i64, [160 x i16], i32, i32, i32, i32 }
%struct.SnapshotItem = type { [160 x i16], [128 x i16], i32 }

; External runtime helpers from lml/core
declare float @lml_fmin(float, float)
declare float @lml_fmax(float, float)
declare float @lml_fclamp(float, float, float)
declare i32 @lml_iclamp(i32, i32, i32)
declare i32 @lml_floor_f32_to_i32_saturating(float)
declare i32 @lml_ceil_f32_to_i32_saturating(float)
declare i32 @lml_round_f32_to_i32_saturating(float)
declare i32 @lml_wstr_len(ptr)
declare i32 @lml_wstr_eq(ptr, ptr)
declare i16 @lml_wch_upper_ascii(i16)
declare i32 @lml_wstr_copy(ptr, i32, ptr)
declare i32 @lml_wstr_append(ptr, i32, ptr)
declare i32 @lml_wstr_append_ch(ptr, i32, i16)
declare i32 @lml_wstr_format_u32_dec(ptr, i32, i32)
declare ptr @memset(ptr, i32, i64)

; ============================================================================
; Global monitor state (UI thread owned)
; ============================================================================

@g_monitors = dso_local global [16 x %struct.MonitorItem] zeroinitializer, align 8
@g_monitor_count = dso_local global i32 0, align 4
@g_generation = dso_local global i64 0, align 8

; UTF-16 string constants for tooltip formatting
@s_mmb_ver = private unnamed_addr constant [10 x i16] [i16 77, i16 77, i16 66, i16 32, i16 48, i16 46, i16 53, i16 46, i16 48, i16 0], align 2 ; "MMB 0.5.0"
@s_bright_prefix = private unnamed_addr constant [13 x i16] [i16 66, i16 114, i16 105, i16 103, i16 104, i16 116, i16 110, i16 101, i16 115, i16 115, i16 58, i16 32, i16 0], align 2 ; "Brightness: "
@s_colon_sp = private unnamed_addr constant [3 x i16] [i16 58, i16 32, i16 0], align 2 ; ": "
@s_pct = private unnamed_addr constant [2 x i16] [i16 37, i16 0], align 2 ; "%"
@s_nl = private unnamed_addr constant [2 x i16] [i16 10, i16 0], align 2 ; "\n"
@s_nl_plus = private unnamed_addr constant [3 x i16] [i16 10, i16 43, i16 0], align 2 ; "\n+"
@s_more = private unnamed_addr constant [6 x i16] [i16 32, i16 109, i16 111, i16 114, i16 101, i16 0], align 2 ; " more"

; ============================================================================
; MMB-specific UTF-16 helpers
; ============================================================================

define dso_local i32 @wstr_append_u32(ptr %dst, i32 %cap, i32 %val) nounwind {
entry:
  %num = alloca [16 x i16], align 2
  %n = call i32 @lml_wstr_format_u32_dec(ptr %num, i32 16, i32 %val)
  %r = call i32 @lml_wstr_append(ptr %dst, i32 %cap, ptr %num)
  ret i32 %r
}

; Normalizes PnP IDs in place: '#' and '/' -> '\', ASCII -> uppercase.
define dso_local void @wstr_normalize_pnp(ptr %s) nounwind {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %norm ]
  %p = getelementptr i16, ptr %s, i64 %i
  %c0 = load i16, ptr %p, align 2
  %end = icmp eq i16 %c0, 0
  br i1 %end, label %done, label %norm
norm:
  %is_hash = icmp eq i16 %c0, 35  ; '#'
  %is_slash = icmp eq i16 %c0, 47 ; '/'
  %rep = or i1 %is_hash, %is_slash
  %c1 = select i1 %rep, i16 92, i16 %c0 ; '\'
  %c2 = call i16 @lml_wch_upper_ascii(i16 %c1)
  store i16 %c2, ptr %p, align 2
  %next = add i64 %i, 1
  br label %loop
done:
  ret void
}

; ============================================================================
; Brightness scroll math & WheelAccumulator
; ============================================================================

; Moves current by `steps` 5% steps in O(1), snapping to the 5% grid first.
define dso_local i32 @state_brightness_after_scroll(i32 %current, i32 %steps) nounwind {
entry:
  %zero = icmp eq i32 %steps, 0
  br i1 %zero, label %ret_cur, label %calc
ret_cur:
  ret i32 %current
calc:
  %pos = icmp sgt i32 %steps, 0
  %c64 = sext i32 %current to i64
  %s64 = sext i32 %steps to i64
  ; Step 1: snap to next/prev 5% grid point in i64 to avoid signed overflow.
  %c_div = sdiv i64 %c64, 5
  %up_step = add i64 %c_div, 1
  %up_val = mul i64 %up_step, 5
  %c_p4 = add i64 %c64, 4
  %cp4_div = sdiv i64 %c_p4, 5
  %dn_step = sub i64 %cp4_div, 1
  %dn_val = mul i64 %dn_step, 5
  %raw64 = select i1 %pos, i64 %up_val, i64 %dn_val
  %ge0 = icmp sgt i64 %raw64, 0
  %cl0 = select i1 %ge0, i64 %raw64, i64 0
  %le100 = icmp slt i64 %cl0, 100
  %v1_64 = select i1 %le100, i64 %cl0, i64 100
  %v1 = trunc i64 %v1_64 to i32

  ; Remaining (|steps| - 1) steps move strictly by +/-5, saturating within 20 steps.
  %neg_s64 = sub i64 0, %s64
  %abs_s64 = select i1 %pos, i64 %s64, i64 %neg_s64
  %rem64 = sub i64 %abs_s64, 1
  %gt20 = icmp sgt i64 %rem64, 20
  %rem_cl64 = select i1 %gt20, i64 20, i64 %rem64
  %rem = trunc i64 %rem_cl64 to i32
  %delta = mul i32 %rem, 5
  %up_res = add i32 %v1, %delta
  %dn_res = sub i32 %v1, %delta
  %res_raw = select i1 %pos, i32 %up_res, i32 %dn_res
  %res = call i32 @lml_iclamp(i32 %res_raw, i32 0, i32 100)
  ret i32 %res
}

; Turns raw WM_MOUSEWHEEL deltas (120 per notch) into whole steps.
define dso_local i32 @wheel_accumulate(ptr %rem_ptr, i32 %delta) nounwind {
entry:
  %rem0 = load i32, ptr %rem_ptr, align 4
  %d_pos = icmp sgt i32 %delta, 0
  %d_neg = icmp slt i32 %delta, 0
  %r_pos = icmp sgt i32 %rem0, 0
  %r_neg = icmp slt i32 %rem0, 0
  %flip1 = and i1 %d_pos, %r_neg
  %flip2 = and i1 %d_neg, %r_pos
  %flipped = or i1 %flip1, %flip2
  %rem1 = select i1 %flipped, i32 0, i32 %rem0
  %r64 = sext i32 %rem1 to i64
  %d64 = sext i32 %delta to i64
  %sum = add i64 %r64, %d64
  %steps64 = sdiv i64 %sum, 120
  %rem64 = srem i64 %sum, 120
  %steps = trunc i64 %steps64 to i32
  %new_rem = trunc i64 %rem64 to i32
  store i32 %new_rem, ptr %rem_ptr, align 4
  ret i32 %steps
}

; ============================================================================
; Monitor state operations
; ============================================================================

define dso_local i32 @state_find_row(ptr %id_w) nounwind {
entry:
  %count = load i32, ptr @g_monitor_count, align 4
  %empty = icmp sle i32 %count, 0
  br i1 %empty, label %not_found, label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %idx = zext i32 %i to i64
  %idp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 0, i64 0
  %eq = call i32 @lml_wstr_eq(ptr %idp, ptr %id_w)
  %found = icmp ne i32 %eq, 0
  br i1 %found, label %hit, label %next
hit:
  ret i32 %i
next:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %count
  br i1 %more, label %loop, label %not_found
not_found:
  ret i32 -1
}

define dso_local i32 @state_set_row_brightness(i32 %row, i32 %value) nounwind {
entry:
  %count = load i32, ptr @g_monitor_count, align 4
  %bad1 = icmp slt i32 %row, 0
  %bad2 = icmp sge i32 %row, %count
  %bad = or i1 %bad1, %bad2
  br i1 %bad, label %no_change, label %check
check:
  %idx = zext i32 %row to i64
  %bp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 2
  %cur = load i32, ptr %bp, align 4
  %same = icmp eq i32 %cur, %value
  br i1 %same, label %no_change, label %apply
apply:
  store i32 %value, ptr %bp, align 4
  %pp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 4
  store i32 %value, ptr %pp, align 4
  %hp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 5
  store i32 1, ptr %hp, align 4
  ret i32 1
no_change:
  ret i32 0
}

define dso_local void @state_replace_snapshots(i64 %gen, ptr %snaps, i32 %count_in) nounwind {
entry:
  %count = call i32 @lml_iclamp(i32 %count_in, i32 0, i32 16)
  store i64 %gen, ptr @g_generation, align 8
  store i32 %count, ptr @g_monitor_count, align 4
  %empty = icmp eq i32 %count, 0
  br i1 %empty, label %done, label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %loop ]
  %idx = zext i32 %i to i64
  %src_id = getelementptr %struct.SnapshotItem, ptr %snaps, i64 %idx, i32 0, i64 0
  %src_nm = getelementptr %struct.SnapshotItem, ptr %snaps, i64 %idx, i32 1, i64 0
  %src_br = getelementptr %struct.SnapshotItem, ptr %snaps, i64 %idx, i32 2
  %br0 = load i32, ptr %src_br, align 4
  %br = call i32 @lml_iclamp(i32 %br0, i32 0, i32 100)

  %dst_id = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 0, i64 0
  %dst_nm = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 1, i64 0
  %dst_br = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 2
  %dst_cf = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 3
  %dst_pd = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 4
  %dst_hp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 5

  %c1 = call i32 @lml_wstr_copy(ptr %dst_id, i32 160, ptr %src_id)
  %c2 = call i32 @lml_wstr_copy(ptr %dst_nm, i32 128, ptr %src_nm)
  store i32 %br, ptr %dst_br, align 4
  store i32 %br, ptr %dst_cf, align 4
  store i32 %br, ptr %dst_pd, align 4
  store i32 0, ptr %dst_hp, align 4

  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %count
  br i1 %more, label %loop, label %done
done:
  ret void
}

define dso_local void @state_clear() nounwind {
  store i64 0, ptr @g_generation, align 8
  store i32 0, ptr @g_monitor_count, align 4
  ret void
}

define dso_local i32 @state_update_brightness(ptr %id_w, i32 %val_in, i32 %sync_all) nounwind {
entry:
  %val = call i32 @lml_iclamp(i32 %val_in, i32 0, i32 100)
  %is_sync = icmp ne i32 %sync_all, 0
  br i1 %is_sync, label %sync_path, label %single_path
sync_path:
  %count = load i32, ptr @g_monitor_count, align 4
  %empty = icmp sle i32 %count, 0
  br i1 %empty, label %ret0, label %sloop
sloop:
  %i = phi i32 [ 0, %sync_path ], [ %i1, %sloop ]
  %chg = phi i32 [ 0, %sync_path ], [ %chg1, %sloop ]
  %c = call i32 @state_set_row_brightness(i32 %i, i32 %val)
  %chg1 = or i32 %chg, %c
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %count
  br i1 %more, label %sloop, label %sdone
sdone:
  ret i32 %chg1
single_path:
  %row = call i32 @state_find_row(ptr %id_w)
  %ok = icmp sge i32 %row, 0
  br i1 %ok, label %do_single, label %ret0
do_single:
  %sc = call i32 @state_set_row_brightness(i32 %row, i32 %val)
  ret i32 %sc
ret0:
  ret i32 0
}

define dso_local i32 @state_scroll_all(i32 %steps, i32 %sync_all) nounwind {
entry:
  %count = load i32, ptr @g_monitor_count, align 4
  %empty = icmp sle i32 %count, 0
  br i1 %empty, label %ret0, label %branch
branch:
  %is_sync = icmp ne i32 %sync_all, 0
  br i1 %is_sync, label %sync_start, label %ind_loop
sync_start:
  %b0p = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 0, i32 2
  %b0 = load i32, ptr %b0p, align 4
  %synced_val = call i32 @state_brightness_after_scroll(i32 %b0, i32 %steps)
  br label %sync_loop
sync_loop:
  %si = phi i32 [ 0, %sync_start ], [ %si1, %sync_loop ]
  %schg = phi i32 [ 0, %sync_start ], [ %schg1, %sync_loop ]
  %sc = call i32 @state_set_row_brightness(i32 %si, i32 %synced_val)
  %schg1 = or i32 %schg, %sc
  %si1 = add i32 %si, 1
  %smore = icmp slt i32 %si1, %count
  br i1 %smore, label %sync_loop, label %sync_done
sync_done:
  ret i32 %schg1
ind_loop:
  %i = phi i32 [ 0, %branch ], [ %i1, %ind_loop ]
  %chg = phi i32 [ 0, %branch ], [ %chg1, %ind_loop ]
  %idx = zext i32 %i to i64
  %bp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 2
  %cur = load i32, ptr %bp, align 4
  %ind_val = call i32 @state_brightness_after_scroll(i32 %cur, i32 %steps)
  %c = call i32 @state_set_row_brightness(i32 %i, i32 %ind_val)
  %chg1 = or i32 %chg, %c
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %count
  br i1 %more, label %ind_loop, label %ind_done
ind_done:
  ret i32 %chg1
ret0:
  ret i32 0
}

define dso_local i32 @state_has_pending() nounwind {
entry:
  %count = load i32, ptr @g_monitor_count, align 4
  %empty = icmp sle i32 %count, 0
  br i1 %empty, label %no, label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %idx = zext i32 %i to i64
  %hp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 5
  %h = load i32, ptr %hp, align 4
  %yes_b = icmp ne i32 %h, 0
  br i1 %yes_b, label %yes, label %next
yes:
  ret i32 1
next:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %count
  br i1 %more, label %loop, label %no
no:
  ret i32 0
}

define dso_local i32 @state_take_pending(ptr %out, i32 %max_out) nounwind {
entry:
  %count = load i32, ptr @g_monitor_count, align 4
  %gen = load i64, ptr @g_generation, align 8
  %empty = icmp sle i32 %count, 0
  br i1 %empty, label %done0, label %loop
done0:
  ret i32 0
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %out_n = phi i32 [ 0, %entry ], [ %out_n1, %next ]
  %idx = zext i32 %i to i64
  %hp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 5
  %h = load i32, ptr %hp, align 4
  %take_ok = icmp ne i32 %h, 0
  %room = icmp slt i32 %out_n, %max_out
  %do_take = and i1 %take_ok, %room
  br i1 %do_take, label %copy_item, label %skip_item
copy_item:
  store i32 0, ptr %hp, align 4
  %src_id = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 0, i64 0
  %src_pv = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 4
  %pv = load i32, ptr %src_pv, align 4
  %oidx = zext i32 %out_n to i64
  %dst_gen = getelementptr %struct.BrightnessUpdate, ptr %out, i64 %oidx, i32 0
  %dst_id = getelementptr %struct.BrightnessUpdate, ptr %out, i64 %oidx, i32 1, i64 0
  %dst_val = getelementptr %struct.BrightnessUpdate, ptr %out, i64 %oidx, i32 2
  store i64 %gen, ptr %dst_gen, align 8
  %c = call i32 @lml_wstr_copy(ptr %dst_id, i32 160, ptr %src_id)
  store i32 %pv, ptr %dst_val, align 4
  %out_inc = add i32 %out_n, 1
  br label %next
skip_item:
  br label %next
next:
  %out_n1 = phi i32 [ %out_inc, %copy_item ], [ %out_n, %skip_item ]
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %count
  br i1 %more, label %loop, label %done
done:
  ret i32 %out_n1
}

define dso_local void @state_restore_unsent(ptr %updates, i32 %count) nounwind {
entry:
  %gen = load i64, ptr @g_generation, align 8
  %empty = icmp sle i32 %count, 0
  br i1 %empty, label %done, label %loop
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %idx = zext i32 %i to i64
  %ugenp = getelementptr %struct.BrightnessUpdate, ptr %updates, i64 %idx, i32 0
  %ugen = load i64, ptr %ugenp, align 8
  %same_gen = icmp eq i64 %ugen, %gen
  br i1 %same_gen, label %find_row, label %next
find_row:
  %uid = getelementptr %struct.BrightnessUpdate, ptr %updates, i64 %idx, i32 1, i64 0
  %row = call i32 @state_find_row(ptr %uid)
  %found = icmp sge i32 %row, 0
  br i1 %found, label %check_row, label %next
check_row:
  %ridx = zext i32 %row to i64
  %hp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %ridx, i32 5
  %h = load i32, ptr %hp, align 4
  %no_pend = icmp eq i32 %h, 0
  br i1 %no_pend, label %check_val, label %next
check_val:
  %uvalp = getelementptr %struct.BrightnessUpdate, ptr %updates, i64 %idx, i32 2
  %uval = load i32, ptr %uvalp, align 4
  %brp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %ridx, i32 2
  %br = load i32, ptr %brp, align 4
  %matches = icmp eq i32 %br, %uval
  br i1 %matches, label %restore, label %next
restore:
  %cfp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %ridx, i32 3
  %cf = load i32, ptr %cfp, align 4
  store i32 %cf, ptr %brp, align 4
  br label %next
next:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %count
  br i1 %more, label %loop, label %done
done:
  ret void
}

; Reconciles apply outcomes; returns number of failed outcomes.
define dso_local i32 @state_reconcile_apply(ptr %outcomes, i32 %count) nounwind {
entry:
  %gen = load i64, ptr @g_generation, align 8
  %empty = icmp sle i32 %count, 0
  br i1 %empty, label %ret0, label %loop
ret0:
  ret i32 0
loop:
  %i = phi i32 [ 0, %entry ], [ %i1, %next ]
  %errs = phi i32 [ 0, %entry ], [ %errs1, %next ]
  %idx = zext i32 %i to i64
  %ogenp = getelementptr %struct.ApplyOutcome, ptr %outcomes, i64 %idx, i32 0
  %ogen = load i64, ptr %ogenp, align 8
  %same_gen = icmp eq i64 %ogen, %gen
  br i1 %same_gen, label %check_fail, label %next_same
check_fail:
  %oid = getelementptr %struct.ApplyOutcome, ptr %outcomes, i64 %idx, i32 1, i64 0
  %oreqp = getelementptr %struct.ApplyOutcome, ptr %outcomes, i64 %idx, i32 2
  %oeffp = getelementptr %struct.ApplyOutcome, ptr %outcomes, i64 %idx, i32 3
  %oheffp = getelementptr %struct.ApplyOutcome, ptr %outcomes, i64 %idx, i32 4
  %ofailp = getelementptr %struct.ApplyOutcome, ptr %outcomes, i64 %idx, i32 5
  %ofail = load i32, ptr %ofailp, align 4
  %oheff = load i32, ptr %oheffp, align 4
  %oeff = load i32, ptr %oeffp, align 4
  %row = call i32 @state_find_row(ptr %oid)
  %is_fail = icmp ne i32 %ofail, 0
  br i1 %is_fail, label %on_fail, label %on_ok
on_ok:
  %ok_upd = icmp sge i32 %row, 0
  %has_eff = icmp ne i32 %oheff, 0
  %upd_cf = and i1 %ok_upd, %has_eff
  br i1 %upd_cf, label %set_cf, label %next_same
set_cf:
  %ridx_ok = zext i32 %row to i64
  %cfp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %ridx_ok, i32 3
  store i32 %oeff, ptr %cfp, align 4
  br label %next_same
on_fail:
  %errs_inc = add i32 %errs, 1
  %row_ok = icmp sge i32 %row, 0
  br i1 %row_ok, label %check_rev, label %next_fail
check_rev:
  %ridx_f = zext i32 %row to i64
  %hp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %ridx_f, i32 5
  %h = load i32, ptr %hp, align 4
  %no_pend = icmp eq i32 %h, 0
  br i1 %no_pend, label %check_req, label %next_fail
check_req:
  %oreq = load i32, ptr %oreqp, align 4
  %brp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %ridx_f, i32 2
  %br = load i32, ptr %brp, align 4
  %eq_req = icmp eq i32 %br, %oreq
  br i1 %eq_req, label %do_rev, label %next_fail
do_rev:
  %has_eff2 = icmp ne i32 %oheff, 0
  %cfp_f = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %ridx_f, i32 3
  %cf_f = load i32, ptr %cfp_f, align 4
  %rev_val = select i1 %has_eff2, i32 %oeff, i32 %cf_f
  store i32 %rev_val, ptr %brp, align 4
  br label %next_fail
next_same:
  br label %next
next_fail:
  br label %next
next:
  %errs1 = phi i32 [ %errs, %next_same ], [ %errs_inc, %next_fail ]
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %count
  br i1 %more, label %loop, label %done
done:
  ret i32 %errs1
}

define dso_local void @state_rollback_reset(ptr %in_flight, i32 %count) nounwind {
entry:
  ; First restore every row that still has local pending changes back to confirmed
  %mc = load i32, ptr @g_monitor_count, align 4
  %has_m = icmp sgt i32 %mc, 0
  br i1 %has_m, label %ploop, label %rest_inflight
ploop:
  %i = phi i32 [ 0, %entry ], [ %i1, %pnext ]
  %idx = zext i32 %i to i64
  %hp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 5
  %h = load i32, ptr %hp, align 4
  %is_p = icmp ne i32 %h, 0
  br i1 %is_p, label %prestore, label %pnext
prestore:
  store i32 0, ptr %hp, align 4
  %cfp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 3
  %brp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 2
  %cf = load i32, ptr %cfp, align 4
  store i32 %cf, ptr %brp, align 4
  br label %pnext
pnext:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %mc
  br i1 %more, label %ploop, label %rest_inflight
rest_inflight:
  call void @state_restore_unsent(ptr %in_flight, i32 %count)
  ret void
}

define dso_local i32 @state_brightness_for(ptr %id_w) nounwind {
entry:
  %row = call i32 @state_find_row(ptr %id_w)
  %found = icmp sge i32 %row, 0
  br i1 %found, label %hit, label %def
hit:
  %idx = zext i32 %row to i64
  %bp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %idx, i32 2
  %v = load i32, ptr %bp, align 4
  ret i32 %v
def:
  ret i32 50
}

; ============================================================================
; Tray tooltip formatter (fits strictly inside NOTIFYICONDATAW::szTip[128])
; ============================================================================

define private void @elide_name(ptr %dst, i32 %max_chars, ptr %src) nounwind {
entry:
  %len = call i32 @lml_wstr_len(ptr %src)
  %fits = icmp sle i32 %len, %max_chars
  br i1 %fits, label %copy_full, label %copy_elide
copy_full:
  %c = call i32 @lml_wstr_copy(ptr %dst, i32 64, ptr %src)
  ret void
copy_elide:
  %keep = sub i32 %max_chars, 1
  %cap = add i32 %keep, 1
  %c2 = call i32 @lml_wstr_copy(ptr %dst, i32 %cap, ptr %src)
  %kidx = zext i32 %c2 to i64
  %ep = getelementptr i16, ptr %dst, i64 %kidx
  store i16 8230, ptr %ep, align 2 ; U+2026 ellipsis
  %nidx = add i64 %kidx, 1
  %np = getelementptr i16, ptr %dst, i64 %nidx
  store i16 0, ptr %np, align 2
  ret void
}

define dso_local void @state_format_tooltip(ptr %dst128) nounwind {
entry:
  %line = alloca [64 x i16], align 2
  %elided = alloca [64 x i16], align 2
  %c0 = call i32 @lml_wstr_copy(ptr %dst128, i32 128, ptr @s_mmb_ver)
  %count = load i32, ptr @g_monitor_count, align 4
  %empty = icmp sle i32 %count, 0
  br i1 %empty, label %done, label %check_equal
check_equal:
  %b0p = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 0, i32 2
  %b0 = load i32, ptr %b0p, align 4
  br label %eq_loop
eq_loop:
  %ei = phi i32 [ 1, %check_equal ], [ %ei1, %eq_next ]
  %edone = icmp sge i32 %ei, %count
  br i1 %edone, label %single_summary, label %eq_body
eq_body:
  %eidx = zext i32 %ei to i64
  %ebp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %eidx, i32 2
  %eb = load i32, ptr %ebp, align 4
  %same = icmp eq i32 %eb, %b0
  br i1 %same, label %eq_next, label %multi_summary
eq_next:
  %ei1 = add i32 %ei, 1
  br label %eq_loop
single_summary:
  %a1 = call i32 @lml_wstr_append(ptr %dst128, i32 128, ptr @s_nl)
  %a2 = call i32 @lml_wstr_append(ptr %dst128, i32 128, ptr @s_bright_prefix)
  %a3 = call i32 @wstr_append_u32(ptr %dst128, i32 128, i32 %b0)
  %a4 = call i32 @lml_wstr_append(ptr %dst128, i32 128, ptr @s_pct)
  ret void
multi_summary:
  ; Budget: 127 total units in szTip; %c0 is the length of @s_mmb_ver.
  br label %mloop
mloop:
  %mi = phi i32 [ 0, %multi_summary ], [ %mi1, %m_appended ]
  %cur_len = phi i32 [ %c0, %multi_summary ], [ %new_len, %m_appended ]
  %mdone = icmp sge i32 %mi, %count
  br i1 %mdone, label %done, label %mbuild
mbuild:
  %midx = zext i32 %mi to i64
  %nmp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %midx, i32 1, i64 0
  %mbrp = getelementptr [16 x %struct.MonitorItem], ptr @g_monitors, i64 0, i64 %midx, i32 2
  %mbr = load i32, ptr %mbrp, align 4
  call void @elide_name(ptr %elided, i32 24, ptr %nmp)
  %l1 = call i32 @lml_wstr_copy(ptr %line, i32 64, ptr %elided)
  %l2 = call i32 @lml_wstr_append(ptr %line, i32 64, ptr @s_colon_sp)
  %l3 = call i32 @wstr_append_u32(ptr %line, i32 64, i32 %mbr)
  %l4 = call i32 @lml_wstr_append(ptr %line, i32 64, ptr @s_pct)

  %shown = add i32 %mi, 1
  %rem = sub i32 %count, %shown
  ; Suffix "\n+XX more" takes at most 9 chars when rem > 0, 0 when rem == 0
  %has_rem = icmp sgt i32 %rem, 0
  %suf_len = select i1 %has_rem, i32 9, i32 0
  %need_nl = add i32 %cur_len, 1
  %next_used = add i32 %need_nl, %l4
  %total_need = add i32 %next_used, %suf_len
  %fits_line = icmp sle i32 %total_need, 127
  br i1 %fits_line, label %m_append, label %m_overflow
m_append:
  %ma1 = call i32 @lml_wstr_append(ptr %dst128, i32 128, ptr @s_nl)
  %new_len = call i32 @lml_wstr_append(ptr %dst128, i32 128, ptr %line)
  %mi1 = add i32 %mi, 1
  br label %m_appended
m_appended:
  br label %mloop
m_overflow:
  %left = sub i32 %count, %mi
  %ov1 = call i32 @lml_wstr_append(ptr %dst128, i32 128, ptr @s_nl_plus)
  %ov2 = call i32 @wstr_append_u32(ptr %dst128, i32 128, i32 %left)
  %ov3 = call i32 @lml_wstr_append(ptr %dst128, i32 128, ptr @s_more)
  br label %done
done:
  ret void
}

; ============================================================================
; Popup layout, placement, hit-testing, and scroll math
; ============================================================================

define dso_local i32 @layout_rect_contains(ptr %r, float %x, float %y) nounwind {
  %lp = getelementptr %struct.RectF, ptr %r, i64 0, i32 0
  %tp = getelementptr %struct.RectF, ptr %r, i64 0, i32 1
  %rp = getelementptr %struct.RectF, ptr %r, i64 0, i32 2
  %bp = getelementptr %struct.RectF, ptr %r, i64 0, i32 3
  %l = load float, ptr %lp, align 4
  %t = load float, ptr %tp, align 4
  %ri = load float, ptr %rp, align 4
  %b = load float, ptr %bp, align 4
  %c1 = fcmp oge float %x, %l
  %c2 = fcmp olt float %x, %ri
  %c3 = fcmp oge float %y, %t
  %c4 = fcmp olt float %y, %b
  %a = and i1 %c1, %c2
  %c = and i1 %c3, %c4
  %ok = and i1 %a, %c
  %res = zext i1 %ok to i32
  ret i32 %res
}

define dso_local float @layout_content_height(i32 %count) nounwind {
  %z = icmp sle i32 %count, 0
  br i1 %z, label %ret0, label %calc
ret0:
  ret float 0.0
calc:
  %cf = sitofp i32 %count to float
  %rows = fmul float %cf, 7.000000e+01
  %gaps_n = fsub float %cf, 1.000000e+00
  %gaps = fmul float %gaps_n, 1.200000e+01
  %h = fadd float %rows, %gaps
  ret float %h
}

define dso_local float @layout_popup_height_for_count(i32 %count) nounwind {
  %z = icmp sle i32 %count, 0
  br i1 %z, label %empty, label %nonempty
empty:
  br label %join
nonempty:
  %ch = call float @layout_content_height(i32 %count)
  br label %join
join:
  %body = phi float [ 1.040000e+02, %empty ], [ %ch, %nonempty ]
  %raw = fadd float 7.500000e+01, %body
  %clamped = call float @lml_fclamp(float %raw, float 1.480000e+02, float 5.600000e+02)
  ret float %clamped
}

define dso_local i32 @layout_clamp_work_area(i32 %val, i32 %start, i32 %end, i32 %size) nounwind {
  %minv = add i32 %start, 12
  %end_s = sub i32 %end, %size
  %maxv = sub i32 %end_s, 12
  %inv = icmp slt i32 %maxv, %minv
  br i1 %inv, label %ret_min, label %do_clamp
ret_min:
  ret i32 %minv
do_clamp:
  %r = call i32 @lml_iclamp(i32 %val, i32 %minv, i32 %maxv)
  ret i32 %r
}

define dso_local void @layout_popup_placement(i32 %count, ptr %wa, float %fallback_scale, ptr %out) nounwind {
entry:
  %base_h = call float @layout_popup_height_for_count(i32 %count)
  %vp = getelementptr %struct.WorkArea, ptr %wa, i64 0, i32 5
  %valid = load i32, ptr %vp, align 4
  %has_wa = icmp ne i32 %valid, 0
  br i1 %has_wa, label %with_wa, label %no_wa
with_wa:
  %lp = getelementptr %struct.WorkArea, ptr %wa, i64 0, i32 0
  %tp = getelementptr %struct.WorkArea, ptr %wa, i64 0, i32 1
  %rp = getelementptr %struct.WorkArea, ptr %wa, i64 0, i32 2
  %bp = getelementptr %struct.WorkArea, ptr %wa, i64 0, i32 3
  %sp = getelementptr %struct.WorkArea, ptr %wa, i64 0, i32 4
  %al = load i32, ptr %lp, align 4
  %at = load i32, ptr %tp, align 4
  %ar = load i32, ptr %rp, align 4
  %ab = load i32, ptr %bp, align 4
  %asc0 = load float, ptr %sp, align 4
  %asc = call float @lml_fmax(float %asc0, float 1.0)
  %ah_px0 = sub i32 %ab, %at
  %ah_px = sub i32 %ah_px0, 24
  %ah_f = sitofp i32 %ah_px to float
  %ah_dip0 = fdiv float %ah_f, %asc
  %ah_dip = call float @lml_fmax(float %ah_dip0, float 1.480000e+02)
  %log_h = call float @lml_fmin(float %base_h, float %ah_dip)

  %wf = fmul float 3.480000e+02, %asc
  %hf = fmul float %log_h, %asc
  %w0 = call i32 @lml_ceil_f32_to_i32_saturating(float %wf)
  %h0 = call i32 @lml_ceil_f32_to_i32_saturating(float %hf)
  %w = call i32 @lml_iclamp(i32 %w0, i32 1, i32 10000)
  %h = call i32 @lml_iclamp(i32 %h0, i32 1, i32 10000)
  %tx0 = sub i32 %ar, %w
  %tx = sub i32 %tx0, 12
  %ty0 = sub i32 %ab, %h
  %ty = sub i32 %ty0, 12
  %px = call i32 @layout_clamp_work_area(i32 %tx, i32 %al, i32 %ar, i32 %w)
  %py = call i32 @layout_clamp_work_area(i32 %ty, i32 %at, i32 %ab, i32 %h)
  br label %store
no_wa:
  %fsc = call float @lml_fmax(float %fallback_scale, float 1.0)
  %wf2 = fmul float 3.480000e+02, %fsc
  %hf2 = fmul float %base_h, %fsc
  %w20 = call i32 @lml_ceil_f32_to_i32_saturating(float %wf2)
  %h20 = call i32 @lml_ceil_f32_to_i32_saturating(float %hf2)
  %w2 = call i32 @lml_iclamp(i32 %w20, i32 1, i32 10000)
  %h2 = call i32 @lml_iclamp(i32 %h20, i32 1, i32 10000)
  br label %store
store:
  %fx = phi i32 [ %px, %with_wa ], [ 12, %no_wa ]
  %fy = phi i32 [ %py, %with_wa ], [ 12, %no_wa ]
  %fw = phi i32 [ %w, %with_wa ], [ %w2, %no_wa ]
  %fh = phi i32 [ %h, %with_wa ], [ %h2, %no_wa ]
  %flh = phi float [ %log_h, %with_wa ], [ %base_h, %no_wa ]
  %ox = getelementptr %struct.PopupPlacement, ptr %out, i64 0, i32 0
  %oy = getelementptr %struct.PopupPlacement, ptr %out, i64 0, i32 1
  %ow = getelementptr %struct.PopupPlacement, ptr %out, i64 0, i32 2
  %oh = getelementptr %struct.PopupPlacement, ptr %out, i64 0, i32 3
  %olh = getelementptr %struct.PopupPlacement, ptr %out, i64 0, i32 4
  store i32 %fx, ptr %ox, align 4
  store i32 %fy, ptr %oy, align 4
  store i32 %fw, ptr %ow, align 4
  store i32 %fh, ptr %oh, align 4
  store float %flh, ptr %olh, align 4
  ret void
}

define private void @set_rectf(ptr %r, float %x, float %y, float %w, float %h) nounwind {
  %p0 = getelementptr %struct.RectF, ptr %r, i64 0, i32 0
  %p1 = getelementptr %struct.RectF, ptr %r, i64 0, i32 1
  %p2 = getelementptr %struct.RectF, ptr %r, i64 0, i32 2
  %p3 = getelementptr %struct.RectF, ptr %r, i64 0, i32 3
  %x2 = fadd float %x, %w
  %y2 = fadd float %y, %h
  store float %x, ptr %p0, align 4
  store float %y, ptr %p1, align 4
  store float %x2, ptr %p2, align 4
  store float %y2, ptr %p3, align 4
  ret void
}

define dso_local void @layout_compute(float %logical_height, i32 %count, ptr %out) nounwind {
  %h = call float @lml_fmax(float %logical_height, float 1.480000e+02)
  %body_h0 = fsub float %h, 7.500000e+01
  %body_h = call float @lml_fmax(float %body_h0, float 0.0)
  %div_y = fadd float %body_h, 2.000000e+01
  %footer_y = fadd float %div_y, 1.000000e+00
  %btn_y = fadd float %footer_y, 1.000000e+01

  %wp = getelementptr %struct.PopupLayout, ptr %out, i64 0, i32 0
  %hp = getelementptr %struct.PopupLayout, ptr %out, i64 0, i32 1
  store float 3.480000e+02, ptr %wp, align 4
  store float %h, ptr %hp, align 4

  %vp = getelementptr %struct.PopupLayout, ptr %out, i64 0, i32 2
  call void @set_rectf(ptr %vp, float 1.400000e+01, float 1.000000e+01, float 3.200000e+02, float %body_h)

  %dv = getelementptr %struct.PopupLayout, ptr %out, i64 0, i32 3
  call void @set_rectf(ptr %dv, float 0.0, float %div_y, float 3.480000e+02, float 1.0)

  ; Buttons: refresh x=302, theme x=262, sync x=222, status x=14 w=200
  %st = getelementptr %struct.PopupLayout, ptr %out, i64 0, i32 4
  call void @set_rectf(ptr %st, float 1.400000e+01, float %btn_y, float 2.000000e+02, float 3.200000e+01)
  %sb = getelementptr %struct.PopupLayout, ptr %out, i64 0, i32 5
  call void @set_rectf(ptr %sb, float 2.220000e+02, float %btn_y, float 3.200000e+01, float 3.200000e+01)
  %tb = getelementptr %struct.PopupLayout, ptr %out, i64 0, i32 6
  call void @set_rectf(ptr %tb, float 2.620000e+02, float %btn_y, float 3.200000e+01, float 3.200000e+01)
  %rb = getelementptr %struct.PopupLayout, ptr %out, i64 0, i32 7
  call void @set_rectf(ptr %rb, float 3.020000e+02, float %btn_y, float 3.200000e+01, float 3.200000e+01)

  %ch = call float @layout_content_height(i32 %count)
  %ms0 = fsub float %ch, %body_h
  %ms = call float @lml_fmax(float %ms0, float 0.0)
  %chp = getelementptr %struct.PopupLayout, ptr %out, i64 0, i32 8
  %msp = getelementptr %struct.PopupLayout, ptr %out, i64 0, i32 9
  store float %ch, ptr %chp, align 4
  store float %ms, ptr %msp, align 4
  ret void
}

define dso_local void @layout_row(ptr %layout, i32 %index, float %scroll, ptr %out) nounwind {
  %idx_f = sitofp i32 %index to float
  %step = fmul float %idx_f, 8.200000e+01
  %y0 = fadd float 1.000000e+01, %step
  %row_y = fsub float %y0, %scroll

  %rr = getelementptr %struct.RowLayout, ptr %out, i64 0, i32 0
  call void @set_rectf(ptr %rr, float 1.400000e+01, float %row_y, float 3.200000e+02, float 7.000000e+01)

  %tr = getelementptr %struct.RowLayout, ptr %out, i64 0, i32 1
  call void @set_rectf(ptr %tr, float 2.400000e+01, float %row_y, float 3.000000e+02, float 2.400000e+01)

  %slider_top = fadd float %row_y, 3.000000e+01
  %sr = getelementptr %struct.RowLayout, ptr %out, i64 0, i32 2
  call void @set_rectf(ptr %sr, float 1.400000e+01, float %slider_top, float 2.700000e+02, float 3.400000e+01)

  %tl = getelementptr %struct.RowLayout, ptr %out, i64 0, i32 3
  %tri = getelementptr %struct.RowLayout, ptr %out, i64 0, i32 4
  %tcy = getelementptr %struct.RowLayout, ptr %out, i64 0, i32 5
  %ttop = getelementptr %struct.RowLayout, ptr %out, i64 0, i32 6
  %cy = fadd float %slider_top, 1.200000e+01
  %ty = fadd float %slider_top, 2.600000e+01
  store float 2.400000e+01, ptr %tl, align 4
  store float 2.740000e+02, ptr %tri, align 4
  store float %cy, ptr %tcy, align 4
  store float %ty, ptr %ttop, align 4

  %vr = getelementptr %struct.RowLayout, ptr %out, i64 0, i32 7
  call void @set_rectf(ptr %vr, float 2.920000e+02, float %slider_top, float 3.000000e+01, float 2.400000e+01)
  ret void
}

define dso_local i32 @layout_scrollbar(ptr %layout, float %scroll, ptr %out) nounwind {
entry:
  %msp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 9
  %chp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 8
  %ms = load float, ptr %msp, align 4
  %ch = load float, ptr %chp, align 4
  %ok1 = fcmp ogt float %ms, 5.000000e-01
  %ok2 = fcmp ogt float %ch, 0.0
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %calc, label %none
none:
  ret i32 0
calc:
  %vtp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2, i32 1
  %vbp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2, i32 3
  %vt = load float, ptr %vtp, align 4
  %vb = load float, ptr %vbp, align 4
  %th = fsub float %vb, %vt
  %th_ok = fcmp ogt float %th, 0.0
  br i1 %th_ok, label %build, label %none
build:
  %ratio = fdiv float %th, %ch
  %raw_thumb = fmul float %th, %ratio
  %min_t = call float @lml_fmin(float 2.800000e+01, float %th)
  %thumb_h = call float @lml_fclamp(float %raw_thumb, float %min_t, float %th)
  %prog0 = fdiv float %scroll, %ms
  %prog = call float @lml_fclamp(float %prog0, float 0.0, float 1.0)
  %travel = fsub float %th, %thumb_h
  %off = fmul float %prog, %travel
  %thumb_top = fadd float %vt, %off

  %tr = getelementptr %struct.ScrollbarLayout, ptr %out, i64 0, i32 0
  %hr = getelementptr %struct.ScrollbarLayout, ptr %out, i64 0, i32 1
  %thmr = getelementptr %struct.ScrollbarLayout, ptr %out, i64 0, i32 2
  %omsp = getelementptr %struct.ScrollbarLayout, ptr %out, i64 0, i32 3
  call void @set_rectf(ptr %tr, float 3.410000e+02, float %vt, float 4.0, float %th)
  call void @set_rectf(ptr %hr, float 3.380000e+02, float %vt, float 1.000000e+01, float %th)
  call void @set_rectf(ptr %thmr, float 3.410000e+02, float %thumb_top, float 4.0, float %thumb_h)
  store float %ms, ptr %omsp, align 4
  ret i32 1
}

; Returns kind: 0=None, 1=Slider(out_index=row), 2=Button(out_index=0..2), 3=Scrollbar
define dso_local i32 @layout_hit_test(ptr %layout, float %x, float %y, i32 %count, i32 %refreshing, float %scroll, ptr %out_index) nounwind {
entry:
  %sbl = alloca %struct.ScrollbarLayout, align 4
  %row = alloca %struct.RowLayout, align 4
  store i32 0, ptr %out_index, align 4
  %sb = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 5
  %h0 = call i32 @layout_rect_contains(ptr %sb, float %x, float %y)
  %is0 = icmp ne i32 %h0, 0
  br i1 %is0, label %hit_b0, label %chk_b1
hit_b0:
  store i32 0, ptr %out_index, align 4
  ret i32 2
chk_b1:
  %tb = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 6
  %h1 = call i32 @layout_rect_contains(ptr %tb, float %x, float %y)
  %is1 = icmp ne i32 %h1, 0
  br i1 %is1, label %hit_b1, label %chk_b2
hit_b1:
  store i32 1, ptr %out_index, align 4
  ret i32 2
chk_b2:
  %rb = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 7
  %h2 = call i32 @layout_rect_contains(ptr %rb, float %x, float %y)
  %is2 = icmp ne i32 %h2, 0
  br i1 %is2, label %hit_b2, label %chk_ref
hit_b2:
  store i32 2, ptr %out_index, align 4
  ret i32 2
chk_ref:
  %is_ref = icmp ne i32 %refreshing, 0
  br i1 %is_ref, label %none, label %chk_sb
chk_sb:
  %has_sb = call i32 @layout_scrollbar(ptr %layout, float %scroll, ptr %sbl)
  %sb_ok = icmp ne i32 %has_sb, 0
  br i1 %sb_ok, label %test_sb, label %chk_vp
test_sb:
  %sb_hit = getelementptr %struct.ScrollbarLayout, ptr %sbl, i64 0, i32 1
  %hsb = call i32 @layout_rect_contains(ptr %sb_hit, float %x, float %y)
  %is_sb = icmp ne i32 %hsb, 0
  br i1 %is_sb, label %hit_sb, label %chk_vp
hit_sb:
  ret i32 3
chk_vp:
  %vp = getelementptr %struct.PopupLayout, ptr %layout, i64 0, i32 2
  %in_vp = call i32 @layout_rect_contains(ptr %vp, float %x, float %y)
  %ok_vp = icmp ne i32 %in_vp, 0
  %has_m = icmp sgt i32 %count, 0
  %enter_loop = and i1 %ok_vp, %has_m
  br i1 %enter_loop, label %loop_init, label %none
loop_init:
  %vtp = getelementptr %struct.RectF, ptr %vp, i64 0, i32 1
  %vbp = getelementptr %struct.RectF, ptr %vp, i64 0, i32 3
  %vt = load float, ptr %vtp, align 4
  %vb = load float, ptr %vbp, align 4
  br label %rloop
rloop:
  %i = phi i32 [ 0, %loop_init ], [ %i1, %rnext ]
  call void @layout_row(ptr %layout, i32 %i, float %scroll, ptr %row)
  %rtp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 0, i32 1
  %rbp = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 0, i32 3
  %rt = load float, ptr %rtp, align 4
  %rbv = load float, ptr %rbp, align 4
  %above = fcmp olt float %rbv, %vt
  br i1 %above, label %rnext, label %chk_below
chk_below:
  %below = fcmp ogt float %rt, %vb
  br i1 %below, label %none, label %chk_slider
chk_slider:
  %shr = getelementptr %struct.RowLayout, ptr %row, i64 0, i32 2
  %hs = call i32 @layout_rect_contains(ptr %shr, float %x, float %y)
  %is_s = icmp ne i32 %hs, 0
  br i1 %is_s, label %hit_slider, label %rnext
hit_slider:
  store i32 %i, ptr %out_index, align 4
  ret i32 1
rnext:
  %i1 = add i32 %i, 1
  %more = icmp slt i32 %i1, %count
  br i1 %more, label %rloop, label %none
none:
  ret i32 0
}

define dso_local float @layout_slider_x(i32 %value, float %left, float %right) nounwind {
  %cl = call i32 @lml_iclamp(i32 %value, i32 0, i32 100)
  %cf = sitofp i32 %cl to float
  %t = fdiv float %cf, 1.000000e+02
  %span0 = fsub float %right, %left
  %span = call float @lml_fmax(float %span0, float 0.0)
  %off = fmul float %span, %t
  %r = fadd float %left, %off
  ret float %r
}

define dso_local i32 @layout_slider_value(float %mx, float %left, float %right) nounwind {
  %range = fsub float %right, %left
  %bad = fcmp ole float %range, 0.0
  br i1 %bad, label %ret0, label %calc
ret0:
  ret i32 0
calc:
  %d = fsub float %mx, %left
  %ratio = fdiv float %d, %range
  %steps_f = fmul float %ratio, 2.000000e+01 ; * 100 / 5
  %snapped_i = call i32 @lml_round_f32_to_i32_saturating(float %steps_f)
  %cl_s = call i32 @lml_iclamp(i32 %snapped_i, i32 0, i32 20)
  %val = mul i32 %cl_s, 5
  ret i32 %val
}

define dso_local float @layout_scroll_for_thumb(float %thumb_top, ptr %sb) nounwind {
  %t_top_p = getelementptr %struct.ScrollbarLayout, ptr %sb, i64 0, i32 0, i32 1
  %t_bot_p = getelementptr %struct.ScrollbarLayout, ptr %sb, i64 0, i32 0, i32 3
  %th_top_p = getelementptr %struct.ScrollbarLayout, ptr %sb, i64 0, i32 2, i32 1
  %th_bot_p = getelementptr %struct.ScrollbarLayout, ptr %sb, i64 0, i32 2, i32 3
  %ms_p = getelementptr %struct.ScrollbarLayout, ptr %sb, i64 0, i32 3
  %t_top = load float, ptr %t_top_p, align 4
  %t_bot = load float, ptr %t_bot_p, align 4
  %th_top = load float, ptr %th_top_p, align 4
  %th_bot = load float, ptr %th_bot_p, align 4
  %ms = load float, ptr %ms_p, align 4
  %track_h = fsub float %t_bot, %t_top
  %thumb_h = fsub float %th_bot, %th_top
  %travel = fsub float %track_h, %thumb_h
  %bad = fcmp ole float %travel, 0.0
  br i1 %bad, label %ret0, label %calc
ret0:
  ret float 0.0
calc:
  %d = fsub float %thumb_top, %t_top
  %p0 = fdiv float %d, %travel
  %p = call float @lml_fclamp(float %p0, float 0.0, float 1.0)
  %res = fmul float %p, %ms
  ret float %res
}

define dso_local float @layout_scroll_reveal_row(i32 %index, float %cur, float %body_h, float %max_scroll) nounwind {
  %if = sitofp i32 %index to float
  %rtop = fmul float %if, 8.200000e+01
  %rbot = fadd float %rtop, 7.000000e+01
  %above = fcmp olt float %rtop, %cur
  br i1 %above, label %clamp_top, label %chk_bot
clamp_top:
  %r1 = call float @lml_fclamp(float %rtop, float 0.0, float %max_scroll)
  ret float %r1
chk_bot:
  %view_bot = fadd float %cur, %body_h
  %below = fcmp ogt float %rbot, %view_bot
  br i1 %below, label %clamp_bot, label %keep
clamp_bot:
  %want = fsub float %rbot, %body_h
  %r2 = call float @lml_fclamp(float %want, float 0.0, float %max_scroll)
  ret float %r2
keep:
  %r3 = call float @lml_fclamp(float %cur, float 0.0, float %max_scroll)
  ret float %r3
}

; ============================================================================
; Monitor request tracker (timeout/stall/abandon + refresh coalescing)
; ============================================================================
; In-flight worker request queue (FIFO ring buffer, capacity 8)
; ============================================================================

; 0: req_id, 1: started_ms (0 = queued), 2: update_count, 3: updates[16]
%struct.InFlightReq = type { i64, i64, i32, [16 x %struct.BrightnessUpdate] }

@g_next_req_id = dso_local global i64 1, align 8
@g_req_queue = internal global [8 x %struct.InFlightReq] zeroinitializer, align 8
@g_req_head = internal global i32 0, align 4
@g_req_count = internal global i32 0, align 4
@g_latest_refresh_id = dso_local global i64 0, align 8
@g_refresh_in_flight = dso_local global i32 0, align 4
@g_refresh_coalesced = dso_local global i32 0, align 4
@g_apply_when_idle = dso_local global i32 0, align 4
@g_worker_stalled = dso_local global i32 0, align 4

define dso_local i64 @req_alloc_id() nounwind {
  %id = load i64, ptr @g_next_req_id, align 8
  %next = add i64 %id, 1
  store i64 %next, ptr @g_next_req_id, align 8
  ret i64 %id
}

; Returns 1 if apply should go out now, 0 if deferred until idle.
define dso_local i32 @req_apply_now_or_when_idle() nounwind {
  %stalled = load i32, ptr @g_worker_stalled, align 4
  %ref = load i32, ptr @g_refresh_in_flight, align 4
  %cnt = load i32, ptr @g_req_count, align 4
  %busy1 = icmp ne i32 %stalled, 0
  %busy2 = icmp ne i32 %ref, 0
  %busy3 = icmp sgt i32 %cnt, 0
  %b12 = or i1 %busy1, %busy2
  %busy = or i1 %b12, %busy3
  br i1 %busy, label %defer, label %now
defer:
  store i32 1, ptr @g_apply_when_idle, align 4
  ret i32 0
now:
  ret i32 1
}

; Returns decision: 0=Send (writes req_id to out_id), 1=Coalesced, 2=Deferred(stalled)
define dso_local i32 @req_request_refresh(ptr %out_id) nounwind {
  %stalled = load i32, ptr @g_worker_stalled, align 4
  %is_st = icmp ne i32 %stalled, 0
  br i1 %is_st, label %stalled_path, label %check_rf
stalled_path:
  store i32 1, ptr @g_refresh_coalesced, align 4
  ret i32 2
check_rf:
  %rf = load i32, ptr @g_refresh_in_flight, align 4
  %is_rf = icmp ne i32 %rf, 0
  br i1 %is_rf, label %coalesce, label %send
coalesce:
  store i32 1, ptr @g_refresh_coalesced, align 4
  ret i32 1
send:
  %id = call i64 @req_alloc_id()
  store i64 %id, ptr @g_latest_refresh_id, align 8
  store i32 1, ptr @g_refresh_in_flight, align 4
  store i32 0, ptr @g_refresh_coalesced, align 4
  store i64 %id, ptr %out_id, align 8
  ret i32 0
}

define dso_local void @req_track(i64 %req_id, ptr %updates, i32 %count) nounwind {
entry:
  %head = load i32, ptr @g_req_head, align 4
  %cnt = load i32, ptr @g_req_count, align 4
  %has_room = icmp slt i32 %cnt, 8
  %off = select i1 %has_room, i32 %cnt, i32 7
  %sum = add i32 %head, %off
  %idx = and i32 %sum, 7
  %new_cnt0 = add i32 %cnt, 1
  %new_cnt = select i1 %has_room, i32 %new_cnt0, i32 8
  store i32 %new_cnt, ptr @g_req_count, align 4

  %i64 = zext i32 %idx to i64
  %idp = getelementptr [8 x %struct.InFlightReq], ptr @g_req_queue, i64 0, i64 %i64, i32 0
  %stp = getelementptr [8 x %struct.InFlightReq], ptr @g_req_queue, i64 0, i64 %i64, i32 1
  %ucp = getelementptr [8 x %struct.InFlightReq], ptr @g_req_queue, i64 0, i64 %i64, i32 2
  store i64 %req_id, ptr %idp, align 8
  store i64 0, ptr %stp, align 8
  %n = call i32 @lml_iclamp(i32 %count, i32 0, i32 16)
  store i32 %n, ptr %ucp, align 4
  %has = icmp sgt i32 %n, 0
  %non_null = icmp ne ptr %updates, null
  %do_cp = and i1 %has, %non_null
  br i1 %do_cp, label %copy, label %done
copy:
  %dst = getelementptr [8 x %struct.InFlightReq], ptr @g_req_queue, i64 0, i64 %i64, i32 3, i64 0
  %sz = zext i32 %n to i64
  %elem_sz = ptrtoint ptr getelementptr (%struct.BrightnessUpdate, ptr null, i64 1) to i64
  %bytes = mul i64 %sz, %elem_sz
  %m = call ptr @memcpy(ptr %dst, ptr %updates, i64 %bytes)
  br label %done
done:
  ret void
}

declare ptr @memcpy(ptr, ptr, i64)

define dso_local void @req_mark_started(i64 %req_id, i64 %now_ms) nounwind {
entry:
  %head = load i32, ptr @g_req_head, align 4
  %cnt = load i32, ptr @g_req_count, align 4
  %empty = icmp sle i32 %cnt, 0
  br i1 %empty, label %done, label %loop
loop:
  %k = phi i32 [ 0, %entry ], [ %k1, %next ]
  %sum = add i32 %head, %k
  %idx = and i32 %sum, 7
  %i64 = zext i32 %idx to i64
  %idp = getelementptr [8 x %struct.InFlightReq], ptr @g_req_queue, i64 0, i64 %i64, i32 0
  %id = load i64, ptr %idp, align 8
  %eq = icmp eq i64 %id, %req_id
  br i1 %eq, label %set, label %next
set:
  %nz = icmp eq i64 %now_ms, 0
  %t = select i1 %nz, i64 1, i64 %now_ms
  %stp = getelementptr [8 x %struct.InFlightReq], ptr @g_req_queue, i64 0, i64 %i64, i32 1
  store i64 %t, ptr %stp, align 8
  br label %done
next:
  %k1 = add i32 %k, 1
  %more = icmp slt i32 %k1, %cnt
  br i1 %more, label %loop, label %done
done:
  ret void
}

; Returns: 0=None, 1=Stalled(>=10s), 2=Abandon(>=30s)
define dso_local i32 @req_check_timeout(i64 %now_ms) nounwind {
entry:
  %cnt = load i32, ptr @g_req_count, align 4
  %empty = icmp sle i32 %cnt, 0
  br i1 %empty, label %ret0, label %load_front
load_front:
  %head = load i32, ptr @g_req_head, align 4
  %h64 = zext i32 %head to i64
  %stp = getelementptr [8 x %struct.InFlightReq], ptr @g_req_queue, i64 0, i64 %h64, i32 1
  %st = load i64, ptr %stp, align 8
  %not_st = icmp eq i64 %st, 0
  br i1 %not_st, label %ret0, label %calc
ret0:
  ret i32 0
calc:
  %not_past = icmp ule i64 %now_ms, %st
  br i1 %not_past, label %ret0, label %calc_elapsed
calc_elapsed:
  %elapsed = sub i64 %now_ms, %st
  %ab = icmp uge i64 %elapsed, 30000
  br i1 %ab, label %ret_ab, label %chk_st
ret_ab:
  ret i32 2
chk_st:
  %was_st = load i32, ptr @g_worker_stalled, align 4
  %already = icmp ne i32 %was_st, 0
  br i1 %already, label %ret0, label %chk_newly
chk_newly:
  %ge10 = icmp uge i64 %elapsed, 10000
  br i1 %ge10, label %mark_st, label %ret0
mark_st:
  store i32 1, ptr @g_worker_stalled, align 4
  ret i32 1
}

; Returns ms until next timeout check, or 0 if no timer needed.
define dso_local i32 @req_next_timeout_ms(i64 %now_ms) nounwind {
entry:
  %cnt = load i32, ptr @g_req_count, align 4
  %empty = icmp sle i32 %cnt, 0
  br i1 %empty, label %ret0, label %load_front
load_front:
  %head = load i32, ptr @g_req_head, align 4
  %h64 = zext i32 %head to i64
  %stp = getelementptr [8 x %struct.InFlightReq], ptr @g_req_queue, i64 0, i64 %h64, i32 1
  %st = load i64, ptr %stp, align 8
  %not_st = icmp eq i64 %st, 0
  br i1 %not_st, label %ret0, label %calc
ret0:
  ret i32 0
calc:
  %was_st = load i32, ptr @g_worker_stalled, align 4
  %is_st = icmp ne i32 %was_st, 0
  %target_dur = select i1 %is_st, i64 30000, i64 10000
  %before_st = icmp ult i64 %now_ms, %st
  %now_eff = select i1 %before_st, i64 %st, i64 %now_ms
  %elapsed = sub i64 %now_eff, %st
  %past = icmp uge i64 %elapsed, %target_dur
  br i1 %past, label %ret1, label %diff
ret1:
  ret i32 1
diff:
  %rem = sub i64 %target_dur, %elapsed
  %rem32 = trunc i64 %rem to i32
  ret i32 %rem32
}

; Returns next follow-up refresh req_id (>0) or 0 if refresh is fully complete.
define dso_local i64 @req_complete_refresh() nounwind {
  %coal = load i32, ptr @g_refresh_coalesced, align 4
  %has_coal = icmp ne i32 %coal, 0
  br i1 %has_coal, label %follow, label %done
follow:
  store i32 0, ptr @g_refresh_coalesced, align 4
  %id = call i64 @req_alloc_id()
  store i64 %id, ptr @g_latest_refresh_id, align 8
  ret i64 %id
done:
  store i32 0, ptr @g_refresh_in_flight, align 4
  ret i64 0
}

; Finishes a worker request. Returns recovery flags: bit0=need_refresh, bit1=need_apply.
define dso_local i32 @req_finish(i64 %req_id) nounwind {
entry:
  %head = load i32, ptr @g_req_head, align 4
  %cnt = load i32, ptr @g_req_count, align 4
  %empty = icmp sle i32 %cnt, 0
  br i1 %empty, label %ret0, label %find_loop
find_loop:
  %k = phi i32 [ 0, %entry ], [ %k1, %find_next ]
  %sum = add i32 %head, %k
  %idx = and i32 %sum, 7
  %i64 = zext i32 %idx to i64
  %idp = getelementptr [8 x %struct.InFlightReq], ptr @g_req_queue, i64 0, i64 %i64, i32 0
  %id = load i64, ptr %idp, align 8
  %eq = icmp eq i64 %id, %req_id
  br i1 %eq, label %found, label %find_next
find_next:
  %k1 = add i32 %k, 1
  %more = icmp slt i32 %k1, %cnt
  br i1 %more, label %find_loop, label %ret0
found:
  %is_front = icmp eq i32 %k, 0
  br i1 %is_front, label %pop_front, label %shift_init
pop_front:
  %h1 = add i32 %head, 1
  %h_next = and i32 %h1, 7
  store i32 %h_next, ptr @g_req_head, align 4
  br label %dec_cnt
shift_init:
  %last = sub i32 %cnt, 1
  %need_sh = icmp slt i32 %k, %last
  br i1 %need_sh, label %shift_loop, label %dec_cnt
shift_loop:
  %j = phi i32 [ %k, %shift_init ], [ %j1, %shift_loop ]
  %j1 = add i32 %j, 1
  %d_sum = add i32 %head, %j
  %s_sum = add i32 %head, %j1
  %d_idx = and i32 %d_sum, 7
  %s_idx = and i32 %s_sum, 7
  %d64 = zext i32 %d_idx to i64
  %s64 = zext i32 %s_idx to i64
  %dst_slot = getelementptr [8 x %struct.InFlightReq], ptr @g_req_queue, i64 0, i64 %d64
  %src_slot = getelementptr [8 x %struct.InFlightReq], ptr @g_req_queue, i64 0, i64 %s64
  %sz_req = ptrtoint ptr getelementptr (%struct.InFlightReq, ptr null, i64 1) to i64
  %mc = call ptr @memcpy(ptr %dst_slot, ptr %src_slot, i64 %sz_req)
  %sh_more = icmp slt i32 %j1, %last
  br i1 %sh_more, label %shift_loop, label %dec_cnt
dec_cnt:
  %cnt1 = sub i32 %cnt, 1
  store i32 %cnt1, ptr @g_req_count, align 4

  %was_st = load i32, ptr @g_worker_stalled, align 4
  store i32 0, ptr @g_worker_stalled, align 4
  %was_st_b = icmp ne i32 %was_st, 0
  %rf_in = load i32, ptr @g_refresh_in_flight, align 4
  %no_rf = icmp eq i32 %rf_in, 0
  %coal = load i32, ptr @g_refresh_coalesced, align 4
  %has_coal = icmp ne i32 %coal, 0
  %do_rf1 = and i1 %was_st_b, %has_coal
  %do_rf = and i1 %do_rf1, %no_rf
  %b0 = select i1 %do_rf, i32 1, i32 0

  %q_empty = icmp eq i32 %cnt1, 0
  %is_idle = and i1 %q_empty, %no_rf
  br i1 %is_idle, label %idle_check, label %ret_b0
idle_check:
  %app = load i32, ptr @g_apply_when_idle, align 4
  store i32 0, ptr @g_apply_when_idle, align 4
  %need_app_b = icmp ne i32 %app, 0
  %do_app = or i1 %need_app_b, %was_st_b
  %b1 = select i1 %do_app, i32 2, i32 0
  %flags = or i32 %b0, %b1
  ret i32 %flags
ret_b0:
  ret i32 %b0
ret0:
  ret i32 0
}

; Collects deduplicated updates across all in-flight requests (latest per monitor ID wins).
define dso_local i32 @req_collect_inflight(ptr %out_updates, i32 %max_cap) nounwind {
entry:
  %head = load i32, ptr @g_req_head, align 4
  %cnt = load i32, ptr @g_req_count, align 4
  %ok1 = icmp sgt i32 %cnt, 0
  %ok2 = icmp sgt i32 %max_cap, 0
  %ok = and i1 %ok1, %ok2
  br i1 %ok, label %q_loop, label %ret_zero
ret_zero:
  ret i32 0
q_loop:
  %k = phi i32 [ 0, %entry ], [ %k1, %q_next ]
  %out_n = phi i32 [ 0, %entry ], [ %out_after_slot, %q_next ]
  %sum = add i32 %head, %k
  %idx = and i32 %sum, 7
  %i64 = zext i32 %idx to i64
  %ucp = getelementptr [8 x %struct.InFlightReq], ptr @g_req_queue, i64 0, i64 %i64, i32 2
  %ucnt = load i32, ptr %ucp, align 4
  %has_u = icmp sgt i32 %ucnt, 0
  br i1 %has_u, label %u_loop, label %q_next
u_loop:
  %ui = phi i32 [ 0, %q_loop ], [ %ui1, %u_next ]
  %cur_n = phi i32 [ %out_n, %q_loop ], [ %next_n, %u_next ]
  %u64 = zext i32 %ui to i64
  %src_u = getelementptr [8 x %struct.InFlightReq], ptr @g_req_queue, i64 0, i64 %i64, i32 3, i64 %u64
  %src_id = getelementptr %struct.BrightnessUpdate, ptr %src_u, i64 0, i32 1, i64 0
  %has_out = icmp sgt i32 %cur_n, 0
  br i1 %has_out, label %dedup_loop, label %append_check
dedup_loop:
  %oi = phi i32 [ 0, %u_loop ], [ %oi1, %dedup_next ]
  %o64 = zext i32 %oi to i64
  %dst_chk = getelementptr %struct.BrightnessUpdate, ptr %out_updates, i64 %o64
  %dst_id = getelementptr %struct.BrightnessUpdate, ptr %dst_chk, i64 0, i32 1, i64 0
  %eq = call i32 @lml_wstr_eq(ptr %dst_id, ptr %src_id)
  %same = icmp ne i32 %eq, 0
  br i1 %same, label %overwrite, label %dedup_next
dedup_next:
  %oi1 = add i32 %oi, 1
  %dmore = icmp slt i32 %oi1, %cur_n
  br i1 %dmore, label %dedup_loop, label %append_check
overwrite:
  %sz_u1 = ptrtoint ptr getelementptr (%struct.BrightnessUpdate, ptr null, i64 1) to i64
  %mc1 = call ptr @memcpy(ptr %dst_chk, ptr %src_u, i64 %sz_u1)
  br label %u_next
append_check:
  %can_app = icmp slt i32 %cur_n, %max_cap
  br i1 %can_app, label %do_append, label %u_next
do_append:
  %a64 = zext i32 %cur_n to i64
  %dst_app = getelementptr %struct.BrightnessUpdate, ptr %out_updates, i64 %a64
  %sz_u2 = ptrtoint ptr getelementptr (%struct.BrightnessUpdate, ptr null, i64 1) to i64
  %mc2 = call ptr @memcpy(ptr %dst_app, ptr %src_u, i64 %sz_u2)
  %inc_n = add i32 %cur_n, 1
  br label %u_next
u_next:
  %next_n = phi i32 [ %cur_n, %overwrite ], [ %cur_n, %append_check ], [ %inc_n, %do_append ]
  %ui1 = add i32 %ui, 1
  %umore = icmp slt i32 %ui1, %ucnt
  br i1 %umore, label %u_loop, label %q_next
q_next:
  %out_after_slot = phi i32 [ %out_n, %q_loop ], [ %next_n, %u_next ]
  %k1 = add i32 %k, 1
  %qmore = icmp slt i32 %k1, %cnt
  br i1 %qmore, label %q_loop, label %done
done:
  ret i32 %out_after_slot
}

define dso_local void @req_reset() nounwind {
  store i32 0, ptr @g_req_head, align 4
  store i32 0, ptr @g_req_count, align 4
  store i64 0, ptr @g_latest_refresh_id, align 8
  store i32 0, ptr @g_refresh_in_flight, align 4
  store i32 0, ptr @g_refresh_coalesced, align 4
  store i32 0, ptr @g_apply_when_idle, align 4
  store i32 0, ptr @g_worker_stalled, align 4
  ret void
}
