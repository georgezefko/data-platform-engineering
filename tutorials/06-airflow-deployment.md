# Deploying Airflow on the Local Platform

> Tested end to end on `kind`: dev and prod, DAG runs against BigQuery, and team releases promoted from dev to prod. The release scenarios are in the monorepo's [tested scenarios](https://github.com/georgezefko/airflow-monorepo/blob/main/docs/tested-scenarios.md). See [Status](#status) for what's left.

This is the deploy half of a CI/CD showcase. The other half, how teams build, test and release their DAGs, is the [`airflow-monorepo` README](https://github.com/georgezefko/airflow-monorepo#tutorial). Its steps 0–4 set up CI and releases; its step 5 points back here.

This tutorial adds Apache Airflow 3 to the platform as two environments, **dev** and **prod**, both deployed by Argo CD from the official Helm chart. DAGs are not stored in this repo or baked into the image: they live in a separate repo, [`airflow-monorepo`](https://github.com/georgezefko/airflow-monorepo), and Airflow pulls them at runtime as **Git DAG bundles**, one per team.

## How it fits in the platform

```
airflow-monorepo (GitHub)
  ├── CI builds image ──▶ Artifact Registry: airflow:<version>-<sha>
  │                              │  make airflow-image (pull + load into kind)
  │                              ▼
  └── teams/*/dags ─────▶ Airflow DAG processor (GitDagBundle, one per team)

argo/apps/airflow-dev-application.yaml   ─▶ namespace develop  (Helm chart 1.22.0)
argo/apps/airflow-prod-application.yaml  ─▶ namespace prod     (Helm chart 1.22.0)
                                               │
                                               ▼
                          platform Postgres (develop): databases airflow_dev / airflow_prod
```

| Piece | Where |
|---|---|
| Argo CD apps | `argo/apps/airflow-dev-application.yaml`, `argo/apps/airflow-prod-application.yaml` |
| Shared chart values | `apps/airflow-helm/common/values.yaml` |
| Per-env values (image tag, DB, DAG bundles) | `apps/airflow-helm/dev/values.yaml`, `apps/airflow-helm/prod/values.yaml` |
| Metadata DB creation | `apps/postgres/base/airflow-db-job.yaml` |
| Helper scripts | `scripts/airflow-image.sh`, `scripts/airflow-secrets.sh`, `scripts/airflow-ui.sh` |

---

## Design choices

### Two environments from one chart

Both Argo apps use the same multi-source pattern as Mage and Airbyte. The chart comes from `https://airflow.apache.org` and the values come from this repo, layered `common` then `dev` or `prod`:

```yaml
sources:
  - repoURL: "https://airflow.apache.org"
    chart: airflow
    targetRevision: "1.22.0"
    helm:
      releaseName: "airflow"
      valueFiles:
        - $values/apps/airflow-helm/common/values.yaml
        - $values/apps/airflow-helm/dev/values.yaml
  # values only (no path): with a path Argo would also apply the folder's files as manifests
  - repoURL: "https://github.com/georgezefko/data-platform-engineering.git"
    targetRevision: HEAD
    ref: values
```

### Executor and metadata database

- **KubernetesExecutor**: every task runs in its own pod, so no Celery workers or Redis are needed.
- **No bundled Postgres** (`postgresql.enabled: false`). Airflow uses the platform Postgres in `develop` (`postgres.develop.svc.cluster.local`), with one database per environment: `airflow_dev` and `airflow_prod`.
- Postgres's `init.sql` only runs on an empty volume, so it can't add databases to a cluster that already exists. A Job in the Postgres app (`apps/postgres/base/airflow-db-job.yaml`) creates the two databases instead, and skips any that already exist.

> **Gotcha:** this was first written as a PostSync hook, and it never ran. Argo doesn't count hooks when it compares Git with the cluster. `postgres-app` was already Synced, so adding the hook created no diff, auto-sync never started, and the hook never fired. With no databases, the Airflow migration job failed until it hit its backoff limit. As a plain resource, the missing Job makes the app OutOfSync, so Argo creates it.

### Helm hooks as Argo sync hooks

Argo CD does not run Helm hooks the way Helm does, so the chart's migration and user-creation jobs are switched over to Argo hooks:

```yaml
migrateDatabaseJob:
  useHelmHooks: false
  jobAnnotations:
    argocd.argoproj.io/hook: Sync
    argocd.argoproj.io/hook-delete-policy: BeforeHookCreation
createUserJob:
  useHelmHooks: false
  jobAnnotations:
    argocd.argoproj.io/hook: PostSync
    argocd.argoproj.io/hook-delete-policy: BeforeHookCreation
```

### DAGs as Git bundles

Each team's DAG folder in `airflow-monorepo` is a separate bundle. Promoting a release means changing `tracking_ref` for that team, nothing else:

- **dev** tracks `main` for every team, so a merge in `airflow-monorepo` goes live with no change in this repo.
- **prod** pins each team to a release tag (for example `sales-v1.0.1`). Teams without a tag yet still track `main`.

```yaml
dagProcessor:
  dagBundleConfigList:
    - name: sales
      classpath: airflow.providers.git.bundles.git.GitDagBundle
      kwargs: {repo_url: "https://github.com/georgezefko/airflow-monorepo.git", tracking_ref: sales-v1.0.1, subdir: teams/sales/dags}
```

### Image: loaded into kind, never pulled

The image is built by `airflow-monorepo` CI and pushed to Google Artifact Registry as `airflow:<airflow-version>-<git-sha>` (the tag is in each env's values file). The containerised apps the DAGs run as pods (`bq-extract`, `pg-load`) are pushed to the same registry, tagged by a hash of their folder. Registry tokens last only an hour, so the cluster never pulls the image itself: it is loaded into the kind node ahead of time, and the chart uses `pullPolicy: IfNotPresent`.

### Secrets outside git

Two Secrets are created by a script rather than committed. Argo doesn't manage them, so `prune` leaves them alone:

- **`airflow-gcp-adc`**: your gcloud Application Default Credentials, mounted at `/opt/gcp/adc.json` in every component and task pod (`GOOGLE_APPLICATION_CREDENTIALS`), so DAGs can reach BigQuery.
- **`airflow-keys`**: the fernet, API and JWT keys. If the chart generated them, Argo would rotate them on every sync, and a new fernet key would make stored connections unreadable. The script creates them once and never rotates them.

Where they live, and when to re-run the script:

- **Only in the kind cluster.** They are plain Kubernetes Secrets, not stored in Google Secret Manager, Git or Argo. `airflow-gcp-adc` is a copy of your local ADC file, and `airflow-keys` exists nowhere else.
- **After `make reset` or `make kind-down`**, both are gone: run `make airflow-secrets` after the next `make up`. The new random keys are fine, because the Airflow databases went with the cluster, so nothing is still encrypted with the old fernet key.
- **After `gcloud auth application-default login`**, your ADC file changes: re-run `make airflow-secrets` to refresh the copy. It leaves `airflow-keys` alone.
- **Dev and prod have different keys.** The script generates `airflow-keys` separately per namespace. This matters for the UI login, see [step 5](#5-open-the-ui).

To keep them outside the cluster (to survive rebuilds or share across clusters), the usual next step is the External Secrets Operator syncing from Google Secret Manager. For a local kind setup, the script is enough.

### Probes sized for a crowded kind node

Airflow 3 is slow to start: every component imports all of Airflow, and the scheduler also imports the DAGs' libraries (Cosmos/dbt). On one kind node shared with the rest of the platform, the chart's default probes killed the pods before they were up. The api-server failed its startup probe with `connection refused` and exited with code 143. The scheduler failed with `No alive jobs found`. Each restart booted Airflow again, which kept the node's CPU high and made the next start even slower.

`apps/airflow-helm/common/values.yaml` gives both components more room:

```yaml
config:
  api:
    workers: 1  # default 4: each worker imports all of Airflow at startup
apiServer:
  startupProbe:
    periodSeconds: 10
    timeoutSeconds: 20
    failureThreshold: 30  # up to 5 min to come up
scheduler:
  startupProbe:  # default gave up after ~1-2 min; boot (cosmos/dbt imports) takes longer
    periodSeconds: 10
    timeoutSeconds: 60
    failureThreshold: 30
  livenessProbe:
    initialDelaySeconds: 30
    periodSeconds: 60
    timeoutSeconds: 60
    failureThreshold: 5
```

While a rollout is in progress, the old pods keep crash-looping until the new ones are Ready. That's normal: judge by the newest pods.

### GCP is one choice, not a requirement

This setup uses Google Cloud because the dbt models run on BigQuery. Two pieces are swappable without touching the CI/CD flow:

- **The warehouse.** dbt and the apps could target another database instead of BigQuery, for example StarRocks, which already runs on this platform (`make starrocks-pf`), or the platform Postgres that `pg-load` already writes to. You'd change the dbt profile and adapter in the monorepo and drop the `airflow-gcp-adc` secret.
- **The registry.** Artifact Registry could be Docker Hub, GitHub Container Registry or any other registry. Change `images.airflow.repository` and `APPS_REGISTRY` in the values, and the push target in the monorepo's workflows. With a registry whose tokens don't expire hourly, the cluster could pull images itself with an image pull secret instead of `make airflow-image`.

Remote logs and the apps' data folder use GCS buckets for the same reason; any object store Airflow supports would do.

### Image vs. bundles: what a release changes

- **The image is the runtime:** Airflow, Python packages, providers. Dev and prod each pin their own tag. Every task pod uses that image.
- **Bundles are the DAG code**, pulled from Git. Airflow 3 records the bundle version a DAG run started on, so a push mid-run doesn't mix old and new code.

A DAG-only release changes a team's `tracking_ref` and nothing else. A release that needs a new or upgraded Python package also needs a new image: build it, load it into kind, bump the tag (dev first, then prod), and only then move prod's `tracking_ref`. Otherwise the DAG fails with an import error. Prod has one image for every team, so an image bump is a platform change: keep it backward compatible.

---

## Step by step

All commands run from the devcontainer, with the cluster already up (`make up`).

### 0. GCP resources (once)

Each environment is its own GCP project: dev is `project-09344e23-c1cd-49df-a40`, prod is `tutorials-demo-prod` (they're in `apps/airflow-helm/{dev,prod}/values.yaml`). Each one needs:

- BigQuery and the `airflow-monorepo` Artifact Registry repository, with images pushed by CI. The CI side (Workload Identity, the `ci-dbt` and `ci-build` service accounts, the dev registry) is in the monorepo's [GCP setup](https://github.com/georgezefko/airflow-monorepo/blob/main/docs/gcp-setup.md). Prod has its own registry, and `ci-build` from the dev project pushes to it.
- Two buckets: `gs://<project>-airflow-logs` for task logs (deleted after 30 days) and `gs://<project>-airflow-data` for files passed between app pods (deleted after 7 days).

The deploy-side commands, for both projects:

```bash
DEV=project-09344e23-c1cd-49df-a40
PROD=tutorials-demo-prod
REGION=us-central1

for P in $DEV $PROD; do
  gcloud services enable bigquery.googleapis.com storage.googleapis.com artifactregistry.googleapis.com --project $P
  for b in logs:30 data:7; do
    name=${b%%:*} days=${b##*:}
    gcloud storage buckets create gs://$P-airflow-$name --project=$P --location=US --uniform-bucket-level-access
    echo "{\"rule\":[{\"action\":{\"type\":\"Delete\"},\"condition\":{\"age\":$days}}]}" > /tmp/lifecycle.json
    gcloud storage buckets update gs://$P-airflow-$name --lifecycle-file=/tmp/lifecycle.json
  done
done

# Prod registry, written to by the dev project's ci-build (images are pushed by build.yaml and promote.yaml)
gcloud artifacts repositories create airflow-monorepo --project $PROD --location $REGION \
  --repository-format docker --immutable-tags
gcloud artifacts repositories add-iam-policy-binding airflow-monorepo --project $PROD --location $REGION \
  --member serviceAccount:ci-build@$DEV.iam.gserviceaccount.com --role roles/artifactregistry.writer
```

Your own account (whose ADC the cluster uses) needs BigQuery, GCS and Artifact Registry read access in both projects; as project owner you have it.

The devcontainer mounts your gcloud login from the host at `~/.config/gcloud`. That folder must exist before the devcontainer opens, or the container won't start:

```bash
mkdir -p ~/.config/gcloud
```

### 1. Log in to Google Cloud

```bash
gcloud auth login
```

```bash
gcloud auth application-default login
```

The first login lets Docker pull from Artifact Registry. The second writes the ADC file that the secrets step copies into the cluster.

### 2. Load the images into kind

```bash
make airflow-image
```

This loads the Airflow image of each env (`repository` + `tag` in its values file) and the app images of every `tracking_ref` in the values. App tags aren't in the values: the script clones the monorepo (kept in `$TMPDIR` between runs) and runs each ref's own `teams/platform/lib/app_image.py` to compute them. Images already on the node are skipped. Re-run it after changing an image tag or a `tracking_ref`, and after a merge that changes an app.

The script pulls each image, then streams it into each kind node:

```bash
docker save "$IMAGE:$tag" | docker exec -i "$node" ctr --namespace=k8s.io images import --snapshotter=overlayfs -
```

> **Why not `kind load docker-image`?** It imports with `--all-platforms`. The image is multi-arch, and Docker's containerd image store only downloads the local platform's layers, so the import fails with `ctr: content digest sha256:...: not found`. Importing without `--all-platforms` loads only the platform that is present. If `docker save` itself complains about missing content, add `--platform linux/arm64` (or `linux/amd64`) to it.

### 3. Create the secrets

```bash
make airflow-secrets
```

In both `develop` and `prod`, this creates the namespace if it's missing, applies `airflow-gcp-adc` from your ADC file (re-running refreshes it), applies `analytics-postgres` (where `pg-load` writes: the platform Postgres, database `analytics_dev` or `analytics_prod`), and creates `airflow-keys` only if it doesn't exist yet. Use a different ADC file with `ADC=/path/to/file.json make airflow-secrets`; give prod (its own GCP project) separate credentials with `PROD_ADC=/path/to/prod.json`.

### 4. Deploy through Argo CD

Argo CD tracks `main`, so changes only reach the cluster once they're merged. Then:

```bash
make argo-bootstrap
```

Running everything at once (Kafka, StarRocks, Airbyte and both Airflow environments) is heavy for one kind node. To run only what Airflow needs:

```bash
make argo-bootstrap APPS="postgres airflow-dev airflow-prod"
```

`APPS` also works with `make up`, and `make argo-bootstrap` with no `APPS` brings everything back. Names match files in `argo/apps/` whose name contains them, and dependencies are not added for you: Airflow needs `postgres`. Under the hood, `scripts/argo-apps.sh` sets a `directory.include` filter on the app-of-apps. Every child Application carries the `resources-finalizer.argocd.argoproj.io` finalizer, so a removed app's workloads are deleted too. The Postgres PVC has `argocd.argoproj.io/sync-options: Delete=false`, so turning Postgres off keeps its data.

> **Gotcha:** the finalizer only works if it is already on the Application when the app is removed. The first time, `APPS=` ran right after the merge, before Argo had synced the finalizers onto the child apps. Their Applications were deleted, but the pods kept running, orphaned. The fix was to run `make argo-bootstrap` (all apps), wait until every app showed the finalizer, then filter again:
>
> ```bash
> kubectl get applications -n argocd -o custom-columns=NAME:.metadata.name,FINALIZERS:.metadata.finalizers,SYNC:.status.sync.status
> ```

```bash
make status
```

On sync, the Postgres app's `airflow-db-init` Job creates `airflow_dev` and `airflow_prod`, the migration job runs as a Sync hook, and the admin user is created in PostSync. If the migration ran out of retries before the databases existed, re-sync `airflow-dev` and `airflow-prod`: automated sync doesn't retry a failed sync on the same commit.

### 5. Open the UI

```bash
make airflow-ui ENV=dev
```

Dev is at http://127.0.0.1:8081, prod (`ENV=prod`) at http://localhost:8082. Log in as `admin` / `admin`.

> **Why two different hosts?** Browsers don't separate cookies by port. With both UIs on `localhost`, logging in to prod replaced dev's login token. Dev can't verify a token signed with prod's key, so it kept sending you back to the login page well before the 24-hour token expiry (`[api_auth] jwt_expiration_time = 86400`). `127.0.0.1` and `localhost` count as different sites, so each keeps its own cookies.

If it fails with `bind: address already in use`, an earlier port-forward is still running, often in another terminal. Stop it and retry:

```bash
pkill -f "port-forward svc/airflow-api-server"
```

If something else owns the port, `lsof -i :8081` shows what.

### 6. Check it

Both UIs list the `platform`, `sales` and `marketing` DAGs. Every DAG has a version tag: `main` in dev, the team's release (for example `v1.4.0`) in prod.

---

## Promoting a team release

When a team merges its release PR in `airflow-monorepo` (say `sales-v1.5.0`), promote it with one line in `apps/airflow-helm/prod/values.yaml`:

```yaml
kwargs: {repo_url: "...", tracking_ref: sales-v1.5.0, subdir: teams/sales/dags}   # was sales-v1.4.0
```

Push to `main`, then run `make airflow-image` so the release's app images are on the node. After Argo syncs, prod's sales DAGs show `v1.5.0`; the other teams don't move. Rolling back would be the same line, pointing at the older tag (not tested yet, see [Status](#status)).

---

## Shipping a new image

1. CI in `airflow-monorepo` pushes a new `airflow:<version>-<sha>`.
2. Bump `images.airflow.tag` in `apps/airflow-helm/dev/values.yaml`.
3. Run `make airflow-image` so the new tag is on the kind node **before** Argo rolls the pods. Otherwise they fail with `ErrImageNeverPull` or `ImagePullBackOff`.
4. Push. Promote to prod later by bumping the tag in `apps/airflow-helm/prod/values.yaml` the same way.

---

## Status

Done:
- [x] Argo apps for dev and prod, shared and per-env values
- [x] Metadata databases created by a Job in the Postgres app (plain resource, not a hook)
- [x] Image loading into kind (`make airflow-image`), including app images per `tracking_ref`
- [x] Secrets for GCP credentials, Airflow keys and the analytics database (`make airflow-secrets`)
- [x] Probes, API workers and DAG parsing sized for a shared kind node
- [x] `APPS=` to run only some apps
- [x] dev and prod healthy, DAG bundles visible, DAGs run end to end against BigQuery
- [x] Team releases promoted to prod by `tracking_ref`

Not done yet:
- [ ] Rollback in prod
- [ ] Confirm the migration hook doesn't race the database Job on a fresh cluster
