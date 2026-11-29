# Ceph Runbook (Rook, Dev)

This runbook covers the Ceph baseline deployed by Flux with Rook.

## Scope

- Rook operator and Ceph cluster run in `rook-ceph` namespace.
- Worker data disks from OpenTofu are consumed as OSD devices.
- Storage class `ceph-block` is created for dynamic PVC provisioning.
- `ceph-block` is the default StorageClass for platform workloads.
- The `ceph-objectstore` RGW provides S3-compatible storage for Loki, Postgres backups (`s3://postgres-backups/`), OpenBao Raft snapshots (`s3://openbao-backups/`), and platform state.
- Local-path provisioner is not part of the platform baseline.

## Manifests

- `kubernetes/infrastructure/base/core-services/storage/rook-ceph-operator/helmrelease-rook-ceph.yaml`
- `kubernetes/infrastructure/base/data-ceph/cephcluster.yaml`
- `kubernetes/infrastructure/base/data-ceph/cephblockpool.yaml`
- `kubernetes/infrastructure/base/data-ceph/cephobjectstore.yaml`
- `kubernetes/infrastructure/base/data-ceph/storageclass-ceph-block.yaml`
- `kubernetes/infrastructure/base/data-ceph/storageclass-ceph-bucket.yaml`
- `kubernetes/infrastructure/base/data-ceph/volumesnapshotclass.yaml`
- `kubernetes/infrastructure/base/data-ceph/toolbox.yaml`


- `kubernetes/infrastructure/base/observability/loki-bootstrap/cephobjectstoreuser-loki.yaml`
- `kubernetes/infrastructure/base/observability/loki-bootstrap/externalsecret-loki-s3-credentials.yaml`
- `kubernetes/infrastructure/base/observability/loki-bootstrap/job-loki-create-buckets.yaml`

## Reconciliation Order

Ceph is split across Flux Kustomizations to avoid CRD dry-run races:

- `infrastructure-core` installs operators, including `rook-ceph`.
- `infrastructure-data-ceph` applies Ceph CRs (`CephCluster`, `CephBlockPool`, `StorageClass`, `CephObjectStore`).
- `infrastructure-observability` owns the Loki S3 credentials, RGW user, and bucket bootstrap resources.
- Monitoring and the gateway are applied after Ceph by Flux dependsOn chains.
- OpenBao, Postgres, Kafka, and apps are applied later by staged Ansible tasks.

The stage 1 order is enforced by Flux `dependsOn` in:

- `kubernetes/clusters/dev/kustomization-infrastructure-core.yaml`
- `kubernetes/clusters/dev/kustomization-infrastructure-data-ceph.yaml`

## Device Selection Model

Ceph is configured with an explicit device-path filter:

- `devicePathFilter: ^/dev/nvme1n1$`

This targets the first non-root NVMe disk on each worker that OpenTofu attaches for Ceph OSD use.

Current worker model:

- 3 workers total for workload capacity.
- Ceph OSD data disks are attached to `worker-1`, `worker-2`, and `worker-3`.
- Ceph therefore uses only nodes that expose `/dev/nvme1n1`.

## Placement Policy for Non-Ceph Workloads

Kyverno applies a soft scheduling preference for general workloads to avoid Ceph nodes:

- Policy: `kubernetes/apps/overlays/dev/policies/clusterpolicy-prefer-non-ceph-nodes.yaml`
- Policy stage: `kubernetes/clusters/dev/apps/kustomization-app-policies.yaml`
- Behavior: injects `preferredDuringSchedulingIgnoredDuringExecution` for `storage NotIn [ceph]`
- Scope: Deployments/StatefulSets/DaemonSets/Jobs/CronJobs in application namespaces
- Excludes: system and platform namespaces (`kube-system`, `flux-system`, `kyverno`, `rook-ceph`, `monitoring`, `data-kafka`, `data-postgres`)

Opt out for a specific workload by setting label:

- `placement.k8s-gitops-platform-reference.io/allow-ceph-nodes: "true"`

Label storage workers:

```bash
kubectl label node worker-1 storage=ceph
kubectl label node worker-2 storage=ceph
kubectl label node worker-3 storage=ceph
```

## Observability & Dashboards

Ceph storage health, OSD status, I/O rates, and Placement Group states are continuously monitored in Grafana:
- **Dashboard**: `Ceph Storage & OSD Overview`
- **Grafana UID**: `ceph-cluster-overview`
- **Direct Access**: `http://grafana.gitops.local/d/ceph-cluster-overview`
- **Key Metrics**: `ceph_health_status` (OK/WARN/ERR), `ceph_osd_up` / `ceph_osd_in`, `ceph_mon_quorum_status`, `ceph_cluster_total_used_raw_bytes` vs total capacity, pool IOPS and throughput (`Bps`), PG states (`clean`, `active`, `degraded`, `undersized`), per-OSD disk utilization %, and OSD commit/apply latency.

## Validation

The standard post-deploy verification path is:

```bash
task pipeline:verify
```

It checks Ceph CR readiness, `ceph -s`, block pool readiness, and that platform/data PVCs are bound.

1. Check Flux reconciliation:

```bash
kubectl -n flux-system get kustomizations
kubectl -n flux-system get helmreleases
```

2. Check Ceph control-plane resources:

```bash
kubectl -n rook-ceph get pods
kubectl -n rook-ceph get cephcluster
kubectl -n rook-ceph get cephblockpool
kubectl get storageclass
```

