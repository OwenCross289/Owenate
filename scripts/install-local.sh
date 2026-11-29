#!/bin/bash
#
# Builds Owenate (Release), signs it with a stable local self-signed identity,
# installs it to /Applications and registers it to launch at login.
#
# A stable identity (rather than ad-hoc signing) keeps the app's designated
# requirement the same across rebuilds, so macOS keeps treating each new build
# as the same app (sandbox container access, background item approval).
#
# Usage: scripts/install-local.sh [--no-login-item]
#

set -euo pipefail

IDENTITY_NAME="Owenate Local Signing"
BUNDLE_ID="com.owencross289.owenate"
APP_NAME="Owenate"
INSTALL_PATH="/Applications/${APP_NAME}.app"
LAUNCH_AGENT_LABEL="${BUNDLE_ID}.launcher"
LAUNCH_AGENT_PATH="${HOME}/Library/LaunchAgents/${LAUNCH_AGENT_LABEL}.plist"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED_DATA="${REPO_ROOT}/build/DerivedData"
BUILT_APP="${DERIVED_DATA}/Build/Products/Release/${APP_NAME}.app"

INSTALL_LOGIN_ITEM=true
for arg in "$@"; do
    case "$arg" in
        --no-login-item) INSTALL_LOGIN_ITEM=false ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done

identity_hash() {
    security find-identity -p codesigning "$KEYCHAIN" \
        | awk -v name="\"${IDENTITY_NAME}\"" 'index($0, name) { print $2; exit }'
}

create_identity() {
    echo "==> Creating self-signed code signing identity \"${IDENTITY_NAME}\""
    local tmp
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' RETURN

    cat > "${tmp}/cert.cfg" <<EOF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=${IDENTITY_NAME}
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF

    # /usr/bin/openssl (LibreSSL) produces a PKCS#12 that `security import` accepts.
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
        -keyout "${tmp}/key.pem" -out "${tmp}/cert.pem" -config "${tmp}/cert.cfg" 2>/dev/null
    local password
    password="$(/usr/bin/openssl rand -hex 16)"
    /usr/bin/openssl pkcs12 -export -name "$IDENTITY_NAME" \
        -inkey "${tmp}/key.pem" -in "${tmp}/cert.pem" \
        -out "${tmp}/identity.p12" -passout "pass:${password}"
    security import "${tmp}/identity.p12" -k "$KEYCHAIN" -P "$password" \
        -T /usr/bin/codesign -T /usr/bin/security >/dev/null
}

SIGNING_HASH="$(identity_hash)"
if [[ -z "$SIGNING_HASH" ]]; then
    create_identity
    SIGNING_HASH="$(identity_hash)"
fi
if [[ -z "$SIGNING_HASH" ]]; then
    echo "Error: signing identity \"${IDENTITY_NAME}\" not found after creation." >&2
    exit 1
fi
echo "==> Signing with \"${IDENTITY_NAME}\" (${SIGNING_HASH})"

echo "==> Building ${APP_NAME} (Release)"
# The certificate is self-signed and untrusted, so sign by hash and skip the
# secure timestamp (which requires an Apple-issued certificate).
xcodebuild \
    -project "${REPO_ROOT}/src/Owenate.xcodeproj" \
    -scheme "$APP_NAME" \
    -configuration Release \
    -destination "platform=macOS" \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGN_IDENTITY="$SIGNING_HASH" \
    OTHER_CODE_SIGN_FLAGS="--timestamp=none" \
    -quiet \
    build

codesign --verify --deep --strict "$BUILT_APP"

echo "==> Installing to ${INSTALL_PATH}"
osascript -e "tell application id \"${BUNDLE_ID}\" to quit" >/dev/null 2>&1 || true
for _ in {1..20}; do
    pgrep -xq "$APP_NAME" || break
    sleep 0.25
done
pkill -x "$APP_NAME" 2>/dev/null || true

rm -rf "$INSTALL_PATH"
ditto "$BUILT_APP" "$INSTALL_PATH"
codesign --verify --deep --strict "$INSTALL_PATH"

if [[ "$INSTALL_LOGIN_ITEM" == true ]]; then
    echo "==> Registering launch at login (${LAUNCH_AGENT_PATH})"
    mkdir -p "$(dirname "$LAUNCH_AGENT_PATH")"
    cat > "$LAUNCH_AGENT_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LAUNCH_AGENT_LABEL}</string>
    <key>AssociatedBundleIdentifiers</key>
    <array>
        <string>${BUNDLE_ID}</string>
    </array>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/open</string>
        <string>${INSTALL_PATH}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
EOF
    launchctl bootout "gui/$(id -u)/${LAUNCH_AGENT_LABEL}" 2>/dev/null || true
    # Bootstrapping runs the agent immediately (RunAtLoad), which launches the app.
    launchctl bootstrap "gui/$(id -u)" "$LAUNCH_AGENT_PATH"
else
    open "$INSTALL_PATH"
fi

echo "==> Installed ${APP_NAME} $(defaults read "${INSTALL_PATH}/Contents/Info" CFBundleShortVersionString)"
