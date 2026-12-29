#!/bin/zsh

set -euo pipefail

script_directory="${0:A:h}"
project_directory="${script_directory:h}"
project_path="$project_directory/ShutterMap.xcodeproj"
channel="${SHUTTERMAP_CHANNEL:-appstore}"

ios_settings="$({
    xcodebuild \
        -project "$project_path" \
        -scheme ShutterMap \
        -configuration Release \
        -destination 'generic/platform=iOS' \
        SHUTTERMAP_CHANNEL="$channel" \
        -showBuildSettings
} 2>/dev/null)"

macos_settings="$({
    xcodebuild \
        -project "$project_path" \
        -scheme ShutterMap \
        -configuration Release \
        -destination 'generic/platform=macOS' \
        SHUTTERMAP_CHANNEL="$channel" \
        -showBuildSettings
} 2>/dev/null)"

read_setting_from() {
    local settings_blob="$1"
    local key="$2"
    print -r -- "$settings_blob" | awk -v requested_key="$key" '
        $1 == requested_key && $2 == "=" {
            $1 = ""
            $2 = ""
            sub(/^[[:space:]]+/, "")
            print
            exit
        }
    '
}

require_setting_in() {
    local label="$1"
    local settings_blob="$2"
    local key="$3"
    local expected="$4"
    local actual
    actual="$(read_setting_from "$settings_blob" "$key")"
    if [[ "$actual" != "$expected" ]]; then
        print -u2 -- "Release 安全检查失败（${label}）：${key} 应为 ${expected}，实际为 ${actual:-<空>}"
        exit 1
    fi
}

expected_team="${SHUTTERMAP_EXPECTED_TEAM_ID:-$(read_setting_from "$ios_settings" DEVELOPMENT_TEAM)}"
expected_bundle="${SHUTTERMAP_EXPECTED_BUNDLE_ID:-$(read_setting_from "$ios_settings" PRODUCT_BUNDLE_IDENTIFIER)}"
expected_icloud="${SHUTTERMAP_EXPECTED_ICLOUD_CONTAINER:-iCloud.${expected_bundle}}"

if [[ "$channel" == "appstore" ]]; then
    if [[ -z "$expected_team" || "$expected_team" == "YOUR_TEAM_ID" ]]; then
        print -u2 -- "缺少有效的 DEVELOPMENT_TEAM。请在 gitignored 的 Config/LocalSigning.xcconfig 中配置或通过 SHUTTERMAP_EXPECTED_TEAM_ID 指定。"
        exit 1
    fi
    if [[ -z "$expected_bundle" || "$expected_bundle" == "org.shuttermap.ShutterMap" ]]; then
        print -u2 -- "appstore 渠道必须使用专属发布 Bundle ID，不能使用默认社区标识。"
        exit 1
    fi
fi

for platform_pair in "iOS:ios_settings" "macOS:macos_settings"; do
    platform_label="${platform_pair%%:*}"
    settings_var="${platform_pair##*:}"
    settings_blob="${(P)settings_var}"
    require_setting_in "$platform_label" "$settings_blob" COPY_PHASE_STRIP YES
    require_setting_in "$platform_label" "$settings_blob" DEAD_CODE_STRIPPING YES
    require_setting_in "$platform_label" "$settings_blob" DEPLOYMENT_POSTPROCESSING YES
    require_setting_in "$platform_label" "$settings_blob" DEVELOPMENT_TEAM "$expected_team"
    require_setting_in "$platform_label" "$settings_blob" ENABLE_DEBUG_DYLIB NO
    require_setting_in "$platform_label" "$settings_blob" ENABLE_TESTABILITY NO
    require_setting_in "$platform_label" "$settings_blob" APS_ENVIRONMENT production
    require_setting_in "$platform_label" "$settings_blob" ICLOUD_CONTAINER_ENVIRONMENT Production
    require_setting_in "$platform_label" "$settings_blob" PRODUCT_BUNDLE_IDENTIFIER "$expected_bundle"
    require_setting_in "$platform_label" "$settings_blob" STRIP_INSTALLED_PRODUCT YES
    require_setting_in "$platform_label" "$settings_blob" STRIP_STYLE all
    require_setting_in "$platform_label" "$settings_blob" SWIFT_COMPILATION_MODE wholemodule
    require_setting_in "$platform_label" "$settings_blob" SWIFT_OPTIMIZATION_LEVEL -O
    swift_conditions="$(read_setting_from "$settings_blob" SWIFT_ACTIVE_COMPILATION_CONDITIONS)"
    if [[ " ${swift_conditions} " == *" DEBUG "* ]]; then
        print -u2 -- "Release 安全检查失败（${platform_label}）：SWIFT_ACTIVE_COMPILATION_CONDITIONS 包含 DEBUG（${swift_conditions}）"
        exit 1
    fi
    if [[ "$channel" == "appstore" ]]; then
        if [[ " ${swift_conditions} " != *" SHUTTERMAP_APPSTORE "* ]]; then
            print -u2 -- "Release 安全检查失败（${platform_label}）：appstore 渠道缺少 SHUTTERMAP_APPSTORE 编译条件（实际：${swift_conditions:-<空>}）"
            exit 1
        fi
    else
        if [[ " ${swift_conditions} " == *" SHUTTERMAP_APPSTORE "* ]]; then
            print -u2 -- "Release 安全检查失败（${platform_label}）：非 appstore 渠道不应定义 SHUTTERMAP_APPSTORE（实际：${swift_conditions}）"
            exit 1
        fi
    fi
