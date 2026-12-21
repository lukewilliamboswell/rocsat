# Root-level clause simplification. New root units are traced by the caller before this module
# strengthens or deletes clauses, so every proof addition remains RUP against the preceding proof.

import Core
import Drat
import Lrat
import Model

Simplify :: [].{
    maybe : List(U32), List(U32), List(U32), List(U32), List(U32), List(U8), List(U32), List(U32), U64, List(U8), Lrat.Format, U64, Bool, U32, List(U32), List(U32), U32, Bool, U64 -> (List(U32), List(U32), List(U32), List(U32), List(U32), List(U32), List(U8), Bool, U32, List(U32), U32, U64, U64, U64, U64)
    maybe = |arena, pool, wofs, wlen, wcap, value, reason, trail, trail_len, bytes, format, max_bytes, overflowed, next_cid, unit_id, marks, epoch, due, live_learnts| {
        if due {
            simplify_with(arena, value, reason, trail, trail_len, bytes, format, max_bytes, overflowed, next_cid, unit_id, marks, epoch)
        } else {
            (arena, pool, wofs, wlen, wcap, reason, bytes, overflowed, next_cid, marks, epoch, 0, 0, live_learnts, 0)
        }
    }

    # At a propagation fixed point on level 0, any unsatisfied non-unit clause has two unassigned
    # watches. Satisfied clauses can disappear; false trailing literals can be removed. Rebuilding
    # the arena also discards reduction tombstones and leaves no clause references to relocate after
    # all permanent root reasons have been cleared. In `BinaryLrat`, `unit_id` stays intact so
    # future proofs can cite root units after `reason` is cleared.
    simplify : List(U32), List(U8), List(U32), List(U32), U64, List(U8), Bool -> (List(U32), List(U32), List(U32), List(U32), List(U32), List(U32), List(U8), U64, U64, U64, U64)
    simplify = |arena, value, reason, trail, trail_len, bytes, proof_on| {
        format = if proof_on { Drat } else { None }
        (fresh, pool, wofs, wlen, wcap, cleared, bytes1, _, _, _, _, removed, trimmed, live, changed) =
            simplify_with(arena, value, reason, trail, trail_len, bytes, format, 0, Bool.False, 1, [], [], 2)
        (fresh, pool, wofs, wlen, wcap, cleared, bytes1, removed, trimmed, live, changed)
    }

    simplify_with : List(U32), List(U8), List(U32), List(U32), U64, List(U8), Lrat.Format, U64, Bool, U32, List(U32), List(U32), U32 -> (List(U32), List(U32), List(U32), List(U32), List(U32), List(U32), List(U8), Bool, U32, List(U32), U32, U64, U64, U64, U64)
    simplify_with = |arena, value, reason, trail, trail_len, bytes, format, max_bytes, overflowed, next_cid, unit_id, marks, epoch| {
        drat_on = format == Drat
        lrat_on = format == BinaryLrat
        var $reason = reason
        var $i = 0
        while $i < trail_len {
            lit = trail.get($i) ?? 0
            expect (value.get(lit.to_u64()) ?? Model.unassigned) == Model.true_val
            $reason = Core.put($reason, lit.shr_wrap(1).to_u64(), Core.none)
            $i = $i + 1
        }

        var $fresh = [0]
        var $proof_delta = []
        var $bytes = bytes
        var $overflowed = overflowed
        var $next_cid = next_cid
        var $marks = marks
        var $epoch = epoch
        var $removed = 0
        var $trimmed = 0
        var $live_learnts = 0
        var $c = 1
        while $c < arena.len() {
            header = arena.get($c) ?? 0
            size = Core.clause_size(header)
            if header.bitwise_and(Core.deleted_bit) == 0 {
                old_cid = Core.clause_cid(arena, $c.to_u32_wrap())
                var $satisfied = Bool.False
                var $k = 0
                while $k < size and !$satisfied {
                    lit = arena.get($c + 3 + $k) ?? 0
                    if (value.get(lit.to_u64()) ?? Model.unassigned) == Model.true_val { $satisfied = Bool.True }
                    $k = $k + 1
                }
                if $satisfied {
                    if drat_on {
                        $proof_delta = Drat.delete_clause($proof_delta, Core.clause_lits(arena, $c.to_u32_wrap()))
                    } else if lrat_on and !$overflowed {
                        expect old_cid != 0
                        (b, ov) = Lrat.emit_delete($bytes, max_bytes, $overflowed, [old_cid])
                        $bytes = b
                        $overflowed = ov
                    }
                    $removed = $removed + 1
                } else {
                    expect (value.get((arena.get($c + 3) ?? 0).to_u64()) ?? Model.unassigned) == Model.unassigned
                    expect (value.get((arena.get($c + 4) ?? 0).to_u64()) ?? Model.unassigned) == Model.unassigned
                    var $lits = List.with_capacity(size)
                    var $false_lits = []
                    $lits = $lits.append(arena.get($c + 3) ?? 0)
                    $lits = $lits.append(arena.get($c + 4) ?? 0)
                    $k = 2
                    while $k < size {
                        lit = arena.get($c + 3 + $k) ?? 0
                        if (value.get(lit.to_u64()) ?? Model.unassigned) != Model.false_val {
                            $lits = $lits.append(lit)
                        } else if lrat_on and !$overflowed {
                            $false_lits = $false_lits.append(lit)
                        }
                        $k = $k + 1
                    }
                    var $cid = old_cid
                    if $lits.len() < size {
                        if drat_on {
                            $proof_delta = Drat.add_clause($proof_delta, $lits)
                            $proof_delta = Drat.delete_clause($proof_delta, Core.clause_lits(arena, $c.to_u32_wrap()))
                        } else if lrat_on and !$overflowed {
                            expect old_cid != 0
                            (false_hints, marks1, epoch1) = Lrat.dedup_l0(unit_id, $marks, $epoch, $false_lits)
                            $marks = marks1
                            $epoch = epoch1
                            hints = false_hints.append(old_cid)
                            new_cid = $next_cid
                            (b1, ov1) = Lrat.emit_add($bytes, max_bytes, $overflowed, new_cid, $lits, hints)
                            if ov1 {
                                $bytes = b1
                                $overflowed = Bool.True
                            } else {
                                $next_cid = $next_cid + 1
                                (b2, ov2) = Lrat.emit_delete(b1, max_bytes, Bool.False, [old_cid])
                                $bytes = b2
                                $overflowed = ov2
                                $cid = new_cid
                            }
                        }
                        $trimmed = $trimmed + size - $lits.len()
                    }
                    fresh_header = $lits.len().to_u32_wrap().bitwise_or(header.bitwise_and(Core.learnt_bit))
                    $fresh = $fresh.append(fresh_header).append(arena.get($c + 1) ?? 0).append($cid).concat($lits)
                    if header.bitwise_and(Core.learnt_bit) != 0 { $live_learnts = $live_learnts + 1 }
                }
            }
            $c = $c + 3 + size
        }
        (pool, wofs, wlen, wcap) = Core.rebuild_watches($fresh, value.len())
        bytes1 = if drat_on { $bytes.concat($proof_delta) } else { $bytes }
        expect Core.watches_consistent($fresh, pool, wofs, wlen)
        ($fresh, pool, wofs, wlen, wcap, $reason, bytes1, $overflowed, $next_cid, $marks, $epoch, $removed, $trimmed, $live_learnts, 1)
    }
}

