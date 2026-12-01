# RocketMQ 信创镜像（统信 UOS / 银河麒麟）

基于本仓库 `image-build/` 的上游构建逻辑改造，产出可运行在国产化操作系统上的
Apache RocketMQ 镜像。同一份 `dockerfiles/rocketmq.Dockerfile` 通过 `BASE_IMAGE`
参数同时支持两个变体。

## 镜像清单

| 镜像 tag | 基础系统 | RocketMQ | JDK | x86_64 | arm64 |
|---|---|---|---|---|---|
| `rocketmq:5.5.1-uos` | UOS Server 20（1070a） | 5.5.1 | Temurin 8 | ✅ | ✅ |
| `rocketmq:5.5.1-kylin` | 银河麒麟 V11（2503） | 5.5.1 | Temurin 8 | ✅ | ✅ |

`5.5.1-uos` 这类 tag 是多架构镜像，`docker pull` 按当前架构自动选择。
另有滚动 tag `5.5-uos` / `5.5-kylin`，指向该系列最新构建。

单架构的中间 tag 形如 `5.5.1-uos-amd64` / `5.5.1-uos-arm64`，由 CI 合并成多架构。

## 与上游 `image-build/Dockerfile-ubuntu` 的差异

| 项 | 上游 | 本方案 |
|---|---|---|
| 基础镜像 | 固定 `eclipse-temurin:8-jdk` | `ARG BASE_IMAGE`，UOS / 麒麟共用一份 Dockerfile |
| JDK 来源 | 基础镜像自带 | 从官方 `eclipse-temurin:8-jdk` **整目录 COPY**，免 HTTP 下载、天然多架构 |
| 包管理 | apt | 探测 `dnf5` / `dnf` / `microdnf` / `yum`，UOS 走 yum、麒麟走 dnf5 |
| 发行包校验 | GPG 验签 | 保持 GPG 验签，另外改成按 `bin/mqnamesrv` 定位发行根目录（不依赖压缩包层级） |
| setuptools | 不动 | 版本标识改写为构建日期（见下） |
| 启动脚本 | 自带 | 复用仓库里 `image-build/scripts/` 原版，未做修改 |

## 为什么必须是 JDK 8（而不是 17 / 21 / 25）

先澄清一个常见误解：**卡住的不是字节码**。RocketMQ 5.x 的编译目标是 `1.8`，
class 文件在 17/21/25 上都能正常加载。真正卡住的是发行包自带的启动脚本里那一堆
JDK 8 时代的 JVM 参数。

| 参数 | 出处 | 从哪个 JDK 起失效 |
|---|---|---|
| `-Djava.ext.dirs=${JAVA_HOME}/jre/lib/ext:...` | `runserver.sh` / `runbroker.sh` | **JDK 9**，扩展机制被 JEP 220 移除，启动器直接拒绝；`jre/` 目录也不存在 |
| `-verbose:gc -Xloggc:... -XX:+PrintGCDetails` | `runserver.sh` | **JDK 9**，JEP 158 用 `-Xlog` 取代 |
| `-XX:+PrintGCDateStamps` / `PrintGCApplicationStoppedTime` / `PrintAdaptiveSizePolicy`、`UseGCLogFileRotation` / `NumberOfGCLogFiles` / `GCLogFileSize` | `runbroker.sh` | **JDK 9** |
| `-XX:+UseConcMarkSweepGC` 及 `CMSCompactAtFullCollection` / `CMSInitiatingOccupancyFraction` / `CMSParallelRemarkEnabled` / `CMSClassUnloadingEnabled` / `-XX:-UseParNewGC` | `runserver.sh` | **JDK 14**，JEP 363 删除 CMS |
| `-XX:-UseBiasedLocking` | `runbroker.sh` | **JDK 18**（JDK 17 只是废弃警告） |

所以 JDK 11/17/21/25 都是**一启动就报错退出**，不是"能跑但不推荐"。

真要上高版本，需要把 `runserver.sh` / `runbroker.sh` / `tools.sh` 三份脚本的
JVM 参数整体重写：CMS 族换 G1、`-Xloggc` 换 `-Xlog:gc*:file=...:time,uptime,level,tags:filecount=5,filesize=30m`、
删掉 `java.ext.dirs`（依赖已在 `-cp` 的 `${BASE_DIR}/lib` 里）、
并给 Netty 补 `--add-opens java.base/java.nio=ALL-UNNAMED --add-opens java.base/sun.nio.ch=ALL-UNNAMED`。
这是一次有实质风险的改造，本仓库**不做**，保持与上游 `apache/rocketmq-docker`
一致的 JDK 8 路径（官方也只认证 JDK 8）。

另外 JDK 25 还有一层额外风险：`sun.misc.Unsafe` 内存访问自 JDK 24 起默认告警、
后续版本默认拒绝，Netty 4.1 会踩到。

