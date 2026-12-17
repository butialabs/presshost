#!/usr/bin/env bash
set -euo pipefail

DOCKERFILE="${DOCKERFILE:-Dockerfile}"
BASE_IMAGE="${BASE_IMAGE:-debian:trixie-slim}"
GITHUB_OUTPUT="${GITHUB_OUTPUT:-/dev/stdout}"
GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
RUNNER_TEMP="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
BODY_FILE="$RUNNER_TEMP/deps-body.md"

get_arg() {
    sed -nE "s/^ARG $1=(.*)$/\1/p" "$DOCKERFILE" | head -n1
}

warn() { echo "::warning::$*" >&2; }

PHP_VERSION=$(get_arg PHP_VERSION)
[ -n "$PHP_VERSION" ] || { echo "::error::PHP_VERSION not found in $DOCKERFILE"; exit 1; }

# name|ARG|source url
ITEMS=(
    "php${PHP_VERSION}|PHP_PACKAGE_VERSION|https://packages.sury.org/php/"
    "nginx|NGINX_VERSION|https://tracker.debian.org/pkg/nginx"
    "valkey|VALKEY_VERSION|https://tracker.debian.org/pkg/valkey"
    "composer|COMPOSER_VERSION|https://github.com/composer/composer/releases"
    "wp-cli|WPCLI_VERSION|https://github.com/wp-cli/wp-cli/releases"
    "s6-overlay|S6_OVERLAY_VERSION|https://github.com/just-containers/s6-overlay/releases"
    "supercronic|SUPERCRONIC_VERSION|https://github.com/aptible/supercronic/releases"
)

declare -A CURRENT LATEST
for item in "${ITEMS[@]}"; do
    IFS='|' read -r _ arg _ <<< "$item"
    CURRENT[$arg]=$(get_arg "$arg")
done

# ── apt packages: resolve candidates inside the base image ──────────────────
APT_OUT=$(docker run --rm -i \
    -e PHP_VERSION="$PHP_VERSION" \
    -e CUR_PHP="${CURRENT[PHP_PACKAGE_VERSION]}" \
    -e CUR_VALKEY="${CURRENT[VALKEY_VERSION]}" \
    "$BASE_IMAGE" bash -s <<'EOF'
set -eu
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null
apt-get install -y -qq --no-install-recommends curl ca-certificates >/dev/null
curl -fsSL https://packages.sury.org/php/apt.gpg -o /etc/apt/trusted.gpg.d/php.gpg
. /etc/os-release
echo "deb https://packages.sury.org/php/ ${VERSION_CODENAME} main" > /etc/apt/sources.list.d/php.list
apt-get update -qq >/dev/null

candidate() { apt-cache policy "$1" | awk '/Candidate:/ {print $2}'; }
has_version() { apt-cache madison "$1" | awk -F'|' '{gsub(/ /,"",$2); print $2}' | grep -qxF "$2"; }

php=$(candidate "php${PHP_VERSION}-fpm")
for ext in cli common mysql curl gd intl mbstring xml zip bcmath opcache; do
    if ! has_version "php${PHP_VERSION}-${ext}" "$php"; then
        echo "php${PHP_VERSION}-${ext} has no $php yet, keeping current" >&2
        php="$CUR_PHP"
        break
    fi
done

valkey=$(candidate valkey-server)
if ! has_version valkey-tools "$valkey"; then
    echo "valkey-tools has no $valkey yet, keeping current" >&2
    valkey="$CUR_VALKEY"
fi

echo "PHP_PACKAGE_VERSION=$php"
echo "NGINX_VERSION=$(candidate nginx)"
echo "VALKEY_VERSION=$valkey"
EOF
) || { warn "apt lookup failed"; APT_OUT=""; }

while IFS='=' read -r key value; do
    [ -n "$key" ] && LATEST[$key]="$value"
done <<< "$APT_OUT"

# ── upstream releases ───────────────────────────────────────────────────────
gh_latest() {
    local tag
    tag=$(gh api "repos/$1/releases/latest" --jq .tag_name 2>/dev/null) || { warn "lookup failed for $1"; return 0; }
    echo "${tag#v}"
}

LATEST[COMPOSER_VERSION]=$(curl -fsSL https://getcomposer.org/versions 2>/dev/null | jq -r '.stable[0].version // empty') \
    || { warn "lookup failed for composer"; LATEST[COMPOSER_VERSION]=""; }
LATEST[WPCLI_VERSION]=$(gh_latest wp-cli/wp-cli)
LATEST[S6_OVERLAY_VERSION]=$(gh_latest just-containers/s6-overlay)
LATEST[SUPERCRONIC_VERSION]=$(gh_latest aptible/supercronic)

# ── compare and apply ───────────────────────────────────────────────────────
NAMES=()
ROWS=()
for item in "${ITEMS[@]}"; do
    IFS='|' read -r name arg url <<< "$item"
    cur="${CURRENT[$arg]:-}"
    new="${LATEST[$arg]:-}"

    if [ -z "$cur" ]; then warn "ARG $arg not found in $DOCKERFILE"; continue; fi
    if [ -z "$new" ] || [ "$new" = "(none)" ]; then warn "no version found for $name"; continue; fi
    if [[ ! "$new" =~ ^[0-9A-Za-z.+:~-]+$ ]]; then warn "unexpected version '$new' for $name"; continue; fi

    if dpkg --compare-versions "$new" gt "$cur"; then
        echo "$name: $cur -> $new"
        sed -i "s|^ARG $arg=.*|ARG $arg=$new|" "$DOCKERFILE"
        NAMES+=("$name")
        ROWS+=("| [$name]($url) | \`$cur\` | \`$new\` |")
    else
        echo "$name: $cur is up to date (latest $new)"
    fi
done

if [ ${#NAMES[@]} -eq 0 ]; then
    echo "changed=false" >> "$GITHUB_OUTPUT"
    echo "All pinned Dockerfile versions are up to date." >> "$GITHUB_STEP_SUMMARY"
    exit 0
fi

{
    echo "Updates the versions pinned in the \`Dockerfile\`."
    echo ""
    echo "| Package | From | To |"
    echo "|---|---|---|"
    printf '%s\n' "${ROWS[@]}"
    echo ""
    echo "_Opened automatically by the **Update dependencies** workflow._"
} > "$BODY_FILE"

cat "$BODY_FILE" >> "$GITHUB_STEP_SUMMARY"

JOINED=$(IFS=,; echo "${NAMES[*]}")
{
    echo "changed=true"
    echo "names=${JOINED//,/, }"
} >> "$GITHUB_OUTPUT"
