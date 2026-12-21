# The CDCL solver: clause input at level 0, the search loop (propagate, analyse, backjump,
# learn), model extraction and DRAT emission. Decision heuristic: EVSIDS with an activity heap
# and full phase saving, with Luby restarts, recursive learned-clause minimisation, LBD tiers,
# learned-clause reduction, watch rebuilds, and compacting arena collection.
#
# `add_all` and `search_loop` are the owner loops: they hold the unpacked state in `var`s and apply
# one list-level step per statement (see the shape rule in Core); `add_clauses` and `solve`
# normalize, unpack, and repack the record around them.

import Core
import Propagate
import Analyze
import Reduce
import Simplify
import Branch
import Drat
import Lrat
import Model
import Dimacs
import Brute

Solver :: [].{
    new : U64, Bool -> Core.State
    new = |num_vars, proof_on| {
        st = Core.new(num_vars)
        { proof, .. } = st
        format = if proof_on { Drat } else { None }
        { ..st, proof: { ..proof, format } }
    }

    new_lrat : U64, U64 -> Core.State
    new_lrat = |num_vars, max_bytes| {
        st = Core.new(num_vars)
        { proof, .. } = st
        {
            ..st,
            proof: {
                ..proof,
                format: BinaryLrat,
                max_bytes,
                unit_id: List.repeat(0, num_vars),
                unit_sign: List.repeat(0, num_vars),
                marks: List.repeat(0, num_vars),
                epoch: 2,
            },
        }
    }

    from_cnf : Dimacs.Cnf, Bool -> Core.State
    from_cnf = |cnf, proof_on| add_clauses(new(cnf.num_vars, proof_on), Lists(cnf.clauses))

    # Clauses to add, in either layout: one list per clause, or one list of literals in which a
    # clause ends at `Core.undef_lit` or at the end of the list.
    Clauses : [Lists(List(List(U32))), Flat(List(U32))]

    # Restores the level-0 input state before another solve or clause addition while retaining the
    # SAT assignment long enough for callers to inspect it.
    to_root : Core.State -> Core.State
    to_root = |st| {
        if st.search.dl == 0 {
            st
        } else {
            old_trail_len = st.search.trail_len
            (value, trail_len, dl, qhead) = Core.cancel_until(st.value, st.trail, old_trail_len, st.trail_lim, st.search.dl, 0)
            (heap, hpos, phase, heap_len) = Branch.backtrack(st.activity, st.heap, st.hpos, st.search.heap_len, st.phase, st.trail, trail_len, old_trail_len)
            { ..st, value, heap, hpos, phase, search: { ..st.search, trail_len, dl, qhead, heap_len } }
        }
    }

    # Adds clauses at decision level 0: duplicates removed, false literals dropped, tautologies
    # and satisfied clauses skipped, units propagated immediately. Once a conflict has been
    # found (`ok = false`) further clauses are ignored.
    add_clauses : Core.State, Clauses -> Core.State
    add_clauses = |input, clauses| {
        st0 = to_root(input)
        { arena, pool, wofs, wlen, wcap, value, level, reason, trail, trail_lim, seen, activity, heap, hpos, phase, search, stats: counters, proof } = st0
        expect search.dl == 0
        (arena1, pool1, wofs1, wlen1, wcap1, value1, level1, reason1, trail1, bytes1, unit_id1, unit_sign1, marks1, deferred1, sc) =
            add_all(
                arena,
                pool,
                wofs,
                wlen,
                wcap,
                value,
                level,
                reason,
                trail,
                proof.bytes,
                proof.unit_id,
                proof.unit_sign,
                proof.marks,
                proof.deferred,
                {
                    trail_len: search.trail_len,
                    qhead: search.qhead,
                    ok: search.ok,
                    propagations: counters.propagations,
                    format: proof.format,
                    traced: proof.traced,
                    max_bytes: proof.max_bytes,
                    overflowed: proof.overflowed,
                    next_cid: proof.next_cid,
                    orig_done: proof.orig_done,
                    epoch: proof.epoch,
                },
                clauses,
            )
        {
            arena: arena1,
            pool: pool1,
            wofs: wofs1,
            wlen: wlen1,
            wcap: wcap1,
            value: value1,
            level: level1,
            reason: reason1,
            trail: trail1,
            trail_lim,
            seen,
            activity,
            heap,
            hpos,
            phase,
            search: { ..search, trail_len: sc.trail_len, qhead: sc.qhead, ok: sc.ok },
            stats: { ..counters, propagations: sc.propagations },
            proof: {
                ..proof,
                bytes: bytes1,
                traced: sc.traced,
                overflowed: sc.overflowed,
                next_cid: sc.next_cid,
                orig_done: sc.orig_done,
                unit_id: unit_id1,
                unit_sign: unit_sign1,
                marks: marks1,
                epoch: sc.epoch,
                deferred: deferred1,
            },
        }
    }

    AddScalars : {
        trail_len : U64,
        qhead : U64,
        ok : Bool,
        propagations : U64,
        format : Lrat.Format,
        traced : U64,
        max_bytes : U64,
        overflowed : Bool,
        next_cid : U32,
        orig_done : Bool,
        epoch : U32,
    }

    add_all : List(U32), List(U32), List(U32), List(U32), List(U32), List(U8), List(U32), List(U32), List(U32), List(U8), List(U32), List(U8), List(U32), List(Lrat.Deferred), AddScalars, Clauses -> (List(U32), List(U32), List(U32), List(U32), List(U32), List(U8), List(U32), List(U32), List(U32), List(U8), List(U32), List(U8), List(U32), List(Lrat.Deferred), AddScalars)
    add_all = |arena, pool, wofs, wlen, wcap, value, level, reason, trail, bytes, unit_id, unit_sign, marks, deferred, sc, clauses| {
        format = sc.format
        drat_on = format == Drat
        lrat_on = format == BinaryLrat
        var $arena = arena
        var $pool = pool
        var $wofs = wofs
        var $wlen = wlen
        var $wcap = wcap
        var $value = value
        var $level = level
        var $reason = reason
        var $trail = trail
        var $trail_len = sc.trail_len
        var $qhead = sc.qhead
        var $ok = sc.ok
        var $props = sc.propagations
        var $bytes = bytes
        var $traced = sc.traced
        var $overflowed = sc.overflowed
        var $next_cid = sc.next_cid
        var $orig_done = sc.orig_done
        var $unit_id = unit_id
        var $unit_sign = unit_sign
        var $marks = marks
        var $epoch = sc.epoch
        var $deferred = deferred
        if lrat_on and $orig_done {
            # Static LRAT requires all original clauses before `solve` flushes deferred events.
            $overflowed = Bool.True
        }
        (lists, flat) = match clauses {
            Lists(given) => (given, [])
            Flat(given) => ([], given)
        }
        var $lists = lists
        var $next = 0
        var $start = 0
        while $next < $lists.len() or $start < flat.len() {
            lits =
                if $next < $lists.len() {
                    # Move the clause out of the outer list before normalization so sorting can
                    # consume it. Outside an optimized build this write costs the length of the
                    # outer list, which the flat layout does not pay.
                    removed = $lists.replace($next, []) ?? { list: $lists, prev: [] }
                    $lists = removed.list
                    $next = $next + 1
                    removed.prev
                } else {
                    var $end = $start
                    while (flat.get($end) ?? Core.undef_lit) != Core.undef_lit {
                        $end = $end + 1
                    }
                    clause = flat.sublist({ start: $start, len: $end - $start })
                    $start = $end + 1
                    clause
                }
            # In BinaryLrat mode every original clause consumes a contiguous 1-based ID slot even
            # after `$ok` becomes false, so deferred refs match `1..num_orig`.
            var $orig_cid = 0.U32
            if lrat_on and !$orig_done {
                if $next_cid >= Lrat.max_cid {
                    $overflowed = Bool.True
                } else {
                    $orig_cid = $next_cid
                    $next_cid = $next_cid + 1
                }
            }
            if $ok {
                if lrat_on {
                    match classify_lrat($value, lits) {
                        Skip => {}
                        Empty(falsified) => {
                            $ok = Bool.False
                            if !$overflowed {
                                if $deferred.len() >= Lrat.max_cid.to_u64() {
                                    $overflowed = Bool.True
                                } else if falsified.is_empty() {
                                    $deferred = $deferred.append(EmptyOrig($orig_cid))
                                } else if falsified.len() == 1 and lits.len() == 1 {
                                    u = falsified.get(0) ?? 0
                                    uid = $unit_id.get(u.shr_wrap(1).to_u64()) ?? 0
                                    expect uid != 0
                                    $deferred = $deferred.append(UnitClash(uid, $orig_cid))
                                } else {
                                    (raw_hints, marks1, epoch1) = Lrat.dedup_l0($unit_id, $marks, $epoch, falsified)
                                    $marks = marks1
                                    $epoch = epoch1
                                    $deferred = $deferred.append(ClauseConflict($orig_cid, raw_hints))
                                }
                            }
                        }
                        Unit(unit, falsified) => {
                            uv = unit.shr_wrap(1).to_u64()
                            usign = unit.bitwise_and(1).to_u8_wrap()
                            if !$overflowed {
                                if falsified.is_empty() {
                                    $unit_id = Lrat.set_u32($unit_id, uv, $orig_cid)
                                    $unit_sign = Lrat.set_u8($unit_sign, uv, usign)
                                } else if $deferred.len() >= Lrat.max_cid.to_u64() {
                                    $overflowed = Bool.True
                                } else {
                                    (raw_hints, marks1, epoch1) = Lrat.dedup_l0($unit_id, $marks, $epoch, falsified)
                                    $marks = marks1
                                    $epoch = epoch1
                                    k = $deferred.len().to_u32_wrap()
                                    $deferred = $deferred.append(UnitProp(unit, $orig_cid, raw_hints))
                                    $unit_id = Lrat.set_u32($unit_id, uv, Lrat.pending_bit.bitwise_or(k))
                                    $unit_sign = Lrat.set_u8($unit_sign, uv, usign)
                                }
                            }
                            old_trail_len = $trail_len
                            (va, le, re, tr, tl) = Core.assign($value, $level, $reason, $trail, $trail_len, unit, Core.none, 0)
                            (a, p, wo, wl, wc, va1, le1, re1, tr1, tl1, q, props, confl) = Propagate.propagate($arena, $pool, $wofs, $wlen, $wcap, va, le, re, tr, tl, $qhead, 0, $props)
                            $arena = a
                            $pool = p
                            $wofs = wo
                            $wlen = wl
                            $wcap = wc
                            $value = va1
                            $level = le1
                            $reason = re1
                            $trail = tr1
                            $trail_len = tl1
                            $qhead = q
                            $props = props
                            if !$overflowed {
                                var $ti = old_trail_len + 1
                                while $ti < $trail_len and !$overflowed {
                                    if $deferred.len() >= Lrat.max_cid.to_u64() {
                                        $overflowed = Bool.True
                                    } else {
                                        w = $trail.get($ti) ?? 0
                                        wv = w.shr_wrap(1).to_u64()
                                        r = $reason.get(wv) ?? Core.none
                                        expect r != Core.none
                                        rcid = Core.clause_cid($arena, r)
                                        expect rcid != 0
                                        (raw_hints, marks1, epoch1) = Lrat.dedup_l0_clause($unit_id, $marks, $epoch, $arena, r, w)
                                        $marks = marks1
                                        $epoch = epoch1
                                        k = $deferred.len().to_u32_wrap()
                                        $deferred = $deferred.append(UnitProp(w, rcid, raw_hints))
                                        $unit_id = Lrat.set_u32($unit_id, wv, Lrat.pending_bit.bitwise_or(k))
                                        $unit_sign = Lrat.set_u8($unit_sign, wv, w.bitwise_and(1).to_u8_wrap())
                                    }
                                    $ti = $ti + 1
                                }
                            }
                            $traced = $trail_len
                            if confl != Core.none {
                                $ok = Bool.False
                                if !$overflowed {
                                    if $deferred.len() >= Lrat.max_cid.to_u64() {
                                        $overflowed = Bool.True
                                    } else {
                                        ccid = Core.clause_cid($arena, confl)
                                        expect ccid != 0
                                        (raw_hints, marks1, epoch1) = Lrat.dedup_l0_clause($unit_id, $marks, $epoch, $arena, confl, Core.undef_lit)
                                        $marks = marks1
                                        $epoch = epoch1
                                        $deferred = $deferred.append(ClauseConflict(ccid, raw_hints))
                                    }
                                }
                            }
                        }
                        Clause(kept) => {
                            (a, p, wo, wl, wc, _) = Core.learn_with_cid($arena, $pool, $wofs, $wlen, $wcap, kept, Bool.False, 0, $orig_cid)
                            $arena = a
                            $pool = p
                            $wofs = wo
                            $wlen = wl
                            $wcap = wc
                        }
                    }
                } else {
                    match simplify($value, lits) {
                        Skip => {}
                        Keep(kept) => {
                            if drat_on and kept.len() != lits.len() and !kept.is_empty() {
                                added = Drat.add_clause($bytes, kept)
                                $bytes = Drat.delete_clause(added, lits)
                            }
                            match kept {
                                [] => {
                                    $ok = Bool.False
                                    if drat_on {
                                        $bytes = Drat.add_empty($bytes)
                                    }
                                }
                                [unit] => {
                                    (va, le, re, tr, tl) = Core.assign($value, $level, $reason, $trail, $trail_len, unit, Core.none, 0)
                                    (a, p, wo, wl, wc, va1, le1, re1, tr1, tl1, q, props, confl) = Propagate.propagate($arena, $pool, $wofs, $wlen, $wcap, va, le, re, tr, tl, $qhead, 0, $props)
                                    $arena = a
                                    $pool = p
                                    $wofs = wo
                                    $wlen = wl
                                    $wcap = wc
                                    $value = va1
                                    $level = le1
                                    $reason = re1
                                    $trail = tr1
                                    $trail_len = tl1
                                    $qhead = q
                                    $props = props
                                    if drat_on {
                                        (bytes2, traced) = trace_units($bytes, $trail, $trail_len, $traced)
                                        $bytes = bytes2
                                        $traced = traced
                                    }
                                    if confl != Core.none {
                                        $ok = Bool.False
                                        if drat_on {
                                            $bytes = Drat.add_empty($bytes)
                                        }
                                    }
                                }
                                _ => {
                                    (a, p, wo, wl, wc, _) = Core.learn($arena, $pool, $wofs, $wlen, $wcap, kept, Bool.False, 0)
                                    $arena = a
                                    $pool = p
                                    $wofs = wo
                                    $wlen = wl
                                    $wcap = wc
                                }
                            }
                        }
                    }
                }
            }
        }
        ($arena, $pool, $wofs, $wlen, $wcap, $value, $level, $reason, $trail, $bytes, $unit_id, $unit_sign, $marks, $deferred, { trail_len: $trail_len, qhead: $qhead, ok: $ok, propagations: $props, format, traced: $traced, max_bytes: sc.max_bytes, overflowed: $overflowed, next_cid: $next_cid, orig_done: $orig_done, epoch: $epoch })
    }

    # Classifies an original clause at level 0 for Binary LRAT ingestion without dropping false
    # literals from clauses of size >= 2, preserving `cid` for later `Simplify.simplify` trimming.
    classify_lrat : List(U8), List(U32) -> [Skip, Empty(List(U32)), Unit(U32, List(U32)), Clause(List(U32))]
    classify_lrat = |value, lits| {
        sorted = lits.sort()
        var $unassigned = []
        var $falsified = []
        var $prev = Core.undef_lit
        for q in sorted {
            val = value.get(q.to_u64()) ?? 0
            if q == $prev.bitwise_xor(1) or val == Model.true_val {
                return Skip
            }
            if q != $prev {
                if val == Model.unassigned {
                    $unassigned = $unassigned.append(q)
                } else {
                    $falsified = $falsified.append(q)
                }
            }
            $prev = q
        }
        match $unassigned {
            [] => Empty($falsified)
            [u] => Unit(u, $falsified)
            _ => Clause($unassigned.concat($falsified))
        }
    }

    # The clause as it stands at level 0: sorted, without duplicates and false literals;
    # `Skip` when it is tautological or already satisfied.
    simplify : List(U8), List(U32) -> [Skip, Keep(List(U32))]
    simplify = |value, lits| {
        sorted = lits.sort()
        var $kept = []
        var $prev = Core.undef_lit
        for q in sorted {
            val = value.get(q.to_u64()) ?? 0
            if q == $prev.bitwise_xor(1) or val == Model.true_val {
                return Skip
            }
            if q != $prev and val == Model.unassigned {
                $kept = $kept.append(q)
            }
            $prev = q
        }
        Keep($kept)
    }

    # Every level-0 trail literal from `traced` on becomes a unit lemma.
    trace_units : List(U8), List(U32), U64, U64 -> (List(U8), U64)
    trace_units = |bytes, trail, trail_len, traced| {
        var $bytes = bytes
        var $i = traced
        while $i < trail_len {
            $bytes = Drat.add_clause($bytes, [trail.get($i) ?? 0])
            $i = $i + 1
        }
        ($bytes, trail_len)
    }

    # Emits Binary LRAT unit clauses for newly propagated level-0 trail literals from `traced` on.
    # Learnt units and original units already carry a non-zero `unit_id[v]` and are skipped.
    trace_lrat_units : List(U8), U64, Bool, U32, List(U32), List(U8), List(U32), U32, List(U32), List(U32), List(U32), U64, U64 -> (List(U8), Bool, U32, List(U32), List(U8), List(U32), U32, U64)
    trace_lrat_units = |bytes, max_bytes, overflowed, next_cid, unit_id, unit_sign, marks, epoch, arena, reason, trail, trail_len, traced| {
        if overflowed {
            return (bytes, Bool.True, next_cid, unit_id, unit_sign, marks, epoch, trail_len)
        }
        var $bytes = bytes
        var $overflowed = overflowed
        var $next_cid = next_cid
        var $unit_id = unit_id
        var $unit_sign = unit_sign
        var $marks = marks
        var $epoch = epoch
        var $i = traced
        while $i < trail_len and !$overflowed {
            lit = trail.get($i) ?? 0
            v = lit.shr_wrap(1).to_u64()
            if ($unit_id.get(v) ?? 0) == 0 {
                r = reason.get(v) ?? Core.none
                expect r != Core.none
                rcid = Core.clause_cid(arena, r)
                expect rcid != 0
                (raw_hints, marks1, epoch1) = Lrat.dedup_l0_clause($unit_id, $marks, $epoch, arena, r, lit)
                $marks = marks1
                $epoch = epoch1
                uid = $next_cid
                (b, ov) = Lrat.emit_add($bytes, max_bytes, $overflowed, uid, [lit], raw_hints.append(rcid))
                $bytes = b
                $overflowed = ov
                if !ov {
                    $next_cid = $next_cid + 1
                    $unit_id = Lrat.set_u32($unit_id, v, uid)
                    $unit_sign = Lrat.set_u8($unit_sign, v, lit.bitwise_and(1).to_u8_wrap())
                }
            }
            $i = $i + 1
        }
        ($bytes, $overflowed, $next_cid, $unit_id, $unit_sign, $marks, $epoch, trail_len)
    }

    no_limit : U64
    no_limit = U64.highest

    # The answer of a search that ran under `no_limit`.
    answered : [Sat, Unsat, Unknown] -> [Sat, Unsat]
    answered = |status| match status {
        Sat => Sat
        Unsat => Unsat
        Unknown => crash "rocsat: a search without a conflict limit stopped unanswered"
    }

    # Searches under `assumptions`, branching on the `prefer` literals, in order, before any other
    # variable. The call stops at its `max_conflicts`-th conflict: `Unknown` then, unless that
    # conflict refuted the clauses, with the state at level 0 and everything it learned kept.
    # Returns the final conflict and what this call added to the counters as well.
    solve : Core.State, List(U32), List(U32), U64 -> (Core.State, [Sat, Unsat, Unknown], List(U32), Core.Stats)
    solve = |input, assumptions, prefer, max_conflicts| {
        rooted = to_root(input)
        { arena, pool, wofs, wlen, wcap, value, level, reason, trail, trail_lim: old_trail_lim, seen, activity, heap, hpos, phase, search, stats: counters, proof } = rooted
        (bytes0, overflowed0, next_cid0, unit_id0, orig_done0, deferred0) =
            if proof.format == BinaryLrat and !proof.orig_done {
                (b, ov, nc, uid) = Lrat.flush_deferred(proof.bytes, proof.max_bytes, proof.overflowed, proof.next_cid, proof.unit_id, proof.deferred)
                (b, ov, nc, uid, Bool.True, [])
            } else {
                (proof.bytes, proof.overflowed, proof.next_cid, proof.unit_id, proof.orig_done, proof.deferred)
            }
        levels = assumptions.concat(prefer)
        needed_levels = level.len() + levels.len()
        trail_lim = if old_trail_lim.len() < needed_levels { old_trail_lim.concat(List.repeat(0, needed_levels - old_trail_lim.len())) } else { old_trail_lim }
        (arena1, pool1, wofs1, wlen1, wcap1, value1, level1, reason1, trail1, trail_lim1, seen1, activity1, heap1, hpos1, phase1, bytes1, unit_id1, unit_sign1, marks1, sc, status, final) =
            search_loop(
                arena,
                pool,
                wofs,
                wlen,
                wcap,
                value,
                level,
                reason,
                trail,
                trail_lim,
                seen,
                activity,
                heap,
                hpos,
                phase,
                bytes0,
                unit_id0,
                proof.unit_sign,
                proof.marks,
                {
                    trail_len: search.trail_len,
                    dl: search.dl,
                    qhead: search.qhead,
                    heap_len: search.heap_len,
                    var_inc: search.var_inc,
                    simplified: search.simplified,
                    ok: search.ok,
                    conflicts: counters.conflicts,
                    decisions: counters.decisions,
                    propagations: counters.propagations,
                    restarts: counters.restarts,
                    reductions: counters.reductions,
                    collections: counters.collections,
                    simplifications: counters.simplifications,
                    simplified_clauses: counters.simplified_clauses,
                    simplified_literals: counters.simplified_literals,
                    deleted_clauses: counters.deleted_clauses,
                    learnt_literals_before: counters.learnt_literals_before,
                    learnt_literals_after: counters.learnt_literals_after,
                    format: proof.format,
                    traced: proof.traced,
                    max_bytes: proof.max_bytes,
                    overflowed: overflowed0,
                    next_cid: next_cid0,
                    epoch: proof.epoch,
                },
                levels,
                assumptions.len(),
                counters.conflicts.plus_saturated(max_conflicts),
            )
        st = {
            arena: arena1,
            pool: pool1,
            wofs: wofs1,
            wlen: wlen1,
            wcap: wcap1,
            value: value1,
            level: level1,
            reason: reason1,
            trail: trail1,
            trail_lim: trail_lim1,
            seen: seen1,
            activity: activity1,
            heap: heap1,
            hpos: hpos1,
            phase: phase1,
            search: { trail_len: sc.trail_len, dl: sc.dl, qhead: sc.qhead, heap_len: sc.heap_len, var_inc: sc.var_inc, simplified: sc.simplified, ok: sc.ok },
            stats: { conflicts: sc.conflicts, decisions: sc.decisions, propagations: sc.propagations, restarts: sc.restarts, reductions: sc.reductions, collections: sc.collections, simplifications: sc.simplifications, simplified_clauses: sc.simplified_clauses, simplified_literals: sc.simplified_literals, deleted_clauses: sc.deleted_clauses, learnt_literals_before: sc.learnt_literals_before, learnt_literals_after: sc.learnt_literals_after },
            proof: {
                ..proof,
                bytes: bytes1,
                traced: sc.traced,
                overflowed: sc.overflowed,
                next_cid: sc.next_cid,
                orig_done: orig_done0,
                unit_id: unit_id1,
                unit_sign: unit_sign1,
                marks: marks1,
                epoch: sc.epoch,
                deferred: deferred0,
            },
        }
        spent = { conflicts: sc.conflicts - counters.conflicts, decisions: sc.decisions - counters.decisions, propagations: sc.propagations - counters.propagations, restarts: sc.restarts - counters.restarts, reductions: sc.reductions - counters.reductions, collections: sc.collections - counters.collections, simplifications: sc.simplifications - counters.simplifications, simplified_clauses: sc.simplified_clauses - counters.simplified_clauses, simplified_literals: sc.simplified_literals - counters.simplified_literals, deleted_clauses: sc.deleted_clauses - counters.deleted_clauses, learnt_literals_before: sc.learnt_literals_before - counters.learnt_literals_before, learnt_literals_after: sc.learnt_literals_after - counters.learnt_literals_after }
        (st, status, final, spent)
    }

    SearchScalars : {
        trail_len : U64,
        dl : U64,
        qhead : U64,
        heap_len : U64,
        var_inc : F64,
        simplified : U64,
        ok : Bool,
        conflicts : U64,
        decisions : U64,
        propagations : U64,
        restarts : U64,
        reductions : U64,
        collections : U64,
        simplifications : U64,
        simplified_clauses : U64,
        simplified_literals : U64,
        deleted_clauses : U64,
        learnt_literals_before : U64,
        learnt_literals_after : U64,
        format : Lrat.Format,
        traced : U64,
        max_bytes : U64,
        overflowed : Bool,
        next_cid : U32,
        epoch : U32,
    }

    restart_first : U64
    restart_first = 1000

    # The CDCL loop on the unpacked state. `levels[i]` owns decision level `i + 1`: the first `hard`
    # are assumptions, whose falsity ends the search, and the rest are preferences, which are
    # skipped when already assigned. The conflict limit `stop_at` is an absolute conflict count,
    # tested before every propagation: the loop ends right after the conflict that reaches it has
    # been learned from, and the search then returns to the root as a restart does.
    search_loop : List(U32), List(U32), List(U32), List(U32), List(U32), List(U8), List(U32), List(U32), List(U32), List(U32), List(U8), List(F64), List(U32), List(U32), List(U8), List(U8), List(U32), List(U8), List(U32), SearchScalars, List(U32), U64, U64 -> (List(U32), List(U32), List(U32), List(U32), List(U32), List(U8), List(U32), List(U32), List(U32), List(U32), List(U8), List(F64), List(U32), List(U32), List(U8), List(U8), List(U32), List(U8), List(U32), SearchScalars, [Sat, Unsat, Unknown], List(U32))
    search_loop = |arena, pool, wofs, wlen, wcap, value, level, reason, trail, trail_lim, seen, activity, heap, hpos, phase, bytes, unit_id, unit_sign, marks, sc, levels, hard, stop_at| {
        num_vars = level.len()
        format = sc.format
        drat_on = format == Drat
        lrat_on = format == BinaryLrat
        max_bytes = sc.max_bytes
        var $arena = arena
        var $pool = pool
        var $wofs = wofs
        var $wlen = wlen
        var $wcap = wcap
        var $value = value
        var $level = level
        var $reason = reason
        var $trail = trail
        var $trail_len = sc.trail_len
        var $trail_lim = trail_lim
        var $dl = sc.dl
        var $seen = seen
        var $activity = activity
        var $heap = heap
        var $hpos = hpos
        var $phase = phase
        var $heap_len = sc.heap_len
        var $var_inc = sc.var_inc
        var $simplified = sc.simplified
        var $qhead = sc.qhead
        var $ok = sc.ok
        var $conflicts = sc.conflicts
        var $decisions = sc.decisions
        var $props = sc.propagations
        var $restarts = sc.restarts
        var $reductions = sc.reductions
        var $collections = sc.collections
        var $simplifications = sc.simplifications
        var $simplified_clauses = sc.simplified_clauses
        var $simplified_literals = sc.simplified_literals
        var $deleted_clauses = sc.deleted_clauses
        var $live_learnts = Reduce.counts(arena).learnt
        var $next_reduce = (($conflicts / 2000) + 1) * 2000
        var $learnt_literals_before = sc.learnt_literals_before
        var $learnt_literals_after = sc.learnt_literals_after
        var $restart_conflicts = 0
        var $restart_limit = restart_first * luby(2, sc.restarts)
        var $bytes = bytes
        var $traced = sc.traced
        var $overflowed = sc.overflowed
        var $next_cid = sc.next_cid
        var $unit_id = unit_id
        var $unit_sign = unit_sign
        var $marks = marks
        var $epoch = sc.epoch
        var $final = []
        var $status = if sc.ok { Unknown } else { Unsat }
        while $status == Unknown and $conflicts < stop_at {
            dl = $dl.to_u32_wrap()
            (a, p, wo, wl, wc, va, le, re, tr, tl, q, props, confl) = Propagate.propagate($arena, $pool, $wofs, $wlen, $wcap, $value, $level, $reason, $trail, $trail_len, $qhead, dl, $props)
            $arena = a
            $pool = p
            $wofs = wo
            $wlen = wl
            $wcap = wc
            $value = va
            $level = le
            $reason = re
            $trail = tr
            $trail_len = tl
            $qhead = q
            $props = props
            if confl != Core.none {
                $conflicts = $conflicts + 1
                $restart_conflicts = $restart_conflicts + 1
                if $dl == 0 {
                    $ok = Bool.False
                    if drat_on {
                        $bytes = Drat.add_empty($bytes)
                    } else if lrat_on and !$overflowed {
                        (b0, ov0, nc0, uid0, us0, m0, ep0, trc0) = trace_lrat_units($bytes, max_bytes, $overflowed, $next_cid, $unit_id, $unit_sign, $marks, $epoch, $arena, $reason, $trail, $trail_len, $traced)
                        $bytes = b0
                        $overflowed = ov0
                        $next_cid = nc0
                        $unit_id = uid0
                        $unit_sign = us0
                        $marks = m0
                        $epoch = ep0
                        $traced = trc0
                        if !$overflowed {
                            ccid = Core.clause_cid($arena, confl)
                            expect ccid != 0
                            (raw_hints, m1, ep1) = Lrat.dedup_l0_clause($unit_id, $marks, $epoch, $arena, confl, Core.undef_lit)
                            $marks = m1
                            $epoch = ep1
                            (b1, ov1) = Lrat.emit_add($bytes, max_bytes, $overflowed, $next_cid, [], raw_hints.append(ccid))
                            $bytes = b1
                            $overflowed = ov1
                            if !ov1 { $next_cid = $next_cid + 1 }
                        }
                    }
                    $status = Unsat
                } else {
                    (seen1, learnt, bt, touched, used_clauses, before, glue, marks1, epoch1, hints) =
                        Analyze.analyze_with_lrat($arena, $trail, $trail_len, $trail_lim, $level, $reason, $seen, dl, confl, lrat_on and !$overflowed, $unit_id, $marks, $epoch)
                    $seen = seen1
                    $marks = marks1
                    $epoch = epoch1
                    $arena = Core.mark_used_all($arena, used_clauses)
                    $learnt_literals_before = $learnt_literals_before + before
                    $learnt_literals_after = $learnt_literals_after + learnt.len()
                    (activity2, heap2, hpos2, var_inc2) = Branch.bump_all($activity, $heap, $hpos, $heap_len, touched, $var_inc)
                    $activity = activity2
                    $heap = heap2
                    $hpos = hpos2
                    $var_inc = var_inc2
                    old_trail_len = $trail_len
                    (va2, tl2, dl2, q2) = Core.cancel_until($value, $trail, $trail_len, $trail_lim, $dl, bt.to_u64())
                    (heap3, hpos3, phase3, heap_len3) = Branch.backtrack($activity, $heap, $hpos, $heap_len, $phase, $trail, tl2, old_trail_len)
                    $value = va2
                    $trail_len = tl2
                    $dl = dl2
                    $qhead = q2
                    $heap = heap3
                    $hpos = hpos3
                    $phase = phase3
                    $heap_len = heap_len3
                    var $learnt_cid = 0.U32
                    if drat_on {
                        $bytes = Drat.add_clause($bytes, learnt)
                    } else if lrat_on and !$overflowed {
                        cid = $next_cid
                        (b, ov) = Lrat.emit_add($bytes, max_bytes, $overflowed, cid, learnt, hints)
                        $bytes = b
                        $overflowed = ov
                        if !ov {
                            $next_cid = $next_cid + 1
                            $learnt_cid = cid
                        }
                    }
                    asserting = learnt.get(0) ?? 0
                    if learnt.len() == 1 {
                        if lrat_on and !$overflowed {
                            av = asserting.shr_wrap(1).to_u64()
                            $unit_id = Lrat.set_u32($unit_id, av, $learnt_cid)
                            $unit_sign = Lrat.set_u8($unit_sign, av, asserting.bitwise_and(1).to_u8_wrap())
                        }
                        (va3, le3, re3, tr3, tl3) = Core.assign($value, $level, $reason, $trail, $trail_len, asserting, Core.none, 0)
                        $value = va3
                        $level = le3
                        $reason = re3
                        $trail = tr3
                        $trail_len = tl3
                    } else {
                        (a4, p4, wo4, wl4, wc4, cref) = Core.learn_with_cid($arena, $pool, $wofs, $wlen, $wcap, learnt, Bool.True, glue, $learnt_cid)
                        $arena = a4
                        $pool = p4
                        $wofs = wo4
                        $wlen = wl4
                        $wcap = wc4
                        $live_learnts = $live_learnts + 1
                        (va3, le3, re3, tr3, tl3) = Core.assign($value, $level, $reason, $trail, $trail_len, asserting, cref, bt)
                        $value = va3
                        $level = le3
                        $reason = re3
                        $trail = tr3
                        $trail_len = tl3
                    }
                }
            } else {
                if $restart_conflicts >= $restart_limit {
                    old_trail_len = $trail_len
                    (va2, tl2, dl2, q2) = Core.cancel_until($value, $trail, $trail_len, $trail_lim, $dl, 0)
                    (heap3, hpos3, phase3, heap_len3) = Branch.backtrack($activity, $heap, $hpos, $heap_len, $phase, $trail, tl2, old_trail_len)
                    $value = va2
                    $trail_len = tl2
                    $dl = dl2
                    $qhead = q2
                    $heap = heap3
                    $hpos = hpos3
                    $phase = phase3
                    $heap_len = heap_len3
                    $restarts = $restarts + 1
                    $restart_conflicts = 0
                    $restart_limit = restart_first * luby(2, $restarts)
                    expect Branch.consistent($activity, $heap, $hpos, $heap_len)
                } else {
                    if $dl == 0 {
                        if drat_on {
                            (bytes2, traced) = trace_units($bytes, $trail, $trail_len, $traced)
                            $bytes = bytes2
                            $traced = traced
                        } else if lrat_on {
                            (b2, ov2, nc2, uid2, us2, m2, ep2, trc2) = trace_lrat_units($bytes, max_bytes, $overflowed, $next_cid, $unit_id, $unit_sign, $marks, $epoch, $arena, $reason, $trail, $trail_len, $traced)
                            $bytes = b2
                            $overflowed = ov2
                            $next_cid = nc2
                            $unit_id = uid2
                            $unit_sign = us2
                            $marks = m2
                            $epoch = ep2
                            $traced = trc2
                        }
                    }
                    due_simplify = $dl == 0 and $trail_len > $simplified
                    (a5, p5, wo5, wl5, wc5, reason5, bytes5, ov5, nc5, m5, ep5, removed, trimmed, live5, simplified5) = Simplify.maybe($arena, $pool, $wofs, $wlen, $wcap, $value, $reason, $trail, $trail_len, $bytes, format, max_bytes, $overflowed, $next_cid, $unit_id, $marks, $epoch, due_simplify, $live_learnts)
                    $arena = a5
                    $pool = p5
                    $wofs = wo5
                    $wlen = wl5
                    $wcap = wc5
                    $reason = reason5
                    $bytes = bytes5
                    $overflowed = ov5
                    $next_cid = nc5
                    $marks = m5
                    $epoch = ep5
                    $live_learnts = live5
                    if due_simplify {
                        $simplified = $trail_len
                        $simplifications = $simplifications + simplified5
                        $simplified_clauses = $simplified_clauses + removed
                        $simplified_literals = $simplified_literals + trimmed
                    }
                    due_reduce = $conflicts >= $next_reduce
                    (a6, p6, wo6, wl6, wc6, reason6, bytes6, ov6, deleted, live6, collected) = Reduce.maybe($arena, $pool, $wofs, $wlen, $wcap, $value, $reason, $bytes, format, max_bytes, $overflowed, due_reduce, $live_learnts)
                    $arena = a6
                    $pool = p6
                    $wofs = wo6
                    $wlen = wl6
                    $wcap = wc6
                    $reason = reason6
                    $bytes = bytes6
                    $overflowed = ov6
                    $live_learnts = live6
                    if due_reduce {
                        $reductions = $reductions + 1
                        $collections = $collections + collected
                        $deleted_clauses = $deleted_clauses + deleted
                        $next_reduce = $next_reduce + 2000
                    }
                    var $decided = Bool.False
                    while $dl < levels.len() and !$decided and $status == Unknown {
                        lit = levels.get($dl) ?? 0
                        val = $value.get(lit.to_u64()) ?? Model.unassigned
                        if val == Model.false_val and $dl < hard {
                            (seen7, final7) = Analyze.final($arena, $trail, $trail_len, $trail_lim, $level, $reason, $seen, lit.bitwise_xor(1))
                            $seen = seen7
                            $final = final7
                            $status = Unsat
                        } else {
                            $trail_lim = Core.put($trail_lim, $dl, $trail_len.to_u32_wrap())
                            $dl = $dl + 1
                            if val == Model.unassigned {
                                $decisions = $decisions + 1
                                (va7, le7, re7, tr7, tl7) = Core.assign($value, $level, $reason, $trail, $trail_len, lit, Core.none, $dl.to_u32_wrap())
                                $value = va7
                                $level = le7
                                $reason = re7
                                $trail = tr7
                                $trail_len = tl7
                                $decided = Bool.True
                            }
                        }
                    }
                    if $status == Unknown and !$decided {
                        (heap3, hpos3, heap_len3, v) = Branch.pick($activity, $heap, $hpos, $heap_len, $value, num_vars)
                        $heap = heap3
                        $hpos = hpos3
                        $heap_len = heap_len3
                        if v < num_vars {
                            $trail_lim = Core.put($trail_lim, $dl, $trail_len.to_u32_wrap())
                            $dl = $dl + 1
                            $decisions = $decisions + 1
                            sign = ($phase.get(v) ?? 1).to_u64()
                            (va3, le3, re3, tr3, tl3) = Core.assign($value, $level, $reason, $trail, $trail_len, (2 * v + sign).to_u32_wrap(), Core.none, $dl.to_u32_wrap())
                            $value = va3
                            $level = le3
                            $reason = re3
                            $trail = tr3
                            $trail_len = tl3
                        } else {
                            $status = Sat
                        }
                    }
                }
            }
        }
        if $status == Unknown and $dl > 0 {
            old_trail_len = $trail_len
            (va2, tl2, dl2, q2) = Core.cancel_until($value, $trail, $trail_len, $trail_lim, $dl, 0)
            (heap3, hpos3, phase3, heap_len3) = Branch.backtrack($activity, $heap, $hpos, $heap_len, $phase, $trail, tl2, old_trail_len)
            $value = va2
            $trail_len = tl2
            $dl = dl2
            $qhead = q2
            $heap = heap3
            $hpos = hpos3
            $phase = phase3
            $heap_len = heap_len3
        }
        scalars = { trail_len: $trail_len, dl: $dl, qhead: $qhead, heap_len: $heap_len, var_inc: $var_inc, simplified: $simplified, ok: $ok, conflicts: $conflicts, decisions: $decisions, propagations: $props, restarts: $restarts, reductions: $reductions, collections: $collections, simplifications: $simplifications, simplified_clauses: $simplified_clauses, simplified_literals: $simplified_literals, deleted_clauses: $deleted_clauses, learnt_literals_before: $learnt_literals_before, learnt_literals_after: $learnt_literals_after, format, traced: $traced, max_bytes, overflowed: $overflowed, next_cid: $next_cid, epoch: $epoch }
        ($arena, $pool, $wofs, $wlen, $wcap, $value, $level, $reason, $trail, $trail_lim, $seen, $activity, $heap, $hpos, $phase, $bytes, $unit_id, $unit_sign, $marks, scalars, $status, $final)
    }

    # `1,1,2,1,1,2,4,...` for `y = 2`.
    luby : U64, U64 -> U64
    luby = |y, x0| {
        var $size = 1
        var $seq = 0
        while $size < x0 + 1 {
            $seq = $seq + 1
            $size = 2 * $size + 1
        }
        var $x = x0
        while $size - 1 != $x {
            $size = ($size - 1) / 2
            $seq = $seq - 1
            $x = $x % $size
        }
        var $result = 1
        var $i = 0
        while $i < $seq {
            $result = $result * y
            $i = $i + 1
        }
        $result
    }

    # The assignment after a `Sat` result: every variable is assigned.
    model : Core.State -> Model.Assignment
    model = |st| {
        num_vars = st.level.len()
        var $assign = List.with_capacity(num_vars)
        var $v = 0
        while $v < num_vars {
            $assign = $assign.append(st.value.get(2 * $v) ?? Model.unassigned)
            $v = $v + 1
        }
        $assign
    }

    stats : Core.State -> Str
    stats = |st| {
        db = Reduce.counts(st.arena)
        "c conflicts=${st.stats.conflicts.to_str()} decisions=${st.stats.decisions.to_str()} propagations=${st.stats.propagations.to_str()} restarts=${st.stats.restarts.to_str()} reductions=${st.stats.reductions.to_str()} collections=${st.stats.collections.to_str()} simplifications=${st.stats.simplifications.to_str()} simplified=${st.stats.simplified_clauses.to_str()}/${st.stats.simplified_literals.to_str()} deleted=${st.stats.deleted_clauses.to_str()} learnt_literals=${st.stats.learnt_literals_after.to_str()}/${st.stats.learnt_literals_before.to_str()} arena=${st.arena.len().to_str()}/${db.live_words.to_str()}"
    }

    solve_cnf : Dimacs.Cnf -> [Sat(Model.Assignment), Unsat]
    solve_cnf = |cnf| {
        (st, r, _, _) = solve(from_cnf(cnf, Bool.False), [], [], no_limit)
        match answered(r) {
            Sat => Sat(model(st))
            Unsat => Unsat
        }
    }

    # The assigned prefix of the trail (tests and diagnostics).
    trail_of : Core.State -> List(U32)
    trail_of = |st| st.trail.take_first(st.search.trail_len)
}

