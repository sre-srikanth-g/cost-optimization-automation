"""
classify_resources.py
AWS Cost Optimization — Step 2: Classification Engine

Reads raw metrics from S3, scores each resource, and assigns one of:
  - AUTO_DELETE   : Safe to remove immediately (snapshot taken first)
  - APPROVAL_REQUIRED : High-confidence candidate — needs human sign-off
  - REPORT_ONLY   : Production/critical — surfaced in report, never touched
  - KEEP          : Healthy utilization, no action needed

Triggered by: Step Functions (after collect_metrics completes)
Output: Writes classified_resources.json to S3
"""

import boto3
import json
import os
import logging
from datetime import datetime, timezone
from dataclasses import dataclass, asdict
from typing import Any

logger = logging.getLogger()
logger.setLevel(logging.INFO)

S3_BUCKET = os.environ["S3_RESULTS_BUCKET"]
AWS_REGION = os.environ.get("AWS_DEFAULT_REGION", "ca-central-1")

s3_client = boto3.client("s3", region_name=AWS_REGION)

# ── Action tiers ──────────────────────────────────────────────────────────────
AUTO_DELETE       = "AUTO_DELETE"
APPROVAL_REQUIRED = "APPROVAL_REQUIRED"
REPORT_ONLY       = "REPORT_ONLY"
KEEP              = "KEEP"

# Tags that protect a resource from any automated action
PROTECTED_TAGS = {"critical", "do-not-delete", "dnd", "protected", "prod-critical"}

# Environments that force REPORT_ONLY
PROD_ENVS = {"prod", "production", "prd"}


# ── Dataclass ─────────────────────────────────────────────────────────────────

@dataclass
class Classification:
    resource_type:  str
    resource_id:    str
    name:           str
    action:         str
    reason:         str
    estimated_savings: float
    confidence:     str          # HIGH / MEDIUM / LOW
    metadata:       dict


# ── Tag safety check ──────────────────────────────────────────────────────────

def is_protected(resource: dict) -> bool:
    tags = resource.get("tags", {})
    env  = (resource.get("environment") or tags.get("env") or "").lower()

    if env in PROD_ENVS:
        return True

    tag_values = {v.lower() for v in tags.values()}
    tag_keys   = {k.lower() for k in tags.keys()}
    return bool(PROTECTED_TAGS & tag_values) or bool(PROTECTED_TAGS & tag_keys)


# ── EC2 Classification ────────────────────────────────────────────────────────

def classify_ec2(resource: dict) -> Classification:
    rid      = resource["resource_id"]
    name     = resource.get("name") or rid
    state    = resource.get("state", "")
    cpu      = resource.get("cpu_avg_pct")
    net_mb   = resource.get("network_mb", 0)
    cost     = resource.get("monthly_cost", 0)
    env      = (resource.get("environment") or "").lower()

    if is_protected(resource):
        return Classification(
            resource_type="EC2", resource_id=rid, name=name,
            action=REPORT_ONLY,
            reason=f"Tagged as production/critical (env={env}). Manual review only.",
            estimated_savings=cost, confidence="N/A", metadata=resource,
        )

    # Stopped instance — costs nothing for compute but EBS still bills
    if state == "stopped":
        return Classification(
            resource_type="EC2", resource_id=rid, name=name,
            action=APPROVAL_REQUIRED,
            reason="Instance is in stopped state. Confirm safe to terminate.",
            estimated_savings=cost, confidence="MEDIUM", metadata=resource,
        )

    # No metrics — couldn't get CloudWatch data (very new or monitoring disabled)
    if cpu is None:
        return Classification(
            resource_type="EC2", resource_id=rid, name=name,
            action=REPORT_ONLY,
            reason="No CloudWatch metrics available. Check monitoring configuration.",
            estimated_savings=0, confidence="LOW", metadata=resource,
        )

    # Ghost instance: near-zero CPU AND zero network
    if cpu < 5.0 and net_mb < 1.0:
        return Classification(
            resource_type="EC2", resource_id=rid, name=name,
            action=APPROVAL_REQUIRED,
            reason=f"CPU avg {cpu:.1f}% and network {net_mb:.1f} MB over 30 days. Likely idle.",
            estimated_savings=cost, confidence="HIGH", metadata=resource,
        )

    # Low CPU — right-size candidate
    if cpu < 20.0:
        return Classification(
            resource_type="EC2", resource_id=rid, name=name,
            action=APPROVAL_REQUIRED,
            reason=f"CPU avg {cpu:.1f}% over 30 days. Evaluate right-sizing to smaller instance type.",
            estimated_savings=round(cost * 0.4, 2),   # est 40% savings from right-sizing
            confidence="MEDIUM", metadata=resource,
        )

    return Classification(
        resource_type="EC2", resource_id=rid, name=name,
        action=KEEP,
        reason=f"CPU avg {cpu:.1f}% — healthy utilization.",
        estimated_savings=0, confidence="HIGH", metadata=resource,
    )


