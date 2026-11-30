# GitOps Platform Roadmap & Task Backlog

This document is the canonical backlog of implemented baselines and remaining technical tasks.
Each future task is structured with explicit objectives, affected files, implementation steps, and acceptance criteria so a single prompt can grab, execute, and verify it independently.

---

## Current Status Overview

```
┌──────────────────────────────────────────────────────────────────────────────────┐
│                            STATUS SUMMARY BY PHASE                               │
├──────────────────────────┬──────────────────────────┬────────────────────────────┤
│ Phase 1: Foundation      │ Phase 2: Data & Events   │ Phase 3: Security & SRE    │
│ Status: COMPLETE (Done)  │ Status: COMPLETE (Done)  │ Status: COMPLETE (Done)    │
├──────────────────────────┴──────────────────────────┴────────────────────────────┤
│ Phase 4: Business Continuity & Disaster Recovery (BC/DR)                         │
│ Status: COMPLETE (Done)                                                          │
└──────────────────────────────────────────────────────────────────────────────────┘
```

---

## Implemented Work (Done)

- **Phase 1 (Cluster Foundation, Edge & GitOps Delivery)**:
  - Infrastructure: OpenTofu AWS VPC with 3 private node subnets, public NAT subnet, security groups, IAM instance profile for SSM, and 6 EC2 instances (`t3.large`).
  - Host OS Tuning & Hardening: Ansible OS tuning, kernel modules (`overlay`, `br_netfilter`), sysctl, swap disabled, and SSM inventory generation.
  - Kubernetes Runtime: 3-node HA control plane (embedded etcd) + 3 worker nodes running RKE2 with bundled Cilium CNI (migrated from kubeadm).
  - Cilium Gateway API Edge: Edge exposure on worker host port 30080 mapped to public AWS NLB via Cilium Gateway API (migrated from `ingress-nginx`).
  - Remote State: OpenTofu remote S3 backend with DynamoDB locking.
  - Flux v2 GitOps: Staged Kustomization architecture with dependency tracking (`dependsOn`).
  - Workload Delivery: GitHub Actions CI image builds/pushes to GHCR and Flux Image Automation (`ImageRepository`, `ImagePolicy`, `ImageUpdateAutomation`) committing tags back to Git.
  - Visit Demo Application: `visit-ui` (React Router SSR), `visit-gateway` (Go API), `visit-processor` (Go Kafka consumer/PG writer), `visit-loadgen` (Go load generator).

- **Phase 2 (Stateful Data Platform & Enterprise Secrets)**:
  - Ceph / Rook Storage Baseline: 3 worker NVMe OSDs (`/dev/nvme1n1`), `ceph-block` default StorageClass, and Loki RGW S3 object store.
  - PostgreSQL HA Cluster (`TASK-P2-01`): CloudNativePG 3-instance HA cluster on `ceph-block` with continuous WAL archiving and daily base backups (`ScheduledBackup`) to Ceph RGW `s3://postgres-backups/`.
  - OpenBao & External Secrets (`TASK-P2-02`): HA 3-pod Raft cluster on `ceph-block`, External Secrets Operator syncing to K8s Secrets, and automated scheduled Raft snapshots to Ceph RGW `s3://openbao-backups/` with Ansible restore automation.
  - OpenBao Dynamic PostgreSQL Engine (`TASK-P2-03`): OpenBao `database` secrets engine issuing short-lived credentials for `visit-gateway` and `visit-processor`, ESO `VaultDynamicSecret` generators, automated 45-minute secret rotation, and drop-safe schema ownership.
  - Strimzi Kafka KRaft Listener Security & ACLs (`TASK-P2-04`): Strimzi KRaft 3-node HA cluster on `ceph-block`, mTLS client authentication on port 9093 with dynamic cert reload, and least-privilege `KafkaUser` ACLs.
  - Kafka Dead Letter Queue (DLQ) & Retry Architecture (`TASK-P2-05`): Dedicated `visits.dead-letter` topic (30 partitions, 14-day retention), fast-path poison pill isolation, 3 explicit retries (4 total attempts) with linear stepped backoff, and isolated PostgreSQL database transactions (`sql.Tx`).
  - Ceph OSD Failure Drill & Loki S3 Retention Policy (`TASK-P2-06`): RGW S3 bucket lifecycle retention (`expire-loki-chunks-14d`, 14-day expiration + 1-day multipart abort on `loki-chunks`) applied via `Job/loki-bootstrap-buckets` and verified via `ansible/scripts/ceph_loki_lifecycle.sh` in `ansible/playbooks/verify.yml`, plus automated OSD removal/disk wipe/recovery drill (`ansible/playbooks/ceph-osd-drill.yml`, `task ceph:osd_drill`) and EBS replacement runbook in `docs/ceph-runbook.md`.
  - Kafka Event Stream Archiving to Ceph RGW S3 (`TASK-P2-07`): `ObjectBucketClaim/kafka-archive` (`s3://kafka-archive/`), dedicated mTLS `KafkaUser/kafka-archiver`, `CiliumNetworkPolicy/kafka-archive-isolation`, and hourly `CronJob/kafka-topic-archive` exporting gzipped NDJSON topic segments (`visits.requested`, `visits.dead-letter`) with S3-persisted per-partition offset checkpoints (`_state/offsets.tsv`), plus `task kafka:*` helpers and `docs/kafka-runbook.md` replay procedures.

- **Phase 3 (Platform Security, Governance & SRE Observability)**:
  - Observability Telemetry Baseline: `kube-prometheus-stack`, Promtail, distributed Loki on Ceph S3, Prometheus Kafka Exporter, Prometheus Adapter with HPA on `kafka_consumergroup_lag_sum`.
  - Cilium East-West Network Policies (`TASK-P3-01`): 2-Tier Defense-in-Depth network policies combining global platform guardrails (`CiliumClusterwideNetworkPolicy`) for CoreDNS, kubelet health probes, and AWS IMDSv1 protection with service-owned least-privilege micro-segmentation (`CiliumNetworkPolicy`) for Postgres, Kafka mTLS, OpenBao API/Raft, and visit microservices.
  - Pod Security Standards & Kyverno Enforce Mode (`TASK-P3-02`): Three-tier Kubernetes Pod Security Standards admission (`restricted` on application namespaces, `baseline` on data platform/gateway namespaces, `privileged` with baseline warnings on storage/telemetry daemons), Kyverno policies switched to `validationFailureAction: Enforce`, and hardened non-root security contexts across all application microservices.
  - Grafana Platform Dashboards Coverage (`TASK-P3-03`): Expanded Grafana dashboard coverage with 4 auto-discovered ConfigMaps (`grafana_dashboard: "1"`) providing real-time visibility into Rook-Ceph storage & OSD health, CloudNativePG cluster performance & replication lag, Strimzi Kafka brokers, topics & consumer group lag, and Cilium Gateway API traffic, latency & HTTP error rates.
  - Platform SRE Multi-Burn-Rate Alerting Rules (`TASK-P3-04`): Declarative `PrometheusRule/platform-sre-alerts` reconciled via Flux `infrastructure-observability-alerts` (`dependsOn: [infrastructure-observability]`) with 99.9% Cilium Gateway API multi-window multi-burn-rate SLO rules, critical alerts for Ceph, CloudNativePG, and Strimzi Kafka/DLQ, Grafana dashboard triage links, and automated Prometheus `/api/v1/rules` verification.

