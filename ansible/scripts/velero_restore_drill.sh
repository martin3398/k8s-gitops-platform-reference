#!/usr/bin/env bash
set -euo pipefail

KUBECTL_BIN="kubectl"
KUBECONFIG_PATH="${KUBECONFIG:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --kubectl)
      KUBECTL_BIN="$2"
      shift 2
      ;;
    --kubeconfig)
      KUBECONFIG_PATH="$2"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

kctl() {
  if [[ -n "$KUBECONFIG_PATH" ]]; then
    "$KUBECTL_BIN" --kubeconfig "$KUBECONFIG_PATH" "$@"
  else
    "$KUBECTL_BIN" "$@"
  fi
}

DRILL_ID="$(date +%s)-$$"
DRILL_NS="velero-drill-src-${DRILL_ID}"
RESTORE_NS="velero-drill-restored-${DRILL_ID}"
BACKUP_NAME="velero-drill-${DRILL_ID}"
RESTORE_NAME="velero-drill-restore-${DRILL_ID}"
DELETE_REQ_NAME="velero-drill-del-${DRILL_ID}"
CREATED_BACKUP=0
CREATED_RESTORE=0
CREATED_SRC_NS=0
CREATED_DST_NS=0

cleanup() {
  echo "Cleaning up Velero restore drill resources..."
  if [[ "$CREATED_RESTORE" -eq 1 ]]; then
    kctl -n velero delete restores.velero.io "$RESTORE_NAME" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
  fi
  if [[ "$CREATED_BACKUP" -eq 1 ]]; then
    cat <<EOF | kctl -n velero apply -f - >/dev/null 2>&1 || true
apiVersion: velero.io/v1
kind: DeleteBackupRequest
metadata:
  name: ${DELETE_REQ_NAME}
spec:
  backupName: ${BACKUP_NAME}
EOF
    for _ in $(seq 1 24); do
      if ! kctl -n velero get backups.velero.io "$BACKUP_NAME" >/dev/null 2>&1; then
        break
      fi
      sleep 5
    done
    kctl -n velero delete deletebackuprequests.velero.io "$DELETE_REQ_NAME" --ignore-not-found >/dev/null 2>&1 || true
    kctl -n velero delete backups.velero.io "$BACKUP_NAME" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
  fi
  if [[ "$CREATED_DST_NS" -eq 1 ]]; then
    kctl delete namespace "$RESTORE_NS" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
  fi
  if [[ "$CREATED_SRC_NS" -eq 1 ]]; then
    kctl delete namespace "$DRILL_NS" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

echo "1/7 Verifying Velero CRDs, pods, BackupStorageLocation/default, and Schedule/platform-daily..."
for crd in \
  backupstoragelocations.velero.io \
  backups.velero.io \
  restores.velero.io \
  schedules.velero.io \
  deletebackuprequests.velero.io; do
  kctl get crd "$crd" >/dev/null
done

velero_deploy="$(kctl -n velero get deployments -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
if [[ -z "$velero_deploy" ]]; then
  echo "ERROR: No Velero server Deployment found in namespace velero" >&2
  exit 1
fi
kctl -n velero rollout status "deployment/${velero_deploy}" --timeout=5m >/dev/null
kctl -n velero rollout status daemonset/node-agent --timeout=5m >/dev/null

bsl_phase=""
for _ in $(seq 1 24); do
  bsl_phase="$(kctl -n velero get backupstoragelocations.velero.io default -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  if [[ "$bsl_phase" == "Available" ]]; then
    break
  fi
  sleep 5
done
if [[ "$bsl_phase" != "Available" ]]; then
  echo "ERROR: Velero BackupStorageLocation/default is '${bsl_phase:-unknown}', expected 'Available'" >&2
  kctl -n velero describe backupstoragelocations.velero.io default >&2 || true
  exit 1
fi

kctl -n velero get schedules.velero.io platform-daily >/dev/null

echo "2/7 Provisioning ephemeral stateful namespace ${DRILL_NS} and writing checksummed payload..."
cat <<EOF | kctl apply -f - >/dev/null
apiVersion: v1
kind: Namespace
metadata:
  name: ${DRILL_NS}
  labels:
    pod-security.kubernetes.io/enforce: baseline
    pod-security.kubernetes.io/enforce-version: v1.30
    pod-security.kubernetes.io/warn: baseline
    pod-security.kubernetes.io/warn-version: v1.30
EOF
CREATED_SRC_NS=1

cat <<EOF | kctl -n "$DRILL_NS" apply -f - >/dev/null
apiVersion: v1
kind: ConfigMap
metadata:
  name: drill-config
data:
  marker: velero-drill-${DRILL_ID}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: drill-pvc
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
  name: drill-writer
spec:
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 1000
    fsGroup: 1000
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: writer
      image: busybox:1.36
      command:
        - sh
        - -c
        - |
          set -eu
          printf "velero-csi-backup-drill-%s\n" "${DRILL_ID}" > /data/payload.txt
          sync
          sha256sum /data/payload.txt | cut -d" " -f1
      resources:
        requests:
          cpu: 10m
          memory: 32Mi
        limits:
          cpu: 100m
          memory: 64Mi
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop:
            - ALL
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: drill-pvc
EOF

kctl -n "$DRILL_NS" wait pod/drill-writer --for=jsonpath='{.status.phase}'=Succeeded --timeout=180s >/dev/null
expected_sha="$(kctl -n "$DRILL_NS" logs pod/drill-writer | tr -d '\r\n')"
if [[ -z "$expected_sha" ]]; then
  echo "ERROR: Writer pod produced empty SHA-256 checksum" >&2
  exit 1
fi
kctl -n "$DRILL_NS" delete pod/drill-writer --wait=true --timeout=60s >/dev/null

echo "3/7 Starting pod with Velero pre/post backup hook annotations..."
cat <<EOF | kctl -n "$DRILL_NS" apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: drill-app
  annotations:
    pre.hook.backup.velero.io/container: app
    pre.hook.backup.velero.io/command: '["/bin/sh", "-c", "printf hook-ok > /data/hook.txt && sync"]'
    post.hook.backup.velero.io/container: app
    post.hook.backup.velero.io/command: '["/bin/sh", "-c", "echo velero-hook-done"]'
spec:
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 1000
    fsGroup: 1000
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox:1.36
      command:
        - sh
        - -c
        - "trap 'exit 0' TERM; while true; do sleep 1; done"
      resources:
        requests:
          cpu: 10m
          memory: 32Mi
        limits:
          cpu: 100m
          memory: 64Mi
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop:
            - ALL
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: drill-pvc
EOF

kctl -n "$DRILL_NS" wait pod/drill-app --for=condition=Ready --timeout=180s >/dev/null

echo "4/7 Creating Velero Backup/${BACKUP_NAME} (CSI VolumeSnapshots + pre/post hooks)..."
cat <<EOF | kctl -n velero apply -f - >/dev/null
apiVersion: velero.io/v1
kind: Backup
metadata:
  name: ${BACKUP_NAME}
spec:
  includedNamespaces:
    - ${DRILL_NS}
  snapshotVolumes: true
  csiSnapshotTimeout: 5m
  storageLocation: default
  ttl: 1h0m0s
EOF
CREATED_BACKUP=1

backup_phase=""
for _ in $(seq 1 60); do
  backup_phase="$(kctl -n velero get backups.velero.io "$BACKUP_NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  case "$backup_phase" in
    Completed)
      break
      ;;
    Failed|PartiallyFailed|FailedValidation)
      echo "ERROR: Velero Backup/${BACKUP_NAME} entered phase '${backup_phase}'" >&2
      kctl -n velero describe backups.velero.io "$BACKUP_NAME" >&2 || true
      exit 1
      ;;
  esac
  sleep 5
