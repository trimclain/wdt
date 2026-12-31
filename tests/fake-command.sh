#!/bin/bash

set -eu

command_name=${0##*/}
if [[ $command_name == sudo ]]; then
    printf '%s\n' "sudo $*" >> "$WDT_TEST_ROOT/calls"
    case "$#:$*" in
        '2:-n true' | '1:-v') exit 0 ;;
    esac
    command_name=$1
    shift
else
    printf '%s\n' "$command_name $*" >> "$WDT_TEST_ROOT/calls"
fi

unexpected() {
    printf 'Unexpected call: %s %s\n' "$command_name" "$*" >> "$WDT_TEST_ROOT/unexpected"
    exit 99
}

inject_failure() {
    if [[ -f $WDT_TEST_ROOT/fail-"$command_name" ]]; then
        rm -- "$WDT_TEST_ROOT/fail-$command_name"
        printf 'Injected %s failure\n' "$command_name" >&2
        exit 1
    fi
}

observe_site() {
    local available="$WDT_TEST_ROOT/nginx/sites-available/$WDT_TEST_SITE"
    local enabled="$WDT_TEST_ROOT/nginx/sites-enabled/$WDT_TEST_SITE"
    local observed="$WDT_TEST_ROOT/observed/$command_name"
    rm -f -- "$observed.site" "$observed.link"
    if [[ -f $available ]]; then
        cat -- "$available" > "$observed.site"
    fi
    if [[ -L $enabled ]]; then
        readlink -- "$enabled" > "$observed.link"
    fi
}

case "$command_name:$*" in
    'apt-get:install -y nginx')
        [[ $# == 3 ]] || unexpected "$@"
        inject_failure
        ;;
    'npm:init -y')
        [[ $# == 2 ]] || unexpected "$@"
        inject_failure
        printf '{}\n' > package.json
        ;;
    'npm:install express')
        [[ $# == 2 ]] || unexpected "$@"
        inject_failure
        mkdir -p node_modules/express
        if [[ -f $WDT_TEST_ROOT/npm-background ]]; then
            /usr/bin/sleep 15 > /dev/null 2>&1 &
            printf '%s\n' "$!" > "$WDT_TEST_ROOT/npm-worker"
        fi
        ;;
    'fnm:install --lts' | 'node:--check app.js')
        [[ $# == 2 ]] || unexpected "$@"
        inject_failure
        ;;
    'node:-e ')
        [[ $# == 2 ]] || unexpected "$@"
        [[ ! -f $WDT_TEST_ROOT/broken-node ]]
        ;;
    'node:- '*)
        [[ $# == 2 && $2 =~ ^[0-9]+$ ]] || unexpected "$@"
        if [[ -f $WDT_TEST_ROOT/busy-port-$2 ]]; then
            exit 3
        fi
        ;;
    'nginx:-t' | 'systemctl:reload nginx')
        case "$command_name:$#" in
            nginx:1 | systemctl:2) ;;
            *) unexpected "$@" ;;
        esac
        observe_site
        inject_failure
        ;;
    'whoami:') printf 'wdt-test\n' ;;
    'certbot:--nginx '*)
        [[ $# == 10 && $1 == --nginx && $2 == -d && $3 =~ ^[a-z0-9.-]+$ && $4 == -d &&
            $5 == "www.$3" && $6 == --email && $7 == owner@example.test &&
            $8 == --agree-tos && $9 == --no-eff-email && ${10} == --redirect ]] || unexpected "$@"
        observe_site
        inject_failure
        site="$WDT_TEST_ROOT/nginx/sites-available/$3"
        awk '{ sub(/^    listen 80;$/, "    listen 443 ssl; # managed by Certbot"); print }' \
            "$site" > "$WDT_TEST_ROOT/tls-site"
        cat -- "$WDT_TEST_ROOT/tls-site" > "$site"
        printf '%s\n' "$3" "$5" > "$WDT_TEST_ROOT/certificates/$3"
        ;;
    'crontab:-l')
        if [[ ! -f $WDT_TEST_ROOT/crontab ]]; then
            printf 'no crontab for wdt-test\n' >&2
            exit 1
        fi
        cat -- "$WDT_TEST_ROOT/crontab"
        ;;
    'crontab:'*)
        [[ $# == 1 && $(realpath -m -- "$1") == "$WDT_TEST_ROOT/tmp/"* ]] || unexpected "$@"
        cat -- "$1" > "$WDT_TEST_ROOT/crontab"
        ;;
    'mkdir:-p -- '* | 'mktemp:-d -- '* | 'tee:-- '* | 'mv:-fT -- '* | 'mv:-T -- '* | 'ln:-sT -- '* | 'rm:-f -- '* | 'rm:-rf -- '*)
        # Only forward the filesystem operations used by WDT. Check resolved
        # paths too, so no argument can reach outside the test's Nginx tree.
        args=("$@")
        if [[ $1 != -- ]]; then
            shift
        fi
        shift
        for path in "$@"; do
            [[ $path == "$WDT_TEST_ROOT/nginx/"* && $(realpath -m -- "$path") == "$WDT_TEST_ROOT/nginx/"* ]] ||
                unexpected "${args[@]}"
        done
        if [[ ${args[-1]} == "$WDT_TEST_ROOT/nginx/.wdt/$WDT_TEST_SITE" &&
            (($command_name == mv && ${args[0]} == -fT) || ($command_name == rm && ${args[0]} == -f)) ]]; then
            inject_failure
        fi
        exec "/usr/bin/$command_name" "${args[@]}"
        ;;
    *) unexpected "$@" ;;
esac
