#!/usr/bin/env bash

STATE_DIR="${ROOT}/.demo"
BIN_DIR="${STATE_DIR}/bin"
KCP_HOME="${STATE_DIR}/kcp"
ENV_FILE="${STATE_DIR}/env.sh"
TENANT_DIR="${KCP_HOME}"
PLATFORM_CLUSTER_NAME="${PLATFORM_CLUSTER_NAME:-kcp-qs-platform}"
PLATFORM_CONTEXT="${PLATFORM_CONTEXT:-kind-${PLATFORM_CLUSTER_NAME}}"
PLATFORM_KUBECONFIG="${PLATFORM_KUBECONFIG:-${KCP_HOME}/platform.kubeconfig}"
KCP_PROVIDER_PATH="${KCP_PROVIDER_PATH:-root:kcp-demo-provider}"
KCP_PROVIDER_CONTEXT=":${KCP_PROVIDER_PATH}"
KCP_BOOTSTRAP_CONTEXT="${KCP_BOOTSTRAP_CONTEXT:-root}"
KCP_BOOTSTRAP_USER="${KCP_BOOTSTRAP_USER:-shard-admin}"
KCP_KUBECONFIG="${KCP_HOME}/admin.kubeconfig"
KCP_PROVIDER_KUBECONFIG="${KCP_HOME}/provider.kubeconfig"

KCP_TENANT_NAME=""
KCP_TENANT_PATH=""
KCP_TENANT_CONTEXT=""
KCP_TENANT_WS_CONTEXT=""
KCP_TENANT_KUBECONFIG=""
KCP_TENANT_BRIDGE_NAME=""
KCP_TENANT_SECRET_NAME=""

log() {
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2
}

safe_kubectl() {
  env -u KUBECONFIG kubectl "$@"
}

kcp_kubectl() {
  safe_kubectl --kubeconfig "${KCP_KUBECONFIG}" --context "${KCP_BOOTSTRAP_CONTEXT}" --user "${KCP_BOOTSTRAP_USER}" "$@"
}

wait_for_kcp() {
  local normalize_local="${1:-false}"

  PATH="${BIN_DIR}:${PATH}"
  log "Waiting for kcp kubeconfig at ${KCP_KUBECONFIG}"

  until [[ -f "${KCP_KUBECONFIG}" ]]; do
    sleep 2
  done

  if [[ "${normalize_local}" == "true" ]]; then
    normalize_local_kubeconfig "${KCP_KUBECONFIG}"
    log "kcp kubeconfig is present; waiting for workspace API"
  fi

  until kcp_kubectl get namespaces >/dev/null 2>&1 \
    && kcp_kubectl api-resources --api-group=tenancy.kcp.io 2>/dev/null | grep -q '^workspaces'; do
    sleep 2
  done
  log "kcp is ready"
}

