#!/bin/bash
# 统一构建脚本，支持 APK / XAPK

ANDROID_SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
BUILD_TOOLS_DIR=$(find "${ANDROID_SDK_ROOT}/build-tools" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -V | tail -n 1)
AAPT_PATH="${BUILD_TOOLS_DIR}/aapt"
DOWNLOAD_DIR="."
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
KEY_DIR="${SCRIPT_DIR}/key/"
GAME_SERVER="${1:-}"
APK_URL="${2:-}"
BUILD_TYPE="APK"

# 路径变量 — 由 SET_BUILD_PATHS 统一赋值
APK_FILE=""
UNSIGNED_FILE=""
FINAL_FILE=""

ARCHS=("arm64_v8a" "x86" "x86_64")
JMBQ_PATH="${DOWNLOAD_DIR}/JMBQ"
BUILD_INFO_FILE="${DOWNLOAD_DIR}/build-info.txt"

# 可通过 GitHub Variables 覆盖，默认保持原仓库行为
JMBQ_REPO_OWNER="${JMBQ_REPO_OWNER:-JMBQ01}"
JMBQ_REPO_NAME="${JMBQ_REPO_NAME:-azurlan}"
EXPECTED_PACKAGE_NAME="${EXPECTED_PACKAGE_NAME:-}"
REQUIRE_EXPECTED_PACKAGE_NAME="${REQUIRE_EXPECTED_PACKAGE_NAME:-0}"

# 默认保留其他旧工作流的测试签名行为；B 服工作流会显式传入 keystore 模式
APK_SIGNING_MODE="${APK_SIGNING_MODE:-testkey}"
SIGNING_KEYSTORE_PATH="${SIGNING_KEYSTORE_PATH:-}"
SIGNING_KEYSTORE_PASSWORD="${SIGNING_KEYSTORE_PASSWORD:-}"
SIGNING_KEY_ALIAS="${SIGNING_KEY_ALIAS:-}"
SIGNING_KEY_PASSWORD="${SIGNING_KEY_PASSWORD:-}"

JMBQ_VERSION=""
JMBQ_ASSET_NAME=""
JMBQ_ASSET_SIZE=""
JMBQ_ASSET_SHA256=""
JMBQ_RELEASE_ID=""
GAME_PACKAGE=""
GAME_VERSION=""
GAME_VERSION_CODE=""
MOD_ASSET_NAME=""
MOD_ASSET_SIZE=""
MOD_ASSET_SHA256=""

# ---- 工具函数 ----

GITHUB_API_GET() {
    local URL=$1
    local AUTH_ARGS=()
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        AUTH_ARGS=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
    fi
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 \
        -H "Accept: application/vnd.github+json" \
        -H "User-Agent: AL-Build" \
        "${AUTH_ARGS[@]}" "${URL}"
}

WRITE_GITHUB_ENV() {
    [ -n "${GITHUB_ENV:-}" ] && printf '%s\n' "$1" >> "${GITHUB_ENV}"
    return 0
}

