#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
source "${ROOT}/scripts/lib/tenant-common.sh"
LOG_DIR="${STATE_DIR}/logs"
KCP_LOG="${LOG_DIR}/kcp.log"
KCP_PID_FILE="${KCP_HOME}/kcp.pid"
DEFAULT_TENANT="${DEFAULT_TENANT:-kcp-demo-tenant}"
KCP_PORT="${KCP_PORT:-6443}"
KCP_ETCD_CLIENT_PORT="${KCP_ETCD_CLIENT_PORT:-2379}"
KCP_ETCD_PEER_PORT="${KCP_ETCD_PEER_PORT:-2380}"
PROMISE_FILE="${PROMISE_FILE:-${ROOT}/demo/promise.yaml}"
KCP_RELEASE_TAG="${KCP_RELEASE_TAG:-$(curl -fsSL https://api.github.com/repos/kcp-dev/kcp/releases/latest | jq -r .tag_name)}"
KCP_RELEASE_VERSION="${KCP_RELEASE_TAG#v}"
KRATIX_INSTALLER_IMAGE="${KRATIX_INSTALLER_IMAGE:-syntasso/kratix-quick-start-installer:latest}"
OS="$(uname | tr '[:upper:]' '[:lower:]')"
ARCH="$(uname -m)"

case "${ARCH}" in
  arm64|aarch64) ARCH="arm64" ;;
  x86_64|amd64) ARCH="amd64" ;;
  *)
    echo "unsupported architecture: ${ARCH}" >&2
    exit 1
    ;;
esac

usage() {
  cat <<EOF
Usage: ./scripts/setup-local-demo.sh [bootstrap]

Commands:
  bootstrap  Create the local platform, publish the API, and create the active tenant. (default)
EOF
}

require_command() {
  local command="$1"
  command -v "${command}" >/dev/null 2>&1 || {
    echo "missing required command: ${command}" >&2
    exit 1
  }
}

docker_pull_public_image() {
  local image="$1"
  local docker_config

  docker_config="$(mktemp -d)"
  printf '{\n  "auths": {}\n}\n' >"${docker_config}/config.json"

  # Use an isolated config so public pulls do not consult local credential helpers or pull hooks.
  DOCKER_CONFIG="${docker_config}" docker pull --platform "linux/${ARCH}" "${image}" >/dev/null
  rm -rf -- "${docker_config}"
}

wait_for_job_completion_or_failure() {
  local context="$1"
  local namespace="$2"
  local job_name="$3"
  local attempts="$4"
  local succeeded failed

  for _ in $(seq 1 "${attempts}"); do
    succeeded="$(
      kubectl --kubeconfig "${PLATFORM_KUBECONFIG}" --context "${context}" get job "${job_name}" -n "${namespace}" \
        -o jsonpath='{.status.succeeded}' 2>/dev/null || true
    )"
    failed="$(
      kubectl --kubeconfig "${PLATFORM_KUBECONFIG}" --context "${context}" get job "${job_name}" -n "${namespace}" \
        -o jsonpath='{.status.failed}' 2>/dev/null || true
    )"

    if [[ "${succeeded}" == "1" ]]; then
      return 0
    fi

    if [[ -n "${failed}" && "${failed}" != "0" ]]; then
      return 1
    fi

    sleep 2
  done

  return 1
}

port_is_listening() {
  local port="$1"

  if ! command -v lsof >/dev/null 2>&1; then
    return 1
  fi

  lsof -nP -iTCP:"${port}" -sTCP:LISTEN >/dev/null 2>&1
}

select_free_port() {
  local current_port="$1"
  local label="$2"
  local candidate

  if ! port_is_listening "${current_port}"; then
    printf '%s\n' "${current_port}"
    return
  fi

  for candidate in $(seq "${current_port}" $((current_port + 20))); do
    if ! port_is_listening "${candidate}"; then
      log "Port ${current_port} is in use; selecting ${candidate} for ${label}"
      printf '%s\n' "${candidate}"
      return
    fi
  done

  echo "failed to find a free port for ${label} starting at ${current_port}" >&2
  exit 1
}

