#!/bin/sh
# infra/cluster/pin-ips.sh [cluster]   (default: shopnexus)
#
# Run once after k3d cluster create. Pins every node container of the cluster
# at the IP it has now. `subnet: auto` in the k3d config pins only the
# servers; an agent or the load balancer gets a dynamic IP, Docker hands
# those out in start order, and after a reboot an agent can come back on
# another IP: its k3s keeps the old node IP and quits. A node already pinned
# is left alone; each other one restarts once, so its pods restart too.
set -eu
cluster=${1:-shopnexus}
net=k3d-$cluster

for c in $(docker ps -a --filter "label=k3d.cluster=$cluster" --format '{{.Names}}'); do
  role=$(docker inspect -f '{{index .Config.Labels "k3d.role"}}' "$c")
  case $role in server | agent | loadbalancer) ;; *) continue ;; esac
  ip=$(docker inspect -f "{{with index .NetworkSettings.Networks \"$net\"}}{{.IPAddress}}{{end}}" "$c")
  pinned=$(docker inspect -f "{{with index .NetworkSettings.Networks \"$net\"}}{{with .IPAMConfig}}{{.IPv4Address}}{{end}}{{end}}" "$c")
  if [ -z "$ip" ]; then
    echo "$c: no IP on $net; start the cluster first" >&2
    exit 1
  fi
  if [ "$pinned" = "$ip" ]; then
    echo "$c $ip: pinned already"
    continue
  fi
  # Stopped, so k3s and flannel come back on the reattached interface.
  docker stop "$c" >/dev/null
  docker network disconnect "$net" "$c"
  docker network connect --ip "$ip" "$net" "$c"
  docker start "$c" >/dev/null
  echo "$c $ip: pinned"
done
