#!/usr/bin/env bash
set -euo pipefail

# Uploads the matchmaker's allocator credentials - the CA that signed the
# allocator's certificate, and the client certificate and key on its
# allowlist - as the one SecureString parameter the deployed Lambda reads
# (infrastructure/aws/lambda.tf). Run once per cluster; re-run only if the
# certificates in ~/.ground-trace/allocator are reissued.
#
# Kept out of Terraform on purpose: anything Terraform writes is stored in its
# state, and this contains a private key.
#
# Usage: bash scripts/put-allocator-tls.sh

ALLOCATOR="${ALLOCATOR_CERTS:-$HOME/.ground-trace/allocator}"
PARAMETER="${AGONES_TLS_PARAMETER:-/ground-trace/agones/allocator-tls}"
REGION="${AWS_REGION:-us-west-1}"

for f in "$ALLOCATOR/ca.crt" "$ALLOCATOR/client.crt" "$ALLOCATOR/client.key"; do
  if [ ! -f "$f" ]; then
    echo "Missing $f - the allocator CA and the matchmaker's client certificate and key." >&2
    exit 1
  fi
done

# The request goes in through a file rather than as --value: arguments are
# visible to every user on the machine through ps, and this one holds a
# private key. Not through a pipe either: AWS CLI 2.37 rejects
# file:///dev/stdin with "Invalid JSON received" even for a bare {}.
#
# mktemp makes the file 0600, and /dev/shm is RAM-backed where it exists, so
# the key never reaches a disk. The trap removes it however the script ends.
TMPDIR_FOR_KEY=/tmp
[ -d /dev/shm ] && [ -w /dev/shm ] && TMPDIR_FOR_KEY=/dev/shm
REQUEST="$(mktemp -p "$TMPDIR_FOR_KEY" put-allocator-tls.XXXXXX)"
trap 'rm -f "$REQUEST"' EXIT

jq -n \
  --arg name "$PARAMETER" \
  --rawfile ca "$ALLOCATOR/ca.crt" \
  --rawfile cert "$ALLOCATOR/client.crt" \
  --rawfile key "$ALLOCATOR/client.key" \
  '{Name: $name, Type: "SecureString", Overwrite: true,
    Value: ({ca: $ca, cert: $cert, key: $key} | tojson)}' > "$REQUEST"

aws ssm put-parameter --region "$REGION" --cli-input-json "file://$REQUEST" >/dev/null

echo "Uploaded $PARAMETER ($REGION)."
