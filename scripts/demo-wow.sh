#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
source "${ROOT}/scripts/lib/tenant-common.sh"
ENV_FILE="${ROOT}/.demo/env.sh"

if [[ -f "${ENV_FILE}" ]]; then
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
fi

: "${PLATFORM_CONTEXT:?source .demo/env.sh or run ./scripts/setup-local-demo.sh first}"
: "${KCP_PROVIDER_KUBECONFIG:?source .demo/env.sh or run ./scripts/setup-local-demo.sh first}"
: "${KCP_TENANT_KUBECONFIG:?source .demo/env.sh or run ./scripts/setup-local-demo.sh first}"

usage() {
  cat <<EOF
Usage:
  ./scripts/demo-wow.sh request [--context <context-or-tenant>] [--request-name <name>] [--dry-run]
  ./scripts/demo-wow.sh upgrade [--context <context-or-tenant>] --request-name <name> [--dry-run]
  ./scripts/demo-wow.sh reset [--context <context-or-tenant>]
  ./scripts/demo-wow.sh status

Options:
  --dry-run    Show what commands would run without executing them

Commands:
  request   Create a new Postgres request through KCP
  upgrade   Apply Promise v0.2.0 and reconcile an existing request
  reset     Delete all Postgres requests and reset Promise to v0.1.0
  status    Show current state of Promise, API, and tenant requests
EOF
}

generate_request_name() {
  local suffix
  suffix="$(LC_ALL=C tr -dc 'a-z0-9' </dev/urandom | head -c 6)"
  if [[ -z "${suffix}" ]]; then
    suffix="$(date +%s | tail -c 7)"
  fi
  printf 'payments-%s\n' "${suffix}"
}

generate_team_name() {
  local suffix
  suffix="$(LC_ALL=C tr -dc 'a-z0-9' </dev/urandom | head -c 6)"
  if [[ -z "${suffix}" ]]; then
    suffix="$(date +%s | tail -c 7)"
  fi
  printf 'team-%s\n' "${suffix}"
}

REQUEST_KUBECONFIG=""
REQUEST_CONTEXT=""
CLI_REQUEST_NAME=""
CLI_CONTEXT=""
DRY_RUN="false"

current_context_server() {
  kubectl config view --raw --minify -o 'jsonpath={.clusters[0].cluster.server}' 2>/dev/null || true
}

context_supports_demo_api() {
  local kubeconfig_file="${1:-}"
  local context_name="$2"

  if [[ -n "${kubeconfig_file}" ]]; then
    env -u KUBECONFIG kubectl --kubeconfig "${kubeconfig_file}" --context "${context_name}" \
      api-resources --api-group=demo.kcp.kratix.io >/dev/null 2>&1
    return
  fi

  kubectl --context "${context_name}" api-resources --api-group=demo.kcp.kratix.io >/dev/null 2>&1
}

context_is_kcp() {
  local kubeconfig_file="$1"
  local context_name="$2"
  local cluster_name server

  [[ -n "${context_name}" ]] || return 1

  cluster_name="$(
    env -u KUBECONFIG kubectl config view --kubeconfig "${kubeconfig_file}" --raw \
      -o "jsonpath={.contexts[?(@.name==\"${context_name}\")].context.cluster}" 2>/dev/null || true
  )"

  [[ -n "${cluster_name}" ]] || return 1

  server="$(
    env -u KUBECONFIG kubectl config view --kubeconfig "${kubeconfig_file}" --raw \
      -o "jsonpath={.clusters[?(@.name==\"${cluster_name}\")].cluster.server}" 2>/dev/null || true
  )"

  [[ "${server}" == *"/clusters/"* ]]
}

request_kubectl() {
  if [[ -n "${REQUEST_KUBECONFIG}" ]]; then
    kubectl --kubeconfig "${REQUEST_KUBECONFIG}" --context "${REQUEST_CONTEXT}" "$@"
    return
  fi

  kubectl --context "${REQUEST_CONTEXT}" "$@"
}

