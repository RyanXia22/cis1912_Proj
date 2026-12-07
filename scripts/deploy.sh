#!/usr/bin/env bash
# Build, push, and release the current commit as a CodeDeploy blue/green
# deployment.
#
#   scripts/deploy.sh                       # normal release
#   scripts/deploy.sh --failure-mode broken  # ship an intentionally broken
#                                            # release and watch it roll back
#
# Flow: docker build -> push to ECR (tag = git sha) -> register a new task
# definition revision (with FAILURE_MODE set) -> create a CodeDeploy
# deployment. CodeDeploy's ready gate only proves the green TASK SET is
# steady (tasks running) - it does NOT check ALB target health, so this
# script verifies target health itself at the gate and only then calls
# ContinueDeployment to reroute production traffic. Unhealthy green targets
# are never continued: the gate's timeout stops the deployment and CodeDeploy
# rolls back automatically. That check is the circuit breaker of the
# broken-release demo.
set -euo pipefail

usage() {
  cat <<'EOF'
usage: scripts/deploy.sh [--failure-mode ok|broken]

  ok      normal release (default)
  broken  set FAILURE_MODE=broken on the new task definition: the release
          returns 500s, fails its health checks, and CodeDeploy rolls it back
EOF
}

MODE="ok"
while [ $# -gt 0 ]; do
  case "$1" in
    --failure-mode)
      MODE="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      usage
      exit 1
      ;;
  esac
done

if [ "$MODE" != "ok" ] && [ "$MODE" != "broken" ]; then
  echo "--failure-mode must be 'ok' or 'broken'" >&2
  exit 1
fi

for dep in docker jq aws git curl; do
  command -v "$dep" >/dev/null 2>&1 || { echo "missing dependency: $dep" >&2; exit 1; }
done
test -f Dockerfile || { echo "run this from the repository root" >&2; exit 1; }

PROJECT="${PROJECT:-cis1912-bluegreen}"
REGION="${AWS_REGION:-${REGION:-us-east-1}}"
CLUSTER="$PROJECT-cluster"
SERVICE="$PROJECT-service"
TASK_DEF_FAMILY="$PROJECT-app"
CODEDEPLOY_APP="$PROJECT"
CODEDEPLOY_GROUP="$PROJECT-bg"
APP_PORT="${APP_PORT:-8000}"
TIMEOUT_SECONDS="${DEPLOY_TIMEOUT_SECONDS:-1800}"

# Fail early (and with a better message) if the region is wrong or the
# stack was never applied.
aws ecs describe-clusters --clusters "$CLUSTER" --query 'clusters[0].clusterName' \
  --output text 2>/dev/null | grep -q "^$CLUSTER" || {
  echo "ECS cluster '$CLUSTER' not found in region $REGION." >&2
  echo "Did you run 'make infra'? Is AWS_REGION correct?" >&2
  exit 1
}

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
REGISTRY="$ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com"
REPO="$REGISTRY/$PROJECT-app"

GIT_SHA="$(git rev-parse --short HEAD 2>/dev/null || echo nogit)"
# ECR tags are immutable (see infra/ecr.tf), so every build attempt gets a
# unique tag rooted in the commit it ships.
IMAGE="$REPO:$GIT_SHA-$(date +%s)"
if [ "$MODE" = "broken" ]; then
  APP_VERSION="$GIT_SHA-BROKEN"
else
  APP_VERSION="$GIT_SHA"
fi

ALB_DNS="$(aws elbv2 describe-load-balancers --names "$PROJECT-alb" \
  --query 'LoadBalancers[0].DNSName' --output text)"
PROD_URL="http://$ALB_DNS"
# Test listener port is fixed at 8080 in infra/lb.tf
TEST_LISTENER_PORT="${TEST_LISTENER_PORT:-8080}"
TEST_URL="http://$ALB_DNS:$TEST_LISTENER_PORT"

echo "==================================================================="
if [ "$MODE" = "broken" ]; then
  echo "Shipping an INTENTIONALLY BROKEN release ($APP_VERSION)"
  echo "Watch it fail health checks on the test listener, then roll back."
else
  echo "Releasing $APP_VERSION"
fi
echo "==================================================================="

