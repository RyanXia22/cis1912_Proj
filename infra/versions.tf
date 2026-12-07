terraform {
  # >= 1.10 for S3-native state locking (use_lockfile) - see the backend
  # config that scripts/bootstrap.sh writes to infra/_backend.tf.
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  # NOTE: the S3 backend block lives in infra/_backend.tf, which is written
  # by `make bootstrap` (scripts/bootstrap.sh) and is gitignored, because the
  # bucket name depends on your AWS account ID and the bucket cannot be
  # created by the Terraform config that stores its own state in it.
  # Without that file, plain `terraform init` works but keeps state locally,
  # and CI runs `terraform init -backend=false`.
}
