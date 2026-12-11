; 01_runtime.ll -- Zero-CRT runtime primitives, math helpers, UTF-16 utilities,
; shared struct layouts, and Win32/COM external declarations.

target datalayout = "e-m:w-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-pc-windows-msvc"

; ============================================================================
; Shared ABI & internal struct types (verified against Windows SDK 10.0.26100)
; ============================================================================

%struct.Rect = type { i32, i32, i32, i32 }
%struct.Point = type { i32, i32 }
%struct.RectF = type { float, float, float, float }
%struct.WorkArea = type { i32, i32, i32, i32, float, i32 } ; left, top, right, bottom, scale, valid
%struct.PopupPlacement = type { i32, i32, i32, i32, float } ; x, y, width, height, logical_height
%struct.PopupLayout = type {
    float, float,
    %struct.RectF, ; body_viewport
    %struct.RectF, ; divider_rect
    %struct.RectF, ; status_rect
    %struct.RectF, ; sync_button
    %struct.RectF, ; theme_button
    %struct.RectF, ; refresh_button
    float, float   ; content_height, max_scroll
}
%struct.RowLayout = type {
    %struct.RectF, ; row_rect
    %struct.RectF, ; title_rect
    %struct.RectF, ; slider_hit_rect
    float, float, float, float, ; track_left, track_right, track_center_y, tick_top
    %struct.RectF  ; value_rect
}
%struct.ScrollbarLayout = type {
    %struct.RectF, ; track_rect
    %struct.RectF, ; hit_rect
    %struct.RectF, ; thumb_rect
    float          ; max_scroll
}

; Monitor entry in UI state (MAX_MONITORS = 16)
; 0: id[160 u16], 1: name[128 u16], 2: brightness, 3: confirmed, 4: pending, 5: has_pending
%struct.MonitorItem = type { [160 x i16], [128 x i16], i32, i32, i32, i32 }

; Hardware monitor owned by monitor worker (MAX_MONITORS = 16)
; 0: id[160 u16], 1: name[128 u16], 2: pnp_id[160 u16], 3: wmi_path[256 u16]
; 4: h_phys(ptr), 5: min_raw(i32), 6: max_raw(i32), 7: brightness(i32), 8: kind(i32: 0=DDC, 1=WMI)
%struct.HwMonitor = type { [160 x i16], [128 x i16], [160 x i16], [256 x i16], ptr, i32, i32, i32, i32 }

; Brightness update item sent to monitor worker
%struct.BrightnessUpdate = type { i64, [160 x i16], i32 } ; generation, id, value

; Single apply outcome returned from worker
%struct.ApplyOutcome = type { i64, [160 x i16], i32, i32, i32, i32 } ; gen, id, requested, effective, has_effective, failed

; Refresh snapshot returned from worker
%struct.SnapshotItem = type { [160 x i16], [128 x i16], i32 }

; MSVC floating-point sentinel required when linking without CRT
@_fltused = dso_local global i32 0, align 4

; Keep runtime builtins alive through LTO so x86-64 codegen can reference them
@llvm.compiler.used = appending global [4 x ptr] [ptr @_fltused, ptr @memset, ptr @memcpy, ptr @memmove], section "llvm.metadata"

; Standard Win64 stack probe (__chkstk) for LTO-inlined stack frames >= 4 KB
module asm ".text"
module asm ".globl __chkstk"
module asm "__chkstk:"
module asm "  pushq %rcx"
module asm "  pushq %rax"
module asm "  cmpq $0x1000, %rax"
module asm "  leaq 24(%rsp), %rcx"
module asm "  jb .Lmmb_chkstk_done"
module asm ".Lmmb_chkstk_loop:"
module asm "  subq $0x1000, %rcx"
module asm "  testq %rcx, (%rcx)"
module asm "  subq $0x1000, %rax"
module asm "  cmpq $0x1000, %rax"
module asm "  ja .Lmmb_chkstk_loop"
module asm ".Lmmb_chkstk_done:"
module asm "  subq %rax, %rcx"
module asm "  testq %rcx, (%rcx)"
module asm "  popq %rax"
module asm "  popq %rcx"
module asm "  retq"