CHECK_DEPENDENCIES() {
    local MISSING=()
    for CMD in curl jq 7z unzip java sha256sum file; do
        command -v "${CMD}" >/dev/null 2>&1 || MISSING+=("${CMD}")
    done
    [ -x "${AAPT_PATH}" ] || MISSING+=("aapt")
    [ -x "${BUILD_TOOLS_DIR}/zipalign" ] || MISSING+=("zipalign")
    [ -x "${BUILD_TOOLS_DIR}/apksigner" ] || MISSING+=("apksigner")
    if [ "${APK_SIGNING_MODE}" = "keystore" ]; then
        command -v base64 >/dev/null 2>&1 || MISSING+=("base64")
    fi
    [ ${#MISSING[@]} -eq 0 ] || {
        echo "缺少构建依赖: ${MISSING[*]}" >&2
        exit 1
    }
}

CLEAN_PREVIOUS_BUILD() {
    echo "清理上次构建残留..."
    rm -rf -- "${JMBQ_PATH}" "${DOWNLOAD_DIR}/.TEMP_LATEST_ARCH" "${DOWNLOAD_DIR}/.MOD_EXTRACT" "${DOWNLOAD_DIR}/DECODE_Output"
    rm -f -- "${DOWNLOAD_DIR}/apktool.jar" "${DOWNLOAD_DIR}/apkeep" \
        "${DOWNLOAD_DIR}/MOD_MENU."* "${DOWNLOAD_DIR}/MOD_BACKUP_"* \
        "${DOWNLOAD_DIR}/${GAME_SERVER}.apk" "${DOWNLOAD_DIR}/${GAME_SERVER}.unsigned.apk" \
        "${DOWNLOAD_DIR}"/*.7z.* "${BUILD_INFO_FILE}"
    [ -n "${GAME_BUNDLE_ID:-}" ] && rm -f -- "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.apk" \
        "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.unsigned.apk" "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk"
    return 0
}

# 检查参数 & 推断 BUILD_TYPE
CHECK_PARAM() {
    [ -z "${GAME_SERVER}" ] && { echo "服务器名称不能为空"; exit 1; }
    echo "${GAME_SERVER}" | grep -q "^[a-zA-Z0-9]*$" || { echo "服务器参数包含非英文字符"; exit 1; }
    case "${JMBQ_REPO_OWNER}" in
        *[!A-Za-z0-9._-]*|"") echo "JMBQ_REPO_OWNER 为空或包含不安全字符"; exit 1 ;;
    esac
    case "${JMBQ_REPO_NAME}" in
        *[!A-Za-z0-9._-]*|"") echo "JMBQ_REPO_NAME 为空或包含不安全字符"; exit 1 ;;
    esac

    case "${GAME_SERVER}" in
        "TW" | "EN" | "JP" | "KR")
            BUILD_TYPE="XAPK"
            echo "XAPK 模式: ${GAME_SERVER}" ;;
        *)
            [ -z "${APK_URL}" ] && { echo "APK 下载链接不能为空"; exit 1; }
            case "${APK_URL}" in
                https://*) ;;
                *) echo "APK 下载链接必须是 HTTPS 直链"; exit 1 ;;
            esac
            BUILD_TYPE="APK"
            echo "APK 模式: ${GAME_SERVER}" ;;
    esac
}

# 包名映射（XAPK 模式）
SET_BUNDLE_ID() {
    case "$GAME_SERVER" in
        "TW") GAME_BUNDLE_ID="com.hkmanjuu.azurlane.gp" ;;
        "EN") GAME_BUNDLE_ID="com.YoStarEN.AzurLane" ;;
        "JP") GAME_BUNDLE_ID="com.YoStarJP.AzurLane" ;;
        "KR") GAME_BUNDLE_ID="kr.txwy.and.blhx" ;;
    esac
    echo "包名: ${GAME_BUNDLE_ID}"
}

# 根据 BUILD_TYPE 设置路径变量
SET_BUILD_PATHS() {
    if [ "${BUILD_TYPE}" = "XAPK" ]; then
        APK_FILE="${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.apk"
        UNSIGNED_FILE="${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.unsigned.apk"
        FINAL_FILE="${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk"
    else
        APK_FILE="${DOWNLOAD_DIR}/${GAME_SERVER}.apk"
        UNSIGNED_FILE="${DOWNLOAD_DIR}/${GAME_SERVER}.unsigned.apk"
        FINAL_FILE="${APK_FILE}"
    fi
}

# 下载 apkeep
DOWNLOAD_APKEEP() {
    local OWNER="EFForg" REPO="apkeep" PLATFORM="x86_64-unknown-linux-gnu"
    echo "下载 apkeep..."
    local URL
    URL=$(GITHUB_API_GET "https://api.github.com/repos/${OWNER}/${REPO}/releases/latest" \
        | jq -r ".assets[]? | select(.name | contains(\"${PLATFORM}\")) | .browser_download_url" | head -n 1)
    [ -n "${URL}" ] && [ "${URL}" != "null" ] || { echo "无法获取 apkeep 下载链接"; exit 1; }
    if ! curl -fL --proto '=https' --tlsv1.2 -o "${DOWNLOAD_DIR}/apkeep" "${URL}"; then
        echo "apkeep 下载失败"
        exit 1
    fi
    chmod +x "${DOWNLOAD_DIR}/apkeep" || exit 1
    echo "apkeep 下载成功"
}

# 下载 Apktool（锁定 2.12.1）
DOWNLOAD_APKTOOL() {
    local OWNER="iBotPeaches" REPO="Apktool" VERSION="2.12.1"
    echo "下载 Apktool..."
    local URL
    URL=$(GITHUB_API_GET "https://api.github.com/repos/${OWNER}/${REPO}/releases/tags/v${VERSION}" \
        | jq -r '.assets[]? | select(.name | endswith(".jar")) | .browser_download_url' | head -n 1)
    [ -n "${URL}" ] && [ "${URL}" != "null" ] || { echo "无法获取 Apktool 下载链接"; exit 1; }
    curl -fL --proto '=https' --tlsv1.2 -o "${DOWNLOAD_DIR}/apktool.jar" "${URL}" || { echo "Apktool 下载失败"; exit 1; }
    echo "Apktool 下载成功"
}

# 验证 MOD 补丁结构（assets/arch 补丁库 + smali_classes* 目录）
VALIDATE_MOD_PATCH() {
    [ -d "${JMBQ_PATH}" ] || return 1
    local HAS_ARCH=0 HAS_SMALI=0
    for ARCH in "${ARCHS[@]}"; do
        [ -d "${JMBQ_PATH}/assets/arch" ] && [ -f "${JMBQ_PATH}/assets/arch/${ARCH}" ] && HAS_ARCH=1
    done
    find "${JMBQ_PATH}" -maxdepth 1 -type d -name "smali_classes*" | grep -q . && HAS_SMALI=1
    [ $HAS_ARCH -eq 1 ] && [ $HAS_SMALI -eq 1 ]
}

# 从指定 Release JSON 中选择第一个 .zip/.rar 附件
GET_RELEASE_ARCHIVE_INFO() {
    local RES=$1
    printf '%s' "${RES}" | jq -r '
        [.assets[]? | select(.name | test("\\.(zip|rar)$"; "i"))]
        | sort_by(if (.name | test("\\.zip$"; "i")) then 0 else 1 end)
        | .[0]
        | if . == null then empty
          else [.name, .browser_download_url, (.size | tostring), (.digest // "")] | @tsv
          end
    ' 2>/dev/null
}

# 下载并校验指定版本；SIZE/DIGEST 来自 GitHub API
TRY_MOD_VERSION() {
    local TARGET_VERSION=$1
    local RES
    RES=$(GITHUB_API_GET "https://api.github.com/repos/${JMBQ_REPO_OWNER}/${JMBQ_REPO_NAME}/releases/tags/${TARGET_VERSION}") || return 1
    if ! printf '%s' "${RES}" | jq -e 'type == "object" and .id != null' >/dev/null 2>&1; then
        echo "  ${TARGET_VERSION} Release 元数据无效" >&2
        return 1
    fi
    local RELEASE_ID
    RELEASE_ID=$(printf '%s' "${RES}" | jq -er '.id | tostring') || return 1
    local INFO
    INFO=$(GET_RELEASE_ARCHIVE_INFO "${RES}") || return 1
    [ -n "${INFO}" ] || { echo "  ${TARGET_VERSION} 没有可用的 ZIP/RAR 附件" >&2; return 1; }

    local ASSET_NAME ASSET_URL ASSET_SIZE ASSET_DIGEST
    IFS=$'\t' read -r ASSET_NAME ASSET_URL ASSET_SIZE ASSET_DIGEST <<< "${INFO}"
    [ -n "${ASSET_NAME}" ] && [ -n "${ASSET_URL}" ] && [ -n "${ASSET_SIZE}" ] \
        || { echo "  ${TARGET_VERSION} Release 附件元数据不完整" >&2; return 1; }
    case "${ASSET_URL}" in
        https://*) ;;
        *) echo "  ${TARGET_VERSION} Release 附件不是 HTTPS 地址" >&2; return 1 ;;
    esac
    case "${ASSET_NAME}" in
        *.zip|*.ZIP) local SUFFIX="zip" ;;
        *.rar|*.RAR) local SUFFIX="rar" ;;
        *) return 1 ;;
    esac

    case "${TARGET_VERSION}" in
        *[!A-Za-z0-9._-]*) echo "  Release tag 含有不安全字符: ${TARGET_VERSION}" >&2; return 1 ;;
    esac
    local TRY_FILENAME="MOD_BACKUP_${TARGET_VERSION}.${SUFFIX}"
    local EXTRACT_DIR="${DOWNLOAD_DIR}/.MOD_EXTRACT"
    rm -rf -- "${JMBQ_PATH}" "${EXTRACT_DIR}"
    mkdir -p "${JMBQ_PATH}" "${EXTRACT_DIR}"
    if ! curl -fL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 \
        -o "${DOWNLOAD_DIR}/${TRY_FILENAME}" "${ASSET_URL}"; then
        rm -f -- "${DOWNLOAD_DIR}/${TRY_FILENAME}"
        return 1
    fi

    local ACTUAL_SIZE
    ACTUAL_SIZE=$(stat -c%s "${DOWNLOAD_DIR}/${TRY_FILENAME}" 2>/dev/null || stat -f%z "${DOWNLOAD_DIR}/${TRY_FILENAME}")
    if [ -n "${ASSET_SIZE}" ] && [ "${ASSET_SIZE}" != "null" ] && [ "${ACTUAL_SIZE}" != "${ASSET_SIZE}" ]; then
        echo "  ${TARGET_VERSION} 附件大小不匹配: ${ACTUAL_SIZE}/${ASSET_SIZE}" >&2
        rm -f -- "${DOWNLOAD_DIR}/${TRY_FILENAME}"
        return 1
    fi
    if [[ "${ASSET_DIGEST}" == sha256:* ]]; then
        local ACTUAL_DIGEST
        ACTUAL_DIGEST=$(sha256sum "${DOWNLOAD_DIR}/${TRY_FILENAME}" | awk '{print $1}')
        if [ "${ACTUAL_DIGEST}" != "${ASSET_DIGEST#sha256:}" ]; then
            echo "  ${TARGET_VERSION} 附件 SHA-256 不匹配" >&2
            rm -f -- "${DOWNLOAD_DIR}/${TRY_FILENAME}"
            return 1
        fi
    fi

    if ! 7z x -y "${DOWNLOAD_DIR}/${TRY_FILENAME}" -o"${EXTRACT_DIR}" >/dev/null; then
        echo "  ${TARGET_VERSION} 附件解压失败" >&2
        rm -f -- "${DOWNLOAD_DIR}/${TRY_FILENAME}"
        rm -rf -- "${EXTRACT_DIR}"
        return 1
    fi
    local ACTUAL_SHA256
    ACTUAL_SHA256=$(sha256sum "${DOWNLOAD_DIR}/${TRY_FILENAME}" | awk '{print $1}')
    rm -f -- "${DOWNLOAD_DIR}/${TRY_FILENAME}"

    local PAYLOAD_ROOT="${EXTRACT_DIR}"
    local CANDIDATE
    if [ ! -d "${EXTRACT_DIR}/assets/arch" ]; then
        CANDIDATE=$(find "${EXTRACT_DIR}" -mindepth 1 -maxdepth 2 -type d -name assets | head -1)
        if [ -n "${CANDIDATE}" ] && [ -d "${CANDIDATE}/arch" ]; then
            PAYLOAD_ROOT=$(dirname "${CANDIDATE}")
        fi
    fi
    cp -a "${PAYLOAD_ROOT}/." "${JMBQ_PATH}/" || { rm -rf -- "${EXTRACT_DIR}"; return 1; }
    rm -rf -- "${EXTRACT_DIR}"

    if VALIDATE_MOD_PATCH; then
        JMBQ_VERSION="${TARGET_VERSION}"
        JMBQ_ASSET_NAME="${ASSET_NAME}"
        JMBQ_ASSET_SIZE="${ACTUAL_SIZE}"
        JMBQ_ASSET_SHA256="${ACTUAL_SHA256}"
        JMBQ_RELEASE_ID="${RELEASE_ID}"
        return 0
    fi

    echo "  ${TARGET_VERSION} 资源结构不兼容（需要 assets/arch 和 smali_classes*）" >&2
    rm -rf -- "${JMBQ_PATH}"
    return 1
}

# 下载 MOD 补丁（最新版 → 最近历史版本）
DOWNLOAD_MOD_MENU() {
    echo "下载 JMBQ Mod: ${JMBQ_REPO_OWNER}/${JMBQ_REPO_NAME}"
    local RES
    RES=$(GITHUB_API_GET "https://api.github.com/repos/${JMBQ_REPO_OWNER}/${JMBQ_REPO_NAME}/releases/latest") \
        || { echo "无法获取最新 Release"; exit 1; }
    if ! printf '%s' "${RES}" | jq -e 'type == "object" and .tag_name != null' >/dev/null 2>&1; then
        echo "最新 Release 元数据无效"
        exit 1
    fi
    local LATEST
    LATEST=$(printf '%s' "${RES}" | jq -er '.tag_name | select(type == "string" and test("^[A-Za-z0-9._-]+$"))') \
        || { echo "最新 Release 的 tag_name 缺失或含有不安全字符"; exit 1; }
    echo "最新可用版本: ${LATEST}"

    local FOUND=0
    local RETRIES=0
    if TRY_MOD_VERSION "${LATEST}"; then
        FOUND=1
    else
        echo "最新版本不可用，开始回退..."
        local RELEASES
        RELEASES=$(GITHUB_API_GET "https://api.github.com/repos/${JMBQ_REPO_OWNER}/${JMBQ_REPO_NAME}/releases?per_page=30") \
            || { echo "无法获取历史 Release 列表"; exit 1; }
        if ! printf '%s' "${RELEASES}" | jq -e 'type == "array"' >/dev/null 2>&1; then
            echo "历史 Release 列表格式无效"
            exit 1
        fi
        local VERSIONS
        VERSIONS=$(printf '%s' "${RELEASES}" | jq -r \
            '[.[] | select((.draft // false) == false) | select((.tag_name // "") != $latest) | select((.tag_name // "") | test("^[A-Za-z0-9._-]+$"))] | sort_by(.created_at // "") | reverse | .[].tag_name' \
            --arg latest "${LATEST}") || exit 1

        while IFS= read -r CANDIDATE; do
            [ -n "${CANDIDATE}" ] || continue
            [ ${RETRIES} -ge 10 ] && break
            RETRIES=$((RETRIES + 1))
            echo "  -> 回退尝试: ${CANDIDATE}"
            if TRY_MOD_VERSION "${CANDIDATE}"; then
                FOUND=1
                break
            fi
        done <<< "${VERSIONS}"
    fi

    if [ ${FOUND} -ne 1 ]; then
        echo "最新版及最近 ${RETRIES} 个历史版本的资源均不可用"
        exit 1
    fi
    MOD_ASSET_NAME="${JMBQ_ASSET_NAME}"
    MOD_ASSET_SIZE="${JMBQ_ASSET_SIZE}"
    MOD_ASSET_SHA256="${JMBQ_ASSET_SHA256}"
    [ -n "${MOD_ASSET_NAME}" ] && [ -n "${MOD_ASSET_SIZE}" ] && [ -n "${MOD_ASSET_SHA256}" ] \
        || { echo "Mod 资源校验信息不完整"; exit 1; }
    echo "实际使用 JMBQ 版本: ${JMBQ_VERSION}"
    if [ "${JMBQ_VERSION}" != "${LATEST}" ]; then
        echo "警告: 最新版本 ${LATEST} 不兼容，已回退到 ${JMBQ_VERSION}"
    fi
    echo "Release ID: ${JMBQ_RELEASE_ID}"
    echo "Mod 附件: ${MOD_ASSET_NAME} (${MOD_ASSET_SIZE} bytes)"
    echo "Mod SHA-256: ${MOD_ASSET_SHA256}"
    WRITE_GITHUB_ENV "JMBQ_VERSION=${JMBQ_VERSION}"
}

# 下载 APK（内部按 BUILD_TYPE 走不同逻辑）
DOWNLOAD_APK() {
    if [ "${BUILD_TYPE}" = "XAPK" ]; then
        echo "通过 apkeep 下载 XAPK..."
        "${DOWNLOAD_DIR}/apkeep" -a "${GAME_BUNDLE_ID}" "${DOWNLOAD_DIR}/" || exit 1
        unzip -o "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk" -d "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}" || exit 1
        mv "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}/${GAME_BUNDLE_ID}.apk" "${APK_FILE}"
        rm -f "${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}.xapk"
    else
        echo "下载 APK..."
        curl -fL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 30 -o "${APK_FILE}" "${APK_URL}" \
            || { echo "APK 下载失败或服务器返回 HTTP 错误"; exit 1; }
        local CONTENT_TYPE
        CONTENT_TYPE=$(file -b --mime-type "${APK_FILE}" 2>/dev/null || true)
        echo "下载文件类型: ${CONTENT_TYPE:-unknown}"
    fi
    echo "下载完成: ${APK_FILE}"
}

READ_APK_METADATA() {
    local BADGING
    BADGING=$("${AAPT_PATH}" dump badging "${APK_FILE}" 2>/dev/null) \
        || { echo "无法读取 APK 元数据"; return 1; }
    GAME_PACKAGE=$(printf '%s\n' "${BADGING}" | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -1)
    GAME_VERSION=$(printf '%s\n' "${BADGING}" | sed -n "s/.*versionName='\([^']*\)'.*/\1/p" | head -1)
    GAME_VERSION_CODE=$(printf '%s\n' "${BADGING}" | sed -n "s/.*versionCode='\([^']*\)'.*/\1/p" | head -1)
    [ -n "${GAME_PACKAGE}" ] && [ -n "${GAME_VERSION}" ] && [ -n "${GAME_VERSION_CODE}" ] \
        || { echo "APK 的 package/versionName/versionCode 解析失败"; return 1; }
}

# 验证 APK 完整性、包名和基础结构
VERIFY_APK() {
    echo "验证 APK: ${APK_FILE}"
    [ -f "${APK_FILE}" ] || { echo "APK 文件未找到"; exit 1; }
    local SIZE
    SIZE=$(stat -c%s "${APK_FILE}" 2>/dev/null || stat -f%z "${APK_FILE}")
    [ "${SIZE}" -lt 1024 ] && { echo "APK 文件大小异常: ${SIZE} bytes"; exit 1; }
    unzip -t "${APK_FILE}" >/dev/null 2>&1 || { echo "APK 压缩包损坏"; exit 1; }
    unzip -Z1 "${APK_FILE}" | grep -qx 'AndroidManifest.xml' \
        || { echo "APK 缺少 AndroidManifest.xml，可能不是有效 APK"; exit 1; }
    unzip -Z1 "${APK_FILE}" | grep -q '^classes[^/]*\.dex$' \
        || { echo "APK 缺少 classes*.dex，可能是不受支持的分包或错误文件"; exit 1; }
    READ_APK_METADATA || exit 1

    if [ -n "${EXPECTED_PACKAGE_NAME}" ]; then
        if [ "${GAME_PACKAGE}" != "${EXPECTED_PACKAGE_NAME}" ]; then
            echo "APK 包名不匹配: 实际=${GAME_PACKAGE}, 期望=${EXPECTED_PACKAGE_NAME}"
            echo "请确认下载的是官方 B 服 APK，或修正 Variables.BILIBILI_PACKAGE_NAME"
            exit 1
        fi
    elif [ "${REQUIRE_EXPECTED_PACKAGE_NAME}" = "1" ]; then
        echo "当前工作流要求配置 EXPECTED_PACKAGE_NAME（Variables.BILIBILI_PACKAGE_NAME）"
        exit 1
    fi
    case "${GAME_PACKAGE}" in
        *[!A-Za-z0-9._]*) echo "APK 包名包含无效字符，无法安全转换为文件名: ${GAME_PACKAGE}"; exit 1 ;;
    esac

    echo "APK 验证通过"
    echo "包名: ${GAME_PACKAGE}"
    echo "版本: ${GAME_VERSION} (versionCode ${GAME_VERSION_CODE})"
    echo "APK SHA-256: $(sha256sum "${APK_FILE}" | awk '{print $1}')"
    WRITE_GITHUB_ENV "VERSION=${GAME_VERSION}"
}

