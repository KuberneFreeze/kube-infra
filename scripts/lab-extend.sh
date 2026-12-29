#!/usr/bin/env bash
# Restarts the auto-stop countdown on every running node of the AWS lab replica
# (terraform variable auto_stop_minutes).
# Usage: scripts/lab-extend.sh <cluster>
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
inventory="$root/ansible/inventories/${1:?usage: $0 <cluster>}/hosts.yml"

read -r region instances < <(python3 -c '
import sys, yaml
inv = yaml.safe_load(open(sys.argv[1]))["all"]
groups = inv["children"]["k3s_cluster"]["children"].values()
print(inv["vars"]["aws_region"], *(h["ansible_host"] for g in groups for h in g["hosts"].values()))
' "$inventory")
read -ra ids <<<"$instances"

command_id=$(aws ssm send-command --region "$region" --instance-ids "${ids[@]}" \
  --document-name AWS-RunShellScript --comment "Restart the lab auto-stop countdown" \
  --parameters 'commands=["systemctl restart lab-auto-stop.timer","systemctl list-timers lab-auto-stop.timer --no-pager"]' \
  --query Command.CommandId --output text)

# Fails if any node did not run it: that node would still stop on time.
for id in "${ids[@]}"; do
  aws ssm wait command-executed --region "$region" --command-id "$command_id" --instance-id "$id"
  echo "countdown restarted on $id"
done
