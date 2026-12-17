#!/usr/bin/env bash
# Create (or with --remove, delete) a stable local code-signing identity for Bellhop.
#
# Why: ad-hoc signing makes the designated requirement a cdhash, which changes on every
# rebuild, so TCC (Automation) grants don't stick. A self-signed identity gives the
# requirement `identifier "dev.bellhop.app" and certificate leaf = H"<cert hash>"`, which
# is the same for every build.
#
# Everything lives in a dedicated keychain so the login keychain is never touched.
#
# Trade-off: an identity that scripts can sign with unattended can be used by any process running
# as you. A binary signed with it is treated by macOS as Bellhop and inherits whatever you granted
# Bellhop. So the key stays in its own keychain, the certificate is trusted for code signing in the
# user domain only, it means nothing on any other Mac, and release builds never use it (they sign
# with a Developer ID, see scripts/release.sh).
#
# Env overrides (mainly for testing):
#   BELLHOP_SIGN_KEYCHAIN  keychain path   (default ~/Library/Keychains/bellhop-signing.keychain-db)
#   BELLHOP_SIGN_NAME      identity name   (default "Bellhop Local Signing")
#   BELLHOP_SIGN_PW        keychain password (default "bellhop"; build.sh uses the same default)
set -euo pipefail

KC="${BELLHOP_SIGN_KEYCHAIN:-$HOME/Library/Keychains/bellhop-signing.keychain-db}"
NAME="${BELLHOP_SIGN_NAME:-Bellhop Local Signing}"
PW="${BELLHOP_SIGN_PW:-bellhop}"

# --- search list helpers (bash 3.2 safe, handles spaces) ---------------------------------
list_kcs() { security list-keychains -d user | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//'; }
in_list()  { grep -Fxq "$KC" <<<"$(list_kcs)"; }
set_list() { # args: keychain paths
  security list-keychains -d user -s "$@"
}
add_to_list() {
  local args=() line
  while IFS= read -r line; do [ -n "$line" ] && args+=("$line"); done < <(list_kcs)
  args+=("$KC")
  set_list "${args[@]}"
}
remove_from_list() {
  local args=() line
  while IFS= read -r line; do [ -n "$line" ] && [ "$line" != "$KC" ] && args+=("$line"); done < <(list_kcs)
  [ ${#args[@]} -gt 0 ] && set_list "${args[@]}"
  return 0
}
have_kc()   { [ -f "$KC" ]; }
have_cert() { have_kc && security find-certificate -c "$NAME" "$KC" >/dev/null 2>&1; }

if [ "${1:-}" = "--remove" ]; then
  if have_cert; then
    P="$(mktemp -d)"; security find-certificate -c "$NAME" -p "$KC" > "$P/c.pem"
    if security remove-trusted-cert "$P/c.pem" 2>/dev/null; then echo "removed trust setting for '$NAME'"
    else echo "no trust setting to remove"; fi
    rm -rf "$P"
  else
    echo "no certificate '$NAME' in $KC"
  fi
  if in_list; then remove_from_list; echo "removed $KC from keychain search list"; fi
  if have_kc; then security delete-keychain "$KC" 2>/dev/null || rm -f "$KC"; echo "deleted keychain $KC (cert + key)"; fi
  echo "Done. Note: TCC grants made to the old identity will be asked again."
  exit 0
fi
[ $# -eq 0 ] || { echo "usage: $0 [--remove]" >&2; exit 2; }

# --- 1. dedicated keychain ---------------------------------------------------------------
if have_kc; then
  echo "keychain exists: $KC"
else
  mkdir -p "$(dirname "$KC")"
  security create-keychain -p "$PW" "$KC"
  echo "created keychain: $KC"
fi
security set-keychain-settings "$KC"            # never auto-lock
security unlock-keychain -p "$PW" "$KC"

# --- 2. certificate + key ----------------------------------------------------------------
if have_cert; then
  echo "identity '$NAME' already in keychain"
else
  T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
  cat > "$T/openssl.cnf" <<CNF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$NAME
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CNF
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$T/openssl.cnf" \
    -keyout "$T/key.pem" -out "$T/cert.pem" 2>/dev/null
  # macOS can't read OpenSSL 3's default PKCS12 encryption; force the legacy algorithms.
  openssl pkcs12 -export -inkey "$T/key.pem" -in "$T/cert.pem" -out "$T/id.p12" -passout pass:tmp \
    -name "$NAME" -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 2>/dev/null
  # -T lets codesign use the key without an ACL prompt; the partition list covers apple tools.
  security import "$T/id.p12" -k "$KC" -P tmp -T /usr/bin/codesign -T /usr/bin/security >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PW" "$KC" >/dev/null 2>&1 || true
  echo "created self-signed code-signing identity '$NAME' (10 years)"
fi

# --- 3. search list (codesign finds identities via the list) -----------------------------
if in_list; then echo "keychain already in search list"; else add_to_list; echo "added keychain to search list"; fi

# --- 4. trust: codesign refuses untrusted self-signed certs ("no identity found") --------
P="$(mktemp -d)"; security find-certificate -c "$NAME" -p "$KC" > "$P/c.pem"
if security verify-cert -c "$P/c.pem" -p codeSign >/dev/null 2>&1; then
  echo "certificate already trusted for code signing"
else
  echo "trusting certificate for code signing (user domain only; macOS may ask for your login password)..."
  security add-trusted-cert -r trustRoot -p codeSign -k "$KC" "$P/c.pem"
fi
rm -rf "$P"

# --- 5. verify ---------------------------------------------------------------------------
if grep -Fq "\"$NAME\"" <<<"$(security find-identity -v -p codesigning)"; then
  echo "OK: '$NAME' is a valid codesigning identity. scripts/build.sh will now use it."
else
  echo "ERROR: '$NAME' is not a valid codesigning identity" >&2; exit 1
fi