; ============================================================================
; Zero-CRT memory primitives (marked no-builtins so LLVM never turns loops
; back into recursive calls to memset/memcpy)
; ============================================================================

define dso_local ptr @memset(ptr %dst, i32 %val, i64 %len) #0 {
entry:
  %b = trunc i32 %val to i8
  %empty = icmp eq i64 %len, 0
  br i1 %empty, label %done, label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %p = getelementptr i8, ptr %dst, i64 %i
  store i8 %b, ptr %p, align 1
  %next = add nuw i64 %i, 1
  %cont = icmp ult i64 %next, %len
  br i1 %cont, label %loop, label %done
done:
  ret ptr %dst
}

define dso_local ptr @memcpy(ptr %dst, ptr %src, i64 %len) #0 {
entry:
  %empty = icmp eq i64 %len, 0
  br i1 %empty, label %done, label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %sp = getelementptr i8, ptr %src, i64 %i
  %dp = getelementptr i8, ptr %dst, i64 %i
  %v = load i8, ptr %sp, align 1
  store i8 %v, ptr %dp, align 1
  %next = add nuw i64 %i, 1
  %cont = icmp ult i64 %next, %len
  br i1 %cont, label %loop, label %done
done:
  ret ptr %dst
}

define dso_local ptr @memmove(ptr %dst, ptr %src, i64 %len) #0 {
entry:
  %empty = icmp eq i64 %len, 0
  br i1 %empty, label %done, label %check
check:
  %di = ptrtoint ptr %dst to i64
  %si = ptrtoint ptr %src to i64
  %fwd = icmp ule i64 %di, %si
  br i1 %fwd, label %loop_fwd, label %loop_bwd
loop_fwd:
  %i = phi i64 [ 0, %check ], [ %inext, %loop_fwd ]
  %sp = getelementptr i8, ptr %src, i64 %i
  %dp = getelementptr i8, ptr %dst, i64 %i
  %v = load i8, ptr %sp, align 1
  store i8 %v, ptr %dp, align 1
  %inext = add nuw i64 %i, 1
  %fcont = icmp ult i64 %inext, %len
  br i1 %fcont, label %loop_fwd, label %done
loop_bwd:
  %j = phi i64 [ %len, %check ], [ %jprev, %loop_bwd ]
  %jprev = sub i64 %j, 1
  %sp2 = getelementptr i8, ptr %src, i64 %jprev
  %dp2 = getelementptr i8, ptr %dst, i64 %jprev
  %v2 = load i8, ptr %sp2, align 1
  store i8 %v2, ptr %dp2, align 1
  %bcont = icmp ugt i64 %jprev, 0
  br i1 %bcont, label %loop_bwd, label %done
done:
  ret ptr %dst
}

; ============================================================================
; Heap allocation helpers
; ============================================================================

define dso_local ptr @mmb_alloc_zero(i64 %bytes) minsize optsize {
entry:
  %heap = call ptr @GetProcessHeap()
  %p = call ptr @HeapAlloc(ptr %heap, i32 8, i64 %bytes) ; HEAP_ZERO_MEMORY = 8
  ret ptr %p
}

define dso_local void @mmb_free(ptr %p) minsize optsize {
entry:
  %is_null = icmp eq ptr %p, null
  br i1 %is_null, label %done, label %do_free
do_free:
  %heap = call ptr @GetProcessHeap()
  %ok = call i32 @HeapFree(ptr %heap, i32 0, ptr %p)
  br label %done
done:
  ret void
}

; ============================================================================
; Fast CRT-free float helpers (safe for all UI coordinates in [-1e6, 1e6])
; ============================================================================

