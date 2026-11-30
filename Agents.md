# Agents.md

## Mission
Build and operate a reproducible Kubernetes GitOps example on low-cost AWS EC2.

## Current Objective
Implement a multi-phase learning platform with:
- 3 control plane nodes and 3 worker nodes
- Open-source tooling
- GitOps with Flux
- CI/CD with GitHub Actions

## Rethink / Scope Control
- Keep strict ownership boundaries:
  - OpenTofu/Terraform: cloud infrastructure only
  - Ansible: host provisioning + Kubernetes bootstrap only
  - Flux: all cluster applications and platform add-ons
- Introduce heavyweight stateful tools one by one (OpenBao, Kafka, Ceph) to keep troubleshooting tractable.
- Keep backup/DR drills, admission/network policies, and credential rotation validated via `pipeline:verify`.
- Treat stateful systems as hardened baselines backed by automated verification drills and runbooks.

## Platform Decisions
- IaC: OpenTofu (Terraform-compatible)
- Config/Bootstrap: Ansible
- Kubernetes: RKE2
- Runtime: containerd
- CNI: Cilium (fallback Calico if needed)
- GitOps: Flux
- CI/CD: GitHub Actions
- Edge: Cilium Gateway API
- TLS/certificate management: out of scope for this AWS lab phase
- Monitoring: kube-prometheus-stack + Loki + Grafana
- Data platform baselines: Postgres (CloudNativePG) and Kafka (Strimzi)
- Secrets: OpenBao + External Secrets Operator

## Target Topology
- Kubernetes nodes on EC2:
  - 3 control plane nodes
  - 3 worker nodes
- One VPC, private subnets for nodes, restricted administrative ingress.

## Delivery Phases

### Phase 1 - Infrastructure + Kubernetes Foundation
1. Provision AWS base infrastructure with OpenTofu/Terraform:
   - VPC, subnets, security groups, IAM roles, 6 EC2 instances
2. Bootstrap hosts with Ansible:
   - OS packages, hardening baseline, and runtime prerequisites
3. Initialize cluster with RKE2:
   - 3 control planes, 3 workers
   - Install CNI and validate cluster health

Exit criteria:
- All six nodes joined and Ready
- Control plane remains healthy after one-node reboot test

### Phase 2 - GitOps + Platform Services + Sample Workloads
1. Bootstrap Flux and connect to repository Git source
2. Deploy platform services via Helm (through Flux):
   - Cilium Gateway API
   - cert-manager is deferred (HTTPS/certificates out of scope)
   - monitoring/logging stack
3. Deploy sample application stack:
   - simple frontend
   - 1-2 microservices
   - consume platform-provided data services
4. Add CI/CD pipelines:
   - test/build images
   - publish images
   - use Flux image automation to update GitOps manifests/values

Exit criteria:
- Git push triggers CI and Flux reconciliation
- End-to-end app path is reachable through ingress
- Observability dashboards show app and cluster metrics

### Phase 3 - Stateful & Secrets Hardening
Current state:
1. OpenBao baseline implemented (3 pods, Raft on Ceph, ESO synced; unsealing automated via Ansible; `TASK-P3-02` completed with scheduled Raft snapshots to Ceph RGW `s3://openbao-backups/` and restore automation).
2. Kafka baseline implemented with Strimzi in KRaft mode (3 brokers on Ceph), Transactional Dead Letter Queue (`TASK-P3-06` completed with `visits.dead-letter`, fast-path poison isolation, `sql.Tx` DB transactions, and 3-retry schedule), Mutual TLS Listener Security & ACLs (`TASK-P3-05` completed with X.509 mTLS on port 9093, least-privilege `KafkaUser` ACLs, and ESO automated secret projection), and Event Stream Archiving (`TASK-P2-07` completed with `ObjectBucketClaim/kafka-archive`, `KafkaUser/kafka-archiver`, `CiliumNetworkPolicy/kafka-archive-isolation`, and hourly `CronJob/kafka-topic-archive` to Ceph RGW `s3://kafka-archive/`).
3. Ceph baseline implemented with `ceph-block` as default StorageClass; `TASK-P2-06` completed with 14-day S3 bucket lifecycle retention on `loki-chunks` (`Job/loki-bootstrap-buckets`, `ansible/scripts/ceph_loki_lifecycle.sh`), automated OSD removal/disk-wipe/recovery drill (`ansible/playbooks/ceph-osd-drill.yml`, `task ceph:osd_drill`), and failed EBS OSD replacement runbook (`docs/ceph-runbook.md`).
4. Postgres implemented with CloudNativePG (3 instances on Ceph) + continuous WAL archiving and daily base backups to Ceph RGW (`TASK-P3-01` completed).
5. Distributed Loki on Ceph S3 RGW and custom metric autoscaling on Kafka lag.
6. OpenBao Dynamic Postgres Secrets Engine (`TASK-P3-04` completed with `database` secrets engine, dynamic roles `visit-gateway` and `visit-processor` with 1h TTL, ESO `VaultDynamicSecret` generators in `visit-web` and `visit-processing`, and automated lease revocation).

Phase 2/3 remaining backlog: none — all Phase 2 and Phase 3 tasks in `docs/roadmap.md` are complete.


Exit criteria per tool:

