#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Enable the example directives only in an isolated copy of the chart.
mkdir "$work/chart"
cp -R Chart.yaml Chart.lock values.yaml values.schema.json charts templates coraza "$work/chart/"
cd "$work/chart"
for file in coraza/*.conf; do
  sed -i.bak -E 's/^# (SecRule |SecAction |SecRuleUpdateTargetById )/\1/' "$file"
done

render() {
  helm template apisix . -n apisix --set apisix.wasm.coraza.sync.enabled=false \
    --set ingress-controller.enabled=true --set apisix.wasm.coraza.globalRule=true \
    --show-only "templates/$1.yaml" "${@:2}"
}

deployment=$(render deployment)
rulesDir=$(yq -r '.spec.template.spec.containers[0].volumeMounts[] | select(.name == "coraza-rules" and .readOnly == true).mountPath' <<<"$deployment")
[[ "$rulesDir" == /usr/local/apisix/conf/coraza ]]
render coraza-rules | yq -o=json '.data' > "$work/rules.json"
for file in coraza/*.conf; do
  jq -ej --arg key "${file##*/}" '.[$key]' "$work/rules.json" | cmp "$file" -
done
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
    | yq -o=json '.spec.plugins[0]' | jq -ec --slurpfile files "$work/rules.json" '
    ($files[0] | to_entries | sort_by(.key) | map(.value)) as $rules |
    select(.config.conf.directives_map.default[-($rules|length):] == $rules) | {
      global_rules:[{id:"waf",plugins:{(.name):.config}}],
      routes:[{id:"test",uri:"/*",upstream:{type:"roundrobin",nodes:{"127.0.0.1:8990":1}}}]
    }' > "$work/apisix.yaml"
  echo '#END' >> "$work/apisix.yaml"
  docker run --rm --network none --cpus 2 -e APISIX_STAND_ALONE=true \
    -v "$work/config.yaml:/usr/local/apisix/conf/config.yaml:ro" \
    -v "$work/apisix.yaml:/usr/local/apisix/conf/apisix.yaml:ro" \
    -v "$work/coraza.wasm:$module:ro" \
    -v "$work/chart/coraza:$rulesDir:ro" \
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
        printf "%s /test HTTP/1.1\r\nHost: example.org\r\nUser-Agent: %s\r\nX-WAF-Test: %s\r\nAccept: */*\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" "$1" "$2" "${4:-normal}" "${#3}" "$3" >&3
        head -1 <&3
        exec 3>&-
      }
      request GET "Mozilla/5.0" ""
      request GET "nikto" ""
      request GET "Mozilla/5.0" "" "example"
      request POST "Mozilla/5.0" "a=coraza-test-marker"
      kill -QUIT "$proc"
    ' > "$work/log" 2>&1 || { tail -20 "$work/log"; exit 1; }
  codes=$(awk '/^HTTP\// {print $2}' "$work/log" | paste -sd ' ' -)
  echo "$mode: $codes"
  expected="200 200 200 200"
  if [[ $mode == On ]]; then expected="200 403 403 403"; fi
  [[ $codes == "$expected" ]]
  grep -q 'id "913100"' "$work/log"
  grep -q 'id "10002"' "$work/log"
  grep -q 'id "10003"' "$work/log"
done
