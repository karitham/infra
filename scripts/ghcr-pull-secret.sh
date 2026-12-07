#!/usr/bin/env bash
# Write apps/atrium/secret.yaml: a ghcr.io pull secret, encrypted with sops.
#
#   GHCR_TOKEN=<token with read:packages> ./scripts/ghcr-pull-secret.sh
#
# A fine-grained token needs Repository access to karitham/atrium and the
# "Packages: Read" permission; a classic token needs the read:packages scope.
# The token is never written to disk in plaintext: the manifest is created,
# encrypted in place, and removed if anything fails.
set -euo pipefail

token="${GHCR_TOKEN:?set GHCR_TOKEN to a token with read:packages}"
user="${GHCR_USER:-karitham}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
target="$repo_root/apps/atrium/secret.yaml"

auth="$(printf '%s' "$user:$token" | base64 | tr -d '\n')"
config="$(printf '{"auths":{"ghcr.io":{"auth":"%s"}}}' "$auth")"

cleanup() {
  if [ -f "$target" ] && ! grep -q '^sops:' "$target"; then
    rm -f "$target"
  fi
}
trap cleanup EXIT

umask 077
cat >"$target" <<EOF
# ghcr.io pull secret for the atrium namespace. stringData is encrypted by sops.
# Regenerate with: GHCR_TOKEN=<token with read:packages> ./scripts/ghcr-pull-secret.sh
apiVersion: v1
kind: Secret
metadata:
  name: ghcr-pull
  namespace: atrium
type: kubernetes.io/dockerconfigjson
stringData:
  .dockerconfigjson: |
    $config
EOF

sops --encrypt --in-place "$target"
echo "wrote $target"