done
if [[ "$backup_phase" != "Completed" ]]; then
  echo "ERROR: Timed out waiting for Velero Backup/${BACKUP_NAME} (last phase: ${backup_phase})" >&2
  kctl -n velero describe backups.velero.io "$BACKUP_NAME" >&2 || true
  exit 1
fi

# Velero's backup-finalizer removes the temporary namespaced VolumeSnapshot CR once captured;
# verify CSI snapshot completion via Backup.status counters.
csi_completed="$(kctl -n velero get backups.velero.io "$BACKUP_NAME" -o json | jq -r '
  if ((.status.csiVolumeSnapshotsCompleted // 0) >= 1) then .status.csiVolumeSnapshotsCompleted
  elif ((.status.backupItemOperationsCompleted // 0) >= 1) then .status.backupItemOperationsCompleted
  else 0
  end
')"
if [[ "$csi_completed" -lt 1 ]]; then
  echo "ERROR: Expected Velero Backup/${BACKUP_NAME} to complete CSI snapshot operations, got status:" >&2
  kctl -n velero get backups.velero.io "$BACKUP_NAME" -o yaml >&2 || true
  exit 1
fi

echo "5/7 Pre-creating PSS-labelled target namespace ${RESTORE_NS} and restoring backup..."
cat <<EOF | kctl apply -f - >/dev/null
apiVersion: v1
kind: Namespace
metadata:
  name: ${RESTORE_NS}
  labels:
    pod-security.kubernetes.io/enforce: baseline
    pod-security.kubernetes.io/enforce-version: v1.30
    pod-security.kubernetes.io/warn: baseline
    pod-security.kubernetes.io/warn-version: v1.30
EOF
CREATED_DST_NS=1

cat <<EOF | kctl -n velero apply -f - >/dev/null
apiVersion: velero.io/v1
kind: Restore
metadata:
  name: ${RESTORE_NAME}
spec:
  backupName: ${BACKUP_NAME}
  includedNamespaces:
    - ${DRILL_NS}
  namespaceMapping:
    ${DRILL_NS}: ${RESTORE_NS}
  restorePVs: true
EOF
CREATED_RESTORE=1

restore_phase=""
for _ in $(seq 1 60); do
  restore_phase="$(kctl -n velero get restores.velero.io "$RESTORE_NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  case "$restore_phase" in
    Completed)
      break
      ;;
    Failed|PartiallyFailed|FailedValidation)
      echo "ERROR: Velero Restore/${RESTORE_NAME} entered phase '${restore_phase}'" >&2
      kctl -n velero describe restores.velero.io "$RESTORE_NAME" >&2 || true
      exit 1
      ;;
  esac
  sleep 5
done
if [[ "$restore_phase" != "Completed" ]]; then
  echo "ERROR: Timed out waiting for Velero Restore/${RESTORE_NAME} (last phase: ${restore_phase})" >&2
  kctl -n velero describe restores.velero.io "$RESTORE_NAME" >&2 || true
  exit 1
fi

echo "6/7 Validating restored ConfigMap, PVC, CSI snapshot checksum, and pre-hook artifact..."
restored_marker="$(kctl -n "$RESTORE_NS" get configmap drill-config -o jsonpath='{.data.marker}')"
if [[ "$restored_marker" != "velero-drill-${DRILL_ID}" ]]; then
  echo "ERROR: Restored ConfigMap marker mismatch: '${restored_marker}'" >&2
  exit 1
fi

kctl -n "$RESTORE_NS" wait pod/drill-app --for=condition=Ready --timeout=180s >/dev/null

actual_sha="$(kctl -n "$RESTORE_NS" exec pod/drill-app -- sha256sum /data/payload.txt | cut -d' ' -f1 | tr -d '\r\n')"
if [[ "$expected_sha" != "$actual_sha" ]]; then
  echo "ERROR: Restored PVC checksum mismatch! expected=${expected_sha}, actual=${actual_sha}" >&2
  exit 1
fi

hook_marker="$(kctl -n "$RESTORE_NS" exec pod/drill-app -- cat /data/hook.txt | tr -d '\r\n')"
if [[ "$hook_marker" != "hook-ok" ]]; then
  echo "ERROR: Expected Velero pre-hook marker 'hook-ok', got '${hook_marker}'" >&2
  exit 1
fi

echo "7/7 PASS: Velero BSL, CSI VolumeSnapshot, pre-hook, and namespace restore verified (sha256=${actual_sha})"
