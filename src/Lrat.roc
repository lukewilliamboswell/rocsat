# Binary LRAT proof writer, epoch-stamped hint deduplication, and deferred level-0 queue.
#
# Wire format matches `LratCheck.roc`:
#   Add:    0x61 + zigzag(cid) + zigzag(lit)* + 0x00 + zigzag(hint)* + 0x00
#   Delete: 0x64 + zigzag(cid)* + 0x00
#
# Internal literals in rocsat are `lit = 2*var + sign` (with `var = |dimacs| - 1`), so their
# wire encoding is `lit + 2`. Positive clause/hint IDs encode as `2 * id`. Every append checks
# `max_bytes` before growing `bytes`; on overflow `overflowed` flips true and writing stops.

Lrat :: [].{
    Format : [None, Drat, BinaryLrat]

    Deferred : [
        EmptyOrig(U32),
        UnitClash(U32, U32),
        UnitProp(U32, U32, List(U32)),
        ClauseConflict(U32, List(U32)),
    ]

    default_max_bytes : U64
    default_max_bytes = 64 * 1024 * 1024

    # High bit marks a deferred level-0 derived unit ID during original-clause ingestion before
    # `num_orig` is known. Resolved to real IDs `>= num_orig + 1` on entry to `solve`.
    pending_bit : U32
    pending_bit = 0x80000000

    max_cid : U32
    max_cid = 0x7FFFFFFF

    set_u32 : List(U32), U64, U32 -> List(U32)
    set_u32 = |list, i, x| {
        expect i < list.len()
        match list.set(i, x) {
            Ok(next) => next
            Err(_) => list
        }
    }

    set_u8 : List(U8), U64, U8 -> List(U8)
    set_u8 = |list, i, x| {
        expect i < list.len()
        match list.set(i, x) {
            Ok(next) => next
            Err(_) => list
        }
    }

    uleb_len : U64 -> U64
    uleb_len = |val| {
        var $v = val
        var $n = 1
        while $v >= 0x80 {
            $v = $v.shr_wrap(7)
            $n = $n + 1
        }
        $n
    }

    append_uleb : List(U8), U64 -> List(U8)
    append_uleb = |buf, val| {
        var $buf = buf
        var $v = val
        while $v >= 0x80 {
            $buf = $buf.append($v.bitwise_and(0x7F).bitwise_or(0x80).to_u8_wrap())
            $v = $v.shr_wrap(7)
        }
        $buf.append($v.to_u8_wrap())
    }

    # Ensures `epoch .. epoch + stride - 1` fits strictly below `U32.highest - 3`.
    bump_epoch : List(U32), U32, U32 -> (List(U32), U32)
    bump_epoch = |marks, epoch, stride| {
        if marks.is_empty() {
            (marks, 2)
        } else if epoch >= U32.highest - 3 - stride {
            (List.repeat(0, marks.len()), 2)
        } else {
            (marks, epoch)
        }
    }

    # Deduplicates `unit_id[var(lit)]` for every literal in `lits`.
    dedup_l0 : List(U32), List(U32), U32, List(U32) -> (List(U32), List(U32), U32)
    dedup_l0 = |unit_id, marks, epoch, lits| {
        (marks0, ep) = bump_epoch(marks, epoch, 1)
        var $marks = marks0
        var $hints = []
        for lit in lits {
            v = lit.shr_wrap(1).to_u64()
            if ($marks.get(v) ?? 0) != ep {
                uid = unit_id.get(v) ?? 0
                expect uid != 0
                $marks = set_u32($marks, v, ep)
                $hints = $hints.append(uid)
            }
        }
        ($hints, $marks, ep + 1)
    }

    # Deduplicates `unit_id[var(lit)]` for every literal in arena clause `cref` except `skip_lit`.
    # Pass `Core.undef_lit` as `skip_lit` to include every literal (e.g. a level-0 conflict).
    dedup_l0_clause : List(U32), List(U32), U32, List(U32), U32, U32 -> (List(U32), List(U32), U32)
    dedup_l0_clause = |unit_id, marks, epoch, arena, cref, skip_lit| {
        (marks0, ep) = bump_epoch(marks, epoch, 1)
        var $marks = marks0
        var $hints = []
        cu = cref.to_u64()
        size = (arena.get(cu) ?? 0).bitwise_and(0x0FFFFFFF).to_u64()
        end = cu + 3 + size
        var $k = cu + 3
        while $k < end {
            lit = arena.get($k) ?? 0
            if lit != skip_lit {
                v = lit.shr_wrap(1).to_u64()
                if ($marks.get(v) ?? 0) != ep {
                    uid = unit_id.get(v) ?? 0
                    expect uid != 0
                    $marks = set_u32($marks, v, ep)
                    $hints = $hints.append(uid)
                }
            }
            $k = $k + 1
        }
        ($hints, $marks, ep + 1)
    }

    # Appends a `0x61` (`'a'`) record if it fits within `max_bytes`; otherwise sets `overflowed`.
    emit_add : List(U8), U64, Bool, U32, List(U32), List(U32) -> (List(U8), Bool)
    emit_add = |bytes, max_bytes, overflowed, cid, lits, hints| {
        if overflowed or cid == 0 or cid >= max_cid {
            return (bytes, Bool.True)
        }
        var $need = 1 + uleb_len(cid.to_u64().shl_wrap(1)) + 1 + 1
        for lit in lits {
            $need = $need + uleb_len(lit.to_u64() + 2)
        }
        for h in hints {
            $need = $need + uleb_len(h.to_u64().shl_wrap(1))
        }
        if $need > max_bytes or bytes.len() > max_bytes - $need {
            return (bytes, Bool.True)
        }
        var $buf = bytes.append(0x61)
        $buf = append_uleb($buf, cid.to_u64().shl_wrap(1))
        for lit in lits {
            $buf = append_uleb($buf, lit.to_u64() + 2)
        }
        $buf = $buf.append(0x00)
        for h in hints {
            $buf = append_uleb($buf, h.to_u64().shl_wrap(1))
        }
        ($buf.append(0x00), Bool.False)
    }

    # Appends a batched `0x64` (`'d'`) record for `cids` if it fits within `max_bytes`.
    emit_delete : List(U8), U64, Bool, List(U32) -> (List(U8), Bool)
    emit_delete = |bytes, max_bytes, overflowed, cids| {
        if overflowed {
            return (bytes, Bool.True)
        }
        if cids.is_empty() {
            return (bytes, Bool.False)
        }
        var $need = 1 + 1
        for cid in cids {
            $need = $need + uleb_len(cid.to_u64().shl_wrap(1))
        }
        if $need > max_bytes or bytes.len() > max_bytes - $need {
            return (bytes, Bool.True)
        }
        var $buf = bytes.append(0x64)
        for cid in cids {
            $buf = append_uleb($buf, cid.to_u64().shl_wrap(1))
        }
        ($buf.append(0x00), Bool.False)
    }

    resolve_id : List(U32), U32 -> U32
    resolve_id = |resolved, raw| {
        if raw.bitwise_and(pending_bit) != 0 {
            idx = raw.bitwise_and(max_cid).to_u64()
            id = resolved.get(idx) ?? 0
            expect id != 0
            id
        } else {
            raw
        }
    }

    # Flushes deferred level-0 events after all original clauses have received IDs `1..num_orig`.
    # Stops immediately after emitting an empty clause so no trailing bytes follow the refutation.
    flush_deferred : List(U8), U64, Bool, U32, List(U32), List(Deferred) -> (List(U8), Bool, U32, List(U32))
    flush_deferred = |bytes, max_bytes, overflowed, next_cid, unit_id, deferred| {
        if deferred.is_empty() {
            return (bytes, overflowed, next_cid, unit_id)
        }
        var $bytes = bytes
        var $overflowed = overflowed
        var $next_cid = next_cid
        var $unit_id = unit_id
        var $resolved = List.repeat(0.U32, deferred.len())
        var $i = 0
        var $done = Bool.False
        while $i < deferred.len() and !$done and !$overflowed {
            match deferred.get($i) {
                Ok(EmptyOrig(c)) => {
                    (b, ov) = emit_add($bytes, max_bytes, $overflowed, $next_cid, [], [c])
                    $bytes = b
                    $overflowed = ov
                    if !ov { $next_cid = $next_cid + 1 }
                    $done = Bool.True
                }
                Ok(UnitClash(u1, u2)) => {
                    ru1 = resolve_id($resolved, u1)
                    ru2 = resolve_id($resolved, u2)
                    (b, ov) = emit_add($bytes, max_bytes, $overflowed, $next_cid, [], [ru1, ru2])
                    $bytes = b
                    $overflowed = ov
                    if !ov { $next_cid = $next_cid + 1 }
                    $done = Bool.True
                }
                Ok(UnitProp(lit, c, raw_hints)) => {
                    var $hints = List.with_capacity(raw_hints.len() + 1)
                    for h in raw_hints {
                        $hints = $hints.append(resolve_id($resolved, h))
                    }
                    $hints = $hints.append(c)
                    uid = $next_cid
                    (b, ov) = emit_add($bytes, max_bytes, $overflowed, uid, [lit], $hints)
                    $bytes = b
                    $overflowed = ov
                    if !ov {
                        $next_cid = $next_cid + 1
                        $resolved = set_u32($resolved, $i, uid)
                        $unit_id = set_u32($unit_id, lit.shr_wrap(1).to_u64(), uid)
                    }
                }
                Ok(ClauseConflict(c, raw_hints)) => {
                    var $hints = List.with_capacity(raw_hints.len() + 1)
                    for h in raw_hints {
                        $hints = $hints.append(resolve_id($resolved, h))
                    }
                    $hints = $hints.append(c)
                    (b, ov) = emit_add($bytes, max_bytes, $overflowed, $next_cid, [], $hints)
                    $bytes = b
                    $overflowed = ov
                    if !ov { $next_cid = $next_cid + 1 }
                    $done = Bool.True
                }
                Err(_) => {}
            }
            $i = $i + 1
        }
        ($bytes, $overflowed, $next_cid, $unit_id)
    }
}

