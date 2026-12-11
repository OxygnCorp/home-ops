# postgres

CloudNativePG-backed Postgres component. Default Postgres for all apps in this repo (replaces the previous CrunchyData PGO setup that was retired due to the Snowflake acquisition).

## Substitution variables

| Variable            | Default        | Notes                                                                |
|---------------------|----------------|----------------------------------------------------------------------|
| `APP`               | _(required)_   | Name of the consuming app — used for cluster, secret, backup paths.  |
| `POSTGRES_USERNAME` | `${APP}`       | App-level role / database name created on initial bootstrap.         |

## Bootstrap behavior

The component's `Cluster` CR defaults to `bootstrap.recovery` from Barman at `s3://postgres-backup-v1/${APP}/` (the `ObjectStore`'s `destinationPath` plus the `serverName: ${APP}` object prefix). A torn-down cluster (delete the `Cluster` CR + PVCs) rebuilds itself from the latest base backup + replays WAL. Same-path same-`serverName` rebuilds work because of the `cnpg.io/skipEmptyWalArchiveCheck: enabled` annotation — the recovered cluster inherits the source's `system_identifier` and writes new WAL on a new timeline (no name collisions).

That default works for any app that already has a Barman base backup at the destination. For a brand-new app with **no** prior backup, use the init flow instead.

`bootstrap` and `externalClusters` are read by the CNPG operator **only at Cluster creation**: on a live cluster this stanza is inert (the operator keeps serving the existing instances). That is why it can stay in Git permanently — it is the DR path, not a migration.

### Adding a net-new DB (no prior backup)

For a brand-new app — i.e. nothing exists at `s3://postgres-backup-v1/${APP}/` yet — `bootstrap.recovery` would fail with "no target backup found." Use the `components.postgres/cnpg=init` label on the consuming Flux Kustomization to switch to plain `initdb`.

Concretely, an app's Flux Kustomization looks like:

```yaml
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: &app myapp
  labels:
    components.postgres/cnpg: init      # <-- add this for net-new only
spec:
  components:
    - ../../../../components/postgres
  healthCheckExprs:
    - apiVersion: postgresql.cnpg.io/v1
      kind: Cluster
      failed: status.conditions.filter(e, e.type == 'Ready').all(e, e.status == 'False')
      current: status.conditions.filter(e, e.type == 'Ready').all(e, e.status == 'True')
  interval: 1h
  path: ./kubernetes/apps/<namespace>/<app>/app
  postBuild:
    substitute:
      APP: *app
      # POSTGRES_USERNAME: myapp      # optional override; defaults to ${APP}
  prune: true
  sourceRef:
    kind: GitRepository
    name: flux-system
    namespace: flux-system
  wait: false
```

What the label does (via the patch in [`kubernetes/flux/cluster/ks.yaml`](../../flux/cluster/ks.yaml)): replaces `spec.bootstrap` with a plain `initdb` that creates a database + owner role named `${POSTGRES_USERNAME:=${APP}}`, and removes `spec.externalClusters`. CNPG generates the role's password into the `${APP}-app` Secret as usual. The Barman `ObjectStore`, the WAL archiving plugin and the `ScheduledBackup` are **not** affected: WAL is archived and backups run from day one, which is what makes the later switch to recovery possible.

**Once the first base backup has landed** (daily 01:30 UTC cron, or immediately if you create a one-shot `Backup` CR), **remove the `cnpg: init` label**. Keeping it is harmless during normal operation (bootstrap is only read at Cluster creation) but it would leave the DR path disabled: a rebuild would come up empty instead of restoring. Removing it is also inert at runtime — Flux updates the spec, the operator ignores it, nothing restarts.

To force a backup so you can drop the label sooner:

```sh
kubectl apply -f - <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: ${APP}-initial
  namespace: ${NAMESPACE}
spec:
  cluster:
    name: ${APP}
  method: plugin            # `method: barmanObjectStore` would be rejected by the webhook
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
    parameters:
      barmanObjectName: ${APP}   # ObjectStore of the component, named after APP
      serverName: ${APP}
EOF
```

