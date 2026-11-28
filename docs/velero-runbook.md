# Velero Disaster Recovery Runbook (Dev, TASK-P4-04)

This runbook covers the cluster-wide backup, disaster recovery, and volume snapshot orchestration managed by **Velero** (`TASK-P4-04`).

---

## 1. Overview & Architecture

Velero operates as a centralized Kubernetes controller and daemonset orchestrating two distinct backup layers:
1. **Cluster Resource Metadata**: Declarative API objects (Deployments, Services, ConfigMaps, Secrets, CRDs) serialized and uploaded to S3 object storage.
2. **Persistent Volume Snapshots**: CSI Volume Snapshots (`snapshot.storage.k8s.io/v1`) executed via the Rook-Ceph CSI driver (`ceph-block-snapshot`) and tracked in the backup manifest.

```
                     [ Velero Server Controller ]
                                   │
         ┌─────────────────────────┴─────────────────────────┐
         ▼                                                   ▼
 [ BackupStorageLocation (BSL) ]             [ VolumeSnapshotLocation (VSL) ]
 • Target: Ceph RGW (S3)                     • Target: Rook-Ceph RBD CSI
 • Bucket: s3://velero/                      • Class: ceph-block-snapshot
 • Plugin: velero-plugin-for-aws             • Plugin: velero-plugin-for-csi
```

---

## 2. Manifests & Storage Allocation

- `kubernetes/infrastructure/base/core-services/backup/velero/objectbucketclaim.yaml`: Provisions dedicated S3 bucket in Ceph RGW via `storageClassName: ceph-bucket`.
- `kubernetes/infrastructure/base/core-services/backup/velero/helmrelease-velero.yaml`: Deploys Velero Helm chart configured with AWS S3 and CSI plugins.
- `kubernetes/infrastructure/base/core-services/backup/velero/schedule-platform.yaml`: Defines automated recurring daily backups across stateful and application namespaces.

---

## 3. Application-Consistent Backup Hooks

To ensure database and persistent volume consistency prior to taking storage-level snapshots, Velero executes pod annotations:

### Example: Filesystem Freeze / Database Checkpoint
```yaml
metadata:
  annotations:
    pre.hook.backup.velero.io/container: postgres
    pre.hook.backup.velero.io/command: '["/bin/sh", "-c", "psql -U postgres -c \"CHECKPOINT;\""]'
    post.hook.backup.velero.io/container: postgres
    post.hook.backup.velero.io/command: '["/bin/sh", "-c", "echo checkpoint-finished"]'
```

---

## 4. Operational Commands & Procedures

### Taking an Ad-Hoc On-Demand Backup
```bash
velero backup create platform-manual-$(date +%Y%m%d%H%M) \
  --include-namespaces data-postgres,data-kafka,openbao,visit-web,visit-processing \
  --snapshot-volumes=true \
  --wait
```

### Inspecting Backup Health & Logs
```bash
# List backups and status:
velero backup get

# Inspect detailed backup phases, warnings, and volume snapshots:
velero backup describe platform-manual-<timestamp> --details

# Stream controller logs for a specific backup:
velero backup logs platform-manual-<timestamp>
```

### Non-Destructive Restore Verification Drill
To test disaster recovery without affecting active workloads, restore a namespace to a distinct destination using namespace mapping:

```bash
velero restore create restore-drill-$(date +%Y%m%d%H%M) \
  --from-backup platform-manual-<timestamp> \
  --namespace-mappings visit-web:visit-web-restored \
  --wait

# Inspect restore results:
velero restore describe restore-drill-<timestamp>
kubectl -n visit-web-restored get pods,pvc
```

### Cleaning Up Restore Drill
```bash
kubectl delete namespace visit-web-restored
velero restore delete restore-drill-<timestamp> --confirm
```

---

## 5. Troubleshooting

- **BSL is `Unavailable`**:
  Verify connectivity to Ceph RGW S3 endpoint (`rook-ceph-rgw-ceph-objectstore.rook-ceph.svc:80`) and confirm the S3 secret provisioned by `ObjectBucketClaim/velero` matches the Velero credentials secret.
- **Backup status is `PartiallyFailed`**:
  Run `velero backup logs <name> | grep -i error` to identify which specific resource, CRD, or volume snapshot encountered an issue.
- **Volume snapshot timeout**:
  Confirm that `VolumeSnapshotClass/ceph-block-snapshot` is active and that the Ceph RBD provisioner's `csi-snapshotter` container is running healthy in `rook-ceph`.
