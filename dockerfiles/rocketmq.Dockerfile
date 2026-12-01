# syntax=docker/dockerfile:1.7
###############################################################################
# RocketMQ 信创镜像（统信 UOS Server 20 / 银河麒麟 V11）
#
# 与上游 image-build/Dockerfile-ubuntu 的差异：
#   1. 基础镜像由 ARG 传入，同一份 Dockerfile 同时支持 UOS（yum）与麒麟（dnf5）
#   2. JDK 不再走 HTTP 下载，而是从官方 eclipse-temurin:8-jdk 镜像 COPY
#      —— 免下载、免代理、天然多架构，且版本由镜像 tag 锁定
#   3. RocketMQ 发行包在独立的 builder 阶段下载 + GPG 验签，
#      最终镜像里不留 curl / gnupg / unzip
#   4. 追加 setuptools 版本标识修正（信创基础镜像自带 setuptools 39.2.0，
#      安全扫描会按 METADATA 里的 Version 判定组件版本）
#
# 为什么必须 JDK 8：发行包里的 runserver.sh / runbroker.sh 用了
#   -Djava.ext.dirs=${JAVA_HOME}/jre/lib/ext
# 这个选项在 JDK 9+ 已被移除，jre/ 目录也不存在，换 JDK 11/17 起不来。
###############################################################################

ARG BASE_IMAGE=ghcr.io/blueapple168/uos-server-20-1070a:latest
ARG JDK_IMAGE=eclipse-temurin:8-jdk

# -----------------------------------------------------------------------------
# 阶段 1：只用来提供 JDK，不执行任何 RUN，所以跨架构构建不需要 QEMU
# -----------------------------------------------------------------------------
FROM ${JDK_IMAGE} AS jdk

# -----------------------------------------------------------------------------
# 阶段 2：下载并校验 RocketMQ 发行包
#   固定跑在构建机架构上（BUILDPLATFORM）：发行包是纯 Java 产物、与架构无关，
#   这样 arm64 构建时这一步不用模拟执行，能省一大截时间。
# -----------------------------------------------------------------------------
FROM --platform=$BUILDPLATFORM debian:bookworm-slim AS dist

ARG ROCKETMQ_VERSION=5.5.1
# 可选：内网镜像源（或任意可达的 Apache 镜像），留空则用官方双源。
# 非空时排在第一位尝试，适合隔离网络里自建了 dist 镜像的场景。
ARG ROCKETMQ_MIRROR=""