# 反编译 APK
DECODE_APK() {
    echo "反编译 APK..."
    java -jar "${DOWNLOAD_DIR}/apktool.jar" d -f "${APK_FILE}" -o "${DOWNLOAD_DIR}/DECODE_Output" || exit 1
    echo "反编译完成"
}

# 删除反编译前的原始 APK
DELETE_ORIGINAL_APK() {
    echo "删除原始 APK..."
    rm -f -- "${APK_FILE}"
}

# 合入 MOD 补丁
PATCH_APK() {
    echo "合入 MOD..."
    local SMALI
    SMALI=$(find "${DOWNLOAD_DIR}/DECODE_Output" -type f -name "UnityPlayerActivity.smali" | head -1)
    [ -n "${SMALI}" ] || { echo "UnityPlayerActivity.smali 未找到"; exit 1; }

    cp -r "${DOWNLOAD_DIR}/JMBQ/assets/." "${DOWNLOAD_DIR}/DECODE_Output/assets/" || exit 1

    local MAX_NUM=1
    local DIR_NUM
    local SMALI_DIR
    while IFS= read -r SMALI_DIR; do
        DIR_NUM=${SMALI_DIR##*smali_classes}
        [[ "${DIR_NUM}" =~ ^[0-9]+$ ]] || DIR_NUM=1
        [ "${DIR_NUM}" -gt "${MAX_NUM}" ] && MAX_NUM="${DIR_NUM}"
    done < <(find "${DOWNLOAD_DIR}/DECODE_Output/" -maxdepth 1 -type d -name "smali_classes*")
    local NEW_DIR="smali_classes$((MAX_NUM + 1))"

    local SRC
    SRC=$(find "${DOWNLOAD_DIR}/JMBQ" -maxdepth 1 -type d -name "smali_classes*" 2>/dev/null | sort | tail -1)
    [ -n "${SRC}" ] || { echo "MOD 中未找到 smali_classes 目录"; exit 1; }
    mkdir -p "${DOWNLOAD_DIR}/DECODE_Output/${NEW_DIR}"
    cp -a "${SRC}/." "${DOWNLOAD_DIR}/DECODE_Output/${NEW_DIR}/" || exit 1

    local LN
    LN=$(grep -n '.method public constructor <init>()V' "${SMALI}" | cut -d: -f1 | head -1)
    [ -n "${LN}" ] || { echo "未找到构造函数"; exit 1; }
    if grep -q 'invoke-static {}, Lcom/android/support/Main;->Start()V' "${SMALI}"; then
        echo "UnityPlayerActivity 已包含 Mod 入口，拒绝重复注入"
        exit 1
    fi
    sed -i -e "/\.method public constructor <init>()V/,/\.end method/{/\.locals 0/a\    invoke-static {}, Lcom/android/support/Main;->Start()V" -e "}" "${SMALI}" || exit 1
    grep -q 'invoke-static {}, Lcom/android/support/Main;->Start()V' "${SMALI}" \
        || { echo "Mod 启动入口注入后校验失败"; exit 1; }

    # v3.4.0 以后已不需要悬浮窗权限
    # local MF="${DOWNLOAD_DIR}/DECODE_Output/AndroidManifest.xml"
    # sed -i 's#</application>#    <service android:name="com.android.support.Launcher" android:enabled="true" android:exported="false" android:stopWithTask="true"/>\n    </application>\n    <uses-permission android:name="android.permission.SYSTEM_ALERT_WINDOW"/>#' "${MF}" || exit 1

    echo "MOD 合入完成: ${SRC} -> ${NEW_DIR}"
}

# 重新打包 APK
BUILD_APK() {
    echo "重新打包 APK..."
    java -jar "${DOWNLOAD_DIR}/apktool.jar" b -f "${DOWNLOAD_DIR}/DECODE_Output" -o "${APK_FILE}" || exit 1
    echo "打包完成"
}

# Zipalign + apksigner
OPTIMIZE_AND_SIGN_APK() {
    export PATH=${PATH}:${BUILD_TOOLS_DIR}
    [ -f "${APK_FILE}" ] || { echo "APK 文件不存在: ${APK_FILE}"; exit 1; }

    echo "优化 APK..."
    zipalign -f 4 "${APK_FILE}" "${UNSIGNED_FILE}" || { echo "优化失败"; exit 1; }
    rm -f "${APK_FILE}"

    case "${APK_SIGNING_MODE}" in
        keystore)
            echo "使用 GitHub Actions Secrets 中的固定 keystore 签名..."
            if [ -z "${SIGNING_KEYSTORE_PATH}" ] || [ ! -f "${SIGNING_KEYSTORE_PATH}" ]; then
                echo "签名 keystore 不存在"
                exit 1
            fi
            for VALUE in SIGNING_KEYSTORE_PASSWORD SIGNING_KEY_ALIAS SIGNING_KEY_PASSWORD; do
                [ -n "${!VALUE:-}" ] || { echo "签名参数未配置: ${VALUE}"; exit 1; }
            done
            "${BUILD_TOOLS_DIR}/apksigner" sign \
                --ks "${SIGNING_KEYSTORE_PATH}" \
                --ks-pass env:SIGNING_KEYSTORE_PASSWORD \
                --ks-key-alias "${SIGNING_KEY_ALIAS}" \
                --key-pass env:SIGNING_KEY_PASSWORD \
                "${UNSIGNED_FILE}" \
                || { echo "keystore 签名失败"; exit 1; }
            ;;
        testkey)
            local KEY="${KEY_DIR}testkey.pk8"
            local CERT="${KEY_DIR}testkey.x509.pem"
    if [ ! -f "${KEY}" ] || [ ! -f "${CERT}" ]; then
        echo "签名密钥文件缺失"
        exit 1
    fi
            echo "警告：使用仓库内公开 AOSP testkey 签名，仅适用于测试，不可作为正式发布密钥"
            "${BUILD_TOOLS_DIR}/apksigner" sign --key "${KEY}" --cert "${CERT}" "${UNSIGNED_FILE}" \
                || { echo "测试密钥签名失败"; exit 1; }
            ;;
        *)
            echo "未知 APK_SIGNING_MODE: ${APK_SIGNING_MODE}"
            exit 1
            ;;
    esac

    mv "${UNSIGNED_FILE}" "${APK_FILE}"
    "${BUILD_TOOLS_DIR}/zipalign" -c 4 "${APK_FILE}" || { echo "zipalign 校验失败"; exit 1; }
    "${BUILD_TOOLS_DIR}/apksigner" verify --verbose "${APK_FILE}" >/dev/null \
        || { echo "APK 签名验证失败"; exit 1; }
    echo "签名验证通过"
    echo "优化 + 签名完成"
}

