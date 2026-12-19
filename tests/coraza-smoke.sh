#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -f "$work"/{config.yaml,apisix.yaml,coraza.wasm,log}; rmdir "$work"' EXIT

render() {
  helm template apisix . -n apisix --set apisix.wasm.coraza.globalRule=true \
    --show-only "templates/$1.yaml" "${@:2}"
}

deployment=$(render deployment)
gateway=$(yq -r '.spec.template.spec.containers[0].image' <<<"$deployment")
init=$(yq -o=json '.spec.template.spec.initContainers[] | select(.name == "install-coraza")' <<<"$deployment")
test -n "$init"
docker run --rm --read-only --cap-drop ALL --user 100 --tmpfs /wasm:mode=1777 \
  -e "CORAZA_URL=$(jq -r '.env[] | select(.name=="CORAZA_URL").value' <<<"$init")" \
  -e "CORAZA_SHA256=$(jq -r '.env[] | select(.name=="CORAZA_SHA256").value' <<<"$init")" \
  --entrypoint sh "$(jq -r .image <<<"$init")" -ec \
  "($(jq -r '.command[2]' <<<"$init")) >&2; cat /wasm/coraza-proxy-wasm.wasm" > "$work/coraza.wasm"

# A loopback upstream makes both successful GET and POST requests return 200.
render configmap | yq -r '.data."config.yaml"' | yq -o=json '{
  "wasm": .wasm,
  "nginx_config": {"worker_processes": 1, "error_log": "/dev/stderr",
    "http_configuration_snippet": "server { listen 127.0.0.1:8990; location / { return 200 ok; } }",
    "http_server_location_configuration_snippet": .nginx_config.http_server_location_configuration_snippet},
  "deployment": {"role":"data_plane","role_data_plane":{"config_provider":"yaml"}}
}' > "$work/config.yaml"
module=$(jq -r '.wasm.plugins[] | select(.name=="coraza-filter").file' "$work/config.yaml")

for mode in DetectionOnly On; do
  render coraza-global-rule --set-string "apisix.wasm.coraza.mode=$mode" \
    | yq -o=json '.spec.plugins[0]' | jq -c '
    .config.conf.directives_map.default += [
      "SecRule REQUEST_BODY \"@contains coraza-test-marker\" \"id:100005,phase:2,deny,status:403,log\""
    ] | {
      global_rules:[{id:"waf",plugins:{(.name):.config}}],
      routes:[{id:"test",uri:"/*",upstream:{type:"roundrobin",nodes:{"127.0.0.1:8990":1}}}]
    }' > "$work/apisix.yaml"
  echo '#END' >> "$work/apisix.yaml"
  docker run --rm --network none --cpus 2 -e APISIX_STAND_ALONE=true \
    -v "$work/config.yaml:/usr/local/apisix/conf/config.yaml:ro" \
    -v "$work/apisix.yaml:/usr/local/apisix/conf/apisix.yaml:ro" \
    -v "$work/coraza.wasm:$module:ro" \
    --entrypoint bash "$gateway" -ec '
      /docker-entrypoint.sh docker-start &
      proc=$!
      for i in {1..60}; do
        if (echo >/dev/tcp/127.0.0.1/9080) 2>/dev/null; then break; fi
        kill -0 "$proc" || exit 1
        sleep 0.5
      done
      request() {
        exec 3<>/dev/tcp/127.0.0.1/9080
        printf "%s /test HTTP/1.1\r\nHost: example.org\r\nUser-Agent: %s\r\nAccept: */*\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" "$1" "$2" "${#3}" "$3" >&3
        head -1 <&3
        exec 3>&-
      }
      request GET "Mozilla/5.0" ""
      request GET "nikto" ""
      request POST "Mozilla/5.0" "a=coraza-test-marker"
      kill -QUIT "$proc"
    ' > "$work/log" 2>&1 || { tail -20 "$work/log"; exit 1; }
  codes=$(awk '/^HTTP\// {print $2}' "$work/log" | paste -sd ' ' -)
  echo "$mode: $codes"
  expected="200 200 200"
  if [[ $mode == On ]]; then expected="200 403 403"; fi
  [[ $codes == "$expected" ]]
  grep -q 'id "913100"' "$work/log"
  grep -q 'id "100005"' "$work/log"
done
