# Amazon ECR: the image registry. CI pushes one image per commit (tagged
# with the git SHA) and the ECS task definitions reference them by
# sha-pinned digest-of-record.
resource "aws_ecr_repository" "app" {
  name = "${local.name}-app"

  # A git SHA tag should always mean the same bits: forbid overwriting tags.
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  # Course project convenience: `terraform destroy` can delete the repo
  # without a manual "empty the images first" step.
  force_delete = true
}

# Keep the registry (and the bill) tidy: drop untagged images after a week
# and keep only the 30 most recent images. Note the ECR lifecycle-policy
# schema: each rule nests its filter under "selection" and its effect under
# "action" - flattening these fields makes the AWS provider crash.
resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "expire untagged images after 7 days"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 7
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "keep only the 30 most recent images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = 30
        }
        action = { type = "expire" }
      }
    ]
  })
}
