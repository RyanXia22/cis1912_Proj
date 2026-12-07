provider "aws" {
  region = var.region

  # No provider-level default_tags: this account denies
  # codedeploy:TagResource, and CodeDeploy resources can't opt out of
  # default_tags - tagging them would fail the whole apply. Individual
  # resources still set their own Name tags where set below.
}

data "aws_caller_identity" "current" {}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  name    = var.project_name
  account = data.aws_caller_identity.current.account_id
  azs     = slice(data.aws_availability_zones.available.names, 0, 2)
}
