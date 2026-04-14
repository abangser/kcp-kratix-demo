#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
source "${ROOT}/scripts/lib/tenant-common.sh"

usage() {
  cat <<EOF
Usage: ./scripts/list-tenants.sh

Lists locally available tenants. The active tenant is marked with *.
EOF
}

main() {
  if [[ "${1:-}" =~ ^(-h|--help|help)$ ]]; then
    usage
    exit 0
  fi

  if [[ "$#" -ne 0 ]]; then
    usage >&2
    exit 1
  fi

  print_tenants
}

main "$@"