declare float @llvm.sqrt.f32(float)
declare float @llvm.fabs.f32(float)

define dso_local float @mmb_fmin(float %a, float %b) minsize optsize {
  %lt = fcmp olt float %a, %b
  %r = select i1 %lt, float %a, float %b
  ret float %r
}

define dso_local float @mmb_fmax(float %a, float %b) minsize optsize {
  %gt = fcmp ogt float %a, %b
  %r = select i1 %gt, float %a, float %b
  ret float %r
}

define dso_local float @mmb_fclamp(float %v, float %lo, float %hi) minsize optsize {
  %a = call float @mmb_fmax(float %v, float %lo)
  %b = call float @mmb_fmin(float %a, float %hi)
  ret float %b
}

define dso_local i32 @mmb_iclamp(i32 %v, i32 %lo, i32 %hi) minsize optsize {
  %lt = icmp slt i32 %v, %lo
  %a = select i1 %lt, i32 %lo, i32 %v
  %gt = icmp sgt i32 %a, %hi
  %b = select i1 %gt, i32 %hi, i32 %a
  ret i32 %b
}

define dso_local i32 @mmb_floor_i32(float %x) minsize optsize {
  %ti = fptosi float %x to i32
  %tf = sitofp i32 %ti to float
  %gt = fcmp ogt float %tf, %x
  %adj = select i1 %gt, i32 -1, i32 0
  %r = add i32 %ti, %adj
  ret i32 %r
}

define dso_local i32 @mmb_ceil_i32(float %x) minsize optsize {
  %ti = fptosi float %x to i32
  %tf = sitofp i32 %ti to float
  %lt = fcmp olt float %tf, %x
  %adj = select i1 %lt, i32 1, i32 0
  %r = add i32 %ti, %adj
  ret i32 %r
}

define dso_local i32 @mmb_round_i32(float %x) minsize optsize {
  %neg = fcmp olt float %x, 0.0
  %half = select i1 %neg, float -5.000000e-01, float 5.000000e-01
  %s = fadd float %x, %half
  %r = fptosi float %s to i32
  ret i32 %r
}

; ============================================================================
; UTF-16 string helpers (NUL-terminated i16 arrays)
; ============================================================================

define dso_local i32 @wstr_len(ptr %s) minsize optsize {
entry:
  %is_null = icmp eq ptr %s, null
  br i1 %is_null, label %zero, label %loop
zero:
  ret i32 0
loop:
  %i = phi i32 [ 0, %entry ], [ %next, %loop ]
  %idx = zext i32 %i to i64
  %p = getelementptr i16, ptr %s, i64 %idx
  %ch = load i16, ptr %p, align 2
  %end = icmp eq i16 %ch, 0
  %next = add i32 %i, 1
  br i1 %end, label %done, label %loop
done:
  ret i32 %i
}

define dso_local i32 @wstr_eq(ptr %a, ptr %b) minsize optsize {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %cont ]
  %pa = getelementptr i16, ptr %a, i64 %i
  %pb = getelementptr i16, ptr %b, i64 %i
  %ca = load i16, ptr %pa, align 2
  %cb = load i16, ptr %pb, align 2
  %eq = icmp eq i16 %ca, %cb
  br i1 %eq, label %check_end, label %no
check_end:
  %z = icmp eq i16 %ca, 0
  br i1 %z, label %yes, label %cont
cont:
  %next = add i64 %i, 1
  br label %loop
yes:
  ret i32 1
no:
  ret i32 0
}

define dso_local i16 @wch_upper_ascii(i16 %c) minsize optsize {
  %ge = icmp uge i16 %c, 97
  %le = icmp ule i16 %c, 122
  %is_lo = and i1 %ge, %le
  %up = sub i16 %c, 32
  %r = select i1 %is_lo, i16 %up, i16 %c
  ret i16 %r
}