Confirm it really landed before dropping the label: `Backup.status.phase: completed`, the Cluster condition `LastBackupSucceeded=True`, and `ObjectStore.status.serverRecoveryWindow.<APP>.lastSuccessfulBackupTime` set (the `barman_cloud_cloudnative_pg_io_last_available_backup_timestamp` metric tracks it too).

## Backups

Daily base backups via the `ScheduledBackup` resource (`0 30 1 * * *` → 01:30 UTC every day, `immediate: true` so a fresh cluster gets one right away; see `scheduledbackup.yaml`). Continuous WAL archiving to the same `s3://postgres-backup-v1/${APP}/` prefix through the `barman-cloud.cloudnative-pg.io` plugin (`isWALArchiver: true`). `retentionPolicy: 15d`.

## Connecting from an app

CNPG generates a `${APP}-app` Secret with these keys: `uri`, `jdbc-uri`, `username`, `password`, `host`, `port`, `dbname`, `pgpass`.

Standard app-template pattern:

```yaml
DATABASE_URL:
  valueFrom:
    secretKeyRef:
      name: "{{ .Release.Name }}-app"
      key: uri
```

The `uri` points at the cluster's read-write primary service `${APP}-rw`. There is no `Pooler` / PgBouncer in this component — apps connect directly. If transaction-mode pooling is ever needed (e.g. authentik at scale), add a `Pooler` CRD per cluster as a follow-up.

## Node maintenance & the `*-primary` PDBs (expected Radar warnings)

With `enablePDB: true` (the CRD default, kept here), CNPG manages **two** PodDisruptionBudgets per cluster:

- `<cluster>` — covers the replicas; one replica stays evictable (`disruptionsAllowed: 1`), so draining a node hosting only replicas is normal.
- `<cluster>-primary` — targets **only the primary pod** with `minAvailable: 1`, so voluntary eviction of the primary is **always blocked** (`disruptionsAllowed: 0`).

This is intentional: CNPG protects the primary from being removed mid-write and prefers a controlled **switchover** to a replica over a hard eviction. Radar surfaces the `-primary` PDBs as `pdb_blocks_evictions` warnings; **do not "fix" them** by deleting the PDBs or setting `enablePDB: false` — that removes protection for both roles.

### Draining a node that hosts a CNPG primary

Because the primary pod is un-evictable, a plain `kubectl drain` fails on it. Before draining a node, switchover each affected cluster to a replica on another node, then drain:

```sh
# 1. Find clusters whose primary pod runs on the node to drain
kubectl get pods -A --field-selector spec.nodeName=<node> -l cnpg.io/podRole=instance

# 2. Switchover each affected cluster (instance names are `<cluster>-<serial>`;
#    `promote` on the current primary is a no-op that prints "is already the primary")
kubectl cnpg promote <cluster> <cluster>-<serial> -n <namespace>

# 3. Wait for the promotion to settle (new primary Ready), then drain the node
flux reconcile kustomization <cluster> -n <namespace>   # only if needed
kubectl get cluster <cluster> -n <namespace> -o jsonpath='{.status.currentPrimary}'
```

CNPG recreates/schedules the old primary (now a replica) on another node, so the drain proceeds cleanly after the switchover.

## Health check expression

```yaml
healthCheckExprs:
  - apiVersion: postgresql.cnpg.io/v1
    kind: Cluster
    failed: status.conditions.filter(e, e.type == 'Ready').all(e, e.status == 'False')
    current: status.conditions.filter(e, e.type == 'Ready').all(e, e.status == 'True')
```

## Image tag automation

CNPG pins `spec.imageName`, which Renovate's `kubernetes` manager does not read. A scoped regex custom manager (`.renovate/customManagers.json5`, "Track the CloudNativePG PostgreSQL image tag") tracks `cluster.yaml` only, and only plain `major.minor` tags: flavoured (`18.4-standard-bookworm`) and dated rolling builds are rejected by its newline anchor. The `database/cloudnative-pg/cluster` verification cluster is deliberately out of scope — it pins a dated rolling build. Updates always open a manual PR (`/cloudnative-pg/` is in the never-automerge list, see AGENTS.md).