- **Phase 4 (Business Continuity & Disaster Recovery)**:
  - Rook-Ceph CSI VolumeSnapshotClass & Snapshot Drill (`TASK-P4-01`): Reconciled `VolumeSnapshotClass/ceph-block-snapshot` (`rook-ceph.rbd.csi.ceph.com`, `deletionPolicy: Delete`, `velero.io/csi-volumesnapshot-class: "true"`) via Flux `infrastructure-data-ceph`, automated live PVC snapshot & zero-copy clone checksum verification in `ansible/scripts/ceph_snapshot_drill.sh`, `task ceph:snapshot_drill`, and `ansible/playbooks/verify.yml`.
  - RKE2 etcd Automated Snapshots & Retention (`TASK-P4-02`): Configured hourly compressed etcd snapshots (`etcd-snapshot-schedule-cron: "0 * * * *"`, `etcd-snapshot-retention: 24`, `etcd-snapshot-compress: true`) across both `rke2_control_plane` and `cluster_join` Ansible roles, added rolling rollout playbook `ansible/playbooks/rke2-etcd-snapshots.yml` (`task ansible:etcd_snapshots`), and integrated live config + save/ls/delete verification into `ansible/playbooks/verify.yml`.
  - Automated Postgres Backup & PITR Restore Drill (`TASK-P4-03`): Implemented non-destructive Point-In-Time Recovery drill (`ansible/playbooks/restore-drill.yml`, `kubernetes/infrastructure/base/data-postgres/cluster-restore-test.yaml`, `task postgres:restore_drill`) against Ceph RGW `s3://postgres-backups/` with WAL switch/archival verification, transient `CiliumNetworkPolicy` isolation, append-only `visits` row consistency assertions, and guaranteed teardown.
  - Velero Cluster-Wide DR & CSI Volume Snapshots (`TASK-P4-04`): Deployed Velero v1.16 (`vmware-tanzu/velero` chart `10.0.8`) with Ceph RGW `ObjectBucketClaim/velero` (`s3://velero/`), ESO `ExternalSecret` credentials, native `EnableCSI` snapshots via `VolumeSnapshotClass/ceph-block-snapshot`, daily `Schedule/platform-daily` with CNPG primary `CHECKPOINT;` hook, and automated non-destructive restore drill (`ansible/scripts/velero_restore_drill.sh`, `task velero:restore_drill`, `ansible/playbooks/verify.yml`).

---

# Phase 2 - Stateful Data Platform & Enterprise Secrets Backlog

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                            PHASE 2 TASKS                                    │
├──────────────┬─────────────────────────────────────────────┬────────────────┤
│ ID           │ Task Title                                  │ Priority       │
├──────────────┼─────────────────────────────────────────────┼────────────────┤
│ TASK-P2-01   │ Postgres HA Cluster on Ceph & WAL Archiving │ COMPLETE (Done)│
│ TASK-P2-02   │ OpenBao Scheduled Raft Snapshots to Ceph RGW│ COMPLETE (Done)│
│ TASK-P2-03   │ OpenBao Dynamic Postgres Secrets Engine     │ COMPLETE (Done)│
│ TASK-P2-04   │ Kafka Listener Security (mTLS) & ACLs       │ COMPLETE (Done)│
│ TASK-P2-05   │ Dead Letter Queue (DLQ) for Visit Events    │ COMPLETE (Done)│
│ TASK-P2-06   │ Ceph OSD Failure Drill & S3 Retention Policy│ COMPLETE (Done)│
│ TASK-P2-07   │ Kafka Event Stream Archiving to Ceph RGW S3 │ COMPLETE (Done)│
└──────────────┴─────────────────────────────────────────────┴────────────────┘
```

---

### `TASK-P2-02`: OpenBao Scheduled Raft Snapshots to Ceph RGW (Complete)

- **Objective**: Implement automated periodic Raft snapshots of OpenBao state with local on-prem object storage in Ceph RGW (`s3://openbao-backups/`).
- **Affected Files**:
  - `kubernetes/infrastructure/base/security/openbao/objectbucketclaim.yaml` (new)
  - `kubernetes/infrastructure/base/security/openbao/cronjob-snapshot.yaml` (new)
  - `kubernetes/infrastructure/base/security/openbao/kustomization.yaml`
  - `ansible/roles/openbao_bootstrap/tasks/main.yml`
  - `ansible/roles/openbao_bootstrap/defaults/main.yml`
  - `ansible/playbooks/openbao-restore.yml` (new)
  - `ansible/playbooks/verify.yml`
  - `.taskfiles/openbao.yml`
  - `.taskfiles/ansible.yml`
  - `docs/openbao-runbook.md`
- **Implementation & Architecture Details**:
  1. **Local Object Storage**: `ObjectBucketClaim` `openbao-backups` dynamically provisions an on-prem S3 bucket in Ceph RGW via `storageClassName: ceph-bucket`, automatically injecting S3 access keys and endpoint details into the `openbao` namespace.
  2. **Least-Privilege Auth**: Configured OpenBao Kubernetes auth role `openbao-snapshot` bound to `ServiceAccount/openbao-snapshot` with dedicated policy `raft-snapshot` (`path "sys/storage/raft/snapshot" { capabilities = ["read"] }`), isolating snapshotting privileges from KV secrets data.
  3. **Two-Stage Snapshot CronJob**: `CronJob/openbao-snapshot` runs every 6 hours (`0 */6 * * *`):
     - *Init Container* (`quay.io/openbao/openbao:2.5.5`): Authenticates via Kubernetes ServiceAccount and writes `bao operator raft snapshot save` to a shared `emptyDir`.
     - *Upload Container* (`public.ecr.aws/aws-cli/aws-cli:2.17.53`): Streams the snapshot to Ceph RGW S3 (`s3://openbao-backups/raft-snapshot-<timestamp>.snap` and `raft-snapshot-latest.snap`).
  4. **Automated Restore Automation**: Playbook `ansible/playbooks/openbao-restore.yml` and `task openbao:restore` downloads specified/latest snapshot from S3, copies to `openbao-0`, executes `bao operator raft snapshot restore -force`, handles unsealing across all cluster pods, and verifies Raft peer health and secret readability.
- **Acceptance Criteria**:
  - Snapshot CronJob runs and successfully saves `.snap` files to Ceph RGW `s3://openbao-backups/`.
  - Restore procedure tested and documented in `docs/openbao-runbook.md`.
  - OBC binding and CronJob verified in `ansible/playbooks/verify.yml`.

---

### `TASK-P2-03`: OpenBao Dynamic Postgres Secrets Engine (Complete)

- **Objective**: Replace static Postgres credentials with OpenBao's PostgreSQL secrets engine to issue dynamic, short-lived database credentials for application consumers.
- **Affected Files**:
  - `kubernetes/infrastructure/base/security/openbao/cilium-network-policy.yaml`
  - `kubernetes/infrastructure/base/data-postgres/cilium-network-policy.yaml`
  - `kubernetes/infrastructure/base/data-postgres/cluster.yaml`
  - `ansible/roles/openbao_bootstrap/tasks/main.yml`
  - `kubernetes/apps/base/visit-web/vaultdynamicsecret-gateway-db.yaml` (new)
  - `kubernetes/apps/base/visit-web/externalsecret-web.yaml`
  - `kubernetes/apps/base/visit-web/kustomization.yaml`
  - `kubernetes/apps/base/visit-processing/vaultdynamicsecret-processor-db.yaml` (new)
  - `kubernetes/apps/base/visit-processing/externalsecret-processing.yaml`
  - `kubernetes/apps/base/visit-processing/kustomization.yaml`
  - `charts/visit-gateway/templates/deployment.yaml`
  - `charts/visit-gateway/values.yaml`
  - `charts/visit-processor/templates/deployment.yaml`
  - `charts/visit-processor/values.yaml`
  - `ansible/playbooks/verify.yml`
  - `docs/openbao-runbook.md`