default_request_selector() {
  if [[ -n "${KCP_TENANT_CONTEXT:-}" ]]; then
    printf '%s\n' "${KCP_TENANT_CONTEXT}"
    return 0
  fi

  kubectl config current-context 2>/dev/null || true
}

desired_context_matches() {
  local desired_context="$1"
  local kubeconfig_file="$2"
  local context_name="$3"
  local kubeconfig_current_context
  local tenant_name
  local tenant_path=""

  [[ -n "${desired_context}" && -n "${context_name}" ]] || return 1

  kubeconfig_current_context="$(
    env -u KUBECONFIG kubectl config current-context --kubeconfig "${kubeconfig_file}" 2>/dev/null || true
  )"
  tenant_name="$(tenant_name_from_kubeconfig "${kubeconfig_file}" || true)"
  if [[ -n "${tenant_name}" ]]; then
    tenant_path="root:${tenant_name}"
  fi

  case "${desired_context}" in
    "${context_name}"|"${kubeconfig_current_context}"|"${tenant_name}"|"${tenant_path}")
      return 0
      ;;
  esac

  return 1
}

resolve_request_target() {
  local desired_context="$1"
  local current_context
  local current_server
  local kubeconfig_file
  local context_name

  REQUEST_KUBECONFIG=""
  REQUEST_CONTEXT=""

  [[ -n "${desired_context}" ]] || return 1

  current_context="$(kubectl config current-context 2>/dev/null || true)"
  current_server="$(current_context_server)"
  if [[ "${desired_context}" == "${current_context}" && "${current_server}" == *"/clusters/"* ]] \
    && context_supports_demo_api "" "${current_context}"; then
    REQUEST_KUBECONFIG=""
    REQUEST_CONTEXT="${current_context}"
    return 0
  fi

  shopt -s nullglob
  for kubeconfig_file in "${TENANT_DIR}"/*.kubeconfig; do
    case "${kubeconfig_file##*/}" in
      admin.kubeconfig|platform.kubeconfig|provider.kubeconfig|*.cluster.kubeconfig)
        continue
        ;;
    esac

    while read -r context_name; do
      [[ -n "${context_name}" ]] || continue
      desired_context_matches "${desired_context}" "${kubeconfig_file}" "${context_name}" || continue
      if context_is_kcp "${kubeconfig_file}" "${context_name}" \
        && context_supports_demo_api "${kubeconfig_file}" "${context_name}"; then
        REQUEST_KUBECONFIG="${kubeconfig_file}"
        REQUEST_CONTEXT="${context_name}"
        shopt -u nullglob
        return 0
      fi
    done < <(env -u KUBECONFIG kubectl config get-contexts --kubeconfig "${kubeconfig_file}" -o name 2>/dev/null || true)
  done
  shopt -u nullglob

  return 1
}

request_exists() {
  local request_name="$1"
  request_kubectl -n default get postgres "${request_name}" >/dev/null 2>&1
}

show_status_and_selection_help() {
  local reason="$1"

  echo "${reason}" >&2
  show_status >&2
  cat >&2 <<EOF

Select a tenant request from the status output and rerun with:
  ./scripts/demo-wow.sh request [--context <context-or-tenant>] [--request-name <name>]
  ./scripts/demo-wow.sh upgrade [--context <context-or-tenant>] --request-name <existing-request-name>

If --context is omitted, the active tenant from .demo/env.sh is used.
EOF
}

