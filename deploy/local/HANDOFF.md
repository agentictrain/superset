# Handoff: running Superset locally with docker compose on this host

Status as of 2026-12-05: the operator uses only the light stack
(`./dev-up-light.sh`). It pulls its two images from Docker Hub. The
`deploy-light-images` GitHub Actions workflow builds and publishes those
images on every push to `deploy` of `agentictrain/superset`.
`./dev-push-light.sh` is the local fallback. The full stack (`./dev-up.sh`)
still works but is not extended. The workflow and `deploy/local/leak-check.sh`
are committed on `deploy` (PRs #1 and #2). The rest of this work is untracked.

Since 2026-12-06 the systemd user service `superset-light-update` checks the
registry every 5 seconds and updates the running light stack when CI publishes
new images. See [Automatic updates](#automatic-updates).

Verified on 2026-12-05:

- Run 47524841883 (merge commit `83acd3ff7211`) went green. `build` pushed
  both SHA tags before `publish` moved `*-latest`.
- Without a login, `docker manifest inspect` resolves `backend-83acd3ff7211`,
  `node-83acd3ff7211`, `backend-latest` and `node-latest`. Each `*-latest`
  digest equals its SHA tag's digest (backend `sha256:bc73e776…`, node
  `sha256:2401c855…`).
- `gh run rerun` on that run went green with `build` skipped, and `publish`
  left `*-latest` on the same digests.
- `git grep <tailscale-ip> origin/deploy` (with the real IP) finds nothing.
- `./dev-up-light.sh` pulled the new images, built nothing, and ended with
  `/health` returning `OK` and `/login/` returning 200 on port 9001. The
  running containers use the digests above.
- `./dev-push-light.sh` (no `--push`) built both images through
  `leak-check.sh` with the full needles scan and passed.

The light stack is running on the CI images from `83acd3ff7211`.

## TL;DR

```bash
cd ~/dev/superset
./dev-up.sh            # full stack (not in use)  -> http://localhost:9000 and http://<tailscale-ip>:9000
./dev-up-light.sh      # light stack -> http://localhost:9001 and http://<tailscale-ip>:9001
```

Login: `admin` / `admin`. The script waits until Superset is healthy and then
prints the URLs.

```bash
./dev-push-light.sh --push   # rebuild the light images from git HEAD and publish them
```

## Why plain `docker compose up` fails here

This host is shared with other users and CI agents. Two
facts of the host break the stock compose files:

1. **Other users' services already hold host ports 80, 8088 and 5432.**
   - The nginx container fails with `failed to bind host port 0.0.0.0:80/tcp:
     address already in use`.
   - The superset container (8088) and the db container (5432) would fail next.
   - We can't see which processes hold these ports (they belong to other users,
     and we don't have sudo), so we can't stop them. Remap our ports instead.
2. **The user's umask is `077`.** Every file in the checkout is readable only by
   `jm` (uid 1004). Containers that run as other users can't read their bind
   mounts:
   - Postgres (uid 999) fails with `ls: cannot open directory
     '/docker-entrypoint-initdb.d/': Permission denied`. It then restart-loops,
     and `superset-init` fails with `Connection refused`.
   - The websocket container (`node`, uid 1000) fails with `Cannot find module
     '/home/superset-websocket/dist/index.cjs'`. The real cause is the unreadable
     `superset-websocket/` directory, not a missing build.
   - Containers that run as root are not affected: superset, the worker, init
     and the node dev server.

## What the scripts do

`dev-up.sh` does all the work. `dev-up-light.sh` runs `dev-up.sh --light`.
Every run does the same things, and running it again is safe:

1. **Picks host ports.** For each port, it keeps the value from the last run
   (stable URLs) if nothing else is using it. Otherwise it tries the default,
   then the next free port. A port held by this stack's own container counts as
   usable.
2. **Writes the env file.** The values only change the host side of compose's
   `${VAR}` interpolation. Inside the containers the ports stay at 5432, 8088
   and so on, because the containers read `docker/.env`, which is not
   modified.
3. **Writes the compose override:**
   - It disables nginx with `profiles: ["nginx"]`. Nginx needs host port :80,
     and its template proxies to `host.docker.internal:8088` and `:8080`, which
     would reach **other users' services**. Dev doesn't need nginx.
   - It binds the webpack dev server to `127.0.0.1` plus the Tailscale IP only,
     so the LAN can't reach it (`ports: !override`). The Tailscale IP comes from
     `tailscale ip -4` on each run. If Tailscale is down, the script skips that
     binding.
   - Light stack without `--build`: it gives `superset-light`,
     `superset-init-light`, `pytest-runner` and `superset-node-light` an
     `image:` on Docker Hub, `pull_policy: always` and `build: !reset null`.
     Compose then pulls the newest images and builds nothing. See
     [Light stack images on Docker Hub](#light-stack-images-on-docker-hub).
4. **Fixes permissions with `chmod -R a+rX`** on
   `docker/docker-entrypoint-initdb.d`, `docker/superset-websocket` and
   `superset-websocket/`. It skips the root-owned `dist` and `node_modules`
   mount stubs. The repo root stays `700`, so other host users still can't get
   into the checkout.
5. **Runs `docker compose up -d`** and retries up to three times. On a fresh
   database volume, `superset-init` can start while Postgres is still doing its
   first-boot restart, and exit 1. A retry runs it against the ready database.
6. **Waits** until `http://localhost:$NODE_PORT/health` returns `OK` and
   `/login/` returns 200 through the dev server, then prints the URLs. The first
   frontend build takes several minutes.

| | Full stack | Light stack |
|---|---|---|
| Compose file | `docker-compose.yml` | `docker-compose-light.yml` |
| Project name | `superset` | `superset-light` |
| Env file (generated) | `.env` | `.env.light` (passed with `--env-file`) |
| Override (generated) | `docker-compose.override.yml` (compose loads it automatically) | `docker-compose-light.override.yml` (passed with `-f`) |
| Ports | superset 8089, db 5433, redis 6379, websocket 8080, node 9000 | node 9001 only |
| Services | db, redis, superset, worker, beat, websocket, node | db-light, superset-light, init-light, node-light |
| Images | built locally | pulled from Docker Hub; built locally with `--build` |

The two stacks use separate project names, so they can run at the same time.
If they shared one, each stack would report the other's containers as orphans.

## Light stack images on Docker Hub

The light stack uses two images, and both live in one public repository,
`docker.io/josemanuelnavarro/superset-dev`:

| Tag | Built from | Used by |
|---|---|---|
| `backend-<sha12>`, `backend-latest` | Dockerfile target `dev` | `superset-light`, `superset-init-light`, `pytest-runner` |
| `node-<sha12>`, `node-latest` | Dockerfile target `superset-node` | `superset-node-light` |

`<sha12>` is the first 12 characters of the git commit the image was built
from. `*-latest` points at the newest push. The first push was commit
`a95e8ab7d066`: backend 2.21 GB, node 1.05 GB, both `amd64` (this host is
`x86_64`).

The images hold only the runtime and the dependencies. Compose still
bind-mounts `./superset`, `./superset-frontend`, `./docker` and the other
source directories over them, so code edits show up without a new image.
Rebuild and push when the dependencies change: `requirements/*.txt`,
`superset-frontend/package-lock.json`, or the `Dockerfile`.

### Rebuild and publish

1. Commit the change. The script builds from `git archive HEAD`, so
   uncommitted edits are not in the image.
2. Run `./dev-push-light.sh` to build both images and run the leak check
   without pushing.
3. Run `./dev-push-light.sh --push` to build, check, and push the SHA tags and
   the `*-latest` tags.
4. Run `./dev-up-light.sh`. It pulls the new `*-latest` images.

`./dev-push-light.sh --push` is safe to run again. If both SHA tags are
already in the registry, it skips the build and only moves `*-latest` to them
(`docker buildx imagetools create`). Use `--force` to rebuild anyway.
`./dev-push-light.sh --check IMAGE` runs only the leak check.

### What the push script does

- It reads only `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` from
  `~/dev/secrets.env` with `sed`. It never sources the file, because the file
  also holds unrelated tokens and `HOST_SUDO`.
- It logs in with `--password-stdin` and a temporary `DOCKER_CONFIG` that it
  deletes on exit. The token never reaches argv or `~/.docker/config.json`.
- It builds with the same targets and build args as `docker-compose-light.yml`:
  `DEV_MODE=true`, plus `INCLUDE_CHROMIUM` and `BUILD_TRANSLATIONS` from the
  environment (default `false`).
- It runs a leak check on each image before any push, through
  `deploy/local/leak-check.sh` (see "The leak-check.sh split" below):
  - It lists `/app`.
  - As root, it searches for `.env*`, `*.override.yml` and `secrets*` files
    outside `/usr`, `node_modules` and `site-packages`. It allows only
    upstream's tracked `docker/.env` and `docker/.env-local.example`.
  - It streams the whole filesystem (`docker export`), the image config and
    the build history through `grep -F`. The search strings are every value
    in `~/dev/secrets.env` except the username, the hostname, the Tailscale IP,
    the tailnet domain and the home directory (`$HOME/`). The strings go to `grep` through a
    file, never argv, and a hit on a secret is reported by key name only.
  - Known limits. Values shorter than 8 characters would match random bytes,
    so the check skips them and prints their key names (today only
    `HOST_SUDO`). `docker export` shows the final filesystem only, so a file
    that one layer adds and a later layer deletes is not scanned. The
    `git archive` context keeps host files out of every layer.
  - The check was tested against planted images. It failed on an image with
    the Tailscale IP in a file, on one with a stray `/app/.env.light`, and on
    one with a real secret value, which it reported as `value of <KEY>`.
- It pushes both SHA tags before either `*-latest` tag. If a push fails,
  `*-latest` never points at a mixed pair, and a rerun finishes the job.
- After the push, it reads `is_private` from the Docker Hub API anonymously
  and prints it.

### Design decisions

- One public repository with `backend-` and `node-` tag prefixes. The owner
  asked for one public repository. It also means `dev-up.sh` needs no login.
- `*-latest` with `pull_policy: always`. The owner wants the local stack to
  follow the newest push. The SHA tags stay for rollback. To roll back, log
  in to Docker Hub and point `*-latest` at an older SHA tag:
  `docker buildx imagetools create --prefer-index=false --tag docker.io/josemanuelnavarro/superset-dev:backend-latest docker.io/josemanuelnavarro/superset-dev:backend-<old-sha>`.
- The build context is `git archive HEAD`, not the working tree. The tracked
  `.dockerignore` does not exclude `.env`, `.env.light`, the override files,
  `deploy/local/` or `docker/.env-local`, and the ignored
  `superset-websocket/config.json` is copied into the websocket build stage.
  A clean export keeps all of them out without a change to a tracked file, and
  it makes the SHA tag match the image content. The export runs with umask 022,
  so the image gets 644 and 755 modes instead of this host's 600 and 700.
- The compose change lives in the generated `docker-compose-light.override.yml`.
  `dev-up.sh` writes it, so the tracked `docker-compose-light.yml` stays
  unchanged. `build: !reset null` removes the `build:` key, so compose can't
  fall back to a local build.
- `--build` is the local fallback. With `--build`, `dev-up.sh` leaves out the
  `image:` lines and compose builds from the working tree as before.
- The account name comes from `DOCKERHUB_USERNAME` in both scripts. Set
  `LIGHT_IMAGE_REPO` to pull from another repository.
- Single architecture (`amd64`). Multi-arch would need QEMU emulation for the
  arm64 build, and no arm64 host uses these images.
- The full stack is unchanged. It still builds locally, and its generated
  `docker-compose.override.yml` is byte-identical to before.

## Automatic updates

`dev-update-light.sh` keeps the running light stack on the newest
`*-latest` images. The systemd user service `superset-light-update` runs
`dev-update-light.sh --loop` from the unit file
`deploy/local/superset-light-update.service`. The unit is linked into
`~/.config/systemd/user/`, not copied, so edits to the tracked file take
effect after `systemctl --user daemon-reload` and a restart. The user has
lingering enabled, so the service runs without a login session and starts at
boot. `Restart=always` brings it back 5 seconds after a crash.

- `./dev-update-light-start.sh` links the unit if needed, enables it at boot,
  starts it, and fails with the service status if it doesn't come up. It
  warns when lingering is off. If the service is already running, it leaves it
  running and does not restart it.
- `./dev-update-light-stop.sh` stops the service and disables it, which also
  removes the link from `~/.config/systemd/user/`. The stack keeps running;
  only the updates stop. It is safe to run when the service is not installed.

Every `POLL_SECONDS` (5 in the unit), the script does this:

1. If the stack's `superset-light` container is not running, it writes `!`
   to the log and does nothing else. It never starts a stopped stack.
2. It reads the `image:` lines from `docker-compose-light.override.yml`. A
   stack started with `--build` has none, so the script writes nothing and
   stops there.
3. It writes `.` to the log. For each image, it sends an anonymous HEAD request
   for the tag's manifest to Docker Hub and compares the `Docker-Content-Digest`
   header with the image's local `RepoDigests`.
4. If any digest differs, it logs the new digests, runs `compose pull -q` and
   `compose up -d`, and logs `stack updated`. `up -d` recreates only the
   containers whose image changed. It also runs `superset-init-light` again,
   which applies migrations.

The log is `~/.cache/superset-light-update.log`. Quiet periods look like
`!!!!....`, one mark per poll. A timestamped line starts on a new line:

```
......
2026-12-06T12:17:40+01:00 new images: docker.io/josemanuelnavarro/superset-dev:node-latest -> sha256:ce4a9604…
2026-12-06T12:18:21+01:00 stack updated
....
```

A failure is logged as `registry check failed for <image>`, `pull failed` or
`compose up failed`, and the loop tries again on the next poll.

### Design decisions

- HEAD requests, not `docker pull`. Docker Hub does not count a manifest HEAD
  against the pull rate limit: `ratelimit-remaining` stayed at 100 after the
  checks. A `docker pull` on every poll would use up the anonymous limit,
  which everyone on this host's IP shares. The script runs `docker pull` only
  when a digest changed.
- One registry token is reused for 240 seconds (tokens last 300), so a poll
  costs two HEAD requests and no token request.
- A systemd service, not cron. Cron can't run more often than once a minute.
- `flock` on `$XDG_RUNTIME_DIR/superset-light-update.lock` allows only one
  checker at a time. A second copy exits with `another dev-update-light.sh is
  running`. `dev-up.sh` does not take the lock.
- The script does not wait for `/health` after an update, the way
  `dev-up.sh` does. If an image is broken, the stack stays broken until
  someone reads the log.

### Verified on 2026-12-06

- With nothing changed, a run wrote only `.`. With the stack down, it wrote
  only `!`.
- A simulated update: the local `node-latest` tag was pointed at another image.
  The script found the mismatch, pulled (which restored the tag), ran
  `up -d` (init ran again and exited 0), and the next poll found nothing to
  update.
- With `docker ps` stubbed to report the stack as up, 3 polls sent 6 HEAD
  requests and 1 token request.
- The service runs from the linked unit, writes `!` while the stack is down
  and `.` while it is up.

## CI: deploy-light-images workflow

`.github/workflows/deploy-light-images.yml` on `agentictrain/superset`
publishes the same four tags as `./dev-push-light.sh --push`, so a manual push
is needed only when CI is down. It runs only in `agentictrain/superset`, never
in forks or upstream.

### Trigger

Every push to `deploy` (each merged PR) starts a run. There is no path filter.
Every push rebuilds, so `*-latest` always matches the tip of `deploy`. The GHA
layer cache keeps a rebuild short when the dependencies did not change. Runs
go one at a time in commit order (`concurrency: deploy-light-images`).

The run has three jobs:

1. `plan` checks anonymously whether `backend-<sha12>` and `node-<sha12>`
   already exist. If both exist and `force` is not set, `build` is skipped.
2. `build` runs one leg per image. Each leg builds from a clean checkout,
   runs `deploy/local/leak-check.sh`, logs in and pushes only its SHA tag.
3. `publish` moves `backend-latest` and `node-latest` to the SHA tags with
   `docker buildx imagetools create`, but only when the commit is still the
   tip of `deploy`. An older run never moves `*-latest` back. The step
   summary lists the digests.

A rerun after a partial failure finishes the job. A rerun of a green run skips
`build` and points `*-latest` at the same digests again.

### Secrets and rotation

The workflow uses two repository secrets, `DOCKERHUB_USERNAME` and
`DOCKERHUB_TOKEN`. They reach only the `docker/login-action` steps and the
repository name. GitHub masks the username in the logs, so tags show as
`docker.io/***/superset-dev:...`.

To rotate the token:

1. Create a new Docker Hub access token with read and write access, and put it
   in `~/dev/secrets.env` as `DOCKERHUB_TOKEN=`.
2. Copy it to GitHub without printing it:
   `sed -n 's/^DOCKERHUB_TOKEN=//p' ~/dev/secrets.env | tr -d '\n' | gh secret set DOCKERHUB_TOKEN -R agentictrain/superset`
3. Check the update time with `gh secret list -R agentictrain/superset`.
4. Revoke the old token on Docker Hub.

Pass `-R agentictrain/superset` to every `gh` command. In a fork, `gh`
defaults to `apache/superset`.

### Force a rebuild

```bash
gh workflow run deploy-light-images.yml -R agentictrain/superset --ref deploy -f force=true
```

### Roll back

Point `*-latest` at an older pair of SHA tags. Move both, so the pair stays
matched:

```bash
REPO=docker.io/josemanuelnavarro/superset-dev OLD=<old-sha12>
docker login docker.io
docker buildx imagetools create --prefer-index=false --tag $REPO:backend-latest $REPO:backend-$OLD
docker buildx imagetools create --prefer-index=false --tag $REPO:node-latest $REPO:node-$OLD
```

The next push to `deploy` moves `*-latest` forward again.

### Why CI skips the value scan

`leak-check.sh` has two parts. The structural check always runs. It lists
`/app` and fails on any `.env*`, `*.override.yml` or `secrets*` file outside
`/usr`, `node_modules` and `site-packages`, except upstream's `docker/.env`
and `docker/.env-local.example`. The value scan runs only when a needles file
is given.

CI passes no needles file. The runner has none of this host's secrets, its
Tailscale IP, its tailnet name or the home directory. The build context is a clean
checkout of the commit, and the Docker Hub token reaches only the login steps.
There is nothing host-specific to look for.

### The leak-check.sh split

`deploy/local/leak-check.sh IMAGE [NEEDLES_FILE]` is tracked, so CI and this
host run the same check. The needles file has one `NAME=value` per line, and a
hit is reported as `value of NAME`, never as the value. Values under 8
characters are skipped and named.

`dev-push-light.sh` stays untracked. It writes the needles file (every value
in `~/dev/secrets.env` except the username, plus `hostname`, `tailscale_ip`,
`tailnet_domain` and `home_path`) to a temporary directory and calls the
script. `--check IMAGE` works as before.

The script was tested on planted `busybox` images before the commit. A clean
image passed, an image with `/app/.env.light` failed, and an image with a
planted value failed and was reported as `value of PLANTED_KEY` without the
value.

## Commands

```bash
./dev-up.sh --help
./dev-up.sh [--light] [--build] [--logs]  # start; --build rebuilds images (light: instead of pulling), --logs follows logs afterwards
./dev-push-light.sh [--push] [--force]    # build the light images from HEAD, leak-check, and with --push publish
./dev-push-light.sh --check IMAGE         # leak check only
./dev-up.sh [--light] --down              # stop; volumes (data) are kept
./dev-update-light.sh [--loop]            # update the running light stack if *-latest moved (once, or every $POLL_SECONDS)

# Auto-update service
./dev-update-light-start.sh                          # install, enable at boot and start
./dev-update-light-stop.sh                           # stop and disable (the stack keeps running)
systemctl --user status superset-light-update
systemctl --user restart superset-light-update       # after editing the script or the unit (unit: daemon-reload first)
tail -c 300 ~/.cache/superset-light-update.log

# Raw compose, with the same files the script uses
docker compose -p superset ps                       # full stack, loads .env and the override automatically
docker compose -p superset logs -f superset superset-init
docker compose -p superset-light --env-file .env.light \
  -f docker-compose-light.yml -f docker-compose-light.override.yml ps

# Health
curl -s localhost:9000/health    # through the dev server (full)
curl -s localhost:8089/health    # backend directly (full only; the light stack doesn't publish it)
curl -s localhost:9001/health    # light

# Reset the database (deletes data; examples load again on the next start)
./dev-up.sh --down && docker volume rm superset_db_home && ./dev-up.sh
./dev-up.sh --light --down && docker volume rm superset-light_db_home_light && ./dev-up-light.sh

# Skip loading examples to start faster
SUPERSET_LOAD_EXAMPLES=no ./dev-up.sh
```

## Tailscale

- This node belongs to another user. Its address is `<tailscale-ip>`, and its
  name is `<hostname>.<tailnet>.ts.net`.
- Use the raw IP. Webpack's `allowedHosts` (`superset-frontend/webpack.config.js`)
  accepts IP addresses, but it rejects `*.ts.net` hostnames with "Invalid Host
  header". To use the hostname, add `.ts.net` to that list.
- **Don't touch `tailscale serve`.** Its `:443` already proxies to
  `127.0.0.1:10000`, which is another user's service. If HTTPS is ever needed,
  the node owner can add a separate port, for example
  `tailscale serve --https=8443 http://127.0.0.1:9000`.
- Still open: the stock `docker-compose.yml` binds superset (8089) and websocket
  (8080) on `0.0.0.0`, so every network interface can reach them, not only
  Tailscale. They could be limited to localhost plus the Tailscale IP with the
  same `ports: !override` approach. This has not been done.

## Files

| Path | Kind | Notes |
|---|---|---|
| `dev-up.sh`, `dev-up-light.sh` | scripts | Listed in `.git/info/exclude`, but commit `a95e8ab7d0` on the `deploy` branch tracks the earlier versions, so git shows the new `dev-up.sh` as modified |
| `dev-push-light.sh` | script | Untracked; listed in `.git/info/exclude`. Local fallback for CI. It builds the needles file and calls `leak-check.sh` |
| `deploy/local/leak-check.sh` | script | Tracked since commit `e0edfe2d88`. The image leak check that CI and `dev-push-light.sh` share |
| `.github/workflows/deploy-light-images.yml` | workflow | New in commit `e0edfe2d88`. Builds and publishes the light images on every push to `deploy` |
| `dev-update-light.sh` | script | Tracked. Updates the running light stack when `*-latest` moves; see [Automatic updates](#automatic-updates) |
| `dev-update-light-start.sh`, `dev-update-light-stop.sh` | scripts | Tracked. Start/enable and stop/disable the updater service |
| `deploy/local/superset-light-update.service` | systemd user unit | Tracked. Linked into `~/.config/systemd/user/`; runs `dev-update-light.sh --loop` |
| `.env`, `.env.light` | generated | Both in `.gitignore` |
| `docker-compose.override.yml` | generated | In `.gitignore` again since commit `213218154b`, which also untracked it. Commit `a95e8ab7d0` had committed a copy with the Tailscale IP. That copy is still in the published history, and the history was not rewritten |
| `docker-compose-light.override.yml` | generated | In `.gitignore` |
| `deploy/local/HANDOFF.md` | this file | Tracked since commit `7695c82509` |

The scripts regenerate these env and override files on every run, so edit the
scripts, not the files.

## Gotchas and leftovers

- Docker Hub allows this account 200 pulls per 6 hours. `pull_policy: always`
  checks the registry on every `./dev-up-light.sh`. An unchanged image costs a
  manifest check, not a layer download.
- The auto-update service sends about 35,000 HEAD requests a day to Docker
  Hub. They don't count against the pull limit, but Docker Hub could still
  throttle them. If the log shows `registry check failed`, raise
  `POLL_SECONDS` in the unit file.
- The light stack's Postgres data lives in the named volume
  `superset-light_db_home_light`. It survives `--down`, restarts and image
  updates; only `down -v` or `docker volume rm` deletes it.
- Pushed images are public. Rerun the leak check whenever you change what the
  Dockerfile copies, and never add host files to the committed tree.

- After a fresh `git checkout` or new files under the mounted directories, the
  `chmod` is needed again. Running the script does it.
- `chmod` prints `Operation not permitted` for the root-owned mount stubs
  (`superset-websocket/dist`, `node_modules`, `config.json`). This is expected
  and harmless.
- Redis logs a `vm.overcommit_memory` warning. It's harmless for dev, and fixing
  it needs root.
- If the frontend reports `ENOSPC ... file watchers`, raise
  `fs.inotify.max_user_watches`. That needs root.
- Before the light stack got its own project name, someone also ran
  `docker-compose-light.yml` by hand under the `superset` project. Use the
  scripts to avoid that kind of mix-up.
