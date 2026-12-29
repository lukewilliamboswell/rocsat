# First-UIP conflict analysis with iterative recursive learned-clause minimisation.

import Core
import Lrat

Analyze :: [].{
    # Precondition: decision level `dl` > 0 and `confl` is a clause with every literal false.
    # Returns `seen` (all zero again), the minimized learnt clause with the asserting literal at
    # index 0 and, when it has more than one literal, the literal of the highest remaining level
    # at index 1; the backjump level; every derivation variable for the EVSIDS bump; and the clause
    # length before minimization.
    analyze : List(U32), List(U32), U64, List(U32), List(U32), List(U32), List(U8), U32, U32 -> (List(U8), List(U32), U32, List(U32), List(U32), U64, U32)
    analyze = |arena, trail, trail_len, trail_lim, level, reason, seen, dl, confl| {
        (seen1, learnt, bt, touched, used_clauses, before, glue, _, _, _) =
            analyze_with_lrat(arena, trail, trail_len, trail_lim, level, reason, seen, dl, confl, Bool.False, [], [], 2)
        (seen1, learnt, bt, touched, used_clauses, before, glue)
    }

    # Same 1-UIP conflict analysis as `analyze`, and when `lrat_on` is true also returns Binary
    # LRAT hint IDs ordered `l0_hints ++ min_hints ++ reverse(core_hints)`. `lit_redundant` stays
    # untouched so search decisions and counters match uncertified runs bit-for-bit.
    analyze_with_lrat : List(U32), List(U32), U64, List(U32), List(U32), List(U32), List(U8), U32, U32, Bool, List(U32), List(U32), U32 -> (List(U8), List(U32), U32, List(U32), List(U32), U64, U32, List(U32), U32, List(U32))
    analyze_with_lrat = |arena, trail, trail_len, trail_lim, level, reason, seen, dl, confl, lrat_on, unit_id, marks, epoch| {
        (marks0, ep) = if lrat_on { Lrat.bump_epoch(marks, epoch, 4) } else { (marks, epoch) }
        l0_epoch = ep
        kept_epoch = ep + 1
        min_epoch = ep + 2
        in_stack_epoch = ep + 3
        var $marks = marks0
        var $l0_hints = []
        var $core_hints = []
        var $seen = seen
        var $learnt = [0]
        var $to_clear = []
        var $used_clauses = []
        var $path = 0
        var $p = 0
        var $first = Bool.True
        var $idx = trail_len - 1
        var $c = confl
        var $go = Bool.True
        while $go {
            expect $c != Core.none
            cu = $c.to_u64()
            if lrat_on {
                cid = Core.clause_cid(arena, $c)
                expect cid != 0
                $core_hints = $core_hints.append(cid)
            }
            if (arena.get(cu) ?? 0).bitwise_and(Core.learnt_bit) != 0 { $used_clauses = $used_clauses.append($c) }
            end = cu + 3 + Core.clause_size(arena.get(cu) ?? 0)
            var $k = if $first { cu + 3 } else { cu + 4 }
            while $k < end {
                q = arena.get($k) ?? 0
                v = q.shr_wrap(1).to_u64()
                lv = level.get(v) ?? 0
                if lv == 0 {
                    if lrat_on and ($marks.get(v) ?? 0) != l0_epoch {
                        uid = unit_id.get(v) ?? 0
                        expect uid != 0
                        $marks = Lrat.set_u32($marks, v, l0_epoch)
                        $l0_hints = $l0_hints.append(uid)
                    }
                } else if ($seen.get(v) ?? 1) == 0 {
                    $seen = Core.put_u8($seen, v, 1)
                    $to_clear = $to_clear.append(v.to_u32_wrap())
                    if lv == dl {
                        $path = $path + 1
                    } else {
                        $learnt = $learnt.append(q)
                    }
                }
                $k = $k + 1
            }
            while ($seen.get((trail.get($idx) ?? 0).shr_wrap(1).to_u64()) ?? 0) == 0 {
                $idx = $idx - 1
            }
            $p = trail.get($idx) ?? 0
            pv = $p.shr_wrap(1).to_u64()
            $seen = Core.put_u8($seen, pv, 0)
            $c = reason.get(pv) ?? Core.none
            $path = $path - 1
            $first = Bool.False
            if $path == 0 {
                $go = Bool.False
            } else {
                $idx = $idx - 1
            }
        }
        $learnt = Core.put($learnt, 0, $p.bitwise_xor(1))
        before = $learnt.len()
        touched = $to_clear
        ($seen, $learnt, glue, removed) = minimize_with(arena, trail, trail_lim, level, reason, $seen, $to_clear, $learnt, lrat_on)
        (marks1, hints) =
            if lrat_on {
                (m1, l0_final, min_hints) = collect_min_hints(arena, level, reason, unit_id, $marks, l0_epoch, kept_epoch, min_epoch, in_stack_epoch, $learnt, removed, $l0_hints)
                var $all = l0_final.concat(min_hints)
                var $ri = $core_hints.len()
                while $ri > 0 {
                    $ri = $ri - 1
                    $all = $all.append($core_hints.get($ri) ?? 0)
                }
                (m1, $all)
            } else {
                ($marks, [])
            }
        next_epoch = if lrat_on { ep + 4 } else { epoch }
        bt =
            if $learnt.len() == 1 {
                0
            } else {
                var $best = 1
                var $i = 2
                while $i < $learnt.len() {
                    if level_of(level, $learnt, $i) > level_of(level, $learnt, $best) { $best = $i }
                    $i = $i + 1
                }
                $learnt = $learnt.swap(1, $best) ?? $learnt
                level_of(level, $learnt, 1)
            }
        expect $seen.all(|s| s == 0)
        ($seen, $learnt, bt, touched, $used_clauses, before, glue, marks1, next_epoch, hints)
    }

    # Explicit-stack post-order DFS over confirmed-removed literals only. Prerequisites are emitted
    # strictly before dependents; level-0 reasons feed `l0_hints` (deduplicated by `l0_epoch`).
    collect_min_hints : List(U32), List(U32), List(U32), List(U32), List(U32), U32, U32, U32, U32, List(U32), List(U32), List(U32) -> (List(U32), List(U32), List(U32))
    collect_min_hints = |arena, level, reason, unit_id, marks, l0_epoch, kept_epoch, min_epoch, in_stack_epoch, kept, removed, l0_hints| {
        if removed.is_empty() {
            return (marks, l0_hints, [])
        }
        var $marks = marks
        var $l0 = l0_hints
        var $min_hints = []
        for q in kept {
            $marks = Lrat.set_u32($marks, q.shr_wrap(1).to_u64(), kept_epoch)
        }
        var $stack = []
        for root in removed {
            rv = root.shr_wrap(1).to_u64()
            if ($marks.get(rv) ?? 0) != kept_epoch and ($marks.get(rv) ?? 0) != min_epoch {
                $stack = $stack.append(rv.to_u32_wrap())
                while !$stack.is_empty() {
                    last = $stack.len() - 1
                    entry = $stack.get(last) ?? 0
                    $stack = $stack.drop_last(1)
                    if entry.bitwise_and(Lrat.pending_bit) != 0 {
                        v = entry.bitwise_and(Lrat.max_cid).to_u64()
                        if ($marks.get(v) ?? 0) != min_epoch {
                            $marks = Lrat.set_u32($marks, v, min_epoch)
                            r = reason.get(v) ?? Core.none
                            expect r != Core.none
                            cid = Core.clause_cid(arena, r)
                            expect cid != 0
                            $min_hints = $min_hints.append(cid)
                        }
                    } else {
                        v = entry.to_u64()
                        state = $marks.get(v) ?? 0
                        if state != kept_epoch and state != min_epoch and state != in_stack_epoch {
                            $marks = Lrat.set_u32($marks, v, in_stack_epoch)
                            $stack = $stack.append(entry.bitwise_or(Lrat.pending_bit))
                            r = reason.get(v) ?? Core.none
                            expect r != Core.none
                            ru = r.to_u64()
                            end = ru + 3 + Core.clause_size(arena.get(ru) ?? 0)
                            var $k = ru + 4
                            while $k < end {
                                q = arena.get($k) ?? 0
                                qv = q.shr_wrap(1).to_u64()
                                qlv = level.get(qv) ?? 0
                                if qlv == 0 {
                                    if ($marks.get(qv) ?? 0) != l0_epoch {
                                        uid = unit_id.get(qv) ?? 0
                                        expect uid != 0
                                        $marks = Lrat.set_u32($marks, qv, l0_epoch)
                                        $l0 = $l0.append(uid)
                                    }
                                } else {
                                    qstate = $marks.get(qv) ?? 0
                                    if qstate != kept_epoch and qstate != min_epoch and qstate != in_stack_epoch {
                                        $stack = $stack.append(qv.to_u32_wrap())
                                    }
                                }
                                $k = $k + 1
                            }
                        }
                    }
                }
            }
        }
        ($marks, $l0, $min_hints)
    }

    # Derives the final conflict from a true literal that contradicts the next assumption. The
    # returned literals negate the participating assumptions; all temporary marks are cleared.
    final : List(U32), List(U32), U64, List(U32), List(U32), List(U32), List(U8), U32 -> (List(U8), List(U32))
    final = |arena, trail, trail_len, trail_lim, level, reason, seen, p| {
        var $seen = seen
        var $out = [p]
        pv = p.shr_wrap(1).to_u64()
        if (level.get(pv) ?? 0) > 0 {
            $seen = Core.put_u8($seen, pv, 1)
            root = (trail_lim.get(0) ?? 0).to_u64()
            var $i = trail_len
            while $i > root {
                $i = $i - 1
                q = trail.get($i) ?? 0
                v = q.shr_wrap(1).to_u64()
                if ($seen.get(v) ?? 0) != 0 {
                    c = reason.get(v) ?? Core.none
                    if c == Core.none {
                        $out = $out.append(q.bitwise_xor(1))
                    } else {
                        cu = c.to_u64()
                        end = cu + 3 + Core.clause_size(arena.get(cu) ?? 0)
                        var $k = cu + 4
                        while $k < end {
                            r = arena.get($k) ?? 0
                            rv = r.shr_wrap(1).to_u64()
                            if (level.get(rv) ?? 0) > 0 {
                                $seen = Core.put_u8($seen, rv, 1)
                            }
                            $k = $k + 1
                        }
                    }
                    $seen = Core.put_u8($seen, v, 0)
                }
            }
        }
        $seen = Core.put_u8($seen, pv, 0)
        expect $seen.all(|s| s == 0)
        ($seen, $out)
    }

    # MiniSat 2.2 recursive minimization. `source_clear` contains the derivation marks already in
    # `seen`; successful reason traversals remain marked so later candidates can reuse them. Before
    # clearing those marks, values 2 and 3 temporarily mark each learned decision level through its
    # decision variable, yielding exact LBD without another state list.
    minimize : List(U32), List(U32), List(U32), List(U32), List(U32), List(U8), List(U32), List(U32) -> (List(U8), List(U32), U32)
    minimize = |arena, trail, trail_lim, level, reason, seen, source_clear, learnt| {
        (seen1, kept, glue, _) = minimize_with(arena, trail, trail_lim, level, reason, seen, source_clear, learnt, Bool.False)
        (seen1, kept, glue)
    }

    minimize_with : List(U32), List(U32), List(U32), List(U32), List(U32), List(U8), List(U32), List(U32), Bool -> (List(U8), List(U32), U32, List(U32))
    minimize_with = |arena, trail, trail_lim, level, reason, seen, source_clear, learnt, track_removed| {
        var $seen = seen
        var $min_clear = []
        var $removed = []
        var $stack = []
        var $levels = 0
        var $i = 1
        while $i < learnt.len() {
            lv = level_of(level, learnt, $i)
            $levels = $levels.bitwise_or(abstract_level(lv))
            $i = $i + 1
        }
        var $kept = [learnt.get(0) ?? 0]
        $i = 1
        while $i < learnt.len() {
            q = learnt.get($i) ?? 0
            r = reason.get(q.shr_wrap(1).to_u64()) ?? Core.none
            if r == Core.none {
                $kept = $kept.append(q)
            } else {
                (seen1, clear1, stack1, redundant) = lit_redundant(arena, level, reason, $seen, $min_clear, $stack, q, $levels)
                $seen = seen1
                $min_clear = clear1
                $stack = stack1
                if !redundant {
                    $kept = $kept.append(q)
                } else if track_removed {
                    $removed = $removed.append(q)
                }
            }
            $i = $i + 1
        }
        var $glue = 0.U32
        $i = 0
        while $i < $kept.len() {
            lv = level_of(level, $kept, $i).to_u64()
            expect lv > 0
            decision = trail.get((trail_lim.get(lv - 1) ?? 0).to_u64()) ?? 0
            marker = decision.shr_wrap(1).to_u64()
            state = $seen.get(marker) ?? 0
            if state < 2 {
                $seen = Core.put_u8($seen, marker, state + 2)
                $glue = $glue + 1
            }
            $i = $i + 1
        }
        for v in source_clear {
            $seen = Core.put_u8($seen, v.to_u64(), 0)
        }
        for v in $min_clear {
            $seen = Core.put_u8($seen, v.to_u64(), 0)
        }
        $i = 0
        while $i < $kept.len() {
            lv = level_of(level, $kept, $i).to_u64()
            decision = trail.get((trail_lim.get(lv - 1) ?? 0).to_u64()) ?? 0
            $seen = Core.put_u8($seen, decision.shr_wrap(1).to_u64(), 0)
            $i = $i + 1
        }
        ($seen, $kept, $glue.min(255), $removed)
    }

    # A candidate is redundant when the transitive closure of its reason contains only source
    # variables, root assignments, or reasoned variables from levels represented in the clause.
    # `stack` is scratch storage reused across candidates; only its first `depth` slots are live.
    lit_redundant : List(U32), List(U32), List(U32), List(U8), List(U32), List(U32), U32, U32 -> (List(U8), List(U32), List(U32), Bool)
    lit_redundant = |arena, level, reason, seen, min_clear, stack, candidate, abstract_levels| {
        var $seen = seen
        var $min_clear = min_clear
        top = min_clear.len()
        var $stack = put_or_append(stack, 0, candidate)
        var $depth = 1
        var $i = 0
        var $redundant = Bool.True
        while $i < $depth and $redundant {
            p = $stack.get($i) ?? 0
            $i = $i + 1
            c = reason.get(p.shr_wrap(1).to_u64()) ?? Core.none
            expect c != Core.none
            cu = c.to_u64()
            end = cu + 3 + Core.clause_size(arena.get(cu) ?? 0)
            var $k = cu + 4
            while $k < end and $redundant {
                q = arena.get($k) ?? 0
                v = q.shr_wrap(1).to_u64()
                lv = level.get(v) ?? 0
                if ($seen.get(v) ?? 0) == 0 and lv > 0 {
                    r = reason.get(v) ?? Core.none
                    if r != Core.none and abstract_level(lv).bitwise_and(abstract_levels) != 0 {
                        $seen = Core.put_u8($seen, v, 1)
                        $min_clear = $min_clear.append(v.to_u32_wrap())
                        $stack = put_or_append($stack, $depth, q)
                        $depth = $depth + 1
                    } else {
                        $redundant = Bool.False
                    }
                }
                $k = $k + 1
            }
        }
        if !$redundant {
            var $j = top
            while $j < $min_clear.len() {
                $seen = Core.put_u8($seen, ($min_clear.get($j) ?? 0).to_u64(), 0)
                $j = $j + 1
            }
        }
        ($seen, $min_clear, $stack, $redundant)
    }

    put_or_append : List(U32), U64, U32 -> List(U32)
    put_or_append = |list, i, x| if i < list.len() { Core.put(list, i, x) } else { list.append(x) }

    abstract_level : U32 -> U32
    abstract_level = |lv| (1.U32).shl_wrap(lv.bitwise_and(31).to_u8_wrap())

    level_of : List(U32), List(U32), U64 -> U32
    level_of = |level, lits, i| level.get((lits.get(i) ?? 0).shr_wrap(1).to_u64()) ?? 0
}

