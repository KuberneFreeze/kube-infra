#!/usr/bin/env bash
# Holds the node shutdown until every container is gone. Pods write to EFS: a
# process that outlives the network hangs on NFS and the node never powers off.
# Containers get SIGTERM, so that databases close cleanly, then SIGKILL after the
# grace period, while EFS still answers.
set -uo pipefail

grace=60

# Nothing to do when the unit is stopped or restarted on a running node.
[[ $(systemctl is-system-running) == stopping ]] || exit 0

container_pids() {
  find /sys/fs/cgroup/kubepods.slice -name cgroup.procs -exec cat {} + 2>/dev/null
}

# Main process of every container that systemd is not already stopping: a second
# SIGTERM makes some programs exit at once.
container_mains() {
  local scope
  while read -r scope; do
    [[ $(systemctl show -P ActiveState "${scope##*/}") == active ]] || continue
    sort -n "$scope/cgroup.procs" 2>/dev/null | head -n 1
  done < <(find /sys/fs/cgroup/kubepods.slice -type d -name 'cri-containerd-*.scope' 2>/dev/null)
}

wait_containers() {
  local end=$((SECONDS + $1))
  while [[ -n $(container_pids) ]]; do
    ((SECONDS < end)) || return 1
    sleep 1
  done
}

mapfile -t mains < <(container_mains)
echo "stopping ${#mains[@]} containers"
((${#mains[@]} == 0)) || kill -TERM "${mains[@]}" 2>/dev/null

if wait_containers "$grace"; then
  echo "all containers stopped after ${SECONDS}s"
  exit 0
fi

mapfile -t pids < <(container_pids)
echo "killing ${#pids[@]} processes still running after ${grace}s:" \
  "$(ps -o comm= -p "$(IFS=,; echo "${pids[*]}")" | sort | uniq -c | tr -s ' \n' ' ')"
kill -KILL "${pids[@]}" 2>/dev/null
wait_containers 15 || echo "some processes survived SIGKILL"
exit 0