- **Implementation & Architecture Details**:
  1. **Cilium Network Isolation**: Updated Tier 2 East-West Cilium Network Policies (`openbao-server-isolation` and `postgres-isolation`) to permit TCP port 5432 ingress/egress between `openbao` and `data-postgres`.
  2. **Schema Ownership & Drop Safety**: Configured administrative user `app` with `CREATEROLE` in CloudNativePG `Cluster` (`spec.managed.roles`). The `visits` table is pre-created and owned permanently by `app`, ensuring dynamic roles are strictly granted operational DML (`SELECT, INSERT`) without owning objects, allowing clean automated user revocation without PostgreSQL dependency errors.
  3. **Database Secrets Engine & Dynamic Roles**: Mounted `database/` engine using `postgresql-database-plugin` with admin connection to `postgres-rw.data-postgres.svc:5432/app`. Created dynamic roles `visit-gateway` and `visit-processor` with 1-hour TTL, 24-hour max TTL, and explicit revocation statements.
  4. **ESO VaultDynamicSecret Generators**: Deployed `VaultDynamicSecret` generators (`generators.external-secrets.io/v1alpha1`) in `visit-web` and `visit-processing` authenticated via Kubernetes auth role `eso-sync`. `ExternalSecret` reconciles every 45 minutes (`refreshInterval: 45m`) and maps `.username` and `.password` into Secret `visit-demo-db`.
  5. **Helm Chart Integration**: Updated Helm charts to pull both `DB_USER` and `DB_PASSWORD` directly from `visit-demo-db` via `secretKeyRef`.
  6. **Automated Verification**: Added comprehensive verification tasks in `ansible/playbooks/verify.yml` asserting OpenBao database engine status, dynamic role configuration, generator existence, dynamic username format (`^v-`), and executing an automated lease creation and revocation drill against PostgreSQL `pg_roles`.
- **Acceptance Criteria**:
  - OpenBao dynamically provisions temporary Postgres users and revokes them upon TTL expiry.
  - `visit-gateway` and `visit-processor` connect cleanly with dynamic credentials.

---

### `TASK-P2-04`: Kafka Listener Security (mTLS) & ACLs (Complete)

- **Objective**: Secure Strimzi Kafka cluster communications by enabling Mutual TLS (mTLS) client authentication on internal listener port 9093, disabling unauthenticated plaintext traffic, and establishing least-privilege topic and group access via `KafkaUser` ACLs.
- **Affected Files**:
  - `kubernetes/infrastructure/base/data-kafka/kafka.yaml`
  - `kubernetes/infrastructure/base/data-kafka/kafkauser-visit-apps.yaml` (new)
  - `kubernetes/infrastructure/base/data-kafka/clustersecretstore-k8s-kafka.yaml` (new)
  - `kubernetes/infrastructure/base/data-kafka/kustomization.yaml`
  - `kubernetes/infrastructure/base/observability-kafka/prometheus-kafka-exporter.yaml`
  - `apps/visit-demo/visit-gateway/main.go`
  - `apps/visit-demo/visit-gateway/main_test.go` (new)
  - `apps/visit-demo/visit-processor/main.go`
  - `apps/visit-demo/visit-processor/main_test.go`
  - `charts/visit-gateway/templates/deployment.yaml`
  - `charts/visit-gateway/values.yaml`
  - `charts/visit-processor/templates/deployment.yaml`
  - `charts/visit-processor/values.yaml`
  - `kubernetes/apps/base/visit-web/externalsecret-kafka.yaml` (new)
  - `kubernetes/apps/base/visit-processing/externalsecret-kafka.yaml` (new)
  - `ansible/playbooks/verify.yml`
  - `docs/kafka-runbook.md`
- **Implementation & Architecture Details**:
  1. **Listener & Authorization**: Internal listener on port 9093 configured with `authentication.type: tls` and `authorization.type: simple` (`allow.everyone.if.no.acl.found: false`). Unauthenticated port 9092 removed.
  2. **Least-Privilege `KafkaUser` ACLs**:
     - `visit-gateway`: `Write`, `Describe` on topic `visits.requested`; `Describe` on consumer group `visit-processor-v1` (for queue lag reporting).
     - `visit-processor`: `Read`, `Describe` on topic `visits.requested`; `Read`, `Write`, `Describe` on topic `visits.dead-letter`; `Read`, `Describe` on consumer group `visit-processor-v1`.
     - `kafka-exporter`: `Describe` on topics (`*`), consumer groups (`*`), and cluster (`kafka-cluster`).
  3. **Automated Cross-Namespace Secret Projection**: ESO `ClusterSecretStore` (`k8s-data-kafka`) projects Strimzi client TLS secrets into `visit-web` and `visit-processing`.
  4. **Dynamic In-Memory Cert Reload**: Go microservices utilize `crypto/tls.Config.GetClientCertificate` to dynamically reload updated certificates from disk on handshake/reconnect without requiring pod restarts.
- **Acceptance Criteria**:
  - Unauthenticated connections to Kafka are rejected.
  - `visit-gateway` produces to `visits.requested` under mTLS and is denied unauthorized topics/reads.
  - `visit-processor` consumes with group `visit-processor-v1` and routes failures to `visits.dead-letter` under mTLS.
  - Automated verification passes in `ansible/playbooks/verify.yml`.

---

### `TASK-P2-05`: Dead Letter Queue (DLQ) for Visit Event Processing (Complete)

- **Objective**: Implement dead letter queueing in Kafka and transactional error handling in `visit-processor` so unprocessable/poison messages and exhausted database failures are preserved in a dedicated `visits.dead-letter` topic without stalling the consumer group lag.
- **Affected Files**:
  - `kubernetes/infrastructure/base/data-kafka/topic-visits-dlq.yaml` (new)
  - `kubernetes/infrastructure/base/data-kafka/kustomization.yaml`
  - `apps/visit-demo/visit-processor/main.go`
  - `apps/visit-demo/visit-processor/main_test.go` (new)
  - `charts/visit-processor/values.yaml`
  - `charts/visit-processor/templates/deployment.yaml`
  - `ansible/playbooks/verify.yml`
  - `docs/kafka-runbook.md`
  - `docs/visit-demo-runbook.md`
- **Implementation & Architecture Details**:
  1. **Topic Definition**: Strimzi `KafkaTopic` `visits.dead-letter` in `data-kafka` namespace configured with 30 partitions, 3 replicas, `min.insync.replicas: 2`, and 14 days retention (`retention.ms: 1209600000`).
  2. **Database Transactions (`sql.Tx`)**: Every PostgreSQL insertion executes inside an explicit database transaction (`db.BeginTx`) with `sql.LevelReadCommitted` isolation and automatic rollback on error.
  3. **3-Retry Schedule (4 Total Attempts)**: Transient database errors execute 1 initial attempt + 3 retries (4 total attempts) with linear stepped backoff (`RETRY_BACKOFF_MS * attempt`). If all 4 attempts fail, the event is routed to `visits.dead-letter` with `attempt_count: 4` and category `database_failure`.
  4. **Poison Pill Fast-Path**: Corrupt or malformed non-JSON payloads are intercepted during validation and immediately routed to `visits.dead-letter` with `attempt_count: 1` and category `corrupt_payload` without wasting database retries.
  5. **Forensic DLQ Envelope**: Failed events are wrapped in a structured JSON payload containing original topic, partition, offset, key, raw payload, error message, error category, failure timestamp, and attempt count.
  6. **Synchronous Delivery Guarantee**: Offsets on `visits.requested` are committed only after the DLQ producer receives full replica acknowledgment (`RequiredAcks: RequireAll`).
