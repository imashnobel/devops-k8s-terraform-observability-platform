#!/usr/bin/env bash
# Runs ON the EC2 host (installed by user-data, invoked by CI through SSM Run Command).
# Usage: deploy.sh <full-image-ref>
# Pulls the image, swaps the container, smoke-tests /health and rolls back to the previous image on failure.
set -euo pipefail
export HOME=${HOME:-/root}   # SSM Run Command may not set HOME; docker login needs it

IMAGE=${1:?usage: deploy.sh <image>}
# shellcheck disable=SC1091
source /opt/app/app.env

STATE=/opt/app/current_image
NAME=app
PREV=""
[[ -f $STATE ]] && PREV=$(cat "$STATE")

run_container() {
  local image=$1
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" --restart unless-stopped \
    -p "${HOST_PORT}:8080" \
    -e APP_ENV="$APP_ENV" -e LOG_LEVEL="$LOG_LEVEL" \
    --read-only --cap-drop ALL --security-opt no-new-privileges:true \
    --memory 256m --cpus 0.5 \
    --log-driver awslogs \
    --log-opt awslogs-region="$AWS_REGION" \
    --log-opt awslogs-group="$LOG_GROUP" \
    --log-opt awslogs-stream="$NAME-$(date -u +%Y%m%d%H%M%S)" \
    "$image" >/dev/null
}

smoke_test() {
  local i
  for i in $(seq 1 15); do
    if curl -fsS -m 3 "http://127.0.0.1:${HOST_PORT}/health" >/dev/null; then
      echo "smoke test passed (attempt $i)"
      return 0
    fi
    sleep 2
  done
  return 1
}

aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$ECR_HOST" >/dev/null
echo "pulling $IMAGE"
docker pull "$IMAGE"

echo "starting $IMAGE (previous: ${PREV:-none})"
run_container "$IMAGE"

if smoke_test; then
  echo "$IMAGE" > "$STATE"
  docker image prune -f >/dev/null || true
  echo "DEPLOY OK: $IMAGE"
  exit 0
fi

echo "DEPLOY FAILED: smoke test did not pass for $IMAGE" >&2
docker logs --tail 30 "$NAME" >&2 || true
if [[ -n $PREV ]]; then
  echo "ROLLING BACK to $PREV" >&2
  run_container "$PREV"
  if smoke_test; then echo "rollback succeeded: $PREV running" >&2; else echo "ROLLBACK ALSO FAILED" >&2; fi
else
  echo "no previous image recorded; nothing to roll back to" >&2
  docker rm -f "$NAME" >/dev/null 2>&1 || true
fi
exit 1
