# Self-Healing Deploys — CIS 1912 Final Project

A deliberately tiny web app ("hello world plus a health check") whose point is
the DevOps around it: **ship a broken build to production and watch the system
roll itself back — with production traffic never touched by the bad release.**

The app has a `/version` route and a toggle (`FAILURE_MODE=broken`) that makes
a release return errors. That toggle is how you ship a "bad" release on
purpose: the broken tasks fail their health checks, CodeDeploy fails the
deployment, and the automatic rollback keeps prod on the last good release.

**Deliverables:** the hosted endpoint (an ALB fronting ECS Fargate) and
[WRITEUP.md](WRITEUP.md), which maps each topic to the DevOps pillars it
serves.

## The demo in one paragraph

```
git push ─► GitHub Actions ─► tests ─► docker build ─► push to ECR
        ─► register new ECS task definition ─► CodeDeploy blue/green deployment
                    │
                    ├─ green targets healthy ─► script continues ─► reroute :80 ✅
                    │
                    └─ green targets UNHEALTHY ─► script won't continue ─►
                       gate timeout stops deployment ─► automatic rollback ❌
                                                                    prod never blinks
```

- **Ship a good release:** `make release` (or push to `main`). The new release
  starts on the *green* target group behind the test listener (`:8080`) and
  CodeDeploy halts at the ready gate - which only proves the tasks are
  *running*. The script then verifies the green targets are actually
  **healthy** per the ALB, and only then calls `ContinueDeployment` to reroute
  production traffic (`:80`).
- **Ship a broken release:** `make break-it` (or run the `deploy` workflow with
  `failure_mode: broken`). The new tasks return 503 on `/healthz`, so the
  script's target-health check at the ready gate sees **unhealthy** targets
  and refuses to reroute traffic. The gate's 2-minute timeout then stops the
  deployment and CodeDeploy tears the broken green set down - while
  `curl $URL/version` happily reports the *old* version the entire time.
  Production never serves a single broken request.

## Architecture

```
                     internet
                         │
                         ▼ :80 (prod)          :8080 (test listener - peek at the
                   ┌───────────┐               incoming release before reroute)
                   │    ALB    │────────────────────────┐
                   └──┬─────┬──┘                         │
        prod traffic  │     │  test traffic              │
                      ▼     └──────────────┐             ▼
        ┌──────────────────┐      ┌──────────────────┐
        │  blue target grp │      │ green target grp │     roles swap after
        │  (current live)  │      │ (incoming rel.)  │     every deploy
        └────────┬─────────┘      └────────┬─────────┘
                 ▼                         ▼
        ┌──────────────────┐      ┌──────────────────┐
        │  Fargate tasks   │      │  Fargate tasks   │     ECS cluster
        │  app @ version N │      │  app @ version   │     (AWS::ECS)
        │  (healthy)       │      │  N+1 (unhealthy) │
        └──────────────────┘      └────────▲─────────┘
                                           │
                    CodeDeploy: blue/green deployment controller
                    - healthy         ─► ContinueDeployment, reroute :80
                    - unhealthy/alarm ─► auto-rollback, tear down green
```

Everything around it: Docker (local) → ECR (registry) → GitHub Actions (CI/CD,
OIDC, no stored keys) → Terraform (all infra as code, S3+DynamoDB remote
state) → CloudWatch (logs, alarms, dashboard, SNS alerts).

## Repository layout

```
app/                  the tiny app: /, /version, /healthz + the FAILURE_MODE toggle
  tests/              pytest unit tests (run in CI before any release)
Dockerfile            the container (same image runs locally and on Fargate)
docker-compose.yml    local dev environment (make run / make run-broken)
infra/                Terraform: VPC, ECR, ECS+ALB, CodeDeploy, CloudWatch, IAM
scripts/
  bootstrap.sh        one-time: create the Terraform state bucket (S3-native locking)
  bootstrap-codedeploy.sh  the CodeDeploy app + blue/green deployment group (CLI; see infra/codedeploy.tf for why)
  deploy.sh           the release pipeline (build → push → taskdef → CodeDeploy)
  destroy-codedeploy.sh  CodeDeploy teardown (part of `make destroy`)
  destroy-state.sh    teardown of the state bucket after `make destroy`
.github/workflows/    ci.yml (PRs) + deploy.yml (releases, OIDC)
Makefile              one command per workflow (see `make help`)
WRITEUP.md            the course writeup: topics × pillars
```