done

require_setting_in "macOS" "$macos_settings" ENABLE_APP_SANDBOX YES
require_setting_in "macOS" "$macos_settings" ENABLE_HARDENED_RUNTIME YES
require_setting_in "macOS" "$macos_settings" ENABLE_USER_SELECTED_FILES readwrite
require_setting_in "macOS" "$macos_settings" ENABLE_RESOURCE_ACCESS_LOCATION NO
require_setting_in "macOS" "$macos_settings" RUNTIME_EXCEPTION_ALLOW_DYLD_ENVIRONMENT_VARIABLES NO
require_setting_in "macOS" "$macos_settings" RUNTIME_EXCEPTION_ALLOW_JIT NO
require_setting_in "macOS" "$macos_settings" RUNTIME_EXCEPTION_ALLOW_UNSIGNED_EXECUTABLE_MEMORY NO
require_setting_in "macOS" "$macos_settings" RUNTIME_EXCEPTION_DEBUGGING_TOOL NO
require_setting_in "macOS" "$macos_settings" RUNTIME_EXCEPTION_DISABLE_EXECUTABLE_PAGE_PROTECTION NO
require_setting_in "macOS" "$macos_settings" RUNTIME_EXCEPTION_DISABLE_LIBRARY_VALIDATION NO

# Verify that channel-specific Info.plist overrides (if used) have not drifted from Config/Info*.plist
for plist_pair in "iOS:Config/Info.plist:$(read_setting_from "$ios_settings" INFOPLIST_FILE)" "macOS:Config/Info-macOS.plist:$(read_setting_from "$macos_settings" INFOPLIST_FILE)"; do
    plist_label="${plist_pair%%:*}"
    rest="${plist_pair#*:}"
    base_rel="${rest%%:*}"
    active_rel="${rest#*:}"
    base_plist="$project_directory/$base_rel"
    active_plist="$project_directory/$active_rel"
    if [[ ! -f "$active_plist" ]]; then
        print -u2 -- "Release 安全检查失败（${plist_label}）：缺少 Info.plist：${active_plist}"
        exit 1
    fi
    if ! grep -Fq "<key>${expected_icloud}</key>" "$active_plist"; then
        print -u2 -- "Release 安全检查失败（${plist_label}）：${active_rel} 的 NSUbiquitousContainers 缺少 ${expected_icloud}"
        exit 1
    fi
    if [[ "$active_rel" != "$base_rel" ]]; then
        if ! diff -u <(sed "s|iCloud\.org\.shuttermap\.ShutterMap|${expected_icloud}|g" "$base_plist") "$active_plist" >/dev/null; then
            print -u2 -- "Release 安全检查失败（${plist_label}）：${active_rel} 与 ${base_rel} 已发生漂移，请重新同步。"
            exit 1
        fi
    fi
done

app_path="${1:-}"
if [[ -z "$app_path" ]]; then
    print -- "Release 构建设置检查通过（channel=${channel}, bundle=${expected_bundle}）。提供导出的 .app 路径可继续检查签名和包内容。"
    exit 0
fi

if [[ ! -d "$app_path" || "${app_path:e}" != "app" ]]; then
    print -u2 -- "参数必须是已导出的 .app 目录：$app_path"
    exit 1
fi

codesign --verify --deep --strict "$app_path"

