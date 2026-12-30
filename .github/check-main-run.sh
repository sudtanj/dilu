#!/usr/bin/env bash
# Usage: check-main-run.sh SHA
# Fails unless the release run for the push of SHA to main succeeded, both tailnet-smoke jobs included.
# Needs GITHUB_REPOSITORY and a GH_TOKEN with actions: read.
set -euo pipefail

api=repos/$GITHUB_REPOSITORY/actions
run=$(timeout 60 gh api "$api/workflows/release.yml/runs?branch=main&event=push&status=success&head_sha=$1" \
	--jq '.workflow_runs[0].id // empty')
if [[ -z $run ]]; then
	echo "::error::no successful release run on main for $1; if it is still running, re-run this job after it passes" >&2
	exit 1
fi

missing=$(timeout 60 gh api "$api/runs/$run/jobs?per_page=100" \
	--jq '["tailnet-smoke (proxy)", "tailnet-smoke (tun)"] - [.jobs[] | select(.conclusion == "success") | .name] | .[]')
if [[ -n $missing ]]; then
	echo "::error::release run $run did not pass: ${missing//$'\n'/, }" >&2
	exit 1
fi
