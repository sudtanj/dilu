#!/usr/bin/bash
# Runs inside the built image: `make test`. Uses only bash builtins and the image's own binaries.
# Test commands are single-quoted on purpose so the wrapped bash expands them, not this one.
# shellcheck disable=SC2016,SC1003
set -uo pipefail

here=$(cd "${BASH_SOURCE[0]%/*}" && pwd)
export PATH="$here/fake:$PATH"

SECRET1=s3cr3t-value-one
SECRET2=another-secret-2

failures=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }

# run_env ENV... -- COMMAND...: runs dilu-env with a clean environment, sets $out and $code.
run_env() {
	local vars=()
	while [[ $1 != -- ]]; do vars+=("$1"); shift; done
	shift
	out=$(clean_env PATH="$PATH" "${vars[@]}" dilu-env "$@" 2>&1)
	code=$?
}

# The image has no `env`; run COMMAND in a subshell with only the given variables exported.
clean_env() { (clean_exec "$@"); }

# Replaces the current shell, so call it only in a subshell (or with &, to get the command's own pid).
clean_exec() {
	local line name
	# The image's bash has no compgen; read the exported names from `export -p` instead.
	while IFS= read -r line; do
		name=${line#declare -x }
		name=${name%%=*}
		[[ $name =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && unset "$name" 2>/dev/null
	done < <(export -p)
	while [[ $1 == *=* ]]; do export "${1?}"; shift; done
	exec "$@"
}

base=(BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=DB_PASS=$SECRET1 API_KEY=$SECRET2")

# --- Tailnet: helpers ---
# Each test is named ts-ACn: after the acceptance criterion in docs/plans/tailscale/spec.md. The fake
# (tests/fake/tailscale) records every call and event under a fresh prefix per test.
TSKEY="tskey-""client-placeholder0001" # split so a secret scanner does not read a key here
TSD=/usr/local/libexec/dilu/tailscaled
TSC=/usr/local/libexec/dilu/tailscale
tsline='dilu-env: tailnet joined (proxy)'
ts_root=/tmp
for d in "${TMPDIR:-}" /tmp /dev/shm "${HOME:-}"; do
	if [[ -n $d && -d $d && -w $d ]]; then ts_root=$d; break; fi
done
ts_n=0 ts_ok=0 ts_pid=0
exec {idle}<> <(:)
nap() { read -r -t "$1" -u "$idle" || :; }
now_us() { us=${EPOCHREALTIME/[.,]/}; }

# ts_new: fresh $prefix, its Bitwarden pairs ($sec, default: the key and DB_PASS) and $ts_env.
# ts_env opts in to the join; a test of a step that does not passes DILU_TAILNET= after it.
ts_new() {
	ts_n=$((ts_n + 1))
	prefix=$ts_root/dilu-ts$$-$ts_n
	printf '%s\n' "${sec-TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY DB_PASS=$SECRET1}" >"$prefix.secrets"
	: >"$prefix.events"
	ts_env=(BWS_ACCESS_TOKEN=tok DILU_TAILNET=1 "FAKE_BWS_SECRETS_FILE=$prefix.secrets" "FAKE_TS_PREFIX=$prefix" "FAKE_CURL_DIR_PREFIX=$prefix.curl")
}

# ts_run [ENV...] -- COMMAND...: run_env with a fresh prefix. Sets $out, $code, $prefix.
ts_run() {
	local svars=()
	ts_new
	while [[ $1 != -- ]]; do svars+=("$1"); shift; done
	shift
	run_env "${ts_env[@]}" "${svars[@]}" -- "$@"
}

# ts_bg [ENV...] -- COMMAND...: the same in the background in its own process group, output in
# $prefix.out. Sets $ts_pid, which is dilu-env's own pid.
ts_bg() {
	local svars=()
	ts_new
	while [[ $1 != -- ]]; do svars+=("$1"); shift; done
	shift
	set -m
	clean_exec PATH="$PATH" "${ts_env[@]}" "${svars[@]}" dilu-env "$@" >"$prefix.out" 2>&1 </dev/null &
	ts_pid=$!
	set +m
}

# ts_count EVENT: sets $n to the number of such events.
ts_count() {
	local e
	n=0
	while read -r e _; do
		if [[ $e == "$1" ]]; then n=$((n + 1)); fi
	done <"$prefix.events"
}

# ts_field EVENT K: sets $field to field K (3 time, 4 socket, 5 pid, 6 port) of the first such event.
ts_field() {
	local -a f
	field=''
	while read -r -a f; do
		if [[ ${f[0]} == "$1" ]]; then
			field=${f[$2 - 1]}
			return 0
		fi
	done <"$prefix.events"
	return 1
}

# ts_order: sets $order to the event names, space separated.
ts_order() {
	local e
	order=''
	while read -r e _; do order+="$e "; done <"$prefix.events"
	order=${order% }
}

# ts_wait EVENT SECS
ts_wait() {
	local i
	for ((i = 0; i < $2 * 10; i++)); do
		ts_count "$1"
		((n)) && return 0
		nap 0.1
	done
	return 1
}

# ts_calls ROLE: sets $calls_of to the call numbers of tailscaled, up or logout.
ts_calls() {
	local i r
	calls_of=()
	for ((i = 1; ; i++)); do
		[[ -e $prefix.$i.name ]] || break
		r=
		read -r r <"$prefix.$i.name" || true
		if [[ $r == "$1" ]]; then calls_of+=("$i"); fi
	done
}

# ts_argv ROLE [K]: sets $av to the argv of the K-th (default first) call of ROLE.
ts_argv() {
	av=()
	ts_calls "$1"
	local i=${calls_of[${2:-1} - 1]-}
	[[ -n $i ]] || return 1
	mapfile -t av <"$prefix.$i.argv"
}

# has WORD: $av holds WORD as one argument.
has() {
	local a
	for a in "${av[@]}"; do
		if [[ $a == "$1" ]]; then return 0; fi
	done
	return 1
}

# lines_with TEXT: sets $n to the number of lines of $out that contain TEXT.
lines_with() {
	local l
	n=0
	while IFS= read -r l; do
		if [[ $l == *"$1"* ]]; then n=$((n + 1)); fi
	done <<<"$out"
}

# No Tailscale process of ours is left.
no_ts_proc() {
	local f a
	local -a args
	for f in /proc/[0-9]*/cmdline; do
		mapfile -d '' args 2>/dev/null <"$f" || continue
		for a in "${args[@]}"; do
			if [[ $a == "$TSD" || $a == "$TSC" ]]; then return 1; fi
		done
	done
	return 0
}

alive() {
	local k v
	while read -r k v _; do
		if [[ $k == State: ]]; then
			[[ $v != Z ]]
			return
		fi
	done 2>/dev/null <"/proc/$1/status"
	return 1
}

# ts_reap SECS: wait for $ts_pid, killing its group after SECS. Sets $code, $out and $took (ms).
ts_reap() {
	local t0 i
	now_us
	t0=$us
	for ((i = 0; i < $1 * 10; i++)); do
		alive "$ts_pid" || break
		nap 0.1
	done
	if alive "$ts_pid"; then
		kill -KILL -- "-$ts_pid" 2>/dev/null
		wait "$ts_pid" 2>/dev/null
		code=timeout
	else
		wait "$ts_pid" 2>/dev/null
		code=$?
	fi
	now_us
	took=$(((us - t0) / 1000))
	IFS= read -r -d '' out <"$prefix.out" || true
}

# The positive control: every "nothing happens" test below also requires that a join can happen.
ts_control() {
	ts_run -- bash -c 'echo ran'
	local starts stops
	ts_count start
	starts=$n
	ts_count stop
	stops=$n
	[[ $code == 0 && $out == "$tsline"$'\n'ran && $starts == 1 && $stops == 1 ]] && ts_ok=1
}

# ck STATUS NAME: pass when STATUS is 0.
ck() { if (($1 == 0)); then pass "$2"; else fail "$2 ($code: ${out:0:400})"; fi; }

# need NAME: fail at once, rather than after a long wait, when no join happens at all.
need() {
	((ts_ok)) && return 0
	fail "$1 (the control step did not join the tailnet)"
	return 1
}

# The command side of a test appends its own event, so the order against the fakes' events is visible.
mark='printf "cmd - %s - %s -\n" "${EPOCHREALTIME/,/.}" "$$" >>"$FAKE_TS_PREFIX.events"'
# Records its pid and stays up, for signals.
stay="$mark"'; read -r -t 30 <> <(:) || :'

# pk_see prints whether the command, and a child of it, got the Bitwarden value and whether the flag is
# still set. It compares inside the command because masking would turn any printed copy into ***.
pk_see='if [[ ${TAILSCALE_OAUTH_CLIENT_SECRET-} == "tskey-""client-placeholder0001" ]]; then k=got; else k=${TAILSCALE_OAUTH_CLIENT_SECRET-unset}; fi; echo "key=$k flag=${DILU_TAILNET_PASS_KEY-unset}"'
pk_both="$pk_see; bash -c '$pk_see'"
pk_got=$'key=got flag=unset\nkey=got flag=unset'
pk_hidden=$'key=unset flag=unset\nkey=unset flag=unset'

# pk_only_masked: the key reaches the console on ::add-mask:: lines only.
pk_only_masked() {
	local l seen=0
	while IFS= read -r l; do
		[[ $l == *"$TSKEY"* ]] || continue
		[[ $l == "::add-mask::$TSKEY" ]] || return 1
		seen=1
	done <<<"$1"
	((seen))
}

# pk_split: splits $out into $masked, its leading ::add-mask:: lines, and $body, everything after them.
pk_split() {
	masked='' body=$out
	while [[ $body == ::add-mask::*$'\n'* ]]; do
		masked+=${body%%$'\n'*}$'\n'
		body=${body#*$'\n'}
	done
}

# pk_up_key: sets $k to the key the first `up` call read.
pk_up_key() {
	k=
	ts_calls up
	[[ -z ${calls_of[0]-} ]] || IFS= read -r -d '' k <"$prefix.${calls_of[0]}.key" || true
}

# --- Tailnet AC17: TUN, run by `make test` in its own containers ---
if [[ ${1:-} == tun || ${1:-} == tun-nocap ]]; then
	capeff=0
	while read -r k v; do
		if [[ $k == CapEff: ]]; then capeff=$((16#$v)); fi
	done </proc/self/status
	show='for v in ALL_PROXY all_proxy HTTP_PROXY http_proxy HTTPS_PROXY https_proxy NO_PROXY no_proxy; do echo "$v=${!v-unset}"; done'
	plain=$'ALL_PROXY=unset\nall_proxy=unset\nHTTP_PROXY=unset\nhttp_proxy=unset\nHTTPS_PROXY=unset\nhttps_proxy=unset\nNO_PROXY=unset\nno_proxy=unset'
	if [[ $1 == tun ]]; then
		if [[ -e /dev/net/tun ]] && ((capeff >> 12 & 1)); then pass "ts-AC17 tun: the container has the device and CAP_NET_ADMIN"; else fail "ts-AC17 tun: the container has the device and CAP_NET_ADMIN"; fi

		ts_run -- bash -c "$show"
		ts_argv tailscaled
		daemon="${av[*]}"
		ts_argv up
		[[ $code == 0 && $out == "dilu-env: tailnet joined (tun)"$'\n'"$plain" && $daemon != *--tun=* && $daemon != *--socks5* && $daemon != *--outbound* && $daemon == *--state=mem:* ]] && has --netfilter-mode=off && has --shields-up
		ck $? "ts-AC17 tun: TUN mode, up gets --netfilter-mode=off, no proxy variable set"

		ts_run HTTP_PROXY=http://proxy.invalid:1 NO_PROXY=a.example -- bash -c 'echo "$HTTP_PROXY $NO_PROXY ${ALL_PROXY-unset}"'
		[[ $code == 0 && $out == "dilu-env: tailnet joined (tun)"$'\n''http://proxy.invalid:1 a.example unset' ]]
		ck $? "ts-AC17 tun: the job's own proxy variables stay, with no warning"

		ts_run FAKE_TS_UP_EXIT=1 -- bash -c 'echo ran'
		ts_count start
		starts=$n
		ts_argv tailscaled
		[[ $code == 69 && $out == 'dilu-env: tailnet join failed: tailscale up exit 1' && $starts == 1 && ${av[*]} != *userspace* ]] && no_ts_proc
		ck $? "ts-AC17 tun: up failing exits 69 with one daemon start and no userspace attempt"

		ts_run FAKE_TS_DAEMON_EXIT=always -- bash -c 'echo ran'
		ts_count start
		[[ $code == 69 && $out == 'dilu-env: tailnet join failed: daemon did not start' && $n == 1 ]]
		ck $? "ts-AC17 tun: a daemon that exits is not retried on another port or mode"

		# The consumer's step as the runner starts it: root with the device, a script file, DILU_KEYS, GitHub.
		# The script's first output is the key itself.
		sec="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY DB_HOST=placeholder-db-host" \
			ts_run GITHUB_ACTIONS=true DILU_TAILNET_PASS_KEY=1 "DILU_KEYS=TAILSCALE_OAUTH_CLIENT_SECRET DB_HOST OPI_TS_IP?" -- \
			bash --noprofile --norc -euo pipefail <(printf '%s\n' 'echo "$TAILSCALE_OAUTH_CLIENT_SECRET"' "$mark" \
				"$pk_see" "bash -c '$pk_see'" 'echo "proxy=${ALL_PROXY-unset}"')
		pk_split
		pk_up_key
		ts_order
		ts_argv tailscaled
		[[ $code == 0 && $masked == *"::add-mask::$TSKEY"$'\n'* && $body == "dilu-env: tailnet joined (tun)"$'\n''***'$'\n'"$pk_got"$'\n''proxy=unset' ]] &&
			[[ ${av[*]} != *userspace* && $order == 'start up joined cmd logout stop' && $k == "$TSKEY?ephemeral=true&preauthorized=true" ]] &&
			pk_only_masked "$out" && no_ts_proc
		ck $? "passkey tun: the step gets the key, masked before its first output, and leaves ($order)"
		leak='' seen=0
		for f in "$prefix".*.argv "$prefix".*.env; do
			[[ -e $f ]] || continue
			seen=$((seen + 1))
			IFS= read -r -d '' t <"$f" || true
			[[ $t != *"$TSKEY"* ]] || leak+=" ${f##*/}"
		done
		[[ -z $leak ]] && ((seen > 0))
		out="$seen files: $leak" ck $? "passkey tun: no argv or environment of tailscale or tailscaled holds the key"

		ts_run GITHUB_ACTIONS=true -- bash -c "$pk_both"
		pk_split
		[[ $code == 0 && $body == "dilu-env: tailnet joined (tun)"$'\n'"$pk_hidden" && $out != *"$TSKEY"* ]]
		ck $? "passkey tun: without the flag the command does not get the key"

		ts_run GITHUB_ACTIONS=true DILU_TAILNET_PASS_KEY=1 FAKE_TS_UP_EXIT=1 -- bash -c "$mark; echo ran"
		pk_split
		ts_order
		[[ $code == 69 && $body == 'dilu-env: tailnet join failed: tailscale up exit 1' && $order == 'start up logout stop' ]] &&
			pk_only_masked "$out" && no_ts_proc
		ck $? "passkey tun: a failed join exits 69 and the command never runs ($order)"
	else
		if [[ -e /dev/net/tun ]] && ((EUID != 0 && !(capeff >> 12 & 1))); then pass "ts-AC17 nocap: the container has the device and no capability"; else fail "ts-AC17 nocap: the container has the device and no capability"; fi
		ts_run -- bash -c 'echo "${ALL_PROXY-unset}"'
		ts_argv tailscaled
		[[ $code == 0 && $out == "$tsline"$'\n''socks5://127.0.0.1:'* ]] && has --tun=userspace-networking
		ck $? "ts-AC17 nocap: uid 65532 with the device and no capability uses userspace mode"
	fi
	if ((failures)); then
		printf '%d test(s) failed\n' "$failures"
		exit 1
	fi
	printf 'all %s tests passed\n' "$1"
	exit 0
fi

# --- Fail closed: input and bws errors ---
run_env FAKE_BWS_SECRETS=A=abcd1234 -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* && $out == *BWS_ACCESS_TOKEN* ]]; then pass "missing token fails closed"; else fail "missing token fails closed ($code: $out)"; fi

run_env BWS_ACCESS_TOKEN= FAKE_BWS_SECRETS=A=abcd1234 -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* ]]; then pass "empty token fails closed"; else fail "empty token fails closed ($code: $out)"; fi

run_env "${base[@]}" -- || true
if [[ $code == 64 && $out == *"no command"* ]]; then pass "missing command rejected"; else fail "missing command rejected ($code: $out)"; fi

out=$(clean_env PATH="$PATH" "${base[@]}" dilu-env 2>&1)
code=$?
if [[ $code == 64 && $out == *"no command"* ]]; then pass "missing command rejected without -- separator"; else fail "missing command rejected without -- separator ($code: $out)"; fi

run_env "${base[@]}" FAKE_BWS_FAIL=1 -- bash -c 'echo ran'
if [[ $code == 1 && $out != *ran* && $out == *"failed to authenticate"* ]]; then pass "bws failure: status and message surface, command not run"; else fail "bws failure: status and message surface, command not run ($code: $out)"; fi

run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_SECRETS="A=abcd1234 B=wxyz5678 A=other-value" -- bash -c 'echo ran'
if [[ $code != 0 && $out != *ran* && $out == *"Multiple secrets with name"* ]]; then pass "duplicate secret keys fail closed, command not run"; else fail "duplicate secret keys fail closed, command not run ($code: $out)"; fi

run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_SECRETS="A=abcd1234 A=abcd1234" -- bash -c 'echo ran'
if [[ $code != 0 && $out != *ran* ]]; then pass "duplicate key with the same value fails closed"; else fail "duplicate key with the same value fails closed ($code: $out)"; fi

run_env "${base[@]}" -- no-such-command-xyz
if [[ $code == 127 ]]; then pass "command not found exits 127"; else fail "command not found exits 127 ($code: $out)"; fi

run_env "${base[@]}" -- echo builtin-ran
if [[ $code == 0 && $out == *builtin-ran* ]]; then pass "COMMAND may be a bash builtin"; else fail "COMMAND may be a bash builtin ($code: $out)"; fi

# --- Loading every secret, named by key ---
# shellcheck disable=SC2016
run_env "${base[@]}" "EXPECT1=$SECRET1" "EXPECT2=$SECRET2" -- bash -c '[[ $DB_PASS == "$EXPECT1" && $API_KEY == "$EXPECT2" ]] && echo match'
if [[ $code == 0 && $out == match ]]; then pass "every secret exported under its Bitwarden key"; else fail "every secret exported under its Bitwarden key ($code: $out)"; fi

# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_SECRETS= -- bash -c 'echo ran; echo "names=${DILU_NAMES-unset}"'
if [[ $code == 0 && $out == $'ran\nnames=unset' ]]; then pass "zero secrets: command still runs"; else fail "zero secrets: command still runs ($code: $out)"; fi

run_env BWS_ACCESS_TOKEN=tok -- bash -c 'echo ran'
if [[ $code == 0 && $out == ran ]]; then pass "FAKE_BWS_SECRETS unset (no secrets): command runs"; else fail "FAKE_BWS_SECRETS unset (no secrets): command runs ($code: $out)"; fi

# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_SECRETS=ONLY=abcd1234 -- bash -c 'echo "one:$ONLY"'
if [[ $code == 0 && $out == 'one:***' ]]; then pass "single secret loaded and masked"; else fail "single secret loaded and masked ($code: $out)"; fi

# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_SECRETS="A_1=abcd1234 Z9_=wxyz5678 X=abcd" -- bash -c '[[ $A_1 == abcd1234 && $Z9_ == wxyz5678 && $X == abcd ]] && echo ok'
if [[ $code == 0 && $out == ok ]]; then pass "upper-case names with digits and underscores accepted"; else fail "upper-case names with digits and underscores accepted ($code: $out)"; fi

# Non-secret job variables set before dilu-env still reach the command.
# shellcheck disable=SC2016
run_env "${base[@]}" KEEP=yes "OTHER=two words" -- bash -c 'echo "keep=${KEEP-unset} other=${OTHER-unset}"'
if [[ $code == 0 && $out == 'keep=yes other=two words' ]]; then pass "non-secret job env vars reach the command"; else fail "non-secret job env vars reach the command ($code: $out)"; fi

# A secret wins over a job variable of the same name.
# shellcheck disable=SC2016
run_env "${base[@]}" DB_PASS=old-value "EXPECT=$SECRET1" -- bash -c '[[ $DB_PASS == "$EXPECT" ]] && echo secret-wins'
if [[ $code == 0 && $out == secret-wins ]]; then pass "secret overrides a job variable of the same name"; else fail "secret overrides a job variable of the same name ($code: $out)"; fi

# Values survive the dump/eval round trip byte for byte; masking would hide a difference, so compare in the command.
special='q'\''"$x`;|&*?[a]~!#%\z(){}<>'
# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=Q=$special" "EXPECT=$special" -- bash -c '[[ $Q == "$EXPECT" ]] && echo exact'
if [[ $code == 0 && $out == exact ]]; then pass "quotes and shell metacharacters in a value survive exactly"; else fail "quotes and shell metacharacters in a value survive exactly ($code: $out)"; fi

for v in '\sleading' 'trailing\s' '\sboth\s' 'in\sthe\smiddle' 'ends-newline\n' '\nstarts-newline' 'a\nb\nc' 'cr\rlf\r\nend' 'cmd-subst-$(true)' '-n' '*'; do
	expect=${v//'\n'/$'\n'}
	expect=${expect//'\r'/$'\r'}
	expect=${expect//'\s'/ }
	# shellcheck disable=SC2016
	run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_ESCAPES=1 "FAKE_BWS_SECRETS=V=$v" "EXPECT=$expect" -- bash -c '[[ $V == "$EXPECT" ]] && echo exact'
	if [[ $code == 0 && $out == exact ]]; then pass "value '$v' exported exactly"; else fail "value '$v' exported exactly ($code: $out)"; fi
done

# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=EMPTY=" -- bash -c '[[ -v EMPTY && -z $EMPTY ]] && echo empty-set'
if [[ $code == 0 && $out == empty-set ]]; then pass "empty secret value exported as empty"; else fail "empty secret value exported as empty ($code: $out)"; fi

# --- Names skipped by dilu-env ---
# Reserved names are skipped with a warning, never exported, and the other secrets still load.
reserved=(LD_PRELOAD LD_LIBRARY_PATH BASH_ENV BASH_FUNC_x HOME ENV IFS BWS_ACCESS_TOKEN BWS_X DILU_NAMES DILU_X
	BASHPID RANDOM SRANDOM SECONDS LINENO EPOCHSECONDS EPOCHREALTIME HISTCMD OPTIND OPTARG OPTERR TMOUT PS4 POSIXLY_CORRECT GLOBIGNORE CDPATH)
for n in "${reserved[@]}"; do
	# shellcheck disable=SC2016
	run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=$n=4242424 OK=good-value" -- bash -c 'echo "ok=$OK"; for v in '"${reserved[*]}"'; do [[ ${!v-} == 4242424 ]] && echo "exported:$v"; done; echo end'
	if [[ $code == 0 && $out == *"skipping secret $n: reserved name"* && $out == *'ok=***'* && $out != *exported:* && $out == *end ]]; then pass "reserved name '$n' skipped with a warning, not exported"; else fail "reserved name '$n' skipped with a warning, not exported ($code: $out)"; fi
done

# A skipped secret is not masked either: only exported secrets are in the mask list.
run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=LD_PRELOAD=evil-value OK=good-value" -- bash -c 'echo evil-value good-value'
if [[ $code == 0 && $out == *'evil-value ***' ]]; then pass "skipped secret is not in the mask list"; else fail "skipped secret is not in the mask list ($code: $out)"; fi

# A TMOUT secret must not make bash time out and truncate the command's output.
run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=TMOUT=1 OK=good-value" -- bash -c 'echo before; s=$SECONDS; while ((SECONDS - s < 3)); do :; done; echo after'
if [[ $code == 0 && $out == *$'before\nafter' && $out == *"skipping secret TMOUT: reserved name"* ]]; then pass "TMOUT secret does not truncate a slow command's output"; else fail "TMOUT secret does not truncate a slow command's output ($code: $out)"; fi

# Readonly shell variables: the secret is ignored, the run is not aborted.
for n in UID EUID PPID; do
	run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=$n=12345 OK=good-value" -- bash -c 'echo "ok=$OK"'
	if [[ $code == 0 && $out == *'ok=***'* ]]; then pass "secret keyed $n does not abort the run"; else fail "secret keyed $n does not abort the run ($code: $out)"; fi
done

# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=DILU_NAMES=PATH" -- bash -c 'echo "names=${DILU_NAMES-unset}"'
if [[ $code == 0 && $out == *'names=unset' ]]; then pass "secret named DILU_NAMES cannot inject mask names"; else fail "secret named DILU_NAMES cannot inject mask names ($code: $out)"; fi

for n in lower mixedCase Aa a1b _X _lead; do
	# shellcheck disable=SC2016
	run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=$n=evil-value OK=good-value" -- bash -c 'echo "ok=$OK"; echo "n=${'"$n"'-unset}"'
	if [[ $code == 0 && $out == *"skipping secret $n: name is not upper-case"* && $out == *'ok=***'* && $out == *'n=unset'* ]]; then pass "name '$n' skipped with a warning, not exported"; else fail "name '$n' skipped with a warning, not exported ($code: $out)"; fi
done

# A lower-case secret must not clobber dilu-env's own variables (names, masks, line, v, i, j, exports).
for n in names masks line v i j p all name exports; do
	run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=$n=evil-value OK=good-value" -- bash -c 'echo "ok=$OK"'
	if [[ $code == 0 && $out == *'ok=***'* && $out != *evil-value* ]]; then pass "lower-case secret '$n' cannot overwrite a dilu-env variable"; else fail "lower-case secret '$n' cannot overwrite a dilu-env variable ($code: $out)"; fi
done

# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=PATH=/evil OK=good-value" -- bash -c 'echo "path=$PATH"'
if [[ $code == 0 && $out == "path=$PATH" && $out != *"skipping"* ]]; then pass "secret keyed PATH does not replace PATH (silently ignored)"; else fail "secret keyed PATH does not replace PATH ($code: $out)"; fi

for n in PWD OLDPWD SHLVL _; do
	# shellcheck disable=SC2016
	run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=$n=evil-value OK=good-value" -- bash -c 'echo "ok=$OK"'
	if [[ $code == 0 && $out == 'ok=***' ]]; then pass "secret keyed $n silently ignored"; else fail "secret keyed $n silently ignored ($code: $out)"; fi
done

# --- Dump mode: what bws's --shell receives ---
so=$(clean_env PATH="$PATH" "A=a value" B=x lower=y LD_PRELOAD=/x dilu-env -c --dilu-dump 2>/dev/null)
se=$(clean_env PATH="$PATH" "A=a value" B=x lower=y LD_PRELOAD=/x dilu-env -c --dilu-dump 2>&1 >/dev/null)
if [[ $so == $'export A=a\\ value\nexport B=x\nexport DILU_NAMES=A\\ B' && $se == *"skipping secret lower: name is not upper-case"* && $se == *"skipping secret LD_PRELOAD: reserved name"* ]]; then pass "dump mode prints export lines, DILU_NAMES and skip warnings"; else fail "dump mode prints export lines, DILU_NAMES and skip warnings ($code: $out)"; fi

run_env -- -c --dilu-dump
if [[ $code == 0 && $out == "export DILU_NAMES=''" ]]; then pass "dump mode with no secrets prints an empty DILU_NAMES"; else fail "dump mode with no secrets prints an empty DILU_NAMES ($code: $out)"; fi

run_env "A=$(printf 'l1\nl2\r')" -- -c --dilu-dump
if [[ $code == 0 && $out == *'export A=$'* && $out != *$'\nl2'* ]]; then pass "dump mode quotes newline and CR so one line holds one export"; else fail "dump mode quotes newline and CR so one line holds one export ($code: $out)"; fi

# --- DILU_KEYS: load only the listed secrets ---
three=(BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=A=aaaa1111 B=bbbb2222 C=cccc3333")
show='echo "A=${A+set} B=${B+set} C=${C+set} keys=${DILU_KEYS-unset}"'

for k in unset empty; do
	if [[ $k == unset ]]; then sel=(); else sel=(DILU_KEYS=); fi
	run_env "${three[@]}" "${sel[@]}" -- bash -c "$show"
	if [[ $code == 0 && $out == 'A=set B=set C=set keys=unset' ]]; then pass "DILU_KEYS $k: every secret loaded"; else fail "DILU_KEYS $k: every secret loaded ($code: $out)"; fi
done

# Only separators: an error, so a typo never widens the selection to every secret.
for k in ',' ' ' ' , ' $'\n' $',\t,'; do
	run_env "${three[@]}" FAKE_BWS_FAIL=1 "DILU_KEYS=$k" -- bash -c "$show"
	if [[ $code == 64 && $out == *"DILU_KEYS lists no keys"* && $out != *keys=* && $out != *"failed to authenticate"* ]]; then pass "DILU_KEYS ${k@Q} (separators only): exits 64, command not run, bws not called"; else fail "DILU_KEYS ${k@Q} (separators only): exits 64, command not run, bws not called ($code: $out)"; fi
done

# Newlines, tabs and CRs separate keys like spaces.
for k in $'\nA\nB' $'A\tB' $'A\r\nB\n' $'\n\n A ,\tB\n'; do
	run_env "${three[@]}" "DILU_KEYS=$k" -- bash -c "$show"
	if [[ $code == 0 && $out == 'A=set B=set C= keys=unset' ]]; then pass "DILU_KEYS ${k@Q}: loads exactly A and B"; else fail "DILU_KEYS ${k@Q}: loads exactly A and B ($code: $out)"; fi
done

run_env "${three[@]}" FAKE_BWS_FAIL=1 $'DILU_KEYS=A\n$(echo injected)' -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* && $out == *"DILU_KEYS: invalid key"* && $out != *"failed to authenticate"* ]]; then pass "DILU_KEYS: an invalid key on a later line is still rejected"; else fail "DILU_KEYS: an invalid key on a later line is still rejected ($code: $out)"; fi

for pair in 'A,C|A=set B= C=set' 'B  C|A= B=set C=set' 'A|A=set B= C=' 'C,B,A|A=set B=set C=set' ' A , C ,|A=set B= C=set' ',B,,C|A= B=set C=set' 'A A|A=set B= C='; do
	list=${pair%%|*}
	want=${pair#*|}
	run_env "${three[@]}" "DILU_KEYS=$list" -- bash -c "$show"
	if [[ $code == 0 && $out == "$want keys=unset" ]]; then pass "DILU_KEYS '$list': only those keys exported"; else fail "DILU_KEYS '$list': only those keys exported ($code: $out)"; fi
done

# Only loaded values are masked: B's value is not a secret of this run, so it prints as is.
run_env "${three[@]}" DILU_KEYS=A,C -- bash -c 'echo aaaa1111 bbbb2222 cccc3333 >&2; echo aaaa1111 bbbb2222 cccc3333'
if [[ $code == 0 && $out == $'*** bbbb2222 ***\n*** bbbb2222 ***' ]]; then pass "DILU_KEYS: only the loaded values are masked"; else fail "DILU_KEYS: only the loaded values are masked ($code: $out)"; fi

run_env "${three[@]}" DILU_KEYS=B -- bash -c 'echo "names=${DILU_NAMES-unset} keys=${DILU_KEYS-unset}"'
if [[ $code == 0 && $out == 'names=unset keys=unset' ]]; then pass "DILU_KEYS and DILU_NAMES never reach the command"; else fail "DILU_KEYS and DILU_NAMES never reach the command ($code: $out)"; fi

# A listed key that no secret has: exit 65 and the command never runs.
for list in Z A,Z Z,A 'A  Z  C'; do
	run_env "${three[@]}" "DILU_KEYS=$list" -- bash -c 'echo ran'
	if [[ $code == 65 && $out != *ran* && $out == *"secret Z not found"* ]]; then pass "DILU_KEYS '$list': missing key exits 65, command not run"; else fail "DILU_KEYS '$list': missing key exits 65, command not run ($code: $out)"; fi
done

run_env BWS_ACCESS_TOKEN=tok DILU_KEYS=A -- bash -c 'echo ran'
if [[ $code == 65 && $out != *ran* && $out == *"secret A not found"* ]]; then pass "DILU_KEYS with no secrets at all: exits 65, command not run"; else fail "DILU_KEYS with no secrets at all: exits 65, command not run ($code: $out)"; fi

# A listed reserved name is an error, not a warning.
for n in PATH HOME IFS BWS_X BWS_ACCESS_TOKEN DILU_X DILU_NAMES BASH_ENV LD_PRELOAD LD_LIBRARY_PATH TMOUT RANDOM; do
	run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=$n=4242424 OK=good-value" "DILU_KEYS=OK,$n" -- bash -c 'echo ran'
	if [[ $code == 65 && $out != *ran* && $out == *"secret $n: reserved name"* ]]; then pass "DILU_KEYS reserved '$n': exits 65, command not run"; else fail "DILU_KEYS reserved '$n': exits 65, command not run ($code: $out)"; fi
done

# Invalid keys are rejected before bws is called: FAKE_BWS_FAIL would otherwise give exit 1 and its message.
for list in a 'A;x' '$(x)' 'A,b' 'A;' '1A' 'A-B' 'A.B' '*' 'A*' '`x`' 'A|B' 'A&B' "A'" 'A"' 'A/B' '=' '[A]' 'A,$(touch /x)'; do
	run_env "${three[@]}" FAKE_BWS_FAIL=1 "DILU_KEYS=$list" -- bash -c 'echo ran'
	if [[ $code == 64 && $out != *ran* && $out == *"DILU_KEYS: invalid key"* && $out != *"failed to authenticate"* ]]; then pass "DILU_KEYS '$list': invalid key exits 64, bws not called"; else fail "DILU_KEYS '$list': invalid key exits 64, bws not called ($code: $out)"; fi
done

# A trailing ? marks a key optional: loaded when present, skipped quietly when missing.
run_env "${three[@]}" 'DILU_KEYS=A B?' -- bash -c "$show"'; echo "names=${DILU_NAMES-unset}"'
if [[ $code == 0 && $out == 'A=set B=set C= keys=unset'$'\n''names=unset' ]]; then pass "DILU_KEYS optional key present: loaded"; else fail "DILU_KEYS optional key present: loaded ($code: $out)"; fi

run_env "${three[@]}" 'DILU_KEYS=A Z?' -- bash -c "$show"'; echo ran'
if [[ $code == 0 && $out == 'A=set B= C= keys=unset'$'\n''ran' ]]; then pass "DILU_KEYS optional key missing: skipped, command runs"; else fail "DILU_KEYS optional key missing: skipped, command runs ($code: $out)"; fi

run_env "${three[@]}" 'DILU_KEYS=Z?' -- bash -c 'echo "z=${Z-unset}"'
if [[ $code == 0 && $out == 'z=unset' ]]; then pass "DILU_KEYS only an optional missing key: exits 0, variable unset"; else fail "DILU_KEYS only an optional missing key: exits 0, variable unset ($code: $out)"; fi

run_env "${three[@]}" 'DILU_KEYS=Y? Z' -- bash -c 'echo ran'
if [[ $code == 65 && $out != *ran* && $out == *"secret Z not found"* ]]; then pass "DILU_KEYS required missing beside optional: exits 65"; else fail "DILU_KEYS required missing beside optional: exits 65 ($code: $out)"; fi

run_env "${three[@]}" 'DILU_KEYS=A,Z?,C?' -- bash -c "$show"
if [[ $code == 0 && $out == 'A=set B= C=set keys=unset' ]]; then pass "DILU_KEYS optional keys with comma separators"; else fail "DILU_KEYS optional keys with comma separators ($code: $out)"; fi

run_env "${three[@]}" 'DILU_KEYS=A,Z?' -- bash -c 'echo aaaa1111 bbbb2222'
if [[ $code == 0 && $out == '*** bbbb2222' ]]; then pass "DILU_KEYS optional missing key: only loaded values masked"; else fail "DILU_KEYS optional missing key: only loaded values masked ($code: $out)"; fi

for list in '?' 'A??' 'A?B' 'a?' '?A' 'A,?'; do
	run_env "${three[@]}" FAKE_BWS_FAIL=1 "DILU_KEYS=$list" -- bash -c 'echo ran'
	if [[ $code == 64 && $out != *ran* && $out == *"DILU_KEYS: invalid key"* && $out != *"failed to authenticate"* ]]; then pass "DILU_KEYS '$list': invalid optional form exits 64, bws not called"; else fail "DILU_KEYS '$list': invalid optional form exits 64, bws not called ($code: $out)"; fi
done

run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=OK=good-value" 'DILU_KEYS=OK,LD_PRELOAD?' -- bash -c 'echo ran'
if [[ $code == 0 && $out == ran ]]; then pass "DILU_KEYS optional reserved name that no secret has: skipped"; else fail "DILU_KEYS optional reserved name that no secret has: skipped ($code: $out)"; fi

run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=LD_PRELOAD=4242424 OK=good-value" 'DILU_KEYS=OK,LD_PRELOAD?' -- bash -c 'echo ran'
if [[ $code == 65 && $out != *ran* && $out == *"secret LD_PRELOAD: reserved name"* ]]; then pass "DILU_KEYS optional reserved name that exists: still exits 65"; else fail "DILU_KEYS optional reserved name that exists: still exits 65 ($code: $out)"; fi

run_env "${three[@]}" 'DILU_KEYS=A;echo injected' -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* && $out != *injected$'\n'* && $out == *"invalid key A;echo"* ]]; then pass "DILU_KEYS: shell syntax in a key is reported, not run"; else fail "DILU_KEYS: shell syntax in a key is reported, not run ($code: $out)"; fi

# Valid DILU_KEYS but no token: token check still comes first and bws is not called.
run_env DILU_KEYS=A FAKE_BWS_SECRETS=A=aaaa1111 -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* && $out == *BWS_ACCESS_TOKEN* ]]; then pass "DILU_KEYS with no token fails closed"; else fail "DILU_KEYS with no token fails closed ($code: $out)"; fi

# Dump mode called directly with keys.
run_env "A=a value" B=x C=y -- -c "--dilu-dump A"
if [[ $code == 0 && $out == $'export A=a\\ value\nexport DILU_NAMES=A' ]]; then pass "dump mode with a key prints only that key and DILU_NAMES"; else fail "dump mode with a key prints only that key and DILU_NAMES ($code: $out)"; fi

run_env "A=a value" B=x C=y -- -c "--dilu-dump C A"
if [[ $code == 0 && $out == $'export C=y\nexport A=a\\ value\nexport DILU_NAMES=C\\ A' ]]; then pass "dump mode with two keys prints them in the order given"; else fail "dump mode with two keys prints them in the order given ($code: $out)"; fi

run_env "A=a value" B=x -- -c "--dilu-dump "
if [[ $code == 0 && $out == $'export A=a\\ value\nexport B=x\nexport DILU_NAMES=A\\ B' ]]; then pass "dump mode with a trailing space and no keys dumps everything"; else fail "dump mode with a trailing space and no keys dumps everything ($code: $out)"; fi

run_env "A=a value" B=x -- -c --dilu-dump
if [[ $code == 0 && $out == $'export A=a\\ value\nexport B=x\nexport DILU_NAMES=A\\ B' ]]; then pass "dump mode without keys is unchanged"; else fail "dump mode without keys is unchanged ($code: $out)"; fi

run_env A=x -- -c "--dilu-dump A Z"
if [[ $code == 65 && $out == *"secret Z not found"* ]]; then pass "dump mode: a missing listed key exits 65"; else fail "dump mode: a missing listed key exits 65 ($code: $out)"; fi

run_env A=x -- -c "--dilu-dump A Z?"
if [[ $code == 0 && $out == $'export A=x\nexport DILU_NAMES=A' ]]; then pass "dump mode: a missing optional key is skipped"; else fail "dump mode: a missing optional key is skipped ($code: $out)"; fi

run_env A=x lower=y -- -c "--dilu-dump lower"
if [[ $code == 65 && $out == *"invalid key lower"* ]]; then pass "dump mode: a listed lower-case key exits 65"; else fail "dump mode: a listed lower-case key exits 65 ($code: $out)"; fi

# A listed name that is not a plain key must be rejected before any [[ -v ]] arithmetic runs it.
for n in 'a[$(echo PWNED >&2)]' 'A[$(echo PWNED >&2)]' 'A;x' '$(echo PWNED >&2)'; do
	run_env A=x -- -c "--dilu-dump $n"
	if [[ $code == 65 && $out == *"invalid key"* && $out != *$'PWNED\n'* && $out != PWNED* && $out != *export* ]]; then pass "dump mode: invalid key '$n' exits 65 and runs nothing"; else fail "dump mode: invalid key '$n' exits 65 and runs nothing ($code: $out)"; fi
done

run_env A=x LD_PRELOAD=/x -- -c "--dilu-dump LD_PRELOAD"
if [[ $code == 65 && $out == *"secret LD_PRELOAD: reserved name"* && $out != *export* ]]; then pass "dump mode: a listed reserved key exits 65 with no export"; else fail "dump mode: a listed reserved key exits 65 with no export ($code: $out)"; fi

# A name that is not a variable (a non-exported shell variable) counts as missing.
run_env A=x -- -c "--dilu-dump PATH_NOT_SET"
if [[ $code == 65 && $out == *"secret PATH_NOT_SET not found"* ]]; then pass "dump mode: an unset listed key exits 65"; else fail "dump mode: an unset listed key exits 65 ($code: $out)"; fi

# --- Masking ---
# shellcheck disable=SC2016
run_env "${base[@]}" -- bash -c "echo out:$SECRET1; echo err:$SECRET2 >&2"
if [[ $code == 0 && $out != *"$SECRET1"* && $out != *"$SECRET2"* && $out == *'out:***'* && $out == *'err:***'* ]]; then pass "stdout and stderr masked"; else fail "stdout and stderr masked ($code: $out)"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" -- bash -c 'bash -c "echo \$DB_PASS:\$API_KEY"'
if [[ $code == 0 && $out == '***:***' ]]; then pass "secrets are exported to grandchildren"; else fail "secrets are exported to grandchildren ($code: $out)"; fi

ML='line-one-aaa\nxy\nline-three-ccc'
# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_ESCAPES=1 "FAKE_BWS_SECRETS=ML=$ML" -- bash -c 'printf "%s\n" "$ML"; echo "x line-one-aaa y"; echo "short xy stays"'
if [[ $code == 0 && $out != *line-one* && $out != *line-three* && $out == *$'***\nxy\n***'* && $out == *'x *** y'* && $out == *'short xy stays'* ]]; then pass "multi-line secret masked per line, short lines left alone"; else fail "multi-line secret masked per line, short lines left alone ($code: $out)"; fi

# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_ESCAPES=1 "FAKE_BWS_SECRETS=ML=$ML" GITHUB_ACTIONS=true -- bash -c ':'
if [[ $code == 0 && ($out == $'::add-mask::line-one-aaa\n::add-mask::line-three-ccc' || $out == $'::add-mask::line-three-ccc\n::add-mask::line-one-aaa') ]]; then pass "add-mask emitted per secret line of 4+ chars only"; else fail "add-mask emitted per secret line of 4+ chars only ($code: $out)"; fi

# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_ESCAPES=1 "FAKE_BWS_SECRETS=SP=has\\sspace\\svalue" -- bash -c 'echo "got:$SP"'
if [[ $code == 0 && $out == 'got:***' ]]; then pass "secret value containing spaces masked"; else fail "secret value containing spaces masked ($code: $out)"; fi

run_env "${base[@]}" -- bash -c "printf %s $SECRET1"
if [[ $code == 0 && $out == '***' ]]; then pass "secret printed without trailing newline masked"; else fail "secret printed without trailing newline masked ($code: $out)"; fi

run_env "${base[@]}" -- bash -c "printf 'a-%s-b %s' $SECRET1 $SECRET1 >&2"
if [[ $code == 0 && $out == 'a-***-b ***' ]]; then pass "repeated secret on one stderr line without newline masked"; else fail "repeated secret on one stderr line without newline masked ($code: $out)"; fi

so=$(clean_env PATH="$PATH" "${base[@]}" dilu-env bash -c "echo o:$SECRET1; echo e:$SECRET1 >&2" 2>/dev/null)
se=$(clean_env PATH="$PATH" "${base[@]}" dilu-env bash -c "echo o:$SECRET1; echo e:$SECRET1 >&2" 2>&1 >/dev/null)
if [[ $so == 'o:***' && $se == 'e:***' ]]; then pass "stdout and stderr stay on their own streams"; else fail "stdout and stderr stay on their own streams (so=$so se=$se)"; fi

# Secrets whose lines are all under 4 characters are not masked, and must not crash the empty mask list.
run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=A=abc" -- bash -c 'echo "v=$A"'
if [[ $code == 0 && $out == 'v=abc' ]]; then pass "all-short secret leaves output untouched"; else fail "all-short secret leaves output untouched ($code: $out)"; fi

run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=A=abcd B=xyz" -- bash -c 'echo "abcd xyz"'
if [[ $code == 0 && $out == '*** xyz' ]]; then pass "4-character secret masked, 3-character secret not"; else fail "4-character secret masked, 3-character secret not ($code: $out)"; fi

# Glob and regex characters in a secret are literal when masking.
run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=G=a*b?[c]\\d.+" -- bash -c 'echo "<$G> axxbyc"'
if [[ $code == 0 && $out == '<***> axxbyc' ]]; then pass "glob characters in a secret are masked literally"; else fail "glob characters in a secret are masked literally ($code: $out)"; fi

# A shorter secret that prefixes a longer one must not leave the tail of the longer one in the output.
for order in "A=abcdwxyz B=abcdwxyz-and-more" "B=abcdwxyz-and-more A=abcdwxyz"; do
	run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=$order" -- bash -c 'echo "<$B>"; echo "<$A>"'
	if [[ $code == 0 && $out == $'<***>\n<***>' ]]; then pass "longest secret masked first ($order)"; else fail "longest secret masked first ($order) ($code: $out)"; fi
done

# A secret with a multi-line value whose lines are prefixes of another secret.
run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_ESCAPES=1 "FAKE_BWS_SECRETS=A=abcd\nxx B=abcdefgh-longer" -- bash -c 'echo "<$B>"'
if [[ $code == 0 && $out == '<***>' ]]; then pass "longest-first holds across lines of different secrets"; else fail "longest-first holds across lines of different secrets ($code: $out)"; fi

# --- GitHub masking ---
run_env "${base[@]}" GITHUB_ACTIONS=true -- bash -c ':'
if [[ $code == 0 && ($out == $'::add-mask::'"$SECRET1"$'\n::add-mask::'"$SECRET2" || $out == $'::add-mask::'"$SECRET2"$'\n::add-mask::'"$SECRET1") ]]; then pass "GitHub add-mask emitted for every secret"; else fail "GitHub add-mask emitted for every secret ($code: $out)"; fi

run_env "${base[@]}" GITHUB_ACTIONS=true -- bash -c 'echo hi'
if [[ $code == 0 && $out == *"::add-mask::$SECRET1"* && $out == *"::add-mask::$SECRET2"* && $out == *$'\nhi' ]]; then pass "add-mask for every secret, before the command output"; else fail "add-mask for every secret, before the command output ($code: $out)"; fi

run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_ESCAPES=1 "FAKE_BWS_SECRETS=P=ab%cd\\refgh" GITHUB_ACTIONS=true -- bash -c ':'
if [[ $code == 0 && $out == $'::add-mask::ab%25cd%0Defgh' ]]; then pass "add-mask escapes % and carriage return"; else fail "add-mask escapes % and carriage return ($code: $out)"; fi

run_env "${base[@]}" GITHUB_ACTIONS=false -- bash -c 'echo hi'
if [[ $code == 0 && $out == hi ]]; then pass "no add-mask when GITHUB_ACTIONS=false"; else fail "no add-mask when GITHUB_ACTIONS=false ($code: $out)"; fi

run_env "${base[@]}" -- bash -c 'echo hi'
if [[ $code == 0 && $out == hi ]]; then pass "no add-mask when GITHUB_ACTIONS unset"; else fail "no add-mask when GITHUB_ACTIONS unset ($code: $out)"; fi

run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_SECRETS= GITHUB_ACTIONS=true -- bash -c 'echo hi'
if [[ $code == 0 && $out == hi ]]; then pass "no add-mask lines when there are no secrets"; else fail "no add-mask lines when there are no secrets ($code: $out)"; fi

# --- Exit codes and streaming ---
for n in 0 1 2 7 42 126 255; do
	run_env "${base[@]}" -- bash -c "exit $n"
	if [[ $code == "$n" ]]; then pass "exit code $n passes through"; else fail "exit code $n passes through ($code: $out)"; fi
done

# Enough output to overflow both pipe buffers; lines are counted with a loop because ${out//pat/} is quadratic.
# shellcheck disable=SC2016
run_env "${base[@]}" -- bash -c 'pad=$(printf "%0200d" 0); for ((i = 0; i < 600; i++)); do echo "out $i $pad"; echo "err $i $pad" >&2; done; echo done-marker; exit 3'
nl=0
while IFS= read -r _; do nl=$((nl + 1)); done <<<"$out"
if [[ $code == 3 && $nl == 1201 && $out == *done-marker* ]]; then pass "large stdout and stderr: no deadlock, no loss, exit code kept"; else fail "large stdout and stderr: no deadlock, no loss, exit code kept ($code: lines=$nl)"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" -- bash -c 'kill -TERM $$'
if [[ $code == 143 ]]; then pass "command killed by SIGTERM exits 143"; else fail "command killed by SIGTERM exits 143 ($code: $out)"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" -- bash -c 'kill -KILL $$'
if [[ $code == 137 ]]; then pass "command killed by SIGKILL exits 137"; else fail "command killed by SIGKILL exits 137 ($code: $out)"; fi

# --- Environment exposure ---
# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok-9f3a-token "FAKE_BWS_SECRETS=DB_PASS=$SECRET1 API_KEY=$SECRET2" -- bash -c 'unset FAKE_BWS_SECRETS; export -p; declare -p | while IFS= read -r l; do [[ $l == "declare -- BASH_EXECUTION_STRING"* ]] || printf "%s\n" "$l"; done; echo end'
if [[ $code == 0 && $out == *$'\nend' && $out != *tok-9f3a-token* && $out != *DILU_NAMES* && $out != *BWS_ACCESS_TOKEN* ]]; then pass "child env has no token and no DILU_NAMES"; else fail "child env has no token and no DILU_NAMES ($code: ${out:0:300})"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" -- bash -c 'for v in "${!BWS_@}" "${!DILU_@}"; do echo "leak:$v"; done; echo done'
if [[ $code == 0 && $out == "done" ]]; then pass "no BWS_* or DILU_* variable reaches the command"; else fail "no BWS_* or DILU_* variable reaches the command ($code: $out)"; fi

# A planted exported function must not be honoured by dilu-env's own bash passes (-p).
# shellcheck disable=SC2317 # printf is exported for the child, not called here
planted() { printf() { echo PWNED; }; export -f printf; clean_env PATH="$PATH" "${base[@]}" dilu-env bash -c 'echo "$DB_PASS"' 2>&1; }
out=$(planted)
if [[ $out == '***' ]]; then pass "exported functions are not honoured by dilu-env"; else fail "exported functions are not honoured by dilu-env ($out)"; fi
unset -f planted printf 2>/dev/null

# --- Process exposure: nothing of ours may hold the token while COMMAND runs ---
# Scans every /proc/PID/environ and cmdline this user can read from inside COMMAND, ancestors included.
scan='for f in /proc/[0-9]*/environ; do
	[[ -r $f ]] || continue
	while IFS= read -r -d "" e || [[ -n $e ]]; do
		if [[ $e == BWS_ACCESS_TOKEN=* ]]; then echo "leak:$f:${e%%=*}"; fi
	done <"$f" 2>/dev/null
done
for f in /proc/[0-9]*/cmdline; do
	[[ -r $f ]] || continue
	while IFS= read -r -d "" a || [[ -n $a ]]; do
		if [[ $a == */bws || $a == bws ]]; then echo "bws-alive:$f"; fi
	done <"$f" 2>/dev/null
done
echo scanned'
if [[ -d /proc/self ]]; then
	run_env BWS_ACCESS_TOKEN=tok-proc-9f3a "FAKE_BWS_SECRETS=DB_PASS=$SECRET1 API_KEY=$SECRET2" -- bash -c "$scan"
	if [[ $code == 0 && $out == scanned ]]; then pass "no readable process environ holds the token, and bws has exited"; else fail "no readable process environ holds the token, and bws has exited ($code: $out)"; fi
	run_env BWS_ACCESS_TOKEN=tok-proc-9f3a FAKE_BWS_SECRETS= -- bash -c "$scan"
	if [[ $code == 0 && $out == scanned ]]; then pass "no readable process environ holds the token with zero secrets"; else fail "no readable process environ holds the token with zero secrets ($code: $out)"; fi
	# Positive control: the scan must see a live process that does hold the token and is named bws.
	run_env BWS_ACCESS_TOKEN=tok-proc-9f3a "FAKE_BWS_SECRETS=DB_PASS=$SECRET1" -- bash -c "(BWS_ACCESS_TOKEN=canary exec -a bws bash -c 'read -r -t 8 _ <> <(:)' >/dev/null 2>&1) & read -r -t 2 _ <> <(:); $scan; kill \$! 2>/dev/null; :"
	if [[ $out == *leak:*:BWS_ACCESS_TOKEN* && $out == *bws-alive:* ]]; then pass "process scan detects a planted token holder and a live bws"; else fail "process scan detects a planted token holder and a live bws ($code: $out)"; fi
else
	fail "/proc is not mounted; cannot check process exposure"
fi

# BASH_ENV must not run in dilu-env's own passes; the file prints a marker if it is sourced.
bash_env_file=
for d in "${TMPDIR:-}" /tmp /dev/shm "${HOME:-}"; do
	if [[ -n $d && -d $d && -w $d ]] && { printf '%s\n' 'echo bash-env-sourced >&2' >"$d/dilu-bash-env.$$"; } 2>/dev/null; then
		bash_env_file=$d/dilu-bash-env.$$
		break
	fi
done
if [[ -n $bash_env_file ]]; then
	# shellcheck disable=SC2016
	run_env "${base[@]}" "BASH_ENV=$bash_env_file" -- bash -c '[[ -z ${BASH_ENV+x} ]] && echo ran-without-bash-env'
	if [[ $code == 0 && $out == ran-without-bash-env ]]; then pass "BASH_ENV is not sourced and is not passed on"; else fail "BASH_ENV is not sourced and is not passed on ($code: $out)"; fi
	# A secret keyed BASH_ENV pointing at the marker file must not be sourced by the dump or run passes.
	run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=BASH_ENV=$bash_env_file OK=good-value" -- bash -c 'echo ran'
	if [[ $code == 0 && $out != *bash-env-sourced* && $out == *ran ]]; then pass "a secret keyed BASH_ENV is not sourced"; else fail "a secret keyed BASH_ENV is not sourced ($code: $out)"; fi
	rm -f "$bash_env_file" 2>/dev/null || :
else
	pass "BASH_ENV not sourced (skipped: no writable directory for the marker file)"
fi

# --- Argument handling ---
nlarg=$'multi\nline'
# shellcheck disable=SC2016
args=('a b' "c'd" 'e"f' '$HOME' '${A}' '`echo pwned`' '$(echo pwned)' '*' '?' '[a-z]*' '; echo pwned' '| echo pwned' '& echo pwned' '\' 'back\slash' '' '-n' '--' '~' '!!' '#c' "$nlarg" "  lead and trail  " $'tab\there')
expect=
for a in "${args[@]}"; do expect+="<$a>"; done
# shellcheck disable=SC2016
run_env "${base[@]}" -- bash -c 'printf "<%s>" "$@"' _ "${args[@]}"
if [[ $code == 0 && $out == "$expect" ]]; then pass "hostile arguments pass through verbatim"; else fail "hostile arguments pass through verbatim ($code: $out)"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" -- bash -c 'echo "$#"' _ '' '' ''
if [[ $code == 0 && $out == 3 ]]; then pass "empty arguments are kept"; else fail "empty arguments are kept ($code: $out)"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" -- bash -c 'printf "<%s>" "$@"' _ 'a b' "c'd" '$HOME'
if [[ $code == 0 && $out == "<a b><c'd><\$HOME>" ]]; then pass "arguments preserved verbatim"; else fail "arguments preserved verbatim ($code: $out)"; fi

# Without the -- separator.
# shellcheck disable=SC2016
out=$(clean_env PATH="$PATH" "${base[@]}" dilu-env bash -c 'printf "<%s>" "$@"' _ 'x y' "q'q" 2>&1)
if [[ $out == "<x y><q'q>" ]]; then pass "arguments preserved without -- separator"; else fail "arguments preserved without -- separator ($out)"; fi

# The command's own shell expands $VAR; dilu-env must not.
# shellcheck disable=SC2016
run_env "${base[@]}" -- bash -c 'echo "$1"' _ '$DB_PASS'
if [[ $code == 0 && $out == '$DB_PASS' ]]; then pass "dilu-env does not expand \$VAR in arguments"; else fail "dilu-env does not expand \$VAR in arguments ($code: $out)"; fi

# Only the first -- is the separator; a later one belongs to the command.
# shellcheck disable=SC2016
run_env "${base[@]}" -- bash -c 'printf "<%s>" "$@"' _ -- x
if [[ $code == 0 && $out == '<--><x>' ]]; then pass "second -- passed to the command"; else fail "second -- passed to the command ($code: $out)"; fi

# --- Custom shell usage ---
# A script that exists only as a file descriptor, since the suite runs from a read-only mount.
# shellcheck disable=SC2016
script=$(printf '%s\n' 'echo "flags:$-"' 'echo "arg1:${1-unset}"' 'false | true' 'echo not-reached')
run_env "${base[@]}" -- bash --noprofile --norc -euo pipefail <(printf '%s\n' "$script") one
if [[ $code == 1 && $out == *flags:*e*u* && $out == *arg1:one* && $out != *not-reached* ]]; then pass "custom shell with -euo pipefail runs script with flags, args and exit code"; else fail "custom shell with -euo pipefail runs script with flags, args and exit code ($code: $out)"; fi

# shellcheck disable=SC2016
out=$(clean_env PATH="$PATH" "${base[@]}" dilu-env bash --noprofile --norc -euo pipefail <(printf '%s\n' 'echo "A=$DB_PASS"; echo ok') 2>&1)
code=$?
if [[ $code == 0 && $out == $'A=***\nok' ]]; then pass "custom shell without -- gets secrets and masking"; else fail "custom shell without -- gets secrets and masking ($code: $out)"; fi

# Image hardening.
if ! out=$(bash -c 'exec 3<>/dev/tcp/127.0.0.1/1' 2>&1) && [[ $out != *"Connection refused"* ]]; then pass "/dev/tcp disabled"; else fail "/dev/tcp disabled ($out)"; fi
if ! bash -c 'history' >/dev/null 2>&1; then pass "history builtin absent"; else fail "history builtin absent"; fi
# A bash that can dlopen reports the missing file; a static one reports that loading is unsupported.
if ! out=$(bash -c 'enable -f /nonexistent x' 2>&1) && [[ $out != *"No such file"* ]]; then pass "loadable builtins unavailable"; else fail "loadable builtins unavailable ($out)"; fi
if ((EUID != 0)); then pass "runs as non-root"; else fail "runs as non-root"; fi

bad=()
for f in /bin/* /sbin/* /usr/bin/* /usr/sbin/* /usr/local/bin/*; do
	[[ -e $f ]] || continue
	if [[ -u $f || -g $f ]]; then bad+=("setid:$f"); fi
	case ${f##*/} in apt | apt-get | dpkg | apk | wget | curl | sudo | su) bad+=("$f") ;; esac
done
if ((${#bad[@]} == 0)); then pass "no setuid, package manager or downloader"; else fail "no setuid, package manager or downloader (${bad[*]})"; fi

# shellcheck disable=SC2016
if timeout_out=$(bash -c 'tail -f /dev/null & pid=$!; read -r -t 1 _ <> <(:); kill -TERM $pid; wait $pid; echo "exit:$?"'); [[ $timeout_out == exit:0 ]]; then pass "tail shim exits on SIGTERM"; else fail "tail shim exits on SIGTERM ($timeout_out)"; fi
if ! tail -n 1 /etc/passwd >/dev/null 2>&1; then pass "tail shim rejects other usage"; else fail "tail shim rejects other usage"; fi
run_tail() { out=$(bash -c "$1" 2>&1); code=$?; }
run_tail 'tail'
if [[ $code == 64 && $out == *"only"* ]]; then pass "tail with no arguments rejected"; else fail "tail with no arguments rejected ($code: $out)"; fi
run_tail 'tail -f /etc/passwd'
if [[ $code == 64 ]]; then pass "tail -f of another file rejected"; else fail "tail -f of another file rejected ($code: $out)"; fi
run_tail 'tail -f /dev/null extra'
if [[ $code == 64 ]]; then pass "tail with extra argument rejected"; else fail "tail with extra argument rejected ($code: $out)"; fi
run_tail 'tail /dev/null -f'
if [[ $code == 64 ]]; then pass "tail with swapped arguments rejected"; else fail "tail with swapped arguments rejected ($code: $out)"; fi
# shellcheck disable=SC2016
run_tail 'tail -f /dev/null & pid=$!; read -r -t 1 _ <> <(:); if kill -0 $pid 2>/dev/null; then echo alive; fi; kill -TERM $pid; wait $pid; echo "exit:$?"'
if [[ $out == $'alive\nexit:0' ]]; then pass "tail shim stays up until signalled and exits 0 on SIGTERM"; else fail "tail shim stays up until signalled and exits 0 on SIGTERM ($code: $out)"; fi

# actions/checkout without git downloads a git-archive .tar.gz and runs `tar xz -C DIR -f FILE`.
tar_dir=
for d in "${TMPDIR:-}" /tmp /dev/shm "${HOME:-}"; do
	if [[ -n $d && -d $d && -w $d ]]; then tar_dir=$d; break; fi
done
if [[ -z $tar_dir ]]; then
	fail "no writable directory for the tar test"
elif ! out=$(tar xz -C "$tar_dir" -f "$here/checkout.tar.gz" 2>&1); then
	fail "tar extracts a checkout tarball ($out)"
else
	line='' readme=''
	read -r line <"$tar_dir/owner-repo-abc123/sub/file.txt"
	read -r readme <"$tar_dir/owner-repo-abc123/README"
	if [[ $line == nested && $readme == "hello from checkout" ]]; then pass "tar extracts a checkout tarball"; else fail "tar extracts a checkout tarball (got '$line' '$readme')"; fi
fi

# --- Loki shipping ---
# Each test is named ACn: after the acceptance criterion in docs/plans/loki-logs/spec.md. The fake curl
# (tests/fake/curl) records every call under a fresh prefix per test; bodies land in /bodies when the
# Makefile mounts it, so the host can run `jq -e .` on them.
LOKI_URL=https://logs-prod-012.grafana.net/loki/api/v1/push
LOKI_USER=7351946
LOKI_TOKEN=glc_Tok3nValueABC
loki_keys="DILU_LOKI_URL=$LOKI_URL DILU_LOKI_USER=$LOKI_USER DILU_LOKI_TOKEN=$LOKI_TOKEN"
CAPPED=dilu-env-cap

ship_root=
for d in /bodies "${TMPDIR:-}" /tmp /dev/shm "${HOME:-}"; do
	if [[ -n $d && -d $d && -w $d ]]; then ship_root=$d; break; fi
done
if [[ -z $ship_root ]]; then fail "no writable directory for the Loki tests"; ship_root=/tmp; fi
ship_n=0 prefix=''
argv='' env='' selv='' cfg='' b2=''

# ship_run [ENV...] -- COMMAND...: run_env with a fresh fake-curl prefix. The Bitwarden pairs come from
# $sec (default: two secrets and the three Loki keys) through a file, so no secret sits in the job
# environment the command inherits. Sets $out, $code and $prefix.
ship_run() {
	ship_n=$((ship_n + 1))
	prefix=$ship_root/dilu-t$$-$ship_n
	printf '%s\n' "${sec-DB_PASS=$SECRET1 API_KEY=$SECRET2 $loki_keys}" >"$prefix.secrets"
	local svars=()
	while [[ $1 != -- ]]; do svars+=("$1"); shift; done
	shift
	run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS_FILE=$prefix.secrets" "FAKE_CURL_DIR_PREFIX=$prefix" "${svars[@]}" -- "$@"
}


# rd VAR FILE: read a whole file, trailing newlines kept.
rd() { IFS= read -r -d '' "$1" <"$2" || true; }

# ncalls: sets $calls to the number of curl calls recorded under $prefix.
ncalls() {
	calls=0
	while [[ -e $prefix.$((calls + 1)).argv ]]; do calls=$((calls + 1)); done
}

# gather: sets $allb to every recorded body and $alla to every recorded argv, joined by newlines.
gather() {
	local i f
	allb='' alla=''
	ncalls
	for ((i = 1; i <= calls; i++)); do
		rd f "$prefix.$i.body"
		allb+=$f$'\n'
		rd f "$prefix.$i.argv"
		alla+=$f
	done
}

# entries STREAM: sets ets and etx (timestamps and escaped texts, in call order), nb (bodies of that
# stream) and maxb (the largest body, in characters) from the recorded bodies of one stream.
entries() {
	ets=() etx=() nb=0 maxb=0
	local i b t l
	ncalls
	for ((i = 1; i <= calls; i++)); do
		rd b "$prefix.$i.body"
		[[ $b == *'"stream":"'"$1"'"'* ]] || continue
		nb=$((nb + 1))
		if ((${#b} > maxb)); then maxb=${#b}; fi
		t=${b#*'"values":[["'}
		t=${t%'"]]}]}'}
		t=${t//'"],["'/$'\n'}
		while IFS= read -r l; do
			ets+=("${l%%'","'*}")
			etx+=("${l#*'","'}")
		done <<<"$t"
	done
}

# lastx: sets $lt to the last text in etx, or none.
lastx() { if ((${#etx[@]})); then lt=${etx[${#etx[@]} - 1]}; else lt=none; fi; }

# body_of STREAM: sets $sb to the first recorded body of one stream, empty when there is none.
body_of() {
	local i
	sb=''
	ncalls
	for ((i = 1; i <= calls; i++)); do
		rd sb "$prefix.$i.body"
		[[ $sb == *'"stream":"'"$1"'"'* ]] && return 0
	done
	sb=''
	return 1
}

# shipped STREAM: entries, plus so = the shipped lines of that stream joined by newlines. With shipping on
# the console never shows command output, so tests read it here.
shipped() {
	entries "$1"
	so=''
	local t
	for t in "${etx[@]}"; do so+=$t$'\n'; done
	so=${so%$'\n'}
}

# The line dilu-env prints before the command starts when shipping is on, without a run id and up to one.
ptr='dilu-env: output goes to Grafana Loki only: {job="dilu"}'
ptr_id='dilu-env: output goes to Grafana Loki only: {job="dilu",run_id="'

# argv_pair FILE A B: succeed when the recorded argv has A immediately followed by B.
argv_pair() {
	local -a av=()
	local l i
	while IFS= read -r l; do av+=("$l"); done <"$1"
	for ((i = 0; i + 1 < ${#av[@]}; i++)); do
		if [[ ${av[i]} == "$2" && ${av[i + 1]} == "$3" ]]; then return 0; fi
	done
	return 1
}

# argv_has FILE A: succeed when the recorded argv holds A as one argument.
argv_has() {
	local l
	while IFS= read -r l; do
		if [[ $l == "$2" ]]; then return 0; fi
	done <"$1"
	return 1
}

# --- AC1: no Loki keys, nothing changes ---
sec='DB_PASS='$SECRET1 ship_run -- bash -c 'echo "a:$DB_PASS"; echo "ship:${DILU_SHIP-unset}"; echo err >&2'
ncalls
[[ $code == 0 && $calls == 0 && $out == *'a:***'* && $out == *'ship:unset'* && $out == *err* && $out != *"command exited"* ]]
ck $? "AC1: no Loki keys: console and exit as before, fake curl never called"

sec='' ship_run -- bash -c 'exit 7'
ncalls
[[ $code == 7 && $calls == 0 && -z $out ]]
ck $? "AC1: no Loki keys, no secrets: exit code passes through, no output added"

path_probe=$(PATH=/usr/bin:/usr/local/bin:/bin:/usr/sbin:/sbin bash -c 'command -v curl wget; echo "rc:$?"')
[[ $path_probe == rc:1 ]]
ck $? "AC1: PATH without tests/fake holds neither curl nor wget"

# --- AC2: one or two keys ---
for present in URL USER TOKEN URL,USER URL,TOKEN USER,TOKEN; do
	sec_p=DB_PASS=$SECRET1 missing=()
	for k in URL USER TOKEN; do
		if [[ ,$present, == *,$k,* ]]; then
			case $k in URL) sec_p+=" DILU_LOKI_URL=$LOKI_URL" ;; USER) sec_p+=" DILU_LOKI_USER=$LOKI_USER" ;; TOKEN) sec_p+=" DILU_LOKI_TOKEN=$LOKI_TOKEN" ;; esac
		else
			missing+=("DILU_LOKI_$k")
		fi
	done
	sec=$sec_p ship_run -- bash -c 'echo ran'
	ncalls
	ok=0
	[[ $code == 65 && $out != *ran* && $calls == 0 && $out != *"$LOKI_TOKEN"* && $out != *"$LOKI_USER"* && $out != *"$LOKI_URL"* ]] || ok=1
	for m in "${missing[@]}"; do [[ $out == *"$m"* ]] || ok=1; done
	ck $ok "AC2: only $present present: exit 65 before the command, names ${missing[*]}, no value printed"
done

# --- AC3: invalid values ---
# loki_bad KEY VALUE LABEL: that value alone is wrong, the other two are good.
loki_bad() {
	local u=$LOKI_URL n=$LOKI_USER t=$LOKI_TOKEN
	case $1 in URL) u=$2 ;; USER) n=$2 ;; TOKEN) t=$2 ;; esac
	sec="DILU_LOKI_URL=$u DILU_LOKI_USER=$n DILU_LOKI_TOKEN=$t" ship_run FAKE_BWS_ESCAPES=1 -- bash -c 'echo ran'
	ncalls
	[[ $code == 65 && $out != *ran* && $calls == 0 && $out == *"DILU_LOKI_$1"* ]]
	ck $? "AC3: DILU_LOKI_$1 $3: exit 65 naming the key, command not run"
}
loki_bad URL '' 'empty'
loki_bad URL 'http://logs-prod-012.grafana.net/loki/api/v1/push' 'with http scheme'
loki_bad URL 'https://example.com/loki/api/v1/push' 'on another host'
loki_bad URL 'https://logs.grafana.net.evil.com/loki/api/v1/push' 'with grafana.net as a prefix of another host'
loki_bad URL 'https://evil.com/.grafana.net/loki/api/v1/push' 'with grafana.net in the path'
loki_bad URL 'https://grafana.net/loki/api/v1/push' 'with no stack label'
loki_bad URL 'https://.grafana.net/loki/api/v1/push' 'with an empty host label'
loki_bad URL 'https://logs.grafana.net/loki/api/v1/push/extra' 'with an extra path'
loki_bad URL 'https://logs.grafana.net/loki/api/v1/push?x=1' 'with a query'
loki_bad URL 'https://logs.grafana.net/other' 'with another path'
loki_bad URL 'https://LOGS.grafana.net/loki/api/v1/push' 'with an upper-case host'
loki_bad URL 'https://logs.grafana.net/loki/api/v1/push\s' 'with trailing whitespace'
loki_bad URL 'https://logs.grafana.net/loki/api/v1/push\n' 'with a trailing newline'
loki_bad URL 'https://logs.grafana.net\n/loki/api/v1/push' 'with an embedded newline'
loki_bad URL 'https://user:pass@logs.grafana.net/loki/api/v1/push' 'with userinfo'
loki_bad URL 'https://logs.grafana.net@evil.com/loki/api/v1/push' 'with userinfo that hides another host'
loki_bad URL 'https://logs.grafana.net:443/loki/api/v1/push' 'with a port'
loki_bad URL 'https://[::1].grafana.net/loki/api/v1/push' 'with brackets'
loki_bad URL 'https://logs.grafana.net/loki/api/v1/push#x' 'with a fragment'
loki_bad USER '' 'empty'
loki_bad USER '12a' 'with a letter'
loki_bad USER '-1' 'negative'
loki_bad USER '12\s34' 'with a space'
loki_bad USER '1234\n' 'with a trailing newline'
loki_bad TOKEN '' 'empty'
loki_bad TOKEN 'glc_a"b' 'with a double quote'
loki_bad TOKEN 'glc_a\b' 'with a backslash'
loki_bad TOKEN "glc_a'b" 'with a single quote'
loki_bad TOKEN 'glc_a\sb' 'with a space'
loki_bad TOKEN 'glc_a\nurl\s=\s"https://evil.example"' 'with an injected config line'
loki_bad TOKEN 'glc_a#b' 'with a hash'
loki_bad TOKEN 'glc_a$b' 'with a dollar sign'

sec="DILU_LOKI_URL=$LOKI_URL DILU_LOKI_USER=0 DILU_LOKI_TOKEN=x" ship_run -- bash -c 'echo ran'
ncalls
shipped stdout
[[ $code == 0 && $out != *ran* && $so == ran && $calls -ge 1 ]]
ck $? "AC3: user 0 with a one-character token is accepted and ships"

sec="DILU_LOKI_URL=https://a-b.c-d.grafana.net/loki/api/v1/push DILU_LOKI_USER=1 DILU_LOKI_TOKEN=A.b_c~d+e/f=g-h" ship_run -- bash -c 'echo ran'
ncalls
shipped stdout
[[ $code == 0 && $out != *ran* && $so == ran && $calls -ge 1 ]]
ck $? "AC3: multi-label host and every allowed token character are accepted"

# --- AC4: the keys load, never reach the command ---
env_cmd='echo "v:${DILU_LOKI_URL-unset}:${DILU_LOKI_USER-unset}:${DILU_LOKI_TOKEN-unset}:${DILU_SHIP-unset}:${LC_ALL-unset}"
export -p | while IFS= read -r l; do [[ $l == *DILU_LOKI* || $l == *DILU_SHIP* ]] && echo "LEAK:$l"; done; true'
ship_run -- bash -c "$env_cmd"
ncalls
shipped stdout
[[ $code == 0 && $so == 'v:unset:unset:unset:unset:unset'* && $so != *LEAK* && $out != *'v:unset'* && $calls -ge 1 ]]
ck $? "AC4: command env holds no DILU_LOKI_* or DILU_SHIP, LC_ALL untouched, shipping on"

ship_run LC_ALL=C.UTF-8 -- bash -c "$env_cmd"
shipped stdout
[[ $code == 0 && $so == 'v:unset:unset:unset:unset:C.UTF-8'* && $so != *LEAK* ]]
ck $? "AC4: LC_ALL exported by the job reaches the command unchanged"

ship_run DILU_LOKI_URL=https://evil.grafana.net/loki/api/v1/push DILU_LOKI_USER=1 DILU_LOKI_TOKEN=evil-token -- bash -c "$env_cmd"
rd cfg "$prefix.1.config"
shipped stdout
[[ $code == 0 && $so == 'v:unset:unset:unset:unset:unset'* && $cfg == *"$LOKI_URL"* && $cfg != *evil* ]]
ck $? "AC4: job-supplied DILU_LOKI_* is ignored, Bitwarden's values are used"

sec=DB_PASS=$SECRET1 ship_run DILU_LOKI_URL="$LOKI_URL" DILU_LOKI_USER="$LOKI_USER" DILU_LOKI_TOKEN="$LOKI_TOKEN" -- bash -c "$env_cmd"
ncalls
[[ $code == 0 && $calls == 0 && $out == 'v:unset:unset:unset:unset:unset' ]]
ck $? "AC4: Loki keys only in the job environment do not turn shipping on"

ship_run DILU_KEYS=DB_PASS "EXPECT=$SECRET1" -- bash -c '[[ $DB_PASS == "$EXPECT" ]] && echo match; echo "api:${API_KEY-unset}"'
ncalls
rd cfg "$prefix.1.config"
shipped stdout
[[ $code == 0 && $out != *match* && $so == match$'\n'api:unset* && $calls -ge 1 && $cfg == *"$LOKI_URL"* ]]
ck $? "AC4: DILU_KEYS=DB_PASS still loads the Loki keys and the command sees DB_PASS only"

ship_run -- bash -c 'echo ran'
[[ $code == 0 && $out != *"skipping secret DILU_LOKI"* && $out != *"skipping secret"* ]]
ck $? "AC4: no skipping warning for DILU_LOKI_* when DILU_KEYS is empty"

sec="DB_PASS=$SECRET1 DILU_OTHER=abcd1234 $loki_keys" ship_run -- bash -c 'echo ran'
[[ $code == 0 && $out == *"skipping secret DILU_OTHER: reserved name"* && $out != *"skipping secret DILU_LOKI"* ]]
ck $? "AC4: DILU_OTHER is still skipped with a warning"

ship_run DILU_KEYS=DILU_LOKI_TOKEN -- bash -c "$env_cmd"
ncalls
shipped stdout
[[ $code == 0 && $so == 'v:unset:unset:unset:unset:unset'* && $so != *LEAK* && $calls -ge 1 ]]
ck $? "AC4: DILU_KEYS=DILU_LOKI_TOKEN keeps the token out of the command and ships"

ship_run "DILU_KEYS=DILU_LOKI_URL,DILU_LOKI_USER DILU_LOKI_TOKEN DB_PASS" -- bash -c "$env_cmd"
shipped stdout
[[ $code == 0 && $so == 'v:unset:unset:unset:unset:unset'* && $so != *LEAK* ]]
ck $? "AC4: all three Loki keys listed in DILU_KEYS stay out of the command"

sec=DB_PASS=$SECRET1 ship_run DILU_KEYS=DB_PASS -- bash -c 'echo ran'
listed_out=$out listed_code=$code
sec=DB_PASS=$SECRET1 ship_run "DILU_KEYS=DB_PASS DILU_LOKI_URL" -- bash -c 'echo ran'
ncalls
[[ $code == 0 && $calls == 0 && $out != *"not found"* && $out == "$listed_out" && $listed_code == 0 ]]
ck $? "AC4: a Loki key listed in DILU_KEYS but missing from Bitwarden acts like an unlisted one"

sec=DB_PASS=$SECRET1 ship_run "DILU_KEYS=DB_PASS DILU_LOKI_URL DILU_LOKI_USER DILU_LOKI_TOKEN" -- bash -c 'echo ran'
ncalls
[[ $code == 0 && $calls == 0 && $out != *"not found"* && $out == "$listed_out" ]]
ck $? "AC4: all three Loki keys listed but missing: no error, shipping off"

# --- AC4: the command keeps the job's core limit, and no internal variable ---
core_cmd='echo "core:$(ulimit -Sc) dc:${DILU_CORE-unset}"'
got=$(
	ulimit -Sc 1234
	clean_env PATH="$PATH" BWS_ACCESS_TOKEN=tok FAKE_BWS_SECRETS= dilu-env bash -c "$core_cmd" 2>&1
)
[[ $got == "core:1234 dc:unset" ]]
out=$got ck $? "AC4: the command sees the job's soft core limit and no DILU_CORE"
prefix=$ship_root/dilu-core-$$
got=$(
	ulimit -Sc 1234
	clean_env PATH="$PATH" BWS_ACCESS_TOKEN=tok DILU_CORE=7 FAKE_BWS_SECRETS="$loki_keys" FAKE_CURL_DIR_PREFIX="$prefix" dilu-env bash -c "$core_cmd" 2>&1
)
shipped stdout
[[ $so == "core:1234 dc:unset" && $got != *core:* ]]
out=$got ck $? "AC4: a job-supplied DILU_CORE is ignored, and shipping keeps the limit"

# --- AC5: how curl is called ---
proxy_env=(http_proxy=http://proxy.invalid:3128 https_proxy=http://proxy.invalid:3128 HTTPS_PROXY=http://proxy.invalid:3128
	ALL_PROXY=http://proxy.invalid:3128 all_proxy=http://proxy.invalid:3128 NO_PROXY=x no_proxy=x CURL_HOME=/nonexistent
	XDG_CONFIG_HOME=/nonexistent SSLKEYLOGFILE=/nonexistent/keys CURL_CA_BUNDLE=/nonexistent/ca SSL_CERT_FILE=/nonexistent/ca SSL_CERT_DIR=/nonexistent
	OPENSSL_CONF=/nonexistent/openssl.cnf OPENSSL_MODULES=/nonexistent HOSTALIASES=/nonexistent/aliases)
ship_run "${proxy_env[@]}" -- bash -c 'echo a; echo b >&2'
ncalls
((calls >= 3))
ck $? "AC5: stdout, stderr and dilu streams each push (3 calls)"
problems=''
for ((i = 1; i <= calls; i++)); do
	rd argv "$prefix.$i.argv"
	rd env "$prefix.$i.env"
	rd selv "$prefix.$i.sel"
	rd cfg "$prefix.$i.config"
	first=${argv%%$'\n'*}
	[[ $first == -q ]] || problems+=" $i:-q-not-first"
	for tok in "$LOKI_URL" "$LOKI_USER" "$LOKI_TOKEN" grafana.net; do [[ $argv != *"$tok"* ]] || problems+=" $i:argv-holds-$tok"; done
	# curl runs under exec -c: bash itself adds PWD, OLDPWD, SHLVL and _, and nothing else may be exported.
	while IFS= read -r l; do
		[[ -z $l ]] && continue
		v=${l#declare -x }
		v=${v%%=*}
		case $v in PWD | OLDPWD | SHLVL | _) ;; *) problems+=" $i:env-has-$v" ;; esac
	done <<<"$env"
	[[ $env != *"$LOKI_TOKEN"* && $env != *"$LOKI_USER"* ]] || problems+=" $i:env-leak"
	for v in http_proxy https_proxy HTTPS_PROXY ALL_PROXY all_proxy NO_PROXY no_proxy CURL_HOME XDG_CONFIG_HOME SSLKEYLOGFILE CURL_CA_BUNDLE SSL_CERT_FILE SSL_CERT_DIR LC_ALL; do
		[[ $selv == *"$v unset"* ]] || problems+=" $i:$v-set"
	done
	[[ $cfg == *"url = \"$LOKI_URL\""* && $cfg == *"user = \"$LOKI_USER:$LOKI_TOKEN\""* ]] || problems+=" $i:config"
	for f in -L -k --insecure -v --trace --trace-ascii --location --verbose; do argv_has "$prefix.$i.argv" "$f" && problems+=" $i:has$f"; done
	for p in "--noproxy *" "--proto =https" "--proto-redir =https" "--max-redirs 0" "--connect-timeout 10" "--max-time 30" "--cacert /etc/ssl/certs/ca-certificates.crt"; do
		argv_pair "$prefix.$i.argv" "${p%% *}" "${p#* }" || problems+=" $i:missing-$p"
	done
	for f in --globoff --tlsv1.2 --silent; do argv_has "$prefix.$i.argv" "$f" || problems+=" $i:missing$f"; done
	kfile=''
	prev=''
	while IFS= read -r l; do
		if [[ $prev == -K ]]; then kfile=$l; fi
		prev=$l
	done <"$prefix.$i.argv"
	[[ $kfile =~ ^/(dev/fd|proc/[a-z0-9]+/fd)/[0-9]+$ ]] || problems+=" $i:K-not-a-pipe($kfile)"
done
[[ -z $problems ]]
out=$problems ck $? "AC5: every curl call: -q first, hardened flags, no secret in argv or env, empty environment (nothing planted by the job survives), config on a pipe"

# --- AC6: nothing readable from /proc ---
scan_head=$(printf 'tok="%s""%s"; nm="DILU_LO""KI_"\n' "${LOKI_TOKEN:0:4}" "${LOKI_TOKEN:4}")
scan_body='leak=0 saw=0 n=0
for f in /proc/[0-9]*/environ /proc/[0-9]*/cmdline; do
	[[ -r $f ]] || continue
	n=$((n + 1))
	while IFS= read -r -d "" e; do
		if [[ $e == *"$tok"* || $e == *"$nm"* ]]; then echo "LEAK $f"; leak=1; break; fi
		if [[ $e == FAKE_CURL_DIR_PREFIX=* ]]; then saw=1; fi
	done 2>/dev/null <"$f"
done
[[ -e /proc/self/fd/8 ]] && echo "LEAK fd8"
[[ -e /dev/fd/8 ]] && echo "LEAK devfd8"
[[ -e /proc/self/fd/4 || -e /dev/fd/4 ]] && echo "LEAK fd4"
[[ -r /proc/$PPID/environ && -r /proc/$PPID/cmdline ]] && echo ppid-readable
echo "scan-done leak=$leak saw=$saw scanned>2=$((n > 2))"'
for dk in '' DB_PASS DILU_LOKI_TOKEN; do
	ship_run "DILU_KEYS=$dk" -- bash -c "$scan_head"$'\n'"$scan_body"
	shipped stdout
	[[ $code == 0 && $so != *LEAK* && $so == *ppid-readable* && $so == *'scan-done leak=0 saw=1 scanned>2=1'* ]]
	ck $? "AC6: /proc environ and cmdline hold no DILU_LOKI_ name or token, no fd 8 (DILU_KEYS='$dk')"
done

# --- AC7: masking on the console and in every body ---
ship_run -- bash -c 'echo "pre $DB_PASS post"; echo "x $API_KEY" >&2'
gather
entries stdout
o_e=${etx[0]-none}
entries stderr
[[ $code == 0 && $out != *post* && $out != *'x ***'* && $out != *"$SECRET1"* && $out != *"$SECRET2"* ]]
ck $? "AC7: with shipping on, single-line secret lines stay off the console, masked or not"
[[ $allb != *"$SECRET1"* && $allb != *"$SECRET2"* && $alla != *"$SECRET1"* && $o_e == 'pre *** post' && ${etx[0]-none} == 'x ***' ]]
ck $? "AC7: single-line secrets are *** in the stdout and stderr bodies and in no argv"

sec="ML=line-one-AAAA\nline-two-BBBB $loki_keys" ship_run FAKE_BWS_ESCAPES=1 -- bash -c 'echo "a:line-one-AAAA"; echo "b:line-two-BBBB" >&2'
gather
shipped stdout
o_e=${etx[0]-none}
shipped stderr
[[ $code == 0 && $out != *'a:'* && $out != *'b:'* && $out != *line-one-AAAA* && $out != *line-two-BBBB* && $o_e == 'a:***' && ${etx[0]-none} == 'b:***' && $allb != *line-one-AAAA* && $allb != *line-two-BBBB* ]]
ck $? "AC7: each line of a multi-line secret is masked in the bodies and absent from the console"

ship_run GITHUB_ACTIONS=true -- bash -c 'echo "t1=glc_Tok3nValueABC"; echo "t2=glc_Tok3nValueABC" >&2'
gather
entries stdout
[[ $code == 0 && $out != *t1=* && $out != *t2=* && $out == *"::add-mask::$LOKI_TOKEN"* && $allb != *"$LOKI_TOKEN"* && $alla != *"$LOKI_TOKEN"* && ${etx[0]-none} == 't1=***' ]]
ck $? "AC7: the Loki token is masked in bodies, off the console, and GitHub gets ::add-mask:: for it"

pad131070=$(printf '%131070s' '')
pad131070=${pad131070// /a}
# shellcheck disable=SC2016
ship_run -- bash -c 'pad=$(printf "%131070s" ""); pad=${pad// /a}; printf "%s%s\n" "$pad" "$DB_PASS"'
gather
entries stdout
[[ $code == 0 && ${#out} -lt 500 && $out != *aaaa* && $out != *s3cr3t* ]]
ck $? "AC7: a secret straddling byte 131072 never reaches the console"
[[ $allb != *"$SECRET1"* && $allb != *s3cr3t* && ${etx[0]-none} == "${pad131070}**"' [truncated]' ]]
ck $? "AC7: a secret straddling byte 131072 is masked before the cut in the body"

# shellcheck disable=SC2016
ship_run -- bash -c 'printf "%s" "${DB_PASS:0:8}"; s=$SECONDS; while ((SECONDS - s < 7)); do :; done; printf "%s\n" "${DB_PASS:8}"'
gather
entries stdout
[[ $code == 0 && $out != *'***'* && $out != *"$SECRET1"* && $out != *s3cr3t* && $allb != *s3cr3t* && $allb != *value-one* && ${etx[0]-none} == '***' ]]
ck $? "AC7: a secret split across a read timeout is masked in the body and absent from the console"

# A skipped secret's name holds a loaded secret's value, so the warning on the dilu stream needs the mask.
sec="lower_abcdefgh=zzzz9999 DB_PASS=abcdefgh $loki_keys" ship_run -- bash -c 'echo ran'
gather
body_of dilu
[[ $code == 0 && $sb == *'skipping secret lower_***'* && $allb != *abcdefgh* ]]
ck $? "AC7: a load warning on the dilu stream is masked"

# --- AC8: streams and labels ---
ship_run -- bash -c 'echo a; echo b >&2'
entries stdout
o_n=${#etx[@]} o_t=${etx[0]-none}
body_of stdout
o_b=$sb
entries stderr
e_n=${#etx[@]} e_t=${etx[0]-none}
body_of stderr
e_b=$sb
[[ $code == 0 && $o_n == 1 && $o_t == a && $e_n == 1 && $e_t == b && $o_b == *'"job":"dilu"'* && $e_b == *'"job":"dilu"'* && $o_b != *'"stream":"stderr"'* ]]
ck $? "AC8: a on stdout and b on stderr ship as two streams, each with job=dilu"
[[ $o_b != *'"repo"'* && $o_b != *'"ci_job"'* && $o_b != *'"run_id"'* ]]
ck $? "AC8: labels whose variables are unset are omitted"

ship_run GITHUB_REPOSITORY=own/repo GITHUB_JOB=build GITHUB_RUN_ID=123 -- bash -c 'echo a; echo b >&2'
problems=''
for s in stdout stderr dilu; do
	body_of $s
	[[ $sb == *'"repo":"own/repo"'* && $sb == *'"ci_job":"build"'* && $sb == *'"run_id":"123"'* && $sb == *'"job":"dilu"'* ]] || problems+=" $s"
done
[[ -z $problems ]]
out=$problems ck $? "AC8: GitHub variables become repo, ci_job and run_id on every stream"

ship_run CI_PROJECT_PATH=grp/proj CI_JOB_NAME=test CI_PIPELINE_ID=456 -- bash -c 'echo a; echo b >&2'
problems=''
for s in stdout stderr dilu; do
	body_of $s
	[[ $sb == *'"repo":"grp/proj"'* && $sb == *'"ci_job":"test"'* && $sb == *'"run_id":"456"'* ]] || problems+=" $s"
done
[[ -z $problems ]]
out=$problems ck $? "AC8: GitLab variables map to the same labels"

ship_run GITHUB_REPOSITORY=own/repo CI_PROJECT_PATH=grp/proj GITHUB_JOB= CI_JOB_NAME=test -- bash -c 'echo a'
body_of stdout
[[ $sb == *'"repo":"own/repo"'* && $sb != *grp/proj* && $sb == *'"ci_job":"test"'* ]]
ck $? "AC8: GitHub wins over GitLab, and an empty variable falls back to the other vendor"

ship_run 'GITHUB_JOB=a"b\c
d' -- bash -c 'echo a'
gather
body_of stdout
[[ $code == 0 && ( $sb == *'"ci_job":"a\"b\\c\nd"'* || $sb == *'"ci_job":"a\"b\\c\u000ad"'* ) && $allb != *'"ci_job":"a"'* ]]
ck $? "AC8: quotes, backslash and newline in GITHUB_JOB are escaped in the label"
nl_count=${allb//[!$'\n']/}
((${#nl_count} == calls))
ck $? "AC8: bodies hold no raw newline (one trailing newline per body only from the test's join)"

ship_run 'GITHUB_JOB=x","evil":"1' -- bash -c 'echo a'
body_of stdout
[[ $sb == *'"ci_job":"x\",\"evil\":\"1"'* && $sb != *'"evil":"1"'* ]]
ck $? "AC8: a label value cannot inject another label"

# --- AC9: timestamps ---
ship_run -- bash -c 'echo same; echo same; echo same; echo same >&2; echo same >&2'
problems=''
for s in stdout stderr; do
	entries $s
	((${#ets[@]} >= 2)) || problems+=" $s:count"
	for ((i = 0; i < ${#ets[@]}; i++)); do
		[[ ${ets[i]} =~ ^[0-9]{19}$ ]] || problems+=" $s:fmt($i)"
		if ((i > 0 && 10#${ets[i]} <= 10#${ets[i - 1]})); then problems+=" $s:order($i)"; fi
	done
done
entries stdout
((${#ets[@]} == 3)) || problems+=" stdout-lines"
[[ -z $problems ]]
out=$problems ck $? "AC9: three identical lines get 19-digit timestamps, strictly increasing"

ship_run -- bash -c 'for i in {1..300}; do echo same; done'
entries stdout
problems=''
((${#ets[@]} == 300)) || problems+=" count=${#ets[@]}"
for ((i = 1; i < ${#ets[@]}; i++)); do
	if ((10#${ets[i]} <= 10#${ets[i - 1]})); then
		problems+=" order($i)"
		break
	fi
done
[[ -z $problems ]]
out=$problems ck $? "AC9: 300 identical lines in a burst stay strictly increasing"

# --- AC10: the dilu stream and the final line ---
sec="LD_PRELOAD=evil-value DB_PASS=$SECRET1 $loki_keys" ship_run -- bash -c 'echo out; exit 3'
shipped_out=$out shipped_code=$code
entries dilu
lastx; last=$lt
sec="LD_PRELOAD=evil-value DB_PASS=$SECRET1" ship_run -- bash -c 'echo out; exit 3'
off_out=$out
[[ $shipped_code == 3 && $last == 'dilu-env: command exited with status 3' && ${etx[0]-none} == *'skipping secret LD_PRELOAD: reserved name'* ]]
ck $? "AC10: the load warning and the final status line ship on the dilu stream, in that order"
out=$shipped_out code=$shipped_code
[[ $off_out == *$'\n'out && $shipped_out == "${off_out%$'\n'out}"$'\n'"$ptr"$'\n''dilu-env: command exited with status 3' ]]
ck $? "AC10: console equals today's output minus the command's line, plus the pointer and the final line"

ship_run -- bash -c 'echo out'
entries dilu
lastx
[[ $code == 0 && $lt == 'dilu-env: command exited with status 0' && $out == "$ptr"$'\n''dilu-env: command exited with status 0' ]]
ck $? "AC10: the final line is shipped and printed for a command that exits 0, after the pointer and nothing else"

# --- AC11: every push succeeds ---
ship_run -- bash -c 'echo a; echo b >&2'
ncalls
[[ $code == 0 && $calls == 3 && $out != *"push failed"* && $out == *'dilu-env: command exited with status 0'* ]]
ck $? "AC11: command 0 and every push 204: exit 0, one push per stream"

# --- AC12: a push fails for good ---
# fail_case CODES EXPECTED_MESSAGE: command exits 0, then 3; the command must run once.
fail_case() {
	local want=$2 n marker m
	for n in 0 3; do
		marker=$ship_root/dilu-marker-$$-$ship_n-$n
		: >"$marker"
		# shellcheck disable=SC2016
		ship_run "FAKE_CURL_CODES=$1" -- bash -c 'printf x >>"$1"; echo hello; exit "$2"' _ "$marker" "$n"
		rd m "$marker"
		local want_code=69 want_status=0
		if ((n != 0)); then want_code=$n want_status=$n; fi
		[[ $code == "$want_code" && $out != *hello* && $out == *"dilu-env: loki push failed: $want"* && $out == *"dilu-env: command exited with status $want_status"* && ${#m} == 1 ]] &&
			[[ $out != *"$LOKI_TOKEN"* && $out != *"$LOKI_USER"* && $out != *"$LOKI_URL"* ]]
		ck $? "AC12: push result '$1', command exit $n: exit $want_code, '$want' reported, command ran once, final line status $want_status"
	done
}
fail_case 400 'HTTP 400'
fail_case 302 'HTTP 302 (DILU_LOKI_URL must be the Loki URL'
fail_case exit:7 'curl exit 7'
fail_case exit:127 'curl exit 127'

ship_run FAKE_CURL_CODES=abc -- bash -c 'echo hello'
[[ $code == 69 && $out != *hello* && $out == *'dilu-env: loki push failed: curl exit'* && $out != *abc* && $out == *'status 0'* ]]
ck $? "AC12: a response that is not a three-digit status is a failed push, the body text is not printed"

ship_run FAKE_CURL_CODES='400 204' -- bash -c 'echo err >&2'
[[ $code == 69 && $out == *'loki push failed: HTTP 400'* && $out == *'status 0'* && $out != *'status 69'* ]]
ck $? "AC12: a failed stderr push alone fails a command that exited 0 with 69"

# A stream whose push failed makes no further pushes: 600 KB would otherwise flush two or three times.
# shellcheck disable=SC2016
ship_run FAKE_CURL_CODES=400 -- bash -c 'pad=$(printf "%60s" ""); for ((i = 1; i <= 8800; i++)); do printf "L%06d %s\n" "$i" "$pad"; done'
ncalls
[[ $code == 69 && $calls == 2 && $out != *L0* && $out == *'loki push failed: HTTP 400'* ]]
ck $? "AC12: after a failed push the stream stops shipping (2 calls) and the rest is dropped, not printed"

ship_run -- bash -c 'exit 199'
[[ $code == 199 && $out == *'dilu-env: command exited with status 199' ]]
ck $? "AC12: a command exiting 199 with shipping fine exits 199, final line shows 199"

ship_run FAKE_CURL_CODES=400 -- bash -c 'exit 199'
[[ $code == 199 && $out == *'dilu-env: command exited with status 199' && $out == *'loki push failed: HTTP 400'* ]]
ck $? "AC12: a command exiting 199 with a failed push still exits 199"

ship_run -- bash -c 'exit 69'
[[ $code == 69 && $out == *'dilu-env: command exited with status 69' && $out != *'loki push failed'* ]]
ck $? "AC12: a command's own 69 shows status 69 and no push failure"

# --- AC13: retry once ---
retry_case() {
	local codes=$1 want_calls=$2 want_code=$3 msg=$4
	ship_run "FAKE_CURL_CODES=$codes" -- bash -c ':'
	ncalls
	[[ $code == "$want_code" && $calls == "$want_calls" && $out == *"$msg"* ]]
	ck $? "AC13: push results '$codes': $want_calls call(s), exit $want_code"
}
retry_case '503 204' 2 0 'status 0'
retry_case '429 204' 2 0 'status 0'
retry_case 'exit:28 204' 2 0 'status 0'
retry_case '503 503' 2 69 'loki push failed: HTTP 503'
retry_case 'exit:28 exit:28' 2 69 'loki push failed: curl exit 28'
retry_case '400' 1 69 'loki push failed: HTTP 400'
retry_case '401' 1 69 'loki push failed: HTTP 401'
retry_case '413' 1 69 'loki push failed: HTTP 413'
retry_case '204' 1 0 'status 0'

ship_run FAKE_CURL_CODES='503 204' -- bash -c ':'
rd b1 "$prefix.1.body"
rd b2 "$prefix.2.body"
[[ -n $b1 && $b1 == "$b2" && $out != *'push failed'* ]]
ck $? "AC13: the retry sends the same body and a recovered push prints no failure"

# --- AC14: the command kills itself ---
# shellcheck disable=SC2016
ship_run -- bash -c 'echo before; kill -9 $$'
entries stdout
first_o=${etx[0]-none}
entries dilu
lastx
[[ $code == 137 && $first_o == before && $lt == 'dilu-env: command exited with status 137' && $out == *'dilu-env: command exited with status 137' ]]
ck $? "AC14: SIGKILL of the command ships status 137, flushes earlier lines, exits 137"

# --- AC15: empty output, no trailing newline ---
ship_run -- bash -c ':'
ncalls
body_of dilu
have_dilu=$?
body_of stdout
have_stdout=$?
body_of stderr
have_stderr=$?
[[ $code == 0 && $calls == 1 && $have_dilu == 0 && $have_stdout != 0 && $have_stderr != 0 ]]
ck $? "AC15: no output pushes only the dilu stream"

ship_run -- bash -c 'printf x'
entries stdout
[[ $code == 0 && ${#etx[@]} == 1 && ${etx[0]} == x && $out == "$ptr"$'\n''dilu-env: command exited with status 0' ]]
ck $? "AC15: x without a trailing newline ships the line x and is not printed"

ship_run -- bash -c 'printf "a\nx"'
entries stdout
[[ ${#etx[@]} == 2 && ${etx[0]} == a && ${etx[1]} == x ]]
ck $? "AC15: an unterminated last line follows a complete one"

ship_run -- bash -c 'printf "a\n"'
entries stdout
[[ ${#etx[@]} == 1 && ${etx[0]} == a ]]
ck $? "AC15: a final newline does not add an empty entry"

ship_run -- bash -c 'printf "y" >&2'
entries stderr
[[ ${#etx[@]} == 1 && ${etx[0]-none} == y ]]
ck $? "AC15: an unterminated stderr line ships too"

ship_run -- bash -c 'printf "\n\nz\n"'
entries stdout
[[ ${#etx[@]} == 3 && -z ${etx[0]} && -z ${etx[1]} && ${etx[2]} == z ]]
ck $? "AC15: blank lines ship as empty entries"

# --- AC16: the 131,072 byte cut ---
pad131071=${pad131070}a
pad131072=${pad131070}aa
for lcv in '' C.UTF-8; do
	lc=()
	if [[ -n $lcv ]]; then lc=("LC_ALL=$lcv"); fi
	tag="LC_ALL='$lcv'"

	# shellcheck disable=SC2016
	ship_run "${lc[@]}" -- bash -c 'pad=$(printf "%131072s" ""); printf "%s\n" "${pad// /a}"'
	entries stdout
	[[ $code == 0 && ${#etx[@]} == 1 && ${etx[0]} == "$pad131072" ]]
	ck $? "AC16: a 131072 byte line ships intact ($tag)"

	# shellcheck disable=SC2016
	ship_run "${lc[@]}" -- bash -c 'pad=$(printf "%131073s" ""); printf "%s\n" "${pad// /a}"'
	entries stdout
	[[ $code == 0 && ${#etx[@]} == 1 && ${etx[0]} == "$pad131072"' [truncated]' && ${#out} -lt 500 ]]
	ck $? "AC16: a 131073 byte line ships 131072 bytes plus [truncated], the console shows none of it ($tag)"

	# shellcheck disable=SC2016
	ship_run "${lc[@]}" -- bash -c 'pad=$(printf "%131071s" ""); printf "%s\xc3\xa9\n" "${pad// /a}"'
	entries stdout
	[[ $code == 0 && ${#etx[@]} == 1 && ${etx[0]} == "$pad131071"'� [truncated]' ]]
	ck $? "AC16: a cut inside a multi-byte character replaces the high byte ($tag)"

	# shellcheck disable=SC2016
	ship_run "${lc[@]}" -- bash -c 'pad=$(printf "%131070s" ""); printf "%s\xc3\xa9\n" "${pad// /a}"'
	entries stdout
	[[ $code == 0 && ${#etx[@]} == 1 && ${etx[0]} == "${pad131070}é" ]]
	ck $? "AC16: a valid multi-byte character ending exactly at byte 131072 ships intact ($tag)"
done

# --- AC17: escaping ---
esc_cmd='printf "%s\n" "q\"q" "b\\b"; printf "a\tb\n"; printf "a\x01b\n"; printf "a\x1bb\n"; printf "caf\xc3\xa9\n"
printf "\xff\n"; printf "\xc3\xa9\xff\n"; printf "\xf0\x9f\x98\x80\n"; printf "a\rb\n"'
esc_want=('q\"q' 'b\\b' 'a\tb' 'a\u0001b' 'a\u001bb' 'café' '�' '���' '😀')
for lcv in '' C.UTF-8; do
	lc=()
	if [[ -n $lcv ]]; then lc=("LC_ALL=$lcv"); fi
	ship_run "${lc[@]}" -- bash -c "$esc_cmd"
	entries stdout
	problems=''
	((${#etx[@]} == 10)) || problems+=" count=${#etx[@]}"
	for ((i = 0; i < ${#esc_want[@]}; i++)); do
		[[ ${etx[i]-none} == "${esc_want[i]}" ]] || problems+=" line$((i + 1)):'${etx[i]-none}'"
	done
	[[ ${etx[9]-none} == 'a\rb' || ${etx[9]-none} == 'a\u000db' ]] || problems+=" line10:'${etx[9]-none}'"
	[[ $code == 0 && $out != *$'caf\xc3\xa9'* && $out != *$'\xff'* && $out == "$ptr"$'\n''dilu-env: command exited with status 0' ]] || problems+=" console"
	[[ -z $problems ]]
	out=$problems ck $? "AC17: quote, backslash, tab, 0x01, ESC, é, 0xFF, é+0xFF, emoji and CR escape exactly (LC_ALL='$lcv')"
done

# --- AC17: a line stays under Grafana's 256 KB after escaping ---
# 131072 bytes of 0xFF become 393216 bytes of U+FFFD and of 0x01 become 786432 bytes of \u0001, so the cut
# has to apply to the escaped text. The entry text is measured in bytes.
for kind in '\xff' '\x01' '\"'; do
	# shellcheck disable=SC2016
	ship_run -- bash -c 'printf "$1%.0s" {1..131072}; echo' _ "$kind"
	entries stdout
	esc_bytes=$(
		LC_ALL=C
		echo "${#etx[0]}"
	)
	[[ $code == 0 && $out != *"push failed"* && ${#etx[@]} == 1 && $esc_bytes -lt 240001 && $esc_bytes -gt 1000 && ${etx[0]} == *" [truncated]" ]]
	out="bytes=$esc_bytes code=$code" ck $? "AC17: 131072 bytes of $kind escape to under 240000 bytes, end in [truncated] and push fine"
done

# --- AC18: 2 MiB across many lines ---
exp=''
for ((i = 1; i <= 31000; i++)); do printf -v line 'L%06d %60s\n' "$i" ''; exp+=$line; done
# shellcheck disable=SC2016
ship_run -- bash -c 'pad=$(printf "%60s" ""); for ((i = 1; i <= 31000; i++)); do printf "L%06d %s\n" "$i" "$pad"; done'
gather
entries stdout
joined=''
for t in "${etx[@]}"; do joined+=$t$'\n'; done
biggest=0
for ((i = 1; i <= calls; i++)); do
	rd b "$prefix.$i.body"
	if ((${#b} > biggest)); then biggest=${#b}; fi
done
[[ $code == 0 && $out == "$ptr"$'\n''dilu-env: command exited with status 0' ]]
ck $? "AC18: 2 MiB of output stays off the console"
[[ $nb -ge 7 && $biggest -le 1048576 ]]
out="bodies=$nb biggest=$biggest" ck $? "AC18: the stdout stream takes at least 7 pushes, every body at most 1 MiB"
[[ $joined == "$exp" ]]
ck $? "AC18: every line is shipped once and in order"

# --- AC19: a quiet command still gets its line pushed ---
# shellcheck disable=SC2016
ship_run -- bash -c 'echo first; t0=$EPOCHSECONDS
while [[ ! -s $FAKE_CURL_DIR_PREFIX.1.body ]]; do if ((EPOCHSECONDS - t0 > 30)); then echo TIMEOUT; exit 9; fi; done
echo "waited=$((EPOCHSECONDS - t0))"'
rd b1 "$prefix.1.body"
shipped stdout
waited=${so#*waited=}
waited=${waited%%$'\n'*}
# EPOCHSECONDS counts whole seconds, so a push at 5.0 s can read as 6.
[[ $code == 0 && $so != *TIMEOUT* && $out != *waited* && $waited =~ ^[0-9]+$ && $waited -le 6 && $b1 == *'"first"]]'* ]]
ck $? "AC19: a printed line is pushed within 5 seconds while the command still runs (waited=$waited)"

# --- AC20: run mode fails closed ---
ship_run DILU_SHIP=1 -- --dilu-run bash -c 'echo ran'
ncalls
[[ $code == 70 && $out == *'loki handoff failed'* && $out != *ran* && $calls == 0 ]]
ck $? "AC20: DILU_SHIP=1 with no fd 8 exits 70 before the command"

ship_run DILU_SHIP=1 -- --dilu-run bash -c 'echo ran' 8< <(printf '%s\n' "$LOKI_URL" "$LOKI_USER")
[[ $code == 70 && $out == *'loki handoff failed'* && $out != *ran* ]]
ck $? "AC20: fd 8 holding only two lines exits 70"

ship_run DILU_SHIP=1 -- --dilu-run bash -c 'echo ran' 8< <(printf '%s\n' "$LOKI_URL" '' "$LOKI_TOKEN")
[[ $code == 70 && $out == *'loki handoff failed'* && $out != *ran* ]]
ck $? "AC20: an empty user line exits 70"

ship_run DILU_SHIP=1 -- --dilu-run bash -c 'echo ran' 8< <(printf '%s\n' "$LOKI_URL" "$LOKI_USER" '')
[[ $code == 70 && $out == *'loki handoff failed'* && $out != *ran* ]]
ck $? "AC20: an empty token line exits 70"

ship_run DILU_SHIP=1 -- --dilu-run bash -c 'echo ran' 8< <(printf '%s\n' '' "$LOKI_USER" "$LOKI_TOKEN")
[[ $code == 70 && $out == *'loki handoff failed'* && $out != *ran* ]]
ck $? "AC20: an empty URL line exits 70"

ship_run DILU_SHIP=1 -- --dilu-run bash -c 'echo "ran ship=${DILU_SHIP-unset}"; [[ -e /dev/fd/8 ]] && echo fd8-open; true' 8< <(printf '%s\n' "$LOKI_URL" "$LOKI_USER" "$LOKI_TOKEN")
ncalls
shipped stdout
[[ $code == 0 && $so == 'ran ship=unset' && $out != *'ran ship'* && $calls -ge 1 ]]
ck $? "AC20: three good lines on fd 8 ship, and the command sees no DILU_SHIP and no fd 8"

sec=DB_PASS=$SECRET1 ship_run DILU_SHIP=1 -- bash -c 'echo "ship=${DILU_SHIP-unset}"'
ncalls
[[ $code == 0 && $out == 'ship=unset' && $calls == 0 ]]
ck $? "AC20: a job-exported DILU_SHIP=1 with no Loki keys runs the command with shipping off"

ship_run DILU_SHIP=1 -- bash -c 'echo "ship=${DILU_SHIP-unset}"'
ncalls
shipped stdout
[[ $code == 0 && $so == 'ship=unset' && $out != *ship=* && $calls -ge 1 ]]
ck $? "AC20: a job-exported DILU_SHIP=1 with the keys present still ships and hides the signal"

# --- AC21: the per-stream cap ---
# $CAPPED runs dilu-env with the 32 MiB cap lowered to 256 KiB (tests/fake/dilu-env-cap).
ship_n=$((ship_n + 1))
prefix=$ship_root/dilu-t$$-$ship_n
printf '%s\n' "DB_PASS=$SECRET1 $loki_keys" >"$prefix.secrets"
# shellcheck disable=SC2016
out=$(clean_env PATH="$PATH" BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS_FILE=$prefix.secrets" "FAKE_CURL_DIR_PREFIX=$prefix" "$CAPPED" \
	bash -c 'pad=$(printf "%60s" ""); for ((i = 1; i <= 8800; i++)); do printf "L%06d %s\n" "$i" "$pad"; done' 2>&1)
code=$?
entries stdout
shipped=0
for t in "${etx[@]}"; do shipped=$((shipped + ${#t})); done
entries dilu
dropped_n=0 dropped_lines=0
for t in "${etx[@]}"; do
	if [[ $t == *dropped\ *\ bytes* ]]; then
		dropped_lines=$((dropped_lines + 1))
		dropped_n=${t##*dropped }
		dropped_n=${dropped_n%% *}
	fi
done
[[ $code == 0 && $out == "$ptr"$'\n''dilu-env: command exited with status 0' ]]
ck $? "AC21: past the cap the console stays free of command output and the step exits 0"
[[ $shipped -gt 100000 && $shipped -le 262144 ]]
out="shipped=$shipped" ck $? "AC21: the stdout stream ships about the cap (256 KiB here) and no more"
[[ $dropped_lines == 1 && $dropped_n =~ ^[0-9]+$ && $dropped_n -gt 100000 && $dropped_n -lt 610000 ]]
out="lines=$dropped_lines n=$dropped_n" ck $? "AC21: one dilu line reports the dropped byte count"

# --- AC22: with shipping on, command output goes to Loki only ---
# The pointer line names the stream to query; run_id appears only when the run id is all digits.
ship_run -- bash -c 'echo to-out; echo to-err >&2'
shipped stdout
o_e=$so
shipped stderr
[[ $code == 0 && $out == "$ptr"$'\n''dilu-env: command exited with status 0' && $o_e == to-out && $so == to-err ]]
ck $? "AC22: stdout and stderr lines are off the console and in their bodies, the pointer has no run_id"

ship_run GITHUB_RUN_ID=123 -- bash -c 'echo to-out; echo to-err >&2'
[[ $code == 0 && $out == "${ptr_id}123\"}"$'\n''dilu-env: command exited with status 0' ]]
ck $? "AC22: a digit GITHUB_RUN_ID puts run_id in the pointer"

ship_run CI_PIPELINE_ID=456 -- bash -c 'echo to-out'
[[ $code == 0 && $out == "${ptr_id}456\"}"$'\n''dilu-env: command exited with status 0' ]]
ck $? "AC22: CI_PIPELINE_ID is the fallback run id"

ship_run GITHUB_RUN_ID= CI_PIPELINE_ID=456 -- bash -c 'echo to-out'
[[ $code == 0 && $out == "${ptr_id}456\"}"$'\n''dilu-env: command exited with status 0' ]]
ck $? "AC22: an empty GITHUB_RUN_ID falls back to CI_PIPELINE_ID"

for bad_id in abc 12a '1 2' '12"}x' '-5'; do
	ship_run "GITHUB_RUN_ID=$bad_id" -- bash -c 'echo to-out'
	[[ $code == 0 && $out == "$ptr"$'\n''dilu-env: command exited with status 0' ]]
	ck $? "AC22: GITHUB_RUN_ID='$bad_id' is not a run id, the pointer has none"
done

# After a failed push the rest of the stream is dropped: the console shows the failure and the status only.
ship_run FAKE_CURL_CODES=400 -- bash -c 'echo to-out; echo to-err >&2; exit 3'
[[ $code == 3 && $out != *to-out* && $out != *to-err* && $out == *"$ptr"* && $out == *'dilu-env: loki push failed: HTTP 400'* && $out == *'dilu-env: command exited with status 3' ]]
ck $? "AC22: after a failed push the command's lines are dropped, the failure and final status lines print"

# Shipping off keeps today's console: command output masked, no pointer.
sec="DB_PASS=$SECRET1" ship_run -- bash -c 'echo "o:$DB_PASS"; echo "e:$DB_PASS" >&2'
ncalls
[[ $code == 0 && $calls == 0 && $out == *'o:***'* && $out == *'e:***'* && $out != *"$SECRET1"* && $out != *'Grafana Loki only'* && $out != *'command exited'* ]]
ck $? "AC22: shipping off prints the masked command output and no pointer"

# --- dilu-gcp-ssh: usage errors before any network use ---
gcp_dummy=(GCP_PROJECT_ID=placeholder-project GCP_ZONE=us-central1-a GCP_VM_NAME=placeholder-vm)

out=$(clean_env PATH="$PATH" dilu-gcp-ssh 2>&1)
code=$?
[[ $code == 200 && $out == *'error[usage]'* && $out == *'--command'* ]]
ck $? "gcp-ssh usage: no arguments exits 200 and names --command"

out=$(clean_env PATH="$PATH" "${gcp_dummy[@]}" dilu-gcp-ssh --command x 2>&1)
code=$?
[[ $code == 200 && $out == *'GCP_SA_KEY'* && $out != *placeholder-project* && $out != *us-central1-a* && $out != *placeholder-vm* ]]
ck $? "gcp-ssh names variable: unset GCP_SA_KEY exits 200, names it, prints no other value"

run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=GCP_SA_KEY=not-json GCP_PROJECT_ID=placeholder-project GCP_ZONE=us-central1-a GCP_VM_NAME=placeholder-vm" \
	"DILU_KEYS=GCP_SA_KEY,GCP_PROJECT_ID,GCP_ZONE,GCP_VM_NAME" -- dilu-gcp-ssh --command x
[[ $code == 200 && $out == *'GCP_SA_KEY'* && $out != *not-json* ]]
ck $? "gcp-ssh under dilu-env: exit 200 passes through"


# --- dilu-ssh: usage errors before any network use (docs/plans/dilu-ssh AC 3, 4, 5, 7, 12) ---
ssh_pin="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" # no host has this key
ssh_args=(--host 192.0.2.7 --user placeholder-user --command true)
ssh_secret=placeholder-pass-7c1

# dssh ENV... -- ARG...: the real binary with only those variables, sets $out and $code.
dssh() {
	local vars=()
	while [[ $1 != -- ]]; do vars+=("$1"); shift; done
	shift
	out=$(clean_env PATH="$PATH" "${vars[@]}" dilu-ssh "$@" 2>&1)
	code=$?
}
# ssh_usage NAME: exit 200, a usage line naming NAME, and none of the values.
ssh_usage() {
	[[ $code == 200 && $out == 'dilu-ssh: error[usage]: '*"$1"* && $out != *192.0.2.7* && $out != *placeholder-user* && $out != *"$ssh_secret"* && $out != *proxy.invalid* ]]
}

dssh --
ssh_usage --host
ck $? "dilu-ssh usage: no arguments exits 200 and names --host"

dssh -- "${ssh_args[@]}"
ssh_usage DILU_SSH_PASSWORD
ck $? "dilu-ssh usage: unset DILU_SSH_PASSWORD exits 200, names it, prints no value"

dssh "DILU_SSH_PASSWORD=$ssh_secret" -- "${ssh_args[@]}"
ssh_usage DILU_SSH_HOST_KEY
ck $? "dilu-ssh usage: unset DILU_SSH_HOST_KEY exits 200, names it, prints no value"

dssh "DILU_SSH_PASSWORD=$ssh_secret" "DILU_SSH_HOST_KEY=$ssh_pin" ALL_PROXY=http://proxy.invalid:3128 -- "${ssh_args[@]}"
ssh_usage ALL_PROXY
ck $? "dilu-ssh usage: a job's own HTTP ALL_PROXY exits 200 and names it"

dssh "DILU_SSH_PASSWORD=$ssh_secret" "DILU_SSH_HOST_KEY=$ssh_pin" -- "${ssh_args[@]}" --password "$ssh_secret"
ssh_usage ''
ck $? "dilu-ssh usage: there is no --password flag and its value is not echoed"

run_env "${base[@]}" -- dilu-ssh
[[ $code == 200 && $out == *'error[usage]'* ]]
ck $? "dilu-ssh under dilu-env: exit 200 passes through"

# The spec's step in proxy mode: Bitwarden names mapped to DILU_SSH_*, dilu-env's own ALL_PROXY. The fake
# daemon serves no SOCKS5, so a 203 shows dilu-ssh accepted everything the step handed it. Takes 30 s.
# The pin is a step variable because the fake Bitwarden cannot hold a value with a space.
sec="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY HOST_SSH_USER=placeholder-user HOST_SSH_PASSWORD=$ssh_secret HOST_TAILSCALE_IP=192.0.2.7" \
	ts_run "SSH_PIN=$ssh_pin" -- bash -c 'DILU_SSH_PASSWORD=$HOST_SSH_PASSWORD DILU_SSH_HOST_KEY=$SSH_PIN \
		dilu-ssh --host "$HOST_TAILSCALE_IP" --port "${HOST_SSH_PORT:-22}" --user "$HOST_SSH_USER" --command "bash -s" </dev/null'
[[ $code == 203 && $out == "$tsline"$'\n''dilu-ssh: error[tunnel]: '* && $out != *"$ssh_secret"* && $out != *192.0.2.7* ]] && no_ts_proc
ck $? "dilu-ssh: the spec's proxy-mode step reaches the connect stage"

# --- Tailnet ---
ts_control
if ((ts_ok)); then pass "ts-AC1: control: a step with the key joins, runs the command and stops the daemon"; else fail "ts-AC1: control: a step with the key joins, runs the command and stops the daemon ($code: $out)"; fi

# ts_env_clean: every recorded call ran under exec -c, so only what bash itself adds is exported.
ts_env_clean() {
	local f l v
	for f in "$prefix".*.env; do
		while IFS= read -r l; do
			[[ -n $l ]] || continue
			v=${l#declare -x }
			v=${v%%=*}
			case $v in PWD | OLDPWD | SHLVL | _) ;; *) return 1 ;; esac
		done <"$f"
	done
	return 0
}

# --- ts-AC1: flags, order, exit code ---
ts_run GITHUB_RUN_ID=123 -- bash -c "$mark"'; echo ran; exit 7'
ts_order
[[ $code == 7 && $out == "$tsline"$'\n'ran && $order == 'start up joined cmd logout stop' ]] && no_ts_proc
ck $? "ts-AC1: daemon, up, command, logout, stop in that order, and the command's code ($order)"

ts_argv tailscaled
sock='' p1='' p2=''
for a in "${av[@]}"; do
	case $a in
	--socket=*) sock=${a#*=} ;;
	--socks5-server=127.0.0.1:*) p1=${a##*:} ;;
	--outbound-http-proxy-listen=127.0.0.1:*) p2=${a##*:} ;;
	esac
done
((${#av[@]} == 6)) && has --state=mem: && has --no-logs-no-support && has --tun=userspace-networking &&
	[[ $sock =~ ^/tmp/dilu-ts-[0-9]+-[0-9]+\.sock$ && $p1 == "$p2" && $p1 =~ ^[0-9]+$ ]] && ((p1 >= 10000 && p1 < 30000))
ck $? "ts-AC1: tailscaled gets exactly the userspace flags, its own socket and one proxy port (${av[*]})"

ts_argv up
((${#av[@]} == 8)) && has "--socket=$sock" && has up && has --advertise-tags=tag:ci && has --hostname=ci-123 &&
	has --accept-routes=false && has --accept-dns=false && has --shields-up && [[ ${av[*]} =~ --auth-key=file:/(dev|proc/self)/fd/[0-9]+ ]]
ck $? "ts-AC1: up gets exactly the join flags, no --netfilter-mode in userspace mode (${av[*]})"

ts_argv logout
((${#av[@]} == 2)) && has "--socket=$sock" && has logout && ts_env_clean
ck $? "ts-AC1: logout uses the same socket; daemon, up and logout start with an empty environment"

for case_ in 'CI_PIPELINE_ID=456|ci-456' '|ci-local' 'GITHUB_RUN_ID=abc|ci-local' 'GITHUB_RUN_ID=12 3|ci-local' \
	'GITHUB_RUN_ID=12345678901234567890|ci-12345678901234567890' 'GITHUB_RUN_ID=123456789012345678901|ci-local' \
	'GITHUB_RUN_ID=--exit-node=x|ci-local'; do
	id=${case_%|*} host=${case_#*|}
	id_env=()
	[[ -z $id ]] || id_env=("$id")
	ts_run "${id_env[@]}" -- bash -c ':'
	ts_argv up
	[[ $code == 0 ]] && has "--hostname=$host"
	ck $? "ts-AC1: run id '$id' gives --hostname=$host"
done

for n_ in 0 1 2 42 126 255; do
	ts_run -- bash -c "exit $n_"
	ts_count stop
	[[ $code == "$n_" ]] && ((n == 1 && ts_ok))
	ck $? "ts-AC9: exit $n_ passes through a joined step"
	ts_run FAKE_TS_LOGOUT=fail -- bash -c "exit $n_"
	lines_with 'dilu-env: warning: tailnet logout failed'
	[[ $code == "$n_" ]] && ((n == 1)) && no_ts_proc
	ck $? "ts-AC11: exit $n_ is kept when logout fails, one warning"
done

ts_run -- bash -c 'kill -TERM $$'
ts_order
[[ $code == 143 && $order == 'start up joined logout stop' ]]
ck $? "ts-AC9: a command killed by SIGTERM exits 143 after logout and stop ($order)"

ts_run -- no-such-command-xyz
ts_count logout
[[ $code == 127 ]] && ((n == 1)) && no_ts_proc
ck $? "ts-AC9: command not found exits 127 after logout"

ts_run -- echo builtin-ran
[[ $code == 0 && $out == "$tsline"$'\n'builtin-ran ]]
ck $? "ts-AC1: COMMAND may be a builtin in a joined step"

# Same bytes through a joined step as through a step that does not join.
relay='printf "<%s>" "$@"; while IFS= read -r l || [[ -n $l ]]; do printf "[%s]" "$l"; done'
hostile=('a b' "c'd" 'e"f' '$HOME' '$(echo x)' '*' '' '-n' '--' '\' $'two\nlines')
feed=$'  one \\ two\n\n*\nlast without newline'
ts_run DILU_TAILNET= DILU_KEYS=DB_PASS -- bash -c "$relay" _ "${hostile[@]}" <<<"$feed"
plain_out=$out plain_code=$code
ts_run -- bash -c "$relay" _ "${hostile[@]}" <<<"$feed"
[[ $code == "$plain_code" && $out == "$tsline"$'\n'"$plain_out" && $out == *'[last without newline]'* ]]
ck $? "ts-AC1: arguments and stdin reach a joined command unchanged"

# A consumer's step as the CI vendor starts it: a custom shell, its env block and a script file.
sec="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY DB_HOST=placeholder-db-host DB_PASSWORD=$SECRET1" \
	ts_run GITHUB_ACTIONS=true GITHUB_RUN_ID=987 "DILU_KEYS=TAILSCALE_OAUTH_CLIENT_SECRET DB_HOST DB_PASSWORD" -- \
	bash --noprofile --norc -euo pipefail <(printf '%s\n' 'echo "host=$DB_HOST key=${TAILSCALE_OAUTH_CLIENT_SECRET-unset}"' 'false | true' 'echo not-reached')
ts_order
[[ $code == 1 && $out == *"$tsline"$'\n''host=*** key=unset' && $out != *not-reached* && $out != *"::add-mask::$TSKEY"* && $order == 'start up joined logout stop' ]]
ck $? "ts-AC1: simulated GitHub step joins, runs the script with its flags, leaves on failure ($order)"

# --- ts-AC2, AC3, AC4: exactly when a step joins ---
# DILU_KEYS | secret readable | result with DILU_TAILNET=1 | result without it
needs='dilu-env: DILU_TAILNET=1, but TAILSCALE_OAUTH_CLIENT_SECRET was not loaded'
notfound='dilu-env: secret TAILSCALE_OAUTH_CLIENT_SECRET not found'
for case_ in '|yes|join|export' '|no|needs|none' 'DB_PASS|yes|needs|none' 'DB_PASS|no|needs|none' \
	'TAILSCALE_OAUTH_CLIENT_SECRET DB_PASS|yes|join|export' 'TAILSCALE_OAUTH_CLIENT_SECRET? DB_PASS|yes|join|export' \
	'TAILSCALE_OAUTH_CLIENT_SECRET TAILSCALE_OAUTH_CLIENT_SECRET?|yes|join|export' \
	'TAILSCALE_OAUTH_CLIENT_SECRET DB_PASS|no|notfound|notfound' 'TAILSCALE_OAUTH_CLIENT_SECRET? DB_PASS|no|needs|none'; do
	IFS='|' read -r list has_key with without <<<"$case_"
	pairs="DB_PASS=$SECRET1"
	[[ $has_key == no ]] || pairs+=" TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY"
	for opt in 1 ''; do
		want=$with
		[[ -n $opt ]] || want=$without
		sec=$pairs ts_run "DILU_TAILNET=$opt" "DILU_KEYS=$list" -- bash -c 'echo "key=${TAILSCALE_OAUTH_CLIENT_SECRET-unset} tn=${DILU_TAILNET-unset} proxy=${ALL_PROXY-unset}"'
		ts_calls tailscaled
		daemons=${#calls_of[@]}
		case $want in
		join) [[ $code == 0 && $daemons == 1 && $out == "$tsline"$'\n''key=unset tn=unset proxy=socks5://127.0.0.1:'* ]] ;;
		export) [[ $code == 0 && $out == 'key=*** tn=unset proxy=unset' && ! -e $prefix.1.name ]] && ((ts_ok)) ;;
		none) [[ $code == 0 && $out == 'key=unset tn=unset proxy=unset' && ! -e $prefix.1.name ]] && ((ts_ok)) ;;
		needs) [[ $code == 65 && $out == "$needs" && ! -e $prefix.1.name ]] && ((ts_ok)) ;;
		notfound) [[ $code == 65 && $out == "$notfound" && ! -e $prefix.1.name ]] && ((ts_ok)) ;;
		esac
		ck $? "ts-AC2: DILU_TAILNET='$opt' DILU_KEYS='$list', secret readable: $has_key, result $want"
	done
done

# Without the opt-in the key is an ordinary secret, whatever it holds.
sec="TAILSCALE_OAUTH_CLIENT_SECRET=other-value-1" ts_run DILU_TAILNET= -- bash -c '[[ $TAILSCALE_OAUTH_CLIENT_SECRET == other-value-1 ]] && echo exported'
[[ $code == 0 && $out == exported && ! -e $prefix.1.name ]] && ((ts_ok))
ck $? "ts-AC2: without DILU_TAILNET the command gets the key unchanged and nothing joins"
for bad in 0 true yes '1 ' ' 1'; do
	ts_run "DILU_TAILNET=$bad" FAKE_BWS_FAIL=1 -- bash -c 'echo ran'
	[[ $code == 64 && $out == 'dilu-env: DILU_TAILNET must be 1 or unset' && ! -e $prefix.1.name ]]
	ck $? "ts-AC6: DILU_TAILNET='$bad' is rejected before bws runs"
done

sec="DB_PASS=$SECRET1" ts_run DILU_TAILNET= HTTP_PROXY=http://proxy.invalid:1 NO_PROXY=a.example -- bash -c 'echo "$HTTP_PROXY $NO_PROXY ${ALL_PROXY-unset}"'
[[ $code == 0 && $out == 'http://proxy.invalid:1 a.example unset' ]] && ((ts_ok))
ck $? "ts-AC2: a step that does not join keeps the job's proxy variables and prints no line"

for list in '' 'DB_PASS TAILSCALE_OAUTH_CLIENT_SECRET?'; do
	sec="DB_PASS=$SECRET1" ts_run "DILU_KEYS=$list" "TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY" "ts_key=$TSKEY" -- \
		bash -c 'echo ran'
	[[ $code == 65 && $out == "$needs" && ! -e $prefix.1.name ]] && ((ts_ok))
	ck $? "ts-AC4: a job-planted key is not a join key (DILU_KEYS='$list')"
	sec="DB_PASS=$SECRET1" ts_run DILU_TAILNET= "DILU_KEYS=$list" TAILSCALE_OAUTH_CLIENT_SECRET=job-value -- \
		bash -c 'echo "key=${TAILSCALE_OAUTH_CLIENT_SECRET-unset}"'
	[[ $code == 0 && $out == key=job-value && ! -e $prefix.1.name ]] && ((ts_ok))
	ck $? "ts-AC4: without DILU_TAILNET a job variable of that name is left alone (DILU_KEYS='$list')"
done
ts_run "TAILSCALE_OAUTH_CLIENT_SECRET=planted-value" -- bash -c ':'
k=
ts_calls up
[[ -z ${calls_of[0]-} ]] || IFS= read -r -d '' k <"$prefix.${calls_of[0]}.key"
[[ $code == 0 && $k == "$TSKEY?"* ]]
ck $? "ts-AC4: Bitwarden's key is used over a job variable of the same name"

sec="DB_PASS=$SECRET1" ts_run DILU_TAILNET= DILU_TS=1 -- bash -c 'echo "ts=${DILU_TS-unset}"'
[[ $code == 0 && $out == ts=unset && ! -e $prefix.1.name ]] && ((ts_ok))
ck $? "ts-AC4: a job's DILU_TS=1 with no key runs without joining"

ts_run DILU_TS=1 -- --dilu-run bash -c 'echo ran'
[[ $code == 70 && $out == 'dilu-env: tailnet handoff failed' && ! -e $prefix.1.name ]]
ck $? "ts-AC4: DILU_TS=1 with no fd 9 exits 70 before the command"
ts_run DILU_TS=1 -- --dilu-run bash -c 'echo ran' 9</dev/null
[[ $code == 70 && $out == 'dilu-env: tailnet handoff failed' ]]
ck $? "ts-AC4: DILU_TS=1 with an empty fd 9 exits 70 before the command"

# --- ts-AC5 and AC26: where the key goes ---
ts_run GITHUB_ACTIONS=true -- bash -c 'IFS= read -r l <"$FAKE_BWS_SECRETS_FILE"; l=${l#*=}; echo "seen:${l%% *}"; echo "env:${TAILSCALE_OAUTH_CLIENT_SECRET-unset}"'
keys_ok=1
ts_calls up
((${#calls_of[@]} == 1)) || keys_ok=0
for i in "${calls_of[@]}"; do
	k=$(<"$prefix.$i.key")
	[[ $k == "$TSKEY?ephemeral=true&preauthorized=true" ]] || keys_ok=0
done
((keys_ok)) && [[ $code == 0 ]]
ck $? "ts-AC5: up reads the key with both query parameters from the --auth-key pipe"
leak=''
for f in "$prefix".*.argv "$prefix".*.env; do
	rd t "$f"
	[[ $t != *"$TSKEY"* ]] || leak+=" ${f##*/}"
done
[[ -z $leak && -e $prefix.1.argv && $out == *'seen:***'*'env:unset'* && $out != *"$TSKEY"* ]]
out="$leak $out" ck $? "ts-AC5: the key is in no argv or environment of tailscale, masked in output, not in the command env"
[[ $out == *"::add-mask::$SECRET1"* && $out != *"::add-mask::$TSKEY"* ]] && ((ts_ok))
ck $? "ts-AC26: GitHub add-mask covers the other secrets and never the key"

# A builtin command sees every shell variable of the subshell it runs in. The prefix is written as two
# strings so neither this text nor output masking can hide a copy.
leakscan='declare -p | while IFS= read -r l; do if [[ $l == *"tskey-""client-"* ]]; then echo "LEAK ${l%%=*}"; fi; if [[ $l == *DB_PASS* ]]; then echo saw; fi; done; echo scanned'
for mode in plain ship; do
	s="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY DB_PASS=$SECRET1"
	[[ $mode == plain ]] || s+=" $loki_keys"
	sec=$s ts_run -- eval "$leakscan"
	if [[ $mode == ship ]]; then
		con=$out p=$prefix
		prefix=$p.curl
		shipped stdout
		prefix=$p
		out=$con$'\n'$so
	fi
	[[ $code == 0 && $out == *saw* && $out == *scanned* && $out != *LEAK* && $out == *'tailnet joined'* ]]
	ck $? "ts-AC26: declare -p in a joined builtin shows no copy of the key ($mode)"
done

# --- ts-AC6: invalid keys ---
for bad in '' 'tskey-auth-QQzz' 'QQzz' 'tskey-client-' 'tskey-client-QQzz?baseURL=x' 'tskey-client-QQzz\sx' 'tskey-client-QQzz\tx' \
	'tskey-client-QQzz\nx' '\stskey-client-QQzz' 'tskey-client-QQzz\n' 'tskey-client-QQzz\r'; do
	sec="TAILSCALE_OAUTH_CLIENT_SECRET=$bad" ts_run FAKE_BWS_ESCAPES=1 -- bash -c 'echo ran'
	[[ $code == 65 && $out == 'dilu-env: TAILSCALE_OAUTH_CLIENT_SECRET is invalid' && ! -e $prefix.1.name ]]
	ck $? "ts-AC6: key '$bad': exit 65 naming the key only, no daemon, no command"
done

# --- ts-AC7: join failures ---
# joinfail NAME REASON DAEMONS [ENV...]: exit 69, that one line, no command, nothing left running.
joinfail() {
	local name=$1 reason=$2 daemons=$3 starts stops
	shift 3
	ts_run "$@" -- bash -c "$mark"
	ts_count start
	starts=$n
	ts_count stop
	stops=$n
	ts_count cmd
	[[ $code == 69 && $out == "dilu-env: tailnet join failed: $reason" && $starts == "$daemons" && $stops == "$daemons" && $n == 0 ]] && no_ts_proc
	ck $? "ts-AC7: $name: exit 69, '$reason', $daemons daemon start(s) all stopped, command not run ($starts/$stops)"
}
joinfail 'daemon exits early' 'daemon did not start' 5 FAKE_TS_DAEMON_EXIT=always
joinfail 'up exits 1' 'tailscale up exit 1' 1 FAKE_TS_UP_EXIT=1
joinfail 'up exits 3' 'tailscale up exit 3' 1 FAKE_TS_UP_EXIT=3
ts_count logout
((n == 1 && ts_ok))
ck $? "ts-AC7: a failed up is followed by one logout"
joinfail 'up exits 1, logout fails' 'tailscale up exit 1' 1 FAKE_TS_UP_EXIT=1 FAKE_TS_LOGOUT=fail
joinfail 'daemon never runs up' 'daemon did not start' 5 FAKE_TS_DAEMON_EXIT=always
ts_count logout
((n == 0 && ts_ok))
ck $? "ts-AC7: no logout when up was never started"
joinfail 'daemon dies during up' 'daemon did not start' 5 FAKE_TS_DIE_IN_UP=1
ts_count up
ups=$n
ts_count logout
((ups == 5 && n == 0 && ts_ok))
ck $? "ts-AC7: no logout when the daemon died after up started ($ups up, $n logout)"

ts_run FAKE_TS_DAEMON_EXIT=1 -- bash -c 'echo ran'
ts_count start
[[ $code == 0 && $out == "$tsline"$'\n'ran ]] && ((n == 2))
ck $? "ts-AC7: a daemon that exits once is retried on another port and the step joins"

# --- ts-AC15: busy ports and two callers ---
ts_ports() {
	local -a f
	ports=' ' nports=0 dup=0
	while read -r -a f; do
		[[ ${f[0]} == start ]] || continue
		[[ $ports != *" ${f[5]} "* ]] || dup=1
		ports+="${f[5]} "
		nports=$((nports + 1))
	done <"$prefix.events"
}
for busy in 1 4; do
	ts_run FAKE_TS_BUSY=$busy -- bash -c 'echo "$ALL_PROXY"'
	ts_ports
	last=${ports% }
	last=${last##* }
	keys_ok=1
	ts_calls up
	for i in "${calls_of[@]}"; do
		k=$(<"$prefix.$i.key")
		[[ $k == "$TSKEY?ephemeral=true&preauthorized=true" ]] || keys_ok=0
	done
	[[ $code == 0 && $out == "$tsline"$'\n'"socks5://127.0.0.1:$last" ]] && ((nports == busy + 1 && !dup && keys_ok && ${#calls_of[@]} >= 1)) && no_ts_proc
	ck $? "ts-AC15: $busy busy port(s): joins on a new port, every up attempt reads the whole key from its own pipe"
done
ts_run FAKE_TS_BUSY=always -- bash -c 'echo ran'
ts_ports
[[ $code == 69 && $out == 'dilu-env: tailnet join failed: daemon did not start' ]] && ((nports == 5 && !dup)) && no_ts_proc
ck $? "ts-AC15: five busy ports, all different, then exit 69"

if need "ts-AC15: two concurrent joins"; then
	ts_bg -- bash -c ': >"$FAKE_TS_PREFIX.ready"; while [[ ! -e $FAKE_TS_PREFIX.go ]] && ((SECONDS < 30)); do read -r -t 0.1 <> <(:) || :; done'
	a_ok=0
	for ((i = 0; i < 100; i++)); do
		[[ -e $prefix.ready ]] && { a_ok=1; break; }
		nap 0.1
	done
	ts_field start 4; a_sock=$field
	ts_field start 5; a_pid=$field
	ts_field start 6; a_port=$field
	run_env "${ts_env[@]}" -- bash -c 'echo second'
	b_code=$code b_out=$out
	ts_argv tailscaled 2
	b_sock='' b_port=''
	for a in "${av[@]}"; do
		case $a in --socket=*) b_sock=${a#*=} ;; --socks5-server=*) b_port=${a##*:} ;; esac
	done
	ts_argv logout
	b_logout=${av[*]}
	ts_count logout; logouts=$n
	a_alive=0
	alive "$a_pid" && a_alive=1
	[[ $a_ok == 1 && $b_code == 0 && $b_out == "$tsline"$'\n'second && $a_sock != "$b_sock" && $a_port != "$b_port" && $b_logout == *"$b_sock"* && $logouts == 1 && $a_alive == 1 ]]
	out="$b_out logout=$b_logout" ck $? "ts-AC15: each has its own socket and port; one ending leaves the other joined"
	: >"$prefix.go"
	ts_reap 20
	ts_count stop
	[[ $code == 0 ]] && ((n == 2)) && no_ts_proc
	ck $? "ts-AC15: the first then leaves too"
fi

# --- ts-AC8: the 60 second join limit, three cases at once ---
if need "ts-AC8: join time limit"; then
	declare -A ac8_pid=() ac8_pre=() ac8_code=() ac8_t=() ac8_t0=()
	for c in hang nosock slow; do
		case $c in
		hang) knob=FAKE_TS_UP_HANG=1 ;;
		nosock) knob=FAKE_TS_NOSOCKET=1 ;;
		slow) knob=FAKE_TS_UP_DELAY=55 ;;
		esac
		ts_bg "$knob" -- bash -c "$mark"
		ac8_pid[$c]=$ts_pid ac8_pre[$c]=$prefix
		now_us
		ac8_t0[$c]=$us
	done
	for ((i = 0; i < 850 && ${#ac8_code[@]} < 3; i++)); do
		for c in hang nosock slow; do
			[[ -z ${ac8_code[$c]-} ]] || continue
			alive "${ac8_pid[$c]}" && continue
			wait "${ac8_pid[$c]}" 2>/dev/null
			ac8_code[$c]=$?
			now_us
			ac8_t[$c]=$(((us - ac8_t0[$c]) / 1000000))
		done
		nap 0.1
	done
	for c in hang nosock slow; do
		[[ -n ${ac8_code[$c]-} ]] || kill -KILL -- "-${ac8_pid[$c]}" 2>/dev/null
		prefix=${ac8_pre[$c]} code=${ac8_code[$c]-timeout}
		out=$(<"$prefix.out")
		t=${ac8_t[$c]-99}
		ts_count cmd
		if [[ $c == slow ]]; then
			[[ $code == 0 && $out == "$tsline" ]] && ((n == 1 && t >= 54))
			ck $? "ts-AC8: a join that takes 55 s succeeds (${t}s)"
		else
			[[ $code == 69 && $out == 'dilu-env: tailnet join failed: timeout' ]] && ((n == 0 && t >= 59 && t <= 75))
			ck $? "ts-AC8: $c: stopped at 60 s with exit 69, command not run (${t}s)"
		fi
		if [[ $c == hang ]]; then
			ts_count logout
			((n == 1))
			ck $? "ts-AC8: a join timeout during up is followed by one logout"
		fi
	done
	no_ts_proc
	ck $? "ts-AC8: no daemon or up process is left"
fi

# --- ts-AC10: signals ---
declare -A signum=([INT]=2 [TERM]=15 [HUP]=1)
for sig in INT TERM HUP; do
	for target in pid group; do
		for when in join command; do
			name="ts-AC10: SIG$sig to the $target during the $when"
			need "$name" || continue
			if [[ $when == join ]]; then
				ts_bg FAKE_TS_UP_HANG=1 -- bash -c "$stay"
				ts_wait up 10
			else
				ts_bg -- bash -c "$stay"
				ts_wait cmd 10
			fi
			reached=$?
			if [[ $target == pid ]]; then kill "-$sig" "$ts_pid"; else kill "-$sig" -- "-$ts_pid"; fi
			ts_reap 20
			cmd_gone=1
			if ts_field cmd 5; then alive "$field" && { cmd_gone=0; kill -KILL "$field"; }; fi
			ts_count stop; stops=$n
			ts_count logout; logouts=$n
			ts_count cmd
			want=$((128 + signum[$sig]))
			ok=0
			if ! { [[ $reached == 0 && $code == "$want" && $took -le 15000 && $cmd_gone == 1 && $stops == 1 ]] && no_ts_proc; }; then ok=1; fi
			((logouts == 1)) || ok=1
			[[ $when == command ]] || ((n == 0)) || ok=1
			ck $ok "$name: exit $want within 15 s, command ended, daemon stopped (${took}ms stops=$stops logouts=$logouts)"
		done
	done
done

for case_ in 'trap "" INT TERM HUP|ignores the signal' 'trap "exit 0" TERM|traps it and exits 0'; do
	name="ts-AC10: a command that ${case_#*|}"
	need "$name" || continue
	ts_bg -- bash -c "${case_%|*}; $stay"
	ts_wait cmd 10
	kill -TERM "$ts_pid"
	ts_reap 20
	cmd_gone=1
	if ts_field cmd 5; then alive "$field" && { cmd_gone=0; kill -KILL "$field"; }; fi
	ts_count logout
	[[ $code == 143 && $took -le 15000 && $cmd_gone == 1 ]] && ((n == 1)) && no_ts_proc
	ck $? "$name: ended within 15 s, logout, exit 143 (${took}ms)"
done

# --- ts-AC11: logout and daemon trouble ---
if need "ts-AC11: logout hangs"; then
	now_us; t0=$us
	ts_run FAKE_TS_LOGOUT=hang -- bash -c 'exit 5'
	now_us
	lines_with 'dilu-env: warning: tailnet logout failed'
	[[ $code == 5 ]] && ((n == 1 && (us - t0) / 1000000 <= 17)) && no_ts_proc
	ck $? "ts-AC11: a hanging logout is cut off, the daemon stopped, the code kept"
fi
ts_run FAKE_TS_IGNORE_TERM=1 -- bash -c 'exit 5'
[[ $code == 5 ]] && ((ts_ok)) && no_ts_proc
ck $? "ts-AC11: a daemon that ignores TERM is killed"
ts_run FAKE_TS_DIE_AFTER_UP=1 -- bash -c 'while ((SECONDS < 10)) && ! [[ -e $FAKE_TS_PREFIX.die ]]; do read -r -t 0.1 <> <(:) || :; done; read -r -t 1 <> <(:) || :; exit 3'
lines_with 'dilu-env: warning: tailnet logout failed'
[[ $code == 3 ]] && ((n == 1)) && no_ts_proc
ck $? "ts-AC11: the daemon dying mid-command gives one warning and keeps the code"

# --- ts-AC23: SIGKILL of dilu-env ---
# gone SECS: the daemon stops and no Tailscale process is left within SECS.
gone() {
	local i
	for ((i = 0; i < $1 * 10; i++)); do
		ts_count stop
		((n)) && no_ts_proc && return 0
		nap 0.1
	done
	return 1
}
if need "ts-AC23: kill -9 from outside during the command"; then
	ts_bg -- bash -c "$stay"
	ts_wait cmd 10
	kill -KILL "$ts_pid"
	gone 15
	rc=$?
	ts_count logout
	((rc == 0 && n == 1))
	out=$(<"$prefix.out") ck $? "ts-AC23: kill -9 during the command: logout and stop within 15 s"
	ts_field cmd 5 && kill -KILL "$field" 2>/dev/null
	wait "$ts_pid" 2>/dev/null
fi
if need "ts-AC23: kill -9 during the join"; then
	ts_bg FAKE_TS_UP_HANG=1 -- bash -c "$stay"
	ts_wait up 10
	kill -KILL "$ts_pid"
	gone 15
	rc=$?
	ts_count cmd
	((rc == 0 && n == 0))
	out=$(<"$prefix.out") ck $? "ts-AC23: kill -9 during the join: daemon stopped within 15 s, command never runs"
	wait "$ts_pid" 2>/dev/null
fi
if need "ts-AC23: kill -9 \$PPID from the command"; then
	ts_bg -- bash -c 'kill -9 $PPID'
	gone 15
	rc=$?
	ts_count logout
	((rc == 0 && n == 1))
	out=$(<"$prefix.out") ck $? "ts-AC23: kill -9 \$PPID from the command: logout and stop within 15 s"
	wait "$ts_pid" 2>/dev/null
fi

# The consumer's cleanup step, as the spec has it, run from a script file as the runner does.
IFS= read -r -d '' cleanup <<'EOF'
n=0
for f in /proc/[0-9]*/cmdline; do
  mapfile -d '' a 2>/dev/null <"$f" || continue
  if [[ " ${a[*]} " == *"/dilu-env --dilu-run "* ]]; then p=${f%/cmdline}; kill -TERM "${p#/proc/}" && n=1; fi
done
if ((n)); then read -r -t 15 <> <(:) || true; fi
EOF
if need "ts-AC10: the cleanup step ends a still-joined step"; then
	ts_bg -- bash -c "$stay"
	ts_wait cmd 10
	printf '%s' "$cleanup" >"$prefix.cleanup.sh"
	bash --noprofile --norc "$prefix.cleanup.sh"
	clean_rc=$?
	ts_reap 3
	ts_count logout
	[[ $clean_rc == 0 && $code == 143 ]] && ((n == 1)) && no_ts_proc
	ck $? "ts-AC10: the spec's cleanup step leaves no joined step behind"
	now_us; t0=$us
	bash --noprofile --norc "$prefix.cleanup.sh"
	rc=$?
	now_us
	((rc == 0 && (us - t0) / 1000000 < 5))
	ck $? "ts-AC10: after a normal exit the cleanup step matches nothing and returns at once"
fi

# --- ts-AC12: nothing the Tailscale binaries print is shown ---
marker='zzMARKERzz laptop.example-tail.ts.net'
for mode in plain ship; do
	s="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY"
	[[ $mode == plain ]] || s+=" $loki_keys"
	for path in ':' 'FAKE_TS_UP_EXIT=1' 'FAKE_TS_DAEMON_EXIT=always' 'FAKE_TS_LOGOUT=fail'; do
		extra=()
		[[ $path == : ]] || extra=("$path")
		sec=$s ts_run "FAKE_TS_MARKER=$marker" "${extra[@]}" -- bash -c ':'
		con=$out p=$prefix
		prefix=$p.curl
		gather
		prefix=$p
		[[ $con != *MARKER* && $con != *example-tail* && $allb != *MARKER* && $allb != *example-tail* && -e $p.1.name && $con$allb == *'tailnet join'* ]]
		ck $? "ts-AC12: shipping $mode, $path: no output of tailscale or tailscaled on the console or in Loki"
	done
done

# --- ts-AC13 and AC25: names and addresses in command output ---
# masked_case AC INPUT EXPECTED, collected and then printed by one joined command.
m_ac=() m_in=() m_want=()
m() { m_ac+=("$1") m_in+=("$2") m_want+=("$3"); }
h=host.example-tail.ts.net
m 13 "$h" '***'
m 13 "$h mid $h" '*** mid ***'
m 13 "start $h" 'start ***'
m 13 "$h end" '*** end'
m 13 'Host.Example-Tail.TS.Net' '***'
m 13 "$h." '***.'
m 13 'example-tail.ts.net' '***'
m 13 "https://$h:8080/p" 'https://***:8080/p'
m 13 "($h),\"$h\"" '(***),"***"'
m 13 "$h->x" '***->x'
m 13 "$h- $h-." '***- ***-.'
m 13 'example.ts.network' 'example.ts.network'
m 13 'ts.net' 'ts.net'
m 13 'host.ts.net-x host.ts.net_x' 'host.ts.net-x host.ts.net_x'
m 25 100.64.0.0 '***'
m 25 100.127.255.255 '***'
m 25 100.63.255.255 100.63.255.255
m 25 100.128.0.0 100.128.0.0
m 25 127.0.0.1 127.0.0.1
m 25 'at 100.64.0.1.' 'at ***.'
m 25 '100.64.0.1:5432' '***:5432'
m 25 '100.64.0.0/10' '***/10'
m 25 'ip=100.64.0.1, 100.127.0.2' 'ip=***, ***'
m 25 '100.64.0.1-100.127.0.2' '***-***'
m 25 1100.64.0.1 1100.64.0.1
m 25 100.64.0.1.5 100.64.0.1.5
m 25 2.100.64.0.1 2.100.64.0.1
m 25 fd7a:115c:a1e0::1 '***'
m 25 FD7A:115C:A1E0::ABCD '***'
m 25 fd7a:115c:a1e0:1:2:3:4:5 '***'
m 25 '[fd7a:115c:a1e0::1]:443' '[***]:443'
m 25 fd7a:115c:a1e0::/48 '***/48'
m 25 'to fd7a:115c:a1e0::2.' 'to ***.'
m 25 fd7a:115c:a1e1::1 fd7a:115c:a1e1::1
print_args='printf "%s\n" "$@"'
for stream in stdout stderr; do
	redir=
	[[ $stream == stdout ]] || redir=' >&2'
	ts_run -- bash -c "$print_args$redir" _ "${m_in[@]}"
	got=()
	mapfile -t got <<<"$out"
	for ((i = 0; i < ${#m_in[@]}; i++)); do
		[[ ${got[0]-} == "$tsline" && ${got[i + 1]-} == "${m_want[i]}" ]]
		out="got '${got[i + 1]-}'" ck $? "ts-AC${m_ac[i]}: $stream '${m_in[i]}' prints as '${m_want[i]}'"
	done
done
all_in=$(printf '%s\n' "${m_in[@]}")
for list in DB_PASS ''; do
	s="DB_PASS=$SECRET1"
	[[ -n $list ]] && s+=" TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY"
	sec=$s ts_run DILU_TAILNET= "DILU_KEYS=$list" -- bash -c "$print_args" _ "${m_in[@]}"
	[[ $code == 0 && $out == "$all_in" ]] && ((ts_ok))
	ck $? "ts-AC13: a step that does not join prints names and addresses unchanged (DILU_KEYS='$list')"
done
sec="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY $loki_keys" ts_run -- bash -c "$print_args" _ "${m_in[@]}"
con=$out p=$prefix
prefix=$p.curl
shipped stdout
prefix=$p
want=$(printf '%s\n' "${m_want[@]}")
want=${want//\"/\\\"}
[[ $so == "$want" && $con != *"$h"* ]]
out="${so:0:300}" ck $? "ts-AC25: the Loki stdout stream carries the same masked lines"

# A long line is masked in pieces: matches around the first cut at offset 1024 and a later one.
long_in=() long_want=()
for at_ in 1014 1016 1020 1023 1024 1025 1030; do
	pad='ab '
	while ((${#pad} < at_)); do pad+=$pad; done
	pad="${pad:0:at_ - 1} "
	long_in+=("${pad}100.64.0.1 $h ${pad}fd7a:115c:a1e0::1 end")
	long_want+=("${pad}*** *** ${pad}*** end")
done
# An unbroken run over 4 KiB: hidden whole with a match, unchanged without one.
run_=a
while ((${#run_} < 5000)); do run_+=$run_; done
long_in+=("$run_:100.64.0.1" "$run_:100.1.2.3")
long_want+=('***' "$run_:100.1.2.3")
ts_run -- bash -c "$print_args" _ "${long_in[@]}"
got=()
mapfile -t got <<<"$out"
for ((i = 0; i < ${#long_in[@]}; i++)); do
	[[ ${got[0]-} == "$tsline" && ${got[i + 1]-} == "${long_want[i]}" ]]
	out="got ${#got[i + 1]} characters" ck $? "ts-AC25: long line $i (${#long_in[i]} characters) prints exactly as expected"
done

# A 131000 byte line of matches must be masked within 5 seconds.
for unit in '100.64.0.1 ' 'fd7a:115c:a1e0::1 ' 'h.example-tail.ts.net '; do
	for mode in plain ship; do
		name="ts-AC25: a 128 KiB line of '$unit' ($mode)"
		need "$name" || continue
		s="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY"
		[[ $mode == plain ]] || s+=" $loki_keys"
		sec=$s ts_run -- bash -c 's=$1; while ((${#s} < 131000)); do s+=$s; done; s=${s:0:131000}; printf "t0 - %s - - -\n" "${EPOCHREALTIME/,/.}" >>"$FAKE_TS_PREFIX.events"; printf "%s\n" "$s"' _ "$unit"
		now_us
		ts_field t0 3
		t0=${field/./}
		ms=$(((us - t0) / 1000))
		text=$out
		if [[ $mode == ship ]]; then
			p=$prefix
			prefix=$p.curl
			shipped stdout
			prefix=$p
			text=$so
		fi
		[[ $code == 0 && $text == *'***'* && $text != *100.64* && $text != *fd7a:* && $text != *.ts.net* && $out != *100.64* && $out != *fd7a:* && $out != *.ts.net* ]] && ((ms <= 5000))
		out="${text:0:200}" ck $? "$name: masked, nothing left, ${ms}ms"
	done
done

# --- ts-AC14: proxy variables, for the command only ---
show='for v in ALL_PROXY all_proxy HTTP_PROXY http_proxy HTTPS_PROXY https_proxy NO_PROXY no_proxy; do echo "$v=${!v-unset}"; done'
warn="dilu-env: warning: the job's proxy variables are replaced for this command"
ts_run -- bash -c "$show"
ts_field start 6
port=$field
s5=socks5://127.0.0.1:$port hp=http://127.0.0.1:$port local_=localhost,127.0.0.1,::1
[[ $code == 0 && $out == "$tsline"$'\n'"ALL_PROXY=$s5"$'\n'"all_proxy=$s5"$'\n'"HTTP_PROXY=$hp"$'\n'"http_proxy=$hp"$'\n'"HTTPS_PROXY=$hp"$'\n'"https_proxy=$hp"$'\n'"NO_PROXY=$local_"$'\n'"no_proxy=$local_" ]]
ck $? "ts-AC14: the eight proxy variables, all on the daemon's port, no warning"

for v in NO_PROXY no_proxy; do
	ts_run "$v=a.example,b.example" -- bash -c 'echo "$NO_PROXY|$no_proxy"'
	[[ $code == 0 && $out == "$tsline"$'\n''a.example,b.example,localhost,127.0.0.1,::1|a.example,b.example,localhost,127.0.0.1,::1' ]]
	ck $? "ts-AC14: the job's $v is kept in both spellings, no warning"
done
ts_run NO_PROXY=a.example no_proxy=b.example -- bash -c 'echo "$NO_PROXY|$no_proxy"'
[[ $out == *a.example*b.example*localhost*'|'*a.example*b.example*localhost* ]]
ck $? "ts-AC14: differing NO_PROXY and no_proxy are both kept"

for v in ALL_PROXY all_proxy HTTP_PROXY http_proxy HTTPS_PROXY https_proxy; do
	ts_run "$v=http://proxy.invalid:3128" -- bash -c 'echo "${!1}"' _ "$v"
	lines_with "$warn"
	[[ $code == 0 && $out != *proxy.invalid* && $out == *127.0.0.1:* ]] && ((n == 1))
	ck $? "ts-AC14: a job's $v is replaced, one warning"
done
ts_run HTTP_PROXY=http://proxy.invalid:1 HTTPS_PROXY=http://proxy.invalid:1 -- bash -c ':'
lines_with "$warn"
((n == 1)) && ts_env_clean
ck $? "ts-AC14: two job proxy variables still give one warning, and tailscale sees neither"

sec="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY $loki_keys" ts_run -- bash -c 'echo ran'
problems=''
for f in "$prefix".curl.*.sel; do
	rd t "$f"
	[[ $t == *'ALL_PROXY unset'* && $t == *'HTTP_PROXY unset'* && $t == *'https_proxy unset'* && $t == *'NO_PROXY unset'* ]] || problems+=" ${f##*/}"
done
[[ -z $problems && -e $prefix.curl.1.sel && $out == *"$tsline"* ]]
out="$problems $out" ck $? "ts-AC14: the Loki curl gets no proxy variable"

# --- ts-AC16: no job variable or secret moves the daemon, socket, port or mode ---
planted=(ts_key="tskey-""client-planted" ts_port=1234 port=1234 ts_sock=/tmp/evil.sock sock=/tmp/evil.sock ts_mode=tun mode=tun
	ts_tun=1 tun=1 tsd=/tmp/evil ts=/tmp/evil TS_SOCKET=/tmp/evil.sock TS_AUTHKEY=planted TAILSCALE_SOCKET=/tmp/evil.sock)
for src in job secrets; do
	if [[ $src == job ]]; then
		ts_run "${planted[@]}" -- bash -c ':'
	else
		sec="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY ${planted[*]}" ts_run -- bash -c ':'
	fi
	ts_field start 4; sock=$field
	ts_field start 6; port=$field
	ts_argv tailscaled
	k=
	ts_calls up
	[[ -z ${calls_of[0]-} ]] || k=$(<"$prefix.${calls_of[0]}.key")
	[[ $code == 0 && $sock == /tmp/dilu-ts-* && ${av[*]} == *--tun=userspace-networking* && ${av[*]} != *evil* && $k == "$TSKEY?"* ]] && ((port >= 10000 && port < 30000)) && ts_env_clean
	ck $? "ts-AC16: lower-case internals and TS_* from the $src are ignored"
done

ts_run exports=1 -- bash -c 'echo "exports=${exports-unset}"; declare -p | while IFS= read -r l; do if [[ $l == *"tskey-""client-"* || $l == *"ts_""key="* ]]; then echo LEAK; fi; done'
[[ $code == 0 && $out == "$tsline"$'\n''exports=unset' ]]
ck $? "ts-AC5: a job's exported 'exports' does not hand the command the dump or the key"

ts_run ts=job-value -- bash -c 'echo "ts=${ts-unset}"'
[[ $code == 0 && $out == "$tsline"$'\n''ts=job-value' ]]
ck $? "ts-AC16: a job variable named ts reaches the command"

# --- ts-AC24: the join lines reach the dilu stream ---
# shipped_line TEXT [ENV...]
shipped_line() {
	local text=$1 p con
	shift
	sec="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY $loki_keys" ts_run "$@" -- bash -c ':'
	con=$out p=$prefix
	prefix=$p.curl
	shipped dilu
	prefix=$p
	[[ $so == *"$text"* && $con == *"$text"* && $so != *MARKER* ]]
	out="$con // $so" ck $? "ts-AC24: '$text' is on the console and in the dilu stream"
}
shipped_line "$tsline"
shipped_line 'dilu-env: tailnet join failed: tailscale up exit 1' FAKE_TS_UP_EXIT=1
shipped_line 'dilu-env: tailnet join failed: daemon did not start' FAKE_TS_DAEMON_EXIT=always
shipped_line 'dilu-env: warning: tailnet logout failed' FAKE_TS_LOGOUT=fail
shipped_line "$warn" HTTP_PROXY=http://proxy.invalid:1

# --- passkey: DILU_TAILNET_PASS_KEY hands the joined command the OAuth secret (infra spec 022, AC-022) ---
pk_usage='dilu-env: DILU_TAILNET_PASS_KEY needs DILU_TAILNET=1 and the value 1'

ts_run DILU_TAILNET_PASS_KEY=1 -- bash -c "$mark; $pk_both; exit 7"
ts_order
pk_up_key
[[ $code == 7 && $out == "$tsline"$'\n'"$pk_got" && $order == 'start up joined cmd logout stop' && $k == "$TSKEY?ephemeral=true&preauthorized=true" ]] && no_ts_proc
ck $? "passkey: flag 1 joins with the key, hands it to the command and its children, removes the flag ($order)"

ts_run DILU_TAILNET_PASS_KEY=1 -- bash -c 'echo "o=$TAILSCALE_OAUTH_CLIENT_SECRET."; echo "e=$TAILSCALE_OAUTH_CLIENT_SECRET." >&2'
lines_with 'o=***.'
o=$n
lines_with 'e=***.'
[[ $code == 0 && $o == 1 && $n == 1 && $out != *"$TSKEY"* && $out != *::add-mask::* ]]
ck $? "passkey: the key is *** on stdout and stderr, with no add-mask line off GitHub"

ts_run DILU_TAILNET_PASS_KEY=1 GITHUB_ACTIONS=true -- bash -c "$pk_see"'; echo "o=$TAILSCALE_OAUTH_CLIENT_SECRET."'
[[ $code == 0 && $out == *"::add-mask::$TSKEY"$'\n'*"$tsline"$'\n''key=got flag=unset'$'\n''o=***.' ]] && pk_only_masked "$out"
ck $? "passkey: on GitHub the key gets ::add-mask:: before the command and appears only on those lines"

sec="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY DB_PASS=$SECRET1 $loki_keys" ts_run DILU_TAILNET_PASS_KEY=1 -- \
	bash -c "$pk_see"'; echo "o=$TAILSCALE_OAUTH_CLIENT_SECRET."; echo "e=$TAILSCALE_OAUTH_CLIENT_SECRET." >&2'
con=$out p=$prefix
prefix=$p.curl
gather
shipped stdout
o=$so
shipped stderr
e=$so
prefix=$p
[[ $code == 0 && $o == $'key=got flag=unset\no=***.' && $e == 'e=***.' && $calls -gt 0 && $allb != *"$TSKEY"* && $alla != *"$TSKEY"* && $con != *"$TSKEY"* ]]
out="$con // $o // $e" ck $? "passkey: every Loki push body holds *** for the key, never the value"

# A builtin command sees the subshell's variables: the exported one is the only copy it may find.
pk_scan='declare -p | while IFS= read -r l; do if [[ $l == *"tskey-""client-"* ]]; then echo "LEAK ${l%%=*}"; fi; done; echo scanned'
ts_run DILU_TAILNET_PASS_KEY=1 -- eval "$pk_scan"
[[ $code == 0 && $out == "$tsline"$'\n''LEAK declare -x TAILSCALE_OAUTH_CLIENT_SECRET'$'\n''scanned' ]]
ck $? "passkey: a builtin command finds the key in that one variable only"

# The consumer's step: a custom shell and script file, DILU_KEYS naming the key, GitHub and Loki on.
sec="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY DB_HOST=placeholder-db-host $loki_keys" \
	ts_run GITHUB_ACTIONS=true GITHUB_RUN_ID=987 DILU_TAILNET_PASS_KEY=1 "DILU_KEYS=TAILSCALE_OAUTH_CLIENT_SECRET DB_HOST" -- \
	bash --noprofile --norc -euo pipefail <(printf '%s\n' "$pk_see" 'secret=$TAILSCALE_OAUTH_CLIENT_SECRET' \
		'unset TAILSCALE_OAUTH_CLIENT_SECRET' 'echo "copy=$secret."' 'bash -c '\''echo "child=${TAILSCALE_OAUTH_CLIENT_SECRET-unset}"'\')
con=$out p=$prefix
prefix=$p.curl
gather
shipped stdout
prefix=$p
ts_order
[[ $code == 0 && $con == *"::add-mask::$TSKEY"* && $so == $'key=got flag=unset\ncopy=***.\nchild=unset' && $allb != *"$TSKEY"* && $order == 'start up joined logout stop' ]] && pk_only_masked "$con"
out="$con // $so" ck $? "passkey: simulated GitHub step with Loki gets the key, keeps it off the log and leaves ($order)"

for list in 'TAILSCALE_OAUTH_CLIENT_SECRET DB_PASS' 'TAILSCALE_OAUTH_CLIENT_SECRET? DB_PASS'; do
	ts_run DILU_TAILNET_PASS_KEY=1 "DILU_KEYS=$list" TAILSCALE_OAUTH_CLIENT_SECRET=job-value -- bash -c "$pk_see"
	[[ $code == 0 && $out == "$tsline"$'\n''key=got flag=unset' ]]
	ck $? "passkey: Bitwarden's value wins over a job variable of that name (DILU_KEYS='$list')"
done

for opt in 'DILU_TAILNET=' ''; do
	ts_new
	pk_env=(BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS_FILE=$prefix.secrets" "FAKE_TS_PREFIX=$prefix" FAKE_BWS_FAIL=1)
	run_env "${pk_env[@]}" ${opt:+"$opt"} DILU_TAILNET_PASS_KEY=1 -- bash -c 'echo ran'
	[[ $code == 64 && $out == "$pk_usage" && ! -e $prefix.1.name ]]
	ck $? "passkey: the flag without DILU_TAILNET=1 exits 64 before bws runs (${opt:-DILU_TAILNET unset})"
done
for bad in 0 true yes 11 '1 ' ' 1' $'1\n'; do
	ts_run "DILU_TAILNET_PASS_KEY=$bad" FAKE_BWS_FAIL=1 -- bash -c 'echo ran'
	[[ $code == 64 && $out == "$pk_usage" && ! -e $prefix.1.name ]]
	ck $? "passkey: DILU_TAILNET_PASS_KEY='$bad' exits 64 before bws runs"
done
ts_run DILU_TAILNET=0 DILU_TAILNET_PASS_KEY=1 FAKE_BWS_FAIL=1 -- bash -c 'echo ran'
[[ $code == 64 && $out != *ran* && ! -e $prefix.1.name ]]
ck $? "passkey: the flag with DILU_TAILNET=0 exits 64"

ts_run DILU_TAILNET_PASS_KEY= -- bash -c "$pk_both"
[[ $code == 0 && $out == "$tsline"$'\n'"$pk_hidden" ]]
ck $? "passkey: an empty flag counts as unset and is removed from the command"

sec="DB_PASS=$SECRET1" ts_run DILU_TAILNET= DILU_TAILNET_PASS_KEY= -- bash -c 'echo "flag=${DILU_TAILNET_PASS_KEY-unset}"'
[[ $code == 0 && $out == flag=unset && ! -e $prefix.1.name ]]
ck $? "passkey: an empty flag without DILU_TAILNET runs and is removed from the command"

ts_run GITHUB_ACTIONS=true pass_opt=1 -- bash -c "$pk_both"
[[ $code == 0 && $out == *"$tsline"$'\n'"$pk_hidden" && $out != *"$TSKEY"* && $out != *"::add-mask::$TSKEY"* ]]
ck $? "passkey: without the flag the command does not get the key, even with a job's pass_opt=1"

# Only the job's environment turns the flag on, never a Bitwarden secret of that name.
pk_pairs="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY DILU_TAILNET_PASS_KEY=1"
sec=$pk_pairs ts_run -- bash -c "$pk_both"
[[ $code == 0 && $out == *'skipping secret DILU_TAILNET_PASS_KEY: reserved name'* && $out == *"$tsline"$'\n'"$pk_hidden" ]]
ck $? "passkey: a Bitwarden secret named DILU_TAILNET_PASS_KEY does not release the key"

sec=$pk_pairs ts_run "DILU_KEYS=TAILSCALE_OAUTH_CLIENT_SECRET DILU_TAILNET_PASS_KEY" -- bash -c "$pk_both"
[[ $code == 65 && $out == 'dilu-env: secret DILU_TAILNET_PASS_KEY: reserved name' && ! -e $prefix.1.name ]]
ck $? "passkey: listing a secret named DILU_TAILNET_PASS_KEY in DILU_KEYS fails closed"

sec="$pk_pairs DB_PASS=$SECRET1" ts_run DILU_TAILNET= -- bash -c 'echo "flag=${DILU_TAILNET_PASS_KEY-unset}"'
[[ $code == 0 && $out == *flag=unset && $out != *"$pk_usage"* && ! -e $prefix.1.name ]]
ck $? "passkey: that secret in a step that does not join neither sets the flag nor exits 64"

sec="DB_PASS=$SECRET1" ts_run DILU_TAILNET_PASS_KEY=1 DILU_KEYS=DB_PASS "TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY" -- bash -c 'echo ran'
[[ $code == 65 && $out == "$needs" && ! -e $prefix.1.name ]]
ck $? "passkey: DILU_KEYS without the key still exits 65, whatever the job variable holds"

sec="DB_PASS=$SECRET1" ts_run DILU_TAILNET_PASS_KEY=1 "DILU_KEYS=TAILSCALE_OAUTH_CLIENT_SECRET DB_PASS" -- bash -c 'echo ran'
[[ $code == 65 && $out == "$notfound" && ! -e $prefix.1.name ]]
ck $? "passkey: a listed key that no secret has still exits 65"

sec="TAILSCALE_OAUTH_CLIENT_SECRET=other-value-1" ts_run DILU_TAILNET_PASS_KEY=1 -- bash -c 'echo ran'
[[ $code == 65 && $out == 'dilu-env: TAILSCALE_OAUTH_CLIENT_SECRET is invalid' && ! -e $prefix.1.name ]]
ck $? "passkey: an invalid key still exits 65 before the command"

ts_run DILU_TAILNET_PASS_KEY=1 FAKE_TS_UP_EXIT=1 -- bash -c 'echo ran'
[[ $code == 69 && $out == 'dilu-env: tailnet join failed: tailscale up exit 1' ]] && no_ts_proc
ck $? "passkey: a failed join exits 69 and the command never runs"

sec="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY" ts_run GITHUB_ACTIONS=true DILU_TAILNET_PASS_KEY=1 -- \
	bash -c 'echo "$TAILSCALE_OAUTH_CLIENT_SECRET"; echo "$TAILSCALE_OAUTH_CLIENT_SECRET" >&2'
pk_split
[[ $code == 0 && $masked == *"::add-mask::$TSKEY"$'\n'* && $body == "$tsline"$'\n''***'$'\n''***' ]] && pk_only_masked "$out"
ck $? "passkey: the add-mask line comes before a command whose first output is the key"

for join in 'FAKE_TS_UP_EXIT=1 tailscale up exit 1' 'FAKE_TS_DAEMON_EXIT=always daemon did not start'; do
	knob=${join%% *} why="dilu-env: tailnet join failed: ${join#* }"
	ts_run GITHUB_ACTIONS=true DILU_TAILNET_PASS_KEY=1 "$knob" -- bash -c "$mark; echo ran"
	pk_split
	ts_count cmd
	[[ $code == 69 && $masked == *"::add-mask::$TSKEY"$'\n'* && $body == "$why" && $n == 0 ]] && pk_only_masked "$out" && no_ts_proc
	ck $? "passkey: on GitHub with $knob the join fails, nothing runs and the key stays on add-mask lines"

	sec="TAILSCALE_OAUTH_CLIENT_SECRET=$TSKEY $loki_keys" ts_run DILU_TAILNET_PASS_KEY=1 "$knob" -- bash -c "$mark"
	con=$out p=$prefix
	prefix=$p.curl
	gather
	shipped dilu
	prefix=$p
	ts_count cmd
	[[ $code == 69 && $n == 0 && $so == *"$why"* && $calls -gt 0 && $con != *"$TSKEY"* && $allb != *"$TSKEY"* && $alla != *"$TSKEY"* ]]
	out="$con // $so" ck $? "passkey: with Loki and $knob the failure ships and the key does not"
done

# The README says, next to the flag's name, what the command then holds and what an older image does.
pk_mint=0 pk_old=0 para=''
while IFS= read -r l || [[ -n $l ]]; do
	if [[ -n $l ]]; then
		para+="$l "
		continue
	fi
	if [[ $para == *DILU_TAILNET_PASS_KEY* ]]; then
		[[ $para != *mint* ]] || pk_mint=1
		[[ $para != *ignores* ]] || pk_old=1
	fi
	para=
done < <(printf '%s\n\n' "$(<"$here/../README.md")")
((pk_mint))
code=- out='' ck $? "passkey: README says the command then holds a credential that can mint keys"
((pk_old))
code=- out='' ck $? "passkey: README says an older image ignores the flag"

# --- Every run above: no leftover daemon, no key in any argv or environment ---
no_ts_proc && ((ts_ok))
out='' ck $? "ts-AC9: no tailscale or tailscaled process is left after the tests"
leak='' seen=0
for f in "$ts_root/dilu-ts$$-"*.argv "$ts_root/dilu-ts$$-"*.env; do
	[[ -e $f && $f != *.curl.* ]] || continue
	seen=$((seen + 1))
	rd t "$f"
	[[ $t != *"$TSKEY"* ]] || leak+=" ${f##*/}"
done
[[ -z $leak ]] && ((seen > 0 && ts_ok))
out="$seen files: $leak" ck $? "ts-AC5: no recorded argv or environment in any run holds the key"

# --- ts-AC18 to AC21, AC27: the release workflow ---
# The Makefile mounts .github/workflows at /.github/workflows for this.
wf=$here/../.github/workflows/release.yml
# job NAME: sets $blk to that job's lines, comments dropped.
job() {
	local l on=0
	blk=''
	while IFS= read -r l; do
		if [[ $l =~ ^\ \ [A-Za-z0-9_-]+:$ ]]; then
			on=0
			[[ $l != "  $1:" ]] || on=1
			continue
		fi
		if ((on)) && [[ ! $l =~ ^\ *# ]]; then blk+=$l$'\n'; fi
	done <"$wf"
}
# wants LABEL TEXT...: every TEXT is in $blk.
wants() {
	local label=$1 t absent=''
	shift
	for t in "$@"; do [[ $blk == *"$t"* ]] || absent+=" [$t]"; done
	[[ -z $absent ]]
	code=- out="missing:$absent" ck $? "$label"
}
# snippet FILE: sets $snip to the cleanup step, every line from '- if: always()' to its last, unindented.
snippet() {
	local l on=0
	snip=''
	while IFS= read -r l; do
		l=${l#"${l%%[![:space:]]*}"}
		[[ $l != '- if: always()' ]] || on=1
		((on)) || continue
		snip+=$l$'\n'
		[[ $l != 'if ((n)); then read -r -t 15 <> <(:) || true; fi' ]] || return 0
	done <"$1"
	snip=''
}
snippet "$here/../docs/plans/tailscale/spec.md"
spec_snip=$snip
snippet "$here/../README.md"
[[ -n $spec_snip && $snip == "$spec_snip" ]]
code=- out="${snip:0:200}" ck $? "ts-AC10: README.md has the spec's cleanup step"

if [[ -r $wf ]]; then
	all=''
	for f in "$here"/../.github/workflows/*.yml "$here"/../.github/workflows/*.yaml; do
		[[ -e $f ]] || continue
		while IFS= read -r l; do [[ $l =~ ^\ *# ]] || all+=$l$'\n'; done <"$f"
	done
	problems=''
	for t in TAILSCALE_OAUTH_CLIENT_SECRET TAILNET_BWS_ACCESS_TOKEN 'environment: tailnet' DILU_TAILNET pull_request_target; do
		[[ $all != *"$t"* ]] || problems+=" [$t]"
	done
	[[ -z $problems ]]
	code=- out="named:$problems" ck $? "ts-AC21: no workflow names the tailnet key, token, environment or opt-in"

	job tag
	wants "tag waits for build and smoke" 'needs: [build, smoke]'

	job build
	wants "ts-AC27: build checks Trivy's package list for tailscale.com" 'list-all-pkgs: true' 'tailscale.com' 'image/tailscale/go.mod' 'jq'
	[[ $blk =~ make\ check-tailscale[[:space:]] ]]
	code=- out='' ck $? "ts-AC18: build runs make check-tailscale"
	wants "ts-AC19, AC20: build runs the host checks" 'make check-tailscale-sum' \
		'tests/check-size.sh' 'tests/check-tun.sh'

	job gocheck
	wants "dilu-ssh AC12: gocheck runs govulncheck for dilu-ssh" \
		$'- name: govulncheck (dilu-ssh)\n        working-directory: cmd/dilu-ssh\n        run: go run golang.org/x/vuln/cmd/govulncheck@v1.11.0 ./...'
	wants "dilu-ssh AC12: gocheck runs the race detector for dilu-ssh" \
		$'- name: Tests with the race detector (dilu-ssh)\n        working-directory: cmd/dilu-ssh\n        run: go test -race -count=1 ./...'
	wants "dilu-ssh AC12: gocheck caches both modules" 'cmd/dilu-gcp-ssh/go.sum' 'cmd/dilu-ssh/go.sum'
	job smoke
	wants "dilu-ssh AC12: smoke runs dilu-ssh without configuration" \
		'- name: dilu-ssh starts and rejects a missing configuration' 'out=$(dilu-ssh 2>&1)' \
		'[[ $code == 200 && $out == *'\''error[usage]'\''* ]] || { echo "::error::dilu-ssh exited'
else
	fail "ts-AC21: $wf is not mounted in the test container"
fi

if ((failures)); then
	printf '%d test(s) failed\n' "$failures"
	exit 1
fi
printf 'all tests passed\n'
