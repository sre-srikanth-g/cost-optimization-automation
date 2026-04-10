"""
execute_actions.py
AWS Cost Optimization — Step 3: Safe Execution

Executes approved actions with the following safety guarantees:
  1. Snapshot / backup taken BEFORE any deletion
  2. Every action written to audit log (S3 + CloudWatch)
  3. Dry-run mode available via environment variable
  4. Rollback instructions written alongside each action

Triggered by: Step Functions (after human approval via SNS callback token)
"""

import boto3
import json
import os
import logging
from datetime import datetime, timezone
from typing import Any

logger = logging.getLogger()
logger.setLevel(logging.INFO)

S3_BUCKET  = os.environ["S3_RESULTS_BUCKET"]
AWS_REGION = os.environ.get("AWS_DEFAULT_REGION", "ca-central-1")
DRY_RUN    = os.environ.get("DRY_RUN", "false").lower() == "true"
SNS_TOPIC  = os.environ.get("SNS_NOTIFICATION_TOPIC", "")

ec2_client = boto3.client("ec2",  region_name=AWS_REGION)
rds_client = boto3.client("rds",  region_name=AWS_REGION)
s3_client  = boto3.client("s3",   region_name=AWS_REGION)
sns_client = boto3.client("sns",  region_name=AWS_REGION)

audit_log: list[dict] = []


# ── Audit ─────────────────────────────────────────────────────────────────────

def audit(action: str, resource_id: str, resource_type: str,
          status: str, detail: str, rollback: str = "") -> None:
    entry = {
        "timestamp":     datetime.now(timezone.utc).isoformat(),
        "action":        action,
        "resource_id":   resource_id,
        "resource_type": resource_type,
        "status":        status,
        "detail":        detail,
        "rollback":      rollback,
        "dry_run":       DRY_RUN,
    }
    audit_log.append(entry)
    logger.info(json.dumps(entry))


# ── EC2 Actions ───────────────────────────────────────────────────────────────

def terminate_ec2(resource_id: str, name: str) -> dict:
    """Terminate an EC2 instance. Creates an AMI snapshot first."""
    try:
        # Step 1: Create AMI before termination
        ami_name = f"cost-opt-backup-{resource_id}-{datetime.now(timezone.utc).strftime('%Y%m%d%H%M')}"
        rollback_detail = ""

        if not DRY_RUN:
            ami_resp = ec2_client.create_image(
                InstanceId=resource_id,
                Name=ami_name,
                Description=f"Auto-backup before cost-optimization termination of {name or resource_id}",
                NoReboot=True,
            )
            ami_id = ami_resp["ImageId"]
            rollback_detail = f"Restore from AMI: aws ec2 run-instances --image-id {ami_id}"
            audit("CREATE_AMI", resource_id, "EC2", "SUCCESS",
                  f"AMI created: {ami_id}", rollback_detail)

            # Step 2: Terminate
            ec2_client.terminate_instances(InstanceIds=[resource_id])
        else:
            rollback_detail = "DRY_RUN — no AMI created"

        audit("TERMINATE", resource_id, "EC2", "SUCCESS" if not DRY_RUN else "DRY_RUN",
              f"Instance {name or resource_id} terminated.", rollback_detail)
        return {"resource_id": resource_id, "action": "TERMINATED", "dry_run": DRY_RUN}

    except Exception as e:
        audit("TERMINATE", resource_id, "EC2", "FAILED", str(e))
        logger.error(f"Failed to terminate {resource_id}: {e}")
        return {"resource_id": resource_id, "action": "FAILED", "error": str(e)}


def stop_ec2(resource_id: str, name: str) -> dict:
    """Stop (deallocate) an EC2 instance — safer than termination."""
    try:
        if not DRY_RUN:
            ec2_client.stop_instances(InstanceIds=[resource_id])

        rollback = f"aws ec2 start-instances --instance-ids {resource_id}"
        audit("STOP", resource_id, "EC2", "SUCCESS" if not DRY_RUN else "DRY_RUN",
              f"Instance {name or resource_id} stopped.", rollback)
        return {"resource_id": resource_id, "action": "STOPPED", "dry_run": DRY_RUN}

    except Exception as e:
        audit("STOP", resource_id, "EC2", "FAILED", str(e))
        return {"resource_id": resource_id, "action": "FAILED", "error": str(e)}


# ── EBS Actions ───────────────────────────────────────────────────────────────

