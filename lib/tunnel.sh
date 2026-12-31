# shellcheck shell=bash
#
# Publishing through a Cloudflare Tunnel (GROVE_PUBLISH="tunnel").
#
# One small container per zone holds an outgoing connection to Cloudflare, which ends HTTPS with its own
# certificate. So there is no certificate here, no renewal, no port forwarded on the router, no home address
# to follow, no proxy in macOS and no sudo. The container is on the stack's own network and reaches each
# project's web container by name: no pinned ports either.
#
# Cloudflare's free certificate covers *.<domain>, not *.dev.<domain>: a zone one level deeper needs its
# Advanced Certificate Manager.
#
#   <store>/tunnel/cert.pem           the login (cloudflared's own file)
#   <store>/tunnel/credentials.json   the tunnel's key
#   <store>/tunnel/sites/<project>    one project's rules
#   <store>/tunnel/config.yml         put together from them

# shellcheck disable=SC2034  # read in bin/grove
PUBLISH="${GROVE_PUBLISH:-proxy}"           # proxy | tunnel
TUNNEL_NETWORK="${GROVE_TUNNEL_NETWORK:-ddev_default}"
TUNNEL_SERVICE="${GROVE_TUNNEL_SERVICE:-https://ddev-${PROJECT}-web:443}"
TUNNEL_IMAGE="${GROVE_TUNNEL_IMAGE:-cloudflare/cloudflared:2026.12.2}"
TUNNEL_NAME="grove-$(printf '%s' "${ZONE:-none}" | tr '.' '-')"
TUNNEL_DIR="${GROVE_TUNNEL_DIR:-$HOME/.local/share/grove/${ZONE:-none}/tunnel}"

# cloudflared, in a container. As this user: the files it writes are keys, and stay private to the user.
tunnel_client() {
	docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tunnel -e TUNNEL_ORIGIN_CERT=/tunnel/cert.pem \
		-v "$TUNNEL_DIR:/tunnel" "$TUNNEL_IMAGE" "$@"
}

tunnel_id() { sed -n 's/.*"TunnelID":"\([0-9a-f-]*\)".*/\1/p' "$TUNNEL_DIR/credentials.json" 2>/dev/null; }

tunnel_running() { [ "$(docker inspect -f '{{.State.Running}}' "$TUNNEL_NAME" 2>/dev/null)" = "true" ]; }

# The local name behind a public one: wt1-shop.<zone> is shop-wt1.<local zone>
tunnel_local_name() { # <public name>
	local label="${1%."$ZONE"}"
	[ "$label" = "$PROJECT" ] && { printf '%s.%s' "$PROJECT" "$LOCAL_ZONE"; return; }
	printf '%s-%s.%s' "$PROJECT" "${label%-"$PROJECT"}" "$LOCAL_ZONE"
}

# Exact names: a tunnel's rules know "*." at the front and no other wildcard.
tunnel_rules() {
	local host
	for host in $(grove_host_list); do
		printf '  - hostname: %s\n    service: %s\n    originRequest:\n      noTLSVerify: true\n' "$host" "$TUNNEL_SERVICE"
		# The app hears its local name; cloudflared puts the visitor's name in X-Forwarded-Host, over anything sent
		[ "$UPSTREAM_HOST" = "local" ] && printf '      httpHostHeader: %s\n' "$(tunnel_local_name "$host")"
	done
	return 0
}