parse_args() {
  CLI_REQUEST_NAME=""
  CLI_CONTEXT=""
  DRY_RUN="false"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --request-name)
        if [[ $# -lt 2 || -z "${2:-}" ]]; then
          echo "missing value for --request-name" >&2
          usage
          exit 1
        fi
        CLI_REQUEST_NAME="$2"
        shift 2
        ;;
      --context)
        if [[ $# -lt 2 || -z "${2:-}" ]]; then
          echo "missing value for --context" >&2
          usage
          exit 1
        fi
        CLI_CONTEXT="$2"
        shift 2
        ;;
      --dry-run)
        DRY_RUN="true"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        echo "unknown argument: $1" >&2
        usage
        exit 1
        ;;
    esac
  done
}

print_tenant_request_status() {
  local tenant_label="$1"
  local kubeconfig_file="$2"
  local tenant_name="$3"
  local tenant_context
  local request_names

  echo
  echo "Tenant: ${tenant_label}"

  if ! tenant_context="$(tenant_context_for_status "${kubeconfig_file}" "${tenant_name}")"; then
    echo "  could not determine a usable kubectl context for this tenant"
    return
  fi
  echo "  context: ${tenant_context}"

  if ! env -u KUBECONFIG kubectl --kubeconfig "${kubeconfig_file}" --context "${tenant_context}" api-resources --api-group=demo.kcp.kratix.io >/dev/null 2>&1; then
    echo "  demo.kcp.kratix.io API is not bound in this tenant"
    return
  fi

  request_names="$(
    env -u KUBECONFIG kubectl --kubeconfig "${kubeconfig_file}" --context "${tenant_context}" -n default get postgres \
      -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true
  )"
  if [[ -z "${request_names}" ]]; then
    echo "  no postgres requests"
    return
  fi

  env -u KUBECONFIG kubectl --kubeconfig "${kubeconfig_file}" --context "${tenant_context}" -n default get postgres \
    -o custom-columns=NAME:.metadata.name,READY:.status.kratix.ready,VERSION:.status.kratix.version,INSTANCE:.status.kratix.instanceName,STORAGE:.status.kratix.storage,MESSAGE:.status.kratix.message
}

tenant_context_for_status() {
  local kubeconfig_file="$1"
  local tenant_name="$2"
  local expected_context="root:${tenant_name}"
  local context_name

  while read -r context_name; do
    case "${context_name}" in
      "${expected_context}")
        printf '%s\n' "${context_name}"
        return 0
        ;;
      workspace.kcp.io/current)
        printf '%s\n' "${context_name}"
        return 0
        ;;
    esac
  done < <(env -u KUBECONFIG kubectl config get-contexts --kubeconfig "${kubeconfig_file}" -o name 2>/dev/null || true)

  return 1
}

show_all_tenant_statuses() {
  local kubeconfig_file tenant_name active_tenant found_any

  active_tenant="${KCP_TENANT_NAME:-${KCP_TENANT_PATH##*:}}"
  found_any="false"

  shopt -s nullglob
  for kubeconfig_file in "${TENANT_DIR}"/*.kubeconfig; do
    case "${kubeconfig_file##*/}" in
      admin.kubeconfig|platform.kubeconfig|provider.kubeconfig|*.cluster.kubeconfig)
        continue
        ;;
    esac

    tenant_name="${kubeconfig_file##*/}"
    tenant_name="${tenant_name%.kubeconfig}"

    if [[ "${tenant_name}" == "${active_tenant}" ]]; then
      print_tenant_request_status "${tenant_name} (active)" "${kubeconfig_file}" "${tenant_name}"
    else
      print_tenant_request_status "${tenant_name}" "${kubeconfig_file}" "${tenant_name}"
    fi
    found_any="true"
  done
  shopt -u nullglob

  if [[ "${found_any}" != "true" ]]; then
    echo
    echo "Tenants"
    echo "  (none)"
  fi
}

render_request_manifest() {
  local request_name="$1"
  local team_name="$2"

  cat <<EOF
apiVersion: demo.kcp.kratix.io/v1alpha1
kind: Postgres
metadata:
  name: ${request_name}
  namespace: default
spec:
  storage: 5Gi
  team: ${team_name}
  environment: dev
EOF
}

wait_for_request_ready() {
  local request_name="$1"
  local last_msg=""
  until [[ "$(request_kubectl -n default get postgres "${request_name}" -o jsonpath='{.status.kratix.ready}' 2>/dev/null || true)" == "true" ]]; do
    local msg
    msg="$(request_kubectl -n default get postgres "${request_name}" -o jsonpath='{.status.kratix.message}' 2>/dev/null || true)"
    if [[ -z "$msg" ]]; then
      msg="Waiting for bridge to mirror request to platform..."
    fi
    if [[ "$msg" != "$last_msg" ]]; then
      echo "  -> ${msg}"
      last_msg="$msg"
    fi
    sleep 2
  done
}

