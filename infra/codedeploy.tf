# CodeDeploy drives the blue/green rollout:
#
#   1. A new task set ("green") starts on the green target group. Production
#      traffic is untouched.
#   2. Green tasks must pass ALB health checks (/healthz); watch them prove
#      themselves on the test listener (:8080).
#   3. If anything goes wrong - failed health checks, or one of the
#      CloudWatch alarms firing - the deployment fails and CodeDeploy
#      rolls back automatically: green is torn down, blue keeps serving.
#   4. Healthy green set -> CodeDeploy reroutes the production listener.
#
# That is the whole self-healing trick: shipping a broken release is safe
# because the broken tasks never receive production traffic.
#
# HOW THESE RESOURCES ARE CREATED: the Terraform AWS provider always syncs
# tags after creating a CodeDeploy resource, and this course account denies
# codedeploy:TagResource + codedeploy:ListTagsForResource - so by default
# (codedeploy_in_terraform = false) these resources are created by
# scripts/bootstrap-codedeploy.sh instead, which mirrors this config 1:1.
# The config below stays complete so that, once the account grants the tag
# permissions, setting codedeploy_in_terraform = true and importing the two
# existing resources puts them back under IaC.

resource "aws_codedeploy_app" "app" {
  count            = var.codedeploy_in_terraform ? 1 : 0
  compute_platform = "ECS"
  name             = local.name
}

resource "aws_codedeploy_deployment_group" "app" {
  count    = var.codedeploy_in_terraform ? 1 : 0
  app_name = aws_codedeploy_app.app[0].name
  # "-bg" matches scripts/bootstrap-codedeploy.sh, which creates the group
  # this account's permissions allow (CodeDeploy resource tag/update/delete
  # actions are denied here; see the script and variables.tf for details).
  deployment_group_name = "${local.name}-bg"
  service_role_arn      = aws_iam_role.codedeploy.arn

  deployment_config_name = "CodeDeployDefault.ECSAllAtOnce"

  deployment_style {
    deployment_option = "WITH_TRAFFIC_CONTROL"
    deployment_type   = "BLUE_GREEN"
  }

  ecs_service {
    cluster_name = aws_ecs_cluster.main.name
    service_name = aws_ecs_service.app.name
  }

  load_balancer_info {
    target_group_pair_info {
      prod_traffic_route {
        listener_arns = [aws_lb_listener.prod.arn]
      }

      test_traffic_route {
        listener_arns = [aws_lb_listener.test.arn]
      }

      target_group {
        name = aws_lb_target_group.blue.name
      }

      target_group {
        name = aws_lb_target_group.green.name
      }
    }
  }

  blue_green_deployment_config {
    deployment_ready_option {
      # Once the green tasks pass their ALB health checks, CodeDeploy HALTS
      # at the ready gate instead of rerouting; scripts/deploy.sh calls
      # ContinueDeployment after a short peek window (the release is briefly
      # visible on the test listener). wait_time_in_minutes is the safety
      # timeout: if nothing continues the deployment - e.g. the script died -
      # the deployment stops and rolls back automatically.
      action_on_timeout    = "STOP_DEPLOYMENT"
      wait_time_in_minutes = 2
    }

    terminate_blue_instances_on_deployment_success {
      action                           = "TERMINATE"
      termination_wait_time_in_minutes = 1
    }
  }

  # Roll back automatically if the deployment fails or a CloudWatch alarm
  # (target 5xx / unhealthy targets) fires mid-deploy. This is what turns a
  # red deployment into a non-event for users.
  auto_rollback_configuration {
    enabled = true
    events  = ["DEPLOYMENT_FAILURE", "DEPLOYMENT_STOP_ON_ALARM"]
  }

  # The alarms also act as a tripwire *after* a healthy reroute, catching
  # releases that pass health checks but still misbehave under traffic.
  alarm_configuration {
    enabled = true
    alarms = [
      aws_cloudwatch_metric_alarm.target_5xx.arn,
      aws_cloudwatch_metric_alarm.unhealthy_hosts.arn,
    ]
  }
}
