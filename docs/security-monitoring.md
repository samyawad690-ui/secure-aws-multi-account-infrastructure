# Security & Monitoring Layer

Owner: **Haitham Mohamed** · Branch: `feat/security-monitoring`
Files: `security.tf`, `monitoring.tf`, this document. The only change outside
these files is one variable-gated `access_logs` block in `compute.tf` (owner:
Moaaz), documented in §10 and §12.

Every toggle and its default value is listed in **§15 Default configuration**,
and the pre-apply checks are in **§16 Deployment checklist**.

This layer adds account-level auditing, secure log storage, alerting and an
optional threat-detection path to the existing network, compute and data
layers. It does **not** create a VPC, subnet, security group, load balancer,
EC2 instance, IAM user, or database, and it does not change any rule owned by
another member.

---

## 1. Security architecture overview

```mermaid
flowchart LR
  subgraph Internet
    user([Reviewer / demo client])
  end

  subgraph "AWS account 097908022344 (us-east-1)"
    subgraph "Network layer (Mohamed)"
      alb[ALB :80<br/>allowed_ingress_cidrs]
      app["Private EC2 (ASG)<br/>:8080, no public IP<br/>IMDSv2 required"]
      db[("RDS MySQL :3306<br/>private, TLS required")]
    end

    subgraph "Security layer (Haitham)"
      ct[CloudTrail<br/>multi-region, validated]
      logs[("S3 log bucket<br/>private, SSE-S3, versioned<br/>90+30-day lifecycle")]
      gd[GuardDuty<br/>optional, off]
      sh[Security Hub<br/>optional, off]
    end

    subgraph "Monitoring layer (Haitham)"
      sns[[SNS topic<br/>alerts]]
      alarms[5 CloudWatch alarms]
      eb[2 EventBridge rules]
      dash[CloudWatch dashboard]
    end

    user -->|HTTP 80| alb
    alb --> app
    app -->|3306 TLS| db
    ct -->|PutObject| logs
    alb -.->|access logs, optional| logs
    ct --> gd
    gd -.-> sh
    alarms --> sns
    eb --> sns
    alb -.metrics.-> alarms
    app -.metrics.-> alarms
    db -.metrics.-> alarms
    alarms -.-> dash
  end

  sns -->|email, optional| user
```

Traffic path is unchanged from the other layers: the ALB is the only public
entry point, app instances stay private, and the database is reachable only
from the app security group on 3306. This layer observes and audits that path;
it does not open a new one.

---

## 2. IAM roles and policies created

| Item | Created | Purpose |
|---|---|---|
| IAM users / access keys | **No** | Not needed. Nobody authenticates with static keys in this project. |
| EC2 instance profile | **No** | Deliberately left to the Compute layer decision (see below). |
| SNS topic policy | Yes | Lets only this account, CloudWatch alarms and EventBridge publish. |
| S3 bucket policy | Yes | Denies non-TLS requests; lets CloudTrail, the VPC Flow Logs delivery service and the ALB log delivery service write. CloudTrail and flow-log statements use both `aws:SourceAccount` and `aws:SourceArn` (trail ARN and logs-service wildcard ARN); the ALB statement uses `aws:SourceArn` only (load balancer ARN pattern), because AWS does not document `aws:SourceAccount` for that delivery principal. |
| CloudTrail → CloudWatch Logs role | **No** | The trail delivers to S3 only, so no role is required. |

**Least privilege for application workloads.** The app only serves HTTP on 8080
and talks to MySQL; it needs no AWS API permissions. `compute.tf` already
exposes `var.compute_instance_profile_name` (default `null`), and this layer
does not set it, so no instance profile is attached. That is intentional: an
instance profile alone would not give SSM access, because the private app
subnets have no path to the SSM endpoints (`enable_nat_gateway = false`,
`enable_interface_endpoints = false`).

**If the team later approves SSM:** create one role with the AWS managed
`AmazonSSMManagedInstanceCore` policy (nothing broader), pass its instance
profile name through `compute_instance_profile_name`, and turn on either
`enable_nat_gateway` or `enable_interface_endpoints` in `network.tf`. That is a
three-way change (Network + Compute + Security) and must be agreed first.

---

## 3. EC2 security controls

