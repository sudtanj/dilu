#!/usr/bin/bash
# Runs inside the built image: `make test`. Uses only bash builtins and the image's own binaries.
# Test commands are single-quoted on purpose so the wrapped bash expands them, not this one.
# shellcheck disable=SC2016,SC1003
set -uo pipefail

here=$(cd "${BASH_SOURCE[0]%/*}" && pwd)
export PATH="$here/fake:$PATH"

ID1=0b6f1d3e-6c5a-4a8e-9a37-1f0c2d3e4f50
ID2=7c9e6679-7425-40de-944b-e07fc1f90ae7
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
clean_env() {
	(
		local line name
		# The image's bash has no compgen; read the exported names from `export -p` instead.
		while IFS= read -r line; do
			name=${line#declare -x }
			name=${name%%=*}
			[[ $name =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && unset "$name" 2>/dev/null
		done < <(export -p)
		while [[ $1 == *=* ]]; do export "${1?}"; shift; done
		exec "$@"
	)
}

base=(BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=$ID1=$SECRET1 $ID2=$SECRET2")

run_env "DILU_SECRETS=A=$ID1" -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* && $out == *BWS_ACCESS_TOKEN* ]]; then pass "missing token fails closed"; else fail "missing token fails closed ($code: $out)"; fi

run_env "${base[@]}" -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* ]]; then pass "empty DILU_SECRETS fails closed"; else fail "empty DILU_SECRETS fails closed ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=1BAD=$ID1" -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* ]]; then pass "invalid name rejected"; else fail "invalid name rejected ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=BWS_X=$ID1" -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* ]]; then pass "reserved prefix rejected"; else fail "reserved prefix rejected ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=A=not-a-uuid" -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* ]]; then pass "non-UUID secret ID rejected"; else fail "non-UUID secret ID rejected ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=A" -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* ]]; then pass "entry without = rejected"; else fail "entry without = rejected ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- || true
if [[ $code == 64 ]]; then pass "missing command rejected"; else fail "missing command rejected ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=A=11111111-2222-3333-4444-555555555555" -- bash -c 'echo ran'
if [[ $code == 65 && $out != *ran* && $out == *11111111-2222-3333-4444-555555555555* ]]; then pass "unknown secret ID fails closed"; else fail "unknown secret ID fails closed ($code: $out)"; fi

run_env "${base[@]}" FAKE_BWS_FAIL=1 "DILU_SECRETS=A=$ID1" -- bash -c 'echo ran'
if [[ $code != 0 && $out != *ran* ]]; then pass "bws failure fails closed"; else fail "bws failure fails closed ($code: $out)"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" "EXPECT=$SECRET1" "DILU_SECRETS=DB_PASS=$ID1" -- bash -c '[[ $DB_PASS == "$EXPECT" ]] && echo match'
if [[ $code == 0 && $out == match ]]; then pass "declared secret exported under its name"; else fail "declared secret exported under its name ($code: $out)"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" "DILU_SECRETS=A=${ID1^^}" -- bash -c '[[ -n $A ]] && echo set'
if [[ $code == 0 && $out == set ]]; then pass "upper-case secret ID accepted"; else fail "upper-case secret ID accepted ($code: $out)"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash -c 'for v in "${!_@}" "${!BWS_@}" "${!DILU_@}"; do [[ $v =~ ^_[0-9a-f]{8}_ || $v == BWS_* || $v == DILU_* ]] && echo "leak:$v"; done; echo done'
if [[ $code == 0 && $out == "done" ]]; then pass "token, map and undeclared secrets removed"; else fail "token, map and undeclared secrets removed ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=A=$ID1 B=$ID2" -- bash -c "echo out:$SECRET1; echo err:$SECRET2 >&2"
if [[ $code == 0 && $out != *"$SECRET1"* && $out != *"$SECRET2"* && $out == *'out:***'* && $out == *'err:***'* ]]; then pass "stdout and stderr masked"; else fail "stdout and stderr masked ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash -c 'exit 7'
if [[ $code == 7 ]]; then pass "exit code passes through"; else fail "exit code passes through ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash -c 'printf "<%s>" "$@"' _ 'a b' "c'd" '$HOME'
if [[ $code == 0 && $out == "<a b><c'd><\$HOME>" ]]; then pass "arguments preserved verbatim"; else fail "arguments preserved verbatim ($code: $out)"; fi

