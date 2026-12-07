resource "aws_ecs_cluster" "main" {
  name = "${local.name}-cluster"

  # Container Insights (extra ECS metrics) is off to keep the bill down;
  # the ALB + CloudWatch metrics below cover the observability story.
  tags = { Name = "${local.name}-cluster" }
}

# The initial ("bootstrap") task definition. It runs a tiny placeholder
# server so the stack comes up healthy before the first real release.
# From then on CodeDeploy owns releases: scripts/deploy.sh registers new
# revisions of this family and shifts traffic; Terraform never touches the
# service again (see the lifecycle block on aws_ecs_service.app).
resource "aws_ecs_task_definition" "app" {
  family                   = "${local.name}-app"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([
    {
      name      = "app"
      image     = var.bootstrap_image
      essential = true

      # http-echo flags: listen on the app port, answer anything with 200.
      command = [
        "-listen=:${var.app_port}",
        "-text=cis1912 bootstrap placeholder - ship a real release with: make release",
      ]

      portMappings = [
        {
          containerPort = var.app_port
          protocol      = "tcp"
        }
      ]

      environment = [
        { name = "APP_VERSION", value = "bootstrap" },
        { name = "FAILURE_MODE", value = "ok" },
      ]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.app.name
          "awslogs-region"        = var.region
          "awslogs-stream-prefix" = "app"
        }
      }
    }
  ])
}

resource "aws_ecs_service" "app" {
  name            = "${local.name}-service"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.app.arn
  desired_count   = var.desired_count
  launch_type     = "FARGATE"

  # The important line: deployments are CodeDeploy blue/green rollouts, not
  # ECS rolling updates. New task sets start on the green target group and
  # only receive production traffic after passing health checks; failures
  # roll back automatically (see codedeploy.tf).
  deployment_controller {
    type = "CODE_DEPLOY"
  }

  network_configuration {
    subnets          = aws_subnet.public[*].id
    security_groups  = [aws_security_group.service.id]
    assign_public_ip = true
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.blue.arn
    container_name   = "app"
    container_port   = var.app_port
  }

  # CodeDeploy owns the service's task definition and target group from the
  # first release onward; every release re-assigns both. If Terraform tried
  # to manage them, the next `terraform apply` would undo the last deploy.
  lifecycle {
    ignore_changes = [task_definition, load_balancer]
  }
}