The Compute layer already implements the controls this layer would otherwise
add. They are listed here so the review is explicit:

| Control | Status | Where |
|---|---|---|
| No public IP | Implemented | `compute.tf` ASG in private app subnets |
| No SSH port 22, no key pair | Implemented | ALB→app SG rule allows only 8080; launch template has no `key_name` |
| IMDSv2 required | Implemented | `metadata_options { http_tokens = "required" }` |
| Root volume encrypted | Implemented | `ebs { encrypted = true }` gp3 8 GiB |
| Inbound only from the ALB SG | Implemented | `aws_vpc_security_group_ingress_rule.app_from_alb` |
| Host-level logging to CloudWatch | **Not implemented** | Requires a CloudWatch agent and log ingestion cost; out of scope for now |

Recommendation (future, not code in this branch): add the CloudWatch agent and
ship `/var/log/messages` and the app's systemd journal to a log group with a
7-day retention if the demo needs host logs. That is a paid ingestion feature.

---

## 4. RDS security controls

Verified against `data.tf` (no changes made):

- `publicly_accessible = false` and both private DB subnets only.
- `vpc_security_group_ids = [aws_security_group.db.id]`; the DB SG allows 3306
  from the app SG only.
- `storage_encrypted = true` with the AWS managed key `aws/rds`.
- `require_secure_transport = 1` in the parameter group, so plaintext MySQL
  connections are refused.
- Automated backups on (`db_backup_retention_days`, default 1), `multi_az = false`.
- Password uses `password_wo` + an `ephemeral` variable, so it is not written to
  state or to a saved plan file. No password appears in outputs, docs or code.

One observation for Kareem/Samy: `var.db_username` is `sensitive` but not
`ephemeral`, so the username is stored in state. Usernames are not secrets in
the same way as passwords, but if the team wants the state to hold neither, the
variable can also be marked `ephemeral` (it is only consumed at create time).

Secrets Manager is **not** used (not approved: monthly secret cost plus per-API
calls). Credentials stay in the operator's environment (`TF_VAR_db_username`,
`TF_VAR_db_password`) as the Data layer documents.

---

## 5. CloudTrail configuration

| Setting | Value | Why |
|---|---|---|
| Trails | 1 (`secure-aws-trail`) | One account trail; no duplicates |
| Scope | Multi-region, includes global service events | An API call in any region is captured |
| Events | Management events only | Free. Data events (S3 objects, Lambda) are billed per event and unnecessary here |
| Log file validation | Enabled | Digest files make tampering detectable |
| Delivery | S3 bucket `secure-aws-logs-<account-id>`, prefix `cloudtrail/` | Durable, cheap, queryable |
| Encryption | SSE-S3 (`AES256`) | No KMS key cost (~1 USD/month); KMS is a documented future improvement. No S3 Bucket Key is configured because bucket keys only apply to SSE-KMS, not SSE-S3 |
| Retention | Lifecycle expiry after `cloudtrail_log_retention_days` (default 90) plus 30 days for non-current versions | About 120 days of data; bounds storage without pretending to be an exact 90-day guarantee |
| CloudWatch Logs delivery | **Not enabled** | Ingestion is billed; alerts are done with free EventBridge rules instead |
| Insights | **Not enabled** | Paid per analysed event |

The bucket is private (public access block on all four flags), versioned,
TLS-only by bucket policy, and its policy restricts writes to this account and
this trail ARN.

`enable_cloudtrail = true` by default: management events and one trail are free.
Setting it to `false` removes only the trail; the bucket stays, because VPC Flow
Logs (when approved) also deliver there.

`aws_cloudtrail.main` is created by Terraform, so it cannot see trails that
already exist in the account. If another trail already records the same
management events (for example one created by the account baseline or by hand),
the account ends up with two trails: the first is free, the extra one can be
billed, and both write duplicate objects to S3. This is checked before every
apply — see §16, item 1.

---

## 6. GuardDuty configuration (optional, off by default)

`enable_guardduty = false`.

When enabled: one detector, `SIX_HOURS` finding publishing, analysing VPC Flow
Logs, DNS logs and CloudTrail management events. It detects things like
cryptocurrency mining, port scanning, credential use from unusual locations and
communication with known malicious hosts.

