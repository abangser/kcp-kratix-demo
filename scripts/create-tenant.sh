#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
source "${ROOT}/scripts/lib/tenant-common.sh"

KCP_PORT="${KCP_PORT:-6443}"
KCP_ETCD_CLIENT_PORT="${KCP_ETCD_CLIENT_PORT:-2379}"
KCP_ETCD_PEER_PORT="${KCP_ETCD_PEER_PORT:-2380}"

usage() {
  cat <<EOF
Usage: ./scripts/create-tenant.sh <tenant-name>

Inputs:
  tenant-name  Workspace name to create under root. The script derives:
               - KCP_TENANT_PATH=root:<tenant-name>
               - KCP_TENANT_KUBECONFIG=${KCP_HOME}/<tenant-name>.kubeconfig
EOF
}

create_tenant_workspace() {
  PATH="${BIN_DIR}:${PATH}"

  log "Creating tenant workspace ${KCP_TENANT_PATH}"
  kcp_kubectl apply -f - >/dev/null <<EOF
apiVersion: tenancy.kcp.io/v1alpha1
kind: Workspace
metadata:
  name: ${KCP_TENANT_PATH##*:}
  labels:
    demo.kcp.kratix.io/role: tenant
spec:
  type:
    name: demo-universal
    path: root
EOF

  log "Waiting for workspace ${KCP_TENANT_PATH##*:} to become ready"
  wait_for_workspace_ready "${KCP_TENANT_PATH##*:}"

  env -u KUBECONFIG KUBECONFIG="${KCP_KUBECONFIG}" kubectl ws --context "${KCP_BOOTSTRAP_CONTEXT}" --user "${KCP_BOOTSTRAP_USER}" "${KCP_TENANT_WS_CONTEXT}" >/dev/null
  log "Tenant workspace is ready"
}

write_tenant_kubeconfig() {
  PATH="${BIN_DIR}:${PATH}"
  log "Writing tenant kubeconfig"

  cp "${KCP_KUBECONFIG}" "${KCP_TENANT_KUBECONFIG}"
  env -u KUBECONFIG KUBECONFIG="${KCP_TENANT_KUBECONFIG}" kubectl ws "${KCP_TENANT_WS_CONTEXT}" >/dev/null
  normalize_tenant_kubeconfig "${KCP_TENANT_KUBECONFIG}" "${KCP_TENANT_CONTEXT}"
  normalize_local_kubeconfig "${KCP_TENANT_KUBECONFIG}"
  safe_kubectl config set-context --kubeconfig "${KCP_TENANT_KUBECONFIG}" --current --user=kcp-admin >/dev/null
  log "Tenant kubeconfig is ready"
}

create_tenant_access_secrets() {
  log "Creating platform secrets for tenant kcp access"
  sync_tenant_access_secrets
  log "Tenant platform secrets are ready"
}

ensure_tenant_permissions() {
  ensure_provider_bound_api_access "${KCP_TENANT_KUBECONFIG}"
}

ensure_bind_permission() {
  log "Granting provider permission for API binding"
  safe_kubectl --kubeconfig "${KCP_PROVIDER_KUBECONFIG}" apply -f - >/dev/null <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: postgres-apiexport-bind
rules:
  - apiGroups:
      - apis.kcp.io
    resources:
      - apiexports
    resourceNames:
      - postgres
    verbs:
      - bind
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: postgres-apiexport-bind-shard-admin
subjects:
  - kind: User
    name: shard-admin
    apiGroup: rbac.authorization.k8s.io
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: postgres-apiexport-bind
EOF
}

bind_tenant_workspace() {
  ensure_bind_permission

  log "Binding tenant workspace to exported API"
  safe_kubectl --kubeconfig "${KCP_TENANT_KUBECONFIG}" apply -f - >/dev/null <<EOF
apiVersion: apis.kcp.io/v1alpha2
kind: APIBinding
metadata:
  name: postgres
spec:
  reference:
    export:
      name: postgres
      path: ${KCP_PROVIDER_PATH}
EOF

  log "Waiting for APIBinding to become Bound"
  until [[ "$(safe_kubectl --kubeconfig "${KCP_TENANT_KUBECONFIG}" \
    get apibinding postgres -o jsonpath='{.status.phase}' 2>/dev/null || true)" == "Bound" ]]; do
    sleep 2
  done

  log "Ensuring tenant default namespace exists"
  safe_kubectl --kubeconfig "${KCP_TENANT_KUBECONFIG}" create namespace default \
    --dry-run=client \
    -o yaml | safe_kubectl --kubeconfig "${KCP_TENANT_KUBECONFIG}" apply -f - >/dev/null
  log "Tenant workspace binding applied"
}

ensure_prerequisites() {
  [[ -x "${BIN_DIR}/kcp" ]] || {
    echo "missing kcp binaries in ${BIN_DIR}; run ./scripts/setup-local-demo.sh first" >&2
    exit 1
  }
  [[ -f "${KCP_KUBECONFIG}" ]] || {
    echo "missing ${KCP_KUBECONFIG}; run ./scripts/setup-local-demo.sh first" >&2
    exit 1
  }
  [[ -f "${KCP_PROVIDER_KUBECONFIG}" ]] || {
    echo "missing ${KCP_PROVIDER_KUBECONFIG}; run ./scripts/setup-local-demo.sh first" >&2
    exit 1
  }
}

main() {
  case "${1:-}" in
    -h|--help|help)
      usage
      ;;
    *)
      if [[ "$#" -ne 1 ]]; then
        echo "expected exactly one tenant name argument" >&2
        usage >&2
        exit 1
      fi
      set_tenant_vars "${1}"
      ensure_prerequisites
      wait_for_kcp
      wait_for_provider_export
      create_tenant_workspace
      write_tenant_kubeconfig
      create_tenant_access_secrets
      ensure_tenant_permissions
      bind_tenant_workspace
      log "Ensuring bridge deployment ${KCP_TENANT_BRIDGE_NAME} watches ${KCP_TENANT_PATH}"
      ensure_tenant_bridge
      log "Updating active tenant to ${KCP_TENANT_PATH}"
      log "Writing environment file to ${ENV_FILE}"
      write_active_tenant_env
      log "Environment file written"
      merge_demo_into_local_kubeconfig
      ;;
  esac
}

main "$@"
