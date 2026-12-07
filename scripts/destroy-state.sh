#!/usr/bin/env bash
# Tear down the Terraform remote state created by scripts/bootstrap.sh:
# empty the state bucket (including object versions) and delete it.
# Run AFTER `make destroy`.
#
# (State locking needs no cleanup: it uses Terraform's S3-native lockfile,
# not a DynamoDB lock table.)
set -euo pipefail

PROJECT="${PROJECT:-cis1912-bluegreen}"
REGION="${AWS_REGION:-${REGION:-us-east-1}}"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
BUCKET="$PROJECT-tfstate-$ACCOUNT_ID"

echo "==> emptying state bucket $BUCKET (all object versions)"
while :; do
  VERSIONS="$(aws s3api list-object-versions --bucket "$BUCKET" --output json 2>/dev/null || true)"

  if [ -z "$VERSIONS" ]; then
    echo "    bucket not found (nothing to do)"
    break
  fi

  # Both Versions and DeleteMarkers carry Key + VersionId.
  OBJECTS="$(jq '[.Versions // [], .DeleteMarkers // []] | flatten | map({Key, VersionId})' <<<"$VERSIONS")"
  COUNT="$(jq 'length' <<<"$OBJECTS")"

  if [ "$COUNT" -eq 0 ]; then
    break
  fi

  echo "    deleting $COUNT object version(s)"
  aws s3api delete-objects --bucket "$BUCKET" --delete "{\"Objects\": $OBJECTS, \"Quiet\": true}" >/dev/null
done

if aws s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
  echo "==> deleting state bucket"
  aws s3api delete-bucket --bucket "$BUCKET" --region "$REGION"
fi

echo "Done."