select_kcp_ports() {
  KCP_PORT="$(select_free_port "${KCP_PORT}" "kcp")"
  KCP_ETCD_CLIENT_PORT="$(select_free_port "${KCP_ETCD_CLIENT_PORT}" "embedded etcd client")"
  KCP_ETCD_PEER_PORT="$(select_free_port "${KCP_ETCD_PEER_PORT}" "embedded etcd peer")"

  if [[ "${KCP_ETCD_CLIENT_PORT}" == "${KCP_ETCD_PEER_PORT}" ]]; then
    KCP_ETCD_PEER_PORT="$(select_free_port "$((KCP_ETCD_CLIENT_PORT + 1))" "embedded etcd peer")"
  fi
}

sync_kcp_port_from_kubeconfig() {
  local server

  if [[ ! -f "${KCP_KUBECONFIG}" ]]; then
    return
  fi

  server="$(
    kubectl config view --kubeconfig "${KCP_KUBECONFIG}" --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true
  )"
  if [[ "${server}" =~ ^https://[^:]+:([0-9]+) ]]; then
    KCP_PORT="${BASH_REMATCH[1]}"
  fi
}

download_kcp_asset() (
  local asset_name="$1"
  local tmp_dir
  tmp_dir="$(mktemp -d)"
  log "Downloading ${asset_name} into ${tmp_dir}"
  trap 'rm -rf -- "${tmp_dir}"' EXIT

  curl -fsSL \
    -o "${tmp_dir}/asset.tgz" \
    "https://github.com/kcp-dev/kcp/releases/download/${KCP_RELEASE_TAG}/${asset_name}"
  tar -xzf "${tmp_dir}/asset.tgz" -C "${tmp_dir}"
  find "${tmp_dir}" -type f -perm -u+x -exec cp {} "${BIN_DIR}/" \;
  log "Installed binaries from ${asset_name}"
)

install_kcp_binaries() {
  mkdir -p "${BIN_DIR}"
  PATH="${BIN_DIR}:${PATH}"
  log "Ensuring kcp binaries are installed in ${BIN_DIR}"

  if [[ ! -x "${BIN_DIR}/kcp" ]]; then
    download_kcp_asset "kcp_${KCP_RELEASE_VERSION}_${OS}_${ARCH}.tar.gz"
  fi

  if [[ ! -x "${BIN_DIR}/kubectl-ws" ]]; then
    download_kcp_asset "kubectl-ws-plugin_${KCP_RELEASE_VERSION}_${OS}_${ARCH}.tar.gz"
  fi

  if [[ ! -x "${BIN_DIR}/kubectl-kcp" ]]; then
    download_kcp_asset "kubectl-kcp-plugin_${KCP_RELEASE_VERSION}_${OS}_${ARCH}.tar.gz"
  fi

  chmod +x "${BIN_DIR}/kcp" "${BIN_DIR}/kubectl-ws" "${BIN_DIR}/kubectl-kcp"
  log "kcp binaries are ready"
}

ensure_platform_cluster() {
  if ! kind get clusters | grep -qx "${PLATFORM_CLUSTER_NAME}"; then
    log "Creating kind cluster ${PLATFORM_CLUSTER_NAME}"
    kind create cluster --name "${PLATFORM_CLUSTER_NAME}" >/dev/null
    log "Created kind cluster ${PLATFORM_CLUSTER_NAME}"
  else
    log "Reusing existing kind cluster ${PLATFORM_CLUSTER_NAME}"
  fi

  refresh_platform_kubeconfig
}

install_kratix() {
  local installer_manifest installer_namespace controller_namespace
  log "Installing Kratix on ${PLATFORM_CONTEXT}"
  installer_manifest="https://github.com/syntasso/kratix/releases/download/latest/kratix-quick-start-installer.yaml"

  log "Preloading Kratix installer image ${KRATIX_INSTALLER_IMAGE}"
  docker_pull_public_image "${KRATIX_INSTALLER_IMAGE}"
  kind load docker-image "${KRATIX_INSTALLER_IMAGE}" --name "${PLATFORM_CLUSTER_NAME}" >/dev/null

  platform_kubectl apply \
    -f "${installer_manifest}" >/dev/null

  installer_namespace="default"
  if ! platform_kubectl get job/kratix-quick-start-installer -n "${installer_namespace}" >/dev/null 2>&1; then
    installer_namespace="kratix-platform-system"
  fi

  log "Waiting for Kratix quick-start installer job"
  wait_for_job_completion_or_failure "${PLATFORM_CONTEXT}" "${installer_namespace}" "kratix-quick-start-installer" 450 \
    || log "Kratix quick-start installer job did not report complete; continuing with explicit readiness checks"

  log "Waiting for Kratix controller deployment to appear"
  controller_namespace=""
  for _ in $(seq 1 300); do
    controller_namespace="$(
      platform_kubectl get deployment -A \
        -o jsonpath='{range .items[?(@.metadata.name=="kratix-platform-controller-manager")]}{.metadata.namespace}{"\n"}{end}' \
        2>/dev/null | head -n 1
    )"
    if [[ -n "${controller_namespace}" ]]; then
      break
    fi
    sleep 2
  done

  if [[ -z "${controller_namespace}" ]]; then
    echo "timed out waiting for Kratix controller deployment to be created" >&2
    return 1
  fi

  log "Waiting for Kratix controller deployment"
  platform_kubectl wait \
    --for=condition=available \
    deployment/kratix-platform-controller-manager \
    -n "${controller_namespace}" \
    --timeout=10m >/dev/null
  ensure_kratix_worker_ready
  log "Kratix is ready"
}