# Units and level-0 propagation through add_clauses.
expect {
    st = Solver.from_cnf({ num_vars: 3, clauses: [[0], [1, 2], [3, 4]] }, Bool.False)
    st.search.ok and Solver.trail_of(st) == [0, 2, 4] and st.arena.len() == 1
}

# Duplicate literals, tautology, satisfied clause, falsified literals dropped.
expect {
    st = Solver.from_cnf({ num_vars: 3, clauses: [[0], [2, 3, 4], [1, 2, 2, 4], [1, 4], [4, 4]] }, Bool.False)
    st.search.ok and Solver.trail_of(st) == [0, 4] and st.arena.len() == 1 + 5 and (st.arena.get(1) ?? 0) == 2
}

# Level-0 conflict via units and via propagation.
expect {
    a = Solver.from_cnf({ num_vars: 1, clauses: [[0], [1]] }, Bool.False)
    b = Solver.from_cnf({ num_vars: 2, clauses: [[0, 2], [0, 3], [1]] }, Bool.False)
    c = Solver.from_cnf({ num_vars: 1, clauses: [[]] }, Bool.False)
    !a.search.ok and !b.search.ok and !c.search.ok
}

# A chain of implications propagates fully after one decision, and again after backtracking.
expect {
    st = Solver.from_cnf({ num_vars: 5, clauses: [[1, 2], [3, 4], [5, 6], [7, 8]] }, Bool.False)
    (v1, l1, r1, t1, n1) = Core.assign(st.value, st.level, st.reason, st.trail, 0, 0, Core.none, 1)
    (a2, p2, wo2, wl2, wc2, v2, l2, r2, t2, n2, q2, _, confl) = Propagate.propagate(st.arena, st.pool, st.wofs, st.wlen, st.wcap, v1, l1, r1, t1, n1, 0, 1, 0)
    (v3, n3, dl3, q3) = Core.cancel_until(v2, t2, n2, [0, 0, 0, 0, 0], 1, 0)
    (v4, l4, r4, t4, n4) = Core.assign(v3, l2, r2, t2, n3, 0, Core.none, 1)
    (_, _, _, _, _, _, _, _, t5, n5, _, _, confl5) = Propagate.propagate(a2, p2, wo2, wl2, wc2, v4, l4, r4, t4, n4, q3, 1, 0)
    confl == Core.none and t2.take_first(n2) == [0, 2, 4, 6, 8] and n3 == 0 and dl3 == 0 and q2 == 5 and confl5 == Core.none and t5.take_first(n5) == t2.take_first(n2)
}

