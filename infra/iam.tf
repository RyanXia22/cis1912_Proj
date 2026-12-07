# Four roles, four jobs:
#
#  1. ecs task execution role  - what the ECS *agent* uses: pull from ECR, write logs
#  2. ecs task role             - what the *container* gets; this app needs nothing
#  3. codedeploy role           - what CodeDeploy uses to shift ALB traffic
#  4. github actions role       - what CI assumes (via OIDC, no stored keys)

data "aws_iam_policy_document" "ecs_tasks_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

# 1. Task execution role: pull the image, write logs. AWS-managed policy.
resource "aws_iam_role" "execution" {
  name               = "${local.name}-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_trust.json
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

# 2. Task role: what the running container can do in AWS. The app talks to
# nobody, so this role has no policies attached. The distinction matters:
# a compromised container only holds these (empty) credentials, not the
# execution role's ECR/log access.
resource "aws_iam_role" "task" {
  name               = "${local.name}-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_trust.json
}

# 3. CodeDeploy service role for blue/green deployments: the AWS-managed
# policy grants exactly the ECS/ELB/CloudWatch calls CodeDeploy needs.
data "aws_iam_policy_document" "codedeploy_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["codedeploy.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "codedeploy" {
  name               = "${local.name}-codedeploy"
  assume_role_policy = data.aws_iam_policy_document.codedeploy_trust.json
}

resource "aws_iam_role_policy_attachment" "codedeploy" {
  role       = aws_iam_role.codedeploy.name
  policy_arn = "arn:aws:iam::aws:policy/AWSCodeDeployRoleForECS"
}

# 4. GitHub Actions. Instead of a long-lived access key stored as a CI
# secret, GitHub's OIDC provider lets the workflow swap a signed token for
# temporary AWS credentials. Nothing secret is stored anywhere.
#
# These resources are OPT-IN: they only get created when `github_repo` is
# set in terraform.tfvars. Creating the OIDC provider needs
# iam:CreateOpenIDConnectProvider, which some accounts (e.g. restricted
# course accounts) deny - with github_repo unset, everything else applies
# cleanly and releases deploy with `make release` instead of from CI.
locals {
  enable_github_actions = var.github_repo != ""
}

resource "aws_iam_openid_connect_provider" "github" {
  count = local.enable_github_actions && var.github_oidc_provider_arn == "" ? 1 : 0

  url = "https://token.actions.githubusercontent.com"

  client_id_list = ["sts.amazonaws.com"]

  # AWS ignores thumbprints for this well-known provider nowadays, but the
  # field is required; this is GitHub's current OIDC thumbprint.
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1"]
}

locals {
  github_oidc_provider_arn = (
    local.enable_github_actions ?
    (var.github_oidc_provider_arn != "" ?
      var.github_oidc_provider_arn :
    one(aws_iam_openid_connect_provider.github[*].arn)) :
    ""
  )
}

resource "aws_iam_role" "github_actions" {
  count = local.enable_github_actions ? 1 : 0

  name = "${local.name}-github-actions"

  # Trust only tokens minted for this repository (any ref). Set
  # `github_repo` in terraform.tfvars or the trust policy matches nothing.
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Federated = local.github_oidc_provider_arn }
        Action    = "sts:AssumeRoleWithWebIdentity"
        Condition = {
          StringEquals = {
            "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
            "token.actions.githubusercontent.com:sub" = "repo:${var.github_repo}:*"
          }
        }
      }
    ]
  })
}

# Exactly the permissions a release needs: push an image, register a task
# definition, start a CodeDeploy deployment, read logs and ALB state.
# In a production setup this would be split further (plan vs deploy), and
# a fork PR could not reach it because its OIDC sub wouldn't match.
data "aws_iam_policy_document" "github_deploy" {
  statement {
    sid = "PushReleaseImages"

    actions = [
      "ecr:GetAuthorizationToken",
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
      "ecr:DescribeImages",
      "ecr:DescribeRepositories",
    ]

    resources = ["*"] # GetAuthorizationToken cannot be resource-scoped
  }

  statement {
    sid = "RegisterTaskDefinitions"

    actions = [
      "ecs:RegisterTaskDefinition",
      "ecs:DescribeTaskDefinition",
      "ecs:DescribeServices",
      "ecs:DescribeTasks",
      "ecs:ListTasks",
    ]

    resources = ["*"] # RegisterTaskDefinition has no resource-level permissions
  }

  statement {
    sid       = "PassTaskRolesToEcs"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.execution.arn, aws_iam_role.task.arn]

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  statement {
    sid = "TriggerCodeDeployRollouts"

    actions = [
      "codedeploy:CreateDeployment",
      "codedeploy:GetDeployment",
      "codedeploy:GetDeploymentConfig",
      "codedeploy:GetDeploymentGroup",
      "codedeploy:BatchGetDeploymentGroups",
      "codedeploy:GetApplicationRevision",
      "codedeploy:ContinueDeployment", # reroute at the STOP_DEPLOYMENT ready gate (see deploy.sh)
    ]

    resources = ["*"]
  }

  statement {
    sid       = "ReadLogsForTroubleshooting"
    actions   = ["logs:GetLogEvents", "logs:FilterLogEvents", "logs:DescribeLogStreams"]
    resources = ["${aws_cloudwatch_log_group.app.arn}:*"]
  }

  statement {
    sid = "ReadAlbStateForSmokeTests"

    actions = [
      "elasticloadbalancing:DescribeLoadBalancers",
      "elasticloadbalancing:DescribeTargetGroups",
      "elasticloadbalancing:DescribeTargetHealth",
    ]

    resources = ["*"]
  }

  statement {
    sid       = "Identity"
    actions   = ["sts:GetCallerIdentity"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "github_deploy" {
  count  = local.enable_github_actions ? 1 : 0
  name   = "deploy"
  role   = one(aws_iam_role.github_actions[*].id)
  policy = data.aws_iam_policy_document.github_deploy.json
}
