# Coraza and OWASP CRS

This chart registers `coraza-filter` in APISIX 3.21.0. The bundled Ingress
Controller publishes an `ApisixGlobalRule` to the selected IngressClass's
GatewayProxy. This covers HTTP gateway traffic, including HTTPS terminated
at the gateway. TCP/UDP streams, Admin API and Control API are outside its scope.
Do not also enable the same plugin through a second global rule.

## Rollout

1. Provide HTTPS egress to GitHub release assets or set
   `apisix.wasm.coraza.url` to an internal HTTPS mirror of the identical ZIP.
   Each new Pod downloads the archive into an emptyDir. A download or SHA-256
   failure stops initialization. The gateway mount is read-only.
2. For an existing deployment, first deploy with `apisix.wasm.coraza.globalRule: false`.
   Wait for every gateway to load the module before enabling the global rule.
   Older Pods cannot validate the new plugin. With the bundled controller
   disabled, only the module is installed; manage policy separately.
3. Enable `globalRule` with `mode: DetectionOnly`. Verify controller sync,
   inspect events, tune false positives and measure CPU, memory and latency.
   Coraza 0.6.0 embeds CRS 4.14.0. Review the
   [release notes](https://github.com/corazawaf/coraza-proxy-wasm/releases/tag/0.6.0)
   before production use. Upgrading the embedded CRS requires a new artifact
   and matching checksum.
4. Set `mode: "On"` (quoted) only after validation. To stop blocking, revert
   to `DetectionOnly`. To uninstall, set `globalRule: false` first and confirm
   removal in APISIX before disabling `apisix.wasm.coraza.enabled`.

The controller needs a reachable Admin API and the APISIX v2 CRDs. Protect
the Admin API separately. Keep access to logs restricted because matches
may include request data.

## Validation

Run `bash tests/coraza-smoke.sh` with Docker, Helm, jq and Mike Farah yq v4.
The script exercises a local standalone gateway without contacting Kubernetes.
It tests a benign request, a CRS scanner User-Agent and a synthetic form marker.
After Fleet deployment, check the actual release (example namespace and name):

```sh
kubectl -n apisix rollout status daemonset/apisix
kubectl -n apisix get apisixglobalrule apisix-coraza -o yaml
kubectl -n apisix logs deploy/apisix-ingress-controller -c manager --tail=30
kubectl -n apisix logs -l app.kubernetes.io/name=apisix -c apisix --since=10m --prefix | grep -i coraza
```

## Request bodies

[APISIX Wasm](https://apisix.apache.org/docs/apisix/wasm/) requires the
`wasm_process_req_body` flag to invoke the request-body callback. The chart
sets it for the global Coraza rule. This buffers requests, including uploads,
before proxying. For streaming or large uploads, disable `inspectRequestBody`
or use a separate gateway. The bundled recommended policy limits request
bodies to 128 KiB. Test your own content types, limits and protocols before
relying on body inspection. Response-body inspection is disabled.

To test a custom rule, merge this into your values. The directives run after
CRS setup and before the embedded rule set. Use unique rule IDs.

```yaml
apisix:
  wasm:
    coraza:
      extraDirectives:
        - 'SecRule REQUEST_HEADERS:X-WAF-Test "@streq example" "id:10001,phase:1,deny,status:403,log"'
```
