#!/bin/bash
# Prove that the newest Longhorn backups can be restored.
#
# For every target in $TARGETS_FILE: find the volume's newest completed
# backup, restore it from S3 into a scratch Longhorn volume, mount that
# volume in a checker pod and make sure the expected files are there. The
# scratch volume is deleted afterwards; the live volume is never touched.
#
# Exits non-zero when any target fails, which fails the Job and raises the
# usual KubeJobFailed alert.
set -euo pipefail

NAMESPACE=longhorn-system
LABEL=homelab.teevik.dev/restore-test
MAX_BACKUP_AGE_HOURS=${MAX_BACKUP_AGE_HOURS:-36}
RESTORE_TIMEOUT=${RESTORE_TIMEOUT:-14400}
CHECK_TIMEOUT=${CHECK_TIMEOUT:-1800}

log() { echo "$(date -u +%H:%M:%S) $*"; }

# Removes everything a run creates, including what a crashed run left.
cleanup() {
  kubectl -n "$NAMESPACE" delete pod -l "$LABEL" --ignore-not-found --wait=true --timeout=5m >/dev/null || true
  kubectl -n "$NAMESPACE" delete pvc -l "$LABEL" --ignore-not-found --wait=false >/dev/null || true
  kubectl delete pv -l "$LABEL" --ignore-not-found --wait=false >/dev/null || true
  kubectl -n "$NAMESPACE" delete volumes.longhorn.io -l "$LABEL" --ignore-not-found --wait=true --timeout=10m >/dev/null || true
}
trap cleanup EXIT
cleanup

volume_field() {
  kubectl -n "$NAMESPACE" get volumes.longhorn.io "$1" -o json | jq -r "$2"
}

test_target() {
  local index=$1 namespace claim min_files paths
  namespace=$(jq -r ".[$index].namespace" "$TARGETS_FILE")
  claim=$(jq -r ".[$index].claim" "$TARGETS_FILE")
  min_files=$(jq -r ".[$index].minFiles" "$TARGETS_FILE")
  paths=$(jq -r ".[$index].paths | join(\" \")" "$TARGETS_FILE")
  local name="restore-test-$index"

  log "== $namespace/$claim"
  local volume
  volume=$(kubectl -n "$NAMESPACE" get volumes.longhorn.io -o json | jq -r --arg ns "$namespace" --arg claim "$claim" \
    '.items[] | select(.status.kubernetesStatus.namespace == $ns and .status.kubernetesStatus.pvcName == $claim) | .metadata.name')
  if [ -z "$volume" ]; then
    log "FAIL: no Longhorn volume backs this claim"
    return 1
  fi

  local backup
  backup=$(kubectl -n "$NAMESPACE" get backups.longhorn.io -l "backup-volume=$volume" -o json |
    jq -c '[.items[] | select(.status.state == "Completed")] | sort_by(.status.backupCreatedAt) | last')
  if [ "$backup" = null ]; then
    log "FAIL: volume $volume has no completed backup"
    return 1
  fi
  local url size created age_hours
  url=$(jq -r .status.url <<<"$backup")
  size=$(jq -r .status.volumeSize <<<"$backup")
  created=$(jq -r .status.backupCreatedAt <<<"$backup")
  # jq parses the timestamp: the image's busybox `date` cannot.
  age_hours=$((($(date +%s) - $(jq -r '.status.backupCreatedAt | fromdateiso8601' <<<"$backup")) / 3600))
  log "newest backup: $(jq -r .metadata.name <<<"$backup") from $created (${age_hours}h old, $(jq -r .status.size <<<"$backup") bytes stored)"
  if [ "$age_hours" -gt "$MAX_BACKUP_AGE_HOURS" ]; then
    log "FAIL: the newest backup is older than ${MAX_BACKUP_AGE_HOURS}h"
    return 1
  fi

  log "restoring into scratch volume $name"
  kubectl apply -f - >/dev/null <<EOF
apiVersion: longhorn.io/v1beta2
kind: Volume
metadata:
  name: $name
  namespace: $NAMESPACE
  labels:
    $LABEL: "true"
spec:
  fromBackup: "$url"
  size: "$size"
  numberOfReplicas: 1
  frontend: blockdev
  accessMode: rwo
  dataEngine: v1
EOF

  # Longhorn attaches the volume to restore it and detaches it when done.
  local deadline=$(($(date +%s) + RESTORE_TIMEOUT)) state
  while :; do
    state=$(volume_field "$name" '"\(.status.restoreInitiated) \(.status.restoreRequired) \(.status.state) \(.status.robustness)"')
    case "$state" in
      "true false detached "*) break ;;
      *faulted) log "FAIL: the restore faulted"; return 1 ;;
    esac
    if [ "$(date +%s)" -gt "$deadline" ]; then
      log "FAIL: restore still running after ${RESTORE_TIMEOUT}s (state: $state)"
      return 1
    fi
    sleep 15
  done
  log "restore finished"

  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolume
