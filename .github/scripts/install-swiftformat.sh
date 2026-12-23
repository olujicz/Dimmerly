#!/usr/bin/env bash
set -euo pipefail

# Install the SwiftFormat release that CI, Release and local checks agree on.
# `brew install swiftformat` takes whatever the runner image's Homebrew has, which drifted
# from developer machines and made formatting checks disagree. Keep `version` in step with
# `--minversion` in `.swiftformat`, and take `sha256` from the release's `swiftformat.zip`
# asset digest (`swiftformat_linux.zip` on Linux x86_64, which the format job uses).
version="0.64.6"

case "$(uname -s)-$(uname -m)" in
    Darwin-*)
        asset="swiftformat.zip"
        sha256="70e6b2057647fb1c54d620ebbb6649274de56534c57f91f67461a129ebaaba3e"
        binary_name="swiftformat"
        ;;
    Linux-x86_64)
        asset="swiftformat_linux.zip"
        sha256="5b9b03a383409a4bf60b0cacd6b18fb36fc3fbacd8b8af156a2865b80ff20ebe"
        binary_name="swiftformat_linux"
        ;;
    *)
        echo "No pinned SwiftFormat $version archive for $(uname -s) $(uname -m)." >&2
        exit 1
        ;;
esac

dest="${RUNNER_TEMP:-$(mktemp -d)}/swiftformat-$version"
mkdir -p "$dest"
archive="$dest/$asset"

curl --fail --silent --show-error --location --retry 3 --output "$archive" \
    "https://github.com/nicklockwood/SwiftFormat/releases/download/$version/$asset"
printf '%s  %s\n' "$sha256" "$archive" | shasum -a 256 --check --status || {
    echo "SwiftFormat $version archive checksum mismatch." >&2
    exit 1
}

unzip -q -o "$archive" -d "$dest"
binary="$(find "$dest" -type f -name "$binary_name" | head -1)"
if [[ -z "$binary" ]]; then
    echo "SwiftFormat binary not found in the $version archive." >&2
    exit 1
fi
chmod +x "$binary"
if [[ "$binary_name" != "swiftformat" ]]; then
    # The Linux archive names the binary swiftformat_linux; CI calls it swiftformat.
    mv "$binary" "$dest/swiftformat"
    binary="$dest/swiftformat"
fi

actual="$("$binary" --version)"
if [[ "$actual" != "$version" ]]; then
    echo "Expected SwiftFormat $version; got $actual." >&2
    exit 1
fi

if [[ -n "${GITHUB_PATH:-}" ]]; then
    dirname "$binary" >> "$GITHUB_PATH"
fi
echo "SwiftFormat $actual at $binary"