- **Acceptance Criteria**:
  - Malformed non-JSON payloads and exhausted database retry messages are safely published to `visits.dead-letter`.
  - Consumer group offset on `visits.requested` commits cleanly, preventing lag stalls or infinite retry loops.
  - Strimzi validates `visits.dead-letter` topic health in `ansible/playbooks/verify.yml`.

---

### `TASK-P2-06`: Ceph OSD Failure Drill & S3 Retention Policy (Complete)

- **Objective**: Hardening drill for Ceph storage and lifecycle management for Loki log chunk objects.
- **Affected Files**:
  - `kubernetes/infrastructure/base/observability/loki-bootstrap/job-loki-create-buckets.yaml`
  - `ansible/scripts/ceph_loki_lifecycle.sh` (new)
  - `ansible/playbooks/ceph-osd-drill.yml` (new)
  - `ansible/playbooks/verify.yml`
  - `.taskfiles/ceph.yml`
  - `.taskfiles/ansible.yml`
  - `.github/workflows/ansible-check.yml`
  - `docs/ceph-runbook.md`
  - `docs/roadmap.md`
  - `Agents.md`
- **Implementation & Architecture Details**:
  1. **Loki RGW Bucket Lifecycle Retention**: Updated `Job/loki-bootstrap-buckets` (`kubernetes/infrastructure/base/observability/loki-bootstrap/job-loki-create-buckets.yaml`) to ensure `loki-chunks` and `loki-ruler` exist and idempotently configure S3 lifecycle rule `expire-loki-chunks-14d` on `loki-chunks` (14-day object expiration + 1-day `AbortIncompleteMultipartUpload`, keeping `loki-ruler` exempt).
  2. **Automated Lifecycle Verification**: Added `ansible/scripts/ceph_loki_lifecycle.sh` (exposed via `task ceph:loki_lifecycle` and wired into `ansible/playbooks/verify.yml`) verifying `Job/loki-bootstrap-buckets`, `radosgw-admin lc list`, and `aws s3api get-bucket-lifecycle-configuration`.
  3. **Controlled OSD Failure & Disk Replacement Drill**: Added `ansible/playbooks/ceph-osd-drill.yml` (exposed via `task ceph:osd_drill` and included in `lint_inventory` / CI syntax checks) validating preflight `HEALTH_OK`, sentinel PVC SHA-256 readability during degraded 2/3 OSD state, `ceph osd out`/`purge`, `/dev/nvme1n1` BlueStore LVM/disk wipe on the target worker, `rook-ceph-operator` re-provisioning, `HEALTH_OK` recovery, and zero data loss.
  4. **Runbook Documentation**: Documented Loki S3 lifecycle checks, `task ceph:osd_drill`, and manual AWS EBS replacement (`tofu -chdir=infra apply -replace=...`) in `docs/ceph-runbook.md`.
- **Acceptance Criteria**:
  - RGW bucket lifecycle policy active and verifiable via `aws s3api` / `radosgw-admin lc list` (`task ceph:loki_lifecycle` and `ansible/playbooks/verify.yml`).
  - OSD removal, disk wipe/replacement, and re-addition procedure documented and automated (`task ceph:osd_drill`).

---

### `TASK-P2-07`: Kafka Event Stream Archiving to Ceph RGW S3 (Complete)

- **Objective**: Establish long-term event archiving by exporting committed Kafka topic records (`visits.requested`, `visits.dead-letter`) into Ceph RGW object storage (`s3://kafka-archive/`) to decouple retention from local NVMe OSD disk capacity.
- **Affected Files**:
  - `kubernetes/infrastructure/base/data-kafka/objectbucketclaim.yaml` (new)
  - `kubernetes/infrastructure/base/data-kafka/kafkauser-archive.yaml` (new)
  - `kubernetes/infrastructure/base/data-kafka/cronjob-topic-archive.yaml` (new)
  - `kubernetes/infrastructure/base/data-kafka/cilium-network-policy.yaml`
  - `kubernetes/infrastructure/base/data-kafka/kustomization.yaml`
  - `.taskfiles/kafka.yml` (new)
  - `Taskfile.yml`
  - `ansible/playbooks/verify.yml`
  - `docs/kafka-runbook.md`
  - `docs/roadmap.md`
  - `Agents.md`
- **Implementation & Architecture Details**:
  1. **Local Object Storage**: `ObjectBucketClaim/kafka-archive` (`storageClassName: ceph-bucket`) dynamically provisions `s3://kafka-archive/` in Ceph RGW and injects `Secret/kafka-archive` and `ConfigMap/kafka-archive` into `data-kafka`.
  2. **Least-Privilege mTLS Identity**: Dedicated `KafkaUser/kafka-archiver` (avoiding Secret name collision with `Secret/kafka-archive`) grants read-only `Read` + `Describe` ACLs on `visits.requested` and `visits.dead-letter`.
  3. **Three-Stage Incremental Batch CronJob**: `CronJob/kafka-topic-archive` (`15 * * * *`, `concurrencyPolicy: Forbid`) uses `aws-cli:2.17.53` (`fetch-state`), `edenhill/kcat:1.7.1` (`export-topics`), and `aws-cli:2.17.53` (`upload-s3`). Explicitly reads per-partition offsets (`-C -e -J -p <p> -o <next_offset>`) with checkpoints persisted at `s3://kafka-archive/_state/offsets.tsv` only after gzipped NDJSON segments (`topics/<topic>/dt=<YYYY-MM-DD>/<topic>-<timestamp>.ndjson.gz`) upload successfully—preventing any impact on `visit-processor-v1` consumer group lag or HPA.
  4. **Cilium Tier 2 Egress Policy**: Added `CiliumNetworkPolicy/kafka-archive-isolation` permitting port `9093` to Kafka brokers and port `80` to `rook-ceph` / `host` / `remote-node` for Ceph RGW host-network access.
  5. **Operator Tooling, Verification & Replay Docs**: Added `task kafka:status`, `task kafka:archive`, and `task kafka:list_archives` in `.taskfiles/kafka.yml`, integrated OBC/KafkaUser/CronJob/CNP checks + an on-demand verification job into `ansible/playbooks/verify.yml`, and documented S3 archive layout and `kcat -P` mTLS replay procedures in `docs/kafka-runbook.md`.
- **Acceptance Criteria**:
  * Topic messages are periodically archived to Ceph RGW `s3://kafka-archive/`.
  * Archival process operates cleanly without degrading real-time consumer group lag.

---

