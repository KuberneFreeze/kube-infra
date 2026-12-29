#!/usr/bin/env bash
# Sets the auto-stop delay of every node of the AWS lab replica and restarts the
# countdown. The delay is kept for the next boots.
# Usage: scripts/lab-extend.sh <cluster> <minutes>
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
inventory="$root/ansible/inventories/${1:?usage: $0 <cluster> <minutes>}/hosts.yml"
minutes=${2:?usage: $0 <cluster> <minutes>}
if [[ ! $minutes =~ ^[1-9][0-9]*$ ]]; then
  echo "not a number of minutes: $minutes" >&2
  exit 2
fi

read -r region instances < <(python3 -c '
import sys, yaml
inv = yaml.safe_load(open(sys.argv[1]))["all"]
groups = inv["children"]["k3s_cluster"]["children"].values()
print(inv["vars"]["aws_region"], *(h["ansible_host"] for g in groups for h in g["hosts"].values()))
' "$inventory")
read -ra ids <<<"$instances"

command_id=$(aws ssm send-command --region "$region" --instance-ids "${ids[@]}" \
  --document-name AWS-RunShellScript --comment "Restart the lab auto-stop countdown" \
  --parameters "commands=[\"set -e\",\"sed -i s/^OnActiveSec=.*/OnActiveSec=${minutes}min/ /etc/systemd/system/lab-auto-stop.timer\",\"systemctl daemon-reload\",\"systemctl restart lab-auto-stop.timer\",\"grep -qx OnActiveSec=${minutes}min /etc/systemd/system/lab-auto-stop.timer\"]" \
  --query Command.CommandId --output text)

# Fails if any node did not run it: that node would still stop on time.
for id in "${ids[@]}"; do
  aws ssm wait command-executed --region "$region" --command-id "$command_id" --instance-id "$id"
  echo "$id stops in ${minutes} minutes"
done
