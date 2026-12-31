#!/usr/bin/env bash
# Host test for `make check-size` (AC 19): 96 MiB passes, one byte more fails. Needs make and docker.
set -uo pipefail

cd "${BASH_SOURCE[0]%/*}/.." || exit 1
cap=100663296
failures=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }

driver=$(docker info --format '{{.Driver}}')

out=$(make -s check-size SIZE=$cap 2>&1)
code=$?
if ((code == 0)) && [[ $out == *"$cap"* ]]; then pass "AC19: $cap bytes passes"; else fail "AC19: $cap bytes passes ($code: $out)"; fi
if [[ -n $driver && $out == *"$driver"* ]]; then pass "AC19: the storage driver is printed"; else fail "AC19: the storage driver is printed (want '$driver': $out)"; fi

out=$(make -s check-size SIZE=$((cap + 1)) 2>&1)
code=$?
if ((code != 0)) && [[ $out == *"$((cap + 1))"* && $out == *exceeds* ]]; then pass "AC19: $((cap + 1)) bytes fails"; else fail "AC19: $((cap + 1)) bytes fails ($code: $out)"; fi

exit $((failures ? 1 : 0))
