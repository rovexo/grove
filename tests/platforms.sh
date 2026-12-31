#!/usr/bin/env bash
#
# wire, wire --check, the site command, the laravel and symfony profiles, the main site's public name and
# the translated Host. No root, no DNS, no container stack: `ddev` is a stub on PATH, and the proxy is a
# second Caddy on :8444 with its own scratch zone.

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
G="$HERE/bin/grove"
S="$(mktemp -d)"; S="$(cd "$S" && pwd -P)"
ZONE="platforms-$$.grove.test"
STORE="$HOME/.local/share/grove/$ZONE"
PIDS=""
cleanup() { for p in $PIDS; do kill "$p" 2>/dev/null; done; rm -rf "$S" "$STORE"; }
trap cleanup EXIT

pass=0; fail=0
is() { if [ "$2" = "$3" ]; then pass=$((pass+1)); printf '  PASS %s\n' "$1"; else fail=$((fail+1)); printf '  FAIL %s\n       expected: %s\n       got:      %s\n' "$1" "$2" "$3"; fi; }
has() { case "$3" in *"$2"*) is "$1" y y ;; *) is "$1" "contains: $2" "$3" ;; esac; }
hasnt() { case "$3" in *"$2"*) is "$1" "without: $2" "$3" ;; *) is "$1" y y ;; esac; }

mkdir -p "$S/bin"
cat >"$S/bin/ddev" <<'EOF'
#!/bin/sh
case "$1" in describe) echo '{"raw":{"status":"running"}}' ;; esac
exit 0
EOF
chmod +x "$S/bin/ddev"
export PATH="$S/bin:$PATH"

project() { # <name> — .grove.conf on stdin
	mkdir -p "$S/$1/.ddev"; cat >"$S/$1/.grove.conf"
	git -C "$S/$1" init -q -b main
	git -C "$S/$1" -c user.name=t -c user.email=t@example.test commit -q --allow-empty -m start
}
g() { local p="$1"; shift; GROVE_PROJECT_ROOT="$S/$p" "$G" "$@" 2>&1; }

echo "1. wire"
project shop <<EOF
GROVE_PROJECT="shop"
GROVE_ZONE="$ZONE"
GROVE_SLOTS=2
GROVE_PUBLIC_MAIN=1
GROVE_PLATFORM="laravel"
GROVE_APP_ROOT="docroot"
GROVE_WIRE="hostnames vhost self-connect sync"
GROVE_SYNC_IGNORE+=("node_modules" "tests/test-results" "/docroot/images" "scratch/*/" "!scratch/shared")
EOF
mkdir -p "$S/shop/.ddev/mutagen"
printf '#ddev-generated\nsync:\n  defaults:\n    ignore:\n      paths:\n        - "/.git"\n    symlink:\n      mode: "posix-raw"\n' >"$S/shop/.ddev/mutagen/mutagen.yml"
g shop wire --check >/dev/null; is "--check fails before the files are derived" 1 $?
is "--check wrote nothing" no "$([ -e "$S/shop/.ddev/config.grove.yaml" ] && echo yes || echo no)"
g shop wire >/dev/null; is "wire succeeds" 0 $?
m="$(cat "$S/shop/.ddev/mutagen/mutagen.yml")"
hasnt "ddev's marker is gone" "#ddev-generated" "$m"
has "the file's own entries survive" '- "/.git"' "$m"
has "…and its settings" 'mode: "posix-raw"' "$m"
has "slash-free: at every depth" '- "node_modules"' "$m"
has "with a slash: the main checkout" '- "/tests/test-results"' "$m"
has "…and every worktree" '- "/.claude/worktrees/*/tests/test-results"' "$m"
has "leading slash: the main checkout" '- "/docroot/images"' "$m"
hasnt "…only" '*/docroot/images' "$m"
has "an exception, in the main checkout" '- "!/scratch/shared"' "$m"
has "…and in every worktree" '- "!/.claude/worktrees/*/scratch/shared"' "$m"
has "overflow worktrees are left out" 'noslot-*' "$m"
sc="$(cat "$S/shop/.ddev/docker-compose.self-connect.yaml")"
has "self-connect: local main" "shop.ddev.site:127.0.0.1" "$sc"
has "self-connect: a public slot" "wt2-shop.$ZONE:127.0.0.1" "$sc"
has "self-connect: the public main name" "\"shop.$ZONE:127.0.0.1" "$sc"
has "the vhost serves the app's public folder" '$grovewt/docroot/public;' "$(cat "$S/shop/.ddev/nginx_full/grove-worktrees.conf")"
if command -v ruby >/dev/null 2>&1; then
	for f in mutagen/mutagen.yml docker-compose.self-connect.yaml config.grove.yaml; do
		ruby -ryaml -e 'YAML.load_file(ARGV[0])' "$S/shop/.ddev/$f" 2>/dev/null; is "$f is YAML" 0 $?
	done
