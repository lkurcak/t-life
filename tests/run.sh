#!/bin/sh
# Checks t-life: it type-checks with no warnings (so nothing in it can
# panic: main.t asks for `implicit_panics`), it's formatted, its tests
# pass, with its transcript: what it writes for the command lines in
# main.run is what main.run says, both interpreted and compiled; what the
# bench says, but how long each took, is tests/bench.txt; and it plays on
# a terminal (tests/terminal.py). Run from anywhere; `t` must be on PATH,
# and python3, for the terminal.
# BLESS=1 rewrites main.run and tests/bench.txt with what it writes now.
set -eu
cd "$(dirname "$0")/.."

t check --deny-warnings main.t
t fmt --check ./*.t

# What the bench says, but how long each engine took, which a transcript
# can't leave out.
bench() {
    "$@" --bench --seed 1 --size 48x40 --gens 25 --threads 5 < /dev/null 2>&1 |
        sed 's/ *[0-9]* ms / ... ms /'
}

if [ "${BLESS:-}" = 1 ]; then
    t test --bless main.t
    bench t --interp main.t > tests/bench.txt
    echo "wrote tests/bench.txt"
    exit 0
fi

t test --deny-warnings main.t

# The transcript and the bench again, in the interpreter, which checks as
# it goes what the checker proved, and runs threads one at a time, taking
# turns: the compiled program must do just what it does.
t test --interp main.t main.run
t build -o tests/life main.t
for run in "t --interp main.t" tests/life; do
    # shellcheck disable=SC2086 # each word of $run is one
    bench $run > tests/actual.txt
    if ! diff -u tests/bench.txt tests/actual.txt; then
        echo "FAIL: the bench ($run) differs from tests/bench.txt"
        exit 1
    fi
done

# Play on a terminal.
python3 -I tests/terminal.py tests/life
rm tests/actual.txt tests/life
echo "ok"
