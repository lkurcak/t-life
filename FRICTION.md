# Friction log

What got in the way of writing a multithreaded program in T, with the code
that hit it. Each entry is labelled:

- **gap**: T should have it;
- **by design**: T leaves it out on purpose, and the entry says what that
  costs here;
- **unsure**: not clear which;
- **works**: something that went better than expected;
- **bug**: the checker is wrong.

The log is evidence for t-lang's plans, not a design for them.

Written against `t` 0.88.0. t-life is the first program to use threads
(t-lang steps 38–41: `Threads::spawn`, linear `JoinHandle`s, `Atomic`,
`Mutex`, `Send`/`Sync`), which until now only t-lang's own tests did.

## Threads: what worked — works

Most of it went through the checker the first time:

- `pool::run` starts a thread for each band of rows, borrowing `&Shared`
  and the board, and moving each its `Band`; the handles go in a
  `List<JoinHandle<'_, ()>>`, and `handles.free_with(|h| h.join())` joins
  them all. A list of linear handles is linear itself, and `free_with` is
  the one way to use it up: easy once found (`spawn.t`, `pool.t`). Since t
  0.95.0 (t-lang step 80) it's `for h in handles { h.join(); }`: a `for`
  that runs to its end leaves its iterator empty, which may be dropped.
- `spawn::step` hands each thread a disjoint `&mut [bool]` of the next
  generation, cut off the front with `split_at_mut` in a loop
  (`rest = tail`), while all of them read the whole board: scoped threads
  borrowing for exactly as long as the handles live.
- A barrier from two atomics (`sync.t`), and the halo exchange of
  `pool.t`: each thread owns its band, and the only shared state is each
  band's edge rows, in `Mutex`es, and the counters. `#[derive(Send,
  Sync)]` on `Shared`, `Edges` and `Band` said what was needed.
- The three engines (`one`, `spawn`, `pool`) agree with each other at
  every thread count (`main.run`: 1, 3, 7 and 16 threads on a
  board 10 rows high), and with an independent Python implementation on
  four rules. ThreadSanitizer and ASan/UBSan builds (`T_LANG_CFLAGS`) run
  clean.
- The interpreter runs all three, threads taking turns, and writes just
  what the compiled program does.

## `core::mem::swap` of two refined places forgets their refinements — gap (fixed in t 0.89.0)

**Fixed in t 0.89.0** (t-lang step 74): a place lent `&mut` to a generic
function keeps its own refinement, a field's too, of its struct's other
fields at the call. `board.t`'s `after`, `pool.t`'s `Band::step` and
`engine.t`'s `Local` swap now; the workarounds below are gone.


The obvious double buffer doesn't check:

```rust
let mut now: { g: Board | g.width() == w && g.height() == h } = start.copy();
let mut next: { g: Board | g.width() == w && g.height() == h } = start.copy();
...
board::step(&now, rule, &mut next);
core::mem::swap(&mut now, &mut next);
// error: can't prove `g.width() == w && g.height() == h` for `now` after
// the call to `swap` (and for `next`)
```

Nor does it for two fields, `self.now` and `self.next` of `Band`, whose
refinements name the band's `rows` and `width`. Smaller:

```rust
let mut a: { v: u32 | v > 0 } = 1;
let mut b: { v: u32 | v > 0 } = 2;
core::mem::swap(&mut a, &mut b); // can't prove `v > 0` for `a` after the call
```

It's every generic `&mut T` parameter, not `swap` alone:
`core::mem::replace(&mut a, b)` and a `fn set<T: Discard>(a: &mut T, v: T)`
of our own fail the same way. A refinement inside a type argument
(`List<{ v: u8 | v < 9 }>`) is carried since step 60; the lent place's own,
at the top, isn't. By parametricity, `swap` at `T := { v: u32 | v > 0 }`
is fine: everything it can write through `a` is a `T` it was given. docs/60
says as much (the instantiation behind a `&mut` has exactly what's
declared of the place lent).

Workarounds, each in the code: three moves (`let done = next; next = now;
now = done;`, `main.t`'s `by` and `board.t`'s tests); taking the band by
value and building it again with the two swapped (`Band::step`); and two
buffers with a flag saying which is now, so nothing's swapped
(`engine.t`'s `Local`). Repro: `swap2.t` below.

## A closure's refined result doesn't come back through a generic `R` — gap (fixed in t 0.89.0)

**Fixed in t 0.89.0** (t-lang step 74): a closure written in the call
gives back what its body knows where it returns. `main.t`'s `by` still
checked the board's size after `pool::run`: what its closure gives is
`Engine::board`'s, a trait's method, which couldn't be refined until t
0.101.0 (below).


```rust
fn call<R, F: FnOnce() -> R>(f: F) -> R { f() }
fn five() -> { v: u32 | v > 0 } { 5 }