fi
g shop wire --check >/dev/null; is "--check passes afterwards" 0 $?
cp "$S/shop/.ddev/mutagen/mutagen.yml" "$S/before"; g shop wire >/dev/null
is "wiring twice changes nothing" "" "$(diff "$S/before" "$S/shop/.ddev/mutagen/mutagen.yml")"
sed -i '' 's/GROVE_SLOTS=2/GROVE_SLOTS=3/' "$S/shop/.grove.conf"
g shop wire --check >/dev/null; is "a changed slot count is noticed" 1 $?

echo "2. the site command"
project own <<'EOF'
GROVE_PROJECT="own"
GROVE_SLOTS=2
GROVE_SITE_COMMAND="tools/site.sh"
EOF
mkdir -p "$S/own/tools"
printf '#!/bin/sh\necho "$1 $2" >>calls\n[ ! -e refuse ]\n' >"$S/own/tools/site.sh"; chmod +x "$S/own/tools/site.sh"
g own create first >/dev/null
is "nothing is built by create" no "$([ -e "$S/own/calls" ] && echo yes || echo no)"
touch "$S/own/refuse"; g own provision wt1 >/dev/null; is "a refused build is a failure" 1 $?
is "…and the slot still wants one" yes "$([ -e "$S/own/.claude/worktrees/wt1/.grove-provision-pending" ] && echo yes || echo no)"
rm "$S/own/refuse"; g own provision wt1 >/dev/null; is "a build that works" 0 $?
is "…clears the marker" no "$([ -e "$S/own/.claude/worktrees/wt1/.grove-provision-pending" ] && echo yes || echo no)"
g own sync-db wt1 >/dev/null
is "the project's command was called, from the main checkout" "provision wt1,provision wt1,reseed wt1" "$(paste -sd, "$S/own/calls")"
g own remove wt1 --force >/dev/null
is "remove is not passed on unless asked" 0 "$(grep -c '^remove' "$S/own/calls")"
printf 'GROVE_SITE_REMOVE=1\n' >>"$S/own/.grove.conf"
g own create second >/dev/null; g own remove wt1 --force >/dev/null
is "…and is when asked" 1 "$(grep -c '^remove wt1' "$S/own/calls")"

echo "3. profiles"
prof() { # <platform> <env file> <content>
	mkdir -p "$S/p-$1/docroot" "$S/p-$1-wt/docroot"; printf '%b' "$3" >"$S/p-$1/docroot/$2"
	# shellcheck disable=SC1090,SC2034
	( set +u; GROVE_APP="docroot/"; . "$HERE/profiles/$1.sh"
	  echo "main=$(grove_profile_main_db "$S/p-$1")"
	  grove_profile_write_config "$S/p-$1" "$S/p-$1-wt" wt1 wt1 shop-wt1.ddev.site /x; cat "$S/p-$1-wt/docroot/$2" )
}
o="$(prof laravel .env 'APP_KEY=base64:abc\nAPP_URL="https://shop.ddev.site"\nDB_DATABASE=main\n')"
has "laravel: finds the main database" "main=main" "$o"
has "laravel: the slot's database" "DB_DATABASE=wt1" "$o"
has "laravel: the slot's address" 'APP_URL="https://shop-wt1.ddev.site"' "$o"
has "laravel: keeps the key" "APP_KEY=base64:abc" "$o"
o="$(prof symfony .env.local 'APP_SECRET=s\nDATABASE_URL="mysql://db:db@db:3306/main?serverVersion=8.4"\nDEFAULT_URI=https://shop.ddev.site\n')"
has "symfony: finds the main database" "main=main" "$o"
has "symfony: the slot's database" 'mysql://db:db@db:3306/wt1?serverVersion=8.4"' "$o"
has "symfony: the slot's address" 'DEFAULT_URI=https://shop-wt1.ddev.site' "$o"

echo "4. publishing"
mkdir -p "$S/caddy" "$S/sites" "$STORE/certs"
openssl req -x509 -newkey rsa:2048 -nodes -days 3 -keyout "$STORE/certs/_.$ZONE.key" -out "$STORE/certs/_.$ZONE.crt" \
	-subj "/CN=*.$ZONE" -addext "subjectAltName=DNS:*.$ZONE,DNS:$ZONE" >/dev/null 2>&1
printf '{\n\tadmin localhost:2021\n\thttp_port 8081\n\thttps_port 8444\n}\nimport %s/*.caddy\n' "$S/sites" >"$S/caddy/Caddyfile"
cat >"$S/up.py" <<'EOF'
import http.server, ssl, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        b=("%s host=%s public=%s"%(sys.argv[2],self.headers.get('Host'),self.headers.get('X-Public'))).encode()
        self.send_response(200); self.send_header('Content-Length',str(len(b))); self.end_headers(); self.wfile.write(b)
    def log_message(self,*a): pass
c=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(sys.argv[3],sys.argv[4])
s=http.server.HTTPServer(('127.0.0.1',int(sys.argv[1])),H); s.socket=c.wrap_socket(s.socket,server_side=True); s.serve_forever()
EOF
for x in first:39101 keeps:39102; do
	python3 "$S/up.py" "${x#*:}" "${x%%:*}" "$STORE/certs/_.$ZONE.crt" "$STORE/certs/_.$ZONE.key" >/dev/null 2>&1 & PIDS="$PIDS $!"
	project "${x%%:*}" <<EOF
