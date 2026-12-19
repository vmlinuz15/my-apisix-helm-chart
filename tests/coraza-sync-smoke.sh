#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
etcd=""
gateway=""
cleanup() {
  if [[ -n "$gateway" ]]; then docker stop -t 2 "$gateway" >/dev/null; fi
  if [[ -n "$etcd" ]]; then docker stop -t 2 "$etcd" >/dev/null; fi
  rm -rf "$work"
}
trap cleanup EXIT
helm template apisix . -n apisix --set apisix.discovery.enabled=false > "$work/chart.yaml"
pod=$(yq -o=json 'select(.kind=="DaemonSet").spec.template.spec' "$work/chart.yaml")
init=$(jq -c '.initContainers[] | select(.name=="install-coraza")' <<<"$pod")
docker run --rm --read-only --cap-drop ALL --user 100 --tmpfs /wasm:mode=1777 \
  -e "CORAZA_URL=$(jq -r '.env[] | select(.name=="CORAZA_URL").value' <<<"$init")" \
  -e "CORAZA_SHA256=$(jq -r '.env[] | select(.name=="CORAZA_SHA256").value' <<<"$init")" \
  --entrypoint sh "$(jq -r .image <<<"$init")" -ec \
  "($(jq -r '.command[2]' <<<"$init")) >&2; cat /wasm/coraza-proxy-wasm.wasm" > "$work/coraza.wasm"
yq -r 'select(.kind=="ConfigMap" and .metadata.name=="apisix") | .data."config.yaml"' "$work/chart.yaml" |
  yq '.deployment.etcd = {"host":["http://127.0.0.1:2379"],"prefix":"/apisix"} |
      .nginx_config.worker_processes = 1' > "$work/config.yaml"
etcd=$(docker run --rm -d --network none --entrypoint /usr/local/bin/etcd \
  registry.k8s.io/etcd:3.5.21-0 --data-dir=/tmp/etcd)
export APISIX_ADMIN_KEY=$(openssl rand -hex 32)
gateway=$(docker run --rm -d --network "container:$etcd" \
  -v "$work/config.yaml:/usr/local/apisix/conf/config.yaml:ro" \
  -v "$work/coraza.wasm:/usr/local/apisix/proxywasm/coraza-proxy-wasm.wasm:ro" \
  -e APISIX_ADMIN_KEY -e APISIX_VIEWER_KEY="$(openssl rand -hex 32)" \
  "$(jq -r '.containers[0].image' <<<"$pod")")
docker run --rm --network "container:$etcd" --read-only --user 65532 --cap-drop ALL \
  --tmpfs /tmp:mode=1777 -v "$PWD/files:/sync:ro" -v "$PWD/coraza:/conf:ro" \
  -v "$PWD/tests/check_sync.py:/check_sync.py:ro" -e APISIX_ADMIN_KEY -e ADMIN_PORT=9180 \
  "$(jq -r '.containers[]|select(.name=="coraza-sync").image' <<<"$pod")" python -B /check_sync.py