- **Why not on by default:** the 30-day trial ends and billing starts
  (usage-based on analysed volume; roughly a few USD/month for an account this
  small, but it is still a new recurring cost the Team Lead has not approved).
- **What it creates:** one detector resource, no agents, no network changes.
- **How to demo it:** enable it, use the GuardDuty sample findings generator
  (Console → Settings → Generate sample findings), then show the findings list
  and, if Security Hub is also on, the aggregated finding there.
- **To stop the cost:** set the variable back to `false` and apply, or destroy
  the detector.

---

## 7. Security Hub configuration (optional, off by default)

`enable_security_hub = false`.

When enabled: `aws_securityhub_account` with `enable_default_standards = false`.
No standard (CIS, AWS Foundational, PCI) is subscribed, so the paid
per-check/per-finding volume stays minimal; the account is ready to aggregate
GuardDuty findings.

- **Why not on by default:** after the 30-day trial it is billed per ingested
  finding and per check. Subscribing standards multiplies that.
- **What it creates:** the Security Hub account resource only.
- **How to demo it:** enable it, show the Findings page with GuardDuty findings,
  and show that no standards are subscribed (cost control).
- **To stop the cost:** set the variable back to `false` and apply.

---

## 8. AWS Config and AWS WAF decisions

### AWS Config — not implemented

Excluded on purpose. It would require a configuration recorder, a delivery
channel to S3, an IAM role and at least one rule; every recorded configuration
item and every rule evaluation is billed. The project already demonstrates
governance through least-privilege IAM, CloudTrail, budgets (Governance layer)
and this monitoring set. Adding Config would raise recurring cost without
adding a capability the demo needs. If the instructor explicitly asks for it, it
should be a separate, time-boxed change with a cost note.

### AWS WAF — not implemented

Excluded on purpose:

- A Web ACL costs about 5 USD/month plus ~1 USD per rule plus request charges.
- The ALB is already restricted by `allowed_ingress_cidrs` (approved test IPs
  only), and the app has no login form, upload or admin panel to protect.
- Associating a Web ACL with `aws_lb.app` changes the public entry path and
  needs Moaaz's and the Team Lead's approval.

If WAF is requested later, the smallest sensible Web ACL is: AWS managed
`AWSManagedRulesCommonRuleSet`, rate-based rule on the ALB, logging to the same
log bucket, and a documented teardown step.

### CloudFront — not implemented (design only)

CloudFront in front of the ALB would give a global edge, TLS termination and
WAF attachment, but it requires an ACM certificate in `us-east-1`, restricting
the ALB SG to CloudFront origin IPs, and it changes the architecture the other
layers already built. Recorded as a future improvement, not implemented.

---

## 9. CloudWatch monitoring and alarms

Five alarms, each mapped to a failure mode:

| Alarm | Metric | Threshold | Periods |
|---|---|---|---|
| `secure-aws-alb-unhealthy-hosts` | ALB `UnhealthyHostCount` (max) | ≥ 1 | 2 × 60 s |
| `secure-aws-alb-target-5xx` | ALB `HTTPCode_Target_5XX_Count` (sum) | ≥ 5 | 1 × 300 s |
| `secure-aws-app-cpu-high` | EC2 `CPUUtilization` (avg, ASG dimension) | > 80 % | 2 × 300 s |
| `secure-aws-db-cpu-high` | RDS `CPUUtilization` (avg) | > 80 % | 2 × 300 s |
| `secure-aws-db-storage-low` | RDS `FreeStorageSpace` (min) | < 2 GiB | 1 × 300 s |

All alarms publish to `secure-aws-alerts` and send an OK notification when they
recover. `treat_missing_data = "notBreaching"` avoids false alarms while the
stack is not running. Thresholds are variables, so the demo can lower them
temporarily (for example `-var asg_cpu_alarm_threshold=1`) to show a firing
alarm, then raise them back.

