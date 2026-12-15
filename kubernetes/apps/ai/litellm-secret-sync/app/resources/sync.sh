#!/bin/sh
# Replace the pods of a Deployment when the data of a Secret/ConfigMap it reads
# changes.
#
# Why this exists: Deployment/litellm is owned by litellm-operator, which
# re-applies the pod template from the LiteLLMProxy CR continuously. A reloader
# annotation therefore never survives -- reloader patches the template, the
# operator reverts it about a second later, and the ReplicaSet created by the
# patch is scaled back to 0 before a single pod exists (see incident t_8129c4e0
# / t_2b719378). Kubernetes never refreshes `env`/`envFrom` values, so after a
# 1Password rotation the pods keep the old value (A2A_* token, DB URI, ...)
# until someone deletes them by hand.
#
# This job closes the gap without touching the operator:
#   1. fingerprint the data of every Secret/ConfigMap referenced by the
#      Deployment template (env valueFrom, envFrom, volumes, projected);
#   2. compare it with the fingerprint recorded in a ConfigMap;
#   3. on change, replace the pods one at a time, waiting until as many
#      replicas as before are Ready again (a rollout is never 0/N);
#   4. only record the new fingerprint once every replacement is Ready, so a
#      failure is retried on the next scheduled run instead of being silently
#      forgotten (the CronJob runs with backoffLimit: 0 on purpose).
#
# Deleting a pod (rather than patching the template) is the only mechanism that
# works here: the operator only reverts template changes, it does not prevent
# the ReplicaSet from recreating a deleted pod from the same template.
set -eu

NAMESPACE=${NAMESPACE:-ai}
DEPLOYMENT=${DEPLOYMENT:-litellm}
STATE_CONFIGMAP=${STATE_CONFIGMAP:-litellm-secret-sync-state}
POD_SELECTOR=${POD_SELECTOR:-app.kubernetes.io/instance=litellm,app.kubernetes.io/name=litellm}
ROLLOUT_TIMEOUT=${ROLLOUT_TIMEOUT:-300s}
POLL_INTERVAL=${POLL_INTERVAL:-5}

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

# Every Secret/ConfigMap name the pod template reads, as "<kind>/<name>".
REF_TEMPLATE='{{range .spec.template.spec.containers}}{{range .env}}{{if .valueFrom}}{{if .valueFrom.secretKeyRef}}secret/{{.valueFrom.secretKeyRef.name}}{{"\n"}}{{end}}{{if .valueFrom.configMapKeyRef}}configmap/{{.valueFrom.configMapKeyRef.name}}{{"\n"}}{{end}}{{end}}{{end}}{{range .envFrom}}{{if .secretRef}}secret/{{.secretRef.name}}{{"\n"}}{{end}}{{if .configMapRef}}configmap/{{.configMapRef.name}}{{"\n"}}{{end}}{{end}}{{end}}{{range .spec.template.spec.volumes}}{{if .secret}}secret/{{.secret.secretName}}{{"\n"}}{{end}}{{if .configMap}}configmap/{{.configMap.name}}{{"\n"}}{{end}}{{if .projected}}{{range .projected.sources}}{{if .secret}}secret/{{.secret.name}}{{"\n"}}{{end}}{{if .configMap}}configmap/{{.configMap.name}}{{"\n"}}{{end}}{{end}}{{end}}{{end}}'

# Key/value pairs of an object's data, in a stable (sorted) order.
DATA_TEMPLATE='{{range $k, $v := .data}}{{$k}}={{$v}};{{end}}{{range $k, $v := .binaryData}}{{$k}}={{$v}};{{end}}'

# Names of the pods that are Running with every container Ready.
POD_TEMPLATE='{{range .items}}{{.metadata.name}}={{.status.phase}}/{{range .status.containerStatuses}}{{.ready}},{{end}}{{"\n"}}{{end}}'
ready_pods() {
  kubectl -n "$NAMESPACE" get pods -l "$POD_SELECTOR" \
    -o go-template --template="$POD_TEMPLATE" 2>/dev/null \
    | awk -F'[=/]' '$2 == "Running" && $0 !~ /false/ { print $1 }'
}

