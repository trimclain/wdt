#!/bin/sh
set -eu

main() {
    bin_dir="$HOME/.local/bin"

    case "$0" in
        install.sh | */install.sh)
            source_dir=$(dirname -- "$0")
            source_file="$source_dir/wdt"
            ;;
        *)
            source_file=$(mktemp)
            trap 'rm -f -- "$source_file"' EXIT
            curl -fsSL -o "$source_file" https://raw.githubusercontent.com/trimclain/wdt/main/wdt
            ;;
    esac

    install -Dm755 -T -- "$source_file" "$bin_dir/wdt"
    printf 'WDT installed to %s\n' "$bin_dir/wdt"

    case ":$PATH:" in
        *":$bin_dir:"*) ;;
        *)
            printf '%s\n' 'Run this command to add WDT to your PATH.' \
                "  export PATH=\"\$HOME/.local/bin:\$PATH\""
            ;;
    esac
}

main
