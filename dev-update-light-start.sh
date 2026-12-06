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

# Start the light-stack updater (systemd user service superset-light-update) and
# enable it at boot. Links deploy/local/superset-light-update.service into
# ~/.config/systemd/user/ on first use. Safe to re-run. See deploy/local/HANDOFF.md.
set -euo pipefail

cd "$(dirname "$(readlink -f "$0")")"

UNIT=superset-light-update.service
LOG=~/.cache/superset-light-update.log

mkdir -p ~/.cache
[ "$(loginctl show-user "$USER" -p Linger --value 2>/dev/null)" = yes ] ||
  echo "warning: lingering is off; the updater stops when you log out (loginctl enable-linger needs an admin)" >&2

systemctl --user daemon-reload
systemctl --user enable --now "$PWD/deploy/local/$UNIT"
sleep 1
systemctl --user is-active --quiet "$UNIT" || {
  echo "$UNIT failed to start:" >&2
  systemctl --user status "$UNIT" --no-pager >&2 || true
  exit 1
}
echo "$UNIT is running; log: $LOG"
