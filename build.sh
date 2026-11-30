#!/bin/bash
# build.sh — 编译并组装 procd.app
#
# 为什么要打成 .app：
#   虽然 procd 的采集能力（进程表、HIDIdleTime、CGSession）都不需要任何 TCC 授权，
#   但「辅助功能/输入监控」这类权限将来若要用到，TCC 是按 bundle 身份记录的。
#   统一按 activityd 的方式打包，行为可预期，也让 LaunchServices 能正确索引。
#
# 为什么用自签名证书而不是 adhoc：
#   adhoc 签名时 TCC 按 cdhash 记授权，改一行代码重编译就失效。
#   固定证书下 TCC 记的是「bundle id + 证书」，重编译不用重新授权。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

BIN_NAME="procd"
# --no-sign：只编译打包，不做证书签名（CI 用）。
# CI runner 没有 GUI 会话，codesign 拿不到私钥会挂满 20 秒超时才降级 ——
# 白白慢 20 秒，而且日志里一堆吓人的报错。CI 不采数据、不需要 TCC，
# adhoc 足够验证「能打包」。
NO_SIGN=0
for a in "$@"; do
  case "$a" in
    --no-sign) NO_SIGN=1 ;;
    -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "✗ 不认识的参数: $a" >&2; exit 2 ;;
  esac
done

APP="$HERE/.build/$BIN_NAME.app"
MACOS_DIR="$APP/Contents/MacOS"
RES_DIR="$APP/Contents/Resources"
SIGN_ID="procd-dev"
CS_DIR="$HERE/.build/codesign"

echo "▸ 编译"
mkdir -p .build/cache .build/bin
# 源码拆成了多个文件（main.swift 只放入口和运行循环）。
# 用通配符而不是逐个列：加文件时不用改这里，也漏不掉。
# main.swift 这个文件名是 Swift 的约定 —— 顶层代码只允许出现在这里。
swiftc -O -swift-version 5 -module-cache-path .build/cache \
  -o ".build/bin/$BIN_NAME" Sources/procd/*.swift -lsqlite3

echo "▸ 组装 $APP"
rm -rf "$APP"
mkdir -p "$MACOS_DIR" "$RES_DIR"
cp ".build/bin/$BIN_NAME" "$MACOS_DIR/$BIN_NAME"
cp App/Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

if [ "$NO_SIGN" -eq 0 ]; then
if ! security find-identity -v -p codesigning 2>/dev/null | grep -q "$SIGN_ID"; then
  echo "▸ 首次运行：生成自签名证书 $SIGN_ID"
  mkdir -p "$CS_DIR"
  if [ ! -f "$CS_DIR/cert.pem" ]; then
    cat > "$CS_DIR/openssl.cnf" <<'CNF'
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = procd-dev
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
    openssl req -x509 -newkey rsa:2048 -nodes \
      -keyout "$CS_DIR/key.pem" -out "$CS_DIR/cert.pem" \
      -days 3650 -config "$CS_DIR/openssl.cnf" >/dev/null 2>&1
  fi
  # macOS 的 security 不认 OpenSSL 3 的默认 PKCS12 算法，必须用 legacy
  openssl pkcs12 -export -inkey "$CS_DIR/key.pem" -in "$CS_DIR/cert.pem" \
    -out "$CS_DIR/id.p12" -passout pass:procd -name "$SIGN_ID" -legacy 2>/dev/null \
    || openssl pkcs12 -export -inkey "$CS_DIR/key.pem" -in "$CS_DIR/cert.pem" \
       -out "$CS_DIR/id.p12" -passout pass:procd -name "$SIGN_ID" \
       -macalg sha1 -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES
  if ! security import "$CS_DIR/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
       -P procd -T /usr/bin/codesign -A >/dev/null 2>&1; then
    echo "  ⚠ 无法导入新证书（keychain 写入被拒，通常是沙箱限制）"
  fi
fi

# 挑选实际要用的签名身份：
#   1) 自己的 procd-dev
#   2) 本机已有的任何 *-dev 证书（比如 activityd-dev）—— 同为本地开发证书，
#      复用比退回 adhoc 好：TCC 记的是「bundle id + 证书」，重编译不会失效。
#   3) adhoc（最后手段：cdhash 会变，授权需重做）
if security find-identity -v -p codesigning 2>/dev/null | grep -q "$SIGN_ID"; then
  USE_ID="$SIGN_ID"
else
  USE_ID="$(security find-identity -v -p codesigning 2>/dev/null \
            | sed -n 's/.*"\(.*-dev\)".*/\1/p' | head -1)"