# Watch relocation under propagation: many clauses watching one literal, all forced at once.
expect {
    clauses = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10].map(|i| [1, 2 * i])
    st = Solver.from_cnf({ num_vars: 11, clauses }, Bool.False)
    (v1, l1, r1, t1, n1) = Core.assign(st.value, st.level, st.reason, st.trail, 0, 0, Core.none, 1)
    (a2, p2, wo2, wl2, _, _, _, _, _, n2, _, _, confl) = Propagate.propagate(st.arena, st.pool, st.wofs, st.wlen, st.wcap, v1, l1, r1, t1, n1, 0, 1, 0)
    confl == Core.none and n2 == 11 and Core.watches_consistent(a2, p2, wo2, wl2)
}

# MiniSat-paper conflict graph: decisions x1..x4 (levels 1..4) with a conflict at level 4;
# the 1-UIP clause and backjump level are known.
expect {
    # x1@1, x2@2, x3@3 decisions; level 4: x4 decision, x5 <- (¬x4 ∨ x5), x6 <- (¬x4 ∨ ¬x1 ∨ x6),
    # x7 <- (¬x5 ∨ ¬x6 ∨ x7), x8 <- (¬x7 ∨ ¬x2 ∨ x8), conflict (¬x7 ∨ ¬x8 ∨ ¬x3).
    # UIP is x7: learnt = ¬x7 ∨ ¬x3 ∨ ¬x2, backjump to level 3.
    lit : U32, Bool -> U32
    lit = |v, pos| 2 * (v - 1) + (if pos { 0 } else { 1 })
    clauses = [
        [lit(4, Bool.False), lit(5, Bool.True)],
        [lit(4, Bool.False), lit(1, Bool.False), lit(6, Bool.True)],
        [lit(5, Bool.False), lit(6, Bool.False), lit(7, Bool.True)],
        [lit(7, Bool.False), lit(2, Bool.False), lit(8, Bool.True)],
        [lit(7, Bool.False), lit(8, Bool.False), lit(3, Bool.False)],
    ]
    st = Solver.from_cnf({ num_vars: 8, clauses }, Bool.False)
    var $arena = st.arena
    var $pool = st.pool
    var $wofs = st.wofs
    var $wlen = st.wlen
    var $wcap = st.wcap
    var $value = st.value
    var $level = st.level
    var $reason = st.reason
    var $trail = st.trail
    var $trail_len = 0
    var $qhead = 0
    var $confl = Core.none
    var $d = 1
    while $d <= 4 {
        (v1, l1, r1, t1, n1) = Core.assign($value, $level, $reason, $trail, $trail_len, lit($d, Bool.True), Core.none, $d.to_u32_wrap())
        (a, p, wo, wl, wc, va, le, re, tr, tl, q, _, confl) = Propagate.propagate($arena, $pool, $wofs, $wlen, $wcap, v1, l1, r1, t1, n1, $qhead, $d.to_u32_wrap(), 0)
        $arena = a
        $pool = p
        $wofs = wo
        $wlen = wl
        $wcap = wc
        $value = va
        $level = le
        $reason = re
        $trail = tr
        $trail_len = tl
        $qhead = q
        if $d < 4 and confl != Core.none { $confl = 1 } else if $d == 4 { $confl = confl }
        $d = $d + 1
    }
    (seen, learnt, bt, touched, _, before, glue) = Analyze.analyze($arena, $trail, $trail_len, [0, 1, 2, 3, 0, 0, 0, 0], $level, $reason, st.seen, 4, $confl)
    $confl != Core.none and $confl != 1
    and (learnt.get(0) ?? 0) == lit(7, Bool.False)
    and (learnt.get(1) ?? 0) == lit(3, Bool.False)
    and learnt.len() == 3
    and bt == 3
    and touched.len() == 4
    and before == 3
    and glue == 3
    and seen.all(|s| s == 0)
}

