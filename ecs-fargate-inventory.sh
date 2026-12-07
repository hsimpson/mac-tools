#!/usr/bin/env bash
set -euo pipefail

echo "| Cluster | Task | Kernel |"
echo "| ------- | ---- | ------ |"

for cluster in $(aws ecs list-clusters --query 'clusterArns[]' --output text); do
  tasks=$(aws ecs list-tasks --cluster "$cluster" --desired-status RUNNING --query 'taskArns[]' --output text)
  [ -z "$tasks" ] && continue

  aws ecs describe-tasks --cluster "$cluster" --tasks $tasks \
    --query 'tasks[?launchType==`FARGATE` && enableExecuteCommand==`true`].[taskArn, containers[0].name]' \
    --output text |
  while read -r task container; do
    kernel=$(aws ecs execute-command --cluster "$cluster" --task "$task" --container "$container" \
      --interactive --command "cat /proc/sys/kernel/osrelease" 2>/dev/null </dev/null \
      | grep -E '^[0-9]+\.[0-9]+' | tr -d '\r' || echo "n/a")
    echo "| ${cluster##*/} | ${task##*/} | ${kernel} |"
  done
done