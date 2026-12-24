#!/usr/bin/env bash
# Usage: dockerhub-login.sh IMAGE
# Logs in to Docker Hub as the REPO namespace with the access token in the Bitwarden secret keyed
# DOCKERHUB_TOKEN (or DOCKER_HUB_KEY), read by the bws inside IMAGE, so GitHub stores only BWS_ACCESS_TOKEN.
# Writes smoke_id (the DOCKER_HUB_KEY secret ID) to GITHUB_OUTPUT for the smoke job.
set -euo pipefail
: "${BWS_ACCESS_TOKEN:?BWS_ACCESS_TOKEN is not set}"
: "${REPO:?REPO is not set}"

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

# Both Bitwarden secrets hold Docker Hub access tokens; the account is the repository namespace.
user=${REPO#docker.io/} user=${user%%/*}
for key in DOCKERHUB_TOKEN DOCKER_HUB_KEY; do
	token=$(LC_ALL=C credential "$key")
	if printf '%s' "$token" | docker login docker.io -u "$user" --password-stdin; then
		echo "smoke_id=$(field DOCKER_HUB_KEY id)" >>"$GITHUB_OUTPUT"
		exit 0
	fi
	echo "docker login as $user with $key failed" >&2
done
echo "::error::neither DOCKERHUB_TOKEN nor DOCKER_HUB_KEY is a Docker Hub access token for $user" >&2
exit 1
