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
DRILL_NS="ceph-snapshot-drill-${DRILL_ID}"
CREATED_NS=0

cleanup() {
  if [[ "$CREATED_NS" -eq 1 ]]; then
    echo "Cleaning up ephemeral drill namespace ${DRILL_NS}..."
    kctl -n "$DRILL_NS" delete pod/snapshot-reader pod/snapshot-writer --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
    kctl -n "$DRILL_NS" delete pvc/cloned-pvc --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
    kctl -n "$DRILL_NS" delete volumesnapshot/source-snap --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
    kctl -n "$DRILL_NS" delete pvc/source-pvc --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
    kctl delete namespace "$DRILL_NS" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

echo "1/6 Verifying CSI VolumeSnapshot CRDs and VolumeSnapshotClass/ceph-block-snapshot..."
for crd in \
  volumesnapshotclasses.snapshot.storage.k8s.io \
  volumesnapshots.snapshot.storage.k8s.io \
  volumesnapshotcontents.snapshot.storage.k8s.io; do
  kctl get crd "$crd" >/dev/null
done

driver="$(kctl get volumesnapshotclass ceph-block-snapshot -o jsonpath='{.driver}')"
deletion_policy="$(kctl get volumesnapshotclass ceph-block-snapshot -o jsonpath='{.deletionPolicy}')"
if [[ "$driver" != "rook-ceph.rbd.csi.ceph.com" ]]; then
  echo "ERROR: Unexpected VolumeSnapshotClass driver '${driver}'" >&2
  exit 1
fi
if [[ "$deletion_policy" != "Delete" ]]; then
  echo "ERROR: Unexpected VolumeSnapshotClass deletionPolicy '${deletion_policy}'" >&2
  exit 1
fi

echo "2/6 Verifying RKE2 snapshot-controller and Rook csi-snapshotter sidecar readiness..."
if ! kctl -n kube-system get pods -o json | jq -e '
  [.items[]
    | select(.metadata.name | test("snapshot-controller"))
    | select((.status.conditions // []) | any(.type == "Ready" and .status == "True"))]
  | length >= 1
' >/dev/null; then
  echo "ERROR: No Ready snapshot-controller pod found in kube-system" >&2
  exit 1
fi

if ! kctl -n rook-ceph get pods -l app=rook-ceph.rbd.csi.ceph.com-ctrlplugin -o json | jq -e '
  [.items[]
    | select((.status.containerStatuses // []) | any(.name == "csi-snapshotter" and .ready == true))]
  | length >= 1
' >/dev/null; then
  echo "ERROR: Rook CSI RBD ctrlplugin pod with Ready csi-snapshotter container not found in rook-ceph" >&2
  exit 1
fi

echo "3/6 Provisioning ephemeral namespace ${DRILL_NS}, source PVC, and writing test payload..."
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
CREATED_NS=1

cat <<EOF | kctl -n "$DRILL_NS" apply -f - >/dev/null
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: source-pvc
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
  name: snapshot-writer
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
          printf "ceph-csi-snapshot-drill-%s\n" "${DRILL_ID}" > /data/payload.txt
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
        claimName: source-pvc
EOF

kctl -n "$DRILL_NS" wait pod/snapshot-writer --for=jsonpath='{.status.phase}'=Succeeded --timeout=180s >/dev/null
expected_sha="$(kctl -n "$DRILL_NS" logs pod/snapshot-writer | tr -d '\r\n')"
if [[ -z "$expected_sha" ]]; then
  echo "ERROR: Writer pod produced empty SHA-256 checksum" >&2
  exit 1
fi
kctl -n "$DRILL_NS" delete pod/snapshot-writer --wait=true --timeout=60s >/dev/null

echo "4/6 Creating VolumeSnapshot/source-snap (expected sha256=${expected_sha})..."
cat <<EOF | kctl -n "$DRILL_NS" apply -f - >/dev/null
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: source-snap
spec:
  volumeSnapshotClassName: ceph-block-snapshot
  source:
    persistentVolumeClaimName: source-pvc
EOF

kctl -n "$DRILL_NS" wait volumesnapshot/source-snap --for=jsonpath='{.status.readyToUse}'=true --timeout=120s >/dev/null

echo "5/6 Restoring cloned PVC from VolumeSnapshot/source-snap and verifying checksum..."
cat <<EOF | kctl -n "$DRILL_NS" apply -f - >/dev/null
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: cloned-pvc
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: ceph-block
  dataSource:
    name: source-snap
    kind: VolumeSnapshot
    apiGroup: snapshot.storage.k8s.io
  resources:
    requests:
      storage: 1Gi
---
apiVersion: v1
kind: Pod
metadata:
  name: snapshot-reader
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
    - name: reader
      image: busybox:1.36
      command:
        - sh
        - -c
        - |
          set -eu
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
        claimName: cloned-pvc
EOF

kctl -n "$DRILL_NS" wait pod/snapshot-reader --for=jsonpath='{.status.phase}'=Succeeded --timeout=180s >/dev/null
actual_sha="$(kctl -n "$DRILL_NS" logs pod/snapshot-reader | tr -d '\r\n')"

echo "6/6 Comparing source vs cloned payload checksums..."
if [[ "$expected_sha" != "$actual_sha" ]]; then
  echo "ERROR: Checksum mismatch! expected=${expected_sha}, actual=${actual_sha}" >&2
  exit 1
fi

echo "PASS: Rook-Ceph CSI VolumeSnapshot and clone restore verified (sha256=${actual_sha})"