expect [Solver.luby(2, 0), Solver.luby(2, 1), Solver.luby(2, 2), Solver.luby(2, 3), Solver.luby(2, 4), Solver.luby(2, 5), Solver.luby(2, 6), Solver.luby(2, 7)] == [1, 1, 2, 1, 1, 2, 4, 1]

expect Solver.solve_cnf({ num_vars: 0, clauses: [] }) == Sat([])
expect Solver.solve_cnf({ num_vars: 2, clauses: [] }) == Sat([2, 2])
expect Solver.solve_cnf({ num_vars: 0, clauses: [[]] }) == Unsat
expect Solver.solve_cnf({ num_vars: 2, clauses: [[0], [1]] }) == Unsat
expect Solver.solve_cnf({ num_vars: 2, clauses: [[0, 2], [0, 3], [1, 2], [1, 3]] }) == Unsat
expect Solver.solve_cnf({ num_vars: 3, clauses: [[0, 2], [1, 4], [3, 5]] }) == Sat([2, 1, 2])
expect Solver.solve_cnf({ num_vars: 3, clauses: [[0, 2, 4], [1, 2, 4], [0, 3, 4], [0, 2, 5], [1, 3, 4], [1, 2, 5], [0, 3, 5], [1, 3, 5]] }) == Unsat

