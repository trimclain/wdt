#!/bin/sh
set -eu

main() {
    bin_dir="$HOME/.local/bin"
    if [ "${1-}" = --bin-dir ]; then
        if [ -z "${2-}" ]; then
            printf '%s\n' '--bin-dir requires a directory.' >&2
            return 2
        fi
        bin_dir=$2
    fi
    bin_dir=$(realpath -m -- "$bin_dir")
    case "$bin_dir" in
        *:*)
            printf '%s\n' 'The install directory cannot contain a colon because PATH uses it as a separator.' >&2
            return 2
            ;;
    esac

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

    case ":${PATH-}:" in
        *":$bin_dir:"*) ;;
        *)
            quoted_bin_dir=$(printf '%s' "$bin_dir" | sed "s/'/'\\\\''/g")
            printf '%s\n' 'Run this command to add WDT to your PATH.'
            printf "  export PATH='%s':\"\$PATH\"\n" "$quoted_bin_dir"
            ;;
    esac
}

main "$@"