run_env "${base[@]}" GITHUB_ACTIONS=true "DILU_SECRETS=A=$ID1" -- bash -c ':'
if [[ $code == 0 && $out == "::add-mask::$SECRET1" ]]; then pass "GitHub add-mask emitted"; else fail "GitHub add-mask emitted ($code: $out)"; fi

# --- Fail closed: more malformed input (criterion 1) ---
for case in "DILU_SECRETS=   " "DILU_SECRETS=DILU_X=$ID1" "DILU_SECRETS==$ID1" "DILU_SECRETS=A=" "DILU_SECRETS=A=${ID1:0:35}" "DILU_SECRETS=A=${ID1}0" "DILU_SECRETS=A=${ID1//-/}" "DILU_SECRETS=A-B=$ID1" "DILU_SECRETS=A=g${ID1:1}"; do
	run_env "${base[@]}" "$case" -- bash -c 'echo ran'
	if [[ $code == 64 && $out != *ran* ]]; then pass "malformed DILU_SECRETS rejected ($case)"; else fail "malformed DILU_SECRETS rejected ($case) ($code: $out)"; fi
done

run_env "${base[@]}" "DILU_SECRETS=A=$ID1 BWS_X=$ID2" -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* ]]; then pass "one bad entry among valid ones blocks the command"; else fail "one bad entry among valid ones blocks the command ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=A=$ID1 B=11111111-2222-3333-4444-555555555555" -- bash -c 'echo ran'
if [[ $code == 65 && $out != *ran* ]]; then pass "one unresolved ID among valid ones blocks the command"; else fail "one unresolved ID among valid ones blocks the command ($code: $out)"; fi

run_env BWS_ACCESS_TOKEN= "DILU_SECRETS=A=$ID1" -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* ]]; then pass "empty token fails closed"; else fail "empty token fails closed ($code: $out)"; fi

run_env "${base[@]}" FAKE_BWS_FAIL=1 "DILU_SECRETS=A=$ID1" -- bash -c 'echo ran'
if [[ $code == 1 && $out == *"failed to authenticate"* ]]; then pass "bws failure status and message surface"; else fail "bws failure status and message surface ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- no-such-command-xyz
if [[ $code == 127 ]]; then pass "command not found exits 127"; else fail "command not found exits 127 ($code: $out)"; fi

# --- Environment exposure (criterion 2) ---
# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok-9f3a-token "FAKE_BWS_SECRETS=$ID1=$SECRET1 $ID2=$SECRET2" "DILU_SECRETS=A=$ID1" -- bash -c 'unset FAKE_BWS_SECRETS; export -p; declare -p | while IFS= read -r l; do [[ $l == "declare -- BASH_EXECUTION_STRING"* ]] || printf "%s\n" "$l"; done; echo end'
if [[ $code == 0 && $out == *$'\nend' && $out != *tok-9f3a-token* && $out != *"$SECRET2"* && $out != *DILU_MAP* && $out != *DILU_SECRETS* && $out != *"$ID2"* && $out != *_7c9e6679* ]]; then pass "child env has no token, map, DILU_SECRETS or undeclared secret"; else fail "child env has no token, map, DILU_SECRETS or undeclared secret ($code: ${out:0:300})"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" "DILU_SECRETS=A=$ID1 B=$ID2" -- bash -c 'bash -c "echo \$A:\$B"'
if [[ $code == 0 && $out == '***:***' ]]; then pass "secrets are exported to grandchildren"; else fail "secrets are exported to grandchildren ($code: $out)"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" "DILU_SECRETS=A=$ID1 B=$ID1" -- bash -c '[[ $A == "$B" && -n $A ]] && echo same'
if [[ $code == 0 && $out == same ]]; then pass "one secret ID can be declared under two names"; else fail "one secret ID can be declared under two names ($code: $out)"; fi