- Install is reproducible from code.
- Basic operations and failure scenarios validated.
- Operational runbooks updated with disaster recovery steps.

### Phase 4 - Resilience, Policy & Security
Current state:
1. `TASK-P4-02` completed: 2-Tier Defense-in-Depth Cilium network policies implemented (`platform-guardrails` CCNP for CoreDNS, health probes, Prometheus, and IMDS protection; plus namespaced CNPs for `data-postgres`, `data-kafka`, `openbao`, `visit-web`, `visit-processing`, and `visit-loadgen`).
2. `TASK-P4-03` completed: Three-tier Pod Security Standards admission enforced (`restricted` for app namespaces, `baseline` for platform namespaces, `privileged` for storage/telemetry daemons), Kyverno policies in `Enforce` mode, and hardened non-root security contexts across application microservices.
3. `TASK-P4-05` completed: Grafana dashboard expansion with auto-discovered ConfigMaps (`grafana_dashboard: "1"`) for Rook-Ceph storage & OSD health, CloudNativePG cluster performance & replication lag, Strimzi Kafka topics & consumer group lag, and Cilium Gateway API edge traffic & latency.
4. RKE2 etcd automated snapshots & retention completed (`TASK-P4-02` in `docs/roadmap.md`): hourly compressed local snapshots (`0 * * * *`, retention `24`), rolling rollout playbook (`ansible/playbooks/rke2-etcd-snapshots.yml`), and automated verification drill in `ansible/playbooks/verify.yml`.
5. Automated Postgres backup & PITR restore drill completed (`TASK-P4-03` in `docs/roadmap.md`): non-destructive Barman PITR recovery drill (`ansible/playbooks/restore-drill.yml`, `cluster-restore-test.yaml`, `task postgres:restore_drill`) validating `visits` consistency against Ceph RGW `s3://postgres-backups/`.
6. Velero cluster-wide DR & CSI volume snapshot orchestration completed (`TASK-P4-04` in `docs/roadmap.md`): Velero v1.16 on Ceph RGW `s3://velero/`, native `EnableCSI` snapshots (`ceph-block-snapshot`), daily `Schedule/platform-daily`, and automated restore drill (`ansible/scripts/velero_restore_drill.sh`, `task velero:restore_drill`, `ansible/playbooks/verify.yml`).

Phase 4 remaining backlog: none — all Phase 1 through Phase 4 tasks in `docs/roadmap.md` are complete.

Exit criteria:
- Policy violations are blocked in admission.
- East-west network policies isolate data platform components without breaking app flow.
- Backup and recovery procedures validated for Ceph-backed stateful services.

### Phase 5 - RKE2 Migration (Implemented)
1. Migrated the cluster runtime and control plane to RKE2.
2. Revalidated bootstrap, CNI, observability, storage, and workloads on RKE2.

Exit criteria:
- Cluster bootstrap is reproducible on RKE2.
- Core add-ons and workloads reconcile cleanly.

### Phase 6 - Gateway Platform Migration (Implemented)
1. Migrated edge exposure from ingress-nginx to Cilium Gateway API on port 30080.
2. Revalidated `/` and `/api` behavior for the visit app.

Exit criteria:
- App exposure works through the new Gateway API path.
- Visit app routing remains same-origin and functional.

## Operational Rules
- No long-lived manual drift in cluster resources; reconcile through Flux.
- Pin versions for Helm charts and critical platform components.
- Define resource requests/limits for all workloads.
- Document every major component with install, operate, and failure runbook notes.
- Include teardown steps for cost control.
- Agents may run safe local inspection and validation commands when needed.
- Destructive or cost-impacting infrastructure actions, especially `tofu apply`, `tofu destroy`, cluster rebuilds, and secret resets, require explicit human direction.
- OpenTofu state backend for this lab uses S3 with DynamoDB locking; avoid local-state-only workflows once backend is initialized.
- Infrastructure apply/destroy operations in CI remain manual-gated.
- Prefer clean breaking changes over dirty hacks, conditional switches, or dual-mode fallbacks when migrating architecture components.

## Current Deployment Model

The full local deployment is staged:

1. `pipeline:init_cluster` - infrastructure, inventory, host prep, RKE2, Cilium
2. `ansible:core` - Flux, core operators, Ceph
3. `ansible:openbao` - OpenBao deploy/init/unseal/auth/seed
4. `pipeline:verify` - full post-deploy verification

Use `task pipeline:main` for the full ordered chain.

## Active Follow-ups

- Keep docs and runbooks aligned with the implemented stack (`docs/roadmap.md` reflects completed Phases 1–4).
- Maintain and extend post-deploy verification automation (`pipeline:verify`) before adding new platform components.

## Suggested Repository Layout
- `infra/` OpenTofu/Terraform infrastructure code
- `ansible/` host and cluster bootstrap automation
- `kubernetes/clusters/` Flux bootstrap and Kustomizations
- `kubernetes/infrastructure/` platform components and overlays
- `kubernetes/apps/` frontend, microservices, Postgres
- `docs/` architecture, runbooks, troubleshooting, DR tests

## Definition of Done (Global)
- The environment can be created and destroyed from code.
- Flux continuously reconciles desired state from Git.
- CI/CD, observability, and stateful workloads operate as expected.
- Backup/restore and policy/security controls are tested and documented.