define dso_local i32 @wstr_eq_icase(ptr %a, ptr %b) minsize optsize {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %cont ]
  %pa = getelementptr i16, ptr %a, i64 %i
  %pb = getelementptr i16, ptr %b, i64 %i
  %ca0 = load i16, ptr %pa, align 2
  %cb0 = load i16, ptr %pb, align 2
  %ca = call i16 @wch_upper_ascii(i16 %ca0)
  %cb = call i16 @wch_upper_ascii(i16 %cb0)
  %eq = icmp eq i16 %ca, %cb
  br i1 %eq, label %check_end, label %no
check_end:
  %z = icmp eq i16 %ca, 0
  br i1 %z, label %yes, label %cont
cont:
  %next = add i64 %i, 1
  br label %loop
yes:
  ret i32 1
no:
  ret i32 0
}

; Copies NUL-terminated UTF-16 string into dst[0..cap], always NUL-terminating.
; Returns number of code units written (excluding NUL).
define dso_local i32 @wstr_copy(ptr %dst, i32 %cap, ptr %src) minsize optsize {
entry:
  %bad = icmp sle i32 %cap, 0
  br i1 %bad, label %zero, label %check_src
zero:
  ret i32 0
check_src:
  %snull = icmp eq ptr %src, null
  br i1 %snull, label %nul_only, label %loop_init
nul_only:
  store i16 0, ptr %dst, align 2
  ret i32 0
loop_init:
  %max = sub i32 %cap, 1
  br label %loop
loop:
  %i = phi i32 [ 0, %loop_init ], [ %next, %copy_ch ]
  %at_max = icmp sge i32 %i, %max
  br i1 %at_max, label %check_surrogate, label %read_ch
read_ch:
  %idx = zext i32 %i to i64
  %sp = getelementptr i16, ptr %src, i64 %idx
  %ch = load i16, ptr %sp, align 2
  %is_z = icmp eq i16 %ch, 0
  br i1 %is_z, label %finish, label %copy_ch
copy_ch:
  %dp = getelementptr i16, ptr %dst, i64 %idx
  store i16 %ch, ptr %dp, align 2
  %next = add i32 %i, 1
  br label %loop
check_surrogate:
  ; If truncated mid-string and the last copied code unit is a UTF-16 high
  ; surrogate (0xD800..0xDBFF), drop it so we never leave an unpaired half.
  %has_prev = icmp sgt i32 %i, 0
  br i1 %has_prev, label %check_trunc, label %finish
check_trunc:
  %tidx = zext i32 %i to i64
  %tsp = getelementptr i16, ptr %src, i64 %tidx
  %tch = load i16, ptr %tsp, align 2
  %was_trunc = icmp ne i16 %tch, 0
  br i1 %was_trunc, label %check_hi, label %finish
check_hi:
  %pm1 = sub i32 %i, 1
  %pidx = zext i32 %pm1 to i64
  %pdp = getelementptr i16, ptr %dst, i64 %pidx
  %pch = load i16, ptr %pdp, align 2
  %hi_lo = icmp uge i16 %pch, -10240 ; 0xD800
  %hi_hi = icmp ule i16 %pch, -9217  ; 0xDBFF
  %is_hi = and i1 %hi_lo, %hi_hi
  %adj_i = select i1 %is_hi, i32 %pm1, i32 %i
  br label %finish
finish:
  %final_i = phi i32 [ %i, %read_ch ], [ %i, %check_surrogate ], [ %i, %check_trunc ], [ %adj_i, %check_hi ]
  %fidx = zext i32 %final_i to i64
  %fp = getelementptr i16, ptr %dst, i64 %fidx
  store i16 0, ptr %fp, align 2
  ret i32 %final_i
}