# 获取游戏版本号并写入 GITHUB_ENV
GET_GAME_VERSION() {
    local FINAL_PACKAGE FINAL_VERSION FINAL_VERSION_CODE
    FINAL_PACKAGE=$("${AAPT_PATH}" dump badging "${APK_FILE}" 2>/dev/null | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -1)
    FINAL_VERSION=$("${AAPT_PATH}" dump badging "${APK_FILE}" 2>/dev/null | sed -n "s/.*versionName='\([^']*\)'.*/\1/p" | head -1)
    FINAL_VERSION_CODE=$("${AAPT_PATH}" dump badging "${APK_FILE}" 2>/dev/null | sed -n "s/.*versionCode='\([^']*\)'.*/\1/p" | head -1)
    [ "${FINAL_PACKAGE}" = "${GAME_PACKAGE}" ] \
        || { echo "重打包后包名变化: ${FINAL_PACKAGE} != ${GAME_PACKAGE}"; exit 1; }
    [ "${FINAL_VERSION}" = "${GAME_VERSION}" ] \
        || { echo "重打包后版本变化: ${FINAL_VERSION} != ${GAME_VERSION}"; exit 1; }
    [ "${FINAL_VERSION_CODE}" = "${GAME_VERSION_CODE}" ] \
        || { echo "重打包后 versionCode 变化: ${FINAL_VERSION_CODE} != ${GAME_VERSION_CODE}"; exit 1; }
    GAME_VERSION="${FINAL_VERSION}"
    WRITE_GITHUB_ENV "VERSION=${GAME_VERSION}"
    echo "最终游戏版本: ${GAME_VERSION} (versionCode ${FINAL_VERSION_CODE})"
}

