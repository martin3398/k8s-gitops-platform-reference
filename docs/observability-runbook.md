# Observability Runbook (Monitoring + Logging, Dev)

This runbook covers the observability stack deployed by Flux.

## Components

- kube-prometheus-stack: `kubernetes/infrastructure/base/observability/helmrelease-kube-prometheus-stack.yaml`
- Loki: `kubernetes/infrastructure/base/observability/helmrelease-loki.yaml`
- Promtail: `kubernetes/infrastructure/base/observability/helmrelease-promtail.yaml`
- Loki bootstrap: `kubernetes/infrastructure/base/observability/loki-bootstrap/`
- Prometheus Adapter: `kubernetes/infrastructure/base/observability/prometheus-adapter/`
- Kafka exporter: `kubernetes/infrastructure/base/observability/prometheus-kafka-exporter/`
- Gateway HTTPRoutes: configured in `helmrelease-kube-prometheus-stack.yaml`
- Dashboards (`monitoring` namespace, auto-discovered via `grafana_dashboard: "1"` label):
  - `dashboard-gitops-flux.yaml`: Flux GitOps Reconciliation Overview (UID: `flux-overview`)
  - `dashboard-visit-processing-overview.yaml`: Visit Processing Workload & HPA Overview (UID: `visit-processing-overview`)
  - `dashboards/ceph-overview.yaml`: Ceph Storage & OSD Health Overview (UID: `ceph-cluster-overview`)
  - `dashboards/postgres-overview.yaml`: CloudNativePG Cluster Performance & Replication Lag (UID: `postgres-cluster-overview`)
  - `dashboards/kafka-overview.yaml`: Strimzi Kafka Brokers, Topics & Consumer Group Lag (UID: `kafka-cluster-overview`)
  - `dashboards/gateway-overview.yaml`: Cilium Gateway API Traffic, Latency & HTTP Error Rates (UID: `gateway-api-overview`)
- Alerting Rules (`monitoring` namespace, reconciled via Flux `infrastructure-observability-alerts` after `infrastructure-observability` CRDs):
  - `kubernetes/infrastructure/base/observability/alerts/rules-platform.yaml`: `PrometheusRule/platform-sre-alerts` (discovered via `release: monitoring-kube-prometheus-stack`)

## Current Baseline

- Monitoring namespace: `monitoring`
- Grafana exposes browser access through `http://grafana.gitops.local`
- Prometheus exposes browser access through `http://prometheus.gitops.local`
- Loki runs in distributed mode on Ceph-backed S3 object storage, with Loki S3 credentials sourced from OpenBao and bootstrapped through `loki-bootstrap/`
- Promtail provides cluster log aggregation
- Prometheus Adapter exports custom metrics for workload scaling and dashboards
- Cilium Gateway API access logs are available through Hubble Relay; application and platform logs still flow to Loki and Grafana

## Platform Dashboards Inventory

All dashboards are provisioned as Kubernetes ConfigMaps labeled `grafana_dashboard: "1"` in the `monitoring` namespace. The `kube-prometheus-stack` Grafana sidecar automatically detects, imports, and maintains them:

| Dashboard Title | UID | Target Subsystem | Key Monitored Metrics |
| :--- | :--- | :--- | :--- |
| **Flux GitOps Overview** | `flux-overview` | Flux v2 Controllers | Ready reconciliations, failure counts, reconciliation duration p95 |
| **Visit Processing Overview** | `visit-processing-overview` | Visit Processor Workload | Pod replica counts, HPA target vs actual, consumer lag per pod |
| **Ceph Storage & OSD Overview** | `ceph-cluster-overview` | Rook-Ceph Storage Cluster | Cluster health status, OSD up/in count, MON quorum, raw capacity %, pool IOPS/throughput, PG clean/active states, OSD commit/apply latency |
| **PostgreSQL CloudNativePG Overview** | `postgres-cluster-overview` | CloudNativePG Database Cluster | Primary / standby status, replication lag by pod, DB size, TPS (commits/rollbacks), connections vs limit, CRUD throughput, cache hit ratio, WAL archiving activity |
| **Strimzi Kafka Cluster & Topics Overview** | `kafka-cluster-overview` | Strimzi Kafka & Exporter | Active broker count, consumer lag by topic/group, DLQ total message count (`visits.dead-letter`), production rate, partition offset ranges, ISR replica health |
| **Cilium Gateway API Overview** | `gateway-api-overview` | Cilium Gateway API / Envoy | Gateway readiness, HTTP request throughput, 5xx error rate, upstream target distribution, p50/p90/p99 request duration, ingress/egress network bandwidth, active connections |

## Validation

Use a workstation with cluster access.

