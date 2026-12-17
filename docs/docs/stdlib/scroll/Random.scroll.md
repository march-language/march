# Random

Random module: purely-functional pseudorandom number generation.

Algorithm: sfc32 ("Small Fast Counting", from PractRand) on 32-bit words.
State: 4 × 32-bit non-negative integers packed into the Rng record
       (s0/s1/s2 = sfc32 a/b/c, s3 = the counter).
Seeding: splitmix32-style hash expansion of the seed's base-2^32 digits,
         followed by a 12-round warm-up.

Why 32-bit: every intermediate value stays far below 2^53, so sequences
are exact — and IDENTICAL — on the interpreter, native, and JS backends.
(The previous 63-bit xoshiro256** core needed exact 63-bit wraparound,
which the JS target's double-backed Int cannot represent, and its use of
int_shr on negative words silently diverged between the interpreter's
logical shift and native's arithmetic shift.)

Usage:
  let rng = Random.seed(42)
  let (x, rng2) = Random.next_int(rng)
  let (f, rng3) = Random.next_float(rng2)

All functions are pure: they take an Rng and return (value, new_Rng).
No global mutable state.

Reproduce the same draw by starting from the same seed.

```march native
mod ExampleRandom do
  needs IO.Console

  fn main() do
    let rng = Random.seed(42)
    let (first, next) = Random.range(rng, 1, 6)
    let (repeated, _) = Random.range(Random.seed(42), 1, 6)
    let (second, _) = Random.range(next, 1, 6)
    println(to_string(first == repeated))
    println(to_string(second >= 1 && second <= 6))
  end
end
```

```output
true
true
```

## fn next_int(rng : Rng) : (Int, Rng)

Generate the next pseudorandom non-negative integer, uniform in [0, 2^52).
52 bits is the widest range that stays exact on every backend (the JS
target stores Int in an IEEE double). Returns `(value, new_rng)`.

## Examples


```output
true
true
```

```march
mod ExampleRandomInteger do
  needs IO.Console

  fn main() do
    let (n, _) = Random.next_int(Random.seed(1))
    println(to_string(n >= 0 && n < 4503599627370496))
    println(to_string(n == Tuple.first(Random.next_int(Random.seed(1)))))
  end
end
```

## fn next_float(rng : Rng) : (Float, Rng)

Generate a pseudorandom float in [0.0, 1.0) (52 random bits divided by
2^52). Returns `(value, new_rng)`.

## Examples


```output
true
```

```march
mod ExampleRandomFloat do
  needs IO.Console

  fn main() do
    let (f, _) = Random.next_float(Random.seed(7))
    println(to_string(f >= 0.0 && f < 1.0))
  end
end
```

## fn range(rng : Rng, lo : Int, hi : Int) : (Int, Rng)

Generate a random integer in [lo, hi] (inclusive), for any `lo <= hi`, up
to the whole Int range. A span of at most 2^52 takes one `next_int` draw;
a wider one draws 62 bits at a time and retries the draws that fall
outside the span (each try succeeds with probability at least 1/2).
Requires `lo <= hi`, and panics (`Random.range: hi ... is less than lo
...`) when it does not hold.
Returns `(value, new_rng)`.

## Examples


```output
true
6
```

```march
mod ExampleRandomRange do
  needs IO.Console

  fn main() do
    let rng = Random.seed(42)
    let (die, _) = Random.range(rng, 1, 6)
    println(to_string(die >= 1 && die <= 6))
    println(int_to_string(Tuple.first(Random.range(rng, 6, 6))))
  end
end
```

