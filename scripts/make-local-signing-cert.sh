#!/bin/sh
# Creates a self-signed code-signing identity in your login keychain, so every local build of
# Farsight carries the same signature. The Keychain then recognises rebuilds as the same app:
# choose "Always Allow" once per saved password instead of typing your login password after
# every build. The certificate is only for builds on this Mac: it isn't trusted by anyone
# else, and it changes nothing about Gatekeeper.
# Usage: scripts/make-local-signing-cert.sh ["Certificate Name"]
set -eu
# The system LibreSSL writes PKCS#12 that `security import` accepts; newer OpenSSL defaults don't.
OPENSSL=/usr/bin/openssl
NAME="${1:-Farsight Local Signing}"
if security find-certificate -c "$NAME" >/dev/null 2>&1; then
  echo "\"$NAME\" already exists."
  exit 0
fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/req.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/req.cnf" \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
# A one-time passphrase only protects the bundle on its way into the keychain.
PASS="$("$OPENSSL" rand -hex 16)"
"$OPENSSL" pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
  -passout "pass:$PASS" -out "$TMP/identity.p12"
security import "$TMP/identity.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
  -P "$PASS" -T /usr/bin/codesign >/dev/null
echo "Created \"$NAME\" in your login keychain."
