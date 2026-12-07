#!/usr/bin/env bash
# Bootstrap the CodeDeploy application + blue/green deployment group with
# the AWS CLI.
#
# Why not Terraform, like everything else? This account's IAM policy denies
# codedeploy:TagResource and codedeploy:ListTagsForResource, and the
# Terraform AWS provider always syncs tags after creating a CodeDeploy
# resource - so `terraform apply` fails on the tag read even when creation
# itself succeeds. The equivalent Terraform config is kept complete in
# infra/codedeploy.tf behind the `codedeploy_in_terraform` variable: once
# the account grants the tag permissions, set it to true, `terraform
# import` the two resources, and IaC owns them again.
#
# The deployment group created here mirrors codedeploy.tf 1:1: blue/green
# with traffic control, health-check gating before the traffic reroute, and
# automatic rollback on deployment failure or firing alarms.
set -euo pipefail

PROJECT="${PROJECT:-cis1912-bluegreen}"
CLUSTER="$PROJECT-cluster"
SERVICE="$PROJECT-service"
CD_APP="$PROJECT"
# The ready option is STOP_DEPLOYMENT: once the green tasks pass their ALB
# health checks, CodeDeploy HALTS the deployment at the ready gate instead of
# rerouting traffic. scripts/deploy.sh sends ContinueDeployment after a short
# peek window, and the 2-minute wait below is the safety timeout - if nothing
# continues the deployment by then, it stops and rolls back automatically.
CD_GROUP="$PROJECT-bg"

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
ROLE_ARN="arn:aws:iam::$ACCOUNT_ID:role/$PROJECT-codedeploy"

ALB_ARN="$(aws elbv2 describe-load-balancers --names "$PROJECT-alb" \
  --query 'LoadBalancers[0].LoadBalancerArn' --output text)"
PROD_LISTENER="$(aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" \
  --query 'Listeners[?Port==`80`].ListenerArn' --output text)"
TEST_LISTENER="$(aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" \
  --query 'Listeners[?Port==`8080`].ListenerArn' --output text)"

# --- application (adopt if it exists) ---
if aws deploy get-application --application-name "$CD_APP" >/dev/null 2>&1; then
  echo "==> CodeDeploy application '$CD_APP' already exists - adopting"
else
  echo "==> creating CodeDeploy application '$CD_APP' (compute platform: ECS)"
  aws deploy create-application --application-name "$CD_APP" --compute-platform ECS
fi

# --- deployment group config (identical for create and update) ---
GROUP_JSON="$(mktemp)"
trap 'rm -f "$GROUP_JSON"' EXIT

jq -n \
  --arg app "$CD_APP" \
  --arg group "$CD_GROUP" \
  --arg role "$ROLE_ARN" \
  --arg cluster "$CLUSTER" \
  --arg service "$SERVICE" \
  --arg prod "$PROD_LISTENER" \
  --arg test "$TEST_LISTENER" \
  --arg blue "$PROJECT-blue" \
  --arg green "$PROJECT-green" \
  --arg alarm_5xx "$PROJECT-target-5xx" \
  --arg alarm_unhealthy "$PROJECT-unhealthy-targets" \
  '{
    applicationName: $app,
    deploymentGroupName: $group,
    serviceRoleArn: $role,
    deploymentConfigName: "CodeDeployDefault.ECSAllAtOnce",
    deploymentStyle: {
      deploymentType: "BLUE_GREEN",
      deploymentOption: "WITH_TRAFFIC_CONTROL"
    },
    ecsServices: [{clusterName: $cluster, serviceName: $service}],
    loadBalancerInfo: {
      targetGroupPairInfoList: [{
        prodTrafficRoute: {listenerArns: [$prod]},
        testTrafficRoute: {listenerArns: [$test]},
        targetGroups: [{name: $blue}, {name: $green}]
      }]
    },
    blueGreenDeploymentConfiguration: {
      # Halts after green is healthy (see CD_GROUP note above): deploy.sh
      # calls ContinueDeployment after its peek window; the wait time is the
      # auto-stop safety timeout if nothing continues the deployment.
      deploymentReadyOption: {actionOnTimeout: "STOP_DEPLOYMENT", waitTimeInMinutes: 2},
      terminateBlueInstancesOnDeploymentSuccess: {action: "TERMINATE", terminationWaitTimeInMinutes: 1}
    },
    autoRollbackConfiguration: {
      enabled: true,
      events: ["DEPLOYMENT_FAILURE", "DEPLOYMENT_STOP_ON_ALARM"]
    },
    alarmConfiguration: {
      enabled: true,
      alarms: [{name: $alarm_5xx}, {name: $alarm_unhealthy}]
    }
  }' > "$GROUP_JSON"

# Upsert: create the group, or update its config if it already exists.
# (This account denies DeleteDeploymentGroup, so config changes have to
# propagate via update-in-place rather than delete-and-recreate. The update
# API names the group "currentDeploymentGroupName" instead of
# "deploymentGroupName".)
if aws deploy get-deployment-group --application-name "$CD_APP" --deployment-group-name "$CD_GROUP" >/dev/null 2>&1; then
  echo "==> updating deployment group '$CD_GROUP' (blue/green, auto-rollback)"
  jq '.currentDeploymentGroupName = .deploymentGroupName | del(.deploymentGroupName)' \
    "$GROUP_JSON" > "$GROUP_JSON.update"
  aws deploy update-deployment-group --cli-input-json "file://$GROUP_JSON.update" >/dev/null
else
  echo "==> creating deployment group '$CD_GROUP' (blue/green, auto-rollback)"
  aws deploy create-deployment-group --cli-input-json "file://$GROUP_JSON" >/dev/null
fi
echo
echo "Done. CodeDeploy is ready - deploy with: make release"