echo "==> building image: $IMAGE"
# Pin the platform: Fargate tasks default to x86_64, so the image must be
# built for amd64 even on an ARM laptop (Docker's QEMU emulation handles it).
# Override with BUILD_PLATFORM if you switch the task definition to ARM64.
docker build --platform "${BUILD_PLATFORM:-linux/amd64}" \
  --build-arg APP_VERSION="$APP_VERSION" -t "$IMAGE" .

echo "==> pushing to ECR"
aws ecr get-login-password --region "$REGION" \
  | docker login --username AWS --password-stdin "$REGISTRY"
docker push "$IMAGE"

echo "==> registering task definition revision (FAILURE_MODE=$MODE)"
TASK_JSON="$(mktemp)"
DEPLOY_JSON="$(mktemp)"
trap 'rm -f "$TASK_JSON" "$DEPLOY_JSON"' EXIT

# Take the currently-running task definition and mutate it into the next
# release: new image, toggled FAILURE_MODE, fresh APP_VERSION. The bootstrap
# placeholder's command must not leak into real releases, so it is dropped.
aws ecs describe-task-definition --task-definition "$TASK_DEF_FAMILY" \
  --query 'taskDefinition' --output json \
  | jq \
    --arg image "$IMAGE" \
    --arg mode "$MODE" \
    --arg version "$APP_VERSION" \
    '
    .containerDefinitions[0].image = $image |
    del(.containerDefinitions[0].command) |
    .containerDefinitions[0].environment =
      ((.containerDefinitions[0].environment // [])
        | map(select(.name != "FAILURE_MODE" and .name != "APP_VERSION"))
        | . + [{name: "FAILURE_MODE", value: $mode},
               {name: "APP_VERSION",   value: $version}]) |
    del(.taskDefinitionArn, .revision, .status, .requiresAttributes,
        .compatibilities, .registeredAt, .registeredBy, .attachments,
        .ephemeralStorage)
    ' > "$TASK_JSON"

TASK_DEF_ARN="$(aws ecs register-task-definition --cli-input-json "file://$TASK_JSON" \
  --query 'taskDefinition.taskDefinitionArn' --output text)"
echo "    $TASK_DEF_ARN"

echo "==> creating CodeDeploy deployment"
# The appspec for an ECS deployment: swap the service onto the new task
# definition, registering containers with the green target group.
APPSPEC="$(jq -n \
  --arg task_def "$TASK_DEF_ARN" \
  --arg container "app" \
  --argjson port "$APP_PORT" \
  '{
    version: 1,
    Resources: [{
      TargetService: {
        Type: "AWS::ECS::Service",
        Properties: {
          TaskDefinition: $task_def,
          LoadBalancerInfo: { ContainerName: $container, ContainerPort: $port },
          PlatformVersion: "LATEST"
        }
      }
    }]
  }')"

jq -n \
  --arg app "$CODEDEPLOY_APP" \
  --arg group "$CODEDEPLOY_GROUP" \
  --arg description "release $APP_VERSION" \
  --arg spec "$APPSPEC" \
  '{
    applicationName: $app,
    deploymentGroupName: $group,
    description: $description,
    revision: {
      revisionType: "AppSpecContent",
      appSpecContent: { content: $spec }
    }
  }' > "$DEPLOY_JSON"

DEPLOY_ID="$(aws deploy create-deployment --cli-input-json "file://$DEPLOY_JSON" \
  --query 'deploymentId' --output text)"
echo "    deployment id: $DEPLOY_ID"
echo
echo "The new release starts on the test listener and must pass health checks"
echo "Peek at it with:  curl $TEST_URL/version"
echo