let a: { v: u32 | v > 0 } = call(|| five()); // can't prove `v > 0` for `a`
```

Same with `Option<{ v: u32 | v > 0 }>`. Threaded code is full of these:
`Mutex::lock(|b| ..)`, `spawn(|| ..).join()`, and a scoped API like this
program's `pool::run(.., |p| ..)` all give back what a closure did, and
lose what's known of it. `main.t`'s `by` checks the board's size again
after `pool::run`. docs/55 lists it ("nothing goes through a closure"); a
closure called once, whose result is the call's, seems the easy case.

## Waiting means spinning, with no hint — gap (fixed in t 0.149.0)

**Fixed in t 0.149.0** (t-lang step 141): a thread that waits at a
`Barrier` or a `Mutex` sleeps, once it has looked a while, and
`core::sync` has a `Condvar`. Played on a terminal for 4.8 s, the pool
took 119 s of the processors' time paused and 168 s running; now it takes
0.09 and 0.66. It costs something where the threads meet every twenty
microseconds and there are many: on 512 × 512, 300 generations take 18 ms
at 32 threads where they took 12. At 16 and fewer, and on 2048 × 2048,
it's level.

**Mostly fixed in t 0.90.0** (t-lang step 75): `core::sync::spin()` is
public, and `core::sync::Barrier` is t-lang's, spinning with it; this
program's own barrier (`sync.t`) is gone. On the hosted target `spin`
gives the thread's time up (`sched_yield`): on 512 × 512, 300
generations, the pool at 32 threads takes 34 ms, not 480. Still no
sleeping wait (`Condvar`, parking).

There's no way to wait for another thread but to look again and again:
no `Condvar`, no parking, no barrier, and `core::sync::spin`, the hint
`Mutex::lock` gives the machine while it waits, is private. So
`sync::Barrier::wait` is `while self.round.load() == round {}`, a loop
that keeps a core busy. It costs:

- the pool's owner spins at the barrier while its threads work: one more
  busy core;
- a thread that finishes its band first spins beside one still working,
  on the same core's other hardware thread, slowing it;
- with more threads than cores, a spinning thread can hold a core the one
  it waits for needs.

On a 2048 × 2048 board, 50 generations (16 cores, 32 hardware threads):
the pool takes 191 ms with 16 threads, 242 ms with 32. `spin` made public
(as `core::sync::spin_loop` or `std::thread::yield_now`) would be the
smallest step; a sleeping `Barrier` or `Condvar` in std after.

## No count of the machine's cores — gap (fixed in t 0.90.0)

**Fixed in t 0.90.0** (t-lang step 75): `--threads` defaults to
`os.threads.available()`, up to 1024.

There's nothing like Rust's `available_parallelism`, so `--threads`
defaults to 4 (`main.t`'s `THREADS`). It'd be something `Threads` knows:
`os.threads.available()`.

## Tests get no `Os`, so no threads — by design

`t test` gives a test nothing (docs/31: a test takes what `main` can, but
the `Os`), so nothing that starts a thread can be a `#[test]`: the engines'
agreeing is tested by running the program, in `tests/run.sh`, and its
transcript. The unit tests are of what one thread does. A test that's
given `Threads` alone, not the rest of the `Os`, would still be
repeatable, if what it tests is: these are.