wait_for_version_rollout() {
  local request_name="$1"
  until [[ -n "$(request_kubectl -n default get postgres "${request_name}" -o jsonpath='{.status.kratix.version}' 2>/dev/null || true)" ]]; do
    sleep 2
  done
}

wait_for_promise_available() {
  local promise_name="$1"
  local status=""
  until [[ "${status}" == "Available" ]]; do
    status="$(kubectl --context "${PLATFORM_CONTEXT}" get promise "${promise_name}" -o jsonpath='{.status.status}' 2>/dev/null || true)"
    if [[ "${status}" != "Available" ]]; then
      sleep 2
    fi
  done
}

show_status() {
  echo
  echo "Promise"
  kubectl --context "${PLATFORM_CONTEXT}" get promise postgres

  echo
  echo "Published API"
  kubectl --kubeconfig  "${KCP_PROVIDER_KUBECONFIG}" get apiexport postgres -o custom-columns=NAME:.metadata.name,SCHEMA:.spec.resources[0].schema

  echo
  echo "Tenant Requests"
  show_all_tenant_statuses
}

run_request() {
  local request_name team_name
  if [[ -z "${CLI_CONTEXT}" ]]; then
    CLI_CONTEXT="$(default_request_selector)"
  fi
  if [[ -z "${CLI_CONTEXT}" ]]; then
    show_status_and_selection_help "request requires --context when no active tenant is configured"
    exit 1
  fi
  if ! resolve_request_target "${CLI_CONTEXT}"; then
    show_status_and_selection_help "could not find a usable demo API workspace for context ${CLI_CONTEXT}"
    exit 1
  fi
  ensure_provider_bound_api_access "${REQUEST_KUBECONFIG:-${KCP_TENANT_KUBECONFIG}}"
  request_name="${CLI_REQUEST_NAME:-$(generate_request_name)}"
  team_name="$(generate_team_name)"

  if [[ "${DRY_RUN}" == "true" ]]; then
    echo
    echo "[DRY-RUN] Would execute the following steps:"
    echo
    echo "1. Create Postgres request in KCP tenant workspace"
    echo "   Context: ${REQUEST_CONTEXT}"
    echo "   Request name: ${request_name}"
    echo "   Team: ${team_name}"
    echo
    echo "   Manifest:"
    render_request_manifest "${request_name}" "${team_name}" | sed 's/^/   /'
    echo
    echo "2. Wait for Kratix to fulfill the request"
    echo "   - Bridge mirrors resource to platform cluster"
    echo "   - Resource Configure workflow renders ConfigMap and PVC"
    echo "   - Bridge syncs status back to KCP"
    echo
    echo "3. Display results from both KCP and platform cluster"
    return
  fi

  echo
  echo "Creating the request through KCP in ${REQUEST_CONTEXT} as ${request_name} for ${team_name}"
  render_request_manifest "${request_name}" "${team_name}" | request_kubectl apply -f - >/dev/null
  wait_for_request_ready "${request_name}"

  echo
  echo "Tenant request"
  request_kubectl -n default get postgres "${request_name}" \
    -o custom-columns=NAME:.metadata.name,READY:.status.kratix.ready,INSTANCE:.status.kratix.instanceName,STORAGE:.status.kratix.storage,MESSAGE:.status.kratix.message

  echo
  echo "Kratix fulfilment"
  # Wait up to 30s for configmap and pvc to exist (PVC may stay Pending with WaitForFirstConsumer)
  for i in {1..15}; do
    configmap_ok=$(kubectl --context "${PLATFORM_CONTEXT}" -n default get configmap "${request_name}"-connection-info -o jsonpath='{.data.instanceName}' 2>/dev/null || true)
    pvc_exists=$(kubectl --context "${PLATFORM_CONTEXT}" -n default get pvc "${request_name}"-data -o jsonpath='{.metadata.name}' 2>/dev/null || true)
    if [[ -n "$configmap_ok" && -n "$pvc_exists" ]]; then
      break
    fi
    if [[ $i -eq 15 ]]; then
      echo "Error: configmap or PVC for request ${request_name} did not appear within 30 seconds." >&2
    fi
    sleep 2
  done

  kubectl --context "${PLATFORM_CONTEXT}" -n default get configmap "${request_name}"-connection-info -o go-template='ConfigMap: instance={{index .data "instanceName"}} storage={{index .data "storage"}}{{"\n"}}'
  kubectl --context "${PLATFORM_CONTEXT}" -n default get pvc "${request_name}"-data -o custom-columns=PVC:.metadata.name,STATUS:.status.phase,STORAGE:.spec.resources.requests.storage --no-headers
}

