#!/usr/bin/env bash
#
# Runs on the EC2 host. Starts the given image and, if /health does not
# answer in time, puts the previous image back.
#
# Usage: deploy.sh <image:tag>
set -euo pipefail

IMAGE="${1:?usage: deploy.sh <image:tag>}"
NAME="${APP_NAME:-app}"
HOST_PORT="${HOST_PORT:-80}"
CONTAINER_PORT=8080
ENVIRONMENT="${ENVIRONMENT:-staging}"
LOG_GROUP="${LOG_GROUP:-}"
AWS_REGION="${AWS_REGION:-}"
TRIES="${TRIES:-20}"

run_container() {
  local image="$1"
  local log_args=()
  if [ -n "$LOG_GROUP" ]; then
    log_args=(
      --log-driver awslogs
      --log-opt "awslogs-region=${AWS_REGION}"
      --log-opt "awslogs-group=${LOG_GROUP}"
      --log-opt "tag={{.Name}}"
    )
  fi
  docker run -d --name "$NAME" --restart unless-stopped \
    -p "${HOST_PORT}:${CONTAINER_PORT}" \
    -e "ENVIRONMENT=${ENVIRONMENT}" \
    --read-only --cap-drop ALL --security-opt no-new-privileges:true \
    --memory 128m --cpus 0.5 \
    ${log_args[@]+"${log_args[@]}"} \
    "$image"
}

# A started container is not necessarily ready, so retry instead of testing once.
healthy() {
  local i
  for ((i = 1; i <= TRIES; i++)); do
    if curl -fsS --max-time 2 "http://127.0.0.1:${HOST_PORT}/health" > /dev/null; then
      return 0
    fi
    sleep 1
  done
  return 1
}

previous=""
if docker inspect "$NAME" > /dev/null 2>&1; then
  previous="$(docker inspect --format '{{.Config.Image}}' "$NAME")"
fi

echo "deploying ${IMAGE} (previous: ${previous:-none})"
docker pull "$IMAGE"
docker rm -f "$NAME" > /dev/null 2>&1 || true
run_container "$IMAGE"

if healthy; then
  echo "deploy ok: ${IMAGE}"
  exit 0
fi

echo "health check failed for ${IMAGE}" >&2
docker logs --tail 50 "$NAME" >&2 || true
docker rm -f "$NAME" > /dev/null 2>&1 || true

if [ -n "$previous" ]; then
  echo "rolling back to ${previous}" >&2
  run_container "$previous"
  if healthy; then
    echo "rollback ok: ${previous}" >&2
  else
    echo "rollback also failed, manual action needed" >&2
  fi
else
  echo "no previous image to roll back to" >&2
fi
exit 1
