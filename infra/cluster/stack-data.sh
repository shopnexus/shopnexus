#!/usr/bin/env bash
# infra/cluster/stack-data.sh backup|restore <stack> [dir] [cluster]
#
# Backs up or restores a stack's state as one set: Postgres (pg_dump of app
# and bifrost), Restate's volumes and Garage's volume. Restate holds every
# pending timer and flow, so it is restored with the Postgres it goes with.
# Restate and Garage are copied stopped, the way Restate's docs ask for.
# Runs on the k3d host: ssh <host> 'bash -s backup dev' < infra/cluster/stack-data.sh
# A restore runs on a stack Argo CD has synced once, on the backup's images.
set -euo pipefail
act=${1:?backup or restore}
stack=${2:?stack}
cluster=${4:-shopnexus}
ns=shopnexus-$stack rns=restate-$stack app=stack-$stack
dir=${3:-$HOME/backups/$ns-$(date +%Y%m%d-%H%M)}
export KUBECONFIG=${KUBECONFIG:-$(k3d kubeconfig write "$cluster")}
kc() { kubectl "$@"; }

# Argo CD would undo the scaling below; it resumes on exit, even a failed one.
pause() {
  kc -n argocd patch application "$app" --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null
  trap resume EXIT
}
resume() {
  kc -n argocd patch application "$app" --type merge \
    -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}' >/dev/null
  echo "Argo CD syncs $app again"
}

restate_n=$(kc -n "$rns" get restatecluster "$rns" -o jsonpath='{.spec.compute.replicas}')
restate_scale() {
  kc -n "$rns" patch restatecluster "$rns" --type merge -p "{\"spec\":{\"compute\":{\"replicas\":$1}}}" >/dev/null
  if [ "$1" = 0 ]; then
    kc -n "$rns" wait --for=delete pod -l app.kubernetes.io/name=restate --timeout=300s
  else
    kc -n "$rns" rollout status sts restate --timeout=300s
  fi
}
garage_scale() {
  kc -n "$ns" scale sts garage --replicas "$1"
  if [ "$1" = 0 ]; then
    kc -n "$ns" wait --for=delete pod garage-0 --timeout=300s
  else
    kc -n "$ns" rollout status sts garage --timeout=300s
  fi
}
# servers_stop keeps each RestateDeployment's replicas in $servers for servers_start.
servers_stop() {
  servers=$(kc -n "$ns" get restatedeployment -o jsonpath='{range .items[*]}{.metadata.name}={.spec.replicas} {end}')
  for s in $servers; do servers_patch "${s%=*}" 0; done
}
servers_start() { for s in $servers; do servers_patch "${s%=*}" "${s#*=}"; done; }
servers_patch() { kc -n "$ns" patch restatedeployment "$1" --type merge -p "{\"spec\":{\"replicas\":$2}}" >/dev/null; }

# volumes prints "<pvc> <node> <path>" for the stack's Restate and Garage volumes.
volumes() {
  kc get pv -o json | jq -r --arg ns "$ns" --arg rns "$rns" '.items[]
    | select((.spec.claimRef.namespace == $rns) or (.spec.claimRef.namespace == $ns and .spec.claimRef.name == "data-garage-0"))
    | [.spec.claimRef.namespace + "_" + .spec.claimRef.name,
       .spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0],
       (.spec.hostPath.path // .spec.local.path)] | @tsv'
}
# A k3d node is a container of the same name.
save_volumes() {
  volumes | while read -r pvc node path; do
    echo "saving $pvc"
    docker exec "$node" tar -C "$path" -cf - . | zstd -q -T0 >"$dir/pv/$pvc.tar.zst"
  done
}
load_volumes() {
  volumes | while read -r pvc node path; do
    f=$dir/pv/$pvc.tar.zst
    [ -s "$f" ] || { echo "no $f; $pvc stays as it is"; continue; }
    echo "loading $pvc"
    docker exec "$node" sh -c "find '$path' -mindepth 1 -delete"
    zstd -dc "$f" | docker exec -i "$node" tar -C "$path" -xf -
  done
}

primary() { kc -n "$ns" get pod -l cnpg.io/cluster=postgres,cnpg.io/instanceRole=primary -o name | head -1; }
images() { kc -n "$ns" get pods -l app.kubernetes.io/name=server -o jsonpath='{range .items[*]}{.spec.containers[0].image}{"\n"}{end}' | sort -u; }

case $act in
backup)
  mkdir -p "$dir/pg" "$dir/pv" "$dir/k8s"
  chmod 700 "$dir"
  kc -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml >"$dir/k8s/sealed-secrets-key.yaml"
  kc -n argocd get applications -o yaml >"$dir/k8s/argocd-applications.yaml"
  kc -n argocd get imageupdaters -o yaml >"$dir/k8s/imageupdaters.yaml" 2>/dev/null || true
  images >"$dir/k8s/server-images.txt"
  pause
  restate_scale 0
  pod=$(primary)
  for db in app bifrost; do
    echo "dumping $db"
    kc -n "$ns" exec "$pod" -c postgres -- pg_dump -Fc -d "$db" >"$dir/pg/$db.dump"
  done
  garage_scale 0
  save_volumes
  garage_scale 1
  restate_scale "$restate_n"
  ls -la "$dir/pg" "$dir/pv"
  ;;
restore)
  for f in "$dir/pg/app.dump" "$dir/pg/bifrost.dump"; do [ -s "$f" ] || { echo "missing $f" >&2; exit 1; }; done
  if ! diff <(images) "$dir/k8s/server-images.txt" >/dev/null; then
    echo "warning: the server runs other images than the backup's; flows Restate kept stay on the old version's endpoint" >&2
  fi
  pause
  servers_stop
  restate_scale 0
  garage_scale 0
  pod=$(primary)
  tmpdir=/var/lib/postgresql/data/restore
  kc -n "$ns" exec "$pod" -c postgres -- mkdir -p $tmpdir
  for db in app bifrost; do
    echo "restoring $db"
    kc -n "$ns" exec -i "$pod" -c postgres -- sh -c "cat > $tmpdir/$db.dump" <"$dir/pg/$db.dump"
    kc -n "$ns" exec "$pod" -c postgres -- psql -v ON_ERROR_STOP=1 \
      -c "DROP DATABASE IF EXISTS $db WITH (FORCE)" -c "CREATE DATABASE $db OWNER $db"
    # Errors are listed, not fatal: read them before going on.
    kc -n "$ns" exec "$pod" -c postgres -- pg_restore -j 4 -d "$db" "$tmpdir/$db.dump" 2>&1 | tail -30 || true
  done
  kc -n "$ns" exec "$pod" -c postgres -- rm -rf $tmpdir
  load_volumes
  garage_scale 1
  restate_scale "$restate_n"
  servers_start
  # A sync runs the migrate hook on the restored data.
  kc -n argocd patch application "$app" --type merge -p '{"operation":{"initiatedBy":{"username":"restore"},"sync":{}}}' >/dev/null
  ;;
*)
  echo "usage: $0 backup|restore <stack> [dir] [cluster]" >&2
  exit 2
  ;;
esac
