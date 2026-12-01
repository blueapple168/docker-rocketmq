# rocketmq-ha Helm Chart

Apache RocketMQ 5.x 信创镜像（统信 UOS Server 20 / 银河麒麟 V11）的 Helm chart。
部署 nameserver + broker，默认开启 ACL 2.0 密码认证，可选 TLS 加密传输。

```bash
helm install rmq . -n mq --create-namespace
```

## 前置条件

镜像必须来自本仓库 `dockerfiles/rocketmq.Dockerfile`，默认指向内网仓库：

```
mcr.dev.mop.cnpc:8443/library/rocketmq:5.5.1-uos
```

**不能直接用上游 `apache/rocketmq` 镜像** —— 目录结构、uid、启动脚本都不一样，
chart 会在渲染期直接 `fail` 掉这种配置。

内网仓库需要认证时先建好 imagePullSecret：

```bash
kubectl -n mq create secret docker-registry mcr-cred \
  --docker-server=mcr.dev.mop.cnpc:8443 \
  --docker-username=<user> --docker-password=<pass>

helm install rmq . -n mq --set imagePullSecrets[0].name=mcr-cred
```

## 部署了什么

| 资源 | 说明 |
|---|---|
| `Deployment/<fullname>-nameserver` | 无状态，默认 2 副本 |
| `Service/<fullname>-nameserver` | 9876，客户端 namesrvAddr 填这个 |
| `StatefulSet/<fullname>-broker` | 默认 2 副本，每个是独立的 master（brokerName 各不相同） |
| `Service/<fullname>-broker-headless` | 稳定 DNS，StatefulSet 用 |
| `Service/<fullname>-broker` | 10911，同命名空间内调试用 |
| `ConfigMap/<fullname>-broker-config` | 每副本一份 `broker.conf` + `tools.yml` |
| `ConfigMap/<fullname>-nameserver-config` | `namesrv.conf` |
| `Secret/<fullname>-acl` | ACL 管理员账号密码 |
| `Secret/<fullname>-tls-ca` | 仅 TLS 开启时，自签 CA |
| `ConfigMap/<fullname>-tls` | 仅 TLS 开启时，`tls.properties` + 证书初始化脚本 |

## JVM 内存：按容器 limit 动态计算

不写死 `-Xmx`，全部按 `resources.limits.memory` 的百分比算，改 limit 就等于改堆。

```yaml
broker:
  resources:
    limits:
      memory: 8Gi          # 改这里
  jvm:
    initialRAMPercentage: 50.0
    maxRAMPercentage: 70.0
    directMemoryPercentage: 20.0
```

渲染结果（8Gi limit）：

```
-XX:InitialRAMPercentage=50.0 -XX:MaxRAMPercentage=70.0 -XX:MaxDirectMemorySize=1717986918
```

JDK 8u191+ 起 JVM 自动读 cgroup 的 memory limit（`UseContainerSupport` 默认开），
所以 `MaxRAMPercentage` 能正确按容器 limit 算堆。本镜像的 JDK 是 8u514，满足要求。

### 为什么还要单独算 `MaxDirectMemorySize`

这是 RocketMQ 特有的坑：**JDK 8 里不设 `MaxDirectMemorySize` 时，它默认等于最大堆**。
broker 重度使用 DirectByteBuffer，如果堆取 75%、直接内存又默认 75%，
两者相加就是 150% limit，高负载必被 OOMKilled。

所以 chart 把 `resources.limits.memory` 换算成字节，再乘 `directMemoryPercentage`
显式写进 `-XX:MaxDirectMemorySize`。支持的写法：`8Gi` / `8192Mi` / `8G` / 纯字节。

`maxRAMPercentage + directMemoryPercentage` 超过 95 时渲染期直接报错，
留出 Metaspace / 线程栈 / CodeCache 的空间。

想写死绝对值就设 `broker.jvm.directMemorySize: "2g"`，优先于百分比。

## 认证（ACL 2.0）

默认开启。RocketMQ **5.3.3 起 ACL 1.0 已被移除**，本 chart 只实现 ACL 2.0：

```
authenticationEnabled=true
authenticationProvider=...DefaultAuthenticationProvider
authenticationMetadataProvider=...LocalAuthenticationMetadataProvider
initAuthenticationUser={"username":"rocketmq","password":"<随机24位>"}
innerClientAuthenticationCredentials={"accessKey":"rocketmq","secretKey":"<同上>"}
```

密码默认值已内置在 `values.yaml`：`auth.password`（20 位，含大小写字母、数字和
特殊字符 `%` `!`）。生产环境请改成自己的。留空则自动生成 24 位随机串并写入 Secret，
`upgrade` 时通过 `lookup` 复用，不会每次换。

取密码：

```bash
kubectl -n mq get secret rmq-rocketmq-ha-acl -o jsonpath='{.data.password}' | base64 -d; echo
```

客户端必须带凭据：

