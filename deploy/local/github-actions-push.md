/pstack:poteto-mode Add a GitHub Actions workflow to `agentictrain/superset` that builds the two light-stack dev images and pushes them to Docker Hub on every push to `deploy`, so each merge into `deploy` publishes new images. Every decision is made below. Run end to end without asking the operator. Stop and report only if a step fails in a way this prompt doesn't cover.

## Context (checked 2026-12-05)
- Read `deploy/local/HANDOFF.md` ("Light stack images on Docker Hub", "What the push script does", "Design decisions") and `dev-push-light.sh` first. The workflow must produce the same images the script does.
- The operator uses only the light stack (`docker-compose-light.yml`). The full stack stays as it is. Don't extend it or build images for it.
- `agentictrain/superset` is a **public** fork of `apache/superset`. Actions are enabled, all actions allowed. The repo has no Actions secrets yet.
- `origin/deploy` is at `a95e8ab7d0`. Local `deploy` is one commit ahead with `213218154b`. That commit stops tracking `docker-compose.override.yml`, which had leaked this host's Tailscale IP, and adds both generated overrides and `.env.light` to `.gitignore`. Your branch includes it, so the PR publishes the fix.
- Lesson from that leak: nothing generated on this host goes into a commit or an image. Generated files carry host details: the Tailscale IP, the tailnet name, the home directory, ports.
- The worktree has uncommitted changes to the tracked `dev-up.sh`, and `deploy/local/` is untracked. Neither is part of this change. Stage files by explicit path only, never with `git add .` or `-A`.
- `.dockerignore` already excludes `**/.git` and `**/.github`.
- None of the upstream workflows trigger on pushes to `deploy`. Many run on `pull_request`, so the PR will start upstream CI.
- `gh` in a fork defaults to the parent repo. Pass `-R agentictrain/superset` / `--repo agentictrain/superset` on every `gh` command.

## Decisions
1. **Trigger.** `push` to `deploy`, with no path filter, plus `workflow_dispatch` with a boolean input `force` (default `false`). Every push rebuilds, so `*-latest` always matches the tip of `deploy`. The GHA layer cache keeps rebuilds where dependencies didn't change cheap, and public repos pay nothing for Actions minutes. Every job gets `if: github.repository == 'agentictrain/superset'`.
2. **File.** `.github/workflows/deploy-light-images.yml`. Upstream has no file with that name, so merges from `apache/superset` won't conflict. Don't modify any upstream workflow, the `Dockerfile`, or any tracked compose file.
3. **Images.** Same contract as `dev-push-light.sh`:
   - Repository `docker.io/${{ secrets.DOCKERHUB_USERNAME }}/superset-dev`.
   - Dockerfile target `dev` makes `backend-<sha12>` and `backend-latest`. Target `superset-node` makes `node-<sha12>` and `node-latest`. `<sha12>` is the first 12 characters of `github.sha`.
   - Build args `DEV_MODE=true`, `INCLUDE_CHROMIUM=false`, `BUILD_TRANSLATIONS=false`. Platform `linux/amd64` only.
   - The context is the `actions/checkout` tree at `github.sha`, checked out with `persist-credentials: false`. That tree is a clean copy of the commit, the same as the script's `git archive`.
4. **Jobs.**
   - `plan`: anonymously runs `docker buildx imagetools inspect` on both SHA tags. It outputs `skip=true` when both exist and `inputs.force` is not `true`.
   - `build`: `needs: plan`, `if: needs.plan.outputs.skip != 'true'`, matrix `target: [backend, node]`. Each leg follows these steps:
     1. Free disk space by deleting `/usr/share/dotnet`, `/usr/local/lib/android`, `/opt/ghc` and `/opt/hostedtoolcache/CodeQL`. The backend image is 2.2 GB and the node image 1.05 GB.
     2. Check out the code and set up buildx.
     3. Build with `docker/build-push-action`, `load: true`, `push: false`. Use the cache with `cache-from`/`cache-to: type=gha,scope=<target>` and `mode=max` on `cache-to`.
     4. Run `deploy/local/leak-check.sh <image>`.
     5. Log in with `docker/login-action`.
     6. Push only the SHA tag with `docker push`.
   - `publish`: `needs: [plan, build]`. Write its condition out in full, because a skipped `needs` job otherwise skips this job too: `if: ${{ !cancelled() && needs.plan.result == 'success' && (needs.build.result == 'success' || needs.build.result == 'skipped') }}`. Steps:
     1. Check that `github.sha` is still the tip of `deploy` with `git ls-remote https://github.com/${{ github.repository }} refs/heads/deploy`. No checkout is needed because the repo is public. If it isn't the tip, skip the move and write that to `$GITHUB_STEP_SUMMARY`.
     2. Otherwise log in and move `backend-latest` and then `node-latest` to the SHA tags with `docker buildx imagetools create`.
     3. Write both digests to the step summary.
   - SHA tags are pushed only in `build`, and `*-latest` moves only in `publish`. So the SHA tags always land first, and `*-latest` never points at a mixed pair. A rerun after a partial failure finishes the job.