# APK 模式：按包名重命名
RENAME_APK() {
    [ "${BUILD_TYPE}" = "XAPK" ] && return
    [ ! -f "${APK_FILE}" ] && return
    local PKG
    PKG=$("${AAPT_PATH}" dump badging "${APK_FILE}" 2>/dev/null | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -1)
    [ -z "${PKG}" ] && PKG="${GAME_SERVER}"
    mv "${APK_FILE}" "${DOWNLOAD_DIR}/${PKG}.apk"
    APK_FILE="${DOWNLOAD_DIR}/${PKG}.apk"
    FINAL_FILE="${APK_FILE}"
    echo "重命名为: ${PKG}.apk"
}

# XAPK 模式：重新打包为 .xapk
REPACK_XAPK() {
    [ "${BUILD_TYPE}" != "XAPK" ] && return
    echo "重新打包 XAPK..."
    local DIR="${DOWNLOAD_DIR}/${GAME_BUNDLE_ID}"
    mkdir -p "${DIR}"
    mv -f "${APK_FILE}" "${DIR}/${GAME_BUNDLE_ID}.apk"
    (
        cd "${DIR}" || exit 1
        zip -r "${GAME_BUNDLE_ID}.xapk" .
    ) || exit 1
    mv "${DIR}/${GAME_BUNDLE_ID}.xapk" "${FINAL_FILE}"
    rm -rf "${DIR}"
    echo "XAPK 打包完成"
}