# --- Masking (criterion 3) ---
ML_ID=$ID1
ML='line-one-aaa\nxy\nline-three-ccc'
# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_ESCAPES=1 "FAKE_BWS_SECRETS=$ML_ID=$ML" "DILU_SECRETS=ML=$ML_ID" -- bash -c 'printf "%s\n" "$ML"; echo "x line-one-aaa y"; echo "short xy stays"'
if [[ $code == 0 && $out != *line-one* && $out != *line-three* && $out == *$'***\nxy\n***'* && $out == *'x *** y'* && $out == *'short xy stays'* ]]; then pass "multi-line secret masked per line, short lines left alone"; else fail "multi-line secret masked per line, short lines left alone ($code: $out)"; fi

# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_ESCAPES=1 "FAKE_BWS_SECRETS=$ML_ID=$ML" GITHUB_ACTIONS=true "DILU_SECRETS=ML=$ML_ID" -- bash -c ':'
if [[ $code == 0 && ($out == $'::add-mask::line-one-aaa\n::add-mask::line-three-ccc' || $out == $'::add-mask::line-three-ccc\n::add-mask::line-one-aaa') ]]; then pass "add-mask emitted per secret line of 4+ chars only"; else fail "add-mask emitted per secret line of 4+ chars only ($code: $out)"; fi

# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_ESCAPES=1 "FAKE_BWS_SECRETS=$ID1=has\\sspace\\svalue" "DILU_SECRETS=SP=$ID1" -- bash -c 'echo "got:$SP"'
if [[ $code == 0 && $out == 'got:***' ]]; then pass "secret value containing spaces masked"; else fail "secret value containing spaces masked ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash -c "printf %s $SECRET1"
if [[ $code == 0 && $out == '***' ]]; then pass "secret printed without trailing newline masked"; else fail "secret printed without trailing newline masked ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash -c "printf 'a-%s-b %s' $SECRET1 $SECRET1 >&2"
if [[ $code == 0 && $out == 'a-***-b ***' ]]; then pass "repeated secret on one stderr line without newline masked"; else fail "repeated secret on one stderr line without newline masked ($code: $out)"; fi

so=$(clean_env PATH="$PATH" "${base[@]}" "DILU_SECRETS=A=$ID1" dilu-env bash -c "echo o:$SECRET1; echo e:$SECRET1 >&2" 2>/dev/null)
se=$(clean_env PATH="$PATH" "${base[@]}" "DILU_SECRETS=A=$ID1" dilu-env bash -c "echo o:$SECRET1; echo e:$SECRET1 >&2" 2>&1 >/dev/null)
if [[ $so == 'o:***' && $se == 'e:***' ]]; then pass "stdout and stderr stay on their own streams"; else fail "stdout and stderr stay on their own streams (so=$so se=$se)"; fi

# Secrets whose lines are all under 4 characters are not masked, and must not crash the empty mask list.
run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=$ID1=abc" "DILU_SECRETS=A=$ID1" -- bash -c 'echo "v=$A"'
if [[ $code == 0 && $out == 'v=abc' ]]; then pass "all-short secret leaves output untouched"; else fail "all-short secret leaves output untouched ($code: $out)"; fi

# Glob and regex characters in a secret are literal when masking.
# shellcheck disable=SC2016
run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=$ID1=a*b?[c]\\d.+" "DILU_SECRETS=G=$ID1" -- bash -c 'echo "<$G> axxbyc"'
if [[ $code == 0 && $out == '<***> axxbyc' ]]; then pass "glob characters in a secret are masked literally"; else fail "glob characters in a secret are masked literally ($code: $out)"; fi