```java
producer.setSessionCredentials(new SessionCredentials("rocketmq", "<password>"));
```

轮换密码（会触发 broker 滚动重启）：

```bash
helm upgrade rmq . -n mq --reuse-values --set auth.password='<新密码>'
```

## TLS

```bash
helm install rmq . -n mq --set tls.enabled=true
```

默认只加密不校验客户端（`clientAuth: none`）。要双向认证设 `tls.clientAuth=require`。

### 证书怎么来的

Helm 只生成 **CA**（`genCA`，有效期 `tls.validityDays`，默认 36500 天 = 100 年），
服务端证书由每个 Pod 的 initContainer 用自己的 openssl 现场签发。

为什么不直接用 Helm 的 `genSignedCert`：它产出 PKCS#1（`BEGIN RSA PRIVATE KEY`），
而 Netty 的 `SslContextBuilder` **只认 PKCS#8**，会报
`Input stream does not contain valid private key`。所以必须让 openssl 做
`pkcs8 -topk8` 转换。这样也顺带解决了另一件事：证书 SAN 能覆盖运行期才知道的
Pod IP（客户端是按 `brokerIP1` 连的）。

签出来的证书 SAN 包含：`localhost`、Pod 名、`<pod>.<headless-svc>.<ns>.svc`、
`<headless-svc>.<ns>.svc`、`.svc.cluster.local`、`127.0.0.1`、Pod IP，
以及 `tls.selfSigned.extraDnsNames` / `extraIpAddresses` 里配的项。

导出发给客户端：

```bash
kubectl -n mq get secret rmq-rocketmq-ha-tls-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > ca.crt
```

客户端 JVM 参数：

```
-Dtls.enable=true -Dtls.client.authServer=true -Dtls.test.mode.enable=false
-Dtls.config.file=/path/to/tlsclient.properties
```

`tlsclient.properties` 至少要有 `tls.client.trustCertPath=/path/to/ca.crt`。

### 自带证书

```bash
helm install rmq . -n mq --set tls.enabled=true \
  --set tls.existingSecret=my-rocketmq-certs
```

Secret 需要 `ca.crt` / `server.crt` / `server.key` 三个 key，
且 `server.key` 必须是 PKCS#8。

## 关键参数

| 参数 | 默认 | 说明 |
|---|---|---|
| `image.repository` | `mcr.dev.mop.cnpc:8443/library/rocketmq` | 内网仓库 |
| `image.tag` | `5.5.1-uos` | `-uos` / `-kylin` |
| `clusterName` | `DefaultCluster` | brokerClusterName |
| `nameserver.replicaCount` | `2` | |
| `broker.replicaCount` | `2` | 每个副本是独立 master |
| `broker.resources.limits.memory` | `8Gi` | JVM 按它算堆，**必填** |
| `broker.jvm.maxRAMPercentage` | `70.0` | 最大堆占比 |
| `broker.jvm.directMemoryPercentage` | `20.0` | 直接内存占比 |
| `broker.persistence.size` | `50Gi` | |
| `broker.persistence.storageClass` | `""` | 留空用默认 StorageClass |
| `auth.enabled` | `true` | ACL 2.0 |
| `auth.password` | `RmQ@2026%Secur3!Pass` | 20 位默认密码，留空则自动生成 |
| `tls.enabled` | `false` | |
| `tls.clientAuth` | `none` | `none` / `optional` / `require` |
| `tls.validityDays` | `36500` | 100 年 |

完整列表见 `values.yaml` 注释。

## 运维

```bash
# 看集群状态
kubectl -n mq exec -it rmq-rocketmq-ha-broker-0 -- \
  ./mqadmin clusterList -n rmq-rocketmq-ha-nameserver:9876

# tools.yml 已带好管理员凭据，不用额外传 accessKey/secretKey
```

broker 的 `broker.conf` 在 ConfigMap 里，每个副本一份（key 就是 Pod 名）。
改完配置执行 `helm upgrade` 会自动滚动（`checksum/config` 注解）。

## 已知限制

- **不做 master/slave 主从。** 每个 broker 副本是独立 master，`brokerName` 各不相同。
  需要主从或自动故障切换请用 DLedger / Controller 模式，本 chart 未实现。
- **不含 proxy 组件。** RocketMQ 5.x 的 gRPC 客户端需要 proxy，但 ACL 2.0 下
  proxy 需要额外配置（`enableAclRpcHookForClusterMode` 等），本 chart 未纳入。
  Java remoting 客户端直连 nameserver + broker 不受影响。
- **ACL 用户持久化。** `initAuthenticationUser` 只保证管理员账号在每次启动时存在。
  通过 `mqadmin createUser` 创建的业务用户是否跨重启保留，取决于 RocketMQ 本地
  元数据存储路径，本 chart 未做额外持久化。
- **服务端证书随 Pod 重启重新签发**（有效期仍是 100 年）。客户端校验的是 CA，
  不受影响；如果你要固定证书，用 `tls.existingSecret`。
