# Security groups: the ALB is public (80 = prod traffic, 8080 = test listener
# used to preview the incoming release before it takes traffic); the app
# accepts traffic only from the ALB.
resource "aws_security_group" "alb" {
  name        = "${local.name}-alb"
  description = "ALB: public HTTP :80 (prod) and :8080 (test listener)"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "production traffic"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "test traffic (preview the incoming release before reroute)"
    from_port   = 8080
    to_port     = 8080
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${local.name}-alb" }
}

resource "aws_security_group" "service" {
  name        = "${local.name}-service"
  description = "App tasks: app port from the ALB only"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "from ALB only"
    from_port       = var.app_port
    to_port         = var.app_port
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${local.name}-service" }
}

resource "aws_lb" "main" {
  name               = "${local.name}-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = aws_subnet.public[*].id

  tags = { Name = "${local.name}-alb" }
}

# Two target groups: whichever currently carries production traffic is
# "blue"; the other one, "green", is where CodeDeploy launches the next
# release. The roles swap on every successful deployment.
resource "aws_lb_target_group" "blue" {
  name     = "${local.name}-blue"
  port     = var.app_port
  protocol = "HTTP"
  vpc_id   = aws_vpc.main.id
  # Fargate tasks register by ENI IP:
  target_type = "ip"

  # 5 minutes of post-deregistration drain is unnecessary for a demo app.
  deregistration_delay = 30

  health_check {
    path                = "/healthz"
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_target_group" "green" {
  name                 = "${local.name}-green"
  port                 = var.app_port
  protocol             = "HTTP"
  vpc_id               = aws_vpc.main.id
  target_type          = "ip"
  deregistration_delay = 30

  health_check {
    path                = "/healthz"
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_listener" "prod" {
  load_balancer_arn = aws_lb.main.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.blue.arn
  }

  # CodeDeploy owns the production listener from the first release onward:
  # every deployment rewrites the forward rule to whichever target group is
  # taking over. If Terraform managed it back, the next apply would undo the
  # last deployment's traffic routing.
  lifecycle {
    ignore_changes = [default_action]
  }
}

# The test listener: during a deployment it points at the green target
# group, so you can watch the incoming release before it takes traffic.
resource "aws_lb_listener" "test" {
  load_balancer_arn = aws_lb.main.arn
  port              = 8080
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.green.arn
  }

  # Same as the prod listener: CodeDeploy's rerouting rewrites both.
  lifecycle {
    ignore_changes = [default_action]
  }
}
