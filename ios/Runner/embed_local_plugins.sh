#!/bin/bash
# Runner 构建阶段「Embed Local Plugins」脚本（通用本地插件机制）：
# 若存在 ios/LocalPlugins/manifest.json，则把该目录下 Frameworks/*.framework
# 复制进 .app/Frameworks，把 Resources/* 复制进 .app 根，并把清单复制为
# .app/local_plugins.json 供 LocalPluginHost 读取。
#
# 未放置本地插件时跳过；同时按标记文件清理上一次增量构建嵌入过的内容
# （卸载本地插件后下一次构建自动从 App 产物中移除）。只嵌入真机 iphoneos
# 构建；本地插件按真机框架提供。
set -euo pipefail

PLUGIN_DIR="${SRCROOT}/LocalPlugins"
MANIFEST_SOURCE="${PLUGIN_DIR}/manifest.json"
MARKER_NAME=".local-plugins-embedded"
MANIFEST_DEST_NAME="local_plugins.json"

# 按上一次写入的标记清单删除嵌入物，避免误删 App 自己的同名资源。
cleanup_previously_embedded() {
  if [ -z "${TARGET_BUILD_DIR:-}" ]; then
    return 0
  fi
  local dest_dir="${TARGET_BUILD_DIR}/${FRAMEWORKS_FOLDER_PATH}"
  local resources_dir="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
  local marker="${resources_dir}/${MARKER_NAME}"
  rm -f "${resources_dir}/${MANIFEST_DEST_NAME}"
  if [ ! -f "$marker" ]; then
    return 0
  fi
  local line kind name
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    kind="${line%%:*}"
    name="${line#*:}"
    case "$name" in
      ''|.|..|*/*) continue ;;
    esac
    case "$kind" in
      F) rm -rf "${dest_dir}/${name}" ;;
      R) rm -rf "${resources_dir}/${name}" ;;
    esac
  done < "$marker"
  rm -f "$marker"
  echo "note: 已清理之前嵌入的本地插件"
}

if [ ! -f "$MANIFEST_SOURCE" ]; then
  cleanup_previously_embedded
  echo "note: 未发现 ios/LocalPlugins/manifest.json，跳过本地插件嵌入"
  exit 0
fi

if [ "${PLATFORM_NAME:-}" != "iphoneos" ]; then
  cleanup_previously_embedded
  echo "note: 本地插件只嵌入 iphoneos 构建，当前 platform=${PLATFORM_NAME:-unknown}，跳过"
  exit 0
fi

DEST_DIR="${TARGET_BUILD_DIR}/${FRAMEWORKS_FOLDER_PATH}"
RESOURCES_DIR="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
mkdir -p "$DEST_DIR" "$RESOURCES_DIR"
cleanup_previously_embedded

MARKER="${RESOURCES_DIR}/${MARKER_NAME}"
: > "$MARKER"
shopt -s nullglob dotglob

embedded_frameworks=()
for framework in "$PLUGIN_DIR"/Frameworks/*.framework; do
  name="$(basename "$framework")"
  rm -rf "${DEST_DIR}/${name}"
  ditto "$framework" "${DEST_DIR}/${name}"
  printf 'F:%s\n' "$name" >> "$MARKER"
  embedded_frameworks+=("$name")
done

for entry in "$PLUGIN_DIR"/Resources/*; do
  name="$(basename "$entry")"
  [ "$name" = "$MARKER_NAME" ] && continue
  [ "$name" = "$MANIFEST_DEST_NAME" ] && continue
  rm -rf "${RESOURCES_DIR}/${name}"
  ditto "$entry" "${RESOURCES_DIR}/${name}"
  printf 'R:%s\n' "$name" >> "$MARKER"
done

cp "$MANIFEST_SOURCE" "${RESOURCES_DIR}/${MANIFEST_DEST_NAME}"

# Xcode 不会自动签名手写嵌入的框架；用 App 的签名身份重签它（否则 App 签封
# 校验会报嵌套代码未签名）。CODE_SIGNING_ALLOWED=NO 时跳过。
if [ "${CODE_SIGNING_ALLOWED:-YES}" != "NO" ] && [ "${#embedded_frameworks[@]}" -gt 0 ]; then
  IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:-}"
  if [ -z "$IDENTITY" ] && [ "${CODE_SIGN_IDENTITY:-}" = "-" ]; then
    IDENTITY="-"
  fi
  if [ -n "$IDENTITY" ]; then
    for name in "${embedded_frameworks[@]}"; do
      /usr/bin/codesign --force --sign "$IDENTITY" --timestamp=none \
        "${DEST_DIR}/${name}"
    done
  else
    echo "warning: 未找到代码签名身份，嵌入的本地插件框架未重签" >&2
  fi
fi

echo "note: 已嵌入 ${#embedded_frameworks[@]} 个本地插件框架与清单"