wait_for_workspace_ready() {
  local workspace_name="$1"

  until [[ "$(
    kcp_kubectl get workspace "${workspace_name}" -o jsonpath='{.status.phase}' 2>/dev/null || true
  )" == "Ready" ]]; do
    sleep 2
  done
}

set_tenant_vars() {
  local input_name="${1:-}"
  local normalized_name

  if [[ -z "${input_name}" ]]; then
    echo "missing tenant name" >&2
    exit 1
  fi

  normalized_name="${input_name#root:}"
  normalized_name="$(printf '%s' "${normalized_name}" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9-]+/-/g; s/-{2,}/-/g')"

  # Enforce: must start with a letter
  normalized_name="$(printf '%s' "${normalized_name}" | sed -E 's/^[^a-z]+//')"
  # Enforce: must end with a letter or digit
  normalized_name="$(printf '%s' "${normalized_name}" | sed -E 's/[^a-z0-9]+$//')"

  if [[ -z "${normalized_name}" ]]; then
    echo "tenant name must contain at least one letter or number" >&2
    exit 1
  fi

  if [[ ${#normalized_name} -gt 63 ]]; then
    echo "tenant name must be 63 characters or fewer after normalization: ${normalized_name}" >&2
    exit 1
  fi

  KCP_TENANT_NAME="${normalized_name}"
  KCP_TENANT_PATH="root:${KCP_TENANT_NAME}"
  KCP_TENANT_CONTEXT="${KCP_TENANT_PATH}"
  KCP_TENANT_WS_CONTEXT=":${KCP_TENANT_PATH}"
  KCP_TENANT_KUBECONFIG="${KCP_HOME}/${KCP_TENANT_NAME}.kubeconfig"
  KCP_TENANT_BRIDGE_NAME="kcp-kratix-bridge-${KCP_TENANT_NAME}"
  KCP_TENANT_SECRET_NAME="kcp-tenant-kubeconfig-${KCP_TENANT_NAME}"
}

normalize_local_kubeconfig() {
  local kubeconfig="$1"
  local cluster server new_server

  while read -r cluster; do
    [[ -n "${cluster}" ]] || continue
    server="$(safe_kubectl config view --kubeconfig "${kubeconfig}" --raw \
      -o "jsonpath={.clusters[?(@.name==\"${cluster}\")].cluster.server}" 2>/dev/null || true)"
    new_server="$(printf '%s' "${server}" | sed 's|https://[^:/]*|https://127.0.0.1|')"
    safe_kubectl config set-cluster "${cluster}" \
      --kubeconfig "${kubeconfig}" \
      --server "${new_server}" \
      --tls-server-name=localhost >/dev/null
  done < <(safe_kubectl config get-clusters --kubeconfig "${kubeconfig}" | tail -n +2)
}

wait_for_provider_export() {
  log "Waiting for provider APIExport publication"
  until safe_kubectl --kubeconfig "${KCP_PROVIDER_KUBECONFIG}" get apiexport postgres >/dev/null 2>&1; do
    sleep 2
  done
  log "Provider APIExport is available"
}

tenant_kubeconfig_user() {
  local kubeconfig_file="$1"

  safe_kubectl config view --kubeconfig "${kubeconfig_file}" --raw --minify \
    -o 'jsonpath={.contexts[0].context.user}' 2>/dev/null || true
}

ensure_provider_bound_api_access() {
  local kubeconfig_file="$1"
  local tenant_user binding_user binding_name

  tenant_user="$(tenant_kubeconfig_user "${kubeconfig_file}")"
  if [[ -z "${tenant_user}" ]]; then
    echo "unable to determine the current user from ${kubeconfig_file}" >&2
    exit 1
  fi

  binding_user="apis.kcp.io:binding:${tenant_user}"
  binding_name="$(
    printf 'postgres-apiexport-access-%s' "${tenant_user}" \
      | tr '[:upper:]' '[:lower:]' \
      | sed -E 's/[^a-z0-9-]+/-/g; s/-{2,}/-/g; s/^-+//; s/-+$//'
  )"

  log "Granting provider access to bound Postgres API for ${tenant_user}"
  safe_kubectl --kubeconfig "${KCP_PROVIDER_KUBECONFIG}" apply -f - >/dev/null <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: postgres-apiexport-access
rules:
  - apiGroups:
      - demo.kcp.kratix.io
    resources:
      - postgreses
    verbs:
      - get
      - list
      - create
      - patch
      - delete
  - apiGroups:
      - demo.kcp.kratix.io
    resources:
      - postgreses/status
    verbs:
      - get
      - patch
      - update
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: ${binding_name}
subjects:
  - kind: User
    name: ${binding_user}
    apiGroup: rbac.authorization.k8s.io
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: postgres-apiexport-access
EOF
}

create_cluster_accessible_kubeconfig() {
  local source="$1"
  local destination
  local cluster server

  destination="$(mktemp "${TMPDIR:-/tmp}/kcp-cluster-kubeconfig.XXXXXX")"

  cp "${source}" "${destination}"
  while read -r cluster; do
    [[ -n "${cluster}" ]] || continue
    server="$(
      safe_kubectl config view --kubeconfig "${destination}" -o "jsonpath={.clusters[?(@.name==\"${cluster}\")].cluster.server}" 2>/dev/null
    )"
    server="${server/127.0.0.1/host.docker.internal}"
    safe_kubectl config set-cluster "${cluster}" \
      --kubeconfig "${destination}" \
      --server "${server}" \
      --tls-server-name=localhost >/dev/null
  done < <(safe_kubectl config get-clusters --kubeconfig "${destination}" | tail -n +2)

  printf '%s\n' "${destination}"
}

tenant_name_from_kubeconfig() {
  local kubeconfig_file="$1"
  local workspace_server

  workspace_server="$(
    safe_kubectl config view --kubeconfig "${kubeconfig_file}" --raw --minify \
      -o 'jsonpath={.clusters[0].cluster.server}' 2>/dev/null || true
  )"

  if [[ "${workspace_server}" != *"/clusters/root:"* ]]; then
    return 1
  fi

  printf '%s\n' "${workspace_server##*/clusters/root:}"
}

normalize_tenant_kubeconfig() {
  local kubeconfig_file="$1"
  local context_name="$2"
  local current_context tmp_file

  tmp_file="$(mktemp "${kubeconfig_file}.tmp.XXXXXX")"
  safe_kubectl config view --kubeconfig "${kubeconfig_file}" --raw --minify --flatten >"${tmp_file}"
  mv "${tmp_file}" "${kubeconfig_file}"

  current_context="$(safe_kubectl config current-context --kubeconfig "${kubeconfig_file}" 2>/dev/null || true)"
  if [[ -n "${current_context}" && "${current_context}" != "${context_name}" ]]; then
    safe_kubectl config rename-context --kubeconfig "${kubeconfig_file}" "${current_context}" "${context_name}" >/dev/null
  fi
}

resolve_tenant_kubeconfig() {
  local kubeconfig_file discovered_name

  shopt -s nullglob
  for kubeconfig_file in "${TENANT_DIR}"/*.kubeconfig; do
    case "${kubeconfig_file##*/}" in
      admin.kubeconfig|provider.kubeconfig|*.cluster.kubeconfig)
        continue
        ;;
    esac

    discovered_name="$(tenant_name_from_kubeconfig "${kubeconfig_file}" || true)"
    if [[ "${discovered_name}" == "${KCP_TENANT_NAME}" ]]; then
      KCP_TENANT_KUBECONFIG="${kubeconfig_file}"
      shopt -u nullglob
      return 0
    fi
  done
  shopt -u nullglob

  return 1
}

refresh_platform_kubeconfig() {
  mkdir -p "$(dirname -- "${PLATFORM_KUBECONFIG}")"
  kind export kubeconfig --name "${PLATFORM_CLUSTER_NAME}" --kubeconfig "${PLATFORM_KUBECONFIG}" >/dev/null
}

ensure_platform_access() {
  if ! safe_kubectl --kubeconfig "${PLATFORM_KUBECONFIG}" --context "${PLATFORM_CONTEXT}" version >/dev/null 2>&1; then
    refresh_platform_kubeconfig
  fi

  safe_kubectl --kubeconfig "${PLATFORM_KUBECONFIG}" --context "${PLATFORM_CONTEXT}" version >/dev/null 2>&1 || {
    echo "unable to reach platform cluster ${PLATFORM_CLUSTER_NAME}; start or recreate it with ./scripts/setup-local-demo.sh bootstrap" >&2
    exit 1
  }
}

platform_kubectl() {
  safe_kubectl --kubeconfig "${PLATFORM_KUBECONFIG}" --context "${PLATFORM_CONTEXT}" "$@"
}

sync_tenant_access_secrets() {
  local namespace cluster_kubeconfig
  ensure_platform_access
  cluster_kubeconfig="$(create_cluster_accessible_kubeconfig "${KCP_TENANT_KUBECONFIG}")"

  for namespace in kratix-platform-system default; do
    platform_kubectl -n "${namespace}" create secret generic "${KCP_TENANT_SECRET_NAME}" \
      --from-file=config="${cluster_kubeconfig}" \
      --dry-run=client \
      -o yaml | platform_kubectl apply -f - >/dev/null
  done

  rm -f -- "${cluster_kubeconfig}"
}

ensure_bridge_script_configmap() {
  ensure_platform_access
  platform_kubectl -n default create configmap kcp-kratix-bridge \
    --from-file=bridge.py="${ROOT}/demo/kcp-bridge/bridge.py" \
    --dry-run=client \
    -o yaml | platform_kubectl apply -f - >/dev/null
}

remove_legacy_shared_bridge() {
  local namespace
  ensure_platform_access

  platform_kubectl -n default delete deployment,rolebinding,role,serviceaccount kcp-kratix-bridge \
    --ignore-not-found >/dev/null 2>&1 || true

  for namespace in kratix-platform-system default; do
    platform_kubectl -n "${namespace}" delete secret kcp-tenant-kubeconfig \
      --ignore-not-found >/dev/null 2>&1 || true
  done
}

ensure_tenant_bridge() {
  ensure_platform_access
  remove_legacy_shared_bridge
  ensure_bridge_script_configmap

  platform_kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${KCP_TENANT_BRIDGE_NAME}
  namespace: default
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: ${KCP_TENANT_BRIDGE_NAME}
  namespace: default
rules:
  - apiGroups:
      - demo.kcp.kratix.io
    resources:
      - postgreses
    verbs:
      - get
      - list
      - create
      - patch
      - delete
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ${KCP_TENANT_BRIDGE_NAME}
  namespace: default
subjects:
  - kind: ServiceAccount
    name: ${KCP_TENANT_BRIDGE_NAME}
    namespace: default
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: ${KCP_TENANT_BRIDGE_NAME}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${KCP_TENANT_BRIDGE_NAME}
  namespace: default
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: kcp-kratix-bridge
      demo.kcp.kratix.io/tenant: ${KCP_TENANT_NAME}
  template:
    metadata:
      labels:
        app.kubernetes.io/name: kcp-kratix-bridge
        demo.kcp.kratix.io/tenant: ${KCP_TENANT_NAME}
    spec:
      serviceAccountName: ${KCP_TENANT_BRIDGE_NAME}
      containers:
        - name: bridge
          image: python:3.12-alpine
          command:
            - /bin/sh
            - -c
          args:
            - |
              set -eu
              apk add --no-cache curl >/tmp/apk.log
              ARCH="\$(uname -m)"
              case "\${ARCH}" in
                x86_64) KUBECTL_ARCH=amd64 ;;
                aarch64) KUBECTL_ARCH=arm64 ;;
                *) echo "unsupported architecture: \${ARCH}" >&2; exit 1 ;;
              esac
              curl -fsSL -o /usr/local/bin/kubectl "https://dl.k8s.io/release/v1.33.0/bin/linux/\${KUBECTL_ARCH}/kubectl"
              chmod +x /usr/local/bin/kubectl
              exec python3 /app/bridge.py
          env:
            - name: KCP_KUBECONFIG
              value: /kubeconfigs/kcp/config
            - name: KCP_WORKSPACE
              value: ${KCP_TENANT_PATH}
            - name: KCP_RESOURCE_NAMESPACE
              value: default
          volumeMounts:
            - name: bridge-script
              mountPath: /app
              readOnly: true
            - name: kcp-tenant-kubeconfig
              mountPath: /kubeconfigs/kcp
              readOnly: true
      volumes:
        - name: bridge-script
          configMap:
            name: kcp-kratix-bridge
            defaultMode: 0555
        - name: kcp-tenant-kubeconfig
          secret:
            secretName: ${KCP_TENANT_SECRET_NAME}