# Recursive minimization removes a literal through a two-reason chain and clears every mark.
expect {
    st = Core.new(5)
    (a1, r2) = Core.alloc(st.arena, [4, 7], Bool.False, 0)
    (arena, r1) = Core.alloc(a1, [2, 5], Bool.False, 0)
    reason = [Core.none, r1, r2, Core.none, Core.none]
    seen = [0, 1, 0, 1, 1]
    (cleared, learnt, _) = Analyze.minimize(arena, [6, 8, 2, 0, 0], [0, 1, 2, 3, 0], [4, 3, 2, 1, 2], reason, seen, [1, 3, 4], [1, 3, 7, 9])
    learnt == [1, 7, 9] and cleared.all(|s| s == 0)
}

# A reason level absent from the learned clause blocks removal and still leaves no stale mark.
expect {
    st = Core.new(5)
    (a1, r2) = Core.alloc(st.arena, [4, 7], Bool.False, 0)
    (arena, r1) = Core.alloc(a1, [2, 5], Bool.False, 0)
    reason = [Core.none, r1, r2, Core.none, Core.none]
    seen = [0, 1, 0, 1, 1]
    (cleared, learnt, _) = Analyze.minimize(arena, [6, 8, 2, 0, 0], [0, 1, 2, 3, 0], [4, 3, 4, 1, 2], reason, seen, [1, 3, 4], [1, 3, 7, 9])
    learnt == [1, 3, 7, 9] and cleared.all(|s| s == 0)
}

# Final analysis resolves an implied contradiction back to both assumption decisions.
expect {
    st = Core.new(2)
    (arena, reason_clause) = Core.alloc(st.arena, [2, 1], Bool.False, 0)
    (v1, l1, r1, t1, n1) = Core.assign(st.value, st.level, st.reason, st.trail, 0, 0, Core.none, 1)
    (value, level, reason, trail, trail_len) = Core.assign(v1, l1, r1, t1, n1, 2, reason_clause, 1)
    (seen, final) = Analyze.final(arena, trail, trail_len, [0, 0], level, reason, st.seen, 2)
    value.len() == 4 and final == [2, 1] and seen.all(|s| s == 0)
}