# Root implications can reject an assumption without poisoning the next call.
expect {
    st0 = Solver.from_cnf({ num_vars: 1, clauses: [[0]] }, Bool.False)
    (st1, r1, final1, _) = Solver.solve(st0, [1], [], Solver.no_limit)
    (st2, r2, final2, _) = Solver.solve(st1, [0], [], Solver.no_limit)
    r1 == Unsat and final1 == [0] and st1.search.ok
    and r2 == Sat and final2.is_empty() and Solver.model(st2) == [Model.true_val]
}

# Contradictory assumptions and implication chains return clauses negating only assumptions.
expect {
    empty = Solver.new(1, Bool.False)
    (st1, r1, final1, _) = Solver.solve(empty, [0, 1], [], Solver.no_limit)
    chain = Solver.from_cnf({ num_vars: 2, clauses: [[1, 2]] }, Bool.False)
    (st2, r2, final2, _) = Solver.solve(chain, [0, 3], [], Solver.no_limit)
    r1 == Unsat and final1 == [0, 1] and st1.search.ok
    and r2 == Unsat and final2 == [2, 1] and st2.search.ok
}

# Already-true assumptions still occupy dummy levels, and another solve first restores level 0.
expect {
    st0 = Solver.from_cnf({ num_vars: 2, clauses: [[0]] }, Bool.False)
    (st1, r1, _, _) = Solver.solve(st0, [0, 0], [], Solver.no_limit)
    (st2, r2, _, _) = Solver.solve(st1, [], [], Solver.no_limit)
    r1 == Sat and st1.search.dl >= 2 and r2 == Sat and st2.search.ok
}