EOF

  platform_kubectl rollout restart deployment/"${KCP_TENANT_BRIDGE_NAME}" -n default >/dev/null
  platform_kubectl rollout status deployment/"${KCP_TENANT_BRIDGE_NAME}" -n default --timeout=5m >/dev/null
}

merge_demo_into_local_kubeconfig() {
  local target_kubeconfig tmp_file

  target_kubeconfig="${HOME}/.kube/config"
  mkdir -p "$(dirname -- "${target_kubeconfig}")"
  touch "${target_kubeconfig}"

  tmp_file="$(mktemp "${TMPDIR:-/tmp}/kubeconfig-merged.XXXXXX")"
  if KUBECONFIG="${KCP_TENANT_KUBECONFIG}:${target_kubeconfig}" \
      safe_kubectl config view --flatten >"${tmp_file}"; then
    mv "${tmp_file}" "${target_kubeconfig}"
    log "Merged kcp tenant context ${KCP_TENANT_CONTEXT} into ${target_kubeconfig}"
  else
    rm -f -- "${tmp_file}"
    log "Warning: failed to merge kcp tenant context into ${target_kubeconfig}; use 'source .demo/env.sh' instead"
  fi
}

write_active_tenant_env() {
  mkdir -p "${STATE_DIR}"
  cat >"${ENV_FILE}" <<EOF
export PATH="${BIN_DIR}:\$PATH"
export DEMO_ROOT="${ROOT}"
export PLATFORM_CONTEXT="${PLATFORM_CONTEXT}"
export PLATFORM_KUBECONFIG="${PLATFORM_KUBECONFIG}"
export KCP_KUBECONFIG="${KCP_KUBECONFIG}"
export KCP_PROVIDER_KUBECONFIG="${KCP_PROVIDER_KUBECONFIG}"
export KCP_TENANT_KUBECONFIG="${KCP_TENANT_KUBECONFIG}"
export DEMO_BASE_KUBECONFIG="\${DEMO_BASE_KUBECONFIG:-\${KUBECONFIG:-\$HOME/.kube/config}}"
export KUBECONFIG="${KCP_TENANT_KUBECONFIG}:${PLATFORM_KUBECONFIG}:\${DEMO_BASE_KUBECONFIG}"
export KCP_PORT="${KCP_PORT}"
export KCP_ETCD_CLIENT_PORT="${KCP_ETCD_CLIENT_PORT}"
export KCP_ETCD_PEER_PORT="${KCP_ETCD_PEER_PORT}"
export KCP_PROVIDER_PATH="${KCP_PROVIDER_PATH}"
export KCP_TENANT_NAME="${KCP_TENANT_NAME}"
export KCP_TENANT_PATH="${KCP_TENANT_PATH}"
export KCP_PROVIDER_CONTEXT="${KCP_PROVIDER_CONTEXT}"
export KCP_TENANT_CONTEXT="${KCP_TENANT_CONTEXT}"
export KCP_TENANT_WS_CONTEXT="${KCP_TENANT_WS_CONTEXT}"
export KCP_CONTEXT="${KCP_TENANT_CONTEXT}"
EOF
}

