#!/usr/bin/env bash
set -euo pipefail

sdk_path="android/app/libs/discord_partner_sdk.aar"
expected_sha="${DISCORD_SOCIAL_SDK_SHA256:-}"

verify_sdk() {
  local path="$1"
  unzip -tq "$path" >/dev/null
  if [[ -n "$expected_sha" ]]; then
    if [[ ! "$expected_sha" =~ ^[[:xdigit:]]{64}$ ]]; then
      echo "DISCORD_SOCIAL_SDK_SHA256 must be a 64-character SHA-256 digest." >&2
      exit 1
    fi
    printf '%s  %s\n' "$expected_sha" "$path" | sha256sum --check --status || {
      echo "Discord Social SDK AAR checksum did not match DISCORD_SOCIAL_SDK_SHA256." >&2
      exit 1
    }
  fi
}

if [[ -f "$sdk_path" ]]; then
  verify_sdk "$sdk_path"
  echo "Discord Social SDK AAR is available."
  exit 0
fi

sdk_url="${DISCORD_SOCIAL_SDK_URL:-}"
if [[ -z "$sdk_url" && -z "$expected_sha" && -z "${DISCORD_SOCIAL_SDK_TOKEN:-}" ]]; then
  echo "Discord Social SDK AAR is not configured; continuing without Android Discord RPC."
  exit 0
fi

if [[ -z "$sdk_url" || -z "$expected_sha" ]]; then
  cat >&2 <<'EOF'
Discord Social SDK download is partially configured. Set both required secrets:
  discord_social_sdk_url       HTTPS URL for the versioned AAR in private storage
  discord_social_sdk_sha256    SHA-256 digest for that AAR
  discord_social_sdk_token     Optional bearer token for private storage
EOF
  exit 1
fi

mkdir -p "$(dirname "$sdk_path")"
tmp_path="$(mktemp "${sdk_path}.XXXXXX")"
trap 'rm -f "$tmp_path"' EXIT

curl_args=(
  --fail
  --silent
  --show-error
  --location
  --retry 3
  --max-time 300
  --header "Accept: application/octet-stream"
)
if [[ -n "${DISCORD_SOCIAL_SDK_TOKEN:-}" ]]; then
  curl_args+=(--header "Authorization: Bearer ${DISCORD_SOCIAL_SDK_TOKEN}")
fi
curl "${curl_args[@]}" "$sdk_url" --output "$tmp_path"
verify_sdk "$tmp_path"
mv "$tmp_path" "$sdk_path"
trap - EXIT
echo "Downloaded and verified Discord Social SDK AAR."
