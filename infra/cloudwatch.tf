# Centralized logging: the container writes to stdout, the awslogs driver
# ships everything to one CloudWatch Logs group. `aws logs tail` (or the
# Logs Insights widget on the dashboard) shows all tasks in one place.
resource "aws_cloudwatch_log_group" "app" {
  name              = "/ecs/${local.name}-app"
  retention_in_days = 14
}

# Alerting is opt-in: the topic only exists when an email is configured.
# The alarms do NOT need it - they evaluate, fire, and drive the CodeDeploy
# auto-rollback regardless (see alarm_configuration in codedeploy.tf); only
# the email notification needs SNS. (Some accounts deny sns:CreateTopic -
# with alarm_email unset, this project never touches SNS.)
resource "aws_sns_topic" "alerts" {
  count = var.alarm_email != "" ? 1 : 0
  name  = "${local.name}-alerts"
}

resource "aws_sns_topic_subscription" "email" {
  count     = var.alarm_email != "" ? 1 : 0
  topic_arn = aws_sns_topic.alerts[0].arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

# Alarm 1: the target group(s) are returning 5xx. These two alarms are not
# just for humans - the CodeDeploy deployment group references them
# (alarm_configuration in codedeploy.tf), so a firing alarm mid-deploy
# stops the rollout and rolls back automatically.
#
# Each alarm sums the metric over both target groups, because which one is
# "blue" vs "green" swaps with every deployment.
resource "aws_cloudwatch_metric_alarm" "target_5xx" {
  alarm_name          = "${local.name}-target-5xx"
  alarm_description   = "App targets are returning HTTP 5xx responses. Wired into the CodeDeploy deployment group as a rollback trigger."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  threshold           = 0
  treat_missing_data  = "notBreaching"

  alarm_actions = var.alarm_email != "" ? [aws_sns_topic.alerts[0].arn] : []
  ok_actions    = var.alarm_email != "" ? [aws_sns_topic.alerts[0].arn] : []

  metric_query {
    id          = "target_5xx"
    expression  = "blue_5xx + green_5xx"
    label       = "target 5xx responses"
    return_data = true
  }

  metric_query {
    id = "blue_5xx"

    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HTTPCode_Target_5XX_Count"
      period      = 60
      stat        = "Sum"
      dimensions = {
        LoadBalancer = aws_lb.main.arn_suffix
        TargetGroup  = aws_lb_target_group.blue.arn_suffix
      }
    }
  }

  metric_query {
    id = "green_5xx"

    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HTTPCode_Target_5XX_Count"
      period      = 60
      stat        = "Sum"
      dimensions = {
        LoadBalancer = aws_lb.main.arn_suffix
        TargetGroup  = aws_lb_target_group.green.arn_suffix
      }
    }
  }
}

# Alarm 2: registered targets failing health checks. A broken release
# (FAILURE_MODE=broken) trips this within a couple of minutes, because the
# green tasks fail /healthz and never leave the unhealthy state.
resource "aws_cloudwatch_metric_alarm" "unhealthy_hosts" {
  alarm_name          = "${local.name}-unhealthy-targets"
  alarm_description   = "ALB targets are failing health checks. Wired into the CodeDeploy deployment group as a rollback trigger."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  threshold           = 0
  treat_missing_data  = "notBreaching"

  alarm_actions = var.alarm_email != "" ? [aws_sns_topic.alerts[0].arn] : []
  ok_actions    = var.alarm_email != "" ? [aws_sns_topic.alerts[0].arn] : []

  metric_query {
    id          = "unhealthy"
    expression  = "blue_unhealthy + green_unhealthy"
    label       = "unhealthy targets"
    return_data = true
  }

  metric_query {
    id = "blue_unhealthy"

    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "UnHealthyHostCount"
      period      = 60
      stat        = "Maximum"
      dimensions = {
        LoadBalancer = aws_lb.main.arn_suffix
        TargetGroup  = aws_lb_target_group.blue.arn_suffix
      }
    }
  }

  metric_query {
    id = "green_unhealthy"

    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "UnHealthyHostCount"
      period      = 60
      stat        = "Maximum"
      dimensions = {
        LoadBalancer = aws_lb.main.arn_suffix
        TargetGroup  = aws_lb_target_group.green.arn_suffix
      }
    }
  }
}