```bash
kubectl -n flux-system get kustomizations,helmreleases
kubectl -n monitoring get pods
kubectl -n monitoring get svc
kubectl -n monitoring get configmaps -l grafana_dashboard=1
kubectl -n monitoring get prometheusrules -l release=monitoring-kube-prometheus-stack
task ingress:hosts_entries
task pipeline:verify
```

## Alerting & SRE Burn-Rate Runbook

`PrometheusRule/platform-sre-alerts` in `monitoring` provides multi-window multi-burn-rate SLO alerts and infrastructure health alerts, each carrying `dashboard_url` and `runbook_url` annotations for one-click triage.

### Cilium Gateway API Availability SLO (`99.9%` / 30d Error Budget = `0.001`)

Recording rules (`gateway:http_requests_5xx:ratio_rate{5m,30m,1h,6h}`) track the 5xx error ratio across Envoy downstream/upstream metrics:

| Alert | Burn Rate | Windows | `for` | Severity | Dashboard |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `GatewayErrorBudgetBurnFast` | 14.4x (`>1.44%`) | `1h` & `5m` | `2m` | `critical` | `gateway-api-overview` |
| `GatewayErrorBudgetBurnMedium` | 6x (`>0.6%`) | `6h` & `30m` | `5m` | `critical` | `gateway-api-overview` |
| `GatewayErrorBudgetBurnSlow` | 3x (`>0.3%`) | `6h` & `30m` | `15m` | `warning` | `gateway-api-overview` |
| `GatewayDown` | Ready pods `== 0` | instant | `2m` | `critical` | `gateway-api-overview` |

### Infrastructure Alert Groups & Triage

| Group | Alerts | Primary Triage Steps |
| :--- | :--- | :--- |
| `ceph.storage.alerts` | `CephClusterHealthError`, `CephClusterHealthWarning`, `CephOSDDown`, `CephMonQuorumDegraded`, `CephPGsDegradedOrUndersized`, `CephClusterCapacityWarning` (>80%), `CephClusterCapacityCritical` (>90%) | Open `http://grafana.gitops.local/d/ceph-cluster-overview` and inspect `ceph status` / `ceph osd tree` via the Rook toolbox (see `docs/ceph-runbook.md`). |
| `postgres.database.alerts` | `PostgresNoPrimary`, `PostgresPrimaryFailover`, `PostgresStandbyDegraded`, `PostgresReplicationLagWarning` (>30s), `PostgresReplicationLagCritical` (>60s), `PostgresWALArchivingFailing` | Open `http://grafana.gitops.local/d/postgres-cluster-overview`, run `kubectl -n data-postgres cnpg status postgres`, and verify Ceph RGW WAL upload connectivity (see `docs/postgres-runbook.md`). |
| `kafka.streaming.alerts` | `KafkaBrokersOffline`, `KafkaPartitionISRLow`, `KafkaConsumerGroupLagWarning` (>1000), `KafkaConsumerGroupLagCritical` (>5000), `KafkaDeadLetterQueueGrowth` | Open `http://grafana.gitops.local/d/kafka-cluster-overview`, check `visit-processor` HPA/logs in `visit-processing`, and inspect `visits.dead-letter` forensic envelopes (see `docs/kafka-runbook.md`). |

## Troubleshooting

- If Grafana or Prometheus is unreachable, confirm the gateway stage is Ready and the local host entries point at the current gateway service address.
- If metrics are missing, confirm `kube-prometheus-stack` and `prometheus-adapter` are both Ready.
- If dashboards do not appear in Grafana, verify the ConfigMap has `grafana_dashboard: "1"` in namespace `monitoring` and check Grafana sidecar logs: `kubectl -n monitoring logs -l app.kubernetes.io/name=grafana -c grafana-sc-dashboard`.
- If application logs are missing, confirm Promtail is running on all nodes, Loki has healthy pods, and the Loki bootstrap resources have created the RGW user and buckets.
- If gateway request visibility is missing, confirm the Cilium gateway pods are healthy and query Hubble Relay for HTTP flows.

## Completed Milestones

- **Platform Dashboard Expansion (`TASK-P3-03`)**: Added auto-discovered Grafana dashboards covering Rook-Ceph storage, CloudNativePG database clusters, Strimzi Kafka topics and consumer groups, and Cilium Gateway API edge traffic.
- **Platform SRE Multi-Burn-Rate Alerting Rules (`TASK-P3-04`)**: Deployed `PrometheusRule/platform-sre-alerts` via Flux `infrastructure-observability-alerts` (`dependsOn: [infrastructure-observability]`) with 99.9% Gateway API multi-window multi-burn-rate SLO alerts, Rook-Ceph/CloudNativePG/Strimzi Kafka alerts, Grafana dashboard triage links, and Prometheus `/api/v1/rules` verification in `ansible/playbooks/verify.yml`.