ensure_kratix_worker_ready() {
  local ready

  ready=""
  log "Waiting for Kratix worker bootstrap job"
  until platform_kubectl get job/minio-create-bucket -n default >/dev/null 2>&1; do
    sleep 2
  done
  platform_kubectl wait \
    --for=condition=complete \
    job/minio-create-bucket \
    -n default \
    --timeout=10m >/dev/null

  log "Waiting for Flux bucket source"
  until platform_kubectl get bucket.source.toolkit.fluxcd.io/kratix -n flux-system >/dev/null 2>&1; do
    sleep 2
  done

  until [[ "${ready}" == "True" ]]; do
    ready="$(
      platform_kubectl get bucket.source.toolkit.fluxcd.io/kratix -n flux-system \
        -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true
    )"
    if [[ "${ready}" != "True" ]]; then
      platform_kubectl annotate bucket.source.toolkit.fluxcd.io/kratix -n flux-system \
        reconcile.fluxcd.io/requestedAt="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --overwrite >/dev/null 2>&1 || true
      sleep 5
    fi
  done

  log "Waiting for Kratix workload kustomizations"
  for kustomization in kratix-workload-dependencies kratix-workload-resources; do
    ready=""
    until [[ "${ready}" == "True" ]]; do
      ready="$(
        platform_kubectl get kustomization "${kustomization}" -n flux-system \
          -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true
      )"
      if [[ "${ready}" != "True" ]]; then
        platform_kubectl annotate kustomization "${kustomization}" -n flux-system \
          reconcile.fluxcd.io/requestedAt="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
          --overwrite >/dev/null 2>&1 || true
        sleep 5
      fi
    done
  done

  log "Waiting for Kratix worker namespace"
  until platform_kubectl get namespace kratix-worker-system >/dev/null 2>&1; do
    sleep 2
  done
}

