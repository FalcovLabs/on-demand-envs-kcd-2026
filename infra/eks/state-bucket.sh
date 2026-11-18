#!/usr/bin/env bash
# Creates the S3 bucket that holds the OpenTofu state for infra/eks.
#
# OpenTofu can't create the bucket it stores its own state in, so this script
# runs once per AWS account and region, before the first `make up`. Running
# it again only re-applies the bucket settings.
#
# Usage:
#   state-bucket.sh name     print the bucket name
#   state-bucket.sh create   create the bucket and apply its settings
#
# Reads AWS_PROFILE and AWS_REGION from the environment. Set STATE_BUCKET to
# use another bucket name.

set -euo pipefail

: "${AWS_REGION:?AWS_REGION must be set}"

bucket_name() {
  if [[ -n "${STATE_BUCKET:-}" ]]; then
    echo "$STATE_BUCKET"
    return
  fi

  local account
  account=$(aws sts get-caller-identity --query Account --output text)

  # Checked explicitly: bash does not apply `set -e` inside $(...), so a
  # failed AWS call would otherwise produce a bucket name without an account.
  if [[ ! "$account" =~ ^[0-9]{12}$ ]]; then
    echo "Could not read the AWS account ID. Is the AWS session still valid?" >&2
    exit 1
  fi

  # The account ID makes the name unique across AWS without committing it.
  echo "on-demand-dev-envs-tfstate-${account}-${AWS_REGION}"
}

create_bucket() {
  local bucket=$1

  if aws s3api head-bucket --bucket "$bucket" 2>/dev/null; then
    echo "Bucket $bucket already exists, re-applying settings."
  else
    # us-east-1 rejects a location constraint; every other region requires one.
    if [[ "$AWS_REGION" == "us-east-1" ]]; then
      aws s3api create-bucket --bucket "$bucket" >/dev/null
    else
      aws s3api create-bucket --bucket "$bucket" \
        --create-bucket-configuration "LocationConstraint=$AWS_REGION" >/dev/null
    fi
    echo "Created bucket $bucket."
  fi

  # Keeps every previous state file, so a bad write can be rolled back.
  aws s3api put-bucket-versioning --bucket "$bucket" \
    --versioning-configuration Status=Enabled

  # New buckets block public access by default. Set it anyway so the bucket
  # does not depend on that default.
  aws s3api put-public-access-block --bucket "$bucket" \
    --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

  # State contains secrets in plain text, so refuse requests without TLS.
  # Encryption at rest needs no setting: S3 encrypts new objects by default.
  aws s3api put-bucket-policy --bucket "$bucket" --policy "$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "DenyInsecureTransport",
      "Effect": "Deny",
      "Principal": "*",
      "Action": "s3:*",
      "Resource": ["arn:aws:s3:::${bucket}", "arn:aws:s3:::${bucket}/*"],
      "Condition": { "Bool": { "aws:SecureTransport": "false" } }
    }
  ]
}
EOF
)"

  echo "Bucket $bucket is ready."
}

case "${1:-}" in
  name)
    bucket_name
    ;;
  create)
    bucket=$(bucket_name)
    create_bucket "$bucket"
    ;;
  *)
    echo "usage: $0 name|create" >&2
    exit 1
    ;;
esac
