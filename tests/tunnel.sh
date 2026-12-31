#!/usr/bin/env bash
#
# Publishing through a Cloudflare Tunnel. No account and no network: `docker` and `curl` are stubs on PATH
# that write down what they were asked.

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT
pass=0; fail=0
is() { if [ "$2" = "$3" ]; then pass=$((pass+1)); printf '  PASS %s\n' "$1"; else fail=$((fail+1)); printf '  FAIL %s\n       expected: %s\n       got:      %s\n' "$1" "$2" "$3"; fi; }
has() { case "$3" in *"$2"*) is "$1" y y ;; *) is "$1" "contains: $2" "$3" ;; esac; }
hasnt() { case "$3" in *"$2"*) is "$1" "without: $2" "$3" ;; *) is "$1" y y ;; esac; }

mkdir -p "$S/bin" "$S/t/sites"
cat >"$S/bin/docker" <<EOF
#!/bin/sh
echo "\$*" >>"$S/log"
case "\$*" in
"inspect -f"*) [ -f "$S/up" ] && echo true ;;
*"ingress validate"*) [ ! -f "$S/invalid" ] ;;
"run -d"*) touch "$S/up"; echo id ;;
"rm -f"*) rm -f "$S/up" ;;
esac
EOF
printf '#!/bin/sh\nprintf 200\n' >"$S/bin/curl"; printf '#!/bin/sh\necho 192.0.2.1\n' >"$S/bin/dig"
chmod +x "$S/bin/"*; export PATH="$S/bin:$PATH"

project() { mkdir -p "$S/$1"; cat >"$S/$1/.grove.conf"; git -C "$S/$1" init -q -b main; }
g() { local p="$1"; shift; GROVE_TUNNEL_DIR="$S/t" GROVE_PROJECT_ROOT="$S/$p" "$HERE/bin/grove" "$@" 2>&1; }
project shop <<'EOF'
GROVE_PROJECT="shop"
GROVE_ZONE="dev.example.test"
GROVE_PUBLISH="tunnel"
GROVE_PUBLIC_MAIN=1
GROVE_SLOTS=2
EOF
project blog <<'EOF'
GROVE_PROJECT="blog"
GROVE_ZONE="dev.example.test"
GROVE_PUBLISH="tunnel"
GROVE_PUBLIC_MAIN=1
GROVE_SLOTS=1
GROVE_UPSTREAM_HOST="local"
EOF

has "publish without a tunnel names the first step" "grove tunnel setup" "$(g shop publish)"
printf '{"AccountTag":"a","TunnelSecret":"s","TunnelID":"11111111-2222-3333-4444-555555555555"}' >"$S/t/credentials.json"
has "publish" "shop is served" "$(g shop publish)"
g blog publish >/dev/null
c="$(cat "$S/t/config.yml")"
has "the main name" "hostname: shop.dev.example.test" "$c"
has "a slot's name" "hostname: wt2-shop.dev.example.test" "$c"
hasnt "no slot that is not there" "wt3-shop" "$c"
has "the web container by its name, no port of the computer" "service: https://ddev-shop-web:443" "$c"
has "the second project beside the first" "service: https://ddev-blog-web:443" "$c"
has "the local name for an app that wants it" "httpHostHeader: blog-wt1.ddev.site" "$c"
has "…and for its main site" "httpHostHeader: blog.ddev.site" "$c"
hasnt "not for the others" "httpHostHeader: shop" "$c"
is "a name nobody claims gets 404, last" "  - service: http_status:404" "$(tail -1 "$S/t/config.yml")"
has "the container comes back after a restart" "--restart unless-stopped" "$(cat "$S/log")"
g shop publish >/dev/null; is "publishing twice changes nothing" "$c" "$(cat "$S/t/config.yml")"
has "status" "https://shop.dev.example.test/ answers 200" "$(g shop status)"
sed -i.bak 's/SLOTS=2/SLOTS=3/' "$S/shop/.grove.conf"
has "status sees names that changed" "names changed since" "$(g shop status)"
touch "$S/invalid"; has "rules that are not valid are refused" "nothing was changed" "$(g shop publish)"
is "…and the running ones stay" "$c" "$(cat "$S/t/config.yml")"; rm "$S/invalid"
: >"$S/log"; has "dns alone only shows" "Nothing was changed" "$(g shop tunnel dns)"
hasnt "…and calls nothing" "route dns" "$(cat "$S/log")"
g shop tunnel dns --yes >/dev/null; has "dns --yes changes the wildcard" "route dns --overwrite-dns 11111111-2222-3333-4444-555555555555 *.dev.example.test" "$(cat "$S/log")"
g shop unpublish >/dev/null; c="$(cat "$S/t/config.yml")"
hasnt "unpublish takes the project away" "shop.dev" "$c"; has "…and leaves the other" "blog.dev" "$c"
has "no certificate to issue" "Cloudflare holds the certificate" "$(g shop cert)"

printf '\n%s passed, %s failed\n' "$pass" "$fail"; [ "$fail" -eq 0 ]