# The demo dashboard: traffic, errors, health, latency, service health, and
# recent log lines - the story of a release (and of a rollback) in one page.
resource "aws_cloudwatch_dashboard" "main" {
  dashboard_name = local.name

  dashboard_body = jsonencode({
    widgets = [
      {
        type   = "text"
        x      = 0
        y      = 0
        width  = 24
        height = 2
        properties = {
          markdown = "# ${local.name} - self-healing blue/green deployments\nProd: http://${aws_lb.main.dns_name} | Test listener (incoming release): http://${aws_lb.main.dns_name}:8080"
        }
      },
      {
        type   = "metric"
        x      = 0
        y      = 2
        width  = 8
        height = 6
        properties = {
          title   = "Traffic & errors"
          view    = "timeSeries"
          region  = var.region
          period  = 60
          stacked = false
          metrics = [
            ["AWS/ApplicationELB", "RequestCount", "LoadBalancer", aws_lb.main.arn_suffix, { stat = "Sum" }],
            ["AWS/ApplicationELB", "HTTPCode_Target_2XX_Count", "TargetGroup", aws_lb_target_group.blue.arn_suffix, "LoadBalancer", aws_lb.main.arn_suffix, { stat = "Sum" }],
            ["AWS/ApplicationELB", "HTTPCode_Target_2XX_Count", "TargetGroup", aws_lb_target_group.green.arn_suffix, "LoadBalancer", aws_lb.main.arn_suffix, { stat = "Sum" }],
            ["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", "TargetGroup", aws_lb_target_group.blue.arn_suffix, "LoadBalancer", aws_lb.main.arn_suffix, { stat = "Sum" }],
            ["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", "TargetGroup", aws_lb_target_group.green.arn_suffix, "LoadBalancer", aws_lb.main.arn_suffix, { stat = "Sum" }],
          ]
        }
      },
      {
        type   = "metric"
        x      = 8
        y      = 2
        width  = 8
        height = 6
        properties = {
          title   = "Unhealthy targets (rollback trigger)"
          view    = "timeSeries"
          region  = var.region
          period  = 60
          stacked = false
          metrics = [
            ["AWS/ApplicationELB", "UnHealthyHostCount", "TargetGroup", aws_lb_target_group.blue.arn_suffix, "LoadBalancer", aws_lb.main.arn_suffix, { stat = "Maximum" }],
            ["AWS/ApplicationELB", "UnHealthyHostCount", "TargetGroup", aws_lb_target_group.green.arn_suffix, "LoadBalancer", aws_lb.main.arn_suffix, { stat = "Maximum" }],
          ]
        }
      },
      {
        type   = "metric"
        x      = 16
        y      = 2
        width  = 8
        height = 6
        properties = {
          title   = "Response time p99"
          view    = "timeSeries"
          region  = var.region
          period  = 60
          stacked = false
          metrics = [
            ["AWS/ApplicationELB", "TargetResponseTime", "TargetGroup", aws_lb_target_group.blue.arn_suffix, "LoadBalancer", aws_lb.main.arn_suffix, { stat = "p99" }],
            ["AWS/ApplicationELB", "TargetResponseTime", "TargetGroup", aws_lb_target_group.green.arn_suffix, "LoadBalancer", aws_lb.main.arn_suffix, { stat = "p99" }],
          ]
        }
      },
      {
        type   = "metric"
        x      = 0
        y      = 8
        width  = 8
        height = 6
        properties = {
          title   = "ECS CPU"
          view    = "timeSeries"
          region  = var.region
          period  = 60
          stacked = false
          metrics = [
            ["AWS/ECS", "CPUUtilization", "ClusterName", aws_ecs_cluster.main.name, "ServiceName", aws_ecs_service.app.name],
          ]
        }
      },
      {
        type   = "metric"
        x      = 8
        y      = 8
        width  = 8
        height = 6
        properties = {
          title   = "ECS memory"
          view    = "timeSeries"
          region  = var.region
          period  = 60
          stacked = false
          metrics = [
            ["AWS/ECS", "MemoryUtilization", "ClusterName", aws_ecs_cluster.main.name, "ServiceName", aws_ecs_service.app.name],
          ]
        }
      },
      {
        type   = "metric"
        x      = 16
        y      = 8
        width  = 8
        height = 6
        properties = {
          title   = "Running tasks"
          view    = "timeSeries"
          region  = var.region
          period  = 60
          stacked = false
          metrics = [
            ["AWS/ECS", "RunningTaskCount", "ClusterName", aws_ecs_cluster.main.name, "ServiceName", aws_ecs_service.app.name, { stat = "Maximum" }],
          ]
        }
      },
      {
        type   = "log"
        x      = 0
        y      = 14
        width  = 24
        height = 8
        properties = {
          title         = "Recent app logs (CloudWatch Logs)"
          region        = var.region
          view          = "table"
          logGroupNames = [aws_cloudwatch_log_group.app.name]
          query         = "fields @timestamp, @message\n| sort @timestamp desc\n| limit 25"
        }
      },
    ]
  })
}
