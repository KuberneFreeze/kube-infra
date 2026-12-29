#!/usr/bin/env bash
# Holds the node shutdown until every container is gone. Pods write to EFS: a
# process that outlives the network hangs on NFS and the node never powers off.
# systemd already sends SIGTERM to the containers; SIGKILL follows after the
# grace period, while EFS still answers.
set -uo pipefail

grace=60

# Nothing to do when the unit is stopped or restarted on a running node.
[[ $(systemctl is-system-running) == stopping ]] || exit 0

container_pids() {
  find /sys/fs/cgroup/kubepods.slice -name cgroup.procs -exec cat {} + 2>/dev/null
}

wait_containers() {
  local end=$((SECONDS + $1))
  while [[ -n $(container_pids) ]]; do
    ((SECONDS < end)) || return 1
    sleep 1
  done
}

if wait_containers "$grace"; then
  echo "all containers stopped after ${SECONDS}s"
  exit 0
fi

mapfile -t pids < <(container_pids)
echo "killing ${#pids[@]} processes still running after ${grace}s"
kill -KILL "${pids[@]}" 2>/dev/null
wait_containers 15 || echo "some processes survived SIGKILL"
exit 0