**Email delivery needs manual confirmation.** The SNS email subscription is
created only when `alarm_email` is set, but AWS sends a *Subscription
Confirmation* email that someone must open and confirm. Until that happens the
subscription stays `PendingConfirmation` and no alarm or EventBridge message
reaches the inbox — the topic, alarms and rules all look healthy in the console
while notifications are silently dropped. Setting `alarm_email` alone is not
enough; check CloudWatch → SNS → Subscriptions for `Confirmed` before
demonstrating email alerts. A subscription that stays unconfirmed for three days
is deleted by AWS, and re-running `terraform apply` recreates it and sends a new
confirmation email.

Deliberately **not** created: detailed (1-minute) EC2 monitoring, Performance
Insights, Enhanced Monitoring, per-instance alarms, SLO/composite alarms.

The dashboard `secure-aws-overview` has four widgets: ALB requests + target 5xx,
ALB latency + unhealthy hosts, ASG CPU, and RDS CPU/connections/free storage.
It is free (first three dashboards) and is the main visual for the demo.

---

## 10. Log retention configuration

| Log | Destination | Retention |
|---|---|---|
| CloudTrail management events | S3 `secure-aws-logs-<account-id>/cloudtrail/` | `cloudtrail_log_retention_days` (default **90**) for current versions, then 30 more days as non-current versions — data can remain for about **120 days** |
| ALB access logs (optional) | Same bucket at `alb/AWSLogs/<account-id>/` | Same lifecycle rule, when `enable_alb_access_logs` is on |
| VPC Flow Logs (optional, Network layer) | Same bucket at `AWSLogs/<account-id>/` | Same lifecycle rule, when `enable_flow_logs` is approved |
| CloudWatch Logs | None created | No log group is created by this layer, so no ingestion charge |

**Effective retention is about 120 days, not exactly 90.** The bucket is
versioned, so expiring a current object only adds a delete marker; the data
itself becomes a non-current version and is removed 30 days later by
`noncurrent_version_expiration`. Total time before the bytes disappear is
therefore `cloudtrail_log_retention_days + 30` (≈120 days by default). This is
also why nothing here should be described as a hard 90-day guarantee.

The lifecycle rule does **not** set `expired_object_delete_marker = true`, so
delete markers created by expiration are not removed automatically. They are
zero-byte markers, but they still count as objects in the bucket (and in the
teardown step) until something deletes them. If the team wants strict 90-day
retention and automatic delete-marker cleanup, the rule needs
`expiration { expired_object_delete_marker = true }` and an aligned non-current
expiry; that change is deliberately not made here.

**ALB access logs** are wired in `compute.tf` (owner: Moaaz) as a
`dynamic "access_logs"` block gated by `var.enable_alb_access_logs`, which is
declared in `security.tf` and **defaults to `false`**. They record, for every
request: client IP, request line, target, response status, backend and
processing time. Delivery to S3 is free; the objects share the bucket's
~120-day effective retention. Without them the project has no HTTP-level audit
trail — CloudTrail only records AWS API calls, not user requests. Turn them on
for the demo with
`terraform apply -var enable_alb_access_logs=true`; the flag only adds the
`access_logs` argument to the existing ALB, so no resource is created or
destroyed.

This block is the only change this branch makes outside its own files. It is
shared with Moaaz for review and **must not be applied before he approves it**;
the flag keeps the default plan unchanged until then.

**Why the flow-log statements do not name the VPC.** AWS documents
`aws:SourceArn` for flow-log delivery as the wildcard ARN of the logs service
(`arn:aws:logs:<region>:<account>:*`), not the VPC ARN: the S3 request is made
by `delivery.logs.amazonaws.com` and does not carry the flow-log resource ARN.
Using the VPC ARN would make the condition never match and delivery would fail
with `AccessDenied`. The VPC is scoped indirectly instead: `aws:SourceAccount`
fixes the account, the resource path fixes the `AWSLogs/<account-id>/` prefix,
and the only flow log in the project lives in `network.tf` in this account.
That is the tightest restriction the delivery mechanism supports.

Bucket settings that back the retention policy: versioning on, abort incomplete
multipart uploads after 7 days, SSE-S3, public access fully blocked.

---

## 11. Cost considerations

Default configuration (all optional services off):

