# Writeup — Self-Healing Deploys

**Project:** a tiny web app (`/`, `/version`, `/healthz`) whose actual product
is its deployment pipeline. The hosted endpoint is an Application Load
Balancer fronting an ECS Fargate service (URL printed by `make url` after
setup). The demo: ship a release flagged `FAILURE_MODE=broken`, watch it fail
health checks on the test listener, and watch CodeDeploy roll it back
automatically while production traffic never touches the broken build.

Topic-to-pillar map (details in the paragraphs below):

| # | Topic | Pillars |
|---|-------|---------|
| 1 | Dockerfile + Docker Compose | Portability |
| 2 | Amazon ECR | Portability, Reproducibility |
| 3 | Terraform (+ S3 remote state, native locking) | Reproducibility |
| 4 | GitHub Actions CI | Reproducibility |
| 5 | GitHub OIDC federation to IAM | Security & access (supports all three) |
| 6 | ECS Fargate + ALB | Portability |
| 7 | Blue/green deployments (CodeDeploy) | Reproducibility, Portability |
| 8 | Automated rollback (health checks + CloudWatch alarms) | Observability, Reproducibility |
| 9 | CloudWatch: logs, metrics, alarms, dashboard, SNS | Observability |
| 10 | One-command setup (Makefile) + release toggle | Developer experience (supports all three) |

---

## 1. Dockerfile + Docker Compose — Portability

**Pillar: Portability.** The app plus its dependencies (Flask, gunicorn) are
packaged into one image that runs byte-for-byte identical on my laptop
(`make run`, via Docker Compose) and on ECS Fargate, where the *same* image is
pulled from ECR. `make run-broken` boots the exact broken variant I use to
demo the rollback, so the failure mode is reproducible locally too. Without
a container I would have to install the right Python version and pinned
dependencies on every machine that wants to run the app — my laptop, the CI
runner, and whatever AWS computes — and each environment would drift
independently ("works on my machine"). A subtle-but-classic failure mode
becomes impossible: the ALB health check in AWS fails because AWS's
environment differs from mine. *Alternative I could have picked instead:*
building a machine image (Packer AMI), or a buildpack tool (Nixpacks, Koyeb
buildpacks); those tie the artifact to a specific platform instead of any
Linux host with Docker.

## 2. Amazon ECR — Portability, Reproducibility

**Pillars: Portability and Reproducibility.** Every release is a
cryptographically-addressed image in ECR, tagged with the git sha plus a
build timestamp. The registry is AWS-integrated (IAM-scoped access, no extra
credentials on the Fargate side), scan-on-push runs vulnerability checks, and
tags are **immutable** so `:a1b2c3d-1733000000` always means those exact
bits — the task definition, the ECR tag and the `/version` route all identify
the same release. A lifecycle policy keeps the last 30 images and expires
untagged ones so the registry (and bill) stay tidy. Without a registry I would
ship images by exporting tarballs or relying on a public hub: releases
wouldn't be addressable, access control would be "please don't pull this",
and re-pushes could silently overwrite the tag that a rollback is counting
on. *Alternative:* Docker Hub, GitHub Container Registry, or AWS's public ECR
— all workable, but ECR keeps auth inside the same IAM story as everything
else here.

## 3. Terraform with remote state (S3 + native locking) — Reproducibility

**Pillar: Reproducibility.** The entire AWS stack — VPC and subnets, ECR,
IAM roles, the ECS cluster, task definition and service, the ALB with its
blue/green target groups and listeners, the CodeDeploy application and
deployment group, CloudWatch log group, alarms, SNS topic, and dashboard —
is declared in `infra/` and created by one command (`make infra`; teardown
is one too). State lives in a versioned, encrypted S3 bucket, locked with
Terraform's S3-native lockfile (a `.tflock` object written with conditional
requests), so it survives crashed laptops and can't be corrupted by two
concurrent applies. I chose that over the classic DynamoDB lock table
because the course AWS account's IAM policy denies DynamoDB entirely — a
real-world constraint that shaped the design. The state bucket itself is
created by `scripts/bootstrap.sh`, because of the chicken-and-egg problem: the bucket
that stores the state can't be created by the Terraform run whose state it
would store. Without IaC I would click through a dozen AWS consoles to build
this by hand — slow, unreviewable, undocumented, and *unrepeatable*: I could
never rebuild the stack for grading, in another region, or after an
accidental teardown, and a typo in a console field would be invisible until
it broke. *Alternative:* Pulumi or the AWS CDK (languages instead of HCL),
or the old-school alternative — a wiki page of console instructions, which is
exactly the drift-prone approach this replaces.

