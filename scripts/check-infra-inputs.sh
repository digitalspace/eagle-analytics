#!/usr/bin/env bash
set -euo pipefail

# Checks the values azure/main.<env>.bicepparam reads with readEnvironmentVariable, before
# .github/workflows/infra.yaml runs a what-if or a deploy. Values are never printed.

usage() {
  cat <<'EOF'
check-infra-inputs.sh

  Exits 2 when either variable below is unset, or holds whitespace or a literal backslash-n.
  The param files read both with no fallback, and the app settings take them verbatim.

  FRONT_DOOR_ID              the eagle-edge profile's own id, which decides whether
                             X-Azure-SocketIP is trusted as the client address.
  BUDGET_CONTACT_EMAIL       address the budget thresholds notify.
EOF
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  '') ;;
  *) usage >&2; exit 2 ;;
esac

for VAR in FRONT_DOOR_ID BUDGET_CONTACT_EMAIL; do
  VALUE="${!VAR:-}"
  if [ -z "$VALUE" ]; then
    echo "${VAR} is not set. See --help." >&2
    exit 2
  fi
  # A Front Door id that fails to match makes the app take its caller's address as the visitor's.
  case "$VALUE" in
    *[[:space:]]*|*'\n'*)
      echo "${VAR} contains whitespace or an escaped newline. Set it again as a single line." >&2
      exit 2
      ;;
  esac
done