signature_details="$(codesign -dvvv "$app_path" 2>&1)"
if ! print -r -- "$signature_details" | grep -Fqx "Identifier=${expected_bundle}"; then
    print -u2 -- "正式包的签名标识不是 ${expected_bundle}"
    exit 1
fi
if ! print -r -- "$signature_details" | grep -Fqx "TeamIdentifier=${expected_team}"; then
    print -u2 -- "正式包的签名团队不是 ${expected_team}"
    exit 1
fi

unexpected_file="$(find "$app_path" -type f \( \
    -name '*.swift' -o \
    -name '*.storekit' -o \
    -name '*.p8' -o \
    -name '*.p12' -o \
    -name '*.pem' -o \
    -name '*.key' \
\) -print -quit)"
if [[ -n "$unexpected_file" ]]; then
    print -u2 -- "正式包包含不应分发的文件：$unexpected_file"
    exit 1
fi

entitlements="$(codesign -d --entitlements - "$app_path" 2>&1 || true)"
compact_entitlements="$(print -r -- "$entitlements" | tr -d '[:space:]')"
if [[ "$compact_entitlements" == *'<key>get-task-allow</key><true/>'* ||
      "$compact_entitlements" == *'[Key]get-task-allow[Value][Bool]true'* ||
      "$compact_entitlements" == *'<key>com.apple.security.get-task-allow</key><true/>'* ||
      "$compact_entitlements" == *'[Key]com.apple.security.get-task-allow[Value][Bool]true'* ]]; then
    print -u2 -- "正式包错误启用了 get-task-allow"
    exit 1
fi

if [[ "$compact_entitlements" == *'[Key]aps-environment[Value][String]development'* ||
      "$compact_entitlements" == *'<key>aps-environment</key><string>development</string>'* ||
      "$compact_entitlements" == *'[Key]com.apple.developer.aps-environment[Value][String]development'* ||
      "$compact_entitlements" == *'<key>com.apple.developer.aps-environment</key><string>development</string>'* ]]; then
    print -u2 -- "正式包仍在使用开发推送环境"
    exit 1
fi

if [[ -d "$app_path/Contents/MacOS" ]]; then
    if [[ "$compact_entitlements" != *'[Key]com.apple.developer.aps-environment[Value][String]production'* &&
          "$compact_entitlements" != *'<key>com.apple.developer.aps-environment</key><string>production</string>'* ]]; then
        print -u2 -- "Mac 正式包未使用生产推送环境"
        exit 1
    fi
else
    if [[ "$compact_entitlements" != *'[Key]aps-environment[Value][String]production'* &&
          "$compact_entitlements" != *'<key>aps-environment</key><string>production</string>'* ]]; then
        print -u2 -- "iOS 正式包未使用生产推送环境"
        exit 1
    fi
fi

if [[ "$compact_entitlements" == *'[Key]com.apple.developer.icloud-container-environment[Value][String]Development'* ||
      "$compact_entitlements" == *'<key>com.apple.developer.icloud-container-environment</key><string>Development</string>'* ]]; then
    print -u2 -- "正式包仍在使用 Development iCloud 环境"
    exit 1
fi

if [[ "$compact_entitlements" != *'[Key]com.apple.developer.icloud-container-environment[Value][String]Production'* &&
      "$compact_entitlements" != *'<key>com.apple.developer.icloud-container-environment</key><string>Production</string>'* ]]; then
    print -u2 -- "正式包未使用 Production iCloud 环境"
    exit 1
fi

if [[ "$compact_entitlements" != *"[Key]com.apple.developer.icloud-container-identifiers[Value][Array][String]${expected_icloud}"* &&
      "$compact_entitlements" != *"<key>com.apple.developer.icloud-container-identifiers</key><array><string>${expected_icloud}</string>"* ]]; then
    print -u2 -- "正式包未使用预期的 iCloud 容器（${expected_icloud}）"
    exit 1
fi

if [[ "$compact_entitlements" != *'[Key]com.apple.developer.icloud-services[Value][Array][String]CloudKit'* &&
      "$compact_entitlements" != *'<key>com.apple.developer.icloud-services</key><array><string>CloudKit</string>'* ]]; then
    print -u2 -- "正式包未启用 CloudKit 服务"
    exit 1
fi

if [[ -d "$app_path/Contents/MacOS" ]]; then
    if ! print -r -- "$signature_details" | grep -Eq 'flags=.*runtime'; then
        print -u2 -- "Mac 正式包未启用 Hardened Runtime"
        exit 1
    fi
fi

print -- "Release 构建设置、签名和包内容检查通过。"
