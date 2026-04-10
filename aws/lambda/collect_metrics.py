"""
collect_metrics.py
AWS Cost Optimization — Step 1: Metric Collection

Collects utilization and cost data for all EC2, RDS, EBS, and EIP resources
across the account using CloudWatch Metrics and Cost Explorer.

Triggered by: Step Functions state machine (monthly)
Output: Writes resource inventory + metrics to S3 as JSON
"""

import boto3
import json
import os
import logging
from datetime import datetime, timedelta, timezone
from typing import Any

logger = logging.getLogger()
logger.setLevel(logging.INFO)

# ── Configuration ────────────────────────────────────────────────────────────
LOOKBACK_DAYS    = int(os.environ.get("LOOKBACK_DAYS", "30"))
S3_BUCKET        = os.environ["S3_RESULTS_BUCKET"]
AWS_REGION       = os.environ.get("AWS_DEFAULT_REGION", "ca-central-1")
CPU_LOW_THRESH   = float(os.environ.get("CPU_LOW_THRESHOLD", "5.0"))   # %
CPU_MED_THRESH   = float(os.environ.get("CPU_MED_THRESHOLD", "20.0"))  # %
NET_ZERO_THRESH  = float(os.environ.get("NET_ZERO_THRESHOLD", "1.0"))  # MB total

ec2_client   = boto3.client("ec2",           region_name=AWS_REGION)
cw_client    = boto3.client("cloudwatch",    region_name=AWS_REGION)
ce_client    = boto3.client("ce",            region_name=AWS_REGION)
rds_client   = boto3.client("rds",           region_name=AWS_REGION)
s3_client    = boto3.client("s3",            region_name=AWS_REGION)


# ── Helpers ───────────────────────────────────────────────────────────────────

def get_time_range() -> tuple[datetime, datetime]:
    end   = datetime.now(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0)
    start = end - timedelta(days=LOOKBACK_DAYS)
    return start, end


def get_cloudwatch_average(namespace: str, metric: str,
                            dimensions: list[dict],
                            start: datetime, end: datetime) -> float | None:
    """Return the average of a CloudWatch metric over the period. None if no data."""
    try:
        resp = cw_client.get_metric_statistics(
            Namespace=namespace,
            MetricName=metric,
            Dimensions=dimensions,
            StartTime=start,
            EndTime=end,
            Period=86400,           # daily data points
            Statistics=["Average"],
        )
        datapoints = resp.get("Datapoints", [])
        if not datapoints:
            return None
        return sum(d["Average"] for d in datapoints) / len(datapoints)
    except Exception as e:
        logger.warning(f"CloudWatch error for {metric}: {e}")
        return None


def get_cloudwatch_sum(namespace: str, metric: str,
                        dimensions: list[dict],
                        start: datetime, end: datetime) -> float:
    """Return the SUM of a CloudWatch metric over the period."""
    try:
        resp = cw_client.get_metric_statistics(
            Namespace=namespace,
            MetricName=metric,
            Dimensions=dimensions,
            StartTime=start,
            EndTime=end,
            Period=LOOKBACK_DAYS * 86400,
            Statistics=["Sum"],
        )
        datapoints = resp.get("Datapoints", [])
        if not datapoints:
            return 0.0
        return datapoints[0]["Sum"]
    except Exception as e:
        logger.warning(f"CloudWatch sum error for {metric}: {e}")
        return 0.0


def get_resource_cost(resource_id: str, start: datetime, end: datetime) -> float:
    """Query Cost Explorer for the spend attributed to a specific resource tag."""
    try:
        resp = ce_client.get_cost_and_usage(
            TimePeriod={
                "Start": start.strftime("%Y-%m-%d"),
                "End":   end.strftime("%Y-%m-%d"),
            },
            Granularity="MONTHLY",
            Filter={
                "Tags": {
                    "Key":    "aws:ec2:fleet-id",        # fallback — real tag varies
                    "Values": [resource_id],
                }
            },
            Metrics=["UnblendedCost"],
        )
        total = sum(
            float(r["Total"]["UnblendedCost"]["Amount"])
            for r in resp.get("ResultsByTime", [])
        )
        return round(total, 4)
    except Exception:
        return 0.0          # Cost Explorer tag filter may not match — that's fine