# Only a global root conflict permanently marks the state UNSAT and has no assumption conflict.
expect {
    st0 = Solver.from_cnf({ num_vars: 1, clauses: [[0], [1]] }, Bool.False)
    (st1, result, final, _) = Solver.solve(st0, [0], [], Solver.no_limit)
    result == Unsat and final.is_empty() and !st1.search.ok
}

# Adding after SAT cancels decisions and propagates the new root clause.
expect {
    (sat, result, _, _) = Solver.solve(Solver.from_cnf({ num_vars: 2, clauses: [[0, 2]] }, Bool.False), [], [], Solver.no_limit)
    added = Solver.add_clauses(sat, Flat([0]))
    result == Sat and added.search.dl == 0 and Solver.trail_of(added).contains(0)
}

# A conflict limit above what the search needs changes nothing. At or below that count the call
# never answers `Sat` and meets exactly the conflicts it was given unless the clauses are refuted
# first; it stops at the root with consistent structures and reports what it spent, and resuming
# it without a limit gives the unlimited answer.
expect {
    var $seed = 1
    var $ok = Bool.True
    var $stopped = 0
    var $pending = 0
    while $seed <= 200 {
        cnf = Brute.random_cnf($seed, 8, 34)
        st0 = Solver.from_cnf(cnf, Bool.False)
        (full, answer, _, all) = Solver.solve(st0, [], [], Solver.no_limit)
        needed = full.stats.conflicts
        (same, same_answer, _, same_spent) = Solver.solve(st0, [], [], needed + 1)
        if same_answer != answer or same != full or same_spent != all or all.conflicts != needed or all.decisions != full.stats.decisions { $ok = Bool.False }
        var $limit = 0
        while $limit <= needed {
            (cut, cut_answer, final, spent) = Solver.solve(st0, [], [], $limit)
            if spent.conflicts != cut.stats.conflicts or spent.propagations != cut.stats.propagations - st0.stats.propagations or spent.conflicts > $limit { $ok = Bool.False }
            match cut_answer {
                Sat => { $ok = Bool.False }
                Unsat => if answer != Unsat or $limit != needed { $ok = Bool.False }
                Unknown => {
                    $stopped = $stopped + 1
                    if cut.search.qhead < cut.search.trail_len { $pending = $pending + 1 }
                    (resumed, resumed_answer, _, rest) = Solver.solve(cut, [], [], Solver.no_limit)
                    if cut.search.dl != 0 or !cut.search.ok or cut.search.qhead > cut.search.trail_len or !final.is_empty()
                        or spent.conflicts != $limit or cut.stats.restarts != 0
                        or rest.conflicts != resumed.stats.conflicts - $limit
                        or !Core.watches_consistent(cut.arena, cut.pool, cut.wofs, cut.wlen)
                        or !Branch.consistent(cut.activity, cut.heap, cut.hpos, cut.search.heap_len)
                        or resumed_answer != answer
                        or (answer == Sat and Model.satisfies(Solver.model(resumed), cnf) != Ok({})) {
                        $ok = Bool.False
                    }
                }
            }
            $limit = $limit + 1
        }
        $seed = $seed + 1
    }
    $ok and $stopped > 200 and $pending > 0
}

