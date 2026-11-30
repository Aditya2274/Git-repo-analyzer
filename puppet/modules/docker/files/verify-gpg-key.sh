#!/usr/bin/env bash
set -euo pipefail

EXPECTED="9DC858229FC7DD38854AE2D88D81803C0EBFCD88"

fingerprint() {
    gpg --batch --show-keys --with-colons "$1" 2>/dev/null |
        awk -F: '
            $1 == "pub" { primary=1; next }
            primary && $1 == "fpr" {
                print toupper($10)
                exit
            }
        '
}

if [[ "${1:-}" == "--check" ]]; then
    [[ $# -eq 2 && -f "$2" ]] || exit 1
    [[ "$(fingerprint "$2")" == "$EXPECTED" ]]
    exit
fi

[[ $# -eq 2 ]] || {
    echo "Usage: $0 <key-url> <destination>" >&2
    exit 2
}

URL="$1"
DEST="$2"
DIR="$(dirname "$DEST")"

[[ "$URL" == "https://download.docker.com/linux/ubuntu/gpg" ]] || {
    echo "Rejected non-official Docker key URL" >&2
    exit 1
}

tmp="$(mktemp)"
staged="${DEST}.tmp.$$"
trap 'rm -f "$tmp" "$staged"' EXIT

curl -fsSL "$URL" -o "$tmp"

ACTUAL="$(fingerprint "$tmp")"
[[ "$ACTUAL" == "$EXPECTED" ]] || {
    echo "Docker GPG fingerprint mismatch: $ACTUAL" >&2
    exit 1
}

install -m 0644 "$tmp" "$staged"
mv -f "$staged" "$DEST"