| Resource | Pricing model | Estimated monthly cost |
|---|---|---|
| CloudTrail trail, management events | Free (one trail per account) | 0.00 USD |
| S3 log bucket | ~0.023 USD/GB, a few MB of logs | < 0.01 USD |
| S3 requests | pennies at demo volume | < 0.01 USD |
| ALB access logs (off by default) | Delivery free; S3 storage only | 0.00 USD off / < 0.01 USD on |
| 5 CloudWatch alarms | 0.10 USD per alarm-month after 10 free | 0.00–0.50 USD |
| CloudWatch dashboard | First 3 free | 0.00 USD |
| SNS email notifications | 1,000 email notifications free/month | 0.00 USD |
| EventBridge rules (2) | Free for AWS service events | 0.00 USD |
| **Total (default)** | | **≈ 0.00–0.50 USD/month** |

Optional, only with explicit approval:

| Service | Approximate cost | Teardown |
|---|---|---|
| GuardDuty | Trial 30 days, then usage-based (few USD/month at this scale) | set `enable_guardduty=false` |
| Security Hub | Trial 30 days, then per finding/check | set `enable_security_hub=false` |
| ALB access logs | S3 storage only (< 0.01 USD/month at demo volume) | set `enable_alb_access_logs=false` (default) |
| VPC Flow Logs (Network layer) | S3 storage per GB | set `enable_flow_logs=false` |
| AWS Config | per config item + rule evaluation | not implemented |
| AWS WAF | ~5 USD/Web ACL + ~1 USD/rule + requests | not implemented |

Everything here is managed by Terraform, but the log bucket needs an extra step
before `terraform destroy`; see below.

### Teardown of the log bucket

`aws_s3_bucket.logs` is versioned and holds CloudTrail objects (plus ALB access
logs and VPC Flow Logs when they were enabled). `force_destroy` is **not** set,
so `terraform destroy` cannot delete the bucket while it still contains objects,
and deleting only the current objects leaves every non-current version and
delete marker behind. A plain destroy therefore fails on the bucket, or leaves a
partially destroyed stack. **Do not add `force_destroy = true` without explicit
Team Lead approval**: it silently deletes the audit trail, including all object
versions and delete markers.

Safe order for a teardown (Team Lead only, after the demo). Steps 1–3 stop every
writer and drain in-flight deliveries before anything is deleted, so nothing can
deliver a new object after the bucket has been emptied. Every `apply`/`destroy`
below needs the same `TF_VAR_db_username` / `TF_VAR_db_password` used for the
normal plan.

1. **Disable the optional log sources and apply.** If ALB access logs or VPC
   Flow Logs were enabled, set them back to `false` and apply, so no new objects
   are written:
   ```bash
   terraform apply -var enable_alb_access_logs=false -var enable_flow_logs=false
   ```
2. **Remove the trail and apply.** This deletes `aws_cloudtrail.main` while
   keeping the bucket, so CloudTrail stops delivering. All three flags are
   repeated here so a local tfvars file cannot silently re-enable a log source:
   ```bash
   terraform apply \
     -var enable_alb_access_logs=false \
     -var enable_flow_logs=false \
     -var enable_cloudtrail=false
   ```
3. **Wait for in-flight deliveries and confirm no writer is left.** CloudTrail
   batches and delivers roughly every 5 minutes, but a few delayed batches can
   trail behind, so wait **at least 30 minutes** after step 2. Record the newest
   object and the total count first:
   ```bash
   BUCKET="secure-aws-logs-<account-id>"

   # Newest object and total object count, right now
   aws s3 ls "s3://$BUCKET" --recursive | sort | tail -n 1
   aws s3 ls "s3://$BUCKET" --recursive | wc -l
   ```
   Then repeat those two commands **every 10 minutes** (at 10, 20 and 30
   minutes). Every reading must be identical to the first one: no new key, no
   higher count, same newest `LastModified`. Only empty the bucket once at least
   three consecutive checks are unchanged and the 30 minutes have passed. Also
   confirm the writers are gone:
   - `aws cloudtrail describe-trails --region us-east-1` no longer lists
     `secure-aws-trail`;
   - the ALB attribute is off:
     `aws elbv2 describe-load-balancer-attributes --load-balancer-arn <alb-arn> --query "Attributes[?Key=='access_logs.s3.enabled']"`
     returns `enabled: false`;
   - `aws ec2 describe-flow-logs --filter Name=resource-id,Values=<vpc-id>`
     returns nothing.
   If the newest `LastModified` or the count grows, a writer is still active:
   stop it and repeat this step before emptying.
