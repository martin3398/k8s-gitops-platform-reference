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

POD_NAME="loki-lifecycle-check-$(date +%s)-$$"
CREATED_POD=0

cleanup() {
  if [[ "$CREATED_POD" -eq 1 ]]; then
    kctl -n rook-ceph delete pod/"$POD_NAME" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

echo "1/3 Verifying Job/loki-bootstrap-buckets completion in rook-ceph..."
kctl -n rook-ceph wait job/loki-bootstrap-buckets --for=condition=Complete --timeout=180s >/dev/null

echo "2/3 Checking Ceph RGW lifecycle queue (radosgw-admin --rgw-zone=ceph-objectstore lc list)..."
lc_list_json="$(kctl -n rook-ceph exec deploy/rook-ceph-tools -- radosgw-admin --rgw-zone=ceph-objectstore lc list)"
if ! printf '%s' "$lc_list_json" | jq -e 'any(.[]; (.bucket // "") | contains("loki-chunks"))' >/dev/null; then
  echo "ERROR: loki-chunks not registered in RGW lifecycle list: ${lc_list_json}" >&2
  exit 1
fi

echo "3/3 Verifying S3 GetBucketLifecycleConfiguration on loki-chunks via aws s3api..."
cat <<EOF | kctl -n rook-ceph apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: ${POD_NAME}
spec:
  restartPolicy: Never
  containers:
    - name: awscli
      image: public.ecr.aws/aws-cli/aws-cli:2.17.53
      resources:
        requests:
          cpu: 10m
          memory: 64Mi
        limits:
          cpu: 200m
          memory: 256Mi
      env:
        - name: AWS_DEFAULT_REGION
          value: us-east-1
        - name: AWS_EC2_METADATA_DISABLED
          value: "true"
        - name: AWS_ENDPOINT_URL
          value: http://rook-ceph-rgw-ceph-objectstore.rook-ceph.svc:80
        - name: AWS_ACCESS_KEY_ID
          valueFrom:
            secretKeyRef:
              name: loki-s3-credentials
              key: AWS_ACCESS_KEY_ID
        - name: AWS_SECRET_ACCESS_KEY
          valueFrom:
            secretKeyRef:
              name: loki-s3-credentials
              key: AWS_SECRET_ACCESS_KEY
      command:
        - /bin/sh
        - -ec
        - |
          aws --endpoint-url "\$AWS_ENDPOINT_URL" s3api get-bucket-lifecycle-configuration --bucket loki-chunks
EOF
CREATED_POD=1

for _ in $(seq 1 60); do
  phase="$(kctl -n rook-ceph get pod/"$POD_NAME" -o jsonpath='{.status.phase}')"
  if [[ "$phase" == "Succeeded" ]]; then
    break
  fi
  if [[ "$phase" == "Failed" ]]; then
    echo "ERROR: Lifecycle verification pod failed:" >&2
    kctl -n rook-ceph logs pod/"$POD_NAME" >&2 || true
    exit 1
  fi
  sleep 2
done

phase="$(kctl -n rook-ceph get pod/"$POD_NAME" -o jsonpath='{.status.phase}')"
if [[ "$phase" != "Succeeded" ]]; then
  echo "ERROR: Timed out waiting for ${POD_NAME} (phase=${phase})" >&2
  kctl -n rook-ceph logs pod/"$POD_NAME" >&2 || true
  exit 1
fi

lc_json="$(kctl -n rook-ceph logs pod/"$POD_NAME")"
if ! printf '%s' "$lc_json" | jq -e '
  .Rules
  | any(
      .ID == "expire-loki-chunks-14d"
      and .Status == "Enabled"
      and .Expiration.Days == 14
      and .AbortIncompleteMultipartUpload.DaysAfterInitiation == 1
    )
' >/dev/null; then
  echo "ERROR: Unexpected lifecycle configuration on loki-chunks:" >&2
  printf '%s\n' "$lc_json" >&2
  exit 1
fi

echo "PASS: Loki S3 bucket lifecycle policy verified on loki-chunks (expire-loki-chunks-14d: 14d expiration, 1d multipart abort)"
