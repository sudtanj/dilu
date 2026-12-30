#!/usr/bin/bash
# AC 18, run inside the built image against the real binary by `make check-tailscale`. Pure bash.
#   bash /t/check-tailscale.sh       as uid 65532: userspace mode, flags, proxy
#   bash /t/check-tailscale.sh tun   as root with NET_ADMIN and /dev/net/tun: TUN mode starts
# No credentials: the auth key is bogus and points every control request at an unused loopback port.
# shellcheck disable=SC2016
set -uo pipefail

ts=/usr/local/libexec/dilu/tailscale
tsd=/usr/local/libexec/dilu/tailscaled
sock=/tmp/check-ts.sock
daemon_log=/tmp/check-ts.log
port=$((10000 + SRANDOM % 20000))
dead=http://127.0.0.1:1
mode=${1:-userspace}

failures=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }
exec {idle}<> <(:)
nap() { read -r -t "$1" -u "$idle" || true; }

flags=(--state=mem: --no-logs-no-support "--socket=$sock")
if [[ $mode == userspace ]]; then
	flags+=(--tun=userspace-networking "--socks5-server=127.0.0.1:$port" "--outbound-http-proxy-listen=127.0.0.1:$port")
fi
set -m
(exec -c "$tsd" "${flags[@]}") </dev/null >"$daemon_log" 2>&1 &
pid=$!
set +m
trap 'kill -KILL "$pid" 2>/dev/null' EXIT

for ((i = 0; i < 300; i++)); do
	[[ ! -S $sock ]] || break
	kill -0 "$pid" 2>/dev/null || break
	nap 0.1
done
nap 2
if [[ -S $sock ]] && kill -0 "$pid" 2>/dev/null; then
	pass "AC18: the daemon starts in $mode mode with an empty environment"
else
	fail "AC18: the daemon starts in $mode mode with an empty environment"
	while IFS= read -r line; do printf '%s\n' "$line"; done <"$daemon_log"
	exit 1
fi
[[ $mode == userspace ]] || exit 0

out=$( (exec -c "$ts" "--socket=$sock" up \
	--auth-key=file:<(printf '%s' "tskey-client-bogus?ephemeral=true&preauthorized=true&baseURL=$dead") \
	--advertise-tags=tag:ci --hostname=ci-local --accept-routes=false --accept-dns=false --shields-up \
	--netfilter-mode=off "--login-server=$dead" --timeout=10s) 2>&1)
code=$?
if ((code != 0)) && [[ $out == */api/v2/oauth/token* && $out != *"flag provided but not defined"* ]]; then
	pass "AC18: up accepts every flag and resolves an OAuth secret read from file:/dev/fd/N"
else
	fail "AC18: up accepts every flag and resolves an OAuth secret ($code: $out)"
fi

for proxy in "http://127.0.0.1:$port" "socks5h://127.0.0.1:$port"; do
	got=$(/usr/local/libexec/dilu/curl -q --silent --max-time 30 --proxy "$proxy" \
		--cacert /etc/ssl/certs/ca-certificates.crt --output /dev/null --write-out '%{http_code}' https://github.com)
	if [[ $got == 200 ]]; then pass "AC18: HTTP 200 through ${proxy%%:*}"; else fail "AC18: HTTP 200 through ${proxy%%:*} (got $got)"; fi
done

# dilu-ssh through the real SOCKS5 port, to the daemon's own listener: it is no SSH server, so 204. A 203
# means the SOCKS path is broken. The pin is a throwaway line that no host has.
ssh_test_first=1 # test-first: set to 0, then drop the guard, when dilu-ssh is in the image
if ((ssh_test_first)); then
	printf 'skip dilu-ssh through SOCKS5 (test-first)\n'
else
	out=$(ALL_PROXY="socks5://127.0.0.1:$port" DILU_SSH_PASSWORD=dummy \
		DILU_SSH_HOST_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" \
		dilu-ssh --host 127.0.0.1 --port "$port" --user dummy --command true </dev/null 2>&1)
	code=$?
	if [[ $code == 204 && $out == *'error[ssh]'* ]]; then pass "dilu-ssh AC12: the real SOCKS5 port carries the connection"; else fail "dilu-ssh AC12: the real SOCKS5 port carries the connection ($code: $out)"; fi
fi

# Plan step 1 takes the memory ceiling from these two numbers.
while read -r name kb unit; do
	case $name in VmRSS: | VmHWM:) printf 'tailscaled %s %s %s\n' "$name" "$kb" "$unit" ;; esac
done <"/proc/$pid/status"

out=$( (exec -c "$ts" "--socket=$sock" logout) 2>&1)
if [[ $out != *"unknown subcommand"* && $out != *"flag provided but not defined"* ]]; then pass "AC18: logout is a known command"; else fail "AC18: logout is a known command ($out)"; fi

exit $((failures ? 1 : 0))