start_kcp_if_needed() {
  mkdir -p "${KCP_HOME}" "${LOG_DIR}"
  PATH="${BIN_DIR}:${PATH}"

  if [[ -f "${KCP_PID_FILE}" ]] && kill -0 "$(cat "${KCP_PID_FILE}")" >/dev/null 2>&1; then
    sync_kcp_port_from_kubeconfig
    log "kcp is already running with pid $(cat "${KCP_PID_FILE}")"
    return
  fi

  select_kcp_ports

  if [[ -f "${KCP_PID_FILE}" ]]; then
    rm -f "${KCP_PID_FILE}"
  fi

  if [[ -d "${KCP_HOME}/.kcp" ]] || [[ -f "${KCP_KUBECONFIG}" ]]; then
    log "Removing stale kcp state before starting a fresh demo control plane"
    rm -rf "${KCP_HOME}/.kcp"
    rm -f "${KCP_HOME}"/*.kubeconfig
  fi

  log "Starting kcp; logs will be written to ${KCP_LOG}"
  (
    cd "${KCP_HOME}"
    nohup "${BIN_DIR}/kcp" start \
      --bind-address=0.0.0.0 \
      --external-hostname=127.0.0.1 \
      --secure-port="${KCP_PORT}" \
      --embedded-etcd-client-port="${KCP_ETCD_CLIENT_PORT}" \
      --embedded-etcd-peer-port="${KCP_ETCD_PEER_PORT}" \
      --kubeconfig-path="${KCP_KUBECONFIG}" \
      < /dev/null >"${KCP_LOG}" 2>&1 &
    echo $! >"${KCP_PID_FILE}"
    disown
  )
  log "Started kcp with pid $(cat "${KCP_PID_FILE}")"
}

seed_kcp_workspaces() {
  PATH="${BIN_DIR}:${PATH}"
  log "Seeding provider workspace in kcp"

  log "Waiting for root workspace types to finish bootstrapping"
  until kcp_kubectl get workspacetype root >/dev/null 2>&1 \
    && kcp_kubectl get workspacetype universal >/dev/null 2>&1; do
    sleep 2
  done

  kcp_kubectl apply -f "${ROOT}/demo/workspacetype.yaml" >/dev/null
  kcp_kubectl apply -f - >/dev/null <<EOF
apiVersion: tenancy.kcp.io/v1alpha1
kind: Workspace
metadata:
  name: ${KCP_PROVIDER_PATH##*:}
  labels:
    demo.kcp.kratix.io/role: provider
spec:
  type:
    name: demo-universal
    path: root
EOF

  log "Waiting for workspace ${KCP_PROVIDER_PATH##*:} to become ready"
  wait_for_workspace_ready "${KCP_PROVIDER_PATH##*:}"

  env -u KUBECONFIG KUBECONFIG="${KCP_KUBECONFIG}" kubectl ws --context "${KCP_BOOTSTRAP_CONTEXT}" --user "${KCP_BOOTSTRAP_USER}" "${KCP_PROVIDER_CONTEXT}" >/dev/null
  log "Seeded provider workspace"
}

write_provider_kubeconfig() {
  PATH="${BIN_DIR}:${PATH}"
  log "Writing provider kubeconfig"

  cp "${KCP_KUBECONFIG}" "${KCP_PROVIDER_KUBECONFIG}"
  env -u KUBECONFIG KUBECONFIG="${KCP_PROVIDER_KUBECONFIG}" kubectl ws "${KCP_PROVIDER_CONTEXT}" >/dev/null
  safe_kubectl config set-context --kubeconfig "${KCP_PROVIDER_KUBECONFIG}" --current --user=shard-admin >/dev/null
  log "Provider kubeconfig is ready"
}

create_provider_access_secrets() {
  local namespace cluster_kubeconfig
  log "Creating platform secrets for provider kcp access"
  cluster_kubeconfig="$(create_cluster_accessible_kubeconfig "${KCP_PROVIDER_KUBECONFIG}")"

  for namespace in kratix-platform-system default; do
    platform_kubectl -n "${namespace}" create secret generic kcp-provider-kubeconfig \
      --from-file=config="${cluster_kubeconfig}" \
      --dry-run=client \
      -o yaml | platform_kubectl apply -f - >/dev/null
  done
  rm -f -- "${cluster_kubeconfig}"
  log "Provider platform secrets are ready"
}

apply_promise() {
  log "Applying promise from ${PROMISE_FILE}"

  if platform_kubectl get promise postgres >/dev/null 2>&1; then
    log "Deleting existing postgres promise so configure workflows rerun against the fresh kcp instance"
    platform_kubectl delete promise postgres --wait=true >/dev/null
  fi

  platform_kubectl apply -f "${PROMISE_FILE}" >/dev/null

  log "Waiting for postgres promise CRD"
  until platform_kubectl get crd postgreses.demo.kcp.kratix.io >/dev/null 2>&1; do
    sleep 2
  done
  log "Promise CRD is available"

  wait_for_provider_export
}

bootstrap() {
  log "Checking required commands"
  require_command curl
  require_command docker
  require_command jq
  require_command kind
  require_command kubectl
  require_command tar

  log "Starting local setup"


  log "  Managing Kratix setup"
  ensure_platform_cluster
  install_kratix

  log "  Managing kcp setup"
  install_kcp_binaries
  start_kcp_if_needed
  wait_for_kcp true
  seed_kcp_workspaces
  write_provider_kubeconfig
  create_provider_access_secrets

  log "  Managing initial example setup"
  apply_promise
  "${ROOT}/scripts/create-tenant.sh" "${DEFAULT_TENANT}"

  log "Local environment is ready"
}

main() {
  if [[ "${1:-}" =~ ^(-h|--help|help)$ ]]; then
    usage
    return
  fi

  if [[ $# -gt 1 ]] || [[ -n "${1:-}" && "${1}" != "bootstrap" ]]; then
    echo "unknown command: ${1}" >&2
    usage >&2
    exit 1
  fi

  bootstrap
}

main "$@"