## 4. GitHub Actions CI — Reproducibility

**Pillar: Reproducibility** (plus developer experience). Every pull request
runs the unit tests, proves the Docker image builds, and runs `terraform fmt
-check` + `validate` — so broken code, broken containers, and invalid
infrastructure are caught *before* merge, identically for every contributor.
On push to `main`, the deploy workflow runs the tests again and then ships
the release through the same `scripts/deploy.sh` I use locally, which means
a release from GitHub and one from my terminal are the same operation by
construction. Without CI, tests run when someone remembers to run them,
"works on my machine" is the merge criterion, and each release is a
hand-crafted artifact. The PR checks also need zero credentials — forked
PRs get the full suite without any secrets. *Alternative:* Jenkins, GitLab
CI, or CircleCI; or a human checklist.

## 5. GitHub OIDC federation — Security & Access

**Pillars: supports all three** (access is reproducible, scoped, and
observable in CloudTrail). The deploy workflow holds no AWS credentials.
Instead, GitHub's OIDC identity provider is federated into an IAM role
(`infra/iam.tf`) whose trust policy is scoped to my repository's subject
(`repo:owner/name:*`), and each run exchanges a short-lived signed token for
temporary AWS credentials via `aws-actions/configure-aws-credentials`. The
role itself is least-privilege: push to the one ECR repo, register task
definitions (plus `iam:PassRole` on exactly the two task roles), start
CodeDeploy deployments, and read logs/ALB state — nothing more. One honest
caveat: the course AWS account denies `iam:CreateOpenIDConnectProvider`, so
these resources are opt-in (created only when `github_repo` is set in
tfvars); until that permission exists, releases deploy from my terminal
with `make release`, which runs the same `scripts/deploy.sh` the workflow
would. Without
OIDC I would paste a long-lived AWS access key into a GitHub secret: it
grants whatever its attached policy allows from *anywhere on the internet*
until someone rotates it, and leaks of such keys are a top source of AWS
account compromises. *Alternative:* static access keys (the anti-pattern),
or self-hosted runners using instance-roles.

## 6. ECS on Fargate + ALB — Portability

**Pillar: Portability.** Fargate runs the same container image from topic 1
without my managing a single server — no AMI patches, no capacity planning,
no kubelets; the ECS service just keeps N healthy tasks (2 by default)
running. The ALB provides the front door: health checks on `/healthz`, two
target groups for blue/green, a production listener (:80) and a test
listener (:8080). Without Fargate I'd provision and patch EC2 instances or
a Kubernetes control plane — real work that also adds failure modes my app
doesn't care about — and I'd wire my own reverse proxy and health checking.
*Alternative:* EKS (managed Kubernetes), Lambda behind API Gateway, EC2 +
auto scaling, or App Runner; the container stays the same, which is the
portability pillar paying off.

## 7. Blue/green deployments (CodeDeploy) — Reproducibility, Portability

**Pillars: Reproducibility** (the release process is codified: same input,
same rollout, every time) **and Portability** (a release is one immutable
image; swapping releases is swapping a pointer, not mutating servers). The
ECS service uses the `CODE_DEPLOY` deployment controller; each release
registers a new task-definition revision and CodeDeploy launches the new
(green) task set on the *other* target group while production (blue) keeps
serving. The green tasks must pass ALB health checks while visible on the
test listener — `curl :8080/version` shows the incoming release before it
takes traffic. The group then *halts* at the ready gate
(`deploymentReadyOption: STOP_DEPLOYMENT`), and the release script calls
`ContinueDeployment` after a short peek window to reroute production
traffic; if nothing continues the deployment within two minutes, the gate
times out and the deployment rolls back automatically. (Getting here taught
me the CodeDeploy semantics the hard way: I first assumed STOP_DEPLOYMENT
meant "wait two minutes, then auto-reroute" — it actually halts for an
explicit ContinueDeployment call, which is exactly what creates the peek
window and its safety timeout.) One account-driven caveat: this AWS account denies
CodeDeploy's tag APIs (`codedeploy:TagResource`/`ListTagsForResource`),
which the Terraform provider calls even for untagged resources — so the
CodeDeploy application + deployment group are created by an idempotent CLI
script (`scripts/bootstrap-codedeploy.sh`, part of `make infra`) that
declares exactly this configuration; the Terraform equivalent is retained
in `infra/codedeploy.tf` and can be adopted via `terraform import` once
the permission exists. Without this, releasing means either stop-the-world
downtime or in-place upgrades that take prod down mid-rollout; DNS-swap
blue/green by hand is slower, unautomated, and easy to fumble at 2am.
*Alternative:* ECS's own rolling deploys with the circuit breaker (simpler
but exposes half the traffic to a bad release during rollout), canary
configs like `CodeDeployDefault.ECSLinear10PercentEvery1Minutes`, or Argo
Rollouts on EKS.