5. **Concurrency.** `concurrency: { group: deploy-light-images, cancel-in-progress: false }`. Runs go one at a time in order. The tip check stops an older commit from moving `*-latest` back.
6. **Runner and actions.** `runs-on: ubuntu-26.04`, to match upstream `docker.yml`. Pin every third-party action the same way `.github/workflows/docker.yml` does. Top-level `permissions: contents: read`. `timeout-minutes: 90` on `build` and `10` on the other jobs. Secrets go only to the login steps. Never `echo` a secret.
7. **Leak check.**
   - Move `leak_check` out of `dev-push-light.sh` into a committed script, `deploy/local/leak-check.sh IMAGE [NEEDLES_FILE]`. Give it an ASF license header and `set -euo pipefail`, and make it executable (`git update-index --chmod=+x`).
   - The structural part always runs:
     - list `/app`
     - as root, find `.env*`, `*.override.yml` and `secrets*` outside `/usr`, `node_modules` and `site-packages`
     - allow only upstream's `docker/.env` and `docker/.env-local.example`
   - The value scan streams `docker export`, the image config and the history through `grep -F -f NEEDLES_FILE`. It runs only when a needles file is given. A hit reports the key name, never the value.
   - `dev-push-light.sh` builds its needles file as it does today and calls the script. The needles are the secret values plus the hostname, the Tailscale IP, the tailnet domain and the home directory (`$HOME/`). The script stays untracked and keeps working as the local fallback, including `--check IMAGE`.
   - CI calls the script without a needles file. Write the reason in a comment in the workflow: the runner has none of the host's secrets, the Tailscale IP or the home directory, the build context is a clean checkout, and the Docker Hub token reaches only the login steps.
   - Prove the extracted script works on planted images before you commit it. Use small images built `FROM busybox`, not Superset images:
     - a clean image passes
     - an image with `/app/.env.light` fails
     - with a needles file, an image holding a planted value fails, and the output names the key, not the value
   - Then run `./dev-push-light.sh` without `--push` to confirm the local path still builds and passes.
8. **Secrets.** Set `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` on `agentictrain/superset`:
   ```
   sed -n 's/^NAME=//p' ~/dev/secrets.env | gh secret set NAME -R agentictrain/superset
   ```
   Never `source` the file, put a value in argv, or print a value. Don't read any other key in that file. Verify the result with `gh secret list -R agentictrain/superset`, which shows names only.
9. **Validation before pushing.**
   - Run `actionlint` on the workflow. If it isn't installed, run `docker run --rm -v "$PWD:/repo:ro" -w /repo rhysd/actionlint:latest .github/workflows/deploy-light-images.yml`.
   - Run `shellcheck` on `deploy/local/leak-check.sh`.
   - Run `git add` on the two files, then `pre-commit run --files <the two files>`.
10. **Delivery.** You are authorized to push a branch, open a PR, merge it, and update local `deploy`.
    1. From local `deploy` at `213218154b`, create branch `ci/deploy-light-images`. Commit only `.github/workflows/deploy-light-images.yml` and `deploy/local/leak-check.sh`. Use a Conventional Commit message, for example `ci(deploy): build and push light dev images on push to deploy`.
    2. Push the branch to `origin`.
    3. Open the PR with `gh pr create --repo agentictrain/superset --base deploy --head ci/deploy-light-images`. Never open anything against `apache/superset`.
    4. Don't wait for the upstream `pull_request` checks. They don't test this change.
    5. Merge with `gh pr merge --repo agentictrain/superset --merge --delete-branch`.
    6. Update local `deploy` with `git checkout deploy && git pull --ff-only`. Leave the uncommitted `dev-up.sh` changes alone.
    7. Watch the run that the merge started with `gh run watch -R agentictrain/superset`. The first cold build can take 30 to 60 minutes.

## Done means
- The run from the merge goes green. Its log shows both SHA tags pushed in `build` before `publish` moved `*-latest`.
- Without a login, `docker manifest inspect` resolves `backend-<sha12>`, `node-<sha12>`, `backend-latest` and `node-latest` for the merge commit. The `*-latest` digests equal the SHA-tag digests.
- `gh run rerun` on the same run goes green, `build` shows as skipped, and `publish` keeps `*-latest` where it was.
- `git grep <tailscale-ip> origin/deploy` (with the real IP) finds nothing.
- `./dev-up-light.sh` pulls the new images. `/health` returns `OK` and `/login/` returns 200 on port 9001.
- `deploy/local/HANDOFF.md` has a new section, "CI: deploy-light-images workflow", that covers:
  - the trigger
  - the secrets and how to rotate them
  - forcing a rebuild with `gh workflow run deploy-light-images.yml -R agentictrain/superset --ref deploy -f force=true`
  - rollback with `imagetools create`
  - why CI skips the value scan
  - the `leak-check.sh` split

  Update the status and verified-on lines at the top, and the Files table: `leak-check.sh` is tracked, and the workflow file is new.
- The memory note `local-docker-compose-env.md` mentions the workflow and says the light stack is the one in use.

## Don'ts
- Don't commit `HANDOFF.md`, this prompt file, `dev-up.sh`, `dev-up-light.sh`, `dev-push-light.sh`, `.env*`, either override file, or anything from `~/dev/secrets.env`.
- Don't rewrite or force-push `deploy`. The old IP stays in the history of `a95e8ab7d0`, and the operator accepted that.
- Don't touch `tailscale serve`, other users' ports, or the full stack.
