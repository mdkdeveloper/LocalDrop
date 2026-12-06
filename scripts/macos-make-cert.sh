#!/usr/bin/env bash
# Makes a free self-signed code signing certificate in the login keychain, for
# scripts/build-macos.sh to sign the app with.
#   scripts/macos-make-cert.sh [--force]
# The name is "LocalDrop Self-Signed", or LOCALDROP_SIGN_IDENTITY. --force replaces a
# certificate of that name.
#
# It's not a Developer ID: Gatekeeper still asks on first start (right click > Open, or
# System Settings > Privacy & Security > Open Anyway). What it gives over the ad-hoc
# signature is a signature that stays the same from build to build, so macOS keeps the
# permissions it granted (Local Network, folders) across updates instead of asking again.
# Only builds signed on a Mac with this certificate share that: to sign from another Mac,
# export it from Keychain Access (.p12) and import it there.
set -euo pipefail
[ "$(uname)" = Darwin ] || { echo "Run on macOS." >&2; exit 1; }
NAME="${LOCALDROP_SIGN_IDENTITY:-LocalDrop Self-Signed}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
DAYS=3650

if security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
  if [ "${1:-}" != "--force" ]; then
    echo "\"$NAME\" is already in the login keychain (--force replaces it)."
    security find-identity -p codesigning "$KEYCHAIN" | grep -F "\"$NAME\"" || true
    exit 0
  fi
  echo "Removing the old \"$NAME\"..."
  while security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; do
    security delete-identity -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1 ||
      security delete-certificate -c "$NAME" "$KEYCHAIN" >/dev/null
  done
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cat >"$work/cert.cnf" <<EOF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days "$DAYS" \
  -config "$work/cert.cnf" -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null

# macOS won't import a .p12 without a password, nor one made with OpenSSL 3's default
# ciphers (LibreSSL, macOS's own openssl, uses the old ones).
pass="$(openssl rand -hex 16)"
legacy=
if openssl version | grep -q '^OpenSSL 3'; then legacy=-legacy; fi
# shellcheck disable=SC2086
openssl pkcs12 -export $legacy -name "$NAME" -inkey "$work/key.pem" \
  -in "$work/cert.pem" -out "$work/cert.p12" -passout "pass:$pass"

# -T lets codesign use the key without a keychain prompt on every build.
security import "$work/cert.p12" -k "$KEYCHAIN" -P "$pass" \
  -T /usr/bin/codesign -T /usr/bin/security

# Trusted for code signing, for this user only. macOS asks for the password here.
echo "Trusting \"$NAME\" for code signing (macOS asks for your password)..."
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$work/cert.pem"

echo
security find-identity -v -p codesigning "$KEYCHAIN" | grep -F "\"$NAME\"" ||
  { echo "\"$NAME\" isn't listed as a valid signing identity." >&2; exit 1; }
echo "Done. scripts/build-macos.sh now signs with \"$NAME\" (valid for $DAYS days)."