echo "==> waiting for the deployment to finish (polling every 15s)"
LAST_STATUS=""
GATE_HANDLED=0
DEADLINE=$(( $(date +%s) + TIMEOUT_SECONDS ))
while :; do
  STATUS="$(aws deploy get-deployment --deployment-id "$DEPLOY_ID" \
    --query 'deploymentInfo.status' --output text)"
  if [ "$STATUS" != "$LAST_STATUS" ]; then
    echo "    status: $STATUS"
    LAST_STATUS="$STATUS"
  fi
  case "$STATUS" in
    Succeeded) break ;;
    Failed|Stopped) break ;;
  esac
  # The deployment group's ready option is STOP_DEPLOYMENT: once the green
  # TASK SET is steady, CodeDeploy halts at the ready gate. A steady task set
  # only means the tasks are RUNNING - not that they pass ALB health checks,
  # which is exactly what a broken release breaks. So verify target health
  # before rerouting; unhealthy green targets are never continued, and the
  # gate's 2-minute timeout then stops the deployment -> automatic rollback.
  if [ "$STATUS" = "Ready" ] && [ "$GATE_HANDLED" -ne 1 ]; then
    # Handle the ready gate exactly once: healthy targets get rerouted,
    # unhealthy ones are refused (the gate timeout then stops the
    # deployment -> automatic rollback).
    GATE_HANDLED=1
    echo
    echo "    green task set is steady - preview the incoming release:"
    echo "      curl $TEST_URL/version"
    echo "    verifying ALB target health before rerouting production traffic"
    GREEN_TG_ARN="$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
      --query "services[0].taskSets[?status=='ACTIVE'].loadBalancers[0].targetGroupArn" \
      --output text | head -1)"

    VERDICT="undetermined"
    for _ in 1 2 3 4 5; do
      HEALTH_JSON="$(aws elbv2 describe-target-health --target-group-arn "$GREEN_TG_ARN" --output json)"
      UNHEALTHY="$(jq '[.TargetHealthDescriptions[] | select(.TargetHealth.State == "unhealthy")] | length' <<<"$HEALTH_JSON")"
      TOTAL="$(jq '[.TargetHealthDescriptions[]] | length' <<<"$HEALTH_JSON")"
      HEALTHY="$(jq '[.TargetHealthDescriptions[] | select(.TargetHealth.State == "healthy")] | length' <<<"$HEALTH_JSON")"

      if [ "$UNHEALTHY" -gt 0 ]; then
        VERDICT="unhealthy"
        break
      fi
      if [ "$TOTAL" -gt 0 ] && [ "$HEALTHY" -eq "$TOTAL" ]; then
        VERDICT="healthy"
        break
      fi
      sleep 15 # targets still 'initial' - health checks haven't decided yet
    done

    if [ "$VERDICT" = "healthy" ]; then
      aws deploy continue-deployment --deployment-id "$DEPLOY_ID"
      echo "    all green targets healthy - production traffic rerouted"
    else
      echo "    green targets are $VERDICT - NOT rerouting production traffic."
      echo "    the ready gate's timeout will stop this deployment and roll back"
      echo "    (up to 2 minutes); production stays on the last good release."
      # Deliberately do nothing: the deployment group's 2-minute timeout
      # stops the deployment, which triggers the automatic rollback.
    fi
  fi
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    echo "    timed out after ${TIMEOUT_SECONDS}s - check the CodeDeploy console" >&2
    break
  fi
  sleep 15
done

echo
echo "==> deployment outcome"
aws deploy get-deployment --deployment-id "$DEPLOY_ID" \
  --query '{status: deploymentInfo.status, error: deploymentInfo.errorInformation.message, taskSetOverview: deploymentInfo.deploymentOverview}' \
  --output json

echo
echo "==> recent ECS service events (the rollback story lives here)"
aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
  --query 'services[0].events[:8]' --output json | jq -r '.[] | "  \(.createdAt)  \(.message)"'

echo
echo "==> prod: $PROD_URL"
PROD_JSON="$(curl -sS --max-time 10 "$PROD_URL/version")" \
  && PROD_CODE=200 || PROD_CODE=$?
echo "    curl $PROD_URL/version"
echo "    -> $PROD_JSON"
echo "    curl $TEST_URL/version   (incoming release)"
curl -sS --max-time 10 -o /dev/null -w '    -> HTTP %{http_code}\n' "$TEST_URL/version" || true

echo
if [ "${STATUS:-}" = "Succeeded" ]; then
  echo "SUCCESS: $APP_VERSION is live and serving production traffic."
  exit 0
fi

if [ "$MODE" = "broken" ]; then
  cat <<EOF

ROLLBACK CONFIRMED: the broken release never took production traffic.
Prod still serves the last good release (see the JSON above - note the old
version number). The green tasks are being torn down by CodeDeploy.
This is the demo: ship a broken build, the system heals itself.
EOF
else
  echo "DEPLOYMENT FAILED: production is still on the last good release." >&2
fi
exit 1
