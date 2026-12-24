#!/usr/bin/env bash
# Usage: dockerhub-login.sh IMAGE
# Logs in to Docker Hub with the Bitwarden secrets keyed DOCKER_HUB_KEY (username) and
# DOCKERHUB_TOKEN, read by the bws inside IMAGE, so GitHub stores only BWS_ACCESS_TOKEN.
# Writes smoke_id (the DOCKER_HUB_KEY secret ID) to GITHUB_OUTPUT for the smoke job.
set -euo pipefail
: "${BWS_ACCESS_TOKEN:?BWS_ACCESS_TOKEN is not set}"

list=$(docker run --rm -e BWS_ACCESS_TOKEN --entrypoint /usr/local/bin/bws "$1" secret list -o json)

field() {
	local n
	n=$(jq --arg k "$1" '[.[] | select(.key == $k)] | length' <<<"$list")
	if [[ $n != 1 ]]; then
		echo "::error::expected one Bitwarden secret keyed $1 visible to the machine account, found $n" >&2
		return 1
	fi
	jq -r --arg k "$1" ".[] | select(.key == \$k) | .$2" <<<"$list"
}

user=$(field DOCKER_HUB_KEY value)
token=$(field DOCKERHUB_TOKEN value)
echo "::add-mask::$user"
echo "::add-mask::$token"
printf '%s' "$token" | docker login docker.io -u "$user" --password-stdin
echo "smoke_id=$(field DOCKER_HUB_KEY id)" >>"$GITHUB_OUTPUT"