# --- Exit codes and streaming (criterion 4) ---
for n in 0 1 2 42 126 255; do
	run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash -c "exit $n"
	if [[ $code == "$n" ]]; then pass "exit code $n passes through"; else fail "exit code $n passes through ($code: $out)"; fi
done

# Enough output to overflow both pipe buffers; lines are counted with a loop because ${out//pat/} is quadratic.
# shellcheck disable=SC2016
run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash -c 'pad=$(printf "%0200d" 0); for ((i = 0; i < 600; i++)); do echo "out $i $pad"; echo "err $i $pad" >&2; done; echo done-marker; exit 3'
nl=0
while IFS= read -r _; do nl=$((nl + 1)); done <<<"$out"
if [[ $code == 3 && $nl == 1201 && $out == *done-marker* ]]; then pass "large stdout and stderr: no deadlock, no loss, exit code kept"; else fail "large stdout and stderr: no deadlock, no loss, exit code kept ($code: lines=$nl)"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash -c 'kill -TERM $$'
if [[ $code == 143 ]]; then pass "command killed by SIGTERM exits 143"; else fail "command killed by SIGTERM exits 143 ($code: $out)"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash -c 'kill -KILL $$'
if [[ $code == 137 ]]; then pass "command killed by SIGKILL exits 137"; else fail "command killed by SIGKILL exits 137 ($code: $out)"; fi

# --- Variable names, masking order and escaping (criteria 1, 3, 7) ---
for n in lower a1b Aa 9X IFS PATH HOME ENV BASH_ENV BASH_X SHELLOPTS BASHOPTS UID EUID PPID GROUPS LD_PRELOAD LD_X DILU_X BWS_X; do
	run_env "${base[@]}" "DILU_SECRETS=$n=$ID1" -- bash -c 'echo ran'
	if [[ $code == 64 && $out != *ran* ]]; then pass "name '$n' rejected, command not run"; else fail "name '$n' rejected, command not run ($code: $out)"; fi
done

for n in A A1 A_B; do
	run_env "${base[@]}" "DILU_SECRETS=$n=$ID1" -- bash -c 'echo ran'
	if [[ $code == 0 && $out == ran ]]; then pass "name '$n' accepted"; else fail "name '$n' accepted ($code: $out)"; fi
done
run_env "${base[@]}" "DILU_SECRETS=_X=$ID1" -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* ]]; then pass "name '_X' rejected, command not run"; else fail "name '_X' rejected, command not run ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=A=$ID1 A=$ID2" -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* && $out == *twice* ]]; then pass "duplicate name rejected, command not run"; else fail "duplicate name rejected, command not run ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=A=$ID1 A=$ID1" -- bash -c 'echo ran'
if [[ $code == 64 && $out != *ran* ]]; then pass "duplicate name with the same ID rejected"; else fail "duplicate name with the same ID rejected ($code: $out)"; fi

# A shorter secret that prefixes a longer one must not leave the tail of the longer one in the output.
for order in "A=$ID1 B=$ID2" "B=$ID2 A=$ID1"; do
	run_env BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=$ID1=abcdwxyz $ID2=abcdwxyz-and-more" "DILU_SECRETS=$order" -- bash -c 'echo "<$B>"; echo "<$A>"'
	if [[ $code == 0 && $out == $'<***>\n<***>' ]]; then pass "longest secret masked first ($order)"; else fail "longest secret masked first ($order) ($code: $out)"; fi
done

run_env BWS_ACCESS_TOKEN=tok FAKE_BWS_ESCAPES=1 "FAKE_BWS_SECRETS=$ID1=ab%cd\\refgh" GITHUB_ACTIONS=true "DILU_SECRETS=P=$ID1" -- bash -c ':'
if [[ $code == 0 && $out == $'::add-mask::ab%25cd%0Defgh' ]]; then pass "add-mask escapes % and carriage return"; else fail "add-mask escapes % and carriage return ($code: $out)"; fi