log "fingerprinting Secrets/ConfigMaps read by Deployment/${DEPLOYMENT} in ${NAMESPACE}"
refs=$(kubectl -n "$NAMESPACE" get deployment "$DEPLOYMENT" \
  -o go-template --template="$REF_TEMPLATE" | sed '/^$/d' | sort -u)
if [ -z "$refs" ]; then
  log "ERROR: no Secret/ConfigMap reference found on Deployment/${DEPLOYMENT}"
  exit 1
fi

fingerprint_input=''
for ref in $refs; do
  kind=${ref%%/*}
  name=${ref#*/}
  if data=$(kubectl -n "$NAMESPACE" get "$kind" "$name" \
    -o go-template --template="$DATA_TEMPLATE" 2>/dev/null); then
    digest=$(printf '%s' "$data" | sha256sum | cut -d' ' -f1)
    fingerprint_input="${fingerprint_input}${ref}=${digest};"
  else
    # Optional references (e.g. a Secret that 1Password has not created yet).
    log "skip ${ref} (not present)"
  fi
done
fingerprint=$(printf '%s' "$fingerprint_input" | sha256sum | cut -d' ' -f1)
log "fingerprint=${fingerprint} over $(printf '%s' "$refs" | tr '\n' ' ')"

read_state() {
  kubectl -n "$NAMESPACE" get configmap "$STATE_CONFIGMAP" \
    -o jsonpath='{.data.fingerprint}' 2>/dev/null || true
}
write_state() {
  kubectl -n "$NAMESPACE" create configmap "$STATE_CONFIGMAP" \
    --from-literal=fingerprint="$fingerprint" \
    --from-literal=checked-at="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --dry-run=client -o yaml | kubectl -n "$NAMESPACE" apply --validate=false -f - >/dev/null
}

previous=$(read_state)
if [ -z "$previous" ]; then
  log "no fingerprint recorded yet: storing the current one (no replacement on first run)"
  write_state
  exit 0
fi
if [ "$previous" = "$fingerprint" ]; then
  log "no change since last run"
  exit 0
fi

log "referenced data changed (${previous} -> ${fingerprint}): replacing pods one at a time"
ready_before=$(ready_pods | wc -l)
if [ "$ready_before" -eq 0 ]; then
  # Nothing Ready to preserve: deleting pods would only add churn. The
  # fingerprint is not recorded, so the next run retries.
  log "ERROR: no Ready pod matches '${POD_SELECTOR}'; leaving the workload alone (retrying next run)"
  exit 1
fi
log "${ready_before} Ready pod(s) before replacement"

timeout_s=${ROLLOUT_TIMEOUT%s}
for pod in $(ready_pods); do
  log "deleting pod/${pod}"
  kubectl -n "$NAMESPACE" delete pod "$pod" --wait=true --timeout="$ROLLOUT_TIMEOUT"
  # Wait until as many replicas as before are Ready again, so the second pod is
  # only deleted once the first replacement is serving (never 0 Ready replica).
  deadline=$(( $(date +%s) + timeout_s ))
  while :; do
    ready_now=$(ready_pods | awk -v gone="$pod" '$0 != gone' | wc -l)
    if [ "$ready_now" -ge "$ready_before" ]; then
      log "replacement Ready (${ready_now}/${ready_before})"
      break
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      log "ERROR: only ${ready_now}/${ready_before} Ready replica(s) after ${ROLLOUT_TIMEOUT}; fingerprint not recorded, retrying next run"
      exit 1
    fi
    sleep "$POLL_INTERVAL"
  done
done

write_state
log "done: pods replaced and fingerprint recorded"