# ── RDS Classification ────────────────────────────────────────────────────────

def classify_rds(resource: dict) -> Classification:
    rid      = resource["resource_id"]
    name     = resource.get("name") or rid
    cpu      = resource.get("cpu_avg_pct")
    conns    = resource.get("connections_avg")
    cost     = resource.get("monthly_cost", 0)
    multi_az = resource.get("multi_az", False)

    if is_protected(resource):
        return Classification(
            resource_type="RDS", resource_id=rid, name=name,
            action=REPORT_ONLY,
            reason="Tagged as production/critical. Manual review only.",
            estimated_savings=cost, confidence="N/A", metadata=resource,
        )

    if cpu is not None and cpu < 5.0 and (conns is None or conns < 1.0):
        return Classification(
            resource_type="RDS", resource_id=rid, name=name,
            action=APPROVAL_REQUIRED,
            reason=f"CPU avg {cpu:.1f}%, avg connections {conns:.1f}. Database appears idle.",
            estimated_savings=cost, confidence="HIGH", metadata=resource,
        )

    if cpu is not None and cpu < 20.0:
        return Classification(
            resource_type="RDS", resource_id=rid, name=name,
            action=APPROVAL_REQUIRED,
            reason=f"CPU avg {cpu:.1f}%. Consider smaller instance class or Aurora Serverless.",
            estimated_savings=round(cost * 0.35, 2),
            confidence="MEDIUM", metadata=resource,
        )

    return Classification(
        resource_type="RDS", resource_id=rid, name=name,
        action=KEEP,
        reason=f"CPU avg {cpu:.1f}% — healthy.",
        estimated_savings=0, confidence="HIGH", metadata=resource,
    )


# ── EBS Classification ────────────────────────────────────────────────────────

def classify_ebs(resource: dict) -> Classification:
    rid       = resource["resource_id"]
    name      = resource.get("name") or rid
    attached  = resource.get("attached", True)
    read_ops  = resource.get("read_ops_30d", 0)
    write_ops = resource.get("write_ops_30d", 0)
    cost      = resource.get("monthly_cost_est", 0)

    # Unattached — highest confidence auto-delete (snapshot first)
    if not attached:
        return Classification(
            resource_type="EBS", resource_id=rid, name=name,
            action=AUTO_DELETE,
            reason="Volume has no EC2 attachment. Snapshot will be taken before deletion.",
            estimated_savings=cost, confidence="HIGH", metadata=resource,
        )

    # Attached but zero I/O — possible stale data volume
    if attached and read_ops == 0 and write_ops == 0:
        return Classification(
            resource_type="EBS", resource_id=rid, name=name,
            action=APPROVAL_REQUIRED,
            reason="Volume attached but zero read/write ops in 30 days. May be unused data volume.",
            estimated_savings=cost, confidence="MEDIUM", metadata=resource,
        )

    return Classification(
        resource_type="EBS", resource_id=rid, name=name,
        action=KEEP,
        reason=f"Active I/O: {read_ops + write_ops:,} ops over 30 days.",
        estimated_savings=0, confidence="HIGH", metadata=resource,
    )


