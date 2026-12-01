#!/usr/bin/env bash
set -euo pipefail
OUT="${1:?usage: make_release.sh <outdir> <sha>}"
SHA="${2:?}"
mkdir -p "$OUT/payload"
printf '%s\n' "$SHA" > "$OUT/SHA"
cat > "$OUT/payload/todo-server" <<'EOF'
#!/bin/sh
echo fake-server
EOF
chmod +x "$OUT/payload/todo-server"
printf '%s\n' "$SHA" > "$OUT/payload/SHA"
tar -C "$OUT/payload" -czf "$OUT/todo-pi.tar.gz" todo-server SHA
# Sign like the workflow does. SIGN_KEY is a throwaway private key; SIGN_KEY=none leaves it unsigned.
rm -f "$OUT/todo-pi.tar.gz.sig"
if [[ -n "${SIGN_KEY:-}" && "$SIGN_KEY" != none ]]; then
  openssl dgst -sha256 -sign "$SIGN_KEY" -out "$OUT/todo-pi.tar.gz.sig" "$OUT/todo-pi.tar.gz"
fi
