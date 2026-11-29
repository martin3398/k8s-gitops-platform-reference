# Postgres Runbook (CloudNativePG, Dev)

This runbook covers the Postgres baseline deployed by Flux.

## Components

- CloudNativePG operator: `kubernetes/infrastructure/base/core-services/operators/cloudnative-pg/`
- Postgres cluster manifests: `kubernetes/infrastructure/base/data-postgres/`
- Namespace: `data-postgres`

## Current Baseline

- 3-instance CloudNativePG cluster named `postgres`
- storage class: `ceph-block`
- volume size: `1Gi`
- application bootstrap secret: `app-user` from OpenBao via External Secrets
- app database: `app`
- app user: `app`
- S3 Barman Object Store: continuous WAL archiving and base backups to Ceph RGW `s3://postgres-backups/` (`http://rook-ceph-rgw-ceph-objectstore.rook-ceph.svc:80`)
- ScheduledBackup: daily base backup `postgres-daily-backup` running at `00:00 UTC`


The visit processor writes through the read-write service endpoint:

```text
postgres-rw.data-postgres.svc:5432
```

## Backup & WAL Archiving Architecture

1. **Declarative Bucket Provisioning (Ceph Best Practice)**: The platform uses Rook-Ceph's native `StorageClass/ceph-bucket` and `ObjectBucketClaim/postgres-backups` in `data-postgres`. The Rook operator automatically provisions the bucket in Ceph RGW and generates the Secret `postgres-backups` (containing `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`) in the `data-postgres` namespace without any custom scripts or jobs.
2. **WAL Archiving**: PostgreSQL continuously archives WAL segments using `spec.backup.barmanObjectStore` with gzip compression pointing to the OBC-generated `postgres-backups` secret.
3. **Base Backups**: `ScheduledBackup` `postgres-daily-backup` executes daily base backups (`0 0 * * *`) with `immediate: true` for initial backup upon creation.

## Observability & Dashboards

PostgreSQL cluster health, replication lag, connections, and query performance are continuously monitored in Grafana:
- **Dashboard**: `PostgreSQL CloudNativePG Overview`
- **Grafana UID**: `postgres-cluster-overview`
- **Direct Access**: `http://grafana.gitops.local/d/postgres-cluster-overview`
- **Key Metrics**: `cnpg_is_primary` (Primary instance health), standby instance count, `cnpg_pg_replication_lag` (max and per-pod lag in seconds), `cnpg_database_size_bytes`, transaction rate (commits/rollbacks per second), active connections vs `max_connections` limit, CRUD row operations rate, buffer cache hit ratio %, and WAL archiving throughput.

## Validation

Use a workstation with cluster access:

```bash
kubectl -n flux-system get kustomizations,helmreleases
kubectl -n data-postgres get pods
kubectl -n data-postgres get cluster
kubectl -n data-postgres get obc,secret,cm
kubectl -n data-postgres get scheduledbackups,backups
kubectl -n data-postgres get svc
task pipeline:verify
```


### Inspecting Backup and WAL Status

1. Check cluster backup and WAL archiving status:
```bash
kubectl -n data-postgres describe cluster postgres
```
Verify `First Status Backup` and `Last Successful WAL Archive` show recent timestamps.

2. Check backup custom resources:
```bash
kubectl -n data-postgres get backups -o wide
```

3. Inspect backup files in Ceph RGW via toolbox:
```bash
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- radosgw-admin --rgw-zone=ceph-objectstore bucket list
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- radosgw-admin --rgw-zone=ceph-objectstore bucket stats --bucket=postgres-backups
```


## Point-in-Time Recovery (PITR) & Restore Procedure

To restore a database cluster from the Barman S3 backup:

### 1. Full Restore to a New Cluster

Create a recovery cluster manifest (e.g. `cluster-restore.yaml`):

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: postgres-restored
  namespace: data-postgres
