# Coraza and OWASP CRS

This chart registers `coraza-filter` in APISIX 3.21.0. The default
[Admin UI deployment](admin-ui.md) uses a small sidecar, not ADC, to create
the `coraza-filter` global rule if missing and sync only its default directives.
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

保留 `mode: DetectionOnly`，通过 Helm 或 Fleet 发布。
对一条已确认能成功访问的测试路由发送
`curl -i -H 'X-WAF-Test: example' "$TEST_URL"`，检查日志中的 `10002`。
只有确认误报可控并切到 `mode: "On"` 后，示例才会拦截并返回 403。
测试完成后重新注释测试规则。不要直接全局禁用整类 CRS 规则，优先
[按误报字段缩小排除范围](https://coreruleset.org/docs/2-how-crs-works/2-3-false-positives-and-tuning/)。

**挂载与生效是两件事。** 启用 Coraza 模块时，Chart 会创建
`apisix-coraza-rules` ConfigMap，并只读挂载到网关的
`/usr/local/apisix/conf/coraza/`。内置 CRS 的完整规则库仍在 Wasm 内。
[Proxy-Wasm 0.6.0](https://github.com/corazawaf/coraza-proxy-wasm/blob/0.6.0/wasmplugin/plugin.go)
使用自己的文件系统，不能用 `Include` 读取 Pod 上的任意路径。

## 自动同步（默认）

保持 `ingress-controller.enabled: false`、`apisix.wasm.coraza.globalRule: false`
和 `apisix.wasm.coraza.sync.enabled: true`。每个网关 Pod 的 `coraza-sync`
容器以只读方式挂载同一 ConfigMap，每 10 秒检查一次。Kubernetes 投射新版本
可能额外需要一段时间。不需要重启 Pod；持久变更应修改 Git 中的文件，
手动编辑集群 ConfigMap 可能被 Fleet 覆盖。

同步器通过回环地址访问 Admin API，每个周期检查固定 ID `coraza-filter`。
两次 GET 均明确返回 404 和 `Key not found` 时，才 PUT 创建只含
`coraza-filter` 插件的全局规则。两个副本随机错峰复查，降低并发创建的概率；
APISIX 3.21 的 PUT 不是原子条件创建，请勿同时用其他工具创建同名规则。
其他 HTTP 错误和异常响应只重试，不会当作缺失。

已有规则仅在启动、重试或文件变更时比较并更新默认指令，
不同才 PATCH `/apisix/admin/global_rules/coraza-filter/plugins/coraza-filter/conf/directives_map/default`。
该数组由文件和 values 管理，UI 对它的编辑在下次同步时可能被覆盖。
其他插件、其他指令组、路由及独立 Coraza 服务不归同步器管理。
删除规则后即使文件没有变化也会自动重建。若要永久删除，先关闭
`apisix.wasm.coraza.sync.enabled` 并等待所有网关更新，再从 UI 删除规则。
关闭同步本身不会删除已有规则。

若 ID 已被不含该插件的规则占用、默认指令组不是 `default` 或结构异常，
同步器会记录错误而不会覆盖整条规则。其他 ID 已绑定同一插件时，
APISIX 会拒绝重复创建，请先在 UI 中核对。
同步器使用现有 Admin Secret，密钥本身有管理权限，需限制该脚本 ConfigMap
和规则 ConfigMap 的写权限。它不挂载 Kubernetes Token。

请求失败将重试；缺少标准 CRS Include 或重复设置引擎时不下发。
这不是完整 SecLang 语法检查，修改规则应先运行本地测试并检查网关日志。
回滚时还原 Git 中对应的规则文件，等待重新同步。

```sh
# 本地预览，不修改集群
helm template apisix . -n apisix -s templates/coraza-rules.yaml
# 发布后核对实际挂载
kubectl -n apisix exec ds/apisix -c apisix -- ls -l /usr/local/apisix/conf/coraza/
```

## Alternative rollout with the Ingress Controller

Only for ADC deployments: disable `apisix.wasm.coraza.sync.enabled` first.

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

Run `bash tests/coraza-sync-smoke.sh` to verify creation, recovery and scoped PATCH against isolated
APISIX and etcd. Run `bash tests/coraza-smoke.sh` with Docker, Helm, jq and Mike Farah yq v4.
The script exercises a local standalone gateway without contacting Kubernetes.
It enables the commented examples in a temporary chart copy, checks the
mounted files against the rendered directives, and tests a benign request,
a CRS scanner User-Agent, a custom request header and a synthetic form marker.
After Fleet deployment, check the actual release (example namespace and name):

```sh
kubectl -n apisix rollout status daemonset/apisix
kubectl -n apisix logs -l app.kubernetes.io/name=apisix -c coraza-sync --tail=20 --prefix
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