# Preferred literals are decided first and in order whatever the saved phases say, so each model
# is the lexicographically best one for the list, also below assumptions and after a limit cut the
# search short. The list belongs to its call: a second list on the state the first one left gets
# the best model for the second.
expect {
    var $seed = 1
    var $ok = Bool.True
    var $sat = 0
    while $seed <= 300 {
        cnf = Brute.random_cnf($seed, 8, 20 + 7 * ($seed % 3))
        var $rng = Brute.next_rng($seed)
        var $prefer = []
        while $prefer.len() < 1 + $seed % 8 {
            $rng = Brute.next_rng($rng)
            $prefer = $prefer.append(Brute.rng_below($rng, 16).to_u32_wrap())
        }
        $rng = Brute.next_rng($rng)
        assumptions = if $seed % 2 == 0 { [] } else { [Brute.rng_below($rng, 16).to_u32_wrap()] }
        assumed = { ..cnf, clauses: cnf.clauses.concat(assumptions.map(|lit| [lit])) }
        turned = $prefer.map(|lit| lit.bitwise_xor(1))
        st0 = Solver.from_cnf(cnf, Bool.False)
        (cut, _, _, _) = Solver.solve(st0, assumptions, $prefer, $seed % 4)
        (st1, answer, _, _) = Solver.solve(cut, assumptions, $prefer, Solver.no_limit)
        (st2, again, _, _) = Solver.solve(st1, assumptions, turned, Solver.no_limit)
        match (answer, Brute.solve(assumed)) {
            (Sat, Ok(Sat(_))) => {
                $sat = $sat + 1
                model = Solver.model(st1)
                if Model.satisfies(model, assumed) != Ok({}) or !Brute.lex_best(assumed, $prefer, model) { $ok = Bool.False }
                if again != Sat or Model.satisfies(Solver.model(st2), assumed) != Ok({}) or !Brute.lex_best(assumed, turned, Solver.model(st2)) { $ok = Bool.False }
            }
            (Unsat, Ok(Unsat)) => if again != Unsat { $ok = Bool.False }
            _ => { $ok = Bool.False }
        }
        $seed = $seed + 1
    }
    $ok and $sat > 100
}

