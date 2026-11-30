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

## Loki S3 Bucket Lifecycle Retention (`TASK-P2-06`)

Loki stores log chunks in `s3://loki-chunks/` and alerting/recording rules in `s3://loki-ruler/` on `rook-ceph-rgw-ceph-objectstore.rook-ceph.svc:80`. Although Loki's compactor enforces `limits_config.retention_period: 24h`, an RGW S3 bucket lifecycle policy provides storage-layer protection on `loki-chunks` so orphaned chunks or aborted multipart uploads cannot exhaust the 5 GiB worker NVMe OSDs.

- **Managed By**: `Job/loki-bootstrap-buckets` (`kubernetes/infrastructure/base/observability/loki-bootstrap/job-loki-create-buckets.yaml`)
- **Rule `expire-loki-chunks-14d`** (applied to `loki-chunks` only; `loki-ruler` is intentionally excluded):
  - `Status`: `Enabled`
  - `Expiration.Days`: `14`
  - `AbortIncompleteMultipartUpload.DaysAfterInitiation`: `1`
- **Verification**:
  - Run `task ceph:loki_lifecycle` (or `task ansible:verify` via `ansible/scripts/ceph_loki_lifecycle.sh`).
  - Inspect directly via RGW CLI:
    ```bash
    kubectl -n rook-ceph exec deploy/rook-ceph-tools -- radosgw-admin --rgw-zone=ceph-objectstore lc list
    ```
  - Or verify S3 API output from an ephemeral AWS CLI pod using `loki-s3-credentials`:
    ```bash
    aws --endpoint-url http://rook-ceph-rgw-ceph-objectstore.rook-ceph.svc:80 \
      s3api get-bucket-lifecycle-configuration --bucket loki-chunks
    ```

## Failed NVMe EBS OSD Disk Replacement (`TASK-P2-06`)

Each worker (`worker-1`, `worker-2`, `worker-3`) attaches an encrypted `gp3` EBS volume (`aws_ebs_volume.worker_ceph_osd` in `infra/compute.tf`) at `/dev/sdf`, exposed on EC2 Nitro as `/dev/nvme1n1` and consumed by Rook via `devicePathFilter: ^/dev/nvme1n1$`.

Because `replicapool` uses `failureDomain: host` with `replicated.size: 3` (default `min_size: 2`) and `ceph-objectstore` uses `metadataPool` `size: 3` + `dataPool` EC `2+1`, losing **1 OSD / worker disk** puts PGs into `active+undersized+degraded` while keeping all block volumes and RGW buckets online for reads and writes with zero data loss.

### Automated Controlled Drill (`task ceph:osd_drill`)

> [!WARNING]
> Running the OSD drill intentionally removes and wipes one worker OSD (`worker-3` by default), temporarily placing Ceph into `HEALTH_WARN` until rebuild completes. Do not run during active maintenance on another worker.

```bash
# Default target (worker-3)
task ceph:osd_drill

# Optional: target a specific worker
task ceph:osd_drill -- -e target_worker=worker-2
```

`ansible/playbooks/ceph-osd-drill.yml` performs a preflight `HEALTH_OK` check, writes a SHA-256 sentinel payload to an ephemeral `ceph-block` PVC, scales down and marks the target OSD `out`, verifies the sentinel PVC remains readable while degraded, purges the OSD, wipes `/dev/nvme1n1` (including Ceph BlueStore LVM/device-mapper holders), restarts `rook-ceph-operator` to re-provision the disk, waits for `HEALTH_OK` (3/3 OSDs `up`/`in`), and verifies the sentinel checksum matches.

### Manual Recovery Procedure (Real EBS Disk Failure)

1. **Identify the Failed OSD, Worker Node, and PGs**:
   ```bash
   kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
   kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd tree
   kubectl -n rook-ceph get pods -l app=rook-ceph-osd -o wide
   ```
   Confirm no PGs are `inactive` or `incomplete` (`ceph pg stat`) before modifying CRUSH state.

2. **Scale Down and Purge the Failed OSD**:
   ```bash
   OSD_ID="<id>"
   TARGET_NODE="<worker-name>"

   kubectl -n rook-ceph scale "deployment/rook-ceph-osd-${OSD_ID}" --replicas=0
   kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd out "osd.${OSD_ID}"
   kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd purge "osd.${OSD_ID}" --yes-i-really-mean-it
   kubectl -n rook-ceph delete "deployment/rook-ceph-osd-${OSD_ID}" --ignore-not-found
   kubectl -n rook-ceph delete "job/rook-ceph-osd-prepare-${TARGET_NODE}" --ignore-not-found
   ```

3. **Replace the Failed AWS EBS Volume via OpenTofu** *(or wipe existing disk if reusing)*:
   ```bash
   # Replace only the affected worker's EBS volume and attachment without replacing the EC2 instance:
   tofu -chdir=infra apply \
     -replace="aws_ebs_volume.worker_ceph_osd[\"${TARGET_NODE}\"]" \
     -replace="aws_volume_attachment.worker_ceph_osd[\"${TARGET_NODE}\"]"
   ```
   If reusing an existing disk after a logical/LVM failure instead of replacing the EBS volume, connect to `${TARGET_NODE}` and clear BlueStore LVM signatures plus primary and backup BlueStore labels (`4 KiB`, `1 GiB`, `10 GiB`, `100 GiB`, `1000 GiB`) so `ceph-volume` and `expand-bluefs` accept the disk cleanly:
   ```bash
   for dm in $(lsblk -ln -o NAME,TYPE /dev/nvme1n1 | awk '$2=="lvm" || $2=="crypt" {print $1}'); do
     sudo dmsetup remove -f "/dev/mapper/${dm}" || true
   done
   sudo wipefs -a /dev/nvme1n1
   sudo sgdisk --zap-all /dev/nvme1n1
   sudo blkdiscard -f /dev/nvme1n1 || true
   sudo dd if=/dev/zero of=/dev/nvme1n1 bs=1M count=100 conv=fsync status=none
   dev_bytes="$(sudo blockdev --getsize64 /dev/nvme1n1)"
   for offset_mib in 1024 10240 102400 1024000; do
     if [ "$(( (offset_mib + 1) * 1048576 ))" -le "$dev_bytes" ]; then
       sudo dd if=/dev/zero of=/dev/nvme1n1 bs=1M count=1 seek="$offset_mib" conv=fsync status=none
     fi
   done
   sudo partprobe /dev/nvme1n1 && sudo udevadm settle
   ```

4. **Trigger Rook OSD Re-Provisioning & Verify Recovery**:
   ```bash
   kubectl -n rook-ceph rollout restart deployment/rook-ceph-operator
   kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph -w
   ```
   Confirm `ceph -s` returns `health: HEALTH_OK` with `3 osds: 3 up, 3 in` and all PGs `active+clean`.

## Roadmap & Hardening Tasks

- **OSD Failure Drills & RGW Retention (`TASK-P2-06`)**: Implemented (`Job/loki-bootstrap-buckets` 14-day lifecycle rule on `loki-chunks`, `ansible/scripts/ceph_loki_lifecycle.sh`, `ansible/playbooks/ceph-osd-drill.yml`, `task ceph:loki_lifecycle`, `task ceph:osd_drill`, and `ansible/playbooks/verify.yml`).
- **Rook-Ceph CSI VolumeSnapshotClass & Snapshot Drill (`TASK-P4-01`)**: Implemented (`VolumeSnapshotClass/ceph-block-snapshot`, `ansible/scripts/ceph_snapshot_drill.sh`, `task ceph:snapshot_drill`, and `ansible/playbooks/verify.yml`).