镜像里装的是 **Temurin 8**，并且 `javac` 必须在 `PATH` 里 ——
脚本靠 `which javac` 反推 `JAVA_HOME`，找不到就 `error_exit`。

## setuptools 版本标识

信创基础镜像自带 `setuptools 39.2.0`（2019 年）。安全扫描（青藤云、天镜、Trivy 等）
按 `dist-info/METADATA` 里的 `Version:` 判定组件版本，会直接报高危。

构建时会把它改写成**构建日期**：

```dockerfile
ARG BUILD_DATE=""
RUN d="${BUILD_DATE:-$(date +%Y.%m.%d)}"; \
    for meta in $(find / -xdev \( -path '*/setuptools-*.dist-info/METADATA' \
                                 -o -path '*/setuptools-*.egg-info/PKG-INFO' \) 2>/dev/null); do \
        sed -i "s/^Version: .*/Version: ${d}/" "$meta"; \
    done
```

几个刻意的设计：

- **不写死 `/usr/lib/python3.6/...`**：UOS 是 python3.6 + `/usr/lib`，麒麟可能是
  python3.11 + `/usr/lib64`，用 `find` 通配才两边都能命中
- **日期动态**：CI 传 `date -u +%Y.%m.%d`，本地 `build.sh` 传本机日期，
  也可以用 `--build-arg BUILD_DATE=2026.12.01` 固定
- **`BUILD_DATE` 是 build-arg**，值一变该层必然重建，不会被 Docker 缓存成旧日期
- **只改 METADATA 就够**：`setuptools.__version__` 运行时经 `pkg_resources`
  读的就是这份 METADATA，`importlib.metadata` / `pip list` 口径自动一致
- 麒麟 minimal 层根本没装 setuptools，这一步会打印「跳过」

CI 里有一条断言：从最终镜像读这个值，必须等于 `BUILD_DATE`，否则判失败 ——
防止「改了中间层、最终镜像里还是 39.2.0」。

## 构建

### 本地

```bash
# 当前架构，uos + kylin 都建
./build.sh

# 只建 UOS，指定架构
VARIANT=uos ARCH=arm64 ./build.sh

# 推到自己的仓库
REGISTRY=ghcr.io/blueapple168 PUSH=1 ./build.sh

# 固定 setuptools 版本标识的日期
BUILD_DATE=2026.12.01 ./build.sh

# 走内网发行包源
MIRROR=https://mirror.internal/apache/rocketmq ./build.sh
```

依赖 `docker buildx`。跨架构构建需要 QEMU：

```bash
docker run --privileged --rm tonistiigi/binfmt --install arm64
```

### 发行包下载源

`dist` 阶段按顺序探测，取第一个返回 HTTP 200 的源：

| 顺序 | 源 | 说明 |
|---|---|---|
| 0 | `${ROCKETMQ_MIRROR}` | 可选，留空则跳过。隔离网络里自建了 dist 镜像时指向它 |
| 1 | `https://dlcdn.apache.org/rocketmq` | 官方 CDN，只保留当前版本，实测比归档快约 4 倍 |
| 2 | `https://archive.apache.org/dist/rocketmq` | 长期归档，一定有但很慢（126 MB 实测 950 秒） |

先发 `HEAD` 请求探测再下载 —— 带着 `--retry-all-errors` 直接撞 404 会白等 10 轮重试。
用内网源：

```bash
docker buildx build --build-arg ROCKETMQ_MIRROR=https://mirror.internal/apache/rocketmq ...
```

### GitHub Actions

`.github/workflows/build-rocketmq.yml`，push 到 `master` / `uos-kylin` 分支
（且改动了 `dockerfiles/**`、`image-build/scripts/**`、`versions.env`、`build.sh`
或 workflow 自身）时触发，也可以手动 `Run workflow`。

流水线：

1. **解析矩阵** —— 版本取 `versions.env`，变体 × 架构 = 4 个组合
2. **分架构构建** —— amd64 跑 `ubuntu-latest`，arm64 跑 `ubuntu-24.04-arm` 原生 runner
   （不用 QEMU 模拟，快且稳）
3. **冒烟测试**（每个架构镜像都跑，三步）
   - 镜像自检：`java -version` 必须是 1.8、`ROCKETMQ_VERSION` 必须匹配、
     `mqnamesrv` / `mqbroker` / `mqadmin` 必须可执行、setuptools 版本标识必须是构建日期
   - 起 nameserver + broker：等 `The Name Server boot success` 和 broker `boot success`
   - `mqadmin clusterList` 必须能看到 `DefaultCluster`
4. **合并多架构** —— `buildx imagetools create` 把 `-amd64` + `-arm64` 合成单 tag

只看 `docker build` 成功是不够的：JDK 版本不匹配、glibc 缺失这类问题都是启动才暴露。

手动跑一次只构建单架构、不推送：

```
Actions → RocketMQ 信创镜像构建 → Run workflow
  variants: uos
  arch: amd64
  push: false
```

