#!/usr/bin/env bash
###############################################################################
# 本地构建 RocketMQ 信创镜像（统信 UOS Server 20 / 银河麒麟 V11）
#
# 用法：
#   ./build.sh                          # 当前架构，uos + kylin 都建
#   ./build.sh uos                      # 只建 UOS
#   VARIANT=kylin ARCH=arm64 ./build.sh # 指定变体与架构
#   VERSION=5.5.1 TAG=my/rocketmq ./build.sh
#   PUSH=1 REGISTRY=ghcr.io/blueapple168 ./build.sh
#
# 环境变量：
#   VARIANT      uos | kylin | both（默认 both）
#   ARCH         amd64 | arm64 | both（默认当前机器架构）
#   VERSION      覆盖 versions.env 里的版本
#   REGISTRY     仓库前缀（默认 ghcr.io/blueapple168）
#   IMAGE_NAME   镜像名（默认 rocketmq）
#   TAG_PREFIX   额外 tag 前缀，便于本地区分实验镜像
#   PUSH         1 = 构建后推送
#   NO_CACHE     1 = 不用构建缓存
#   BUILD_DATE   setuptools 版本标识用的日期，默认当天（YYYY.MM.DD）
#   MIRROR       RocketMQ 发行包源，留空用官方双源（dlcdn -> archive）
#   UOS_BASE / KYLIN_BASE  覆盖基础镜像
###############################################################################
set -euo pipefail

cd "$(dirname "$0")"

# ---- 默认值 ----
VARIANT_IN="${VARIANT:-${1:-both}}"
ARCH_IN="${ARCH:-}"
VERSION_IN="${VERSION:-}"
REGISTRY="${REGISTRY:-ghcr.io/blueapple168}"
IMAGE_NAME="${IMAGE_NAME:-rocketmq}"
TAG_PREFIX="${TAG_PREFIX:-}"
PUSH_IN="${PUSH:-0}"
NO_CACHE_IN="${NO_CACHE:-0}"
BUILD_DATE_IN="${BUILD_DATE:-}"
# 可选：内网/自建 RocketMQ 发行包镜像源，留空则用官方 dlcdn -> archive 双源
MIRROR_IN="${MIRROR:-}"
UOS_BASE="${UOS_BASE:-ghcr.io/blueapple168/uos-server-20-1070a:latest}"
KYLIN_BASE="${KYLIN_BASE:-cr.kylinos.cn/kylin/kylin-server-minimal:v11-2503}"

# ---- 读版本表 ----
declare -A VER=()
while IFS='=' read -r k v; do
  k="${k//[[:space:]]/}"; v="${v//[[:space:]]/}"
  [ -z "$k" ] && continue
  case "$k" in \#*) continue ;; esac
  VER["$k"]="$v"
done < versions.env

SERIES="$(printf '%s\n' "${!VER[@]}" | sort -V | tail -1)"
VERSION="${VERSION_IN:-${VER[$SERIES]:-}}"
if [ -z "$VERSION" ]; then
  echo "ERROR: versions.env 里没有版本号，也没给 VERSION" >&2
  exit 1
fi
SERIES="${VERSION%.*}"

# ---- 架构 ----
case "$(uname -m)" in
  x86_64|amd64) HOST_ARCH="amd64" ;;
  aarch64|arm64) HOST_ARCH="arm64" ;;
  *) HOST_ARCH="amd64" ;;
esac
ARCH_IN="${ARCH_IN:-$HOST_ARCH}"
case "$ARCH_IN" in
  both)      ARCH_LIST="amd64 arm64" ;;
  amd64|arm64) ARCH_LIST="$ARCH_IN" ;;
  *) echo "ERROR: ARCH 只接受 amd64 / arm64 / both，收到 $ARCH_IN" >&2; exit 1 ;;
esac

case "$VARIANT_IN" in
  both)        VARIANT_LIST="uos kylin" ;;
  uos|kylin)   VARIANT_LIST="$VARIANT_IN" ;;
  *) echo "ERROR: VARIANT 只接受 uos / kylin / both，收到 $VARIANT_IN" >&2; exit 1 ;;
esac

BUILD_DATE_IN="${BUILD_DATE_IN:-$(date +%Y.%m.%d)}"

echo "================================================================"
echo " RocketMQ ${VERSION}（系列 ${SERIES}）"
echo " 变体 : ${VARIANT_LIST}"
echo " 架构 : ${ARCH_LIST}"
echo " 日期 : ${BUILD_DATE_IN}"
echo " 源   : ${MIRROR_IN:-官方双源（dlcdn -> archive）}"
echo "================================================================"

base_of() {
  case "$1" in
    uos)   echo "$UOS_BASE" ;;
    kylin) echo "$KYLIN_BASE" ;;
  esac
}

BUILD_ARGS=()
[ "$NO_CACHE_IN" = "1" ] && BUILD_ARGS+=(--no-cache)

for variant in $VARIANT_LIST; do
  for arch in $ARCH_LIST; do
    case "$arch" in
      amd64) platform="linux/amd64" ;;
      arm64) platform="linux/arm64" ;;
    esac

    img="${REGISTRY}/${IMAGE_NAME}:${TAG_PREFIX}${VERSION}-${variant}-${arch}"
    echo
    echo "----> 构建 ${img}（${platform}）"

    docker buildx build \
      --platform "$platform" \
      -f dockerfiles/rocketmq.Dockerfile \
      --build-arg "BASE_IMAGE=$(base_of "$variant")" \
      --build-arg "ROCKETMQ_VERSION=${VERSION}" \
      --build-arg "BUILD_DATE=${BUILD_DATE_IN}" \
      --build-arg "ROCKETMQ_MIRROR=${MIRROR_IN}" \
      "${BUILD_ARGS[@]}" \
      --load \
      -t "$img" \
      .

    if [ "$PUSH_IN" = "1" ]; then
      echo "----> 推送 ${img}"
      docker push "$img"
    fi
  done
done

# ---- 多架构合并 ----
if [ "$ARCH_IN" = "both" ] && [ "$PUSH_IN" = "1" ]; then
  for variant in $VARIANT_LIST; do
    for tag in "${TAG_PREFIX}${VERSION}-${variant}" "${TAG_PREFIX}${SERIES}-${variant}"; do
      echo
      echo "----> 合并多架构 ${REGISTRY}/${IMAGE_NAME}:${tag}"
      docker buildx imagetools create \
        -t "${REGISTRY}/${IMAGE_NAME}:${tag}" \
        "${REGISTRY}/${IMAGE_NAME}:${TAG_PREFIX}${VERSION}-${variant}-amd64" \
        "${REGISTRY}/${IMAGE_NAME}:${TAG_PREFIX}${VERSION}-${variant}-arm64"
    done
  done
fi

echo
echo "================================================================"
echo " 完成"
for variant in $VARIANT_LIST; do
  for arch in $ARCH_LIST; do
    echo "   ${REGISTRY}/${IMAGE_NAME}:${TAG_PREFIX}${VERSION}-${variant}-${arch}"
  done
done
echo "================================================================"