3. Check Ceph health from toolbox:

```bash
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph -s
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd tree
```

4. Smoke-test dynamic provisioning on `ceph-block`:

```bash
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ceph-block-smoke
  namespace: default
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: ceph-block
  resources:
    requests:
      storage: 1Gi
---
apiVersion: v1
kind: Pod
metadata:
  name: ceph-block-smoke
  namespace: default
spec:
  restartPolicy: Never
  containers:
    - name: test
      image: busybox:1.36
      command:
        - sh
        - -c
        - "echo ceph-ok > /data/out.txt && cat /data/out.txt && sleep 5"
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: ceph-block-smoke
EOF

kubectl get pvc ceph-block-smoke
kubectl logs ceph-block-smoke
kubectl delete pod ceph-block-smoke
kubectl delete pvc ceph-block-smoke
```

5. Confirm platform PVCs are on Ceph:

```bash
kubectl -n monitoring get pvc -o wide
kubectl -n data-kafka get pvc -o wide
kubectl -n data-postgres get pvc -o wide
```

## Troubleshooting

- If no OSDs appear, verify worker disk visibility (`lsblk`) and confirm `/dev/nvme1n1` exists on every worker.
- If CephCluster is not ready, inspect operator and Ceph pod logs in `rook-ceph`.
- If PVC stays pending, inspect CSI pods and StorageClass parameters.

## CSI Volume Snapshots & Instant Rollback Anchors (`TASK-P4-01`)

Rook-Ceph RBD supports instantaneous Copy-on-Write (CoW) snapshots via the Kubernetes CSI Snapshotting specification (`snapshot.storage.k8s.io/v1`).

- **Cluster SnapshotClass**: `VolumeSnapshotClass/ceph-block-snapshot` (`kubernetes/infrastructure/base/data-ceph/volumesnapshotclass.yaml`) binds driver `rook-ceph.rbd.csi.ceph.com` with `deletionPolicy: Delete` and `velero.io/csi-volumesnapshot-class: "true"`.
- **Controllers**: RKE2's bundled `rke2-snapshot-controller` in `kube-system` coordinates `VolumeSnapshot` / `VolumeSnapshotContent` objects with Rook's `csi-snapshotter` sidecar in `rook-ceph`.
- **Automated Verification Drill**: Run `task ceph:snapshot_drill` (or `task ansible:verify` via `ansible/scripts/ceph_snapshot_drill.sh`) to verify `VolumeSnapshotClass/ceph-block-snapshot`, controller/sidecar readiness, live PVC snapshot creation, zero-copy PVC clone restore, and SHA-256 data integrity in an ephemeral namespace.

### Architectural Distinction
- **Tier 1 S3 Backups (Barman / Raft)**: Application-consistent backups for disaster recovery and Point-in-Time Recovery (PITR).
- **CSI VolumeSnapshots (`ceph-block-snapshot`)**: Storage-level block pointer freeze (~200 ms). Ideal as a zero-cost safety net immediately before risky database migrations, Helm upgrades, or for spawning instant read-write clone staging environments without copying data over the network.

### Snapshot, Clone & Rollback Workflow
1. **Take Snapshot of Live PVC**:
   ```yaml
   apiVersion: snapshot.storage.k8s.io/v1
   kind: VolumeSnapshot
   metadata:
     name: postgres-pre-upgrade-snap
     namespace: data-postgres
   spec:
     volumeSnapshotClassName: ceph-block-snapshot
     source:
       persistentVolumeClaimName: data-postgres-cluster-1
   ```
2. **Inspect Snapshot Readiness**:
   ```bash
   kubectl get volumesnapshotclass ceph-block-snapshot
   kubectl -n data-postgres get volumesnapshot postgres-pre-upgrade-snap
   kubectl get volumesnapshotcontent
   # Wait for READYTOUSE: true
   ```
3. **Provision Cloned PVC from Snapshot (`dataSource`)**:
   ```yaml
   apiVersion: v1
   kind: PersistentVolumeClaim
   metadata:
     name: postgres-clone-pvc
     namespace: data-postgres
   spec:
     storageClassName: ceph-block
     dataSource:
       name: postgres-pre-upgrade-snap
       kind: VolumeSnapshot
       apiGroup: snapshot.storage.k8s.io
     accessModes: [ReadWriteOnce]
     resources:
       requests:
         storage: 10Gi
   ```
4. **Pre-Upgrade Rollback Procedure**:
   - Scale down or quiesce the target workload before restoring/swapping PVCs.
   - Provision a new PVC referencing the pre-upgrade `VolumeSnapshot` via `spec.dataSource` (step 3).
   - Point the workload's `claimName` to the restored PVC (or recreate the PVC with the restored volume) and scale the workload back up.
   - Delete temporary `VolumeSnapshot` objects once the upgrade is confirmed healthy so Ceph RBD snapshot layers are reclaimed.

## Roadmap & Hardening Tasks

- **OSD Failure Drills & RGW Retention (`TASK-P2-06`)**: Document and test worker disk replacement workflows, and configure object expiration lifecycle rules on the `loki` S3 bucket.
- **Rook-Ceph CSI VolumeSnapshotClass & Snapshot Drill (`TASK-P4-01`)**: Implemented (`VolumeSnapshotClass/ceph-block-snapshot`, `ansible/scripts/ceph_snapshot_drill.sh`, `task ceph:snapshot_drill`, and `ansible/playbooks/verify.yml`).