spec:
  instances: 3
  storage:
    size: 1Gi
    storageClass: ceph-block
  bootstrap:
    recovery:
      source: postgres
  externalClusters:
    - name: postgres
      barmanObjectStore:
        destinationPath: s3://postgres-backups/
        endpointURL: http://rook-ceph-rgw-ceph-objectstore.rook-ceph.svc:80

        s3Credentials:
          accessKeyId:
            name: postgres-backups
            key: AWS_ACCESS_KEY_ID
          secretAccessKey:
            name: postgres-backups
            key: AWS_SECRET_ACCESS_KEY
        wal:
          compression: gzip
```

### 2. Point-in-Time Recovery (PITR) Target

To restore to a specific point in time or target transaction ID, add `recoveryTarget` to `spec.bootstrap.recovery`:

```yaml
spec:
  bootstrap:
    recovery:
      source: postgres
      recoveryTarget:
        targetTime: "2026-08-26 12:00:00.000000+00"
```

Apply the restore manifest:
```bash
kubectl apply -f cluster-restore.yaml
kubectl -n data-postgres wait cluster/postgres-restored --for=condition=Ready --timeout=15m
```

### 3. Automated PITR Restore Verification Drill (`TASK-P4-03`)

To run the automated non-destructive PITR drill end-to-end (without risking WAL pollution or leaving test PVCs behind):

```bash
# Inspect live Cluster, ScheduledBackup, and completed Backup resources:
task postgres:backups

# Execute the automated PITR restore & consistency verification drill:
task postgres:restore_drill
```

What `ansible/playbooks/restore-drill.yml` performs:
1. Verifies `cluster/postgres` is `Ready`, inspects the latest completed `Backup` CRD + `s3://postgres-backups/` Ceph RGW object stats, and logs backup age.
2. Captures the UTC PITR `targetTime` from the live primary, commits an empty `txid_current()` XID marker strictly after `targetTime`, and triggers `SELECT pg_switch_wal();`, waiting until `pg_stat_archiver.last_archived_wal` confirms the segment is archived in Ceph RGW.
3. Renders `kubernetes/infrastructure/base/data-postgres/cluster-restore-test.yaml` (single-instance `postgres-restored` without `spec.backup`, paired with transient `CiliumNetworkPolicy/postgres-restore-isolation`), waits for `Ready`, and logs recovery duration.
4. Queries `SELECT count(*), COALESCE(max(id), 0) FROM visits` on `postgres-restored` and asserts an exact match against `SELECT count(*) FROM visits WHERE id <= <max_id>` on the live primary (safe under concurrent `visit-loadgen` inserts).
5. Always tears down `postgres-restored`, its PVCs, and `postgres-restore-isolation` in the cleanup block.

## Troubleshooting

- If WAL archiving reports failures, verify the RGW endpoint (`http://rook-ceph-rgw-ceph-objectstore.rook-ceph.svc:80`) is reachable and Secret `postgres-backups` exists (`kubectl -n data-postgres get secret postgres-backups`).
- If `ObjectBucketClaim` stays pending, verify the `ceph-bucket` StorageClass is installed and `CephObjectStore/ceph-objectstore` is healthy in `rook-ceph`.
- If the application secret is missing, verify OpenBao and the External Secrets `ClusterSecretStore` are Ready.

- If PVCs stay pending, verify `ceph-block` is the active StorageClass and Ceph is healthy.

## Roadmap & Next Hardening Steps

- **S3 / RGW WAL Archiving (`TASK-P2-01`)**: Implemented (Continuous WAL archiving and daily scheduled base backups to Ceph RGW).
- **Dynamic Database Credentials (`TASK-P2-03`)**: Implemented (OpenBao PostgreSQL secrets engine with `VaultDynamicSecret` rotation for `visit-gateway` and `visit-processor`).
- **Network Isolation (`TASK-P3-01`)**: Implemented. Enforced via `postgres-isolation` (`CiliumNetworkPolicy`) restricting port 5432 ingress strictly to `visit-gateway`, `visit-processor`, and peer streaming replication; port 8000 to CNPG operator; egress strictly to peer replicas and Ceph RGW (`rook-ceph:80`) for Barman backups.
- **Automated PITR Restore Drill (`TASK-P4-03`)**: Implemented via `ansible/playbooks/restore-drill.yml`, `kubernetes/infrastructure/base/data-postgres/cluster-restore-test.yaml`, and `task postgres:restore_drill`.

