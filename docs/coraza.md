# Coraza and OWASP CRS

This chart registers `coraza-filter` in APISIX 3.21.0. The default
[Admin UI deployment](admin-ui.md) does not sync rules from Kubernetes.
When explicitly enabled, the bundled Ingress Controller publishes an
`ApisixGlobalRule` to the selected IngressClass's
GatewayProxy. This covers HTTP gateway traffic, including HTTPS terminated
at the gateway. TCP/UDP streams, Admin API and Control API are outside its scope.
Do not also enable the same plugin through a second global rule.

## 用配置文件管理规则

编辑 Chart 根目录下的 [coraza/](../coraza/) 文件。Helm 按文件名升序读取
`coraza/*.conf`，可以新增例如 `25-api.conf`。规则 ID 必须唯一，文件按
SecLang 原文读取，不执行 Helm 模板替换。不要在文件中覆盖 `SecRuleEngine`，
以免改变 values 中的检测模式。

| 文件 | 用途 |
| --- | --- |
| [10-crs-setup.conf](../coraza/10-crs-setup.conf) | 加载内置 CRS 初始化配置，按需调整入站异常分数阈值。 |
| [20-custom.conf](../coraza/20-custom.conf) | 自定义请求头、请求体规则，以及运行时例外。 |
| [30-owasp-crs.conf](../coraza/30-owasp-crs.conf) | 加载 Wasm 内置的 OWASP CRS，保留一次即可。 |
| [40-crs-exclusions.conf](../coraza/40-crs-exclusions.conf) | 在 CRS 加载后按规则 ID 排除误报字段，示例默认注释。 |

例如，去掉 `20-custom.conf` 中以下行开头的 `# `，可用测试请求头验证规则：

```apache
SecRule REQUEST_HEADERS:X-WAF-Test "@streq example" "id:10002,phase:1,t:none,deny,status:403,log,msg:'Local header test'"
```

以下步骤仅适用于控制器模式，不适用于当前 UI 管理模式。
先保留 `mode: DetectionOnly`。在模块安装完成后，将
`apisix.wasm.coraza.globalRule` 设为 `true`，通过 Helm 或 Fleet 发布。
对一条已确认能成功访问的测试路由发送
`curl -i -H 'X-WAF-Test: example' "$TEST_URL"`，检查日志中的 `10002`。
只有确认误报可控并切到 `mode: "On"` 后，示例才会拦截并返回 403。
测试完成后重新注释测试规则。不要直接全局禁用整类 CRS 规则，优先
[按误报字段缩小排除范围](https://coreruleset.org/docs/2-how-crs-works/2-3-false-positives-and-tuning/)。

**挂载与生效是两件事。** 启用 Coraza 模块时，Chart 会创建
`apisix-coraza-rules` ConfigMap，并只读挂载到网关的
`/usr/local/apisix/conf/coraza/`。内置 CRS 的完整规则库仍在 Wasm 内。
[Proxy-Wasm 0.6.0](https://github.com/corazawaf/coraza-proxy-wasm/blob/0.6.0/wasmplugin/plugin.go)
使用自己的文件系统，不能用 `Include` 读取 Pod 上的任意路径。因此 Helm
用同一份文件生成全局规则的 `directives_map.default`。不要只修改在线
ConfigMap；每次修改源文件后都要重新发布 Chart，让控制器同步规则。
`globalRule: false` 时文件仍挂载，但 Chart 不下发全局策略。
这不会修改独立部署的 Coraza 服务，也不会自动绑定到手动创建的路由插件。

```sh
# 本地预览，不修改集群
helm template apisix . -n apisix --set ingress-controller.enabled=true --set apisix.wasm.coraza.globalRule=true \
  -s templates/coraza-rules.yaml -s templates/coraza-global-rule.yaml
# 发布后核对实际挂载
kubectl -n apisix exec ds/apisix -c apisix -- ls -l /usr/local/apisix/conf/coraza/
```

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
It enables the commented examples in a temporary chart copy, checks the
mounted files against the rendered directives, and tests a benign request,
a CRS scanner User-Agent, a custom request header and a synthetic form marker.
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
sets it when Coraza and `inspectRequestBody` are enabled, including for
UI-managed rules. This buffers requests, including uploads,
before proxying. For streaming or large uploads, disable `inspectRequestBody`
or use a separate gateway. The bundled recommended policy limits request
bodies to 128 KiB. Test your own content types, limits and protocols before
relying on body inspection. Response-body inspection is disabled.

Existing `apisix.wasm.coraza.extraDirectives` entries still run directly after
`10-crs-setup.conf`. Do not duplicate a rule in both values and a file.