metadata:
  name: $name
  labels:
    $LABEL: "true"
spec:
  capacity:
    storage: "$size"
  accessModes: [ReadWriteOnce]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: restore-test
  claimRef:
    namespace: $NAMESPACE
    name: $name
  csi:
    driver: driver.longhorn.io
    fsType: ext4
    volumeHandle: $name
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $name
  namespace: $NAMESPACE
  labels:
    $LABEL: "true"
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: restore-test
  volumeName: $name
  resources:
    requests:
      storage: "$size"
---
apiVersion: v1
kind: Pod
metadata:
  name: $name
  namespace: $NAMESPACE
  labels:
    $LABEL: "true"
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  containers:
    - name: check
      image: $CHECK_IMAGE
      command: [sh, -c]
      args:
        - |
          set -eu
          for path in $paths; do
            [ -e "/data/\$path" ] || { echo "missing: \$path"; exit 1; }
            echo "found: \$path"
          done
          files=\$(find /data -xdev -type f | head -n $min_files | wc -l)
          [ "\$files" -ge $min_files ] || { echo "only \$files files, expected at least $min_files"; exit 1; }
          echo "at least $min_files files"
          df -h /data | tail -n 1
      # Root with only the right to read: the data belongs to other users.
      securityContext:
        runAsUser: 0
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: [ALL]
          add: [DAC_READ_SEARCH]
        seccompProfile:
          type: RuntimeDefault
      volumeMounts:
        - name: data
          mountPath: /data
          readOnly: true
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: $name
EOF

  deadline=$(($(date +%s) + CHECK_TIMEOUT))
  local phase
  while :; do
    phase=$(kubectl -n "$NAMESPACE" get pod "$name" -o jsonpath='{.status.phase}')
    case "$phase" in Succeeded | Failed) break ;; esac
    if [ "$(date +%s)" -gt "$deadline" ]; then
      log "FAIL: the checker pod did not finish (phase: $phase)"
      kubectl -n "$NAMESPACE" describe pod "$name" | tail -n 20
      return 1
    fi
    sleep 5
  done
  kubectl -n "$NAMESPACE" logs "$name" | sed 's/^/  /'
  if [ "$phase" != Succeeded ]; then
    log "FAIL: the restored data did not pass the checks"
    return 1
  fi
  log "PASS"

  # Free the space before the next target is restored.
  cleanup
}

failed=0
count=$(jq length "$TARGETS_FILE")
for index in $(seq 0 $((count - 1))); do
  # A subshell outside any condition, so `set -e` still applies inside it.
  set +e
  (
    set -e
    test_target "$index"
  )
  status=$?
  set -e
  if [ "$status" -ne 0 ]; then
    failed=$((failed + 1))
    cleanup
  fi
done

if [ "$failed" -gt 0 ]; then
  log "$failed of $count restore tests failed"
  exit 1
fi
log "all $count restore tests passed"
