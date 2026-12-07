#!/usr/bin/env bash
# Tear down the CodeDeploy deployment group + application created by
# scripts/bootstrap-codedeploy.sh.
#
# Run BEFORE `make destroy` (terraform destroy): the deployment group
# references the ECS service and listeners, and deleting those first leaves
# CodeDeploy in a broken state. Deployments must not be in flight.
set -euo pipefail

PROJECT="${PROJECT:-cis1912-bluegreen}"
CD_APP="$PROJECT"

# -bg2 is the active deployment group; -bg is an orphan from the initial
# config (see scripts/bootstrap-codedeploy.sh). Try to delete both.
for CD_GROUP in "$PROJECT-bg2" "$PROJECT-bg"; do
  if aws deploy get-deployment-group --application-name "$CD_APP" --deployment-group-name "$CD_GROUP" >/dev/null 2>&1; then
    echo "==> deleting deployment group '$CD_GROUP'"
    aws deploy delete-deployment-group --application-name "$CD_APP" --deployment-group-name "$CD_GROUP" \
      || echo "    could not delete (permission denied?) - remove via the AWS console"
  else
    echo "==> deployment group '$CD_GROUP' not found (nothing to do)"
  fi
done

if aws deploy get-application --application-name "$CD_APP" >/dev/null 2>&1; then
  echo "==> deleting CodeDeploy application '$CD_APP'"
  aws deploy delete-application --application-name "$CD_APP" \
    || echo "    could not delete (permission denied?) - remove via the AWS console"
else
  echo "==> CodeDeploy application '$CD_APP' not found (nothing to do)"
fi

echo "Done."
