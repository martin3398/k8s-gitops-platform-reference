# Phase 1 Infrastructure Runbook

This runbook describes the current OpenTofu-based infrastructure workflow for Phase 1.

## Scope

- Provisions AWS infrastructure only.
- Kubernetes bootstrap is handled in `ansible/` and documented in `ansible/README.md`.

## What Gets Created

- 1 VPC
- 1 public subnet for NAT
- 3 private subnets for nodes
- 1 Internet Gateway
- 1 NAT Gateway + Elastic IP
- 2 security groups (control plane, workers)
- IAM role + instance profile for EC2 nodes (SSM access)
- 3 control-plane EC2 instances and 3 worker EC2 instances
- Optional: internet-facing Kubernetes API NLB on `:6443` when `enable_public_k8s_api=true`
- Optional: internet-facing gateway NLB on `:80` forwarding to worker listener on `:30080` when `enable_public_ingress=true`
- HTTPS/certificate management is out of scope for this AWS lab phase

## Files

- `infra/providers.tf`: provider and backend declarations
- `infra/variables.tf`: input variables
- `infra/locals.tf`: naming, tags, node maps
- `infra/network.tf`: VPC/subnets/routes/NAT
- `infra/security.tf`: security groups and ingress rules
- `infra/load_balancer.tf`: optional legacy public Kubernetes API and gateway NLB resources
- `infra/iam.tf`: role/profile for nodes
- `infra/compute.tf`: EC2 fleet
- `infra/outputs.tf`: handoff outputs (`ansible_inventory`)

## Prerequisites

- OpenTofu installed locally
- AWS credentials configured (for example via `AWS_PROFILE`)
- S3 backend bucket + DynamoDB lock table created

## Local Workflow

1. Prepare variable files:
   - `cp infra/terraform.tfvars.example infra/terraform.tfvars`
   - `cp infra/backend.hcl.example infra/backend.hcl`
2. Update values:
    - `infra/terraform.tfvars`: `allowed_admin_cidrs`, optional instance sizes, optional ingress exposure settings
    - `infra/backend.hcl`: real state bucket name and `key` path (default is `k8s-gitops-platform-reference/dev/infra.tfstate`)
3. Run OpenTofu:
   - `cd infra`
   - `tofu init -migrate-state -backend-config=backend.hcl` (first remote-state migration only)
   - `tofu init -backend-config=backend.hcl`
   - `tofu fmt -recursive`
   - `tofu validate`
   - `tofu plan -out phase1-infra.tfplan`
   - `tofu apply "phase1-infra.tfplan"`

Task-based equivalents from the repository root:

```bash
task tofu:plan
task tofu:apply
```

To provision infrastructure and continue through Kubernetes bootstrap without installing Flux:

```bash
task pipeline:init_cluster
```

## Verification

- `tofu output`
- `tofu output -json ansible_inventory`
- `tofu output kubernetes_api_endpoint`
- `tofu output kubernetes_api_internal_endpoint`
- `tofu output ingress_public_endpoint`
- `tofu plan` should be no-op after reconciliation

If public API is enabled:

- ensure `kubernetes_api_endpoint` resolves to NLB DNS
- ensure your current public IP is present in `allowed_admin_cidrs`
- verify `nc -vz <nlb-dns-name> 6443` from your workstation

If public gateway is enabled:

- ensure `ingress_public_endpoint` resolves to NLB DNS
- verify `nc -vz <ingress-nlb-dns-name> 80` from your workstation

## Destroy

- `tofu plan -destroy -out destroy.tfplan`
- `tofu apply "destroy.tfplan"`

## Known SG Rule Migration Note

When transitioning security group rule modeling, AWS may already contain equivalent rules and OpenTofu may fail with `InvalidPermission.Duplicate` for self-referencing rules.

Preferred resolution is importing those existing rule IDs into state instead of recreating all infrastructure.

## Exit Criteria (Phase 1 Infra Step)

- VPC and subnets are in place.
- NAT egress works for private node subnets.
- 3 control-plane and 3 worker instances exist.
- State is remote (S3) and locking is active (DynamoDB).
- Outputs provide clean handoff data for Ansible bootstrap.

## Current Completion Status

- [x] Infra provisioning workflow implemented
- [x] Remote state + locking implemented
- [x] CI plan/apply/destroy flow implemented
- [x] Handoff output (`ansible_inventory`) implemented

---

## RKE2 etcd Automated Snapshots & Recovery (`TASK-P4-02`)

RKE2 control-plane nodes are configured via `/etc/rancher/rke2/config.yaml` (managed by `ansible/roles/rke2_control_plane/tasks/main.yml` and `ansible/roles/cluster_join/tasks/main.yml`) to create compressed hourly etcd snapshots locally on every control-plane node:

- `etcd-snapshot-schedule-cron: "0 * * * *"` (hourly)
- `etcd-snapshot-retention: 24` (retains last 24 hourly snapshots per node)
- `etcd-snapshot-compress: true` (stored under `/var/lib/rancher/rke2/server/db/snapshots/`)

### Roll Out Snapshot Config to an Existing Cluster

To apply or update etcd snapshot settings on a running cluster with a rolling `serial: 1` `rke2-server` restart across all control-plane nodes, and then verify configuration plus a non-destructive snapshot save/ls/delete drill:

```bash
task ansible:etcd_snapshots
task pipeline:verify
```

### Operational Commands (on a Control-Plane Node)

```bash
# List available local snapshots:
/usr/local/bin/rke2 etcd-snapshot ls

# Trigger an ad-hoc manual snapshot:
/usr/local/bin/rke2 etcd-snapshot save --name pre-maintenance

# Delete a specific snapshot:
/usr/local/bin/rke2 etcd-snapshot delete <snapshot-filename>
```

### Emergency Cluster Restore Procedure

1. Stop `rke2-server` on all 3 control-plane nodes (`systemctl stop rke2-server`).
2. On the primary recovery control-plane node (`control_plane[0]`), restore from the chosen snapshot:
   ```bash
   rke2 server --cluster-reset --cluster-reset-restore-path=/var/lib/rancher/rke2/server/db/snapshots/<snapshot-filename>
   ```
3. Start `rke2-server` on the restored node (`systemctl start rke2-server`) and verify `/readyz` returns `ok`.
4. On the remaining control-plane nodes (`control_plane[1:]`), move/remove stale `/var/lib/rancher/rke2/server/db/` state and start `rke2-server` so they rejoin the reset etcd cluster cleanly.