# Phase 3 - Platform Security, Governance & SRE Observability Backlog

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                            PHASE 3 TASKS                                    │
├──────────────┬─────────────────────────────────────────────┬────────────────┤
│ ID           │ Task Title                                  │ Priority       │
├──────────────┼─────────────────────────────────────────────┼────────────────┤
│ TASK-P3-01   │ Cilium Network Policies (East-West Isolation│ COMPLETE (Done)│
│ TASK-P3-02   │ Pod Security Standards & Kyverno Enforce    │ COMPLETE (Done)│
│ TASK-P3-03   │ Grafana Platform Dashboards Coverage        │ COMPLETE (Done)│
│ TASK-P3-04   │ Platform SRE Multi-Burn-Rate Alerting Rules │ COMPLETE (Done)│
└──────────────┴─────────────────────────────────────────────┴────────────────┘
```

---

### `TASK-P3-01`: Cilium Network Policies (East-West Isolation) (Complete)

- **Objective**: Implement least-privilege network segmentation across all namespaces using a 2-Tier Defense-in-Depth model with `CiliumClusterwideNetworkPolicy` and namespaced `CiliumNetworkPolicy`.
- **Affected Files**:
  - `kubernetes/infrastructure/base/security/policies/cluster-guardrails.yaml` (new)
  - `kubernetes/infrastructure/base/security/kustomization.yaml`
  - `kubernetes/infrastructure/base/data-postgres/cilium-network-policy.yaml` (new)
  - `kubernetes/infrastructure/base/data-postgres/kustomization.yaml`
  - `kubernetes/infrastructure/base/data-kafka/cilium-network-policy.yaml` (new)
  - `kubernetes/infrastructure/base/data-kafka/kustomization.yaml`
  - `kubernetes/infrastructure/base/security/openbao/cilium-network-policy.yaml` (new)
  - `kubernetes/infrastructure/base/security/openbao/kustomization.yaml`
  - `kubernetes/apps/base/visit-web/cilium-network-policy.yaml` (new)
  - `kubernetes/apps/base/visit-web/kustomization.yaml`
  - `kubernetes/apps/base/visit-processing/cilium-network-policy.yaml` (new)
  - `kubernetes/apps/base/visit-processing/kustomization.yaml`
  - `kubernetes/apps/base/visit-loadgen/cilium-network-policy.yaml` (new)
  - `kubernetes/apps/base/visit-loadgen/kustomization.yaml`
  - `ansible/playbooks/verify.yml`
  - `docs/gateway-runbook.md`
- **Implementation & Architecture Details**:
  1. **Tier 1 (Global Platform Guardrails - CCNP)**: Centralized `platform-guardrails` in `infrastructure-security` applies cluster-wide to all tenant namespaces (`data-postgres`, `data-kafka`, `openbao`, `visit-web`, `visit-processing`, `visit-loadgen`). Enables CoreDNS egress (UDP/TCP 53), Kubelet health/readiness probes and port-forwarding (`reserved:host`), Prometheus scraping from `monitoring`, and Kubernetes API server token reviews/leases (`toEntities: [kube-apiserver]`). Blocks cloud provider instance metadata (`169.254.169.254/32` IMDSv1) via `egressDeny`.
  2. **Tier 2 (Service-Owned East-West Isolation - CNP)**:
     - `data-postgres`: Port 5432 ingress restricted to `visit-gateway` and `visit-processor` pods + peer replication; egress restricted to Ceph RGW (`rook-ceph:80`) for Barman WAL and daily base backups.
     - `data-kafka`: Port 9093 mTLS ingress restricted to `visit-gateway`, `visit-processor`, and `prometheus-kafka-exporter`; KRaft peer ports 9090/9091 restricted to internal brokers and Strimzi operator.
     - `openbao`: Port 8200 API ingress allowed from Envoy Gateway (`reserved:ingress`), ESO (`external-secrets`), snapshot CronJob, and host unseal automation; port 8201 Raft restricted to peers; snapshot job egress to Ceph RGW (`rook-ceph:80`).
     - `visit-web`: Port 3000/80 ingress to `visit-ui` from Envoy; port 8080 API ingress to `visit-gateway` from Envoy, `visit-ui`, and `visit-loadgen`; egress strictly limited to Postgres (5432) and Kafka (9093).
     - `visit-processing`: Consumer-only service; egress restricted strictly to Kafka (9093) and Postgres (5432).
     - `visit-loadgen`: Synthetic traffic generator; egress restricted strictly to `visit-gateway` (8080).
  3. **Automated Verification**: `ansible/playbooks/verify.yml` verifies that all CCNP and CNP resources are active, asserts that unauthorized cross-namespace connection attempts (e.g. from `rook-ceph` to `postgres:5432`) are dropped by Cilium eBPF, and validates that end-to-end visit demo event processing and counting operate cleanly.
- **Acceptance Criteria**:
  - Unauthorized cross-namespace traffic is dropped by Cilium eBPF.
  - End-to-end visit demo path (`visit-ui` -> `visit-gateway` -> Kafka -> `visit-processor` -> Postgres) continues to operate cleanly.
  - Automated verification passes in `ansible/playbooks/verify.yml`.

---

### `TASK-P3-02`: Pod Security Standards & Kyverno Enforce Mode (Complete)

- **Objective**: Enforce Kubernetes Pod Security Standards (`baseline` / `restricted`) and switch Kyverno policies to `Enforce` mode.
- **Affected Files**:
  - `kubernetes/apps/base/visit-web/namespace-web.yaml`
  - `kubernetes/apps/base/visit-processing/namespace-processing.yaml`
  - `kubernetes/apps/base/visit-loadgen/namespace-loadgen.yaml`
  - `kubernetes/infrastructure/base/data-postgres/namespace.yaml`
  - `kubernetes/infrastructure/base/data-kafka/namespace.yaml`
  - `kubernetes/infrastructure/base/security/openbao/namespace.yaml`
  - `kubernetes/infrastructure/base/gateway/namespace.yaml`
  - `kubernetes/infrastructure/base/observability/namespace.yaml`
  - `kubernetes/infrastructure/base/core-services/storage/rook-ceph-operator/namespace.yaml`
  - `kubernetes/infrastructure/base/scheduling/policies/clusterpolicy-require-pss-labels.yaml` (new)
  - `kubernetes/infrastructure/base/scheduling/policies/clusterpolicy-tiny-pod-requests.yaml`
  - `kubernetes/apps/overlays/dev/policies/clusterpolicy-prefer-non-ceph-nodes.yaml`
  - `charts/visit-gateway/values.yaml`
  - `charts/visit-gateway/templates/deployment.yaml`
  - `charts/visit-processor/values.yaml`
  - `charts/visit-processor/templates/deployment.yaml`
  - `charts/visit-ui/values.yaml`
  - `charts/visit-ui/templates/deployment.yaml`
  - `charts/visit-loadgen/values.yaml`
  - `charts/visit-loadgen/templates/deployment.yaml`
  - `ansible/playbooks/verify.yml`
  - `docs/kyverno-runbook.md`
- **Implementation & Architecture Details**:
  1. **Three-Tier Pod Security Standards (PSS)**:
     - *Application namespaces* (`visit-web`, `visit-processing`, `visit-loadgen`): Enforce `restricted` profile (`pod-security.kubernetes.io/enforce: restricted`, `enforce-version: v1.30`, `audit: restricted`, `warn: restricted`, version `latest`).
     - *Data platform & gateway namespaces* (`data-postgres`, `data-kafka`, `openbao`, `gateway`): Enforce `baseline` profile (`pod-security.kubernetes.io/enforce: baseline`, `enforce-version: v1.30`, `audit: baseline`, `warn: baseline`, version `latest`).
     - *Host storage & telemetry daemons* (`rook-ceph`, `monitoring`): Configured with `pod-security.kubernetes.io/enforce: privileged` (`enforce-version: v1.30`) and `warn: baseline` / `audit: baseline` (version `latest`) to accommodate required hostPath mounts and host networking for NVMe Ceph OSDs, CSI drivers, `node-exporter`, and `promtail`.
  2. **Workload Security Context Hardening**:
     - All 4 visit-demo application microservices Helm charts (`visit-gateway`, `visit-processor`, `visit-ui`, `visit-loadgen`) updated with:
       - Pod level: `runAsNonRoot: true`, `seccompProfile: { type: RuntimeDefault }`
       - Container level: `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, `runAsNonRoot: true`, `capabilities: { drop: ["ALL"] }`
       - Ephemeral storage: Dedicated `emptyDir` mounted at `/tmp` to support writeable scratch files while maintaining a read-only rootfs.
  3. **Kyverno Active Admission Mode & Namespace Validation**:
     - `require-pss-labels` (new): Enforces that every non-system namespace explicitly defines `pod-security.kubernetes.io/enforce` and `pod-security.kubernetes.io/enforce-version` before it can be created, guaranteeing zero unhardened namespaces.
     - `tiny-pod-requests`: Transitioned from `validationFailureAction: Audit` to `validationFailureAction: Enforce`.
     - `prefer-non-ceph-nodes`: Transitioned from `validationFailureAction: Audit` to `validationFailureAction: Enforce`.
  4. **Automated Verification Drill**:
     - `ansible/playbooks/verify.yml` asserts PSS labels across all application and platform namespaces, verifies Kyverno `ClusterPolicy` resources are in `Enforce` mode, verifies that unlabelled namespaces are rejected by Kyverno admission, and runs a server dry-run admission rejection test ensuring privileged pods in `visit-web` are rejected with HTTP 403 / Forbidden by PodSecurity admission.
- **Acceptance Criteria**:
  - Non-compliant pods violating PSS or Kyverno policies are rejected by the admission webhook.
  - All existing platform and application workloads remain healthy.
  - Automated verification passes in `ansible/playbooks/verify.yml`.

---

### `TASK-P3-03`: Grafana Platform Dashboards Coverage (Complete)

- **Objective**: Expand Grafana dashboard coverage to provide deep visibility into Ceph storage, CloudNativePG, Strimzi Kafka, and Gateway API traffic.
- **Affected Files**:
  - `kubernetes/infrastructure/base/observability/dashboards/ceph-overview.yaml` (new)
  - `kubernetes/infrastructure/base/observability/dashboards/postgres-overview.yaml` (new)
  - `kubernetes/infrastructure/base/observability/dashboards/kafka-overview.yaml` (new)
  - `kubernetes/infrastructure/base/observability/dashboards/gateway-overview.yaml` (new)
  - `kubernetes/infrastructure/base/observability/dashboards/kustomization.yaml` (new)
  - `kubernetes/infrastructure/base/observability/kustomization.yaml`
  - `ansible/playbooks/verify.yml`
  - `docs/observability-runbook.md`
- **Implementation & Architecture Details**:
  1. **Auto-Discovery by Sidecar**: All dashboards are deployed as Kubernetes `ConfigMap` resources in the `monitoring` namespace labeled `grafana_dashboard: "1"`, automatically detected, mounted, and provisioned into Grafana by the `kube-prometheus-stack` dashboard sidecar.
  2. **Ceph Storage & OSD Overview** (`ceph-cluster-overview`): Real-time cluster health status (mapped to `HEALTH_OK`, `HEALTH_WARN`, `HEALTH_ERR`), OSDs up/total (3/3), MON quorum status (3/3), raw capacity utilization %, pool IOPS (read/write), pool throughput bandwidth (read/write bytes/sec), Placement Group (PG) states (clean, active, degraded, undersized), per-daemon OSD storage utilization %, and OSD commit/apply latency.
  3. **PostgreSQL CloudNativePG Overview** (`postgres-cluster-overview`): Primary instance health, standby instance count (2 standbys), max replication lag (seconds), database size, transaction throughput (commits vs rollbacks per second), active connections vs max limits, CRUD row operations rate, cache hit ratio %, per-pod standby replication lag, and WAL archiving throughput.
  4. **Strimzi Kafka Cluster & Topics Overview** (`kafka-cluster-overview`): Active broker count (3 brokers), consumer group lag across partitions for `visits.requested`, dead letter queue event counts (`visits.dead-letter`), consumer group member count, message production rate (msg/s), log end offset vs committed offset progression, per-partition consumer lag, and In-Sync Replicas (ISR) health.
  5. **Cilium Gateway API Overview** (`gateway-api-overview`): Gateway controller and proxy readiness, overall downstream HTTP request rates (req/s), HTTP 5xx error rates, ingress/egress network bandwidth, status code class distributions (2xx, 3xx, 4xx, 5xx), traffic distribution across upstream backend services, upstream latency percentiles (p50, p90, p99), active connections, and gateway CPU/memory usage.
- **Acceptance Criteria**:
  - Dashboards automatically appear in Grafana under `http://grafana.gitops.local` without manual imports.
  - All ConfigMaps build cleanly via Kustomize and pass automated discovery validation in `ansible/playbooks/verify.yml`.

---

### `TASK-P3-04`: Platform SRE Multi-Burn-Rate Alerting Rules (`PrometheusRule`) (Complete)

- **Objective**: Operationalize SRE principles by deploying declarative `PrometheusRule` alerting resources with multi-window multi-burn-rate logic for core platform capabilities (Gateway API, Ceph storage, Postgres, Kafka).
- **Affected Files**:
  - `kubernetes/infrastructure/base/observability/alerts/rules-platform.yaml` (new)
  - `kubernetes/infrastructure/base/observability/alerts/kustomization.yaml` (new)
  - `kubernetes/clusters/dev/kustomization-infrastructure-observability-alerts.yaml` (new)
  - `kubernetes/clusters/dev/kustomization.yaml`
  - `ansible/playbooks/verify.yml`
  - `docs/observability-runbook.md`
- **Implementation & Architecture Details**:
  1. **Staged Flux Reconciliation (`dependsOn`)**: Reconciled via dedicated Flux `Kustomization` `infrastructure-observability-alerts` (`dependsOn: [infrastructure-observability]`) so `monitoring.coreos.com/v1` CRDs installed by `kube-prometheus-stack` exist before server-side dry-run on clean cluster bootstraps.
  2. **Prometheus Operator Discovery**: `PrometheusRule/platform-sre-alerts` in `monitoring` carries `release: monitoring-kube-prometheus-stack` to match `kube-prometheus-stack` default `ruleSelector`.
  3. **Gateway 99.9% SLO Burn-Rate Alerts**: Recording rules (`gateway:http_requests_5xx:ratio_rate{5m,30m,1h,6h}`) and multi-window burn-rate alerts (`14.4x` over `1h`/`5m`, `6x` over `6h`/`30m`, `3x` over `6h`/`30m`) plus `GatewayDown` proxy readiness check.
  4. **Infrastructure Alerts**: Critical/warning alerts for Rook-Ceph (`HEALTH_ERR`/`HEALTH_WARN`, OSD down, MON quorum, degraded/undersized PGs, capacity >80%/90%), CloudNativePG (`PostgresNoPrimary`, `PostgresPrimaryFailover`, `PostgresStandbyDegraded`, replication lag >30s/60s, Barman WAL archive failures), and Strimzi Kafka (`KafkaBrokersOffline`, `KafkaPartitionISRLow`, consumer lag >1000/5000, `visits.dead-letter` DLQ growth).
  5. **Automated Verification & Triage**: All alerts include `dashboard_url` (`http://grafana.gitops.local/d/<uid>`) and `runbook_url` annotations; `ansible/playbooks/verify.yml` validates Flux reconciliation, `PrometheusRule` discovery label, and Prometheus `/api/v1/rules` health across all 5 rule groups.
- **Acceptance Criteria**:
  - Prometheus discovers and validates all alerting rules without syntax errors.
  - Alert rules correctly link to Grafana dashboard URLs for one-click operator triage.

---

# Phase 4 - Business Continuity & Disaster Recovery (BC/DR)

## On-Premise Two-Tier Backup & Disaster Recovery Architecture (Concept)

This platform adheres to an on-premise, cloud-agnostic **Two-Tier (3-2-1) Backup Architecture**. Disaster recovery combines GitOps manifest reconciliation, application-consistent object store backups, and **Velero** cluster-wide state and CSI volume snapshot orchestration.

> [!NOTE]
> **Lab Architecture Boundary**: For this dev/showcase platform, the in-cluster Rook-Ceph RGW (`s3://`) serves as the central Tier 1 backup destination for all components (PostgreSQL WAL/Base, OpenBao Raft snapshots, Kafka archives, etcd snapshots, and Velero cluster backups). In a multi-site production environment, Tier 2 off-cluster replication (RGW multi-site sync or off-site rclone/rsync to remote MinIO / cloud S3) is layered on top to prevent in-cluster storage single points of failure.

```
┌────────────────────────────────────────────────────────────────────────────────────────┐
│                               TIER 1: LOCAL CLUSTER BACKUPS                            │
├──────────────────────┬────────────────────────────┬────────────────────────────────────┤
│ Component            │ Storage Target             │ Backup Mechanism                   │
├──────────────────────┼────────────────────────────┼────────────────────────────────────┤
│ Cluster Manifests    │ Git Repository             │ Flux v2 GitOps Reconciliation      │
│ Persistent Volumes   │ Ceph OSD Pool (Local CoW)  │ CSI VolumeSnapshot (CoW Rollback)  │
│ Cluster State & PVs  │ Ceph RGW s3://velero/      │ Velero (State + CSI Snapshots)     │
│ PostgreSQL           │ Ceph RGW s3://postgres-backups/ │ CloudNativePG / Barman (WAL + Base)│
│ OpenBao (Vault)      │ Ceph RGW s3://openbao-backups/  │ CronJob Raft Snapshot (.snap)      │
│ Kafka Topics / Events│ Ceph RGW s3://kafka/       │ S3 Archiving Connector / CronJob   │
│ RKE2 Control Plane   │ Host / Ceph RGW s3://etcd/ │ Native RKE2 etcd Automated Snapshot│
└──────────────────────┴────────────────────────────┴────────────────────────────────────┘
                                        │
                                        ▼
┌────────────────────────────────────────────────────────────────────────────────────────┐
│                        TIER 2: OFF-CLUSTER DISASTER RECOVERY (CONCEPT)                 │
├────────────────────────────────────────────────────────────────────────────────────────┤
│ 1. Ceph RGW Multi-Site Sync: Native active-passive S3 bucket replication to secondary  │
│    datacenter or off-site MinIO / object storage cluster.                              │
│ 2. Off-Site Storage Sync: Automated rclone / rsync cron from secure backup bastion to  │
│    remote NAS, tape archive, or cold offsite target.                                   │
│ 3. Ceph RBD Mirroring: Asynchronous block-level pool replication for raw persistent   │
│    volumes via rbd-mirror daemon.                                                      │
└────────────────────────────────────────────────────────────────────────────────────────┘
```

---

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                            PHASE 4 TASKS                                    │
├──────────────┬─────────────────────────────────────────────┬────────────────┤
│ ID           │ Task Title                                  │ Priority       │
├──────────────┼─────────────────────────────────────────────┼────────────────┤
│ TASK-P4-01   │ Rook-Ceph CSI VolumeSnapshotClass & Drill   │ COMPLETE (Done)│
│ TASK-P4-02   │ RKE2 etcd Automated Snapshots & Retention   │ COMPLETE (Done)│
│ TASK-P4-03   │ Automated Backup & PITR Restore Drill       │ COMPLETE (Done)│
│ TASK-P4-04   │ Velero Cluster DR & Volume Snapshots        │ COMPLETE (Done)│
└──────────────┴─────────────────────────────────────────────┴────────────────┘
```

---

### `TASK-P4-01`: Rook-Ceph CSI VolumeSnapshotClass & Snapshot Drill (Complete)

- **Objective**: Establish Kubernetes CSI storage snapshot capabilities for Rook-Ceph RBD block volumes to enable instantaneous pre-upgrade rollback anchors and zero-copy test cloning.
- **Affected Files**:
  - `kubernetes/infrastructure/base/data-ceph/volumesnapshotclass.yaml` (new)
  - `kubernetes/infrastructure/base/data-ceph/kustomization.yaml`
  - `ansible/scripts/ceph_snapshot_drill.sh` (new)
  - `ansible/playbooks/verify.yml`
  - `.taskfiles/ceph.yml` (new)
  - `Taskfile.yml`
  - `docs/ceph-runbook.md`
- **Implementation & Architecture Details**:
  1. Defined cluster-scoped `VolumeSnapshotClass/ceph-block-snapshot` referencing `rook-ceph.rbd.csi.ceph.com` with `deletionPolicy: Delete`, `rook-csi-rbd-provisioner` snapshotter secret, and `velero.io/csi-volumesnapshot-class: "true"` for `TASK-P4-04` discovery.
  2. Verified RKE2 `rke2-snapshot-controller` in `kube-system` and Rook v1.19.5 `csi-snapshotter` sidecar in `rook-ceph.rbd.csi.ceph.com-ctrlplugin`.
  3. Implemented shared non-destructive drill (`ansible/scripts/ceph_snapshot_drill.sh`), exposed via `task ceph:snapshot_drill` and integrated into `ansible/playbooks/verify.yml`: provisions an ephemeral PSS-`baseline` namespace, writes a payload to a `ceph-block` PVC, takes a `VolumeSnapshot`, clones a new PVC from `dataSource`, verifies matching SHA-256 checksums, and cleans up.
  4. Documented CSI snapshot, clone, and pre-upgrade rollback workflows in `docs/ceph-runbook.md`.
- **Acceptance Criteria**:
  - `VolumeSnapshotClass` is reconcilable via Flux under `infrastructure-data-ceph`.
  - Creating a `VolumeSnapshot` against a live PVC transitions to `readyToUse: true` within seconds.
  - Restoring a new PVC from the snapshot succeeds and retains original filesystem data.

---

### `TASK-P4-02`: RKE2 etcd Automated Snapshots & Retention (Complete)

- **Objective**: Configure automated scheduled etcd snapshots with retention policy directly in RKE2 server configuration across all control-plane nodes.
- **Affected Files**:
  - `ansible/group_vars/all.yml`
  - `ansible/roles/rke2_control_plane/tasks/main.yml`
  - `ansible/roles/rke2_control_plane/defaults/main.yml`
  - `ansible/roles/cluster_join/tasks/main.yml`
  - `ansible/roles/cluster_join/defaults/main.yml`
  - `ansible/playbooks/rke2-etcd-snapshots.yml` (new)
  - `ansible/playbooks/verify.yml`
  - `.taskfiles/ansible.yml`
  - `.github/workflows/ansible-check.yml`
  - `docs/phase1-infra-runbook.md`
- **Implementation & Architecture Details**:
  1. Configured `etcd-snapshot-schedule-cron: "0 * * * *"`, `etcd-snapshot-retention: 24`, and `etcd-snapshot-compress: true` in `/etc/rancher/rke2/config.yaml` across both `rke2_control_plane` (`control_plane[0]`) and `cluster_join` (`control_plane[1:]`) so all 3 control-plane nodes maintain local hourly compressed snapshots under `/var/lib/rancher/rke2/server/db/snapshots/` without introducing a bootstrap circular dependency on Ceph RGW.
  2. Implemented rolling live-cluster rollout playbook `ansible/playbooks/rke2-etcd-snapshots.yml` (`serial: 1`) exposed via `task ansible:etcd_snapshots`, using non-blocking systemd restart (`systemctl restart --no-block rke2-server`) plus deterministic `systemctl is-active` / `list-jobs`, `/readyz`, and node `Ready` checks before advancing to the next control-plane node.
  3. Added automated verification in `ansible/playbooks/verify.yml` validating RKE2 config settings and `rke2 etcd-snapshot ls` across all control-plane nodes plus a non-destructive on-demand `save` / `ls` / `delete` drill on `control_plane[0]`.
  4. Documented rollout, operational CLI commands, and `--cluster-reset` recovery procedures in `docs/phase1-infra-runbook.md`.
- **Acceptance Criteria**:
  - RKE2 control plane automatically creates hourly compressed snapshots and prunes snapshots beyond the 24-snapshot retention window.
  - `rke2 etcd-snapshot ls` and non-destructive save/delete verification pass in `ansible/playbooks/verify.yml`.

---

### `TASK-P4-03`: Automated Backup & PITR Restore Verification Drill (Complete)

- **Objective**: Automate disaster recovery validation by providing a non-destructive restore drill that tests Point-In-Time Recovery (PITR) against the S3 Barman object store.
- **Affected Files**:
  - `ansible/playbooks/restore-drill.yml` (new)
  - `kubernetes/infrastructure/base/data-postgres/cluster-restore-test.yaml` (new template)
  - `.taskfiles/postgres.yml` (new)
  - `Taskfile.yml`
  - `.taskfiles/ansible.yml`
  - `.github/workflows/ansible-check.yml`
  - `docs/postgres-runbook.md`
  - `docs/roadmap.md`
  - `Agents.md`
- **Implementation & Architecture Details**:
  1. **Backup Metadata & WAL Boundary Flush**: `ansible/playbooks/restore-drill.yml` validates `cluster/postgres` readiness, reads the latest completed CloudNativePG `Backup` + `radosgw-admin` bucket stats for `postgres-backups` (logging backup ID and age), captures UTC `target_time` on the primary, commits an empty `txid_current()` XID marker strictly after `target_time`, triggers `SELECT pg_switch_wal();`, and waits until `pg_stat_archiver.last_archived_wal` confirms Ceph RGW archival.
  2. **Transient Isolated Recovery Cluster**: `kubernetes/infrastructure/base/data-postgres/cluster-restore-test.yaml` defines a single-instance `Cluster/postgres-restored` (`ceph-block` `1Gi`, no `spec.backup`) recovering from `s3://postgres-backups/` up to `recoveryTarget.targetTime`, paired with transient `CiliumNetworkPolicy/postgres-restore-isolation` permitting Ceph RGW (`:80`) and CNPG operator (`flux-system:8000`) traffic under `platform-guardrails`.
  3. **Concurrency-Safe Consistency Assertion & Teardown**: Compares `SELECT count(*), COALESCE(max(id), 0) FROM visits` on `postgres-restored` against `SELECT count(*) FROM visits WHERE id <= <max_id>` on live `postgres` (exact under concurrent `visit-loadgen` inserts), logs recovery duration, and tears down `postgres-restored`, its PVCs, and `postgres-restore-isolation` in an `always` block.
  4. **Taskfile & Runbook**: Added `task postgres:backups` and `task postgres:restore_drill` in `.taskfiles/postgres.yml`, wired `restore-drill.yml` into `lint_inventory` / CI syntax checks, and documented the drill in `docs/postgres-runbook.md`.
- **Acceptance Criteria**:
  - Restore drill executes end-to-end without manual intervention (`task postgres:restore_drill`).
  - Asserts database consistency and logs backup age and recovery time.

---

### `TASK-P4-04`: Velero Cluster-Wide Disaster Recovery & Volume Snapshot Orchestration (Complete)

- **Objective**: Deploy Velero with S3 object storage in Ceph RGW (`s3://velero/`) and CSI volume snapshot integration (`ceph-block-snapshot`) to orchestrate unified cluster-wide backup, scheduled stateful namespace backups with quiesce hooks, and automated disaster recovery restore drills.
- **Affected Files**:
  - `kubernetes/infrastructure/base/core-services/backup/velero/namespace.yaml` (new)
  - `kubernetes/infrastructure/base/core-services/backup/velero/objectbucketclaim.yaml` (new)
  - `kubernetes/infrastructure/base/core-services/backup/velero/externalsecret-s3.yaml` (new)
  - `kubernetes/infrastructure/base/core-services/backup/velero/helmrepository-vmware-tanzu.yaml` (new)
  - `kubernetes/infrastructure/base/core-services/backup/velero/helmrelease-velero.yaml` (new)
  - `kubernetes/infrastructure/base/core-services/backup/velero/kustomization.yaml` (new)
  - `kubernetes/infrastructure/base/core-services/backup/velero/schedules/schedule-platform.yaml` (new)
  - `kubernetes/infrastructure/base/core-services/backup/velero/schedules/kustomization.yaml` (new)
  - `kubernetes/clusters/dev/kustomization-infrastructure-backup.yaml` (new)
  - `kubernetes/clusters/dev/kustomization-infrastructure-backup-schedules.yaml` (new)
  - `kubernetes/clusters/dev/kustomization.yaml`
  - `ansible/scripts/velero_restore_drill.sh` (new)
  - `ansible/playbooks/verify.yml`
  - `.taskfiles/velero.yml` (new)
  - `Taskfile.yml`
  - `docs/velero-runbook.md`
  - `docs/roadmap.md`
  - `Agents.md`
- **Implementation & Architecture Details**:
  1. **Staged Flux Delivery (`dependsOn`)**: Deployed via `infrastructure-backup` (`dependsOn: [infrastructure-data-ceph]`) and `infrastructure-backup-schedules` (`dependsOn: [infrastructure-backup]`) so `StorageClass/ceph-bucket`, Ceph RGW, `VolumeSnapshotClass/ceph-block-snapshot`, and `velero.io` CRDs exist before reconciliation.
  2. **S3 Storage & ESO Credentials**: `ObjectBucketClaim/velero` provisions `s3://velero/` in Ceph RGW; `ClusterSecretStore/k8s-velero` + `ExternalSecret/velero-credentials` format OBC keys into the AWS INI `cloud` Secret (`velero-credentials`).
  3. **Velero v1.16 & Native CSI Snapshots**: `HelmRelease/velero` (`vmware-tanzu/velero` `10.0.8` with `releaseName: velero`, `fullnameOverride: velero`, `install/upgrade.crds: CreateReplace`) runs `velero-plugin-for-aws:v1.12.1`, `--features=EnableCSI`, `BackupStorageLocation/default`, and privileged `node-agent` in PSS-labelled `Namespace/velero`.
  4. **Scheduled Backups & Hooks**: `Schedule/platform-daily` (`0 2 * * *`, `ttl: 720h`) backs up `data-postgres`, `data-kafka`, `openbao`, `visit-web`, and `visit-processing` with a declarative `postgres-primary-checkpoint` hook targeting `cnpg.io/instanceRole: primary`.
  5. **Automated Restore Drill & Runbook**: `ansible/scripts/velero_restore_drill.sh` (exposed via `task velero:restore_drill` and `ansible/playbooks/verify.yml`) validates BSL `Available`, pod `pre.hook` execution, CSI snapshot backup, namespace-mapped restore into a PSS-labelled namespace, ConfigMap/SHA-256 payload/hook integrity, and `DeleteBackupRequest` cleanup.
- **Acceptance Criteria**:
  - Velero server and node-agent pods are healthy and connected to Ceph RGW BSL (`Status: Available`).
  - CSI volume snapshots are triggered and tracked by Velero during backup via `VolumeSnapshotClass/ceph-block-snapshot`.
  - Non-destructive test restore of a stateful application namespace passes verification in `task velero:restore_drill` and `ansible/playbooks/verify.yml`.