run_upgrade() {
  local before_schema after_schema request_name
  if [[ -z "${CLI_CONTEXT}" ]]; then
    CLI_CONTEXT="$(default_request_selector)"
  fi
  if [[ -z "${CLI_CONTEXT}" || -z "${CLI_REQUEST_NAME}" ]]; then
    show_status_and_selection_help "upgrade requires --request-name and a usable tenant context"
    exit 1
  fi
  if ! resolve_request_target "${CLI_CONTEXT}"; then
    show_status_and_selection_help "could not find a usable demo API workspace for context ${CLI_CONTEXT}"
    exit 1
  fi
  if ! request_exists "${CLI_REQUEST_NAME}"; then
    show_status_and_selection_help "request ${CLI_REQUEST_NAME} was not found in context ${CLI_CONTEXT}"
    exit 1
  fi
  request_name="${CLI_REQUEST_NAME}"

  if [[ "${DRY_RUN}" == "true" ]]; then
    local current_schema
    current_schema="$(kubectl --kubeconfig "${KCP_PROVIDER_KUBECONFIG}" get apiexport postgres -o jsonpath='{.spec.resources[0].schema}')"
    echo
    echo "[DRY-RUN] Would execute the following steps:"
    echo
    echo "1. Apply Promise v0.2.0 to platform cluster"
    echo "   File: ${ROOT}/demo/promise-v0.2.0.yaml"
    echo "   Current schema: ${current_schema}"
    echo
    echo "2. Wait for Promise to become Available"
    echo "   - Promise Configure workflow runs"
    echo "   - New APIResourceSchema created in KCP (if schema changed)"
    echo "   - APIExport updated to point to new schema"
    echo
    echo "3. Wait for existing request to be reconciled"
    echo "   Request: ${request_name}"
    echo "   - Resource Configure workflow reruns"
    echo "   - Status updated with new version info"
    echo
    echo "4. Display before/after schema comparison and reconciled request"
    return
  fi

  before_schema="$(
    kubectl --kubeconfig "${KCP_PROVIDER_KUBECONFIG}" get apiexport postgres -o jsonpath='{.spec.resources[0].schema}'
  )"
  before_fields="$(
    kubectl --context "${PLATFORM_CONTEXT}" get promise postgres -o jsonpath='{.spec.api.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties}' 2>/dev/null \
      | jq -r 'keys | join(", ")' 2>/dev/null || echo "storage, team, environment"
  )"

  echo
  echo "Applying the Promise update"
  kubectl --context "${PLATFORM_CONTEXT}" apply -f "${ROOT}/demo/promise-v0.2.0.yaml" >/dev/null
  wait_for_promise_available postgres
  wait_for_version_rollout "${request_name}"
  after_schema="$(
    kubectl --kubeconfig "${KCP_PROVIDER_KUBECONFIG}" get apiexport postgres -o jsonpath='{.spec.resources[0].schema}'
  )"
  after_fields="$(
    kubectl --context "${PLATFORM_CONTEXT}" get promise postgres -o jsonpath='{.spec.api.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties}' 2>/dev/null \
      | jq -r 'keys | join(", ")' 2>/dev/null || echo "environment, storage, team, version"
  )"

  echo
  echo "API republished"
  echo "  Schema: ${before_schema} -> ${after_schema}"
  echo "  Fields before: ${before_fields}"
  echo "  Fields after:  ${after_fields}"
  if [[ "${before_schema}" != "${after_schema}" ]]; then
    echo "  [NEW FIELD ADDED: version]"
  fi

  echo
  echo "Existing request reconciled again: ${request_name}"
  request_kubectl -n default get postgres "${request_name}" \
    -o custom-columns=NAME:.metadata.name,READY:.status.kratix.ready,VERSION:.status.kratix.version,INSTANCE:.status.kratix.instanceName,MESSAGE:.status.kratix.message
  kubectl --context "${PLATFORM_CONTEXT}" -n default get configmap "${request_name}"-connection-info -o go-template='instance={{index .data "instanceName"}} storage={{index .data "storage"}} version={{index .data "version"}}{{"\n"}}'
}

