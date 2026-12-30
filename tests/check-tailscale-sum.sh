#!/usr/bin/env bash
# Host test for AC 20, run by `make check-tailscale-sum`: a tailscale.com module that does not match
# go.sum must fail the build. Needs docker; it corrupts a copy of the build context.
set -uo pipefail

root=$(cd "${BASH_SOURCE[0]%/*}/.." && pwd)
sum=image/tailscale/go.sum
[[ -f $root/$sum ]] || { printf 'FAIL AC20: %s does not exist\n' "$sum"; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -a "$root/." "$work/"

found=0 out=''
while IFS= read -r line; do
	# The module zip's hash, not the /go.mod one.
	if [[ $line =~ ^(tailscale\.com\ v[^\ /]+\ h1:)(.)(.*)$ ]]; then
		c=A
		[[ ${BASH_REMATCH[2]} != A ]] || c=B
		line=${BASH_REMATCH[1]}$c${BASH_REMATCH[3]}
		found=1
	fi
	out+=$line$'\n'
done <"$work/$sum"
((found)) || { printf 'FAIL AC20: %s has no h1: line for tailscale.com\n' "$sum"; exit 1; }
printf '%s' "$out" >"$work/$sum"

log=$(docker build --progress=plain --target tsbuild "$work" 2>&1)
code=$?
if ((code != 0)) && [[ $log == *"checksum mismatch"* ]]; then
	printf 'ok   AC20: a corrupted go.sum fails the build\n'
else
	printf '%s\nFAIL AC20: a corrupted go.sum fails the build (docker build exited %d)\n' "$log" "$code"
	exit 1
fi