fi

if [ -n "${USE_ID:-}" ]; then
  echo "▸ 签名（${USE_ID}）"
  if [ "$USE_ID" != "$SIGN_ID" ]; then
    echo "  用的是已有的开发证书 ${USE_ID}（自己的 $SIGN_ID 没能导入）"
    echo "  这对功能没有影响 —— procd 不需要任何 TCC 授权。"
  fi
else
  echo "▸ 签名（adhoc）"
  USE_ID="-"
fi

# codesign 在拿不到 keychain 私钥时（沙箱、钥匙串被锁、证书只导了公钥）
# 会**无限等待**用户解锁 —— 实测挂 20 秒以上不返回。macOS 没有 timeout 命令，
# 所以自己实现：后台跑 + 轮询，超时就杀掉并退回 adhoc。
sign_with_timeout() {
  local id="$1" limit="$2"
  codesign --force --sign "$id" --identifier "local.procd" "$APP" >/tmp/procd-sign.$$ 2>&1 &
  local pid=$!
  local i=0
  while kill -0 "$pid" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge "$limit" ]; then
      kill -9 "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      echo "  ⚠ 签名超时（${limit}s）—— 证书私钥拿不到，通常是钥匙串被锁或沙箱限制"
      return 1
    fi
    sleep 1
  done
  wait "$pid"
  local rc=$?
  sed 's/^/  /' /tmp/procd-sign.$$
  rm -f /tmp/procd-sign.$$
  return $rc
}

if ! sign_with_timeout "$USE_ID" 20; then
  echo "▸ 退回 adhoc 签名"
  # 被杀掉的 codesign 会留下半成品签名：_CodeSignature 里引用了已经不存在的
  # *.cstemp，直接重签会报 "a sealed resource is missing or invalid"。
  # 先清干净再签。
  rm -rf "$APP/Contents/_CodeSignature"
  find "$APP" -name '*.cstemp' -delete 2>/dev/null || true
  codesign --force --sign - --identifier "local.procd" "$APP" 2>&1 | sed 's/^/  /' || true
  echo "  注意：adhoc 签名下 TCC 按 cdhash 记授权，改代码重编译需要重新授权。"
  echo "        procd 不需要任何 TCC 授权，所以这对采集功能没有影响。"
fi
else
  echo "▸ 签名（--no-sign：adhoc，跳过证书）"
  codesign --force --sign - --identifier "local.procd" "$APP" 2>&1 | sed 's/^/  /' || true
fi

echo "▸ 校验"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
codesign --verify --strict "$APP" && echo "  ✓ 签名有效"
AUTH="$(codesign -dvvv "$APP" 2>&1 | awk -F= '/^Authority=/{print $2}')"
echo "  ✓ bundle id: $(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")"
echo "  ✓ 签名者:   ${AUTH:-adhoc}"
echo "  ✓ 可执行:   $MACOS_DIR/$BIN_NAME"

echo
# 版本号有两个真源：App/Info.plist（签名覆盖，.app 运行时读它）和
# Sources/procd/Config.swift 的 procdVersionFallback（裸二进制读不到 bundle 时用它）。
# 两处漂移时 `--version` 会给出两个答案，报 bug 时没法确认版本 —— 直接拦下。
PLIST_VER="$(plutil -extract CFBundleShortVersionString raw App/Info.plist)"
SRC_VER="$(sed -n 's/.*procdVersionFallback = "\([^"]*\)".*/\1/p' Sources/procd/Config.swift | head -1)"
if [ "$PLIST_VER" != "$SRC_VER" ]; then
  echo "✗ 版本号不一致：App/Info.plist=${PLIST_VER}，Sources/procd/Config.swift=${SRC_VER}" >&2
  echo "  两处必须同步修改，否则裸二进制与 .app 的 --version 会不同。" >&2
  exit 1
fi
echo "  ✓ 版本:     ${PLIST_VER}（Info.plist 与 Config.swift 一致）"

echo
echo "产物: $APP"
echo "自检: '$HERE/.build/bin/$BIN_NAME' --db /tmp/t.db --jsonl-dir /tmp --selftest"