; Appends src to dst (capacity cap code units), returns new length.
define dso_local i32 @wstr_append(ptr %dst, i32 %cap, ptr %src) minsize optsize {
entry:
  %cur = call i32 @wstr_len(ptr %dst)
  %rem = sub i32 %cap, %cur
  %ok = icmp sgt i32 %rem, 0
  br i1 %ok, label %do_app, label %done
do_app:
  %cidx = zext i32 %cur to i64
  %tail = getelementptr i16, ptr %dst, i64 %cidx
  %added = call i32 @wstr_copy(ptr %tail, i32 %rem, ptr %src)
  %total = add i32 %cur, %added
  ret i32 %total
done:
  ret i32 %cur
}

; Appends a single UTF-16 code unit if space remains.
define dso_local i32 @wstr_append_ch(ptr %dst, i32 %cap, i16 %ch) minsize optsize {
entry:
  %cur = call i32 @wstr_len(ptr %dst)
  %max = sub i32 %cap, 1
  %ok = icmp slt i32 %cur, %max
  br i1 %ok, label %write, label %done
write:
  %idx = zext i32 %cur to i64
  %p = getelementptr i16, ptr %dst, i64 %idx
  store i16 %ch, ptr %p, align 2
  %nidx = add i64 %idx, 1
  %np = getelementptr i16, ptr %dst, i64 %nidx
  store i16 0, ptr %np, align 2
  %newlen = add i32 %cur, 1
  ret i32 %newlen
done:
  ret i32 %cur
}

; Formats non-negative i32 into dst[0..cap] as UTF-16 decimal.
define dso_local i32 @wstr_from_u32(ptr %dst, i32 %cap, i32 %val) minsize optsize {
entry:
  %tmp = alloca [16 x i16], align 2
  %is_z = icmp eq i32 %val, 0
  br i1 %is_z, label %zero_case, label %digits
zero_case:
  %okz = icmp sge i32 %cap, 2
  br i1 %okz, label %write_z, label %empty
write_z:
  store i16 48, ptr %dst, align 2
  %p1 = getelementptr i16, ptr %dst, i64 1
  store i16 0, ptr %p1, align 2
  ret i32 1
empty:
  %has1 = icmp sge i32 %cap, 1
  br i1 %has1, label %nul_only, label %ret0
nul_only:
  store i16 0, ptr %dst, align 2
  br label %ret0
ret0:
  ret i32 0
digits:
  br label %dloop
dloop:
  %v = phi i32 [ %val, %digits ], [ %q, %dloop ]
  %n = phi i32 [ 0, %digits ], [ %n1, %dloop ]
  %q = udiv i32 %v, 10
  %r = urem i32 %v, 10
  %ch32 = add i32 %r, 48
  %ch = trunc i32 %ch32 to i16
  %nidx = zext i32 %n to i64
  %tp = getelementptr [16 x i16], ptr %tmp, i64 0, i64 %nidx
  store i16 %ch, ptr %tp, align 2
  %n1 = add i32 %n, 1
  %more = icmp ne i32 %q, 0
  br i1 %more, label %dloop, label %rev_init
rev_init:
  %max = sub i32 %cap, 1
  %can = icmp sgt i32 %max, 0
  br i1 %can, label %rloop, label %empty
rloop:
  %i = phi i32 [ 0, %rev_init ], [ %i1, %rloop ]
  %src_i = sub i32 %n1, 1
  %src_j = sub i32 %src_i, %i
  %sidx = zext i32 %src_j to i64
  %sp = getelementptr [16 x i16], ptr %tmp, i64 0, i64 %sidx
  %c = load i16, ptr %sp, align 2
  %didx = zext i32 %i to i64
  %dp = getelementptr i16, ptr %dst, i64 %didx
  store i16 %c, ptr %dp, align 2
  %i1 = add i32 %i, 1
  %c1 = icmp slt i32 %i1, %n1
  %c2 = icmp slt i32 %i1, %max
  %cont = and i1 %c1, %c2
  br i1 %cont, label %rloop, label %rdone
rdone:
  %eidx = zext i32 %i1 to i64
  %ep = getelementptr i16, ptr %dst, i64 %eidx
  store i16 0, ptr %ep, align 2
  ret i32 %i1
}

