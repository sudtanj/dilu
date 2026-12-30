#!/usr/bin/env bash
# Host test for .github/check-main-run.sh (AC 28), with tests/fake/gh on PATH. Needs jq.
set -uo pipefail

root=$(cd "${BASH_SOURCE[0]%/*}/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

sha=1111111111111111111111111111111111111111
other=2222222222222222222222222222222222222222
failures=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }

# run_json ID SHA BRANCH EVENT STATUS CONCLUSION [WORKFLOW]
run_json() {
	local c=null
	[[ $6 == null ]] || c="\"$6\""
	printf '{"id":%s,"head_sha":"%s","head_branch":"%s","event":"%s","status":"%s","conclusion":%s,"path":".github/workflows/%s"}' \
		"$1" "$2" "$3" "$4" "$5" "$c" "${7:-release.yml}"
}
runs() {
	local IFS=,
	printf '{"workflow_runs":[%s]}\n' "$*" >"$work/runs.json"
}
# jobs ID PROXY TUN: each a conclusion, `running`, or `absent`. The other release jobs are always there.
jobs_of() {
	local id=$1 mode c list='{"name":"gocheck","status":"completed","conclusion":"success"},{"name":"build","status":"completed","conclusion":"success"},{"name":"smoke","status":"completed","conclusion":"success"}'
	shift
	for mode in proxy tun; do
		c=$1
		shift
		case $c in
		absent) continue ;;
		running) list+=",{\"name\":\"tailnet-smoke ($mode)\",\"status\":\"in_progress\",\"conclusion\":null}" ;;
		*) list+=",{\"name\":\"tailnet-smoke ($mode)\",\"status\":\"completed\",\"conclusion\":\"$c\"}" ;;
		esac
	done
	printf '{"jobs":[%s]}\n' "$list" >"$work/jobs-$id.json"
}

# check [VAR=VALUE...]: run the script as the tag job does. Sets $out and $code.
check() {
	: >"$work/log"
	out=$(env -i PATH="$root/tests/fake:$PATH" HOME="$work" GH_TOKEN=placeholder-token GITHUB_SHA="$sha" \
		GITHUB_REPOSITORY=owner/repo FAKE_GH_DIR="$work" "$@" "$root/.github/check-main-run.sh" "$sha" 2>&1)
	code=$?
}
# A refusal must come from the script: it ran, asked GitHub and said no.
refused() {
	if ((code != 0 && code != 126 && code != 127)) && [[ -s $work/log ]]; then
		pass "$1"
	else
		fail "$1 ($code: $out)"
	fi
}

good=$(run_json 10 "$sha" main push completed success)

runs "$good"
jobs_of 10 success success
check
if ((code == 0)); then pass "AC28: successful main run with both joins is accepted"; else fail "AC28: successful main run with both joins is accepted ($code: $out)"; fi

runs
check
refused "AC28: no run for the commit"

runs "$good"
check FAKE_GH_ERROR=1
refused "AC28: API error"

check GH_TOKEN=
if ((code != 0 && code != 126 && code != 127)); then pass "AC28: no token fails"; else fail "AC28: no token fails ($code: $out)"; fi

rm -f "$work/jobs-10.json"
check
refused "AC28: the jobs request fails"

for state in 'in_progress null' 'queued null' 'completed failure' 'completed cancelled'; do
	read -r status conclusion <<<"$state"
	runs "$(run_json 10 "$sha" main push "$status" "$conclusion")"
	jobs_of 10 success success
	check
	refused "AC28: the main run is $state"
done

# Runs that must not count, each with two successful joins of its own.
for decoy in "$sha main pull_request release.yml" "$sha feature push release.yml" "$sha v1.2.3 push release.yml" \
	"$sha main schedule release.yml" "$other main push release.yml" "$sha main push other.yml"; do
	read -r d_sha d_branch d_event d_wf <<<"$decoy"
	runs "$(run_json 11 "$d_sha" "$d_branch" "$d_event" completed success "$d_wf")"
	jobs_of 11 success success
	check
	refused "AC28: only a run of $d_wf, $d_event on $d_branch, commit ${d_sha:0:4}"
done

runs "$good"
for proxy in success failure skipped cancelled running absent; do
	for tun in success failure skipped cancelled running absent; do
		[[ $proxy$tun != successsuccess ]] || continue
		jobs_of 10 "$proxy" "$tun"
		check
		refused "AC28: tailnet-smoke proxy=$proxy tun=$tun"
	done
done

if ((failures)); then
	printf '%d test(s) failed\n' "$failures"
	exit 1
fi
printf 'all tests passed\n'
