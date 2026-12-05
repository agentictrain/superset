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

# Check a built image for files and strings that must never be published.
#
#   leak-check.sh IMAGE [NEEDLES_FILE]
#
# The structural check always runs: it lists /app and fails on any .env*,
# *.override.yml or secrets* file outside /usr, node_modules and site-packages,
# except upstream's tracked docker/.env and docker/.env-local.example.
#
# With NEEDLES_FILE, it also streams the image filesystem, config and history
# through grep -F. Each line of the file is NAME=value. A hit is reported by
# NAME only, never by value. Values shorter than 8 characters would match
# random bytes, so they are skipped and named.
set -euo pipefail

img=${1:?usage: leak-check.sh IMAGE [NEEDLES_FILE]}
needles=${2:-}

work=$(mktemp -d)
cid=""
cleanup() {
  [ -z "$cid" ] || docker rm "$cid" >/dev/null
  rm -rf "$work"
}
trap cleanup EXIT

echo "--- leak check: $img ($(docker image inspect -f '{{.Size}}' "$img" | numfmt --to=iec))"
docker run --rm --entrypoint ls "$img" -la /app

# shellcheck disable=SC2016 # the find expression runs inside the image
docker run --rm --user 0 --entrypoint sh "$img" -c \
  'find / -xdev \( -path /proc -o -path /sys -o -path /usr -o -name node_modules -o -name site-packages \) -prune \
     -o \( -name ".env*" -o -name "*.override.yml" -o -name "secrets*" \) -print' > "$work/files" \
  || { echo "leak check could not list files in $img" >&2; exit 1; }
bad=$(grep -vxE '/app/docker/\.env|/app/docker/\.env-local\.example' "$work/files" || true)
if [ -n "$bad" ]; then
  echo "LEAK: unexpected files in $img:" >&2
  echo "$bad" >&2
  exit 1
fi

if [ -z "$needles" ]; then
  echo "clean: no stray .env/override/secrets files (value scan skipped: no needles file)"
  exit 0
fi

awk -F= 'length($0) > length($1) + 1 && length($0) - length($1) - 1 < 8 {
  print "note: value of " $1 " is under 8 characters and is not scanned" }' "$needles"
sed 's/^[^=]*=//' "$needles" | awk 'length($0) >= 8' | sort -u > "$work/values"
[ -s "$work/values" ] || { echo "leak check: no scannable values in $needles" >&2; exit 1; }

cid=$(docker create "$img")
set +e
{ docker export "$cid" && docker image inspect "$img" && docker history --no-trunc "$img"; } \
  | grep -aoFf "$work/values" > "$work/hits"
st=("${PIPESTATUS[@]}")
set -e
# grep exits 1 when nothing matches. Any other status, or a failed export, is inconclusive.
if [ "${st[0]}" != 0 ] || [ "${st[1]}" -gt 1 ]; then
  echo "leak check could not read $img" >&2
  exit 1
fi

if [ -s "$work/hits" ]; then
  echo "LEAK: $img contains host-specific or secret strings:" >&2
  sort -u "$work/hits" | awk -F= 'NR == FNR { hit[$0] = 1; next }
    { name = $1; value = substr($0, length(name) + 2); if (value in hit) print "  value of " name }' \
    - "$needles" >&2
  exit 1
fi
echo "clean: no secret values, host names or IPs, no stray .env/override/secrets files"