define dso_local i32 @wstr_append_u32(ptr %dst, i32 %cap, i32 %val) minsize optsize {
entry:
  %num = alloca [16 x i16], align 2
  %n = call i32 @wstr_from_u32(ptr %num, i32 16, i32 %val)
  %r = call i32 @wstr_append(ptr %dst, i32 %cap, ptr %num)
  ret i32 %r
}

; Normalizes PnP IDs in place: '#' and '/' -> '\', ASCII -> uppercase, trim spaces.
define dso_local void @wstr_normalize_pnp(ptr %s) minsize optsize {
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
  %c2 = call i16 @wch_upper_ascii(i16 %c1)
  store i16 %c2, ptr %p, align 2
  %next = add i64 %i, 1
  br label %loop
done:
  ret void
}

; Trims leading and trailing ASCII whitespace in place.
define dso_local void @wstr_trim(ptr %s) minsize optsize {
entry:
  %len = call i32 @wstr_len(ptr %s)
  %empty = icmp eq i32 %len, 0
  br i1 %empty, label %done, label %find_start
find_start:
  %st = phi i32 [ 0, %entry ], [ %st1, %skip_lead ]
  %at_end = icmp sge i32 %st, %len
  br i1 %at_end, label %clear_all, label %check_lead
check_lead:
  %sidx = zext i32 %st to i64
  %sp = getelementptr i16, ptr %s, i64 %sidx
  %ch = load i16, ptr %sp, align 2
  %is_ws = icmp ule i16 %ch, 32
  br i1 %is_ws, label %skip_lead, label %find_end
skip_lead:
  %st1 = add i32 %st, 1
  br label %find_start
clear_all:
  store i16 0, ptr %s, align 2
  ret void
find_end:
  %en = phi i32 [ %len, %check_lead ], [ %en1, %skip_trail ]
  %en1 = sub i32 %en, 1
  %eidx = zext i32 %en1 to i64
  %ep = getelementptr i16, ptr %s, i64 %eidx
  %ech = load i16, ptr %ep, align 2
  %ews = icmp ule i16 %ech, 32
  %gt_st = icmp sgt i32 %en1, %st
  %keep = and i1 %ews, %gt_st
  br i1 %keep, label %skip_trail, label %shift_check
skip_trail:
  br label %find_end
shift_check:
  %newlen = sub i32 %en, %st
  %need_shift = icmp sgt i32 %st, 0
  br i1 %need_shift, label %shift, label %term
shift:
  %st64 = zext i32 %st to i64
  %src = getelementptr i16, ptr %s, i64 %st64
  %len64 = zext i32 %newlen to i64
  %bytes = mul i64 %len64, 2
  %mv = call ptr @memmove(ptr %s, ptr %src, i64 %bytes)
  br label %term
term:
  %tidx = zext i32 %newlen to i64
  %tp = getelementptr i16, ptr %s, i64 %tidx
  store i16 0, ptr %tp, align 2
  br label %done
done:
  ret void
}

; Packs two i32 coordinates into an x64 Windows POINT by-value i64.
define dso_local i64 @mmb_pack_point(i32 %x, i32 %y) minsize optsize {
  %x64 = zext i32 %x to i64
  %y64 = zext i32 %y to i64
  %ys = shl i64 %y64, 32
  %pt = or i64 %x64, %ys
  ret i64 %pt
}

; ============================================================================
; Win32 / GDI / Shell / DWM / DXVA2 / OLE / Advapi32 external declarations
; ============================================================================