**Since t 0.140.0** (t-lang step 132, transcripts): the transcript is
`main.run`, beside `main.t`, which `t test` runs after the tests, so `t
test` tests the engines' agreeing too, and `t test --bless` rewrites it.
The bench stays the script's, as it says how long each engine took.

## Refinements can't be in a trait's methods — by design (fixed in t 0.101.0)

**Fixed in t 0.101.0** (t-lang step 86): a trait's method has a contract,
which each impl's has too. `Engine::board` gives an `Option<Board>`; the
pool's impl looks at the size of what's in its `Mutex`, once, and `play`
and `by` no longer check it again.

`Engine::board` would say it gives a `Board`, a grid at least a cell each
way, but a trait's method can't be refined yet ("an impl's would have to
ask no more than the trait's, and promise no less"). So it gives a
`Grid<bool>`, and `play` and `by` check its size again.

## What's in a `Mutex` is out of sight — by design (a refined one since t 0.89.0)

**Possible since t 0.89.0** (t-lang step 74), not adopted here yet: a
`Mutex` can hold a refined value, `Mutex<{ l: List<bool> | l.len() == w
}>`, made with `List::filled(w, false)`. Each `lock`'s closure is checked
to keep it, and what the closure gives back keeps what it knew
(`m.lock(|l| l.len())` is `w`). A field's can name the struct's other
fields, so `Edges` could hold its `width`, and `copy` could be
`copy_from_slice` of a whole row. Found by t-lang's retrospective 10.

The checker never looks inside a `Mutex` (lemma Z3 of docs/41), so the
edge rows, `Mutex<List<bool>>`, can't say they're a row long, nor the
shared board how big it is. `pool.t`'s `copy` copies as much as both have,
and the board read back from the pool is checked again. A refinement on
what a `Mutex` holds, proved at `new` and in each `lock`'s closure, would
do it; this is the price of opacity, and small here.

## A closure takes all of a variable, not the field it names — gap (fixed in t 0.91.0)

**Fixed in t 0.91.0** (t-lang step 76): a closure captures the places it
names, so the pool's closure names `os.clock` itself (`main.t`).

```rust
let mut input = os.stdin;
...
pool::run(&os.threads, .., |p| play::play(p, .., os.clock, ..))
// error: use of partly moved value `os`: `os.stdin` was moved out of it
```

The closure names only `os.clock`, a `Copy` field, but takes `os`, which
`os.stdin` has left. Rust (2021) takes only the fields a closure names.
Fixed by `let clock = os.clock;` before it (`main.t`).

## No widths in format strings — gap (fixed in t 0.91.0)

**Fixed in t 0.91.0** (t-lang step 76): the bench's table is
`f"{name:<6}{ms:>8} ms   hash {h:x}"`, and `main.t`'s `pad` is gone.

`f"{name:<6}{ms:>8} ms"` isn't allowed: a hole can say `:?`, `:x` or
`:08x` and nothing else yet. The bench's table pads by hand (`main.t`'s
`pad`).

## No bulk copies of slices — gap (fixed in t 0.90.0)

**Fixed in t 0.90.0** (t-lang step 75): `pool.t`'s `copy` is
`copy_from_slice` of the rows' common length, `put` is
`extend_from_slice`, and t-libs' `Grid::copy` is `List::from_slice`.

There's no `copy_from_slice`, nor `List::extend_from_slice`, nor a quick
copy of a `List` of `Copy` values: `pool.t` has its own `copy`, a loop, and
puts each edge row in its `Mutex` a `push` at a time. t-libs' `Grid::copy`
is one `List::replace` a cell, about 7 ns each: when the `one` and `spawn`
engines copied the board each generation, the copy took three times as
long as working out the generation (267 ms against 64 ms for 100
generations of 512 × 512). They have two boards now.

