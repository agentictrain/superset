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

# Stop the light-stack updater (systemd user service superset-light-update) and
# keep it from starting at boot. The stack itself keeps running. Safe to re-run;
# ./dev-update-light-start.sh turns it back on. See deploy/local/HANDOFF.md.
set -euo pipefail

UNIT=superset-light-update.service

if ! systemctl --user cat "$UNIT" >/dev/null 2>&1; then
  echo "$UNIT is not installed"
  exit 0
fi
systemctl --user disable --now "$UNIT"
echo "$UNIT stopped and disabled"