print_tenants() {
  local kubeconfig_file tenant_name active_tenant found_any
  declare -A seen_tenants=()

  active_tenant=""
  if [[ -f "${ENV_FILE}" ]]; then
    # shellcheck disable=SC1090
    source "${ENV_FILE}"
    active_tenant="${KCP_TENANT_NAME:-${KCP_TENANT_PATH##*:}}"
  fi

  found_any="false"
  shopt -s nullglob
  for kubeconfig_file in "${TENANT_DIR}"/*.kubeconfig; do
    case "${kubeconfig_file##*/}" in
      admin.kubeconfig|provider.kubeconfig|*.cluster.kubeconfig)
        continue
        ;;
    esac

    tenant_name="$(tenant_name_from_kubeconfig "${kubeconfig_file}" || true)"
    [[ -n "${tenant_name}" ]] || continue
    [[ -z "${seen_tenants[${tenant_name}]:-}" ]] || continue
    seen_tenants["${tenant_name}"]=1

    if [[ "${tenant_name}" == "${active_tenant}" ]]; then
      printf '* %s\n' "${tenant_name}"
    else
      printf '  %s\n' "${tenant_name}"
    fi
    found_any="true"
  done
  shopt -u nullglob

  if [[ "${found_any}" != "true" ]]; then
    echo "  (none)"
  fi
}