## Prerequisites

- AWS CLI v2 configured with credentials that can create IAM/VPC/ECS resources
- Docker, Terraform >= 1.5, jq, make, python 3 (for local tests)
- An AWS account you're allowed to spend a few dollars in (see [Cost](#cost))

## Setup (~10 minutes, three commands)

```bash
make bootstrap        # 1. create the terraform state bucket
make infra            # 2. terraform apply: the entire AWS stack
make release          # 3. ship the app for real (first blue/green deploy)
```

Notes:

- `make infra` prints the app URL, dashboard URL, and the GitHub role ARN as
  outputs. The stack comes up running a tiny placeholder server (hashicorp
  http-echo) so it's healthy from the start; `make release` replaces it with
  the real app via the same blue/green mechanism used for every release.
- Want alarm emails? Copy `infra/terraform.tfvars.example` to
  `infra/terraform.tfvars`, set `alarm_email`, and `make infra` again — then
  confirm the SNS subscription email.
- Use a different region/project name with env vars:
  `AWS_REGION=us-west-2 PROJECT=myname-bluegreen make infra`.

## The demo runbook: ship a broken build

1. **Check prod is healthy**

   ```bash
   make url           # prints the app url + test-listener url
   make smoke         # curl /version and /healthz
   ```

   `/version` reports the current release (a git sha, e.g. `a1b2c3d`).

2. **Ship the broken release**

   ```bash
   make break-it
   ```

   This builds the current commit with `FAILURE_MODE=broken`, pushes it, and
   starts a CodeDeploy deployment. The script narrates the whole thing. While
   it runs (or from another terminal), watch the fire:

   ```bash
   curl $(cd infra && terraform output -raw test_listener_url)/version
   # → HTTP 500 {"error": "this release is intentionally broken"}
   curl <app-url>/version
   # → HTTP 200, still the OLD release
   ```

   Also watch the dashboard: `make url` doesn't print it, but
   `terraform -chdir=infra output dashboard_url` does — the *unhealthy
   targets* panel goes above zero while the broken green tasks fail health
   checks, and the *unhealthy-targets alarm* fires (it's one of the two alarms
   wired into the deployment group as rollback triggers).

