#!/usr/bin/env bash

# Licensed to the Apache Software Foundation (ASF) under one or more
# contributor license agreements.  See the NOTICE file distributed with
# this work for additional information regarding copyright ownership.
# The ASF licenses this file to You under the Apache License, Version 2.0
# (the "License"); you may not use this file except in compliance with
# the License.  You may obtain a copy of the License at
#
#    http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.


# Update the running light stack when CI publishes new *-latest images.
#
#   ./dev-update-light.sh          check once
#   ./dev-update-light.sh --loop   check every $POLL_SECONDS (default 5) until killed
#
# For each image in docker-compose-light.override.yml, compares the registry digest
# (an anonymous HEAD request, which Docker Hub does not count against the pull rate
# limit) with the local one, and prints "." for each poll. When any differ, pulls
# and runs `compose up -d`, which recreates only the containers whose image changed
# and reruns superset-init-light (migrations). Prints nothing else when nothing
# changed. When the stack isn't running it prints "!" and does not poll; when it
# was started with --build (no prebuilt images) it prints nothing.
#
# Runs as the systemd user service superset-light-update
# (deploy/local/superset-light-update.service), which appends to
# ~/.cache/superset-light-update.log. See deploy/local/HANDOFF.md.
set -euo pipefail

cd "$(dirname "$(readlink -f "$0")")"

PROJECT=superset-light
ENV_FILE=.env.light
OVERRIDE=docker-compose-light.override.yml
COMPOSE=(docker compose -p "$PROJECT" --env-file "$ENV_FILE" -f docker-compose-light.yml -f "$OVERRIDE")
ACCEPT='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
POLL_SECONDS=${POLL_SECONDS:-5}
# Registry tokens last 300s; reuse one for this long instead of fetching one per poll.
TOKEN_TTL=240

loop=false
case "${1:-}" in
  --loop) loop=true ;;
  "") ;;
  -h|--help) sed -n '19,34p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "unknown option: $1" >&2; exit 2 ;;
esac

# Polls append "." or "!" with no newline; a message starts on a new line after them.
marks=false
mark() { printf '%s' "$1"; marks=true; }
log() {
  if $marks; then echo; marks=false; fi
  echo "$(date -Is) $*"
}

# One checker at a time; dev-up.sh is not locked.
exec 9>"${XDG_RUNTIME_DIR:-/tmp}/superset-light-update.lock"
flock -n 9 || { echo "another dev-update-light.sh is running" >&2; exit 0; }

token_repo="" token="" token_at=0
# Sets `remote` to the registry digest of a docker.io/<user>/<repo>:<tag> reference.
# Not called in a subshell, so the token cache survives between polls.
remote_digest() {
  local ref=${1#docker.io/} repo tag
  repo=${ref%:*} tag=${ref##*:}
  if [ "$repo" != "$token_repo" ] || [ $((SECONDS - token_at)) -ge $TOKEN_TTL ]; then
    token=$(curl -fsS --max-time 10 "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$repo:pull" | jq -r .token) || return 1
    token_repo=$repo token_at=$SECONDS
  fi
  remote=$(curl -fsSI --max-time 10 -H "Authorization: Bearer $token" -H "Accept: $ACCEPT" \
    "https://registry-1.docker.io/v2/$repo/manifests/$tag" |
    tr -d '\r' | sed -n 's/^docker-content-digest: *//Ip') || return 1
  [ -n "$remote" ]
}

# One check. Returns non-zero after logging a failure.
check() {
  [ -f "$ENV_FILE" ] && [ -f "$OVERRIDE" ] || return 0
  if [ -z "$(docker ps -q --filter "label=com.docker.compose.project=$PROJECT" --filter "label=com.docker.compose.service=superset-light")" ]; then
    mark '!'
    return 0
  fi

  local images image local_digests changed=()
  mapfile -t images < <(sed -n 's/^ *image: *//p' "$OVERRIDE" | sort -u)
  [ ${#images[@]} -gt 0 ] || return 0

  mark .
  for image in "${images[@]}"; do
    remote_digest "$image" || { token_repo=""; log "registry check failed for $image"; return 1; }
    local_digests=$(docker image inspect --format '{{join .RepoDigests " "}}' "$image" 2>/dev/null || true)
    [[ " $local_digests " == *"@$remote "* ]] || changed+=("$image -> $remote")
  done
  [ ${#changed[@]} -gt 0 ] || return 0

  log "new images: ${changed[*]}"
  "${COMPOSE[@]}" pull -q || { log "pull failed"; return 1; }
  "${COMPOSE[@]}" up -d || { log "compose up failed"; return 1; }
  log "stack updated"
}

if ! $loop; then
  check
  exit
fi
while true; do
  check || true
  sleep "$POLL_SECONDS"
done
