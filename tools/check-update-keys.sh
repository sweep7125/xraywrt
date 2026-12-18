#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
fail() { echo "$*" >&2; exit 1; }
first=''
distinct=0
for key in "$1"/*; do
 fp=${key##*/}
 [[ $fp =~ ^[0-9a-f]{16}$ ]] || continue
 [[ -f $key && ! -L $key ]] || fail "Invalid public key: $key"
 # usign public key: comment, then base64 of 'Ed', 8-byte ID and 32-byte key.
 raw=$(awk 'NR==1 && /^untrusted comment: / { comment=1 }
            NR==2 && length==56 && /^[A-Za-z0-9+\/]+$/ { print }
            END { if (!comment || NR!=2) exit 1 }' "$key" |
       openssl base64 -d -A | od -An -v -tx1 | tr -d ' \n') || fail "Invalid public key: $key"
 [[ ${#raw} == 84 && ${raw:0:20} == "4564$fp" ]] || fail "Invalid key or fingerprint: $key"
 if [[ ! $first ]]; then
  first=${raw:20}
 elif [[ ${raw:20} != "$first" ]]; then
  distinct=1
 fi
done
(( distinct )) || fail 'Require distinct primary and backup update keys'
