#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Use a shared loopback namespace without publishing any ports or using live etcd.
work=$(mktemp -d)
etcd=""
cleanup() {
  if [[ -n "$etcd" ]]; then docker stop -t 2 "$etcd" >/dev/null; fi
  rm -f "$work/config.yaml"
  rmdir "$work"
}
trap cleanup EXIT
helm template apisix . -n apisix --set apisix.discovery.enabled=false \
  --set apisix.wasm.enabled=false -s templates/configmap.yaml |
  yq -r '.data."config.yaml"' |
  yq '.deployment.etcd = {"host": ["http://127.0.0.1:2379"], "prefix": "/apisix"} |
      .nginx_config.worker_processes = 1' > "$work/config.yaml"
gateway=$(helm template apisix . -n apisix -s templates/deployment.yaml |
  yq -r '.spec.template.spec.containers[0].image')
etcd=$(docker run --rm -d --network none --entrypoint /usr/local/bin/etcd \
  registry.k8s.io/etcd:3.5.21-0 --data-dir=/tmp/etcd)
docker run --rm --network "container:$etcd" \
  -v "$work/config.yaml:/usr/local/apisix/conf/config.yaml:ro" \
  -e APISIX_ADMIN_KEY="$(openssl rand -hex 32)" \
  -e APISIX_VIEWER_KEY="$(openssl rand -hex 32)" \
  --entrypoint bash "$gateway" -ec '
    /docker-entrypoint.sh docker-start &
    pid=$!
    for i in {1..40}; do
      if (echo >/dev/tcp/127.0.0.1/9180) 2>/dev/null; then break; fi
      kill -0 "$pid" || exit 1
      sleep 0.5
    done
    check() {
      exec 3<>/dev/tcp/127.0.0.1/"$1"
      printf "GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n%s\r\n\r\n" "$2" "${4:-}" >&3
      read -r proto code rest <&3
      exec 3>&-
      echo "$1 $2: $code"
      [[ "$code" =~ ^($3)$ ]]
    }
    check 9180 /ui/ 200
    check 9180 /apisix/admin/routes "401|403"
    check 9180 /apisix/admin/routes 200 "X-API-KEY: $APISIX_ADMIN_KEY"
    check 9080 / 404
    kill -QUIT "$pid"
  '