# --- Dump mode: what bws's --shell receives (criteria 1, 2) ---
# shellcheck disable=SC2016
run_env "DILU_MAP=A=$ID1 B=$ID2" "_${ID1//-/_}=a value" "_${ID2//-/_}=x" -- -c --dilu-dump
if [[ $code == 0 && $out == $'export A=a\\ value\nexport B=x' ]]; then pass "dump mode prints only declared secrets as export lines"; else fail "dump mode prints only declared secrets as export lines ($code: $out)"; fi

run_env "DILU_MAP=A=$ID1 B=$ID2" "_${ID1//-/_}=a" -- -c --dilu-dump
if [[ $code == 65 && $out == *"$ID2"* ]]; then pass "dump mode exits 65 when a declared secret is missing"; else fail "dump mode exits 65 when a declared secret is missing ($code: $out)"; fi

# --- Process exposure: nothing of ours may hold the token while COMMAND runs ---
# Scans every /proc/PID/environ and cmdline this user can read from inside COMMAND.
scan='for f in /proc/[0-9]*/environ; do
	[[ -r $f ]] || continue
	while IFS= read -r -d "" e || [[ -n $e ]]; do
		if [[ $e == BWS_ACCESS_TOKEN=* || $e == DILU_MAP=* || $e == DILU_SECRETS=* || $e =~ ^_[0-9a-f]{8}_[0-9a-f]{4}_ ]]; then echo "leak:$f:${e%%=*}"; fi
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
	run_env BWS_ACCESS_TOKEN=tok-proc-9f3a "FAKE_BWS_SECRETS=$ID1=$SECRET1 $ID2=$SECRET2" "DILU_SECRETS=A=$ID1" -- bash -c "$scan"
	if [[ $code == 0 && $out == scanned ]]; then pass "no readable process environ holds the token, map or _uuid vars, and bws has exited"; else fail "no readable process environ holds the token, map or _uuid vars, and bws has exited ($code: $out)"; fi
	# Positive control: the scan must see a live process that does hold the token and is named bws.
	run_env BWS_ACCESS_TOKEN=tok-proc-9f3a "FAKE_BWS_SECRETS=$ID1=$SECRET1" "DILU_SECRETS=A=$ID1" -- bash -c "(BWS_ACCESS_TOKEN=canary exec -a bws bash -c 'read -r -t 8 _ <> <(:)' >/dev/null 2>&1) & read -r -t 2 _ <> <(:); $scan; kill \$! 2>/dev/null; :"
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
	run_env "${base[@]}" "BASH_ENV=$bash_env_file" "DILU_SECRETS=A=$ID1" -- bash -c '[[ -z ${BASH_ENV+x} ]] && echo ran-without-bash-env'
	if [[ $code == 0 && $out == ran-without-bash-env ]]; then pass "BASH_ENV is not sourced and is not passed on"; else fail "BASH_ENV is not sourced and is not passed on ($code: $out)"; fi
	rm -f "$bash_env_file" 2>/dev/null || :
else
	pass "BASH_ENV not sourced (skipped: no writable directory for the marker file)"
fi