; kernel32.dll
declare dllimport void @ExitProcess(i32)
declare dllimport i32 @GetLastError()
declare dllimport i64 @GetTickCount64()
declare dllimport ptr @GetModuleHandleW(ptr)
declare dllimport i32 @GetModuleFileNameW(ptr, ptr, i32)
declare dllimport ptr @GetCommandLineW()
declare dllimport ptr @LoadLibraryW(ptr)
declare dllimport i32 @FreeLibrary(ptr)
declare dllimport ptr @GetProcAddress(ptr, ptr)
declare dllimport ptr @GetProcessHeap()
declare dllimport ptr @HeapAlloc(ptr, i32, i64)
declare dllimport i32 @HeapFree(ptr, i32, ptr)
declare dllimport ptr @CreateMutexW(ptr, i32, ptr)
declare dllimport i32 @CloseHandle(ptr)
declare dllimport ptr @CreateThread(ptr, i64, ptr, ptr, i32, ptr)
declare dllimport i32 @WaitForSingleObject(ptr, i32)
declare dllimport i32 @GetExitCodeProcess(ptr, ptr)
declare dllimport i32 @CreateProcessW(ptr, ptr, ptr, ptr, i32, i32, ptr, ptr, ptr, ptr)
declare dllimport void @InitializeCriticalSection(ptr)
declare dllimport void @DeleteCriticalSection(ptr)
declare dllimport void @EnterCriticalSection(ptr)
declare dllimport void @LeaveCriticalSection(ptr)
declare dllimport void @InitializeConditionVariable(ptr)
declare dllimport void @WakeConditionVariable(ptr)
declare dllimport i32 @SleepConditionVariableCS(ptr, ptr, i32)
declare dllimport void @OutputDebugStringW(ptr)
declare dllimport ptr @GetStdHandle(i32)
declare dllimport i32 @WriteFile(ptr, ptr, i32, ptr, ptr)

; user32.dll
declare dllimport i32 @SetProcessDpiAwarenessContext(ptr)
declare dllimport i32 @GetDpiForSystem()
declare dllimport i32 @GetDpiForWindow(ptr)
declare dllimport i32 @GetSystemMetricsForDpi(i32, i32)
declare dllimport ptr @LoadCursorW(ptr, ptr)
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
declare dllimport i64 @SendMessageW(ptr, i32, i64, i64)
declare dllimport i64 @SendMessageTimeoutW(ptr, i32, i64, i64, i32, i32, ptr)
declare dllimport i32 @SendNotifyMessageW(ptr, i32, i64, i64)
declare dllimport void @PostQuitMessage(i32)
declare dllimport i32 @RegisterWindowMessageW(ptr)
declare dllimport i32 @ChangeWindowMessageFilterEx(ptr, i32, i32, ptr)
declare dllimport i64 @SetTimer(ptr, i64, i32, ptr)
declare dllimport i32 @KillTimer(ptr, i64)
declare dllimport i32 @ShowWindow(ptr, i32)
declare dllimport i32 @SetWindowPos(ptr, ptr, i32, i32, i32, i32, i32)
declare dllimport i32 @SetForegroundWindow(ptr)
declare dllimport i32 @GetClientRect(ptr, ptr)
declare dllimport i32 @GetWindowRect(ptr, ptr)
declare dllimport i32 @GetCursorPos(ptr)
declare dllimport ptr @WindowFromPoint(i64)
declare dllimport ptr @GetAncestor(ptr, i32)
declare dllimport i32 @GetClassNameW(ptr, ptr, i32)
declare dllimport ptr @FindWindowExW(ptr, ptr, ptr, ptr)
declare dllimport ptr @CreatePopupMenu()
declare dllimport i32 @AppendMenuW(ptr, i32, i64, ptr)
declare dllimport i32 @TrackPopupMenu(ptr, i32, i32, i32, i32, ptr, ptr)
declare dllimport i32 @DestroyMenu(ptr)
declare dllimport ptr @SetCapture(ptr)
declare dllimport i32 @ReleaseCapture()
declare dllimport i32 @TrackMouseEvent(ptr)
declare dllimport i16 @GetKeyState(i32)
declare dllimport i16 @GetAsyncKeyState(i32)
declare dllimport ptr @SetWindowsHookExW(i32, ptr, ptr, i32)
declare dllimport i32 @UnhookWindowsHookEx(ptr)
declare dllimport i64 @CallNextHookEx(ptr, i32, i64, i64)
declare dllimport ptr @MonitorFromPoint(i64, i32)
declare dllimport i32 @GetMonitorInfoW(ptr, ptr)
declare dllimport i32 @EnumDisplayMonitors(ptr, ptr, ptr, i64)
declare dllimport i32 @GetDisplayConfigBufferSizes(i32, ptr, ptr)
declare dllimport i32 @QueryDisplayConfig(i32, ptr, ptr, ptr, ptr, ptr)
declare dllimport i32 @DisplayConfigGetDeviceInfo(ptr)
declare dllimport ptr @BeginPaint(ptr, ptr)
declare dllimport i32 @EndPaint(ptr, ptr)
declare dllimport i32 @InvalidateRect(ptr, ptr, i32)
declare dllimport i32 @ScreenToClient(ptr, ptr)
declare dllimport i32 @DrawTextW(ptr, ptr, i32, ptr, i32)
declare dllimport i32 @MessageBoxW(ptr, ptr, ptr, i32)