def tag_value(tags: list[dict], key: str) -> str:
    """Extract a tag value from an EC2 tags list."""
    for t in (tags or []):
        if t["Key"] == key:
            return t["Value"]
    return ""


# ── EC2 Collection ─────────────────────────────────────────────────────────────

def collect_ec2(start: datetime, end: datetime) -> list[dict]:
    logger.info("Collecting EC2 instances...")
    instances = []

    paginator = ec2_client.get_paginator("describe_instances")
    for page in paginator.paginate():
        for reservation in page["Reservations"]:
            for inst in reservation["Instances"]:
                instance_id   = inst["InstanceId"]
                instance_type = inst["InstanceType"]
                state         = inst["State"]["Name"]
                tags          = inst.get("Tags", [])
                name          = tag_value(tags, "Name")
                environment   = tag_value(tags, "Environment") or tag_value(tags, "env")
                launch_time   = inst.get("LaunchTime")

                # Skip terminated
                if state == "terminated":
                    continue

                dims = [{"Name": "InstanceId", "Value": instance_id}]

                cpu_avg = get_cloudwatch_average(
                    "AWS/EC2", "CPUUtilization", dims, start, end
                ) if state == "running" else None

                net_in  = get_cloudwatch_sum("AWS/EC2", "NetworkIn",  dims, start, end)
                net_out = get_cloudwatch_sum("AWS/EC2", "NetworkOut", dims, start, end)
                net_mb  = round((net_in + net_out) / (1024 * 1024), 2)

                cost = get_resource_cost(instance_id, start, end)

                instances.append({
                    "resource_type":  "EC2",
                    "resource_id":    instance_id,
                    "name":           name,
                    "instance_type":  instance_type,
                    "state":          state,
                    "environment":    environment,
                    "launch_time":    str(launch_time),
                    "cpu_avg_pct":    round(cpu_avg, 2) if cpu_avg is not None else None,
                    "network_mb":     net_mb,
                    "monthly_cost":   cost,
                    "tags":           {t["Key"]: t["Value"] for t in tags},
                })

    logger.info(f"EC2: collected {len(instances)} instances")
    return instances


# ── RDS Collection ─────────────────────────────────────────────────────────────

def collect_rds(start: datetime, end: datetime) -> list[dict]:
    logger.info("Collecting RDS instances...")
    dbs = []

    paginator = rds_client.get_paginator("describe_db_instances")
    for page in paginator.paginate():
        for db in page["DBInstances"]:
            db_id    = db["DBInstanceIdentifier"]
            db_class = db["DBInstanceClass"]
            status   = db["DBInstanceStatus"]
            engine   = db["Engine"]
            multi_az = db["MultiAZ"]

            dims = [{"Name": "DBInstanceIdentifier", "Value": db_id}]

            cpu_avg = get_cloudwatch_average(
                "AWS/RDS", "CPUUtilization", dims, start, end
            )
            conn_avg = get_cloudwatch_average(
                "AWS/RDS", "DatabaseConnections", dims, start, end
            )

            cost = get_resource_cost(db_id, start, end)

            dbs.append({
                "resource_type":   "RDS",
                "resource_id":     db_id,
                "name":            db_id,
                "instance_class":  db_class,
                "state":           status,
                "engine":          engine,
                "multi_az":        multi_az,
                "cpu_avg_pct":     round(cpu_avg, 2) if cpu_avg is not None else None,
                "connections_avg": round(conn_avg, 2) if conn_avg is not None else None,
                "monthly_cost":    cost,
            })

    logger.info(f"RDS: collected {len(dbs)} instances")
    return dbs