# 构建信息（便于在 Actions 日志/Artifact 中追溯）
CREATE_BUILD_INFO() {
    {
        echo "# AL JMBQ Build Information"
        echo ""
        echo "- Workflow reference: ${GITHUB_REF_NAME:-local}"
        echo "- Commit: ${GITHUB_SHA:-$(git rev-parse HEAD 2>/dev/null || echo unknown)}"
        echo "- Runner: $(hostname)"
        echo "- Server: ${GAME_SERVER}"
        echo "- Build type: ${BUILD_TYPE}"
        echo "- Game package: ${GAME_PACKAGE}"
        echo "- Game version: ${GAME_VERSION} (versionCode ${GAME_VERSION_CODE})"
        echo "- JMBQ version: ${JMBQ_VERSION}"
        echo "- JMBQ release id: ${JMBQ_RELEASE_ID:-unknown}"
        echo "- Mod asset: ${MOD_ASSET_NAME} (${MOD_ASSET_SIZE} bytes)"
        echo "- Mod SHA-256: ${MOD_ASSET_SHA256}"
        echo "- Signing mode: ${APK_SIGNING_MODE}"
        echo "- Final file: ${FINAL_FILE}"
        echo "- Final SHA-256: $(sha256sum "${FINAL_FILE}" | awk '{print $1}')"
    } > "${BUILD_INFO_FILE}"
    echo "构建信息已写入: ${BUILD_INFO_FILE}"
}