# PD-03 Example 1 bytes: `a 5 1 0 1 2 0`, `d 1 2 0`, `a 6 0 5 3 4 0`.
expect {
    (b1, ov1) = Lrat.emit_add([], 64, Bool.False, 5, [0], [1, 2])
    (b2, ov2) = Lrat.emit_delete(b1, 64, ov1, [1, 2])
    (b3, ov3) = Lrat.emit_add(b2, 64, ov2, 6, [], [5, 3, 4])
    !ov3 and b3 == [0x61, 0x0A, 0x02, 0x00, 0x02, 0x04, 0x00, 0x64, 0x02, 0x04, 0x00, 0x61, 0x0C, 0x00, 0x0A, 0x06, 0x08, 0x00]
}

# Multi-byte ULEB128 encoding for large clause IDs and internal literals (including max +I32/-I32).
expect {
    # cid = 64 -> 2*64 = 128 -> [0x80, 0x01]
    # lit = 0xFFFFFFFD (-I32.highest) -> +2 = 0xFFFFFFFF -> [0xFF, 0xFF, 0xFF, 0xFF, 0x0F]
    (b, ov) = Lrat.emit_add([], 64, Bool.False, 64, [0xFFFFFFFD], [64])
    !ov and b == [0x61, 0x80, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F, 0x00, 0x80, 0x01, 0x00]
}

