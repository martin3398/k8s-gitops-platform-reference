# Kubernetes GitOps Platform Reference Architecture

AWS-based production-grade Kubernetes platform reference architecture with automated infrastructure, cluster lifecycle, platform services, and GitOps delivery.

## Included

- `OpenTofu` infrastructure for a 6-node RKE2 cluster
- `Ansible` host prep, cluster bootstrap, and Flux handoff
- `Flux`-managed platform and app delivery
- `GitHub Actions` CI/CD and GHCR image publishing
- Platform pieces: Gateway API edge, observability, OpenBao, Postgres, Kafka, Ceph, visit demo

## Done

- **Phase 1 (Foundation & Edge)**: OpenTofu AWS VPC/EC2 infrastructure, RKE2 3+3 HA cluster bootstrap, Cilium CNI & Gateway API edge, Flux v2 GitOps, GitHub Actions CI/CD, and `visit-demo` image automation are implemented.
- **Phase 2 (Data Platform & Secrets)**:
  - Ceph/Rook storage baseline (`ceph-block` + RGW S3) with 14-day Loki chunk S3 lifecycle retention and automated OSD replacement drill.
  - CloudNativePG PostgreSQL HA cluster with continuous WAL archiving, daily backups to Ceph RGW (`s3://postgres-backups/`), and automated PITR restore drill.
  - OpenBao HA Raft cluster with scheduled snapshots to Ceph RGW (`s3://openbao-backups/`), restore automation, and dynamic PostgreSQL credentials via ESO `VaultDynamicSecret`.
  - Strimzi Kafka KRaft cluster with mTLS client auth, least-privilege `KafkaUser` ACLs, `visits.dead-letter` DLQ, and hourly S3 event archiving (`s3://kafka-archive/`).
- **Phase 3 (Security, Governance & SRE Observability)**: Cilium 2-tier East-West network policies, 3-tier Pod Security Standards + Kyverno `Enforce` mode, distributed Loki on Ceph S3, Grafana platform dashboards, and `PrometheusRule` multi-burn-rate SLO/infra alerts.
- **Phase 4 (Business Continuity & Disaster Recovery)**: Rook-Ceph CSI `VolumeSnapshotClass` + clone drill, automated RKE2 etcd snapshots, CNPG PITR restore drill, and Velero v1.16 cluster DR with CSI snapshots.
- **Platform Migrations**: RKE2 runtime migration (Phase 5) and Cilium Gateway API edge migration (Phase 6) are implemented.

## Roadmap Status

- All Phase 1 through Phase 4 backlog tasks in `docs/roadmap.md` are complete. See `docs/roadmap.md` for full implementation details and acceptance criteria.

## Start Here

- `kubernetes/README.md`
- `infra/README.md`
- `ansible/README.md`
- `apps/visit-demo/README.md`

## Key Docs

- `docs/deployment-pipeline-runbook.md`
- `docs/gateway-runbook.md`
- `docs/github-actions-runbook.md`
- `docs/ansible-ci-runbook.md`
- `docs/phase1-infra-runbook.md`
- `docs/roadmap.md`
- `docs/visit-demo-runbook.md`
- `docs/openbao-runbook.md`
- `docs/ceph-runbook.md`
- `docs/kafka-runbook.md`
- `docs/postgres-runbook.md`
- `docs/observability-runbook.md`
- `docs/kyverno-runbook.md`
- `docs/velero-runbook.md`
- `docs/scheduling-runbook.md`

## Conventions

- Terraform/OpenTofu manages cloud resources only.
- Ansible manages host setup and cluster bootstrap only.
- Flux manages all long-lived Kubernetes resources.
- Persistent changes should be committed to Git.