# ── EIP Classification ────────────────────────────────────────────────────────

def classify_eip(resource: dict) -> Classification:
    rid       = resource["resource_id"]
    associated = resource.get("associated", True)
    cost      = resource.get("monthly_cost_est", 3.65)

    if not associated:
        return Classification(
            resource_type="EIP", resource_id=rid, name=resource.get("public_ip", rid),
            action=AUTO_DELETE,
            reason="Elastic IP is not associated with any resource. AWS charges ~$3.65/mo.",
            estimated_savings=cost, confidence="HIGH", metadata=resource,
        )

    return Classification(
        resource_type="EIP", resource_id=rid, name=resource.get("public_ip", rid),
        action=KEEP, reason="EIP is associated.", estimated_savings=0,
        confidence="HIGH", metadata=resource,
    )


# ── Router ────────────────────────────────────────────────────────────────────

CLASSIFIERS = {
    "EC2": classify_ec2,
    "RDS": classify_rds,
    "EBS": classify_ebs,
    "EIP": classify_eip,
}

def classify_resource(resource: dict) -> Classification:
    rtype = resource.get("resource_type", "UNKNOWN")
    fn    = CLASSIFIERS.get(rtype)
    if fn:
        return fn(resource)
    return Classification(
        resource_type=rtype,
        resource_id=resource.get("resource_id", "unknown"),
        name=resource.get("name", "unknown"),
        action=REPORT_ONLY,
        reason=f"No classifier implemented for resource type: {rtype}",
        estimated_savings=0, confidence="N/A", metadata=resource,
    )


# ── Lambda Handler ─────────────────────────────────────────────────────────────

def lambda_handler(event: dict, context: Any) -> dict:
    run_date = event.get("run_date") or datetime.now(timezone.utc).strftime("%Y-%m-%d")
    s3_key   = event.get("s3_key") or f"reports/{run_date}/raw_metrics.json"

    logger.info(f"Loading metrics from s3://{S3_BUCKET}/{s3_key}")
    obj  = s3_client.get_object(Bucket=S3_BUCKET, Key=s3_key)
    data = json.loads(obj["Body"].read())

    resources = data["resources"]
    classified = [classify_resource(r) for r in resources]

    auto_delete  = [c for c in classified if c.action == AUTO_DELETE]
    approval     = [c for c in classified if c.action == APPROVAL_REQUIRED]
    report_only  = [c for c in classified if c.action == REPORT_ONLY]
    keep         = [c for c in classified if c.action == KEEP]

    total_savings = sum(c.estimated_savings for c in classified if c.action != KEEP)

    output = {
        "run_date":  run_date,
        "summary": {
            "total":              len(classified),
            "auto_delete":        len(auto_delete),
            "approval_required":  len(approval),
            "report_only":        len(report_only),
            "keep":               len(keep),
            "estimated_monthly_savings": round(total_savings, 2),
        },
        "auto_delete":       [asdict(c) for c in auto_delete],
        "approval_required": [asdict(c) for c in approval],
        "report_only":       [asdict(c) for c in report_only],
    }

    out_key = f"reports/{run_date}/classified_resources.json"
    s3_client.put_object(
        Bucket=S3_BUCKET,
        Key=out_key,
        Body=json.dumps(output, indent=2, default=str),
        ContentType="application/json",
    )

    logger.info(
        f"Classification complete: {len(auto_delete)} auto-delete, "
        f"{len(approval)} need approval, est. savings ${total_savings:.2f}/mo"
    )

    return {
        "status":     "success",
        "s3_key":     out_key,
        "run_date":   run_date,
        "summary":    output["summary"],
    }