4. **Empty the bucket including all versions and delete markers:**
   - Console: S3 → bucket → **Empty** → confirm permanent deletion. The console
     removes current objects, non-current versions and delete markers.
   - CLI: the block below is **Bash** (Linux, macOS, WSL or Git Bash). It is not
     PowerShell; on Windows either run it in Git Bash/WSL or use the console
     action above.
     ```bash
     BUCKET="secure-aws-logs-<account-id>"

     # Current objects
     aws s3 rm "s3://$BUCKET" --recursive

     # Every non-current version
     aws s3api list-object-versions --bucket "$BUCKET" \
       --query 'Versions[].[Key,VersionId]' --output text |
     while read -r key version; do
       aws s3api delete-object --bucket "$BUCKET" \
         --key "$key" --version-id "$version"
     done

     # Every delete marker
     aws s3api list-object-versions --bucket "$BUCKET" \
       --query 'DeleteMarkers[].[Key,VersionId]' --output text |
     while read -r key version; do
       aws s3api delete-object --bucket "$BUCKET" \
         --key "$key" --version-id "$version"
     done
     ```
5. **Verify the bucket is completely empty** (Bash):
   ```bash
   aws s3api list-object-versions --bucket "$BUCKET" --max-items 1
   ```
   The output must contain no `Versions` and no `DeleteMarkers`.
6. **Run `terraform destroy`** to remove the remaining resources (bucket, its
   policy and everything else in the stack).

The lifecycle rule (90-day expiration plus 30 days for non-current versions, so
about 120 days in total, with delete markers left in place) only bounds storage
growth; it does not make the bucket deletable on demand, so waiting for it is not
a teardown procedure.

If the Team Lead later approves `force_destroy = true` on `aws_s3_bucket.logs`,
Terraform will empty all versions and delete markers automatically at destroy.
That is faster but removes the audit trail without a separate confirmation,
which is why it stays off by default.

---

## 12. Dependencies on Network, Compute and Data layers

| This layer uses | From | How |
|---|---|---|
| `local.name_prefix` (`secure-aws`) | `network.tf` | Naming for every resource |
| `data.aws_region.current` | `network.tf` | Trail/dashboard region, bucket policy |
| `local.app_port` (8080) | `network.tf` | Alarm description only |
| `aws_lb.app`, `aws_lb_target_group.app` | `compute.tf` | ALB alarm dimensions, dashboard |
| `aws_autoscaling_group.app` | `compute.tf` | ASG CPU alarm dimension, dashboard |
| `aws_db_instance.main` | `data.tf` | RDS alarm dimensions, dashboard |
| `aws_vpc.main`, `aws_security_group.*` | `network.tf` | Read-only context; not modified |
| `aws_s3_bucket.logs` (this layer) | `security.tf` | `compute.tf` sends ALB access logs to it when `var.enable_alb_access_logs=true` (default `false`) and `depends_on` the bucket policy |

Dependency direction is one way: Network → Compute/Data → Security/Monitoring.
No resource in this layer is required by the other layers, except the log
bucket, which the optional VPC Flow Logs, the ALB access logs and any future
S3 access logging share.

**Outputs published by this layer** (declared in `security.tf` to keep the
branch self-contained; move them to `outputs.tf` if the team prefers):

- `logs_bucket_arn` / `logs_bucket_name`
- `cloudtrail_trail_arn`
- `alerts_topic_arn`

**Integration item for the Team Lead (Samy):** to turn on VPC Flow Logs,
`network.tf` needs `var.flow_logs_bucket_arn`. The value is now available as an
output, so no shared file has to change:

```bash
terraform apply -var enable_flow_logs=true \
  -var "flow_logs_bucket_arn=$(terraform output -raw logs_bucket_arn)"
```

or put the same two lines in a local (git-ignored) tfvars file. The bucket
policy already allows `delivery.logs.amazonaws.com` to write under
`AWSLogs/<account-id>/`, so no further security change is needed. Flow logs stay
off by default because they are billed per GB.

---

## 13. Demonstrating the controls in the AWS Console

