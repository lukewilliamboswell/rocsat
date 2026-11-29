# Formula families with known solver behaviour, in the solver's literal encoding (`2 * var +
# sign`): implication chains, which unit propagation alone decides; pigeonhole, which resolution
# cannot refute in polynomial size; uniform random 3-SAT at a chosen clause-to-variable ratio;
# parity chains; single-sign clauses; and Tseitin-encoded bit-vector circuits of the kind
# roc-star's `Solve` generates. Every generator is deterministic in its arguments.

import Brute
import Dimacs
import Rocsat
import Solver

Families :: [].{
    range : U64, U64 -> List(U64)
    range = |start, end| {
        var $out = List.with_capacity(end - start)
        var $i = start
        while $i < end {
            $out = $out.append($i)
            $i = $i + 1
        }
        $out
    }

    pos : U64 -> U32
    pos = |v| (2 * v).to_u32_wrap()

    neg : U64 -> U32
    neg = |v| (2 * v + 1).to_u32_wrap()

    # (¬x_i ∨ x_{i+1}) with units x_0 and ¬x_{n-1}: the canary formula of `bench/canary.sh`.
    unsat_chain : U64 -> Dimacs.Cnf
    unsat_chain = |n| {
        chain = sat_chain(n)
        { ..chain, clauses: chain.clauses.append([neg(n - 1)]) }
    }

    sat_chain : U64 -> Dimacs.Cnf
    sat_chain = |n| {
        var $clauses = List.with_capacity(n + 1)
        var $i = 0
        while $i + 1 < n {
            $clauses = $clauses.append([neg($i), pos($i + 1)])
            $i = $i + 1
        }
        { num_vars: n, clauses: $clauses.append([pos(0)]) }
    }

    # Variable `p * holes + h` says pigeon p sits in hole h.
    pigeonhole : U64 -> Dimacs.Cnf
    pigeonhole = |holes| {
        pigeons = holes + 1
        var $clauses = []
        for p in range(0, pigeons) {
            $clauses = $clauses.append(range(0, holes).map(|h| pos(p * holes + h)))
        }
        for h in range(0, holes) {
            for p in range(0, pigeons) {
                for q in range(p + 1, pigeons) {
                    $clauses = $clauses.append([neg(p * holes + h), neg(q * holes + h)])
                }
            }
        }
        { num_vars: pigeons * holes, clauses: $clauses }
    }

    # Uniform random 3-SAT with three distinct variables per clause and `tenths / 10` clauses per
    # variable. The seed depends on the size only, so a case is the same formula on every run.
    random_3sat : U64, U64 -> Dimacs.Cnf
    random_3sat = |n, tenths| {
        m = n * tenths // 10
        var $rng = Brute.next_rng(n * 1000 + tenths)
        var $clauses = List.with_capacity(m)
        while $clauses.len() < m {
            $rng = Brute.next_rng($rng)
            a = Brute.rng_below($rng, n)
            $rng = Brute.next_rng($rng)
            b = Brute.rng_below($rng, n)
            $rng = Brute.next_rng($rng)
            c = Brute.rng_below($rng, n)
            if a != b and b != c and a != c {
                $rng = Brute.next_rng($rng)
                signs = Brute.rng_below($rng, 8)
                $clauses = $clauses.append([lit(a, signs), lit(b, signs.shr_wrap(1)), lit(c, signs.shr_wrap(2))])
            }
        }
        { num_vars: n, clauses: $clauses }
    }

    lit : U64, U64 -> U32
    lit = |v, sign| (2 * v + sign.bitwise_and(1)).to_u32_wrap()

    # Random 3-clauses whose literals all have the given sign (1 = negative).
    signed_3sat : U64, U64 -> Dimacs.Cnf
    signed_3sat = |n, sign| {
        random = random_3sat(n, 40)
        { ..random, clauses: random.clauses.map(|clause| clause.map(|l| l.bitwise_and(0xFFFFFFFE).bitwise_or(sign.to_u32_wrap()))) }
    }

    # Clauses after a Tseitin encoding: `vars` is the next free variable.
    Circuit : { vars : U64, clauses : List(List(U32)) }

    fresh : Circuit -> (Circuit, U32)
    fresh = |c| ({ ..c, vars: c.vars + 1 }, pos(c.vars))

    inputs : Circuit, U64 -> (Circuit, List(U32))
    inputs = |c, width| ({ ..c, vars: c.vars + width }, range(c.vars, c.vars + width).map(pos))

    gate : Circuit, (U32, U32, U32 -> List(List(U32))), U32, U32 -> (Circuit, U32)
    gate = |c, encode, a, b| {
        (c1, o) = fresh(c)
        ({ ..c1, clauses: c1.clauses.concat(encode(o, a, b)) }, o)
    }

    and_gate = |c, a, b| gate(c, |o, x, y| [[o.bitwise_xor(1), x], [o.bitwise_xor(1), y], [o, x.bitwise_xor(1), y.bitwise_xor(1)]], a, b)
    or_gate = |c, a, b| gate(c, |o, x, y| [[o, x.bitwise_xor(1)], [o, y.bitwise_xor(1)], [o.bitwise_xor(1), x, y]], a, b)
    xor_gate = |c, a, b| gate(c, |o, x, y| [[o.bitwise_xor(1), x, y], [o.bitwise_xor(1), x.bitwise_xor(1), y.bitwise_xor(1)], [o, x.bitwise_xor(1), y], [o, x, y.bitwise_xor(1)]], a, b)

    # A literal that is false in every model.
    false_lit : Circuit -> (Circuit, U32)
    false_lit = |c| {
        (c1, f) = fresh(c)
        ({ ..c1, clauses: c1.clauses.append([f.bitwise_xor(1)]) }, f)
    }

    # Ripple-carry sum, truncated to the operands' width.
    add : Circuit, List(U32), List(U32) -> (Circuit, List(U32))
    add = |c0, xs, ys| {
        (c1, zero) = false_lit(c0)
        var $c = c1
        var $carry = zero
        var $sum = []
        for (x, y) in List.map2(xs, ys, |x, y| (x, y)) {
            (ca, half) = xor_gate($c, x, y)
            (cb, s) = xor_gate(ca, half, $carry)
            (cc, g) = and_gate(cb, x, y)
            (cd, p) = and_gate(cc, half, $carry)
            (ce, carry) = or_gate(cd, g, p)
            $c = ce
            $carry = carry
            $sum = $sum.append(s)
        }
        ($c, $sum)
    }

    # Shift-and-add product, truncated to the operands' width.
    multiply : Circuit, List(U32), List(U32) -> (Circuit, List(U32))
    multiply = |c0, xs, ys| {
        width = xs.len()
        (c1, zero) = false_lit(c0)
        var $c = c1
        var $acc = List.repeat(zero, width)
        for (i, y) in ys.map_with_index(|y, i| (i, y)) {
            var $partial = List.repeat(zero, i)
            for x in xs.take_first(width - i) {
                (ca, bit) = and_gate($c, x, y)
                $c = ca
                $partial = $partial.append(bit)
            }
            (cs, sum) = add($c, $acc, $partial)
            $c = cs
            $acc = sum
        }
        ($c, $acc)
    }

    # Adds a clause saying some bit of `xs` differs from the same bit of `ys`.
    differ : Circuit, List(U32), List(U32) -> Dimacs.Cnf
    differ = |c0, xs, ys| {
        (c, diffs) = List.map2(xs, ys, |x, y| (x, y)).fold((c0, []), |(acc, ds), (x, y)| {
            (next, d) = xor_gate(acc, x, y)
            (next, ds.append(d))
        })
        { num_vars: c.vars, clauses: c.clauses.append(diffs) }
    }

    adder_miter : U64 -> Dimacs.Cnf
    adder_miter = |width| {
        (c0, xs) = inputs({ vars: 0, clauses: [] }, width)
        (c1, ys) = inputs(c0, width)
        (c2, left) = add(c1, xs, ys)
        (c3, right) = add(c2, ys, xs)
        differ(c3, left, right)
    }

    multiplier_miter : U64 -> Dimacs.Cnf
    multiplier_miter = |width| {
        (c0, xs) = inputs({ vars: 0, clauses: [] }, width)
        (c1, ys) = inputs(c0, width)
        (c2, left) = multiply(c1, xs, ys)
        (c3, right) = multiply(c2, ys, xs)
        differ(c3, left, right)
    }

    # Unsigned `xs < ys`, from the most significant bit down.
    less_than : Circuit, List(U32), List(U32) -> (Circuit, U32)
    less_than = |c0, xs, ys| {
        (c1, zero) = false_lit(c0)
        List.map2(xs, ys, |x, y| (x, y)).fold((c1, zero), |(c, below), (x, y)| {
            (ca, x_lt_y) = and_gate(c, x.bitwise_xor(1), y)
            (cb, same) = xor_gate(ca, x, y)
            (cc, tie_below) = and_gate(cb, same.bitwise_xor(1), below)
            or_gate(cc, x_lt_y, tie_below)
        })
    }

    comparator_cycle : U64 -> Dimacs.Cnf
    comparator_cycle = |width| {
        (c0, xs) = inputs({ vars: 0, clauses: [] }, width)
        (c1, ys) = inputs(c0, width)
        (c2, a_lt_b) = less_than(c1, xs, ys)
        (c3, b_lt_a) = less_than(c2, ys, xs)
        { num_vars: c3.vars, clauses: c3.clauses.concat([[a_lt_b], [b_lt_a]]) }
    }

    # `x * y = p * q` over double-width zero-extended operands, with x and y each above one, for
    # primes near 3/4 and 5/8 of 2^(width/2): a satisfiable factoring job. `width` is at least 6.
    factor_semiprime : U64 -> Dimacs.Cnf
    factor_semiprime = |width| {
        half = width // 2
        p = largest_prime_below(3 * (1.U64).shl_wrap((half - 2).to_u8_wrap()))
        q = largest_prime_below(5 * (1.U64).shl_wrap((half - 3).to_u8_wrap()))
        product = p * q
        (c0, xs) = inputs({ vars: 0, clauses: [] }, half)
        (c1, ys) = inputs(c0, half)
        (c2, zero) = false_lit(c1)
        pad = List.repeat(zero, width - half)
        (c3, bits) = multiply(c2, xs.concat(pad), ys.concat(pad))
        target = bits.map_with_index(|b, i| if product.shr_wrap(i.to_u8_wrap()).bitwise_and(1) == 1 { [b] } else { [b.bitwise_xor(1)] })
        { num_vars: c3.vars, clauses: c3.clauses.concat(target).concat([xs.drop_first(1), ys.drop_first(1)]) }
    }

    largest_prime_below : U64 -> U64
    largest_prime_below = |limit| {
        var $n = limit - 1
        while !is_prime($n) {
            $n = $n - 1
        }
        $n
    }

    is_prime : U64 -> Bool
    is_prime = |n| n >= 2 and range(2, n).all(|d| d * d > n or n % d != 0)

    # x_1 ⊕ ... ⊕ x_n = 1, as a chain of XOR gates over the variables in `order`.
    parity : Circuit, List(U32) -> (Circuit, U32)
    parity = |c, xs| match xs {
        [first, .. as rest] => rest.fold((c, first), |(acc, s), x| xor_gate(acc, s, x))
        [] => false_lit(c)
    }

    parity_chain : U64 -> Dimacs.Cnf
    parity_chain = |n| {
        (c0, xs) = inputs({ vars: 0, clauses: [] }, n)
        (c1, out) = parity(c0, xs)
        { num_vars: c1.vars, clauses: c1.clauses.append([out]) }
    }

    # The same parity computed over the variables in two orders, required to differ.
    parity_two_orders : U64 -> Dimacs.Cnf
    parity_two_orders = |n| {
        (c0, xs) = inputs({ vars: 0, clauses: [] }, n)
        (c1, forward) = parity(c0, xs)
        (c2, shuffled) = parity(c1, shuffle(xs, n))
        { num_vars: c2.vars, clauses: c2.clauses.concat([[forward], [shuffled.bitwise_xor(1)]]) }
    }

    shuffle : List(a), U64 -> List(a)
    shuffle = |items, seed| {
        var $items = items
        var $rng = Brute.next_rng(seed + 77)
        var $i = items.len()
        while $i > 1 {
            $rng = Brute.next_rng($rng)
            j = Brute.rng_below($rng, $i)
            $items = $items.swap($i - 1, j) ?? $items
            $i = $i - 1
        }
        $items
    }

    # `count` queries of three random assumptions each over `vars` variables.
    assumption_queries : U64, U64 -> List(List(I32))
    assumption_queries = |count, vars| {
        var $rng = Brute.next_rng(count)
        var $queries = List.with_capacity(count)
        while $queries.len() < count {
            var $query = []
            while $query.len() < 3 {
                $rng = Brute.next_rng($rng)
                $query = $query.append(Rocsat.to_signed(Brute.rng_below($rng, 2 * vars).to_u32_wrap()))
            }
            $queries = $queries.append($query)
        }
        $queries
    }

    render : Dimacs.Cnf -> List(U8)
    render = |cnf| {
        header = "p cnf ${cnf.num_vars.to_str()} ${cnf.clauses.len().to_str()}\n"
        cnf.clauses.fold(header, |text, clause| clause.fold(text, |line, l| line.concat("${Rocsat.to_signed(l).to_str()} ")).concat("0\n")).to_utf8()
    }
}

expect Brute.solve(Families.pigeonhole(3)) == Ok(Unsat)
expect Solver.solve_cnf(Families.adder_miter(8)) == Unsat
expect Solver.solve_cnf(Families.comparator_cycle(8)) == Unsat
expect Solver.solve_cnf({ ..Families.comparator_cycle(8), clauses: Families.comparator_cycle(8).clauses.drop_last(1) }) != Unsat
expect Brute.solve(Families.parity_two_orders(4)) == Ok(Unsat)
expect Solver.solve_cnf(Families.multiplier_miter(3)) == Unsat
expect Solver.solve_cnf(Families.unsat_chain(100)) == Unsat
expect Solver.solve_cnf(Families.parity_chain(100)) != Unsat

# The factoring formula is satisfiable, and the model multiplies out to p * q = 11 * 7.
expect {
    cnf = Families.factor_semiprime(8)
    match Solver.solve_cnf(cnf) {
        Sat(model) => {
            value = |from| Families.range(0, 4).fold(0.U64, |acc, i| if (model.get(from + i) ?? 0) == 1 { acc + (1.U64).shl_wrap(i.to_u8_wrap()) } else { acc })
            value(0) * value(4) == 77
        }
        Unsat => Bool.False
    }
}