def delete_ebs(resource_id: str) -> dict:
    """Delete an EBS volume. Creates a snapshot first."""
    try:
        snap_id = ""
        if not DRY_RUN:
            snap_resp = ec2_client.create_snapshot(
                VolumeId=resource_id,
                Description=f"cost-opt-backup before deletion {datetime.now(timezone.utc).date()}",
                TagSpecifications=[{
                    "ResourceType": "snapshot",
                    "Tags": [
                        {"Key": "CreatedBy",  "Value": "cost-optimization-automation"},
                        {"Key": "SourceVolume", "Value": resource_id},
                    ]
                }]
            )
            snap_id = snap_resp["SnapshotId"]
            audit("CREATE_SNAPSHOT", resource_id, "EBS", "SUCCESS", f"Snapshot: {snap_id}")

            ec2_client.delete_volume(VolumeId=resource_id)

        rollback = f"aws ec2 create-volume --snapshot-id {snap_id} --availability-zone <az>" if snap_id else "DRY_RUN"
        audit("DELETE", resource_id, "EBS", "SUCCESS" if not DRY_RUN else "DRY_RUN",
              f"Volume deleted (snapshot: {snap_id})", rollback)
        return {"resource_id": resource_id, "action": "DELETED", "snapshot": snap_id, "dry_run": DRY_RUN}

    except Exception as e:
        audit("DELETE", resource_id, "EBS", "FAILED", str(e))
        return {"resource_id": resource_id, "action": "FAILED", "error": str(e)}


# ── EIP Actions ───────────────────────────────────────────────────────────────

def release_eip(allocation_id: str) -> dict:
    """Release an unassociated Elastic IP."""
    try:
        if not DRY_RUN:
            ec2_client.release_address(AllocationId=allocation_id)

        audit("RELEASE", allocation_id, "EIP", "SUCCESS" if not DRY_RUN else "DRY_RUN",
              "Unassociated EIP released.",
              "Allocate a new EIP if needed: aws ec2 allocate-address --domain vpc")
        return {"resource_id": allocation_id, "action": "RELEASED", "dry_run": DRY_RUN}

    except Exception as e:
        audit("RELEASE", allocation_id, "EIP", "FAILED", str(e))
        return {"resource_id": allocation_id, "action": "FAILED", "error": str(e)}


# ── Dispatcher ────────────────────────────────────────────────────────────────

def execute_resource(classification: dict) -> dict:
    rtype  = classification["resource_type"]
    rid    = classification["resource_id"]
    name   = classification.get("name", rid)
    action = classification["action"]

    if action == "AUTO_DELETE":
        if rtype == "EBS":
            return delete_ebs(rid)
        if rtype == "EIP":
            return release_eip(rid)

    if action == "APPROVAL_REQUIRED":
        # Only reaches here if the Step Functions approval token was accepted
        if rtype == "EC2":
            # Default to STOP for approved EC2 (safer than terminate)
            return stop_ec2(rid, name)
        if rtype == "RDS":
            audit("SKIP", rid, "RDS", "INFO",
                  "RDS approval received but execute is manual — stopping RDS requires additional confirmation.")
            return {"resource_id": rid, "action": "MANUAL_REQUIRED"}

    logger.warning(f"No execution handler for {rtype}/{action}")
    return {"resource_id": rid, "action": "NO_OP"}


# ── Lambda Handler ─────────────────────────────────────────────────────────────

def lambda_handler(event: dict, context: Any) -> dict:
    run_date = event.get("run_date") or datetime.now(timezone.utc).strftime("%Y-%m-%d")

    # Step Functions passes the classified resources and approval decision
    approved_resources = event.get("approved_resources", [])
    auto_resources     = event.get("auto_resources", [])

    logger.info(
        f"Executing: {len(auto_resources)} auto-actions, "
        f"{len(approved_resources)} approved actions. DRY_RUN={DRY_RUN}"
    )

    results = []

    for resource in auto_resources + approved_resources:
        result = execute_resource(resource)
        results.append(result)

    # Write audit log
    audit_key = f"reports/{run_date}/audit_log.json"
    s3_client.put_object(
        Bucket=S3_BUCKET,
        Key=audit_key,
        Body=json.dumps(audit_log, indent=2, default=str),
        ContentType="application/json",
    )

    success_count = sum(1 for r in results if r.get("action") not in ("FAILED", "MANUAL_REQUIRED"))
    failed_count  = sum(1 for r in results if r.get("action") == "FAILED")

    # Notify on completion
    if SNS_TOPIC:
        summary_msg = (
            f"Cost Optimization Run Complete — {run_date}\n"
            f"Actions executed: {success_count}\n"
            f"Failed: {failed_count}\n"
            f"Dry run: {DRY_RUN}\n"
            f"Audit log: s3://{S3_BUCKET}/{audit_key}"
        )
        if not DRY_RUN:
            sns_client.publish(
                TopicArn=SNS_TOPIC,
                Subject=f"[Cost Optimization] Execution Complete — {run_date}",
                Message=summary_msg,
            )

    return {
        "status":          "success",
        "run_date":        run_date,
        "executed":        success_count,
        "failed":          failed_count,
        "dry_run":         DRY_RUN,
        "audit_log_s3":    audit_key,
        "results":         results,
    }
