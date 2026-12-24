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

# Pasted secrets often carry a trailing newline or CR, which docker sends as a malformed header.
credential() {
	local v
	v=$(field "$1" value | tr -d '\r')
	v=${v#"${v%%[![:space:]]*}"} v=${v%"${v##*[![:space:]]}"}
	echo "::add-mask::$v" >&2
	if [[ -z $v || $v == *[![:graph:]]* ]]; then
		echo "::error::Bitwarden secret $1 is empty or contains spaces or non-printable/non-ASCII characters (length ${#v})" >&2
		return 1
	fi
	printf '%s' "$v"
}

user=$(LC_ALL=C credential DOCKER_HUB_KEY)
token=$(LC_ALL=C credential DOCKERHUB_TOKEN)
printf '%s' "$token" | docker login docker.io -u "$user" --password-stdin
echo "smoke_id=$(field DOCKER_HUB_KEY id)" >>"$GITHUB_OUTPUT"