3. **Watch it roll itself back**

   The script's health check at the ready gate sees the green targets are
   unhealthy and refuses to reroute traffic. Within ~2 minutes the gate's
   timeout stops the deployment and CodeDeploy tears the green (broken) task
   set down, while production keeps serving the last good release. The deploy
   script finishes red on purpose ("DEPLOYMENT FAILED: production is still on
   the last good release") — the pipeline failing while the system heals
   itself is the demo. Final proof:

   ```bash
   make smoke         # /version → the OLD release, HTTP 200, as if nothing happened
   ```

4. **Ship the fix**

   ```bash
   git commit --allow-empty -m "fix: the release" && git push   # any new commit
   make release      # or just let GitHub Actions deploy it on push to main
   ```

   Green tasks are healthy this time, traffic is
   rerouted, and `/version` reports the new sha.

To do the same from GitHub: Actions → **deploy** → Run workflow →
`failure_mode: broken`. The release pipeline (`.github/workflows/deploy.yml`)
runs tests, then executes the exact same `scripts/deploy.sh`.

## GitHub Actions setup (after `make infra`)

1. Push this repo to GitHub and set in
   **Settings → Secrets and variables → Actions → Variables**:
   - `AWS_DEPLOY_ROLE_ARN` = output of `terraform -chdir=infra output
     github_actions_role_arn`
   - `AWS_REGION` = your region (default `us-east-1`)
2. Set `github_repo = "your-username/your-repo"` in
   `infra/terraform.tfvars` (see `terraform.tfvars.example`) and re-run
   `make infra`. This is what the role's OIDC trust policy is scoped to —
   without it, GitHub deploys get `AccessDenied`.

No AWS keys are stored anywhere: GitHub's OIDC token is exchanged for
short-lived role credentials. CI on pull requests (tests, docker build,
terraform fmt+validate) needs no AWS access at all.

**Note:** this step needs the account to allow `iam:CreateOpenIDConnectProvider`.
Restricted course accounts may deny it — then the GitHub-Actions resources are
simply skipped (they're opt-in: `github_repo` unset means they don't exist) and
you deploy from your terminal with `make release` instead.

## Observability

- **Dashboard:** `terraform -chdir=infra output dashboard_url` — traffic,
  2xx/5xx per target group, unhealthy hosts, p99 latency, ECS CPU/memory,
  running task count, and recent log lines.
- **Alarms:** `*-target-5xx` and `*-unhealthy-targets` publish to SNS
  (email if you set `alarm_email`) and are wired into CodeDeploy as automatic
  rollback triggers.
- **Logs:** everything the containers write to stdout lands in one log group:

  ```bash
  aws logs tail $(terraform -chdir=infra output -raw log_group_name) --follow
  ```

## Cost

Roughly **$1/day** if left running 24/7 (ALB ~$16/mo + 2 Fargate tasks
~$18/mo + pennies for ECR/logs/dashboard). Tear it down when you're done:

```bash
make destroy        # terraform destroy (make sure no deployment is in flight)
make destroy-state  # then delete the state bucket
```

Recreate everything again later with the same three setup commands — that's
the reproducibility pillar at work.

## Troubleshooting

- **`make infra` says "No terraform backend found"** — run `make bootstrap`
  first (creates the S3 state bucket + DynamoDB lock table).
- **`scripts/deploy.sh` says the ECS cluster was not found** — either
  `make infra` hasn't run, or `AWS_REGION` doesn't match the region you
  applied Terraform in (`export AWS_REGION=...`).
- **GitHub deploy fails with `Not authorized to perform
  sts:AssumeRoleWithWebIdentity`** — `github_repo` in terraform.tfvars doesn't
  match your GitHub repo (owner/name), or `AWS_DEPLOY_ROLE_ARN`/`AWS_REGION`
  variables aren't set.
- **"provider already exists" for the GitHub OIDC provider** — your account
  already has one; set `github_oidc_provider_arn` to its ARN in tfvars.
- **`make destroy` hangs on the deployment group** — wait for any in-flight
  CodeDeploy deployment to finish first.
- **First release shows http-echo text instead of the app** — that's the
  bootstrap placeholder; `make release` replaces it.
- **Deployment stops with "timed out while waiting for a notification to
  continue"** — the ready gate's safety timeout: either the deploy script
  wasn't alive to call ContinueDeployment, or it deliberately refused because
  the green targets were unhealthy (that's the broken-release demo). The
  deployment stops and rolls back either way; release again to ship.
- **A new deployment is immediately stopped by "alarms have been activated"** —
  the deployment group blocks releases while either rollback-trigger alarm is
  in ALARM state (e.g. after a bad release went out). The documented escape,
  `--override-alarm-configuration`, needs codedeploy:UpdateDeploymentGroup,
  which this account denies - instead temporarily raise the alarm thresholds
  with `aws cloudwatch put-metric-alarm`, ship the fix, then restore them with
  `cd infra && terraform apply`.
- **`AccessDenied` on `dynamodb:CreateTable`** — some course accounts deny
  DynamoDB entirely, so this project doesn't use it: Terraform state locking
  uses the S3-native lockfile (`use_lockfile`, Terraform >= 1.10).
- **`AccessDenied` on `iam:CreateOpenIDConnectProvider`** — the GitHub-Actions
  resources are opt-in; leave `github_repo` unset and deploy with
  `make release` instead of from CI.
- **`AccessDenied` on `sns:CreateTopic`** — alarms don't need SNS to drive the
  auto-rollback (they're wired into CodeDeploy directly); leave `alarm_email`
  unset and the topic is skipped entirely.
- **`AccessDenied` on `codedeploy:TagResource`** — CodeDeploy resources can't
  opt out of provider-level default tags, so this project sets none (see
  `infra/main.tf`); the app and deployment group are created untagged.
- **`AccessDenied` on `codedeploy:ListTagsForResource`** — the Terraform
  provider syncs tags after every CodeDeploy create, so `make infra` creates
  the app + deployment group via `scripts/bootstrap-codedeploy.sh` instead.
  The equivalent Terraform is kept in `infra/codedeploy.tf` behind
  `codedeploy_in_terraform = true` — flip it (and `terraform import` the two
  resources) once the account grants the tag permissions.
- **Building on an ARM laptop (Apple Silicon)** — `scripts/deploy.sh` builds
  with `--platform linux/amd64` (Fargate's default architecture), using
  Docker's QEMU emulation. If you ever see `exec format error` in the ECS
  task logs, the image was built for the wrong architecture.
