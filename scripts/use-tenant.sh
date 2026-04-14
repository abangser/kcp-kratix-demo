#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
source "${ROOT}/scripts/lib/tenant-common.sh"

KCP_PORT="${KCP_PORT:-6443}"
KCP_ETCD_CLIENT_PORT="${KCP_ETCD_CLIENT_PORT:-2379}"
KCP_ETCD_PEER_PORT="${KCP_ETCD_PEER_PORT:-2380}"

usage() {
  cat <<EOF
Usage: ./scripts/use-tenant.sh <tenant-name>

Switch the active tenant to an existing tenant kubeconfig.
Use ./scripts/list-tenants.sh to see what is available.
EOF
}

ensure_prerequisites() {
  [[ -f "${KCP_KUBECONFIG}" ]] || {
    echo "missing ${KCP_KUBECONFIG}; run ./scripts/setup-local-demo.sh first" >&2
    exit 1
  }
  [[ -f "${KCP_PROVIDER_KUBECONFIG}" ]] || {
    echo "missing ${KCP_PROVIDER_KUBECONFIG}; run ./scripts/setup-local-demo.sh first" >&2
    exit 1
  }
}

ensure_tenant_exists() {
  resolve_tenant_kubeconfig && return

  echo "tenant ${KCP_TENANT_NAME} is not available locally" >&2
  echo >&2
  echo "Available tenants:" >&2
  print_tenants >&2 || true
  exit 1
}

main() {
  if [[ "${1:-}" =~ ^(-h|--help|help)$ ]]; then
    usage
    exit 0
  fi

  if [[ "$#" -ne 1 ]]; then
    echo "expected exactly one tenant name argument" >&2
    usage >&2
    exit 1
  fi

  log "Switching active tenant to ${KCP_TENANT_PATH}"
  set_tenant_vars "${1}"
  ensure_prerequisites
  ensure_tenant_exists
  normalize_tenant_kubeconfig "${KCP_TENANT_KUBECONFIG}" "${KCP_TENANT_CONTEXT}"
  normalize_local_kubeconfig "${KCP_TENANT_KUBECONFIG}"
  ensure_provider_bound_api_access "${KCP_TENANT_KUBECONFIG}"

  log "Refreshing platform secrets for ${KCP_TENANT_NAME}"
  sync_tenant_access_secrets
  log "Ensuring bridge deployment ${KCP_TENANT_BRIDGE_NAME} watches ${KCP_TENANT_PATH}"
  ensure_tenant_bridge
  log "Writing environment file to ${ENV_FILE}"
  write_active_tenant_env
  merge_demo_into_local_kubeconfig
  log "Active tenant is now ${KCP_TENANT_NAME}"
}

main "$@"
