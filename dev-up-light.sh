#!/usr/bin/env bash
# Light stack (docker-compose-light.yml); see dev-up.sh --help.
exec "$(dirname "$(readlink -f "$0")")/dev-up.sh" --light "$@"
