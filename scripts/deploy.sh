#!/usr/bin/env bash
#
# Pull-based deploy agent. Run from a systemd timer (see DEPLOY.md).
#
# Checks GHCR for the image currently tagged :stable. If it differs from what
# is deployed, pins the new digest in .deploy.env, restarts the stack, and
# waits for it to report healthy. If it does not come up, rolls back to the
# previous digest and quarantines the bad one so the timer does not flap.
#
# Nothing here reaches out to GitHub except an outbound registry pull, so the
# box needs no inbound ports.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"

# DEPLOY_IMAGE/DEPLOY_CHANNEL exist so this can be rehearsed against a scratch
# registry without touching the real one. Production overrides neither.
IMAGE="${DEPLOY_IMAGE:-ghcr.io/lowbit-software/varmvatten}"
CHANNEL="${DEPLOY_CHANNEL:-stable}"
STATE_FILE="$REPO_DIR/.deploy.env"
QUARANTINE_FILE="$REPO_DIR/.deploy.failed"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-90}"
# Checked the way the tunnel reaches the app, not through a host port: see probe().
HEALTH_URL="http://webapp:5000/healthz"
# Pinned like cloudflared. Anything with a wget would do; pulled up front so a
# registry hiccup fails the run before deploying rather than failing the probe
# and quarantining a good image.
PROBE_IMAGE="busybox:1.37@sha256:bdf57e528e45e4433820e045b29b4597825a1c9e38353532d90a01445013f82e"

log() { printf '%s  %s\n' "$(date -Is)" "$*"; }
fail() { log "ERROR: $*" >&2; exit 1; }

# Overlapping runs would fight over .deploy.env. A skipped tick is harmless —
# the timer comes back in five minutes.
exec 9>"$REPO_DIR/.deploy.lock"
if ! flock -n 9; then
  log "another deploy is in progress, skipping"
  exit 0
fi

compose() {
  local args=(--env-file "$REPO_DIR/.env")
  if [ -f "$STATE_FILE" ]; then
    args+=(--env-file "$STATE_FILE")
  fi
  docker compose "${args[@]}" "$@"
}

read_state() {
  [ -f "$STATE_FILE" ] || return 0
  sed -n 's/^APP_IMAGE=//p' "$STATE_FILE" | tail -1
}

write_state() {
  printf '# Written by scripts/deploy.sh — the exact image this host runs.\nAPP_IMAGE=%s\n' \
    "$1" > "$STATE_FILE"
}

# Ask for /healthz the way cloudflared does: by service name, from a throwaway
# container on cloudflared's network. The in-container healthcheck only proves
# the app answers on its own loopback; this proves it listens where the tunnel
# connects. An app bound to 127.0.0.1 inside its container passes the first and
# fails this.
probe() {
  local cf net
  cf="$(compose ps -q cloudflared 2>/dev/null || true)"
  [ -n "$cf" ] || return 1
  net="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{println $k}}{{end}}' "$cf" 2>/dev/null | head -1 || true)"
  [ -n "$net" ] || return 1
  docker run --rm --network "$net" "$PROBE_IMAGE" wget -q -O /dev/null -T 5 "$HEALTH_URL" >/dev/null 2>&1
}

# Bring the stack up on whatever .deploy.env currently pins, and confirm it
# serves traffic on the tunnel's path (which the in-container healthcheck alone
# would not prove).
bring_up() {
  compose up -d --wait --wait-timeout "$HEALTH_TIMEOUT" || return 1
  local deadline=$(( SECONDS + HEALTH_TIMEOUT ))
  while (( SECONDS < deadline )); do
    if probe; then
      return 0
    fi
    sleep 3
  done
  return 1
}

[ -f "$REPO_DIR/.env" ] || fail ".env missing — it holds CLOUDFLARE_TUNNEL_TOKEN and APP_UID/APP_GID"

log "health check target: $HEALTH_URL, from cloudflared's network"

if ! docker image inspect "$PROBE_IMAGE" >/dev/null 2>&1 && ! docker pull -q "$PROBE_IMAGE" >/dev/null 2>&1; then
  fail "cannot pull the health probe image $PROBE_IMAGE — nothing was deployed; retrying next tick"
fi

log "checking $IMAGE:$CHANNEL"
if ! docker pull -q "$IMAGE:$CHANNEL" >/dev/null 2>&1; then
  fail "cannot pull $IMAGE:$CHANNEL — is the package published and public, or is a login needed? (see DEPLOY.md)"
fi

# Resolve the tag to an immutable digest so restarts can't drift underneath us.
new_ref="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$IMAGE:$CHANNEL" \
           | grep -m1 "^${IMAGE}@" || true)"
[ -n "$new_ref" ] || fail "could not resolve a digest for $IMAGE:$CHANNEL"

current_ref="$(read_state)"

# Services compose defines that are not running right now. `restart:` only
# revives a container that has run at least once: one that a failed `up` left
# in "created" stays down until something starts it. That is how
# extendago-sync's tunnel stayed down for 41 hours (Error 1033) on 2026-12-26.
not_running() {
  local running
  running="$(compose ps --services --status running 2>/dev/null || true)"
  compose config --services 2>/dev/null | grep -vxF -f <(printf '%s\n' "$running") || true
}

if [ "$new_ref" = "$current_ref" ]; then
  down="$(not_running | tr '\n' ' ')"
  if [ -z "$down" ]; then
    log "already on $new_ref, nothing to do"
    exit 0
  fi
  # Same image, so this is a repair, not a release: start what is down and
  # never quarantine or roll back the image this host already runs. If it
  # still fails, the next tick tries again.
  log "already on $new_ref, but not running: ${down}-- starting them"
  if bring_up; then
    log "repaired: every service is running and healthy on $new_ref"
    rm -f "$QUARANTINE_FILE"
    exit 0
  fi
  compose ps -a >&2 || true
  compose logs --tail 40 >&2 || true
  fail "repair failed: the stack is not healthy on $new_ref, retrying next tick"
fi

# A digest that already failed here stays quarantined until a different one is
# promoted — otherwise every tick would redeploy and roll back the same bad build.
if [ -f "$QUARANTINE_FILE" ] && [ "$new_ref" = "$(cat "$QUARANTINE_FILE")" ]; then
  log "$new_ref failed health checks previously — skipping until a new image is promoted"
  exit 0
fi

if [ -n "$current_ref" ]; then
  log "deploying $new_ref (from $current_ref)"
else
  log "deploying $new_ref (no previous digest recorded)"
fi

write_state "$new_ref"

if bring_up; then
  log "deployed and healthy: $new_ref"
  rm -f "$QUARANTINE_FILE"
  docker image prune -f --filter "until=168h" >/dev/null 2>&1 || true
  exit 0
fi

log "new image failed to become healthy" >&2
compose logs --tail 40 webapp >&2 || true
printf '%s\n' "$new_ref" > "$QUARANTINE_FILE"

if [ -z "$current_ref" ]; then
  rm -f "$STATE_FILE"
  fail "no previous digest to roll back to — stack is DOWN or unhealthy, fix manually"
fi

log "rolling back to $current_ref" >&2
write_state "$current_ref"
if bring_up; then
  fail "rolled back to $current_ref — $new_ref is bad and is now quarantined, do not re-promote it"
fi
fail "ROLLBACK FAILED — stack is unhealthy on $current_ref, manual intervention needed"
