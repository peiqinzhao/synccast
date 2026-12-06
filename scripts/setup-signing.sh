#!/bin/bash
# Creates (once) a self-signed code-signing identity in a DEDICATED keychain, so that every
# rebuild of the apps has the same designated requirement and macOS privacy grants (TCC:
# "record system audio", local network, …) survive rebuilds. Ad-hoc signatures change with
# every build and would make macOS ask again each time.
#
# Touches nothing in the login keychain; only appends the dedicated keychain to the user
# search list. Undo with:  security delete-keychain ~/Library/Keychains/synccast-dev.keychain-db
set -euo pipefail

KEYCHAIN="$HOME/Library/Keychains/synccast-dev.keychain-db"
# Not a secret. This fixed password protects only the dedicated keychain above, which holds
# nothing but the self-signed "SyncCast Dev Signing" identity this script creates (trusted by no
# one else; it only keeps local privacy grants stable across rebuilds). capture-probe's
# MakeBundle.swift uses the same value to unlock it.
KEYCHAIN_PASSWORD="synccast-dev"
IDENTITY="SyncCast Dev Signing"

if [ ! -f "$KEYCHAIN" ]; then
    security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
fi
security set-keychain-settings "$KEYCHAIN"                      # never auto-lock
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"

if ! security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -q "$IDENTITY"; then
    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' EXIT
    cat > "$TMP/openssl.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $IDENTITY
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
        -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/openssl.cnf" 2>/dev/null
    # "synccast" below is only the passphrase of the transient .p12 in $TMP (deleted on exit).
    /usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
        -out "$TMP/identity.p12" -passout pass:synccast -name "$IDENTITY"
    security import "$TMP/identity.p12" -k "$KEYCHAIN" -P synccast -T /usr/bin/codesign >/dev/null
    security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" >/dev/null
    echo "created identity '$IDENTITY'"
fi

# Append the keychain to the user search list (keeping every existing entry).
EXISTING=()
while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"   # trim leading whitespace
    line="${line#\"}"; line="${line%\"}"
    [ -n "$line" ] && EXISTING+=("$line")
done < <(security list-keychains -d user)

FOUND=0
for k in "${EXISTING[@]}"; do [ "$k" = "$KEYCHAIN" ] && FOUND=1; done
if [ "$FOUND" = 0 ]; then
    security list-keychains -d user -s "${EXISTING[@]}" "$KEYCHAIN"
    echo "added $KEYCHAIN to the keychain search list"
fi

security find-identity -p codesigning "$KEYCHAIN" | grep "$IDENTITY" | head -1
