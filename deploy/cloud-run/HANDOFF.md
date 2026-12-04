# Handoff: Superset continuous deployment to Google Cloud Run

Status as of 2026-12-04: analysis and design are done. Nothing is built or
provisioned yet. This file is untracked; commit it with the deploy work.

## Goal

A push to the deploy branch triggers a GitHub Action that deploys Superset to
Google Cloud. It is a development environment, so cost matters more than
availability. The user chose the minimal managed option and accepts cold starts.

### Definition of done (falsifiable)

1. After a push to the deploy branch, within about 45 min,
   `https://<cloud-run-url>/health` returns OK and the live revision is labelled
   with that commit SHA.
2. The admin user can log in.
3. A deliberately broken commit fails the health gate, and the previous
   revision keeps serving traffic.

## Decisions taken (do not re-litigate)

| Decision | Choice | Why |
|---|---|---|
| Platform | Cloud Run service + Cloud SQL Postgres | User choice (option C), minimal resources |
| Redis / Celery | None | Development setup. No alerts, reports, thumbnails or async SQL Lab |
| Cache | In-process (`SimpleCache`) or `NullCache` | No Redis, so each instance has its own cache |
| Scaling | min 0, max 1–2 instances, startup CPU boost | Cold starts accepted |
| Size | 1 vCPU, 2 GiB | Superset web needs about 1–2 GB |
| Database | Cloud SQL `db-f1-micro`, 10 GB HDD, automatic daily backups | About $9–10/month, the only always-on cost. No SLA on shared core |
| Database connection | Cloud Run's built-in Cloud SQL socket (`/cloudsql/PROJECT:REGION:INSTANCE`) | No proxy sidecar, no public IP allow-listing |
| Secrets | Secret Manager: `SECRET_KEY`, database password, admin password | Generated once. CD never rotates them |
| Images | Artifact Registry, cleanup policy keeps the last 10 | Cloud Run pulls natively from Artifact Registry |
| GitHub to GCP sign-in | Workload Identity Federation, no JSON keys | |
| Migrations | Cloud Run Job runs `superset db upgrade && superset init` before the service deploy | Traffic never reaches code ahead of the schema |
| Rollback | Send traffic back to the previous revision. Across a migration, restore a Cloud SQL backup | No pg_dump-before-migrate in this design (user accepted) |
| Infrastructure as code | Idempotent `gcloud` bootstrap script in `deploy/cloud-run/` | Lighter than Terraform for one environment |
| Proposed region | `europe-west1` | Tier 1 pricing, close to Spain. Confirm with the user |

## Open questions for the user (blocking)

1. GCP project ID (billing enabled, ideally a new empty project) and region.
2. Build this repo's code, or deploy the official `apache/superset:<release>`
   image? Building is needed only if Superset itself will change. The official
   image deploys in about 2 min; a source build takes 20–40 min.
3. Deploy branch: the repo's default branch is `master`. The user said "main".
   Rename it, or trigger on `master`?
4. Standing permission to create GCP resources in that project and to set
   GitHub secrets and variables on `agentictrain/superset` without asking each
   time.

## Environment facts (verified 2026-12-04)

- Repo `agentictrain/superset` is a **public fork of `apache/superset`**. Its
  default branch is `master`. Actions is enabled. The local `gh` login
  (account `jmnavarro`) has admin rights on the repo, with token scopes
  `repo, read:org, gist, project`. It lacks the `workflow` scope, but git
  pushes go over SSH, so pushing workflow files still works.
- `gcloud` is **not installed** locally. Install it under the home directory
  (no sudo), then the user must run, using the `!` prefix:
  `! gcloud auth login` and `! gcloud auth application-default login`. Their
  account needs Owner on the project for the one-time bootstrap.
- `docker` is installed locally.
- About 60 upstream workflows in `.github/workflows/` run on the fork. Some
  assume Apache's secrets: `docker.yml` pushes to Docker Hub, and the
  `showtime-*` workflows create ephemeral environments. Disable the ones that
  don't apply to the fork; trimming the list is one of the planned steps.

## What the codebase tells us

- `Dockerfile` targets:
  - `superset`: lean + Postgres/MySQL drivers + fastmcp + Playwright
    Chromium. Bigger than needed without reports.
  - `lean`: no database drivers. Needs `psycopg2-binary` added for Postgres.
  - For a source build, consider building `lean` and adding `psycopg2-binary`
    in a thin derived Dockerfile. This skips Chromium, which isn't needed
    without Celery.
- The image's default `CMD` is `/app/docker/entrypoints/run-server.sh`, which
  runs gunicorn. It binds `${SUPERSET_BIND_ADDRESS:-0.0.0.0}:${SUPERSET_PORT:-8088}`
  and is tuned with `SERVER_WORKER_AMOUNT` (default 1),
  `SERVER_THREADS_AMOUNT` (default 20) and `GUNICORN_TIMEOUT` (default 60).
  On Cloud Run, either set `SUPERSET_PORT=8080` or declare container port 8088.