## 8. Automated rollback — Observability, Reproducibility

**Pillars: Observability** (the decision to roll back is made from
*observed* signals — health checks and CloudWatch alarms) **and
Reproducibility** (recovery is a codified constant, not a human on call).
This is the project's headline. The CodeDeploy deployment group enables
`auto_rollback_configuration` on `DEPLOYMENT_FAILURE` and
`DEPLOYMENT_STOP_ON_ALARM`, and references two CloudWatch alarms (target 5xx
and unhealthy hosts). But the heart of the demo is the release script's own
circuit breaker: CodeDeploy's ready gate proves only that the green *task
set is steady* — tasks running — not that the targets pass ALB health checks
(a discovery made the hard way: a broken release once passed that gate). So
`scripts/deploy.sh` verifies `DescribeTargetHealth` at the gate and only
calls `ContinueDeployment` when every green target is healthy; a broken
release is never promoted, the gate's 2-minute timeout stops the deployment,
and CodeDeploy tears the green set down. In the demo (`make break-it` with
`FAILURE_MODE=broken`), production keeps serving the old release the whole
time, verified by `/version` reporting the previous sha. The alarms are the
second layer — they block *future* deployments while traffic is actively
broken, which itself caused a memorable incident: after a bad release went
live, its alarms blocked the fix deployment, and recovery meant temporarily
lifting the alarm thresholds (the `--override-alarm-configuration` escape
hatch requires codedeploy:UpdateDeploymentGroup, which this account denies),
shipping the good release, and restoring the alarms with terraform. Without automated rollback a bad
deploy means page a human, diagnose, and manually redeploy the previous
release — minutes-to-hours of broken or degraded production, and an incident
report. With it, the broken deploy is a non-event that shows up as a red
step in CI. *Alternative:* the ECS deployment circuit breaker, or PagerDuty
→ human (slower in every dimension).

## 9. CloudWatch: logs, metrics, alarms, dashboard, SNS — Observability

**Pillar: Observability.** Container stdout is shipped by the `awslogs`
driver into one CloudWatch Logs group (`aws logs tail` sees every task),
which is the centralized-logging story — no SSH. The dashboard
(`terraform output dashboard_url`) shows traffic, 2xx/5xx per target group,
unhealthy hosts, p99 latency, ECS CPU/memory, running task count, and a
Logs Insights widget with recent lines; during the demo the unhealthy-hosts
and 5xx panels tell the rollback story in real time. Two metric alarms
sum each metric across *both* target groups (their roles swap every
deploy): any 5xx, or two minutes of unhealthy targets, breach them. They
publish to SNS (email subscription if configured) **and** are wired into
the CodeDeploy deployment group as rollback triggers — so the alerting
isn't just for humans, it's an input to the self-healing behavior. One
account-driven caveat: this AWS account denies `sns:CreateTopic`, so the
SNS/email half is opt-in scaffolding — the alarms still evaluate, still
fire, and still drive the automatic rollback; only the email notification
would need that permission. Without
this stack I'd tail logs over SSH onto individual ephemeral tasks (impossible
with Fargate anyway), have no latency/error history, no alerts, and — most
importantly — no automated signal for rollback to act on.
*Alternative:* Prometheus + Grafana (with more plumbing on ECS), Datadog
(SaaS, $), or the ELK stack; CloudWatch is the native, zero-extra-hardware
choice for an ALB+Fargate architecture.

## 10. One-command setup + the release toggle — Developer Experience

**Pillars: supports all three** (every workflow is one reproducible,
portable command with observable results). The Makefile makes the project's
whole lifecycle — `make bootstrap` (state), `make infra` (the stack),
`make release` / `make break-it` (deploy), `make smoke` / `make status`
(verify), `make destroy` — a single command each, with `make help` as the
map. The broken-release toggle (`FAILURE_MODE=broken`, threaded from
`docker-compose.yml` and the deploy script into the task definition) is a
deliberately minimal feature flag: it makes "ship a bad release" a
first-class operation, which is what makes the self-healing demo
demonstrable on demand instead of something you wait to happen. Without
one-command setup, environment setup is a wiki page of 30 manual steps that
diverges from reality after the first week; without the toggle, the only
way to demo a rollback is to commit a real bug. *Alternative:* `just` or
`task` instead of make, and a real feature-flag service (LaunchDarkly,
AppConfig) instead of an environment variable.
