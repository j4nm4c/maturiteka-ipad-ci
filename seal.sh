#!/usr/bin/env bash
# Encrypts out/ to pub.pem: AES-256 with a fresh random key, the key itself RSA-OAEP encrypted. Only the holder of the
# private key can open the artifact.
set -euo pipefail
W="$GITHUB_WORKSPACE"
OSSL=/opt/homebrew/opt/openssl@3/bin/openssl
[ -x "$OSSL" ] || OSSL=openssl
mkdir -p "$W/out" "$W/sealed"
KEY="$("$OSSL" rand -hex 32)"
echo "::add-mask::$KEY"
export KEY
COPYFILE_DISABLE=1 tar --no-mac-metadata --no-xattrs -C "$W" -czf - out | "$OSSL" enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -pass env:KEY -out "$W/sealed/out.tar.gz.enc"
printf %s "$KEY" | "$OSSL" pkeyutl -encrypt -pubin -inkey "$W/ci/pub.pem" \
  -pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha256 -out "$W/sealed/key.enc"
ls -l "$W/sealed"
