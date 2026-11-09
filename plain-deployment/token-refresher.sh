#!/usr/bin/env bash
#
# Sidecar: exchange the GitHub App key for an org-level runner registration
# token and removal token, and keep them fresh in /shared.
#
# GitHub App -> JWT (signed with openssl) -> installation token -> runner token.
# Uses only bash, curl and openssl, all present in ubi9/ubi.
set -uo pipefail

API=https://api.github.com
KEY=/etc/github-app/github_app_private_key
APP_ID="$(cat /etc/github-app/github_app_id)"
INSTALLATION_ID="$(cat /etc/github-app/github_app_installation_id)"
REFRESH_SECONDS="${REFRESH_SECONDS:-1800}"   # tokens live 1h

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
json_token() { grep -o '"token": *"[^"]*"' | head -1 | cut -d'"' -f4; }

gh_post() {  # gh_post <bearer> <path>
  curl -fsS -X POST \
    -H "Authorization: Bearer $1" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "$API$2"
}

refresh() {
  local now header payload sig jwt inst reg rem
  now="$(date +%s)"
  header="$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)"
  payload="$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' \
    $((now - 60)) $((now + 540)) "$APP_ID" | b64url)"
  sig="$(printf '%s.%s' "$header" "$payload" \
    | openssl dgst -sha256 -sign "$KEY" | b64url)" || return 1
  jwt="$header.$payload.$sig"

  inst="$(gh_post "$jwt" "/app/installations/$INSTALLATION_ID/access_tokens" | json_token)"
  [ -n "$inst" ] || return 1

  reg="$(gh_post "$inst" "/orgs/$GITHUB_ORG/actions/runners/registration-token" | json_token)"
  rem="$(gh_post "$inst" "/orgs/$GITHUB_ORG/actions/runners/remove-token" | json_token)"
  [ -n "$reg" ] && [ -n "$rem" ] || return 1

  # write-then-rename so the runner never reads a half-written file
  printf '%s' "$reg" > /shared/.reg && mv /shared/.reg /shared/registration-token
  printf '%s' "$rem" > /shared/.rem && mv /shared/.rem /shared/remove-token
}

trap 'exit 0' TERM INT
while true; do
  if refresh; then
    echo "$(date -u +%FT%TZ) tokens refreshed"
    sleep "$REFRESH_SECONDS" & wait $!
  else
    echo "$(date -u +%FT%TZ) token refresh failed, retrying in 30s" >&2
    sleep 30 & wait $!
  fi
done
