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

base=(BWS_ACCESS_TOKEN=tok "FAKE_BWS_SECRETS=DB_PASS=$SECRET1 API_KEY=$SECRET2")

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

if ((failures)); then
	printf '%d test(s) failed\n' "$failures"
	exit 1
fi
printf 'all tests passed\n'