1. **CloudTrail** — CloudTrail → Trails → `secure-aws-trail`: status *Logging*,
   multi-region *Yes*, log file validation *Yes*. Event history shows the
   Terraform apply calls.
2. **Log bucket** — S3 → `secure-aws-logs-<account-id>`: *Block all public
   access* on, default encryption SSE-S3, versioning enabled, lifecycle rule
   expiring current objects after 90 days and their non-current versions 30 days
   later (≈120 days effective), objects under `cloudtrail/AWSLogs/...`.
3. **ALB access logs** — first apply with `-var enable_alb_access_logs=true`
   (the default plan keeps them off), then open the bucket under
   `alb/AWSLogs/<account-id>/elasticloadbalancing/` after browsing the ALB: one
   gzipped file per ALB node, with client IP, request line, status code and
   target. Useful to show *who* called the app, which CloudTrail cannot answer.
4. **Bucket policy** — Permissions → Bucket policy: show the TLS deny and the
   three service statements (CloudTrail, ALB log delivery, VPC Flow Logs). The
   CloudTrail statements use both `aws:SourceAccount` and `aws:SourceArn`
   (the trail ARN); the flow-log statements use both (`aws:SourceAccount` plus
   the logs-service wildcard ARN); the ALB statement uses only `aws:SourceArn`
   (the load balancer ARN pattern) and no ACL condition.
5. **Alarms** — CloudWatch → Alarms: five alarms in *OK*. Lower
   `asg_cpu_alarm_threshold` to 1, apply, confirm the alarm and the email, then
   restore the default. For the email, first confirm the SNS subscription
   (CloudWatch → SNS → Subscriptions → `Confirmed`); without that click nothing
   arrives.
6. **Dashboard** — CloudWatch → Dashboards → `secure-aws-overview`: request
   count, latency, CPU and database widgets with live data after browsing the ALB.
7. **Root-usage detection** — sign in as root (or use an EventBridge test
   event): the SNS topic receives the root sign-in event and the email arrives.
8. **Trail-tampering detection** — stop the trail in the console; the
   `cloudtrail-config-change` rule publishes to SNS. Start it again.
9. **GuardDuty (if approved)** — enable the variable, apply, generate sample
   findings, show them in GuardDuty and (optionally) Security Hub, then disable.
10. **Private database** — RDS → `secure-aws-mysql`: *Publicly accessible: No*,
    encryption enabled, and the DB SG shows 3306 from the app SG only.
11. **No SSH** — EC2 → Security groups: the app SG has no port 22 rule; the
    launch template shows IMDSv2 required and no key pair.

---

## 14. Intentionally disabled, and why

| Feature | State | Reason |
|---|---|---|
| GuardDuty | off (`enable_guardduty=false`) | Recurring cost after trial; not approved |
| Security Hub | off (`enable_security_hub=false`) | Recurring cost after trial; no standards subscribed |
| AWS Config | not implemented | Per-item and per-rule charges; governance already covered |
| AWS WAF | not implemented | ~5 USD/month + rules; ALB ingress already IP-restricted |
| CloudFront | not implemented (design) | Changes architecture; needs ACM and SG changes |
| ALB access logs | off (`enable_alb_access_logs=false`) | Free delivery, but S3 writes/storage; enabled only for the demo |
| CloudTrail data events | off | Billed per event; not needed for the demo |
| CloudTrail → CloudWatch Logs | off | Ingestion billed; EventBridge covers the alerting need |
| CloudTrail Insights | off | Paid per analysed event |
| KMS customer managed key for logs | off | ~1 USD/month; SSE-S3 is sufficient here |
| Detailed EC2 monitoring | off | 10× the metric cost; 5-minute metrics are enough |
| Performance Insights / Enhanced Monitoring | off | Paid; the Data layer already keeps them off |
| Host-level CloudWatch agent logs | off | Ingestion cost; listed as a future improvement |
| Secrets Manager | off | Not approved; `password_wo` + ephemeral variable covers it |
| IAM users / access keys | none | Static credentials are not needed |
| SSM instance profile | none | No network path to SSM; needs a three-layer decision |

---

## 15. Default configuration

Everything the layer can create, and what happens when the variables are left
alone. This is the configuration used for the plan results in this document.

