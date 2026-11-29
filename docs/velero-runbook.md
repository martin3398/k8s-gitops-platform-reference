# Velero Disaster Recovery Runbook (Dev, TASK-P4-04)

This runbook covers the cluster-wide backup, disaster recovery, and CSI volume snapshot orchestration managed by **Velero** (`TASK-P4-04`).

---

## 1. Overview & Architecture

Velero operates as a centralized Kubernetes controller (`deployment/velero`) and DaemonSet (`daemonset/node-agent`) orchestrating two distinct backup layers:
1. **Cluster Resource Metadata**: Declarative API objects (Deployments, Services, ConfigMaps, Secrets, CRDs) serialized and uploaded to Ceph RGW S3 object storage (`s3://velero/`).
2. **Persistent Volume Snapshots**: Native CSI Volume Snapshots (`snapshot.storage.k8s.io/v1` via `--features=EnableCSI`) executed through the Rook-Ceph CSI driver (`VolumeSnapshotClass/ceph-block-snapshot` labeled `velero.io/csi-volumesnapshot-class: "true"`) and tracked in the backup manifest.

```text
                     [ Velero Server Controller ]
                                   │
         ┌─────────────────────────┴─────────────────────────┐
         ▼                                                   ▼
 [ BackupStorageLocation: default ]           [ Native CSI Snapshots ]
 • Target: Ceph RGW (S3)                      • Target: Rook-Ceph RBD CSI
 • Bucket: s3://velero/                       • Class: ceph-block-snapshot
 • Plugin: velero-plugin-for-aws (v1.12.1)    • Feature: EnableCSI (Velero v1.16)
```

---

## 2. Manifests & Flux Staging

Because Velero depends on `StorageClass/ceph-bucket`, Ceph RGW (`rook-ceph-rgw-ceph-objectstore.rook-ceph.svc:80`), and `VolumeSnapshotClass/ceph-block-snapshot`, it is staged after `infrastructure-data-ceph`:

- `kubernetes/clusters/dev/kustomization-infrastructure-backup.yaml` (`dependsOn: [infrastructure-data-ceph]`)
  - `kubernetes/infrastructure/base/core-services/backup/velero/namespace.yaml`: `Namespace/velero` (`privileged` PSS for `node-agent` hostPath access, `warn/audit: baseline`).
  - `kubernetes/infrastructure/base/core-services/backup/velero/objectbucketclaim.yaml`: Provisions dedicated S3 bucket `velero` in Ceph RGW via `storageClassName: ceph-bucket`.
  - `kubernetes/infrastructure/base/core-services/backup/velero/externalsecret-s3.yaml`: `ClusterSecretStore/k8s-velero` + `ExternalSecret/velero-credentials` formatting OBC `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` into the AWS INI `cloud` secret.
  - `kubernetes/infrastructure/base/core-services/backup/velero/helmrepository-vmware-tanzu.yaml`: `HelmRepository/vmware-tanzu`.
  - `kubernetes/infrastructure/base/core-services/backup/velero/helmrelease-velero.yaml`: Pinned `vmware-tanzu/velero` (`10.0.8` / Velero `v1.16`) configured with `velero-plugin-for-aws`, `EnableCSI`, `BackupStorageLocation/default`, and `nodeAgent`.
- `kubernetes/clusters/dev/kustomization-infrastructure-backup-schedules.yaml` (`dependsOn: [infrastructure-backup]`)
  - `kubernetes/infrastructure/base/core-services/backup/velero/schedules/schedule-platform.yaml`: Daily `02:00 UTC` `Schedule/platform-daily` (`ttl: 720h`) backing up `data-postgres`, `data-kafka`, `openbao`, `visit-web`, and `visit-processing`.

---

## 3. Application-Consistent Backup Hooks

`Schedule/platform-daily` includes a declarative `spec.template.hooks` rule (`postgres-primary-checkpoint`) targeting the CloudNativePG primary (`cnpg.io/instanceRole: primary` in `data-postgres`) to run `psql -U postgres -c "CHECKPOINT;"` before taking the CSI snapshot.

For individual workloads that want pod-level hooks, Velero also supports pod annotations:
```yaml
metadata:
  annotations:
    pre.hook.backup.velero.io/container: app
    pre.hook.backup.velero.io/command: '["/bin/sh", "-c", "sync"]'
    post.hook.backup.velero.io/container: app
    post.hook.backup.velero.io/command: '["/bin/sh", "-c", "echo hook-done"]'
```

---

## 4. Operational Commands & Procedures

### Inspecting Velero Health, BSL, and Schedules
```bash
task velero:status
```

### Automated End-to-End Restore Verification Drill
Runs `ansible/scripts/velero_restore_drill.sh` (also wired into `task pipeline:verify`), which verifies `BackupStorageLocation/default` (`Available`), provisions an ephemeral stateful namespace (`velero-drill-src-*`), tests pod `pre.hook` + CSI `VolumeSnapshot` backup, restores into a PSS-labelled target namespace (`velero-drill-restored-*`), validates matching SHA-256 payload and hook artifacts, and cleans up via `DeleteBackupRequest`:

```bash
task velero:restore_drill
```

### Taking an Ad-Hoc On-Demand Backup (with `velero` CLI)
```bash
velero backup create platform-manual-$(date +%Y%m%d%H%M) \
  --include-namespaces data-postgres,data-kafka,openbao,visit-web,visit-processing \
  --snapshot-volumes=true \
  --wait
```

### Manual Non-Destructive Namespace Restore Drill
Because Kyverno `require-pss-labels` runs in `Enforce` mode, pre-create the target namespace with explicit PSS labels before restoring into a scratch namespace:

```bash
kubectl create namespace drill-restored
kubectl label namespace drill-restored \
  pod-security.kubernetes.io/enforce=baseline \
  pod-security.kubernetes.io/enforce-version=v1.30

velero restore create restore-drill-$(date +%Y%m%d%H%M) \
  --from-backup platform-manual-<timestamp> \
  --namespace-mappings <source-ns>:drill-restored \
  --wait

velero restore describe restore-drill-<timestamp>
kubectl -n drill-restored get pods,pvc
```

### Cleaning Up a Manual Restore Drill
```bash
kubectl delete namespace drill-restored
velero restore delete restore-drill-<timestamp> --confirm
```

---

## 5. Troubleshooting

- **BSL is `Unavailable`**:
  Verify `ObjectBucketClaim/velero` is `Bound`, `ExternalSecret/velero-credentials` is `Ready` (`kubectl -n velero get obc,externalsecret,secret`), and Ceph RGW endpoint (`rook-ceph-rgw-ceph-objectstore.rook-ceph.svc:80`) is reachable.
- **Backup status is `PartiallyFailed`**:
  Inspect the `Backup` resource (`kubectl -n velero describe backups.velero.io <name>`) or Velero server logs (`kubectl -n velero logs deploy/velero`) to identify which resource, hook, or volume snapshot encountered an error.
- **Restore fails creating target namespace**:
  Kyverno `require-pss-labels` rejects new namespaces lacking `pod-security.kubernetes.io/enforce` labels. Pre-create the target namespace with PSS labels (or include the source `Namespace` object in the backup) before running the restore.
- **Volume snapshot timeout**:
  Confirm `VolumeSnapshotClass/ceph-block-snapshot` exists with `velero.io/csi-volumesnapshot-class: "true"` and that Rook's `csi-snapshotter` container is running in `rook-ceph`.
