# myk8s：通过 Admin UI 管理 APISIX

使用 traditional + etcd。同一组网关提供业务 HTTP 和内置管理界面。
停用 Ingress Controller 及其 ADC 后，Kubernetes 服务发现仍独立运行。
仅 Coraza 全局规则的默认指令数组由[挂载文件自动同步](coraza.md)，不要在 UI 中长期维护该数组。
UI 通过同源 Admin API 保存配置，不能关掉该 API。持有密钥且来源在白名单
内的客户端仍可直接调用它。

## 发布前

1. 核对当前 Mac 到节点的源 IP。若不是 `192.168.139.3`，更新
   `apisix.admin.allow.ipList` 中的工作站 /32，不要向所有地址开放。
2. 在已有的 `apisix` 命名空间首次创建 Secret，再推送 Fleet 分支。
   命令只用于首次创建，不会覆盖已有 Secret。不要提交密钥。

```sh
kubectl --context myk8s -n apisix create secret generic apisix-admin-credentials \
  --from-file=admin=<(openssl rand -hex 32 | tr -d '\n') \
  --from-file=viewer=<(openssl rand -hex 32 | tr -d '\n')
```

3. 记录当前路由、上游和全局规则，按需备份 etcd。旧的 `waf.test`
   ApisixRoute 和 Coraza 全局规则不再由控制器同步；发布后在 UI 中核对
   实际数据。不要假设关闭控制器会清空 etcd。单独创建的 Traefik Ingress
   不受本 Chart 管理，确认不再使用后另行移除。

## 验证

```sh
kubectl --context myk8s -n apisix rollout status ds/apisix
kubectl --context myk8s -n apisix get svc,deploy,pod -o wide
curl --noproxy '*' -i http://192.168.139.143:31180/ui/
curl --noproxy '*' -i -H 'Host: waf.test' http://192.168.139.143:31441/
```

Gateway 使用 Cluster，可通过任意节点访问，但可能丢失客户端源 IP。
Admin 使用 Local，仅访问有就绪网关 Pod 的 worker，不能用 master。
在可信本地网络打开 `http://<worker-ip>:31180/ui/`。macOS 可用以下命令
将登录密钥放入剪贴板，登录后清空剪贴板。不要在不可信网络上通过 HTTP 发送密钥。

```sh
kubectl --context myk8s -n apisix get secret apisix-admin-credentials -o jsonpath='{.data.admin}' | base64 -D | pbcopy
```

本地验证：`bash tests/admin-ui-smoke.sh` 使用临时 etcd、随机测试密钥和回环网络，
不发布宿主机端口；测试中禁用 Kubernetes 服务发现和 Wasm。
