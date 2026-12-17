#!/bin/bash
# Runner 构建阶段「Embed Local Plugins」脚本（通用本地插件机制，支持多插件）：
# ios/LocalPlugins/<id>/ 是单个插件 payload，目录内可包含：
#   manifest.json           单个描述对象（id/title/framework/minSystemVersion/schemes）
#   Frameworks/*.framework  插件框架（复制进 .app/Frameworks）
#   Resources/*             插件资源（复制进 .app 根；重名会报错）
#   Info.plist              插件系统声明片段：由本地插件脚本在 enable/disable 时
#                           合并/还原到源码 ios/Runner/Info.plist，本构建阶段不处理
# 脚本合并所有 manifest 为 .app/local_plugins.json，并按标记文件清理上一次增量
# 构建嵌入过的内容。
#
# 未放置本地插件时跳过；只嵌入真机 iphoneos 构建（本地插件按真机框架提供）。
set -euo pipefail

PLUGIN_DIR="${SRCROOT}/LocalPlugins"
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
  if [ ! -f "${marker}" ]; then
    return 0
  fi
  local line kind name
  while IFS= read -r line; do
    [ -n "${line}" ] || continue
    kind="${line%%:*}"
    name="${line#*:}"
    case "${name}" in
      ''|.|..|*/*) continue ;;
    esac
    case "${kind}" in
      F) rm -rf "${dest_dir}/${name}" ;;
      R) rm -rf "${resources_dir}/${name}" ;;
    esac
  done < "${marker}"
  rm -f "${marker}"
  echo "note: 已清理之前嵌入的本地插件"
}

shopt -s nullglob dotglob
packages=()
package_count=0
if [ -d "${PLUGIN_DIR}" ]; then
  for package in "${PLUGIN_DIR}"/*/; do
    [ -d "${package}" ] || continue
    [ -f "${package}manifest.json" ] || continue
    packages+=("${package}")
    package_count=$((package_count + 1))
  done
fi

if [ "${package_count}" -eq 0 ]; then
  cleanup_previously_embedded
  echo "note: 未发现 ios/LocalPlugins/*/manifest.json，跳过本地插件嵌入"
  exit 0
fi

if [ "${PLATFORM_NAME:-}" != "iphoneos" ]; then
  cleanup_previously_embedded
  echo "note: 本地插件只嵌入 iphoneos 构建，当前 platform=${PLATFORM_NAME:-unknown}，跳过"
  exit 0
fi

DEST_DIR="${TARGET_BUILD_DIR}/${FRAMEWORKS_FOLDER_PATH}"
RESOURCES_DIR="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
mkdir -p "${DEST_DIR}" "${RESOURCES_DIR}"
cleanup_previously_embedded

# 1) 合并 manifest（先校验，失败则不复制任何插件文件）。
MERGED_MANIFEST="$(mktemp "${TMPDIR:-/tmp}/lunio-local-plugins.XXXXXX")"
trap 'rm -f "${MERGED_MANIFEST}"' EXIT
/usr/bin/python3 -B - "${MERGED_MANIFEST}" "${packages[@]}" <<'PY'
import json
import sys

out_path = sys.argv[1]
package_dirs = sys.argv[2:]
merged = []
for package in package_dirs:
    manifest_path = package + "manifest.json"
    with open(manifest_path, encoding="utf-8") as handle:
        data = json.load(handle)
    entries = data if isinstance(data, list) else [data]
    for entry in entries:
        if not isinstance(entry, dict):
            raise SystemExit(f"manifest 条目不是对象: {manifest_path}")
        for key in ("id", "title", "framework"):
            value = entry.get(key)
            if not isinstance(value, str) or not value:
                raise SystemExit(f"manifest 缺少字符串字段 {key}: {manifest_path}")
        merged.append(entry)
with open(out_path, "w", encoding="utf-8") as handle:
    json.dump(merged, handle, ensure_ascii=False, indent=2)
    handle.write("\n")
PY

# 2) 复制框架与资源。插件之间、插件与 App 已有文件之间重名都直接报错，避免静默覆盖。
MARKER="${RESOURCES_DIR}/${MARKER_NAME}"
: > "${MARKER}"
embedded_framework_names=""
embedded_framework_count=0
seen_frameworks="|"
seen_resources="|"

for package in "${packages[@]}"; do
  for framework in "${package}Frameworks"/*.framework; do
    [ -d "${framework}" ] || continue
    name="$(basename "${framework}")"
    case "${seen_frameworks}" in
      *"|${name}|"*)
        echo "error: 本地插件框架重名：${name}" >&2
        exit 1
        ;;
    esac
    if [ -e "${DEST_DIR}/${name}" ]; then
      echo "error: 本地插件框架与 App 现有框架同名：${name}" >&2
      exit 1
    fi
    ditto "${framework}" "${DEST_DIR}/${name}"
    printf 'F:%s\n' "${name}" >> "${MARKER}"
    embedded_framework_names="${embedded_framework_names}${name}"$'\n'
    embedded_framework_count=$((embedded_framework_count + 1))
    seen_frameworks="${seen_frameworks}${name}|"
  done

  for entry in "${package}Resources"/*; do
    [ -e "${entry}" ] || continue
    name="$(basename "${entry}")"
    case "${name}" in
      "${MARKER_NAME}"|"${MANIFEST_DEST_NAME}")
        echo "warning: 跳过本地插件保留资源名：${name}" >&2
        continue
        ;;
    esac
    case "${seen_resources}" in
      *"|${name}|"*)
        echo "error: 本地插件资源重名：${name}" >&2
        exit 1
        ;;
    esac
    if [ -e "${RESOURCES_DIR}/${name}" ]; then
      echo "error: 本地插件资源与 App 现有文件同名：${name}" >&2
      exit 1
    fi
    ditto "${entry}" "${RESOURCES_DIR}/${name}"
    printf 'R:%s\n' "${name}" >> "${MARKER}"
    seen_resources="${seen_resources}${name}|"
  done
done

cp "${MERGED_MANIFEST}" "${RESOURCES_DIR}/${MANIFEST_DEST_NAME}"

# Xcode 不会自动签名手写嵌入的框架；用 App 的签名身份重签它（否则 App 签封
# 校验会报嵌套代码未签名）。CODE_SIGNING_ALLOWED=NO 时跳过。
if [ "${CODE_SIGNING_ALLOWED:-YES}" != "NO" ] && [ "${embedded_framework_count}" -gt 0 ]; then
  IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:-}"
  if [ -z "${IDENTITY}" ] && [ "${CODE_SIGN_IDENTITY:-}" = "-" ]; then
    IDENTITY="-"
  fi
  if [ -n "${IDENTITY}" ]; then
    while IFS= read -r name; do
      [ -n "${name}" ] || continue
      /usr/bin/codesign --force --sign "${IDENTITY}" --timestamp=none \
        "${DEST_DIR}/${name}"
    done <<< "${embedded_framework_names}"
  else
    echo "warning: 未找到代码签名身份，嵌入的本地插件框架未重签" >&2
  fi
fi

echo "note: 已嵌入 ${embedded_framework_count} 个本地插件框架与 ${package_count} 个插件清单"
