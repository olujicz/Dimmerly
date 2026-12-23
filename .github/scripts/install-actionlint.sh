#!/usr/bin/env bash
set -euo pipefail

# Install the actionlint release that the workflow-lint job runs on Linux x86_64.
# Keep `version` in step with the Homebrew release developers lint with, and take `sha256`
# from the release's `actionlint_<version>_linux_amd64.tar.gz` asset digest.
version="1.7.12"
sha256="8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8"

if [[ "$(uname -s)-$(uname -m)" != "Linux-x86_64" ]]; then
    echo "This installer only supports Linux x86_64; use 'brew install actionlint' elsewhere." >&2
    exit 1
fi

dest="${RUNNER_TEMP:-$(mktemp -d)}/actionlint-$version"
mkdir -p "$dest"
archive="$dest/actionlint.tar.gz"

curl --fail --silent --show-error --location --retry 3 --output "$archive" \
    "https://github.com/rhysd/actionlint/releases/download/v$version/actionlint_${version}_linux_amd64.tar.gz"
printf '%s  %s\n' "$sha256" "$archive" | sha256sum --check --status || {
    echo "actionlint $version archive checksum mismatch." >&2
    exit 1
}

tar -xzf "$archive" -C "$dest" actionlint
actual="$("$dest/actionlint" --version | head -1)"
if [[ "$actual" != "$version" ]]; then
    echo "Expected actionlint $version; got $actual." >&2
    exit 1
fi

if [[ -n "${GITHUB_PATH:-}" ]]; then
    echo "$dest" >> "$GITHUB_PATH"
fi
echo "actionlint $actual at $dest/actionlint"