## `|_, _|` is a parameter declared twice — bug (fixed in t 0.89.0)

**Fixed in t 0.89.0** (t-lang step 74).


```rust
Grid::from_fn(width, height, |_, _| rng.chance(percent))
// error: parameter `_` is declared twice
```

`_` binds nothing, so there's nothing to declare twice; `|_x, _y|` works
(`board.t`'s `soup`). A function's parameters too: `fn k(_: u8, _: u8)`
is refused the same way (t-lang `src/check.rs`, where a function's
parameters are checked, compares names without skipping `_`).

## A late frame sees no key — bug (fixed in t 0.154.3)

**Fixed in t 0.154.3**: `raw.wait(deadline)` looks for a key once, even if
`deadline` is past.

It gave `false` without looking. `play` waits for the next key or the next
frame, so once frames took longer than their 50 ms, every deadline was past,
and no key stopped the program: not `q`, nor Ctrl-C, which is a key in raw
mode. `--size 4000x2000 --engine one` did it. `play` also goes on from now
when it's late, where it used to show frames with no wait until it had
caught up.

## Small things — unsure

- Counting in a `for` (`n = n + 1` for each live cell) can't be proved not
  to overflow: `population` is a `while` with `invariant n <= i`. Known
  (t-lang's F5 counting). **Fixed in t 0.99.0**: `for alive in it: cells
  invariant n + it.len() <= cells.len()`, the iterator saying what it has
  left (t-lang step 84). **Inferred in t 0.131.0** (t-lang step 123): the
  loop is `for alive in cells` with no invariant.
- `rows.first()?` doesn't tell the checker that `rows.len() >= 1`
  (`board.t`'s `drawn` checks again).
- `let Band { rows, mut next } = band` is refused, with a good message:
  `next: mut next`. Rust has the shorthand. **Fixed in t 0.91.0**: it's
  allowed.
- `with` is a keyword, so the scoped API is `pool::run(.., |p| ..)`, not
  `pool::with`.
- t-libs' `Grid` had no mutable rows (`row_mut`, `cells_mut`), nor a way
  to make one from a `List` (`from_cells`): added there for this.

## Repros

`swap2.t`, the swaps:

```rust
use alloc::list::List;

fn ints() {
    let mut a: { v: u32 | v > 0 } = 1;
    let mut b: { v: u32 | v > 0 } = 2;
    core::mem::swap(&mut a, &mut b); // error: can't prove `v > 0` for `a`
    let _ = a + b;
}

fn lists_var(n: usize) with alloc {
    let mut a: { l: List<u8> | l.len() == n } = List::filled(n, 0);
    let mut b: { l: List<u8> | l.len() == n } = List::filled(n, 1);
    core::mem::swap(&mut a, &mut b); // error: can't prove `l.len() == n`
    let _ = a;
}
```

`closure_result.t`:

```rust
fn call<R, F: FnOnce() -> R>(f: F) -> R { f() }

fn five() -> { v: u32 | v > 0 } { 5 }

fn main() {
    let a: { v: u32 | v > 0 } = call(|| five()); // error: can't prove `v > 0`
    let _ = a;
}
```

## Speed

`life --bench --size 2048x2048 --gens 300 --seed 1` on a Ryzen 9 7950X
(16 cores, 32 hardware threads), `t build` (C at `-O2`), milliseconds:

| threads | one | spawn | pool |
|---:|---:|---:|---:|
| 1 | 2613 | 2672 | 2638 |
| 4 | 2548 | 826 | 1027 |
| 8 | 2611 | 531 | 529 |
| 16 | 2505 | 380 | 404 |

About 2 ns a cell for one thread, and 6.5 times quicker with 16. Starting
16 threads a generation (`spawn`) costs about what the pool's barriers
do, at this size; on 512 × 512 the pool is quicker (18 ms against 28 ms
for 100 generations, 8 threads).
