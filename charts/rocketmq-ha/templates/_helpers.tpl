{{/* ===========================================================================
   名称
   =========================================================================== */}}
{{- define "rocketmq.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "rocketmq.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "rocketmq.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* ===========================================================================
   标签
   =========================================================================== */}}
{{- define "rocketmq.labels" -}}
helm.sh/chart: {{ include "rocketmq.chart" . }}
{{ include "rocketmq.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: rocketmq
{{- with .Values.extraLabels }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{- define "rocketmq.selectorLabels" -}}
app.kubernetes.io/name: {{ include "rocketmq.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/* ===========================================================================
   组件名
   =========================================================================== */}}
{{- define "rocketmq.nameserver.fullname" -}}
{{- printf "%s-nameserver" (include "rocketmq.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "rocketmq.nameserver.headless" -}}
{{- printf "%s-nameserver-headless" (include "rocketmq.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "rocketmq.broker.fullname" -}}
{{- printf "%s-broker" (include "rocketmq.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "rocketmq.nameserver.selectorLabels" -}}
{{ include "rocketmq.selectorLabels" . }}
app.kubernetes.io/component: nameserver
{{- end -}}

{{- define "rocketmq.broker.selectorLabels" -}}
{{ include "rocketmq.selectorLabels" . }}
app.kubernetes.io/component: broker
{{- end -}}

{{/* ===========================================================================
   镜像与地址
   =========================================================================== */}}
{{- define "rocketmq.image" -}}
{{- printf "%s:%s" .Values.image.repository (toString .Values.image.tag) -}}
{{- end -}}

{{/*
  镜像内的 ROCKETMQ_HOME。

  Dockerfile 里是 /home/rocketmq/rocketmq-${ROCKETMQ_VERSION}，所以 mqadmin 读的
  tools.yml 在 ${ROCKETMQ_HOME}/conf/tools.yml，而不是 /home/rocketmq/conf/。
  volumeMounts.mountPath 不支持 $(ENV) 展开，只能在这里按 tag 反推版本号
  （tag 约定是 <version>-<uos|kylin>）。万一镜像改了目录布局，用
  values.rocketmqHome 覆盖。
*/}}
{{- define "rocketmq.home" -}}
{{- if .Values.rocketmqHome -}}
{{- .Values.rocketmqHome -}}
{{- else -}}
{{- $v := regexReplaceAll "-(uos|kylin)$" (toString .Values.image.tag) "" -}}
{{- printf "/home/rocketmq/rocketmq-%s" $v -}}
{{- end -}}
{{- end -}}

{{/*
  nameserver 地址列表（分号分隔），broker 与客户端都用它。

  为什么不能只给一个 ClusterIP：
    RocketMQ 的每个 nameserver 各自维护一份 broker 路由表，broker 启动时会
    向列表里**每一个** nameserver 注册。如果只给一个 Service 的 ClusterIP，
    kube-proxy 会把连接只转发到其中一个 Pod —— 结果是那个 nameserver 有路由，
    其余 nameserver 是空的。客户端一旦查到空的那个，就"找不到 broker"。
    这个现象很隐蔽：broker 日志显示 boot success，TCP 也通，就是 clusterList 空。

  所以 nameserver 必须是 StatefulSet（Pod 名稳定）+ headless Service，
  再把 pod-0 / pod-1 ... 的完整地址拼成列表。
*/}}
{{- define "rocketmq.nameserverAddr" -}}
{{- $h := include "rocketmq.nameserver.headless" . -}}
{{- $p := int .Values.nameserver.port -}}
{{- $base := include "rocketmq.nameserver.fullname" . -}}
{{- $ns := .Release.Namespace -}}
{{- $out := list -}}
{{- range $i := until (int .Values.nameserver.replicaCount) -}}
{{- $out = append $out (printf "%s-%d.%s.%s.svc:%d" $base $i $h $ns $p) -}}
{{- end -}}
{{- join ";" $out -}}
{{- end -}}

{{/* ===========================================================================
   Secret 名
   =========================================================================== */}}
{{- define "rocketmq.aclSecretName" -}}
{{- printf "%s-acl" (include "rocketmq.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "rocketmq.tlsCASecretName" -}}
{{- printf "%s-tls-ca" (include "rocketmq.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* 是否需要自签 CA：开了 TLS、开了 selfSigned、且没给 existingSecret */}}
{{- define "rocketmq.tlsSelfSigned" -}}
{{- if and .Values.tls.enabled .Values.tls.selfSigned.enabled (not .Values.tls.existingSecret) -}}
true
{{- end -}}
{{- end -}}

{{/* TLS 证书 Secret 名：优先用用户给的，否则用自签 CA 名 + 后缀 */}}
{{- define "rocketmq.tlsSecretForPods" -}}
{{- if .Values.tls.existingSecret -}}
{{- .Values.tls.existingSecret -}}
{{- else -}}
{{- printf "%s-server" (include "rocketmq.tlsCASecretName" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{/* ===========================================================================
   ACL 管理员密码

   ⚠️ 这个 helper 只允许在 templates/broker-config.yaml 里调用一次。
   首次安装时集群里还没有 Secret，lookup 取不到，每调用一次就会生成一个
   不同的随机密码 —— 在多个模板里各调一次会让 Secret、broker.conf、
   tools.yml 三处密码对不上，broker 起不来也连不上。
   其他模板（比如 NOTES.txt）请让用户自己 kubectl 读 Secret。
   =========================================================================== */}}
{{- define "rocketmq.aclPassword" -}}
{{- if .Values.auth.password -}}
{{- .Values.auth.password -}}
{{- else -}}
{{- $s := lookup "v1" "Secret" .Release.Namespace (include "rocketmq.aclSecretName" .) -}}
{{- if and $s $s.data (hasKey $s.data "password") -}}
{{- index $s.data "password" | b64dec -}}
{{- else -}}
{{- randAlphaNum 24 -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* ===========================================================================
   TLS CA

   同样只允许调用一次（templates/secret-tls-ca.yaml）。
   复用已存在的 Secret，避免 upgrade 换 CA 导致所有 Pod 证书失效。
   =========================================================================== */}}
{{- define "rocketmq.tlsCA" -}}
{{- $name := include "rocketmq.tlsCASecretName" . -}}
{{- $s := lookup "v1" "Secret" .Release.Namespace $name -}}
{{- if and $s $s.data (hasKey $s.data "ca.crt") (hasKey $s.data "ca.key") -}}
caCrt: {{ index $s.data "ca.crt" }}
caKey: {{ index $s.data "ca.key" }}
{{- else -}}
{{- $ca := genCA (toString .Values.tls.selfSigned.caCommonName) (int .Values.tls.validityDays) -}}
caCrt: {{ $ca.Cert | b64enc }}
caKey: {{ $ca.Key | b64enc }}
{{- end -}}
{{- end -}}

{{/* ===========================================================================
   K8s 内存容量转字节

   支持 Ki/Mi/Gi/Ti（1024 进制）、K/M/G/T（1000 进制）与纯字节。
   用于把 resources.limits.memory 换算成 -XX:MaxDirectMemorySize 需要的字节数。
   =========================================================================== */}}
{{- define "rocketmq.memToBytes" -}}
{{- $q := toString . | trim -}}
{{- if not $q -}}
{{- fail "内存容量为空，无法换算（请设置 resources.limits.memory）" -}}
{{- end -}}
{{- $units := dict "Ki" 1024.0 "Mi" 1048576.0 "Gi" 1073741824.0 "Ti" 1099511627776.0 "K" 1000.0 "M" 1000000.0 "G" 1000000000.0 "T" 1000000000000.0 -}}
{{- $num := $q -}}
{{- $mult := 1.0 -}}
{{- range $u, $m := $units -}}
{{- if hasSuffix $u $q -}}
{{- $num = trimSuffix $u $q -}}
{{- $mult = $m -}}
{{- end -}}
{{- end -}}
{{- printf "%.0f" (mulf (float64 $num) $mult) -}}
{{- end -}}

{{/* ===========================================================================
   JVM 内存参数（按容器 limit 的百分比，符合 Java 容器最佳实践）

   入参 dict：
     jvm   组件自己的 jvm 配置块
     limit 该组件的 resources.limits.memory

   JDK 8u191+ 起 JVM 会读 cgroup 的 memory limit（UseContainerSupport 默认开），
   所以 -XX:MaxRAMPercentage 直接按容器 limit 算堆，不需要写死 -Xmx。

   为什么还要单独算 MaxDirectMemorySize：
     JDK 8 里不设它时默认等于最大堆。RocketMQ broker 重度使用 DirectByteBuffer，
     若堆取 75%、直接内存又默认 75%，两者相加就是 150% limit，高负载必被
     OOMKilled。所以这里按 limit 的百分比把直接内存也显式算出来。
   =========================================================================== */}}
{{- define "rocketmq.heapOpts" -}}
{{- $jvm := .jvm -}}
{{- $opts := list -}}
{{- $opts = append $opts (printf "-XX:InitialRAMPercentage=%.1f" (float64 $jvm.initialRAMPercentage)) -}}
{{- $opts = append $opts (printf "-XX:MaxRAMPercentage=%.1f" (float64 $jvm.maxRAMPercentage)) -}}
{{- if $jvm.directMemorySize -}}
{{- $opts = append $opts (printf "-XX:MaxDirectMemorySize=%s" (toString $jvm.directMemorySize)) -}}
{{- else if gt (float64 $jvm.directMemoryPercentage) 0.0 -}}
{{- $limitBytes := include "rocketmq.memToBytes" .limit -}}
{{- $directBytes := mulf (float64 $limitBytes) (divf (float64 $jvm.directMemoryPercentage) 100.0) -}}
{{- $opts = append $opts (printf "-XX:MaxDirectMemorySize=%.0f" $directBytes) -}}
{{- end -}}
{{- join " " $opts -}}
{{- end -}}

{{/* ===========================================================================
   TLS 相关的 JVM 参数

   RocketMQ 的服务端 TLS 开关属性名不统一：
     nameserver 读 tls.server.mode
     broker     读 org.apache.rocketmq.remoting.ssl.mode
   两者都要配合 -Dtls.config.file 指向 tls.properties。
   =========================================================================== */}}
{{- define "rocketmq.tlsJvmOpts" -}}
{{- if .Values.tls.enabled -}}
{{- $common := printf "-Dtls.enable=true -Dtls.test.mode.enable=false -Dtls.config.file=/home/rocketmq/tls/tls.properties" -}}
{{- if eq .component "nameserver" -}}
{{- printf "-Dtls.server.mode=enforcing %s" $common -}}
{{- else -}}
{{- printf "-Dorg.apache.rocketmq.remoting.ssl.mode=enforcing %s" $common -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* ===========================================================================
   TLS 初始化容器脚本

   为什么不用 Helm 的 genSignedCert 直接生成：
     Helm 产出的是 PKCS#1（BEGIN RSA PRIVATE KEY），而 Netty 的
     SslContextBuilder 只认 PKCS#8，会报
     "Input stream does not contain valid private key"。
   所以这里只让 Helm 生成 CA，服务端证书由 Pod 里的 openssl 签发并转 PKCS8。
   =========================================================================== */}}
{{- define "rocketmq.tlsInitScript" -}}
set -eu
D=/home/rocketmq/certs
mkdir -p "$D"
cd "$D"

echo "==> 生成服务端私钥与 CSR（CN=${POD_NAME}）"
openssl genrsa -out server_rsa.key 2048 2>/dev/null
openssl req -new -key server_rsa.key \
  -subj "/CN=${POD_NAME}/O=${CERT_ORG}/C=${CERT_COUNTRY}" -out server.csr

SAN="DNS:localhost,DNS:${POD_NAME}"
if [ -n "${HEADLESS_SVC}" ]; then
  SAN="${SAN},DNS:${POD_NAME}.${HEADLESS_SVC}.${POD_NAMESPACE}.svc,DNS:${HEADLESS_SVC}.${POD_NAMESPACE}.svc,DNS:${HEADLESS_SVC}.${POD_NAMESPACE}.svc.cluster.local"
fi
SAN="${SAN},IP:127.0.0.1"
# 客户端是按 brokerIP1（K8s 下就是 Pod IP）连的，证书必须覆盖这个 IP
if [ -n "${POD_IP}" ]; then
  SAN="${SAN},IP:${POD_IP}"
fi
if [ -n "${EXTRA_DNS}" ]; then
  for n in ${EXTRA_DNS}; do SAN="${SAN},DNS:${n}"; done
fi
if [ -n "${EXTRA_IPS}" ]; then
  for i in ${EXTRA_IPS}; do SAN="${SAN},IP:${i}"; done
fi

cat > san.cnf <<EOF
subjectAltName=${SAN}
extendedKeyUsage=serverAuth,clientAuth
basicConstraints=CA:FALSE
EOF

echo "==> 用 CA 签发，有效期 ${VALIDITY_DAYS} 天"
openssl x509 -req -in server.csr \
  -CA /ca/ca.crt -CAkey /ca/ca.key -CAcreateserial -CAserial ca.srl \
  -days "${VALIDITY_DAYS}" -extfile san.cnf -out server.crt

echo "==> 私钥转 PKCS#8（Netty 只认这个格式）"
if [ -n "${KEY_PASSWORD}" ]; then
  openssl pkcs8 -topk8 -v2 aes-256-cbc \
    -passout "pass:${KEY_PASSWORD}" -in server_rsa.key -out server.key
else
  openssl pkcs8 -topk8 -nocrypt -in server_rsa.key -out server.key
fi

cp /ca/ca.crt "$D/ca.crt"
rm -f server_rsa.key server.csr san.cnf
chmod 600 server.key
echo "==> 证书就绪："
ls -l "$D"
openssl x509 -in server.crt -noout -subject -issuer -dates
{{- end -}}
