# Bench workloads over the formula families of `Families`, whose costs grow in known ways (from
# linear to exponential), plus the incremental API, the DIMACS parser and the CNF files under
# `tests/edge`. A solve workload's `setup` builds the formula and its `run` loads it into a
# fresh solver and solves it, so the measured cost includes clause attachment.

import star.Bench
import star.Star
import Families
import Dimacs
import Rocsat
import Solver

import "../tests/edge/hole4.cnf" as hole4 : List(U8)
import "../tests/edge/proof_buffer_growth.cnf" as proof_buffer_growth : List(U8)
import "../tests/edge/dup_clauses_100.cnf" as dup_clauses_100 : List(U8)

BenchSolver :: [].{
    suite = Star.suite([
        solve_workload("implication chain, contradictory ends (UNSAT)", [25000, 50000, 100000, 200000, 400000], Families.unsat_chain),
        solve_workload("implication chain, one end forced (SAT)", [25000, 50000, 100000, 200000, 400000], Families.sat_chain),
        solve_workload("pigeonhole n+1 into n (UNSAT)", [2, 3, 4, 5, 6, 7, 8], Families.pigeonhole),
        solve_workload("random 3-SAT, 3.0 clauses per variable (SAT)", [500, 1000, 2000, 4000, 8000], |n| Families.random_3sat(n, 30)),
        solve_workload("random 3-SAT, 4.26 clauses per variable (threshold)", [25, 50, 75, 100, 125, 150], |n| Families.random_3sat(n, 43)),
        solve_workload("random 3-SAT, 6.0 clauses per variable (UNSAT)", [25, 50, 75, 100, 125, 150], |n| Families.random_3sat(n, 60)),
        solve_workload("parity chain (SAT)", [1000, 2000, 4000, 8000, 16000], Families.parity_chain),
        solve_workload("parity of one set in two orders (UNSAT)", [4, 8, 12, 16, 20, 24], Families.parity_two_orders),
        solve_workload("all-negative 3-clauses, default phase satisfies (SAT)", [2000, 4000, 8000, 16000, 32000], |n| Families.signed_3sat(n, 1)),
        solve_workload("all-positive 3-clauses, against the default phase (SAT)", [2000, 4000, 8000, 16000, 32000], |n| Families.signed_3sat(n, 0)),
        solve_workload("adder commutativity miter (UNSAT)", [8, 16, 32, 64, 128, 256], Families.adder_miter),
        solve_workload("comparator a < b and b < a (UNSAT)", [8, 16, 32, 64, 128, 256], Families.comparator_cycle),
        solve_workload("multiplier commutativity miter (UNSAT)", [2, 3, 4, 5, 6, 7, 8], Families.multiplier_miter),
        solve_workload("factor a semiprime with a multiplier (SAT)", [8, 12, 16, 20, 24, 28, 32, 36], Families.factor_semiprime),
        Bench.workload({
            name: "pigeonhole n+1 into n with a DRAT proof (UNSAT)",
            cases: sized([2, 3, 4, 5, 6, 7, 8]),
            setup: |{ n }| Families.pigeonhole(n),
            run: |cnf| {
                (st, result) = Rocsat.solve(Rocsat.from_cnf(cnf, Bool.True), []) ?? crash "solve rejected its input"
                (result, Rocsat.proof_bytes(st).len())
            },
        }),
        Bench.workload({
            name: "parse DIMACS random 3-clauses",
            cases: sized([5000, 10000, 20000, 40000, 80000]),
            setup: |{ n }| Families.render(Families.random_3sat(n // 4, 40)),
            run: |bytes| Dimacs.parse(bytes),
        }),
        Bench.workload({
            name: "incremental: add 3-clauses one by one, then solve",
            cases: sized([1000, 2000, 4000, 8000, 16000]),
            setup: |{ n }| Families.random_3sat(n, 30).clauses.map(|clause| clause.map(Rocsat.to_signed)),
            run: |clauses| {
                state = clauses.fold(Rocsat.new({}), |st, clause| Rocsat.add_clause(st, clause) ?? crash "clause rejected")
                Rocsat.solve(state, []) ?? crash "solve rejected its input"
            },
        }),
        Bench.workload({
            name: "incremental: solve under assumptions repeatedly",
            cases: sized([25, 50, 100, 200, 400]),
            setup: |{ n }| { clauses: Families.random_3sat(300, 30).clauses.map(|clause| clause.map(Rocsat.to_signed)), queries: Families.assumption_queries(n, 300) },
            run: |input| {
                start = input.clauses.fold(Rocsat.new({}), |st, clause| Rocsat.add_clause(st, clause) ?? crash "clause rejected")
                input.queries.fold((start, 0.U64), |(st, sat), query| {
                    (next, result) = Rocsat.solve(st, query) ?? crash "assumptions rejected"
                    (next, if result == Sat { sat + 1 } else { sat })
                }).1
            },
        }),
        Bench.workload({
            name: "new_var one at a time",
            cases: sized([1000, 2000, 4000, 8000, 16000]),
            setup: |{ n }| n,
            run: |count| Rocsat.num_vars(Families.range(0, count).fold(Rocsat.new({}), |st, _| (Rocsat.new_var(st) ?? crash "variable limit").0)),
        }),
        file_scenario("tests/edge/hole4.cnf", hole4),
        file_scenario("tests/edge/proof_buffer_growth.cnf", proof_buffer_growth),
        file_scenario("tests/edge/dup_clauses_100.cnf", dup_clauses_100),
    ])

    solve_workload : Str, List(U64), (U64 -> Dimacs.Cnf) -> _
    solve_workload = |name, sizes, family| Bench.workload({ name, cases: sized(sizes), setup: |{ n }| family(n), run: |cnf| outcome(Solver.solve_cnf(cnf)) })

    sized : List(U64) -> List({ n : U64 })
    sized = |sizes| sizes.map(|n| { n: n })

    # Parsing is part of a file job, so the scenario starts from the bytes.
    file_scenario = |name, bytes| Bench.scenario({
        name: "parse and solve ${name}",
        setup: || bytes,
        run: |input| outcome(Solver.solve_cnf(Dimacs.parse(input) ?? crash "shipped CNF does not parse")),
    })

    outcome : [Sat(_), Unsat] -> [Sat, Unsat]
    outcome = |result| match result {
        Sat(_) => Sat
        Unsat => Unsat
    }
}