- **Do not reuse the dev config.**
  - `docker/.env` sets `FLASK_DEBUG=true`, `SUPERSET_ENV=development`, a
    hard-coded `SUPERSET_SECRET_KEY` and `SUPERSET_LOAD_EXAMPLES=yes`.
  - `docker/pythonpath_dev/superset_config.py` assumes Redis and turns on
    `ALERT_REPORTS`.
  - Write a separate `superset_config.py` for Cloud Run that reads environment
    variables and secrets. Put it on `PYTHONPATH` or point
    `SUPERSET_CONFIG_PATH` at it.
- `docker/docker-init.sh` is the reference for the init sequence:
  `superset db upgrade`, then `superset fab create-admin`, then
  `superset init`, then optionally `load_examples`. On Cloud Run, split it:
  - a one-time admin-creation job, using the admin password from Secret
    Manager;
  - a per-deploy migrate job that runs `db upgrade` and `superset init`.
- `SECRET_KEY` encrypts the database connection passwords stored in the
  metadata database. **It must never change** once data exists.
- The health endpoint is `/health`. `docker/docker-healthcheck.sh` is the
  in-image check.

## Pricing notes (approximate, check before budgeting)

- Cloud SQL `db-f1-micro`: about $8/month plus storage, per
  [Bytebase's tracker](https://www.bytebase.com/dbcost/cloudsql/instance/db-f1-micro/).
  It has 0.6 GB RAM, about 25 connections and no SLA.
- Cloud Run at min 0 instances should stay within the free tier at
  development traffic. Not verified.
- Memorystore Redis (about $35+/month) was dropped deliberately.

## Next steps (riskiest first, verify each before the next)

1. Get the answers to the open questions above. Install `gcloud`. Have the
   user log in.
2. **Production config**: write `deploy/cloud-run/superset_config.py`
   (environment-driven, cache without Redis, `ALERT_REPORTS` off, no Celery,
   `SQLALCHEMY_DATABASE_URI` through the Cloud SQL socket). Check: the image
   boots locally under `docker run` against a local Postgres, and `/health`
   returns OK.
3. **Bootstrap script** `deploy/cloud-run/bootstrap.sh`, safe to rerun. It
   should:
   - enable the APIs: run, sqladmin, artifactregistry, secretmanager,
     iamcredentials, cloudbuild if needed;
   - create the Artifact Registry repository and its cleanup policy;
   - create the Cloud SQL instance, database and user;
   - create the secrets;
   - create the runtime service account (roles: `cloudsql.client`,
     `secretmanager.secretAccessor`);
   - create the deploy service account (roles: `run.admin`,
     `artifactregistry.writer`, `iam.serviceAccountUser` on the runtime
     service account);
   - create the Workload Identity Federation pool and provider, restricted to
     `repository == agentictrain/superset` and the deploy branch;
   - set the GitHub variables and secrets with `gh`.

   Check: run it twice; the second run makes no changes.
4. **First manual deploy**: run the migrate job, then the admin-creation job,
   then deploy the service. Check: `/health` returns OK and admin login works.
5. **Workflow** `.github/workflows/deploy-cloud-run.yml`:
   - trigger: push to the deploy branch, plus `workflow_dispatch`;
   - `concurrency: { group: deploy-cloud-run, cancel-in-progress: false }`;
   - GitHub environment `dev`;
   - steps: sign in through Workload Identity Federation, build or pull and
     push the image tagged with the SHA, update and run the migrate job and
     wait for it, deploy with `--no-traffic --tag sha-<short>`, check `/health`
     on the tagged URL, then move traffic to the new revision; on failure,
     leave traffic where it was.
   - Pin actions to commit SHAs, as the upstream repo does.
6. **Disable** the upstream workflows that don't apply to the fork, by
   deleting them or adding an `if: github.repository == 'apache/superset'`
   guard.
7. **Planted-failure test**: push a commit that breaks startup. The health
   gate must turn red and traffic must stay on the old revision.
8. Open a PR following `.github/PULL_REQUEST_TEMPLATE.md`, using a
   Conventional Commits title such as
   `feat(deploy): continuous deployment to Cloud Run`. New non-markdown files
   need the ASF license header. Run `pre-commit run` before pushing.
9. Keep a decision log, `deploy/cloud-run/decisions.tsv`, with one row per
   decision (what, why, evidence, result), following the pstack
   show-me-your-work skill.

## Risks to keep in view

- **Syncing the fork with upstream deploys Apache's unreleased `master`.**
  New migrations can be hard to undo. Deploying release tags is safer.
- **Cold start** is likely 20–40 s, because importing Superset is heavy.
  Startup CPU boost and a startup probe allowing about 60 s or more should
  cover it.
- **`db-f1-micro` connection limit**: keep `SERVER_WORKER_AMOUNT=1` and
  SQLAlchemy pool sizes small. With max instances at 2, connection use stays
  well under the limit.
- **Building from source on GitHub runners** takes 20–40 min. Use the
  registry or GHA build cache, and build amd64 only.
