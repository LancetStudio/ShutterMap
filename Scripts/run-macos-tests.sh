#!/bin/zsh

set -euo pipefail

script_directory="${0:A:h}"
project_directory="${script_directory:h}"

for selector in "$@"; do
    case "$selector" in
        -only-testing:ShutterMapTests/*|-skip-testing:ShutterMapTests/*) ;;
        *)
            print -u2 -- "仅接受 ShutterMapTests 的 -only-testing: 或 -skip-testing: 筛选参数。"
            exit 2
            ;;
    esac
done

signing_identities="$(security find-identity -v -p codesigning)"
if [[ "$signing_identities" != *'"Apple Development:'* ]]; then
    print -u2 -- "Mac 自动测试需要本机有效的 Apple Development 签名。请先在 Xcode 配置开发团队与证书。"
    exit 1
fi

authentication_arguments=()
if [[ -n "${SHUTTERMAP_APPLE_AUTH_KEY_PATH:-}${SHUTTERMAP_APPLE_AUTH_KEY_ID:-}${SHUTTERMAP_APPLE_AUTH_ISSUER_ID:-}" ]]; then
    if [[ ! -r "${SHUTTERMAP_APPLE_AUTH_KEY_PATH:-}" || -z "${SHUTTERMAP_APPLE_AUTH_KEY_ID:-}" || -z "${SHUTTERMAP_APPLE_AUTH_ISSUER_ID:-}" ]]; then
        print -u2 -- "使用开发者 API 签名时，需同时提供可读取的密钥路径、Key ID 和 Issuer ID。"
        exit 2
    fi
    authentication_arguments=(
        -authenticationKeyPath "$SHUTTERMAP_APPLE_AUTH_KEY_PATH"
        -authenticationKeyID "$SHUTTERMAP_APPLE_AUTH_KEY_ID"
        -authenticationKeyIssuerID "$SHUTTERMAP_APPLE_AUTH_ISSUER_ID"
    )
fi

run_directory="${SHUTTERMAP_MAC_TEST_OUTPUT_DIRECTORY:-}"
if [[ -z "$run_directory" ]]; then
    run_directory="$(mktemp -d "${TMPDIR:-/tmp}/shuttermap-macos-tests.XXXXXX")"
else
    mkdir -p "$run_directory"
fi
run_directory="${run_directory:A}"
result_bundle="$run_directory/Tests.xcresult"
if [[ -e "$result_bundle" ]]; then
    print -u2 -- "测试结果已存在，请指定新的输出路径：$result_bundle"
    exit 2
fi
derived_data="${SHUTTERMAP_MAC_TEST_DERIVED_DATA:-$run_directory/DerivedData}"

print -- "Mac 测试结果：$result_bundle"

# A hosted macOS XCTest run needs a real development signature for its
# sandbox identity. Clearing CODE_SIGN_ENTITLEMENTS alone does not remove
# the sandbox settings Xcode injects. Keep those protections enabled.
# Separate bundle IDs and test-only entitlements keep startup out of the
# installed app's container, private CloudKit database and iCloud documents.
development_team="${SHUTTERMAP_DEVELOPMENT_TEAM:-}"
if [[ -z "$development_team" && -r "$project_directory/Config/LocalSigning.xcconfig" ]]; then
    development_team="$(awk -F= '/^[[:space:]]*SHUTTERMAP_TEAM_appstore[[:space:]]*=/ {
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
        print $2
        exit
    }' "$project_directory/Config/LocalSigning.xcconfig")"
fi
team_arguments=()
if [[ -n "$development_team" ]]; then
    team_arguments=("DEVELOPMENT_TEAM=$development_team")
fi

xcodebuild \
    -project "$project_directory/ShutterMap.xcodeproj" \
    -scheme ShutterMap \
    -configuration Debug \
    -destination "platform=macOS,arch=$(uname -m)" \
    -derivedDataPath "$derived_data" \
    -resultBundlePath "$result_bundle" \
    -parallel-testing-enabled NO \
    -allowProvisioningUpdates \
    CODE_SIGN_STYLE=Automatic \
    CODE_SIGN_IDENTITY='Apple Development' \
    "${team_arguments[@]}" \
    'CODE_SIGN_ENTITLEMENTS=$(SHUTTERMAP_TEST_ENTITLEMENTS_$(TARGET_NAME))' \
    "SHUTTERMAP_TEST_ENTITLEMENTS_ShutterMap=$project_directory/Config/ShutterMap-macOSTests.entitlements" \
    'PRODUCT_BUNDLE_IDENTIFIER=audit.shuttermap.mac-tests.$(PRODUCT_NAME:rfc1034identifier)' \
    ENABLE_APP_SANDBOX=YES \
    ENABLE_HARDENED_RUNTIME=YES \
    "${authentication_arguments[@]}" \
    "$@" \
    test