; gdi32.dll
declare dllimport ptr @CreateCompatibleDC(ptr)
declare dllimport i32 @DeleteDC(ptr)
declare dllimport ptr @CreateDIBSection(ptr, ptr, i32, ptr, ptr, i32)
declare dllimport ptr @SelectObject(ptr, ptr)
declare dllimport i32 @DeleteObject(ptr)
declare dllimport i32 @BitBlt(ptr, i32, i32, i32, i32, ptr, i32, i32, i32)
declare dllimport ptr @CreateFontW(i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, ptr)
declare dllimport i32 @EnumFontFamiliesExW(ptr, ptr, ptr, i64, i32)
declare dllimport i32 @GdiFlush()
declare dllimport i32 @SetBkMode(ptr, i32)
declare dllimport i32 @SetTextColor(ptr, i32)
declare dllimport i32 @SaveDC(ptr)
declare dllimport i32 @RestoreDC(ptr, i32)
declare dllimport i32 @IntersectClipRect(ptr, i32, i32, i32, i32)

; shell32.dll
declare dllimport i32 @Shell_NotifyIconW(i32, ptr)
declare dllimport i32 @Shell_NotifyIconGetRect(ptr, ptr)

; dwmapi.dll
declare dllimport i32 @DwmSetWindowAttribute(ptr, i32, ptr, i32)

; shcore.dll
declare dllimport i32 @GetDpiForMonitor(ptr, i32, ptr, ptr)

; advapi32.dll
declare dllimport i32 @RegGetValueW(ptr, ptr, ptr, i32, ptr, ptr, ptr)
declare dllimport i32 @RegSetKeyValueW(ptr, ptr, ptr, i32, ptr, i32)
declare dllimport i32 @RegDeleteKeyValueW(ptr, ptr, ptr)
declare dllimport i32 @RegOpenKeyExW(ptr, ptr, i32, i32, ptr)
declare dllimport i32 @RegNotifyChangeKeyValue(ptr, i32, i32, ptr, i32)
declare dllimport i32 @RegCloseKey(ptr)

; dxva2.dll
declare dllimport i32 @GetNumberOfPhysicalMonitorsFromHMONITOR(ptr, ptr)
declare dllimport i32 @GetPhysicalMonitorsFromHMONITOR(ptr, i32, ptr)
declare dllimport i32 @DestroyPhysicalMonitors(i32, ptr)
declare dllimport i32 @GetMonitorBrightness(ptr, ptr, ptr, ptr)
declare dllimport i32 @SetMonitorBrightness(ptr, i32)
declare dllimport i32 @GetMonitorCapabilities(ptr, ptr, ptr)

; ole32.dll & oleaut32.dll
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

attributes #0 = { "no-builtins" minsize optsize }