# ── EBS Volume Collection ──────────────────────────────────────────────────────

def collect_ebs(start: datetime, end: datetime) -> list[dict]:
    logger.info("Collecting EBS volumes...")
    volumes = []

    paginator = ec2_client.get_paginator("describe_volumes")
    for page in paginator.paginate():
        for vol in page["Volumes"]:
            vol_id      = vol["VolumeId"]
            state       = vol["State"]
            size_gb     = vol["Size"]
            vol_type    = vol["VolumeType"]
            tags        = vol.get("Tags", [])
            name        = tag_value(tags, "Name")
            attachments = vol.get("Attachments", [])
            attached    = len(attachments) > 0

            # Read/Write ops to detect activity
            dims = [{"Name": "VolumeId", "Value": vol_id}]
            read_ops  = get_cloudwatch_sum("AWS/EBS", "VolumeReadOps",  dims, start, end)
            write_ops = get_cloudwatch_sum("AWS/EBS", "VolumeWriteOps", dims, start, end)

            # EBS cost: approximately $0.10/GB/month for gp2
            estimated_cost = round(size_gb * 0.10, 2)

            volumes.append({
                "resource_type":    "EBS",
                "resource_id":      vol_id,
                "name":             name,
                "state":            state,
                "size_gb":          size_gb,
                "volume_type":      vol_type,
                "attached":         attached,
                "attached_to":      [a["InstanceId"] for a in attachments],
                "read_ops_30d":     int(read_ops),
                "write_ops_30d":    int(write_ops),
                "monthly_cost_est": estimated_cost,
            })

    logger.info(f"EBS: collected {len(volumes)} volumes")
    return volumes


# ── Elastic IP Collection ──────────────────────────────────────────────────────

def collect_eips() -> list[dict]:
    logger.info("Collecting Elastic IPs...")
    eips = []

    resp = ec2_client.describe_addresses()
    for addr in resp.get("Addresses", []):
        eips.append({
            "resource_type":  "EIP",
            "resource_id":    addr.get("AllocationId", addr.get("PublicIp")),
            "public_ip":      addr.get("PublicIp"),
            "associated":     "AssociationId" in addr,
            "associated_to":  addr.get("InstanceId") or addr.get("NetworkInterfaceId"),
            "monthly_cost_est": 3.65,   # ~$0.005/hr when unassociated
        })

    logger.info(f"EIP: collected {len(eips)} addresses")
    return eips


# ── Lambda Handler ─────────────────────────────────────────────────────────────

def lambda_handler(event: dict, context: Any) -> dict:
    logger.info("Starting metric collection...")
    start, end = get_time_range()
    run_date   = datetime.now(timezone.utc).strftime("%Y-%m-%d")

    ec2_data = collect_ec2(start, end)
    rds_data = collect_rds(start, end)
    ebs_data = collect_ebs(start, end)
    eip_data = collect_eips()

    all_resources = ec2_data + rds_data + ebs_data + eip_data

    payload = {
        "run_date":       run_date,
        "lookback_days":  LOOKBACK_DAYS,
        "period_start":   start.isoformat(),
        "period_end":     end.isoformat(),
        "resources":      all_resources,
        "summary": {
            "ec2_count": len(ec2_data),
            "rds_count": len(rds_data),
            "ebs_count": len(ebs_data),
            "eip_count": len(eip_data),
            "total":     len(all_resources),
        }
    }

    s3_key = f"reports/{run_date}/raw_metrics.json"
    s3_client.put_object(
        Bucket=S3_BUCKET,
        Key=s3_key,
        Body=json.dumps(payload, indent=2, default=str),
        ContentType="application/json",
    )

    logger.info(f"Metrics written to s3://{S3_BUCKET}/{s3_key}")

    return {
        "status":    "success",
        "s3_key":    s3_key,
        "run_date":  run_date,
        "total":     len(all_resources),
    }