# `max_bytes` bailout refuses appends cleanly without partial writes.
expect {
    (b1, ov1) = Lrat.emit_add([], 6, Bool.False, 5, [0], [1, 2])
    (b2, ov2) = Lrat.emit_delete(b1, 6, ov1, [1])
    (b3, ov3) = Lrat.emit_add([1, 2], 8, Bool.False, 5, [0], [1, 2])
    ov1 and b1.is_empty() and ov2 and b2.is_empty() and ov3 and b3 == [1, 2]
}

# `flush_deferred` resolves chained pending unit IDs and stops at the first empty clause.
expect {
    deferred = [
        UnitProp(2, 2, [1]),
        UnitClash(Lrat.pending_bit.bitwise_or(0), 3),
        EmptyOrig(4),
    ]
    (bytes, ov, next_cid, unit_id) = Lrat.flush_deferred([], 64, Bool.False, 5, [1, Lrat.pending_bit.bitwise_or(0)], deferred)
    !ov and next_cid == 7 and unit_id == [1, 5]
    and bytes == [
        0x61, 0x0A, 0x04, 0x00, 0x02, 0x04, 0x00,
        0x61, 0x0C, 0x00, 0x0A, 0x06, 0x00,
    ]
}

# `bump_epoch` resets marks cleanly before `U32.highest - 3`.
expect {
    (m1, e1) = Lrat.bump_epoch([5, 6], U32.highest - 8, 4)
    (m2, e2) = Lrat.bump_epoch([5, 6], U32.highest - 7, 4)
    m1 == [5, 6] and e1 == U32.highest - 8 and m2 == [0, 0] and e2 == 2
}