# --- Argument handling (criterion 5) ---
nlarg=$'multi\nline'
# shellcheck disable=SC2016
args=('a b' "c'd" 'e"f' '$HOME' '${A}' '`echo pwned`' '$(echo pwned)' '*' '?' '[a-z]*' '; echo pwned' '| echo pwned' '& echo pwned' '\' 'back\slash' '' '-n' '--' '~' '!!' '#c' "$nlarg" "  lead and trail  " $'tab\there')
expect=
for a in "${args[@]}"; do expect+="<$a>"; done
# shellcheck disable=SC2016
run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash -c 'printf "<%s>" "$@"' _ "${args[@]}"
if [[ $code == 0 && $out == "$expect" ]]; then pass "hostile arguments pass through verbatim"; else fail "hostile arguments pass through verbatim ($code: $out)"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash -c 'echo "$#"' _ '' '' ''
if [[ $code == 0 && $out == 3 ]]; then pass "empty arguments are kept"; else fail "empty arguments are kept ($code: $out)"; fi

# shellcheck disable=SC2016
run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash -c 'printf "<%s>" "$@"' _ 'x y'
if [[ $code == 0 && $out == '<x y>' ]]; then pass "arguments preserved with -- separator"; else fail "arguments preserved with -- separator ($code: $out)"; fi

# Without the -- separator.
# shellcheck disable=SC2016
out=$(clean_env PATH="$PATH" "${base[@]}" "DILU_SECRETS=A=$ID1" dilu-env bash -c 'printf "<%s>" "$@"' _ 'x y' "q'q" 2>&1)
if [[ $out == "<x y><q'q>" ]]; then pass "arguments preserved without -- separator"; else fail "arguments preserved without -- separator ($out)"; fi

# The command also sees the secret by name when the argument is a $VAR reference expanded by its own shell only.
# shellcheck disable=SC2016
run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash -c 'echo "$1"' _ '$A'
if [[ $code == 0 && $out == '$A' ]]; then pass "dilu-env does not expand \$VAR in arguments"; else fail "dilu-env does not expand \$VAR in arguments ($code: $out)"; fi

# --- Custom shell usage (criterion 6) ---
# A script that exists only as a file descriptor, since the suite runs from a read-only mount.
# shellcheck disable=SC2016
script=$(printf '%s\n' 'echo "flags:$-"' 'echo "arg1:${1-unset}"' 'false | true' 'echo not-reached')
run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash --noprofile --norc -euo pipefail <(printf '%s\n' "$script") one
if [[ $code == 1 && $out == *flags:*e*u* && $out == *arg1:one* && $out != *not-reached* ]]; then pass "custom shell with -euo pipefail runs script with flags, args and exit code"; else fail "custom shell with -euo pipefail runs script with flags, args and exit code ($code: $out)"; fi

# shellcheck disable=SC2016
out=$(clean_env PATH="$PATH" "${base[@]}" "DILU_SECRETS=A=$ID1" dilu-env bash --noprofile --norc -euo pipefail <(printf '%s\n' 'echo "A=$A"; echo ok') 2>&1)
code=$?
if [[ $code == 0 && $out == $'A=***\nok' ]]; then pass "custom shell without -- gets secrets and masking"; else fail "custom shell without -- gets secrets and masking ($code: $out)"; fi

# --- GitHub masking (criterion 7) ---
run_env "${base[@]}" GITHUB_ACTIONS=false "DILU_SECRETS=A=$ID1" -- bash -c 'echo hi'
if [[ $code == 0 && $out == hi ]]; then pass "no add-mask when GITHUB_ACTIONS=false"; else fail "no add-mask when GITHUB_ACTIONS=false ($code: $out)"; fi

run_env "${base[@]}" "DILU_SECRETS=A=$ID1" -- bash -c 'echo hi'
if [[ $code == 0 && $out == hi ]]; then pass "no add-mask when GITHUB_ACTIONS unset"; else fail "no add-mask when GITHUB_ACTIONS unset ($code: $out)"; fi

run_env "${base[@]}" GITHUB_ACTIONS=true "DILU_SECRETS=A=$ID1 B=$ID2" -- bash -c 'echo hi'
if [[ $code == 0 && $out == *"::add-mask::$SECRET1"* && $out == *"::add-mask::$SECRET2"* && $out == *$'\nhi' ]]; then pass "add-mask for every secret, before the command output"; else fail "add-mask for every secret, before the command output ($code: $out)"; fi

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

if ((failures)); then
	printf '%d test(s) failed\n' "$failures"
	exit 1
fi
printf 'all tests passed\n'