GROVE_PROJECT="${x%%:*}"
GROVE_ZONE="$ZONE"
GROVE_UPSTREAM_PORT="${x#*:}"
GROVE_ACME_EMAIL="test@example.test"
GROVE_CADDYFILE="$S/caddy/Caddyfile"
GROVE_SITES_DIR="$S/sites"
GROVE_CADDY_ADMIN="localhost:2021"
GROVE_SLOTS=2
EOF
done
cat >>"$S/keeps/.grove.conf" <<'EOF'
GROVE_PUBLIC_MAIN=1
GROVE_UPSTREAM_HOST="local"
GROVE_PUBLIC_HOST_HEADER="X-Public"
EOF
touch "$S/sites/.keep"
caddy run --config "$S/caddy/Caddyfile" --adapter caddyfile >"$S/caddy/log" 2>&1 & PIDS="$PIDS $!"
sleep 3
g first publish >/dev/null; g keeps publish >"$S/pub"
IP="$(sed -n 's/^[[:space:]]*bind //p' "$S/sites/$ZONE.caddy" | head -1)"
ask() { curl -sk --max-time 5 --resolve "$1:8444:$IP" "https://$1:8444/"; }
is "the main site's public name, under its local Host" "keeps host=keeps.ddev.site public=keeps.$ZONE" "$(ask "keeps.$ZONE")"
is "a slot's public name, under its local Host" "keeps host=keeps-wt2.ddev.site public=wt2-keeps.$ZONE" "$(ask "wt2-keeps.$ZONE")"
is "the other project still hears the public name" "first host=wt1-first.$ZONE public=None" "$(ask "wt1-first.$ZONE")"
g keeps publish >/dev/null
is "publishing twice leaves one block" 1 "$(grep -c '# keeps — added by grove' "$S/sites/$ZONE.caddy")"
g keeps unpublish >/dev/null
is "unpublish gives the name back" "first host=keeps.$ZONE public=None" "$(ask "keeps.$ZONE")"


echo "the stack stopped: worktrees only, and nothing started"
mv "$S/bin/ddev" "$S/bin/ddev.running"
printf '#!/bin/sh\necho "$*" >>"%s/ddev.log"\ncase "$1" in describe) echo %s ;; *) exit 1 ;; esac\n' "$S" "'{\"raw\":{\"status\":\"stopped\"}}'" >"$S/bin/ddev"; chmod +x "$S/bin/ddev"
c() { git -C "$1" -c user.name=t -c user.email=t@example.test -c protocol.file.allow=always "${@:2}"; }
git init -q -b master "$S/comp"; c "$S/comp" commit -q --allow-empty -m one
project ahead <<EOF
GROVE_PROJECT="ahead"
GROVE_ZONE="$ZONE"
GROVE_PLATFORM="laravel"
GROVE_SUBMODULE="cbx"
GROVE_SUBMODULE_BASE="checkout"
GROVE_SITE_COMMAND="tools/site.sh"
GROVE_PATHS=()
EOF
mkdir -p "$S/ahead/.claude/hooks"; echo '{}' >"$S/ahead/.claude/settings.json"; echo one >"$S/ahead/.claude/hooks/h.sh"
c "$S/ahead" submodule add -q "$S/comp" cbx 2>/dev/null; c "$S/ahead" add -A; c "$S/ahead" commit -q -m sub
c "$S/ahead/cbx" switch -q -c laravel-host; c "$S/ahead/cbx" commit -q --allow-empty -m ahead
tip="$(git -C "$S/ahead/cbx" rev-parse HEAD)"
g ahead create work >/dev/null; is "create" 0 $?
W="$S/ahead/.claude/worktrees/wt1"
is "the submodule starts where the main checkout stands" "$tip" "$(git -C "$W/cbx" rev-parse HEAD)"
p="$(printf '{"name":"hooked","cwd":"%s"}' "$S/ahead" | (cd "$S/ahead" && "$G" hook create) 2>/dev/null)"
is "the hook makes a worktree and answers with its path" yes "$([ -n "$p" ] && [ -e "$p/.git" ] && echo yes || echo no)"
echo x >"$W/new.txt"; g ahead remove wt1 >/dev/null; is "remove refuses uncommitted work" 1 $?; rm "$W/new.txt"
echo x >"$W/cbx/new.txt"; g ahead remove wt1 >/dev/null; is "…in the submodule too" 1 $?; rm "$W/cbx/new.txt"
echo two >"$W/.claude/hooks/h.sh"; g ahead remove wt1 >/dev/null; is "…and an edited hook" 1 $?
printf '{"worktree_path":"%s"}' "$W" | (cd "$S/ahead" && "$G" hook remove) >/dev/null 2>&1; is "the remove hook keeps it" yes "$([ -e "$W/.git" ] && echo yes || echo no)"
echo one >"$W/.claude/hooks/h.sh"; g ahead remove wt1 >/dev/null; is "clean, it goes" no "$([ -e "$W" ] && echo yes || echo no)"
is "ddev was asked for its state and nothing else" "describe -j" "$(sort -u "$S/ddev.log")"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
