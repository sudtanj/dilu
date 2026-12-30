#!/usr/bin/env bash
# Host test for the TUN gate in the Makefile (AC 17): without the device `make test` fails under CI=true
# and says it skips otherwise. Runs no container.
# shellcheck disable=SC2016
set -uo pipefail

cd "${BASH_SOURCE[0]%/*}/.." || exit 1
missing=/nonexistent/dilu-test-tun
failures=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }

out=$(CI=true make -s check-tun-device "TUN_DEVICE=$missing" 2>&1)
code=$?
if ((code != 0)) && [[ $out != *"No rule to make target"* && $out == *[Tt][Uu][Nn]* ]]; then pass "AC17: CI=true without the device fails"; else fail "AC17: CI=true without the device fails ($code: $out)"; fi

out=$(env -u CI make -s check-tun-device "TUN_DEVICE=$missing" 2>&1)
code=$?
if ((code == 0)) && [[ $out == *[Ss]kip* ]]; then pass "AC17: without CI the missing device is skipped with a line"; else fail "AC17: without CI the missing device is skipped with a line ($code: $out)"; fi

makefile=$(<Makefile)
for want in 'TUN_DEVICE ?= /dev/net/tun' '/t/run.sh tun' 'tun-nocap' '--user 0' '--cap-add=NET_ADMIN' '--device=$(TUN_DEVICE)'; do
	if [[ $makefile == *"$want"* ]]; then pass "AC17: Makefile has $want"; else fail "AC17: Makefile has $want"; fi
done

# The test target, its prerequisites and its recipe must reach the gate, or `make test` never fails.
rule='' inside=0
while IFS= read -r line; do
	if [[ $line == test:* ]]; then inside=1; elif [[ $line != $'\t'* ]]; then inside=0; fi
	((inside)) && rule+=$line$'\n'
done <Makefile
if [[ $rule == *check-tun-device* ]]; then pass "AC17: the test target uses check-tun-device"; else fail "AC17: the test target uses check-tun-device"; fi

exit $((failures ? 1 : 0))