# The branching heap stays ordered across an activity rescale. Every variable starts with a
# distinct score small enough to underflow, highest id on top, and the bump amount starts just
# below the rescale threshold, so the first conflicts scale all unassigned scores to zero. A
# conflict limit stops the search at each point after that.
expect {
    var $seed = 1
    var $ok = Bool.True
    var $after_rescale = 0
    while $seed <= 10 {
        st0 = Solver.from_cnf(Brute.random_cnf($seed, 20, 91), Bool.False)
        var $activity = st0.activity
        var $heap = st0.heap
        var $hpos = st0.hpos
        var $v = 0
        while $v < 20 {
            (a, h, p, _) = Branch.bump_all($activity, $heap, $hpos, st0.search.heap_len, [$v.to_u32_wrap()], ($v + 1).to_f64() * 1.0e-300)
            $activity = a
            $heap = h
            $hpos = p
            $v = $v + 1
        }
        aged = { ..st0, activity: $activity, heap: $heap, hpos: $hpos, search: { ..st0.search, var_inc: 5.0e99 } }
        var $limit = 1
        while $limit <= 12 {
            (cut, _, _, _) = Solver.solve(aged, [], [], $limit)
            if cut.search.var_inc < 1.0e99 { $after_rescale = $after_rescale + 1 }
            if !Branch.consistent(cut.activity, cut.heap, cut.hpos, cut.search.heap_len) { $ok = Bool.False }
            $limit = $limit + 1
        }
        $seed = $seed + 1
    }
    $ok and $after_rescale > 50
}

# Differential against the brute-force reference on seeded random 8-var 3-CNFs.
expect {
    var $seed = 1
    var $ok = Bool.True
    while $seed <= 200 {
        cnf = Brute.random_cnf($seed, 8, 34)
        match (Solver.solve_cnf(cnf), Brute.solve(cnf)) {
            (Sat(a), Ok(Sat(_))) => if Model.satisfies(a, cnf) != Ok({}) { $ok = Bool.False }
            (Unsat, Ok(Unsat)) => {}
            _ => { $ok = Bool.False }
        }
        $seed = $seed + 1
    }
    $ok
}

# Watch invariants hold along an EVSIDS decision sequence on 200 seeded random CNFs. After every
# conflict-free propagation no clause is unit or falsified, every watch is in place, and the lazy
# activity heap remains consistent.
expect {
    var $seed = 1
    var $ok = Bool.True
    while $seed <= 200 {
        st = Solver.from_cnf(Brute.random_cnf($seed, 8, 34), Bool.False)
        var $arena = st.arena
        var $pool = st.pool
        var $wofs = st.wofs
        var $wlen = st.wlen
        var $wcap = st.wcap
        var $value = st.value
        var $level = st.level
        var $reason = st.reason
        var $trail = st.trail
        var $trail_len = st.search.trail_len
        var $activity = st.activity
        var $heap = st.heap
        var $hpos = st.hpos
        var $heap_len = st.search.heap_len
        var $qhead = st.search.qhead
        var $dl = 0
        var $go = st.search.ok
        while $go {
            (a, p, wo, wl, wc, va, le, re, tr, tl, q, _, confl) = Propagate.propagate($arena, $pool, $wofs, $wlen, $wcap, $value, $level, $reason, $trail, $trail_len, $qhead, $dl, 0)
            $arena = a
            $pool = p
            $wofs = wo
            $wlen = wl
            $wcap = wc
            $value = va
            $level = le
            $reason = re
            $trail = tr
            $trail_len = tl
            $qhead = q
            if confl != Core.none {
                $go = Bool.False
            } else {
                if !Propagate.no_pending_clause($arena, $value) or !Core.watches_consistent($arena, $pool, $wofs, $wlen) or !Branch.consistent($activity, $heap, $hpos, $heap_len) { $ok = Bool.False }
                (heap1, hpos1, heap_len1, v) = Branch.pick($activity, $heap, $hpos, $heap_len, $value, 8)
                $heap = heap1
                $hpos = hpos1
                $heap_len = heap_len1
                if v < 8 {
                    $dl = $dl + 1
                    (v1, l1, r1, t1, n1) = Core.assign($value, $level, $reason, $trail, $trail_len, (2 * v + 1).to_u32_wrap(), Core.none, $dl)
                    $value = v1
                    $level = l1
                    $reason = r1
                    $trail = t1
                    $trail_len = n1
                } else {
                    $go = Bool.False
                }
            }
        }
        $seed = $seed + 1
    }
    $ok
}
