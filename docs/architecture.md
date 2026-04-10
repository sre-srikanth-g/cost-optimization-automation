# Architecture & Design Decisions

## Overview

This document explains the technical decisions behind the cost optimization automation framework, covering the pipeline design, safety model, and cloud-specific implementation choices.

---

## Pipeline Design

### Why Step Functions (AWS) and Automation Runbooks (Azure)?

The pipeline requires orchestration across multiple steps with failure handling, conditional logic, and a human-in-the-loop gate. Step Functions provides a durable state machine with built-in retry logic and the `waitForTaskToken` pattern — which lets the pipeline pause indefinitely (up to 48 hours) waiting for a human approval email response before proceeding to execution.

On Azure, Automation Runbooks are the native equivalent and integrate directly with Managed Identity authentication, eliminating the need to manage service principal secrets.

### Why separate Collect / Classify / Execute into three functions?

Each stage has distinct failure modes and resource requirements:

**Collect** — network-bound, hits many API endpoints, may run for several minutes on large subscriptions. Isolating it means a classification bug doesn't waste the collection work.

**Classify** — pure CPU computation on in-memory data. Fast and deterministic. Isolated so thresholds can be tuned and re-run on the same collected data without re-querying APIs.

**Execute** — has real side effects. Isolated so it can be tested in dry-run mode independently, and so a single failed execution doesn't block the audit log write.

---

## Safety Model

### Tier 1: AUTO_DELETE (no gate)

Applied only to resources that are definitionally orphaned with no ambiguity:
- **Unattached EBS volumes / Managed Disks** — no VM is using them. AWS charges regardless.
- **Unassociated Elastic IPs / Public IPs** — Azure/AWS both charge for idle IPs.

A **snapshot is always created first** before any deletion. The snapshot ID and the `aws ec2 run-instances --image-id` or `New-AzDisk from snapshot` rollback command are written to the audit log. This means deletions are recoverable even without human sign-off.

### Tier 2: APPROVAL_REQUIRED (48hr email gate)

Applied to resources where the data strongly suggests idleness but human judgment is needed:
- Stopped/deallocated VMs (could be intentional standby, DR node, or scheduled downtime)
- Low-CPU instances (could be batch jobs, lightweight agents, or seasonal workloads)
- Attached disks with zero I/O (could be audit log volumes or cold storage)

The Step Functions `waitForTaskToken` pattern sends an email with a tokenized approve/reject link. The pipeline is paused in a durable state — if the Lambda is recycled or the account is restarted, the wait continues because the token is held by Step Functions, not in memory.

### Tier 3: REPORT_ONLY (never touched)

Resources tagged with `Environment=prod`, `Environment=production`, or any protected tag value (`critical`, `do-not-delete`, etc.) are surfaced in the report but never passed to the execution stage. The tag check runs before all other logic.

### Why not auto-execute everything?

The cost of a false positive deletion in production outweighs the operational savings. A deleted database or terminated load balancer during business hours is an incident. The approval gate exists for the same reason change management processes exist in regulated environments — a human being takes accountability for the action.

---

## AWS-Specific Decisions

### CloudWatch vs. Cost Explorer for utilization

CloudWatch Metrics gives granular, per-instance CPU/network data at the 1-day resolution needed for 30-day trend analysis. Cost Explorer gives spend attribution but its resource-level tag filtering is imprecise for resources without consistent tags. The pipeline uses CloudWatch as the primary signal and Cost Explorer as supplementary context.

### Why Python + boto3 for Lambda?

The AWS SDK for Python (boto3) is the most mature and well-documented SDK for CloudWatch, Cost Explorer, EC2, and RDS APIs. The type hints and dataclass pattern in the classify Lambda make the classification logic easy to unit-test and extend.

### EventBridge cron expression

`cron(0 8 1 * ? *)` — 08:00 UTC on the 1st of every month. AWS EventBridge requires a `?` in either the day-of-month or day-of-week field. The `?` is in the day-of-week position here.

---

## Azure-Specific Decisions

### System-Assigned Managed Identity vs. Service Principal

Managed Identity eliminates secret rotation entirely. The identity lifecycle is tied to the Automation Account — when the account is deleted, so is the identity. No credentials stored in Key Vault, no rotation reminders, no expiry incidents.

### PowerShell vs. Python for Runbooks

Azure Automation's native support for PowerShell runbooks is more mature than Python runbooks, with better module management (Az module pre-installed) and more complete documentation. The Az.Monitor, Az.Compute, and Az.Storage modules cover all required API surface.

### Why not Logic Apps for the full pipeline?

Logic Apps would be a natural fit for the approval workflow on Azure, but the metric collection and classification logic requires code-level control over API pagination, error handling, and data transformation that is cumbersome to express in a Low Code/No Code tool. The pattern used here — Automation for compute, Logic Apps for approval — plays to each service's strengths.

---

## Thresholds and Tuning

All thresholds are environment variables / Terraform variables, not hardcoded:

| Variable | Default | Rationale |
|---|---|---|
| `LOOKBACK_DAYS` | 30 | One full billing cycle |
| `CPU_LOW_THRESHOLD` | 5.0% | Industry standard for "idle" classification |
| `CPU_MED_THRESHOLD` | 20.0% | Right-sizing sweet spot — halving instance size typically gives 40–50% savings at this utilization |
| `NET_ZERO_THRESHOLD` | 1.0 MB | Allows for heartbeat/monitoring traffic |

To change thresholds without redeploying code, update the Terraform variable and re-apply, or update the Automation Account variable directly in the portal.

---

## Extending the Framework

### Adding a new resource type (e.g., Load Balancers)

1. Add a `collect_alb()` function to `collect_metrics.py` using the `elbv2` boto3 client
2. Add a `classify_alb()` function to `classify_resources.py` with appropriate signal (e.g., `RequestCount` CloudWatch metric)
3. Add an `execute_alb()` action to `execute_actions.py`
4. Register in the `CLASSIFIERS` dict router

### Adding a new cloud (e.g., GCP)

Mirror the same three-stage pattern using:
- **Cloud Monitoring API** for metrics (equivalent to CloudWatch)
- **Cloud Billing API** for cost attribution
- **Cloud Functions** for compute
- **Cloud Workflows** for orchestration (equivalent to Step Functions)

### Multi-account / multi-subscription support

For AWS: deploy the Terraform into each account, or use a cross-account IAM role and run the pipeline from a central management account. Cost Explorer supports cross-account consolidated billing queries.

For Azure: assign the Managed Identity the Reader role at the Management Group level instead of the Subscription level.