expect {
    st = Core.new(4)
    (a1, p1, o1, l1, c1, sat) = Core.learn(st.arena, st.pool, st.wofs, st.wlen, st.wcap, [0, 4], Bool.False, 0)
    (arena, _, _, _, _, trim) = Core.learn(a1, p1, o1, l1, c1, [4, 6, 2], Bool.False, 0)
    (v1, lvs1, r1, t1, n1) = Core.assign(st.value, st.level, st.reason, st.trail, 0, 0, sat, 0)
    (value, _, reason, trail, trail_len) = Core.assign(v1, lvs1, r1, t1, n1, 3, trim, 0)
    (fresh, pool, wofs, wlen, _, cleared, proof, removed, trimmed, live, changed) = Simplify.simplify(arena, value, reason, trail, trail_len, [], Bool.True)
    removed == 1 and trimmed == 1 and live == 0 and changed == 1
    and fresh == [0, 2, 0, 0, 4, 6]
    and cleared == List.repeat(Core.none, 4)
    and proof == "d 1 3 0\n3 4 0\nd 3 4 2 0\n".to_utf8()
    and Core.watches_consistent(fresh, pool, wofs, wlen)
}

# Binary LRAT strengthening emits `a new_cid trimmed 0 unit_hints old_cid 0` then `d old_cid 0`,
# updates the clause's stored `cid`, and leaves `unit_id` intact.
expect {
    st = Core.new(4)
    (a1, p1, o1, l1, c1, sat) = Core.learn_with_cid(st.arena, st.pool, st.wofs, st.wlen, st.wcap, [0, 4], Bool.False, 0, 2)
    (arena, _, _, _, _, _) = Core.learn_with_cid(a1, p1, o1, l1, c1, [4, 6, 1], Bool.False, 0, 3)
    (value, _, reason, trail, trail_len) = Core.assign(st.value, st.level, st.reason, st.trail, 0, 0, sat, 0)
    unit_id = [1, 0, 0, 0]
    (fresh, pool, wofs, wlen, _, _, proof, ov, next_cid, _, _, removed, trimmed, _, _) =
        Simplify.simplify_with(arena, value, reason, trail, trail_len, [], BinaryLrat, 1024, Bool.False, 4, unit_id, [0, 0, 0, 0], 2)
    !ov and next_cid == 5 and removed == 1 and trimmed == 1
    and fresh == [0, 2, 0, 4, 4, 6]
    and proof == [0x64, 0x04, 0x00, 0x61, 0x08, 0x06, 0x08, 0x00, 0x02, 0x06, 0x00, 0x64, 0x06, 0x00]
    and Core.watches_consistent(fresh, pool, wofs, wlen)
}