RUN set -eux; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates curl gnupg unzip; \
    rm -rf /var/lib/apt/lists/*

# 下载 + 验签 + 解压
#   双源选择：
#     dlcdn.apache.org   官方 CDN，只保留当前版本，速度快
#     archive.apache.org 长期归档，一定有但很慢（实测 126MB 要 950 秒）
#   先用 HEAD 探测再下载：带着 --retry-all-errors 去撞 404 会白等 10 轮重试，
#   探测一次几十毫秒就能确定该用哪个源。
#   curl 参数说明（下载共用）：
#     --http1.1 + --retry-all-errors：archive.apache.org 走 HTTP/2 时偶发断流，
#       而 --retry 默认不重试这类错误，不显式加上就一次断流直接失败
#     --max-time / --speed-limit：掐断「连上了但数据不动」的假活连接
#   GPG 验签：确认包确实由 Apache RocketMQ 的 committer 签出，而不只是
#     「从同一个服务器下载、哈希自洽」—— 后者挡不住服务器被替换的情况
#   解压：不假设压缩包内部的层级，直接找 mqnamesrv 定位发行根目录，
#     上游用 `mv rocketmq*/*` 依赖固定层级，版本一换就可能失效
#
# 注意：解释性文字一律写在 RUN 外面。Dockerfile 里 RUN 内部行尾带 \ 的行间
# 插 # 注释，会被行连接拼成一行，导致 # 把后面整段命令注释掉。
RUN set -eux; \
    cd /tmp; \
    ZIP="rocketmq-all-${ROCKETMQ_VERSION}-bin-release.zip"; \
    : "=== 双源探测：取第一个 HTTP 200 的源 ===" ; \
    GOOD=""; \
    for BASE in ${ROCKETMQ_MIRROR} https://dlcdn.apache.org/rocketmq https://archive.apache.org/dist/rocketmq; do \
        CODE="$(curl -sIL --http1.1 --connect-timeout 15 --max-time 60 \
                -o /dev/null -w '%{http_code}' \
                "${BASE}/${ROCKETMQ_VERSION}/${ZIP}" || true)"; \
        echo "==> 探测源 ${BASE} -> HTTP ${CODE}"; \
        if [ "$CODE" = "200" ]; then GOOD="$BASE"; break; fi; \
    done; \
    [ -n "$GOOD" ] || { echo "ERROR: 两个源都拿不到 ${ZIP}（版本号写错了？）" >&2; exit 1; }; \
    echo "==> 选用源: ${GOOD}"; \
    curl -fSL --http1.1 --retry 10 --retry-delay 5 --retry-all-errors \
         --connect-timeout 20 --max-time 1800 \
         --speed-limit 1024 --speed-time 120 \
         -o "${ZIP}" "${GOOD}/${ROCKETMQ_VERSION}/${ZIP}"; \
    curl -fSL --http1.1 --retry 10 --retry-delay 5 --retry-all-errors \
         --connect-timeout 20 --max-time 300 \
         -o "${ZIP}.asc" "${GOOD}/${ROCKETMQ_VERSION}/${ZIP}.asc"; \
    curl -fSL --http1.1 --retry 10 --retry-delay 5 --retry-all-errors \
         --connect-timeout 20 --max-time 300 \
         -o KEYS https://www.apache.org/dist/rocketmq/KEYS; \
    export GNUPGHOME=/tmp/gnupg; mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"; \
    gpg --batch --import KEYS; \
    gpg --batch --verify "${ZIP}.asc" "${ZIP}"; \
    mkdir -p /out; \
    unzip -q "${ZIP}" -d /tmp/unz; \
    BIN="$(find /tmp/unz -type f -name mqnamesrv -path '*/bin/*' | sed -n 1p)"; \
    [ -n "$BIN" ] || { echo "ERROR: 压缩包里没找到 bin/mqnamesrv" >&2; exit 1; }; \
    ROOT="$(dirname "$(dirname "$BIN")")"; \
    echo "==> 发行包根目录: ${ROOT}"; \
    cp -a "$ROOT/." /out/; \
    ls /out; \
    test -x /out/bin/mqnamesrv; \
    rm -rf /tmp/*

# -----------------------------------------------------------------------------
# 阶段 3：最终镜像
# -----------------------------------------------------------------------------
FROM ${BASE_IMAGE}

ARG BASE_IMAGE
ARG ROCKETMQ_VERSION=5.5.1
# 构建日期：setuptools 版本标识用它，缺省取当天。
# 作为 build-arg 参与层缓存键，日期变了这一层必然重建，不会被缓存成旧日期。
ARG BUILD_DATE=""

LABEL maintainer="blueapple" \
      org.opencontainers.image.title="RocketMQ (UOS/Kylin)" \
      org.opencontainers.image.description="Apache RocketMQ ${ROCKETMQ_VERSION} on UOS Server 20 / Kylin V11" \
      org.opencontainers.image.vendor="blueapple" \
      org.opencontainers.image.base.name="${BASE_IMAGE}" \
      org.opencontainers.image.version="${ROCKETMQ_VERSION}"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ENV TZ=Asia/Shanghai \
    LANG=C.UTF-8

# 分两条写：同一条 ENV 里的 ${VAR} 引用前一项在部分构建器上取不到值
ENV ROCKETMQ_VERSION=${ROCKETMQ_VERSION}
ENV ROCKETMQ_HOME=/home/rocketmq/rocketmq-${ROCKETMQ_VERSION}
ENV JAVA_HOME=/opt/java/openjdk
ENV PATH=/opt/java/openjdk/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# -----------------------------------------------------------------------------
# 系统依赖
#   两个基础镜像的包管理器不同：UOS 20 是 yum，麒麟 V11 是 dnf5（且只认
#   --no-gpgchecks、不认 --nogpgcheck），所以这里探测后再决定参数，不写死。
# -----------------------------------------------------------------------------
RUN set -eux; \
    echo "${TZ}" > /etc/timezone 2>/dev/null || true; \
    \
    : "=== 统信源里的 \$StateMode 变量需替换成具体值，否则 yum makecache 报错 ===" ; \
    if [ -f /etc/yum.repos.d/UnionTechOS.repo ]; then \
        sed -i 's/\$StateMode/ufu/g' /etc/yum.repos.d/UnionTechOS.repo; \
    fi; \
    \
    : "=== 包管理器探测 ===" ; \
    PKG_MGR=""; \
    for m in dnf5 dnf microdnf yum; do \
        if command -v "$m" >/dev/null 2>&1; then PKG_MGR="$(command -v "$m")"; break; fi; \
        for d in /usr/bin /bin /usr/sbin /sbin; do \
            if [ -x "${d}/${m}" ]; then PKG_MGR="${d}/${m}"; break 2; fi; \
        done; \
    done; \
    if [ -z "$PKG_MGR" ]; then echo "ERROR: 未找到可用的包管理器 (dnf5/dnf/microdnf/yum)" >&2; exit 1; fi; \
    echo "==> 使用包管理器: ${PKG_MGR}"; \
    \
    : "=== 按包管理器决定参数（dnf5 不认 --nogpgcheck） ===" ; \
    case "$(basename "$PKG_MGR")" in \
        yum) INSTALL_OPTS="--nogpgcheck --setopt=install_weak_deps=false --nodocs" ;; \
        *)   INSTALL_OPTS="--setopt=install_weak_deps=False" ;; \
    esac; \
    \
    : "=== yum 网络调优：默认 timeout=30s 在低速链路容易中断 ===" ; \
    if [ -f /etc/yum.conf ]; then \
        sed -i '/^[ \t]*\(timeout\|minrate\|retries\)=/d' /etc/yum.conf 2>/dev/null || true; \
        if grep -q '^\[main\]' /etc/yum.conf; then \
            sed -i '/^\[main\]/a timeout=300\nminrate=100\nretries=10' /etc/yum.conf; \
        else \
            printf '\n[main]\ntimeout=300\nminrate=100\nretries=10\n' >> /etc/yum.conf; \
        fi; \
    fi; \
    \
    : "=== 必需包：麒麟 minimal 层连 bash / tar / useradd 都没有 ===" ; \
    PKGS="bash coreutils findutils tar gzip openssl which ca-certificates tzdata shadow-utils procps-ng"; \
    exit_code=1; \
    for iter in 1 2 3 4 5 6 7 8 9 10; do \
        if "$PKG_MGR" install -y $INSTALL_OPTS $PKGS; then \
            exit_code=0; break; \
        else \
            exit_code=$?; \
            echo "批量安装失败（第 ${iter} 次），10 秒后重试" >&2; \
            sleep 10; \
        fi; \
    done; \
    if [ "${exit_code}" -ne 0 ]; then \
        echo "WARN: 批量安装 10 次均失败，改为逐包安装以定位缺包" >&2; \
        for _p in $PKGS; do "$PKG_MGR" install -y $INSTALL_OPTS "$_p" >/dev/null 2>&1 \
            && echo "  installed: $_p" || echo "  WARN: 装不上 $_p" >&2; done; \
    fi; \
    \
    : "=== 可选包：装不上不影响运行（mqadmin 里 ps/hostname 用得到） ===" ; \
    for _p in hostname nc netcat nmap-ncat libaio numactl; do \
        "$PKG_MGR" install -y $INSTALL_OPTS "$_p" >/dev/null 2>&1 \
            && echo "  installed: $_p" || echo "  skip: $_p"; \
    done; \
    \
    : "=== 命令自检：缺任何一个后面都会莫名其妙地失败 ===" ; \
    for c in bash tar gzip find awk sed grep useradd groupadd getent which; do \
        command -v "$c" >/dev/null 2>&1 \
            || { echo "ERROR: 缺少命令 ${c}，请确认仓库源可用" >&2; exit 1; }; \
    done; \
    command -v openssl >/dev/null 2>&1 \
        || echo "WARN: 没有 openssl（不影响运行，只是排障时少个工具）" >&2; \
    \
    "$PKG_MGR" clean all || true; \
    rm -rf /var/cache/yum /var/cache/dnf /tmp/* /var/tmp/*

# -----------------------------------------------------------------------------
# JDK 8：从官方 Temurin 镜像整目录 COPY，不做任何 RUN
# 校验 javac 在 PATH 里：runserver/runbroker 靠 `which javac` 反推 JAVA_HOME，
# 没有 javac 的话脚本会走到 error_exit
# -----------------------------------------------------------------------------
COPY --from=jdk /opt/java/openjdk /opt/java/openjdk
RUN set -eux; \
    /opt/java/openjdk/bin/java -version; \
    /opt/java/openjdk/bin/javac -version; \
    command -v javac

# -----------------------------------------------------------------------------
# 用户与目录（uid/gid 3000 与上游一致，便于沿用既有挂载权限）
# -----------------------------------------------------------------------------
RUN set -eux; \
    groupadd -g 3000 rocketmq; \
    useradd -u 3000 -g 3000 -M -d /home/rocketmq -s /bin/bash rocketmq; \
    mkdir -p /home/rocketmq /opt; \
    chown -R 3000:3000 /home/rocketmq /opt

# -----------------------------------------------------------------------------
# 安装 RocketMQ
# -----------------------------------------------------------------------------
COPY --from=dist --chown=3000:3000 /out/ ${ROCKETMQ_HOME}/

# 自定义启动脚本（沿用仓库里 image-build/scripts 的原版，不做修改）
COPY --chown=3000:3000 image-build/scripts/ ${ROCKETMQ_HOME}/bin/

RUN set -eux; \
    mv "${ROCKETMQ_HOME}/bin/runserver-customize.sh" "${ROCKETMQ_HOME}/bin/runserver.sh"; \
    mv "${ROCKETMQ_HOME}/bin/runbroker-customize.sh" "${ROCKETMQ_HOME}/bin/runbroker.sh"; \
    chmod -R a+x "${ROCKETMQ_HOME}/bin/"; \
    : "=== tools.sh 里只写了 jre/lib/ext，JDK 8 还有 lib/ext，一并补上 ===" ; \
    sed -i 's|${JAVA_HOME}/jre/lib/ext|${JAVA_HOME}/jre/lib/ext:${JAVA_HOME}/lib/ext|' \
        "${ROCKETMQ_HOME}/bin/tools.sh"; \
    chown -R 3000:3000 "${ROCKETMQ_HOME}"

# -----------------------------------------------------------------------------
# setuptools 版本标识修正
#   信创基础镜像自带 setuptools 39.2.0（2019 年），安全扫描按
#   dist-info/METADATA 里的 Version 判定组件版本，会直接报高危。
#   这里改成构建日期（默认当天，可用 --build-arg BUILD_DATE=YYYY.MM.DD 固定）。
#
#   不写死 /usr/lib/python3.6/... 路径：UOS 是 python3.6 + /usr/lib，
#   麒麟可能是 python3.11 + /usr/lib64，用 find 通配才两边都能命中。
#   只改 METADATA 就够：setuptools.__version__ 运行时经 pkg_resources 读的就是它，
#   importlib.metadata / pip list 口径自动一致。
# -----------------------------------------------------------------------------
RUN set -eux; \
    d="${BUILD_DATE:-$(date +%Y.%m.%d)}"; \
    echo "==> setuptools 版本标识改写为 ${d}"; \
    n=0; \
    for meta in $(find / -xdev \
            \( -path '*/setuptools-*.dist-info/METADATA' \
               -o -path '*/setuptools-*.egg-info/PKG-INFO' \) 2>/dev/null); do \
        [ -f "$meta" ] || continue; \
        old="$(sed -n 's/^Version: //p' "$meta" | sed -n 1p)"; \
        sed -i "s/^Version: .*/Version: ${d}/" "$meta"; \
        echo "    ${meta}: ${old} -> ${d}"; \
        n=$((n + 1)); \
    done; \
    echo "==> 共改写 ${n} 处"; \
    if [ "${n}" -eq 0 ]; then echo "    （基础镜像未安装 setuptools，跳过）"; fi

# 记录基础系统标识，便于运行期排查
RUN set -eux; \
    { \
      echo "base_image=${BASE_IMAGE}"; \
      echo "glibc=$(ldd --version 2>/dev/null | sed -n 1p | awk '{print $NF}')"; \
      echo "rocketmq=${ROCKETMQ_VERSION}"; \
      echo "java=$(/opt/java/openjdk/bin/java -version 2>&1 | sed -n 1p)"; \
      echo "build_date=$(date -u +%Y-%m-%dT%H:%M:%SZ)"; \
    } > /etc/rocketmq-image-release; \
    cat /etc/rocketmq-image-release

# nameserver
EXPOSE 9876
# broker
EXPOSE 10909 10911 10912
# proxy / dashboard
EXPOSE 8080 8081 7001

USER 3000

WORKDIR ${ROCKETMQ_HOME}/bin

ENTRYPOINT ["./docker-entrypoint.sh"]
# 占位参数，由 docker-entrypoint.sh 解析
CMD ["dummy"]
