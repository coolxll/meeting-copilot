#!/usr/bin/env bash
set -euo pipefail

# Respects SIGN_IDENTITY (default: "MeetingCopilot Dev"), matching scripts/bundle-app.sh.
CERT_NAME="${SIGN_IDENTITY:-MeetingCopilot Dev}"
KEYCHAIN_PATH="${HOME}/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"${CERT_NAME}\""; then
    echo "✅ Code signing identity \"${CERT_NAME}\" already exists in keychain."
    exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

CONF_FILE="${TMP_DIR}/cert.conf"
KEY_FILE="${TMP_DIR}/cert.key"
CRT_FILE="${TMP_DIR}/cert.crt"
P12_FILE="${TMP_DIR}/cert.p12"
P12_PASS="meetingcopilot-local-dev-import"

cat > "${CONF_FILE}" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = req_dn
x509_extensions    = codesign_ext
prompt             = no

[ req_dn ]
CN = ${CERT_NAME}
O  = MeetingCopilot Local Dev

[ codesign_ext ]
keyUsage         = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
subjectKeyIdentifier = hash
EOF

echo "🔐 Generating local self-signed code signing certificate \"${CERT_NAME}\"..."
if ! openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "${KEY_FILE}" \
    -out "${CRT_FILE}" \
    -days 3650 \
    -config "${CONF_FILE}" >"${TMP_DIR}/req.log" 2>&1; then
    echo "❌ openssl req failed:" >&2
    cat "${TMP_DIR}/req.log" >&2
    exit 1
fi

PKCS12_EXTRA_ARGS=()
if openssl pkcs12 -help 2>&1 | grep -q -- '-legacy'; then
    PKCS12_EXTRA_ARGS=(-legacy)
fi

if ! openssl pkcs12 -export "${PKCS12_EXTRA_ARGS[@]}" \
    -inkey "${KEY_FILE}" \
    -in "${CRT_FILE}" \
    -out "${P12_FILE}" \
    -passout "pass:${P12_PASS}" >"${TMP_DIR}/pkcs12.log" 2>&1; then
    echo "❌ openssl pkcs12 export failed:" >&2
    cat "${TMP_DIR}/pkcs12.log" >&2
    exit 1
fi

echo "📦 Importing identity into login keychain (${KEYCHAIN_PATH})..."
security import "${P12_FILE}" \
    -k "${KEYCHAIN_PATH}" \
    -P "${P12_PASS}" \
    -T /usr/bin/codesign \
    -T /usr/bin/security >/dev/null

echo "🛡️  Marking certificate trusted for code signing in user login keychain (may prompt macOS keychain password)..."
security add-trusted-cert -r trustRoot -p codeSign -k "${KEYCHAIN_PATH}" "${CRT_FILE}" || true

echo ""
if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"${CERT_NAME}\""; then
    if [[ "${CERT_NAME}" == "MeetingCopilot Dev" ]]; then
        echo "✅ Ready! \"${CERT_NAME}\" will now be used automatically by ./scripts/bundle-app.sh"
    else
        echo "✅ Ready! Use SIGN_IDENTITY=\"${CERT_NAME}\" ./scripts/bundle-app.sh to sign with \"${CERT_NAME}\""
    fi
else
    echo "⚠️  Certificate imported, but not yet trusted for codesigning."
    echo "    Open Keychain Access -> login -> Certificates -> \"${CERT_NAME}\" -> Trust -> Code Signing: Always Trust."
fi