tunnel_config() { # <folder with the rules>
	local f
	printf '# Written by grove publish. Each project'\''s part: sites/<project>\n'
	printf 'tunnel: %s\ncredentials-file: /tunnel/credentials.json\ningress:\n' "$(tunnel_id)"
	for f in "$1"/*; do [ -f "$f" ] && cat "$f"; done
	# A name nobody claims is answered as such, not by another project's site
	printf '  - service: http_status:404\n'
}

# Checked before it replaces the running one, and put back when the container does not come up.
tunnel_apply() { # <folder with the new rules>
	local new="$1" out
	tunnel_config "$new" >"$TUNNEL_DIR/config.new.yml"
	out="$(tunnel_client tunnel --config /tunnel/config.new.yml ingress validate 2>&1)" \
		|| { rm -f "$TUNNEL_DIR/config.new.yml"; printf '%s\n' "$out" >&2; die "the new rules are not valid; nothing was changed"; }
	docker network inspect "$TUNNEL_NETWORK" >/dev/null 2>&1 \
		|| { rm -f "$TUNNEL_DIR/config.new.yml"; die "there is no Docker network $TUNNEL_NETWORK yet: start a project first"; }
	mv "$TUNNEL_DIR/config.new.yml" "$TUNNEL_DIR/config.yml"
	mkdir -p "$TUNNEL_DIR/sites"
	if [ "$new" != "$TUNNEL_DIR/sites" ]; then
		rm -f "$TUNNEL_DIR/sites/$PROJECT"
		[ -f "$new/$PROJECT" ] && cp "$new/$PROJECT" "$TUNNEL_DIR/sites/$PROJECT"
	fi
	docker rm -f "$TUNNEL_NAME" >/dev/null 2>&1
	docker run -d --name "$TUNNEL_NAME" --restart unless-stopped --memory 128m --network "$TUNNEL_NETWORK" \
		--user "$(id -u):$(id -g)" -v "$TUNNEL_DIR:/tunnel:ro" "$TUNNEL_IMAGE" \
		tunnel --no-autoupdate --config /tunnel/config.yml run >/dev/null || die "the tunnel's container did not start"
}

# Once per zone and computer: sign in at Cloudflare (a page in the browser), make the tunnel.
tunnel_setup() {
	grove_require_zone
	require_tools "docker:start Docker"
	(umask 077; mkdir -p "$TUNNEL_DIR/sites")
	if [ ! -f "$TUNNEL_DIR/cert.pem" ]; then
		printf 'Open the address below, choose the domain of %s and allow it.\n\n' "$ZONE"
		# cloudflared keeps the login in $HOME/.cloudflared
		docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tunnel -v "$TUNNEL_DIR:/tunnel" "$TUNNEL_IMAGE" tunnel login \
			|| die "the sign-in was not finished"
		mv "$TUNNEL_DIR/.cloudflared/cert.pem" "$TUNNEL_DIR/cert.pem" && chmod 600 "$TUNNEL_DIR/cert.pem"
	fi
	[ -n "$(tunnel_id)" ] || {
		tunnel_client tunnel create --credentials-file /tunnel/credentials.json "$TUNNEL_NAME" || die "the tunnel was not made"
		chmod 600 "$TUNNEL_DIR/credentials.json"
	}
	ok "tunnel $TUNNEL_NAME ($(tunnel_id))"
	printf '\nNext: grove publish in each project, then  grove tunnel dns  to send the names there.\n'
}

# The moment the names change over. Shows what is there first, since that is what a way back needs.
tunnel_dns() { # [--yes]
	grove_require_zone
	[ -n "$(tunnel_id)" ] || die "no tunnel yet: grove tunnel setup"
	local name
	printf 'Now:\n'
	for name in "$ZONE" "*.$ZONE"; do printf '  %-28s %s\n' "$name" "$(dig +short "${name/\*/grove-probe}" | tr '\n' ' ')"; done
	printf 'Then:\n  both a proxied CNAME to %s.cfargotunnel.com\n' "$(tunnel_id)"
	[ "${1:-}" = "--yes" ] || { printf '\nNothing was changed. To do it:  grove tunnel dns --yes\nWhatever else writes these records (an address updater) has to stop first.\n'; return 0; }
	tunnel_running || die "the tunnel is not running: grove publish first"
	for name in "$ZONE" "*.$ZONE"; do
		tunnel_client tunnel route dns --overwrite-dns "$(tunnel_id)" "$name" || die "the record for $name was not changed"
	done
	ok "$ZONE and *.$ZONE go through the tunnel"
}

tunnel_publish() {
	grove_require_zone
	[ -n "$(tunnel_id)" ] || die "no tunnel for $ZONE on this computer yet: grove tunnel setup"
	local new; new="$(mktemp -d)" || die "could not create a temp folder"
	cp "$TUNNEL_DIR/sites/"* "$new/" 2>/dev/null
	tunnel_rules >"$new/$PROJECT"
	tunnel_apply "$new"; rm -rf "$new"
	ok "$PROJECT is served by the tunnel: $(grove_host_list)"
}

tunnel_unpublish() {
	grove_require_zone
	[ -f "$TUNNEL_DIR/sites/$PROJECT" ] || { ok "$PROJECT was not published"; return 0; }
	local new; new="$(mktemp -d)" || die "could not create a temp folder"
	cp "$TUNNEL_DIR/sites/"* "$new/"; rm -f "$new/$PROJECT"
	tunnel_apply "$new"; rm -rf "$new"
	ok "$PROJECT is no longer served; its names answer 404"
}

tunnel_status() {
	grove_require_zone
	printf '\n  %sPublic hosting — %s, through a Cloudflare Tunnel%s\n\n' "$C_BOLD" "$ZONE" "$C_OFF"
	[ -n "$(tunnel_id)" ] || { bad "no tunnel yet: grove tunnel setup"; return 1; }
	local rc=0 code host
	if tunnel_running; then ok "the tunnel is running ($TUNNEL_NAME)"; else bad "the tunnel is not running: grove publish"; rc=1; fi
	if [ ! -f "$TUNNEL_DIR/sites/$PROJECT" ]; then bad "$PROJECT is not published: grove publish"; rc=1
	elif [ "$(tunnel_rules)" != "$(cat "$TUNNEL_DIR/sites/$PROJECT")" ]; then bad "$PROJECT's names changed since the last  grove publish"; rc=1
	else ok "$PROJECT is published"; fi
	host="$(grove_host_list)"; host="${host%% *}"
	code="$(curl -s -o /dev/null --max-time 15 -w '%{http_code}' "https://$host/" 2>/dev/null)"
	case "$code" in
	000) bad "https://$host/ does not answer (DNS: grove tunnel dns; certificate: does Cloudflare's cover *.$ZONE?)"; rc=1 ;;
	5*)  bad "https://$host/ answers $code: is the project started?"; rc=1 ;;
	*)   ok "https://$host/ answers $code" ;;
	esac
	return "$rc"
}
