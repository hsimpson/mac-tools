#!/usr/bin/env bash
# ec2-instance-inventory.sh - List running EC2 instances with AMI details (default region)
set -euo pipefail

REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"

aws_cmd() {
  if [[ -n "$REGION" ]]; then
    aws --region "$REGION" "$@"
  else
    aws "$@"
  fi
}

usage() {
  cat <<'EOF'
Usage: ec2-instance-inventory.sh [OPTIONS]

List all running EC2 instances in the default (or configured) AWS region.

Options:
  -r, --region REGION   AWS region (overrides AWS_REGION / AWS_DEFAULT_REGION)
  -o, --output FORMAT   Output format: markdown (default) or csv
  -h, --help            Show this help

Columns:
  instanceID, name, instance-type, AMI-ID, AMI-name, os-release, platform-arch, ebs

  os-release is the installed system-release package version from SSM Inventory,
  so it reflects in-place "dnf upgrade --releasever=..." patches. "-" when the
  instance has no SSM Inventory data or no system-release package (non-AL2023).
EOF
}

OUTPUT="markdown"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -r|--region)
      REGION="$2"
      shift 2
      ;;
    -o|--output)
      OUTPUT="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

TMPDIR="${TMPDIR:-/tmp}"
INSTANCES_FILE="$(mktemp "${TMPDIR}/ec2-instances.XXXXXX")"
AMI_FILE="$(mktemp "${TMPDIR}/ec2-amis.XXXXXX")"
VOLUMES_FILE="$(mktemp "${TMPDIR}/ec2-volumes.XXXXXX")"
SORTED_FILE="$(mktemp "${TMPDIR}/ec2-sorted.XXXXXX")"
OS_RELEASE_FILE="$(mktemp "${TMPDIR}/ec2-os-release.XXXXXX")"
trap 'rm -f "$INSTANCES_FILE" "$AMI_FILE" "$VOLUMES_FILE" "$SORTED_FILE" "$OS_RELEASE_FILE"' EXIT

aws_cmd ec2 describe-instances \
  --filters Name=instance-state-name,Values=running \
  --query 'Reservations[].Instances[].[InstanceId, Tags[?Key==`Name`].Value | [0], InstanceType, ImageId, Architecture, PlatformDetails, join(`,`, BlockDeviceMappings[?Ebs!=null].Ebs.VolumeId)]' \
  --output text > "$INSTANCES_FILE"

if [[ ! -s "$INSTANCES_FILE" ]]; then
  echo "No running EC2 instances found." >&2
  exit 0
fi

AMI_IDS="$(cut -f4 "$INSTANCES_FILE" | sort -u | tr '\n' ' ')"
aws_cmd ec2 describe-images --image-ids $AMI_IDS \
  --query 'Images[].[ImageId, Name]' \
  --output text | sort > "$AMI_FILE"

VOLUME_IDS="$(cut -f7 "$INSTANCES_FILE" | tr ',' '\n' | sed '/^$/d' | sort -u | tr '\n' ' ')"
if [[ -n "$VOLUME_IDS" ]]; then
  aws_cmd ec2 describe-volumes --volume-ids $VOLUME_IDS \
    --query 'Volumes[].[VolumeId, VolumeType, Size]' \
    --output text | sort > "$VOLUMES_FILE"
else
  : > "$VOLUMES_FILE"
fi

# One call per instance: get-inventory cannot return AWS:Application content.
# The column is optional: a failed call (no SSM agent, missing permission) only blanks its cell.
os_release_of() {
  local version
  if ! version="$(aws_cmd ssm list-inventory-entries --instance-id "$1" --type-name AWS:Application \
    --filters Key=Name,Values=system-release,Type=Equal \
    --query 'Entries[0].Version' --output text 2>/dev/null)"; then
    echo "Warning: os-release lookup failed for $1" >&2
    return 0
  fi
  printf '%s\t%s\n' "$1" "$version"
}
# Parallel lookups can hit SSM throttling; adaptive retries back off instead of blanking cells.
export AWS_RETRY_MODE="${AWS_RETRY_MODE:-adaptive}" AWS_MAX_ATTEMPTS="${AWS_MAX_ATTEMPTS:-5}"
export REGION
export -f aws_cmd os_release_of
cut -f1 "$INSTANCES_FILE" | xargs -P 8 -I{} bash -c 'os_release_of "$1"' _ {} > "$OS_RELEASE_FILE"
if ! grep -q $'\t[0-9]' "$OS_RELEASE_FILE"; then
  echo "Warning: no SSM Inventory data found; check ssm:ListInventoryEntries and inventory collection." >&2
fi

awk -F'\t' -v vol_file="$VOLUMES_FILE" -v os_file="$OS_RELEASE_FILE" '
  BEGIN {
    while ((getline line < vol_file) > 0) {
      split(line, parts, "\t")
      vol_info[parts[1]] = parts[3] "GiB " parts[2]
    }
    close(vol_file)
    while ((getline line < os_file) > 0) {
      split(line, parts, "\t")
      if (parts[2] != "" && parts[2] != "None") os_release[parts[1]] = parts[2]
    }
    close(os_file)
  }
  NR == FNR {
    ami_name[$1] = $2
    next
  }
  {
    name = $2
    if (name == "" || name == "None") name = "(no name)"
    platform_arch = $6 "/" $5
    ebs = "-"
    if ($7 != "" && $7 != "None") {
      n = split($7, ids, ",")
      ebs_parts = ""
      for (i = 1; i <= n; i++) {
        vid = ids[i]
        gsub(/^[ \t]+|[ \t]+$/, "", vid)
        if (vid in vol_info) {
          if (ebs_parts != "") ebs_parts = ebs_parts ", "
          ebs_parts = ebs_parts vol_info[vid]
        }
      }
      if (ebs_parts != "") ebs = ebs_parts
    }
    os = ($1 in os_release) ? os_release[$1] : "-"
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", name, $1, $3, $4, ami_name[$4], os, platform_arch, ebs
  }
' "$AMI_FILE" "$INSTANCES_FILE" | sort -t$'\t' -k1,1f > "$SORTED_FILE"

case "$OUTPUT" in
  csv)
    echo "instanceID,name,instance-type,AMI-ID,AMI-name,os-release,platform-arch,ebs"
    awk -F'\t' '{printf "%s,%s,%s,%s,%s,%s,%s,%s\n", $2, $1, $3, $4, $5, $6, $7, $8}' "$SORTED_FILE"
    ;;
  markdown|table)
    echo "| instanceID | name | instance-type | AMI-ID | AMI-name | os-release | platform-arch | ebs |"
    echo "|---|---|---|---|---|---|---|---|"
    awk -F'\t' '{
      for (i = 1; i <= NF; i++) {
        gsub(/\|/, "\\|", $i)
      }
      printf "| %s | %s | %s | %s | %s | %s | %s | %s |\n", $2, $1, $3, $4, $5, $6, $7, $8
    }' "$SORTED_FILE"
    ;;
  *)
    echo "Invalid output format: $OUTPUT (use markdown or csv)" >&2
    exit 1
    ;;
esac