run_reset() {
  local request_names mirrored_names current_version
  if [[ -z "${CLI_CONTEXT}" ]]; then
    CLI_CONTEXT="$(default_request_selector)"
  fi
  if [[ -z "${CLI_CONTEXT}" ]]; then
    show_status_and_selection_help "reset requires --context when no active tenant is configured"
    exit 1
  fi
  if ! resolve_request_target "${CLI_CONTEXT}"; then
    show_status_and_selection_help "could not find a usable demo API workspace for context ${CLI_CONTEXT}"
    exit 1
  fi

  echo
  echo "Cleaning up demo resources"

  # Delete tenant requests
  request_names="$(request_kubectl -n default get postgres -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)"
  if [[ -n "${request_names}" ]]; then
    echo "Deleting tenant requests: ${request_names}"
    for name in ${request_names}; do
      request_kubectl -n default delete postgres "${name}" --wait=false 2>/dev/null || true
    done
  else
    echo "No tenant requests to delete"
  fi

  # Delete mirrored resources on platform cluster
  mirrored_names="$(kubectl --context "${PLATFORM_CONTEXT}" -n default get postgres -l demo.kcp.kratix.io/bridge=step-4 -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)"
  if [[ -n "${mirrored_names}" ]]; then
    echo "Deleting mirrored resources: ${mirrored_names}"
    for name in ${mirrored_names}; do
      kubectl --context "${PLATFORM_CONTEXT}" -n default delete postgres "${name}" --wait=false 2>/dev/null || true
    done
  fi

  # Delete fulfilment artifacts (configmaps and pvcs)
  echo "Deleting fulfilment artifacts"
  kubectl --context "${PLATFORM_CONTEXT}" -n default delete configmap -l app.kubernetes.io/managed-by=kratix,kratix.io/promise-name=postgres --wait=false 2>/dev/null || true
  kubectl --context "${PLATFORM_CONTEXT}" -n default delete pvc -l app.kubernetes.io/managed-by=kratix,kratix.io/promise-name=postgres --wait=false 2>/dev/null || true

  # Reset Promise to v0.1.0 if currently at v0.2.0
  current_version="$(kubectl --context "${PLATFORM_CONTEXT}" get promise postgres -o jsonpath='{.metadata.labels.kratix\.io/promise-version}' 2>/dev/null || true)"
  if [[ "${current_version}" == "v0.2.0" ]]; then
    echo "Resetting Promise from v0.2.0 to v0.1.0"
    kubectl --context "${PLATFORM_CONTEXT}" apply -f "${ROOT}/demo/promise.yaml" >/dev/null
    wait_for_promise_available postgres
  else
    echo "Promise is already at ${current_version:-v0.1.0}"
  fi

  echo
  echo "Reset complete. Run './scripts/demo-wow.sh status' to verify."
}

COMMAND="${1:-}"
if [[ $# -gt 0 ]]; then
  shift
fi

parse_args "$@"

case "${COMMAND}" in
  request)
    run_request
    ;;
  status)
    show_status
    ;;
  upgrade)
    run_upgrade
    ;;
  reset)
    run_reset
    ;;
  *)
    usage
    exit 1
    ;;
esac
