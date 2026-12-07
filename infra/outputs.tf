output "app_url" {
  description = "The hosted project endpoint (production traffic)."
  value       = "http://${aws_lb.main.dns_name}"
}

output "test_listener_url" {
  description = "During a deployment, this serves the INCOMING release before it takes production traffic. http://<url>:8080 - expect 500s here while the broken-release demo rolls back."
  value       = "http://${aws_lb.main.dns_name}:8080"
}

output "ecr_repo_url" {
  value = aws_ecr_repository.app.repository_url
}

output "cluster_name" {
  value = aws_ecs_cluster.main.name
}

output "service_name" {
  value = aws_ecs_service.app.name
}

output "task_definition_family" {
  value = aws_ecs_task_definition.app.family
}

output "log_group_name" {
  value = aws_cloudwatch_log_group.app.name
}

output "dashboard_url" {
  description = "CloudWatch dashboard for the demo."
  value       = "https://${var.region}.console.aws.amazon.com/cloudwatch/home?region=${var.region}#dashboards:name=${local.name}"
}

output "github_actions_role_arn" {
  description = "Set this as the AWS_DEPLOY_ROLE_ARN variable in your GitHub repo (Settings > Secrets and variables > Actions > Variables). Empty until `github_repo` is set in terraform.tfvars - the GitHub Actions resources are opt-in."
  value       = length(aws_iam_role.github_actions) > 0 ? one(aws_iam_role.github_actions[*].arn) : ""
}
