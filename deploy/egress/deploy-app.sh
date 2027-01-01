#!/bin/sh
# Update the production reviewer, proxy, and ingress images without dropping egress.
# The host compose file and production.env stay in place. This script does
# not delete networks, nft tables, backups, or the proxy and relay.
set -eu

app_dir="${APP_DIR:-/srv/apps/valentinvera-reviewer}"
rules="${EGRESS_RULES:-/usr/local/sbin/valentinvera-reviewer-egress}"
docker_cmd="${EGRESS_DOCKER:-docker}"
ready_dir="${EGRESS_READY_DIR:-/run/valentinvera-reviewer-egress}"
curl_cmd="${EGRESS_CURL:-curl}"
health_attempts="${EGRESS_HEALTH_ATTEMPTS:-30}"
health_sleep="${EGRESS_HEALTH_SLEEP:-2}"

# authorized_keys ForceCommand runs this script. The client command is
# SSH_ORIGINAL_COMMAND, not argv: "valentinvera-reviewer <sha>". The token
# is one line on stdin. A direct "deploy-app <sha>" still uses argv.
if [ -n "${SSH_ORIGINAL_COMMAND:-}" ]; then
  # shellcheck disable=SC2086
  set -- ${SSH_ORIGINAL_COMMAND}
  if [ "${1:-}" != "valentinvera-reviewer" ] || [ $# -ne 2 ]; then
    echo "refusing command: ${SSH_ORIGINAL_COMMAND}" >&2
    exit 1
  fi
  sha=$2
  if [ -z "${GITHUB_TOKEN:-}" ]; then
    IFS= read -r GITHUB_TOKEN || true
  fi
elif [ $# -eq 1 ]; then
  sha=$1
else
  echo "usage: deploy-app.sh GIT_SHA" >&2
  exit 1
fi
printf '%s\n' "$sha" | grep -Eq '^[0-9a-f]{7,40}$' || {
  echo "refusing image sha $sha" >&2
  exit 1
}

image="ghcr.io/valentinvera/valentinvera-reviewer:${sha}"
proxy_image="ghcr.io/valentinvera/valentinvera-reviewer-egress:${sha}"
ingress_image="ghcr.io/valentinvera/valentinvera-reviewer-ingress:${sha}"
env_file="$app_dir/production.env"
deploy_env="$app_dir/.deploy.env"
compose_file="$app_dir/compose.yml"

[ -f "$env_file" ] || {
  echo "production.env is missing; refusing to write an image-only env" >&2
  exit 1
}
[ -f "$compose_file" ] || {
  echo "compose.yml is missing" >&2
  exit 1
}
grep -q 'EGRESS_REQUIRED' "$compose_file" || {
  echo "compose.yml is not the egress compose" >&2
  exit 1
}
grep -q '/run/egress-ready' "$compose_file" || {
  echo "compose.yml does not require the egress readiness mount" >&2
  exit 1
}
grep -q 'proxy:' "$compose_file" && grep -q 'ingress:' "$compose_file" || {
  echo "compose.yml has no proxy or relay" >&2
  exit 1
}
grep -q 'EGRESS_PROXY_IMAGE' "$compose_file" && grep -q 'EGRESS_INGRESS_IMAGE' "$compose_file" || {
  echo "compose.yml does not pin proxy and ingress images" >&2
  exit 1
}
if grep -Eq '^[[:space:]]*build:' "$compose_file"; then
  echo "compose.yml still builds proxy or ingress on the host" >&2
  exit 1
fi

env_get() {
  awk -F= -v key="$1" '$1 == key { print substr($0, index($0, "=") + 1); exit }' "$env_file"
}

for key in EGRESS_PROJECT_NAME EGRESS_PROXY_IMAGE EGRESS_INGRESS_IMAGE REVIEWER_IMAGE REVIEWER_BIND_PORT REVIEWER_DATA_DIR REVIEWER_BACKUP_DIR REVIEWER_SECRETS_DIR PROXY_IP APP_IP APP_IP_RANGE PROXY_EGRESS_IP EGRESS_IP_RANGE APP_BRIDGE EGRESS_BRIDGE INGRESS_BRIDGE PUBLISH_BRIDGE INGRESS_RELAY_IP INGRESS_UPSTREAM_IP INGRESS_IP_RANGE INGRESS_PUBLISH_IP PUBLISH_IP_RANGE INGRESS_LISTEN_PORT; do
  if [ -z "$(env_get "$key")" ]; then
    echo "production.env is missing $key" >&2
    exit 1
  fi
done

previous_image=$(env_get REVIEWER_IMAGE)
previous_proxy=$(env_get EGRESS_PROXY_IMAGE)
previous_ingress=$(env_get EGRESS_INGRESS_IMAGE)
[ -n "$previous_image" ] && [ -n "$previous_proxy" ] && [ -n "$previous_ingress" ] || {
  echo "production.env is missing a previous image ref" >&2
  exit 1
}

write_images() {
  next_app=$1
  next_proxy=$2
  next_ingress=$3
  dir=$(dirname "$env_file")
  tmp=$(mktemp "$dir/.production.env.XXXXXX")
  awk -F= \
    -v app="$next_app" \
    -v proxy="$next_proxy" \
    -v ingress="$next_ingress" '
    $1 == "REVIEWER_IMAGE" { print "REVIEWER_IMAGE=" app; next }
    $1 == "EGRESS_PROXY_IMAGE" { print "EGRESS_PROXY_IMAGE=" proxy; next }
    $1 == "EGRESS_INGRESS_IMAGE" { print "EGRESS_INGRESS_IMAGE=" ingress; next }
    { print }
  ' "$env_file" > "$tmp"
  if ! grep -q "^REVIEWER_IMAGE=${next_app}$" "$tmp" \
    || ! grep -q "^EGRESS_PROXY_IMAGE=${next_proxy}$" "$tmp" \
    || ! grep -q "^EGRESS_INGRESS_IMAGE=${next_ingress}$" "$tmp" \
    || ! grep -q '^REVIEWER_BACKUP_DIR=' "$tmp"; then
    echo "refusing to replace production.env with an incomplete file" >&2
    rm -f "$tmp"
    exit 1
  fi
  # Truncate-and-write keeps the inode so owner/mode (e.g. root:deploy 660)
  # survive when this runs as deploy, which cannot chown back to root.
  cat "$tmp" > "$env_file"
  if [ -e "$deploy_env" ]; then
    cat "$tmp" > "$deploy_env"
  else
    cp "$tmp" "$deploy_env"
    chmod --reference="$env_file" "$deploy_env"
  fi
  rm -f "$tmp"
}

compose() {
  "$docker_cmd" compose --env-file "$env_file" -f "$compose_file" "$@"
}

# Recreate only when the compose image name changed. Same digest under a new
# tag still changes the name, so compare running container Image IDs after pull.
service_image_id() {
  cid=$(compose ps -q "$1" 2>/dev/null || true)
  if [ -z "$cid" ]; then
    return 0
  fi
  "$docker_cmd" inspect -f '{{.Image}}' "$cid" 2>/dev/null || true
}

restore_previous() {
  echo "restoring ${previous_image} ${previous_proxy} ${previous_ingress}" >&2
  write_images "$previous_image" "$previous_proxy" "$previous_ingress"
  compose up -d proxy ingress || echo "restore of the previous proxy or ingress failed" >&2
  compose --profile app up -d app || echo "restore of the previous app image failed" >&2
  exit 1
}

if [ -n "${GITHUB_TOKEN:-}" ]; then
  printf '%s\n' "$GITHUB_TOKEN" | "$docker_cmd" login ghcr.io -u "${GITHUB_ACTOR:-deploy}" --password-stdin
fi

"$docker_cmd" pull "$image"
"$docker_cmd" pull "$proxy_image"
"$docker_cmd" pull "$ingress_image"

new_proxy_id=$("$docker_cmd" image inspect -f '{{.Id}}' "$proxy_image")
new_ingress_id=$("$docker_cmd" image inspect -f '{{.Id}}' "$ingress_image")
running_proxy_id=$(service_image_id proxy)
running_ingress_id=$(service_image_id ingress)

# ForceCommand runs as deploy, which cannot nft. Use a narrow NOPASSWD sudoers
# entry for this exact argv when not already root (see deploy/host/sudoers.d).
run_egress() {
  if [ "$(id -u)" -eq 0 ]; then
    "$rules" "$@"
  else
    sudo -n "$rules" "$@"
  fi
}

run_egress install --before-bridges \
  --table reviewer_egress \
  --app-bridge "$(env_get APP_BRIDGE)" \
  --egress-bridge "$(env_get EGRESS_BRIDGE)" \
  --ingress-bridge "$(env_get INGRESS_BRIDGE)" \
  --publish-bridge "$(env_get PUBLISH_BRIDGE)" \
  --proxy-ip "$(env_get PROXY_IP)" \
  --ingress-relay "$(env_get INGRESS_RELAY_IP)" \
  --ingress-upstream "$(env_get INGRESS_UPSTREAM_IP)" \
  --ingress-port "$(env_get INGRESS_LISTEN_PORT)"

if [ "$(tr -d '[:space:]' < "$ready_dir/ready")" != "reviewer_egress" ]; then
  echo "egress rules are not ready; not starting the app" >&2
  exit 1
fi

write_images "$image" "$proxy_image" "$ingress_image"
if [ -z "$running_proxy_id" ] || [ -z "$running_ingress_id" ] \
  || [ "$running_proxy_id" != "$new_proxy_id" ] \
  || [ "$running_ingress_id" != "$new_ingress_id" ]; then
  if ! compose up -d proxy ingress; then
    restore_previous
  fi
else
  # Image IDs match the running containers; keep them and only refresh the env.
  echo "proxy and ingress image digests unchanged; leaving containers running"
fi
if ! compose --profile app up -d app; then
  restore_previous
fi
port=$(env_get REVIEWER_BIND_PORT)
attempt=0
while [ "$attempt" -lt "$health_attempts" ]; do
  if [ ! -f "$ready_dir/ready" ] || [ "$(tr -d '[:space:]' < "$ready_dir/ready")" != "reviewer_egress" ]; then
    echo "egress rules are not ready; rolling back" >&2
    restore_previous
  fi
  if "$curl_cmd" -fsS --max-time 5 "http://127.0.0.1:${port}/health"; then
    echo "deployed ${image}"
    exit 0
  fi
  attempt=$((attempt + 1))
  sleep "$health_sleep"
done
echo "health check failed after ${health_attempts} attempts" >&2
restore_previous
