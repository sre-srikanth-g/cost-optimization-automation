# Cloud Cost Optimization Automation

Automated cost governance for **AWS** and **Azure** — replacing manual monthly reviews with a continuous, policy-driven pipeline that collects utilization metrics, classifies resources, routes approvals, and executes actions safely.

---

## Problem Statement

Manual monthly reviews of cloud resource utilization are:
- Time-consuming and inconsistent
- Prone to missed orphaned resources
- Reactive rather than proactive
- Not scalable as infrastructure grows

This framework automates the full lifecycle: **collect → analyze → classify → approve → act → report**.

---

## Architecture Overview

```
┌─────────────────────────────────────────────────────────────────┐
│                    COST OPTIMIZATION PIPELINE                   │
│                                                                 │
│  ┌──────────┐    ┌──────────┐    ┌──────────┐    ┌──────────┐  │
│  │ COLLECT  │───▶│ ANALYZE  │───▶│ CLASSIFY │───▶│ APPROVE  │  │
│  │          │    │          │    │          │    │          │  │
│  │ Metrics  │    │ Scoring  │    │ Keep /   │    │ Teams /  │  │
│  │ Cost API │    │ Engine   │    │ Resize / │    │ Email    │  │
│  │ Activity │    │          │    │ Remove   │    │ Gate     │  │
│  └──────────┘    └──────────┘    └──────────┘    └────┬─────┘  │
│                                                        │        │
│  ┌──────────┐    ┌──────────┐                    ┌────▼─────┐  │
│  │  REPORT  │◀───│   LOG    │◀───────────────────│ EXECUTE  │  │
│  │          │    │          │                    │          │  │
│  │ Dashboard│    │ Audit    │                    │ Safe     │  │
│  │ Email    │    │ Trail    │                    │ Actions  │  │
│  └──────────┘    └──────────┘                    └──────────┘  │
└─────────────────────────────────────────────────────────────────┘
```

---

## Decision Thresholds

| Metric | Threshold | Action |
|---|---|---|
| CPU avg < 5% for 30 days | + No activity in Activity Log | **DELETE candidate** |
| CPU avg 5–20% for 30 days | Consistent pattern | **RIGHT-SIZE candidate** |
| Network In+Out = 0 for 30 days | Any resource type | **ORPHAN flag** |
| Unattached disk / EBS volume | Any age | **AUTO-DELETE (with snapshot)** |
| Unassociated Public IP / EIP | Any age | **AUTO-RELEASE** |
| Last login > 90 days (IAM/Entra) | Identity resource | **DISABLE candidate** |
| Snapshot age > 90 days | No associated resource | **AUTO-DELETE** |

---

## Repository Structure

```
cost-optimization-automation/
├── README.md
├── aws/
│   ├── lambda/
│   │   ├── collect_metrics.py        # CloudWatch + Cost Explorer collection
│   │   ├── classify_resources.py     # Scoring and classification engine
│   │   └── execute_actions.py        # Safe execution with rollback support
│   ├── stepfunctions/
│   │   └── approval_workflow.json    # Step Functions state machine
│   ├── policies/
│   │   └── iam_policy.json           # Least-privilege IAM policy
│   └── terraform/
│       └── main.tf                   # Lambda, Step Functions, SNS, EventBridge
├── azure/
│   ├── runbooks/
│   │   ├── Collect-ResourceMetrics.ps1   # Azure Monitor + Cost Management
│   │   ├── Classify-Resources.ps1        # Classification engine
│   │   └── Execute-Actions.ps1           # Safe execution runbook
│   ├── kql/
│   │   └── cost_optimization_queries.kql # Log Analytics queries
│   └── terraform/
│       └── main.tf                       # Automation Account, Logic App, schedule
└── docs/
    └── architecture.md               # Detailed design decisions
```

---

## Safety Model

**Three tiers of action:**

| Tier | Examples | Gate |
|---|---|---|
| **Auto-execute** | Unattached disks, orphaned IPs, old snapshots | None — runs immediately (snapshot taken first) |
| **Approval required** | VM deallocation, right-sizing | 48hr email/Teams approval window |
| **Report only** | Production resources, tagged `critical` | Never touched — surfaced in report only |

**All executions:**
- Are preceded by a snapshot/backup where applicable
- Write to an audit log before and after
- Can be rolled back via a separate runbook/Lambda

---

## AWS Deployment

```bash
cd aws/terraform
terraform init
terraform plan -var="notification_email=your@email.com"
terraform apply
```

Schedule: EventBridge rule triggers on the **1st of every month at 08:00 UTC**.

## Azure Deployment

```bash
cd azure/terraform
terraform init
terraform plan -var="notification_email=your@email.com" \
               -var="resource_group_name=rg-cost-optimization"
terraform apply
```

Schedule: Azure Automation Schedule triggers on the **1st of every month at 08:00 UTC**.

---

## Output Report Sample

```
=== CLOUD COST OPTIMIZATION REPORT — 2024-12 ===

AWS SUMMARY
  Resources analyzed:     247
  DELETE candidates:       12  (est. savings: $1,840/mo)
  RIGHT-SIZE candidates:   28  (est. savings: $3,200/mo)
  ORPHANED resources:       7  (est. savings: $420/mo)
  Auto-executed:            7  (unattached EBS + EIPs)
  Pending approval:        33

AZURE SUMMARY
  Resources analyzed:     184
  Deallocate candidates:    9  (est. savings: £960/mo)
  Right-size candidates:   21  (est. savings: £2,100/mo)
  Orphaned resources:       4  (est. savings: £310/mo)
  Auto-executed:            4  (unattached managed disks)
  Pending approval:        26
```

---

## Author

**Srikanth Gandikota** — Senior SRE/DevOps Engineer  
[github.com/sre-srikanth-g](https://github.com/sre-srikanth-g)