### 上游版本自动跟踪

`.github/workflows/upstream-check.yml`，每周一 02:00 UTC（北京时间 10:00）跑一次：

```
查 apache/rocketmq 稳定 release
  -> 与 versions.env 比对
  -> 有更新则改写 versions.env 并提交
  -> 显式 dispatch build-rocketmq.yml
  -> 构建失败则 git revert 回滚 versions.env
```

规则：

| 场景 | 行为 |
|---|---|
| 已跟踪系列有新补丁（`5.5.1` → `5.5.2`） | 自动升级并构建 |
| 同 major 出现更新的系列（`5.5` → `5.6.0`） | 自动追加 `5.6=5.6.0` 并构建 |
| 跨 major（`6.0.0`） | **不自动加**，大版本可能改启动脚本，交人工判断 |
| 上游撤回了某个系列 | 保持现有版本不动，只打 WARN |
| 只有 prerelease / draft | 忽略 |

产物 tag 沿用构建流程的规则：新版本 `5.5.2` 会产出 `5.5.2-uos`、`5.5.2-kylin`，
同时把滚动别名 `5.5-uos`、`5.5-kylin` 指过去，旧版本 tag 保留不删。

几个设计上的坑，改这个文件前先看一眼：

- **提交完必须显式 dispatch。** GitHub 规定用 `GITHUB_TOKEN` 产生的 push 事件
  不会触发新 workflow run（防递归），只有 `workflow_dispatch` /
  `repository_dispatch` 例外。
- **构建失败必须回滚 `versions.env`。** 否则它停在一个"上游有、但镜像没建出来"
  的版本上，下周比对结果是"无变化"，再也不会重试 —— 静默失效。
- **`checkout` 必须 `fetch-depth: 0`。** 回滚用的是 `git revert HEAD`，浅克隆里
  没有 `HEAD^` 会直接失败。
- **`inputs` 在 schedule 触发时是空的**，`inputs.x == false` 会被强转成
  `0 == 0` 判为真，所以判断里要先挡一层 `github.event_name == 'workflow_dispatch'`。

手动跑：

```
Actions → RocketMQ 上游版本跟踪 → Run workflow
  dry_run: true          # 只检测，不提交不构建
  auto_add_series: false # 不自动追加新系列
```

## 运行

单机（nameserver + broker，容器网络互通）：

```bash
docker network create rmqnet

docker run -d --name rmqnamesrv --network rmqnet -p 9876:9876 \
  <镜像> nameserver

docker run -d --name rmqbroker --network rmqnet \
  -p 10909:10909 -p 10911:10911 -p 10912:10912 \
  -e NAMESRV_ADDR=rmqnamesrv:9876 \
  <镜像> broker -n rmqnamesrv:9876
```

验证：

```bash
docker exec rmqbroker sh -c 'cd $ROCKETMQ_HOME/bin && ./mqadmin clusterList -n rmqnamesrv:9876'
```

端口：

| 端口 | 用途 |
|---|---|
| 9876 | nameserver |
| 10909 / 10911 / 10912 | broker（VIP / 主端口 / HA） |
| 8080 / 8081 / 7001 | proxy / dashboard |

## Helm

`charts/rocketmq-ha/` 是配套的 Helm chart，详见 [charts/rocketmq-ha/README.md](charts/rocketmq-ha/README.md)。

```bash
helm install rmq charts/rocketmq-ha -n mq --create-namespace
```

- 部署 nameserver + broker，默认 2 + 2 副本
- 默认开启 ACL 2.0 密码认证（5.3.3 起 ACL 1.0 已移除），密码自动生成并落 Secret
- 可选 TLS：自签 CA 默认 100 年有效期，服务端证书由 Pod 用 openssl 签发（PKCS#8）
- JVM 内存按 `resources.limits.memory` 的百分比动态计算，不写死 `-Xmx`

```bash
# 带 TLS
helm install rmq charts/rocketmq-ha -n mq --create-namespace --set tls.enabled=true
```

## 目录

```
dockerfiles/rocketmq.Dockerfile     UOS / 麒麟共用的镜像定义
versions.env                       版本唯一来源
build.sh                           本地构建脚本
charts/rocketmq-ha/                   配套 Helm chart
.github/workflows/build-rocketmq.yml  CI 流水线
.github/workflows/upstream-check.yml  每周跟踪上游新版本并自动构建
image-build/                        上游原有构建方式（未改动）
image-build-ci/                     上游 CI 构建方式（未改动）
```

## 与上游行为的一处差异

上游 `Dockerfile-ubuntu` 里有一句 `RUN export JAVA_OPT=" -Duser.home=/opt"` ——
`RUN` 里 export 的变量不会保留到运行时，这行实际不起作用。本方案没有复制它，
所以 broker 的默认存储路径仍是 `${user.home}/store` = `/home/rocketmq/store`，
该目录归属 uid 3000，可正常写入。