| Component | Variable | Default | Billing note |
|---|---|---|---|
| CloudTrail trail, management events, multi-region | `enable_cloudtrail` | **on** | First trail per account free |
| S3 log bucket + policy + versioning + lifecycle | always created | **on** | Pennies at demo volume |
| CloudWatch alarms (5) | `enable_alarms` | **on** | 0.10 USD/alarm-month beyond 10 free |
| EventBridge detection rules (2) | `enable_detection_rules` | **on** | Free for AWS service events |
| CloudWatch dashboard | `enable_dashboard` | **on** | First 3 dashboards free |
| SNS topic | always created | **on** | Free for the demo volume |
| SNS email subscription | `alarm_email` | `null` (no subscription) | Free; manual confirmation required |
| GuardDuty | `enable_guardduty` | **off** | Trial, then usage-based |
| Security Hub | `enable_security_hub` | **off** | Trial, then per finding/check |
| ALB access logs (`compute.tf`) | `enable_alb_access_logs` | **off** | S3 storage only |
| VPC Flow Logs (`network.tf`) | `enable_flow_logs` | **off** | S3 storage per GB |
| Log retention | `cloudtrail_log_retention_days` | **90** | About 120 days effective, because of versioning |
| Terraform / AWS provider | — | `>= 1.11` / `~> 6.0` | — |

So a plain `terraform plan`/`apply` with no `-var` flags turns on the audit
trail, the log bucket, five alarms, two detection rules and the dashboard, and
leaves every paid or semi-paid service (GuardDuty, Security Hub, VPC Flow Logs,
ALB access logs) off.

---

## 16. Deployment checklist

Run through this before the Team Lead applies the stack.

- [ ] **No duplicate CloudTrail trail.** Check whether another trail in the
      account already records the same management events:
      `aws cloudtrail describe-trails --region us-east-1 --include-shadow-trails`
      and `aws cloudtrail get-trail-status --name <existing-trail>`.
      If one already does, do not add a second: the first trail is free, an
      additional trail recording the same events can be billed, and both write
      duplicate objects. Skipping creation is supported by setting
      `enable_cloudtrail = false` for this stack; the log bucket and the rest of
      the layer are unaffected. Reusing an existing trail with this layer's S3
      bucket is **not** implemented in the code.
- [ ] The S3 bucket name (`<name_prefix>-logs-<account-id>`) is still free and
      the bucket does not already contain data from another owner.
- [ ] `TF_VAR_db_username` / `TF_VAR_db_password` are exported for the plan
      (Data layer requirement); no tfvars, plan or state file is committed.
- [ ] `terraform fmt -recursive`, `terraform init`, `terraform validate`, then
      `terraform plan` — review that the resource count matches §Testing
      performed and that no shared file changed unexpectedly.
- [ ] If email alerts are part of the demo: `alarm_email` is set **and** the SNS
      subscription shows `Confirmed` before the demo.
- [ ] If ALB access logs are part of the demo: `enable_alb_access_logs=true`
      (Compute change reviewed by Moaaz first).
- [ ] If VPC Flow Logs are approved: `enable_flow_logs=true` plus
      `-var "flow_logs_bucket_arn=$(terraform output -raw logs_bucket_arn)"`.
- [ ] After apply: trail is *Logging*, log-file validation on, bucket private
      with SSE-S3, five alarms in *OK*, dashboard renders.
- [ ] `terraform apply` / `destroy` is executed by the Team Lead only.

---

## Testing performed

```bash
terraform fmt -recursive      # clean, no files rewritten
terraform init                # backend and provider already initialised
terraform validate            # Success! The configuration is valid.
terraform plan                # 110 to add, 0 to change, 0 to destroy
```

Optional path (`-var enable_guardduty=true -var enable_security_hub=true
-var alarm_email=team@example.com`): 113 to add, 0 to change, 0 to destroy.
Enabling `enable_alb_access_logs=true` changes only the ALB's `access_logs`
argument and adds no resources, so the count stays 110.

No `terraform apply` or `terraform destroy` was run. No credentials, state
files, plan files or tfvars files are committed.

Terraform `>= 1.11` (used: 1.15.9), AWS provider `~> 6.0` (locked: 6.71.0).