# 7z 分卷压缩
CREATE_SPLIT_ARCHIVES() {
    [ -f "${FINAL_FILE}" ] || { echo "最终文件未找到: ${FINAL_FILE}"; exit 1; }
    echo "压缩: ${FINAL_FILE}"
    local ARCHIVE_BASE="${GAME_SERVER}-V.${GAME_VERSION}.7z"
    rm -f -- "${ARCHIVE_BASE}" "${ARCHIVE_BASE}."*
    7z a -v800M "${ARCHIVE_BASE}" "${FINAL_FILE}" || exit 1
    [ -f "${ARCHIVE_BASE}.001" ] || { echo "分卷压缩产物缺失: ${ARCHIVE_BASE}.001"; exit 1; }
    rm -f -- "${FINAL_FILE}"
    echo "分卷压缩完成"
}

# Logo
PRINT_LOGO() {
    cat << "EOF"

 ________  ________  ___  ___  ________  ___       ________  ________   _______              ___  _____ ______   ________  ________      
|\   __  \|\_____  \|\  \|\  \|\   __  \|\  \     |\   __  \|\   ___  \|\  ___ \            |\  \|\   _ \  _   \|\   __  \|\   __  \     
\ \  \|\  \\___/  /\ \  \\  \ \  \|\  \ \  \    \ \  \|\  \ \  \\ \  \ \   __/|           \ \  \ \  \\__\ \  \ \  \|\ /\ \  \|\  \    
 \ \   __  \   /  / /\ \  \\  \ \   _  _\ \  \    \ \   __  \ \  \\ \  \ \  \_|/__       __ \ \  \ \  \\|__| \  \ \   __  \ \  \\  \\  
  \ \  \ \  \ /  /_/__\ \  \\  \ \  \\  \\ \  \____\ \  \ \  \ \  \\ \  \ \  \_|\ \     |\  \\\_\  \ \  \    \ \  \ \  \|\  \ \  \\  \\  
   \ \__\ \__\\________\ \_______\ \__\\ _\\ \_______\ \__\ \__\ \__\\ \__\ \_______\    \ \________\ \__\    \ \__\ \_______\ \_____  \ 
    \|__|\|__\|\|_______|\|_______|\|__|\|__\|_______|\|__|\|__|\|__| \|__\|_______|     \|________|\|__|     \|__\|_______|\|___| \__\
                                                                                                                                     \|__|
                                                                                                                                          
                                                                                                                                         
EOF
}

# ---- 主流程 ----
main() {
    PRINT_LOGO
    CHECK_PARAM
    CHECK_DEPENDENCIES

    # XAPK 特有前置步骤
    if [ "${BUILD_TYPE}" = "XAPK" ]; then
        SET_BUNDLE_ID
    fi

    SET_BUILD_PATHS
    CLEAN_PREVIOUS_BUILD

    if [ "${BUILD_TYPE}" = "XAPK" ]; then
        DOWNLOAD_APKEEP
    fi

    # 公共构建流程
    DOWNLOAD_APKTOOL
    DOWNLOAD_MOD_MENU
    DOWNLOAD_APK
    VERIFY_APK
    DECODE_APK
    DELETE_ORIGINAL_APK
    PATCH_APK
    BUILD_APK
    OPTIMIZE_AND_SIGN_APK
    GET_GAME_VERSION

    # 差异步骤
    if [ "${BUILD_TYPE}" = "XAPK" ]; then
        REPACK_XAPK
    else
        RENAME_APK
    fi

    CREATE_BUILD_INFO
    CREATE_SPLIT_ARCHIVES
    echo "构建完成！类型: ${BUILD_TYPE}"
}

main
