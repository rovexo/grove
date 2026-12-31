# shellcheck shell=bash
#
# Publishing through a Cloudflare Tunnel (GROVE_PUBLISH="tunnel").
#
# One small container per zone holds an outgoing connection to Cloudflare, which ends HTTPS with its own
# certificate. So there is no certificate here, no renewal, no port forwarded on the router, no home address
# to follow, no proxy in macOS and no sudo. The container is on the stack's own network and reaches each
# project's web container by name: no pinned ports either.
#
# Cloudflare's free certificate covers *.<domain>, not *.dev.<domain>. So the names stand directly under the
# domain, with GROVE_PUBLIC_PREFIX to tell them from its others. Each gets a DNS record of its own, never a
# wildcard, and a record that is there already is never overwritten: the domain is not grove's.
#
#   <store>/tunnel/cert.pem           the login (cloudflared's own file)
#   <store>/tunnel/credentials.json   the tunnel's key
#   <store>/tunnel/sites/<project>    one project's rules
#   <store>/tunnel/config.yml         put together from them
#   <store>/tunnel/names/<project>    the worktrees published, where they are named freely (GROVE_NAMING="free")
#   <store>/tunnel/records            the DNS records made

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

# "main" for the main site, then the worktrees: the fixed slots, or the free names that were added
tunnel_worktrees() {
	[ "${GROVE_PUBLIC_MAIN:-0}" = "1" ] && echo main
	if [ "$NAMING" = "free" ]; then cat "$TUNNEL_DIR/names/$PROJECT" 2>/dev/null; else seq -f 'wt%g' 1 "$SLOTS"; fi
	return 0
}

tunnel_host() { if [ "$1" = main ]; then grove_public_host; else grove_public_host "$1"; fi; }

tunnel_hosts() { local wt; for wt in $(tunnel_worktrees); do tunnel_host "$wt"; echo; done; }

# Exact names: a tunnel's rules know "*." at the front and no other wildcard.
tunnel_rules() {
	local wt host
	for wt in $(tunnel_worktrees); do
		host="$(tunnel_host "$wt")"
		[ "$wt" = main ] && wt=""
		printf '  - hostname: %s\n    service: %s\n    originRequest:\n      noTLSVerify: true\n' "$host" "$TUNNEL_SERVICE"
		# The app hears its local name; cloudflared puts the visitor's name in X-Forwarded-Host, over anything sent
		[ "$UPSTREAM_HOST" = "local" ] && printf '      httpHostHeader: %s\n' "$PROJECT${wt:+-$wt}.$LOCAL_ZONE"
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
	rm -f "$TUNNEL_DIR/config.before.yml"
	[ -f "$TUNNEL_DIR/config.yml" ] && cp "$TUNNEL_DIR/config.yml" "$TUNNEL_DIR/config.before.yml"
	mv "$TUNNEL_DIR/config.new.yml" "$TUNNEL_DIR/config.yml"
	# The new container connects first and the old one goes then: the other sites are not cut off meanwhile
	docker rm -f "$TUNNEL_NAME-next" >/dev/null 2>&1
	if ! docker run -d --name "$TUNNEL_NAME-next" --restart unless-stopped --memory 128m --network "$TUNNEL_NETWORK" \
		--user "$(id -u):$(id -g)" -v "$TUNNEL_DIR:/tunnel:ro" "$TUNNEL_IMAGE" \
		tunnel --no-autoupdate --config /tunnel/config.yml run >/dev/null || ! tunnel_connected "$TUNNEL_NAME-next"; then
		docker logs "$TUNNEL_NAME-next" 2>&1 | tail -3 >&2
		docker rm -f "$TUNNEL_NAME-next" >/dev/null 2>&1
		if [ -f "$TUNNEL_DIR/config.before.yml" ]; then mv "$TUNNEL_DIR/config.before.yml" "$TUNNEL_DIR/config.yml"; else rm -f "$TUNNEL_DIR/config.yml"; fi
		die "the tunnel did not connect; what ran before still runs"
	fi
	rm -f "$TUNNEL_DIR/config.before.yml"
	docker stop "$TUNNEL_NAME" >/dev/null 2>&1; docker rm -f "$TUNNEL_NAME" >/dev/null 2>&1
	docker rename "$TUNNEL_NAME-next" "$TUNNEL_NAME" || die "the tunnel runs, but as $TUNNEL_NAME-next"
	mkdir -p "$TUNNEL_DIR/sites"
	if [ "$new" != "$TUNNEL_DIR/sites" ]; then
		rm -f "$TUNNEL_DIR/sites/$PROJECT"
		[ -f "$new/$PROJECT" ] && cp "$new/$PROJECT" "$TUNNEL_DIR/sites/$PROJECT"
	fi
	return 0
}

tunnel_connected() { # <container>
	local n
	for n in $(seq "${GROVE_TUNNEL_WAIT:-30}"); do
		# All of the output: grep -q would end the pipe early
		docker logs "$1" 2>&1 | grep 'Registered tunnel connection' >/dev/null && return 0
		sleep 1
	done
	return 1
}

# Once per zone and computer: sign in at Cloudflare (a page in the browser), make the tunnel.
tunnel_setup() {
	grove_require_zone
	require_tools "docker:start Docker"
	(umask 077; mkdir -p "$TUNNEL_DIR/sites")
	if [ ! -f "$TUNNEL_DIR/cert.pem" ]; then
		printf 'Open the address below, choose the domain of %s and allow it.\nIt is waited for about nine minutes.\n\n' "$ZONE"
		# cloudflared keeps the login in $HOME/.cloudflared
		docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tunnel -v "$TUNNEL_DIR:/tunnel" "$TUNNEL_IMAGE" tunnel login \
			|| die "the sign-in was not finished in time. Run it again; or, if the browser downloaded cert.pem, move that to $TUNNEL_DIR/cert.pem first"
		mv "$TUNNEL_DIR/.cloudflared/cert.pem" "$TUNNEL_DIR/cert.pem" && chmod 600 "$TUNNEL_DIR/cert.pem"
	fi
	[ -n "$(tunnel_id)" ] || {
		tunnel_client tunnel create --credentials-file /tunnel/credentials.json "$TUNNEL_NAME" || die "the tunnel was not made"
		chmod 600 "$TUNNEL_DIR/credentials.json"
	}
	ok "tunnel $TUNNEL_NAME ($(tunnel_id))"
	printf '\nNext: grove publish in each project.\n'
}

# One record per name, once: those made are noted. cloudflared refuses a name that has another record.
tunnel_records() {
	local host out rc=0
	for host in $(tunnel_hosts); do
		grep -qxF "$host" "$TUNNEL_DIR/records" 2>/dev/null && continue
		if out="$(tunnel_client tunnel route dns "$(tunnel_id)" "$host" 2>&1)"; then
			printf '%s\n' "$host" >>"$TUNNEL_DIR/records"
		else
			bad "no DNS record for $host: $(printf '%s' "$out" | tail -1)"; rc=1
		fi
	done
	return "$rc"
}

tunnel_publish() {
	grove_require_zone
	[ -n "$(tunnel_id)" ] || die "no tunnel for $ZONE on this computer yet: grove tunnel setup"
	local new; new="$(mktemp -d)" || die "could not create a temp folder"
	cp "$TUNNEL_DIR/sites/"* "$new/" 2>/dev/null
	tunnel_rules >"$new/$PROJECT"
	tunnel_apply "$new"; rm -rf "$new"
	tunnel_records || return 1
	ok "$PROJECT is served by the tunnel: $(tunnel_hosts | tr '\n' ' ')"
}

# A call to Cloudflare with the key of the sign-in, which is for this one domain. It stays out of the process list.
tunnel_api() { # <method> <path below the zone>
	local login
	login="$(sed '/-----/d' "$TUNNEL_DIR/cert.pem" 2>/dev/null | tr -d '\n' | base64 -d 2>/dev/null)"
	[ -n "$login" ] || return 1
	printf 'header = "Authorization: Bearer %s"\n' "$(jq -r .apiToken <<<"$login")" \
		| curl -sS --max-time 20 -K - -X "$1" "https://api.cloudflare.com/client/v4/zones/$(jq -r .zoneID <<<"$login")/$2"
}

# Only a record that leads to this tunnel, whoever made it: any other one is not grove's.
tunnel_record_remove() { # <public name>
	local id
	id="$(tunnel_api GET "dns_records?type=CNAME&name=$1" | jq -r --arg to "$(tunnel_id).cfargotunnel.com" \
		'.result[]? | select(.content == $to) | .id' 2>/dev/null | head -1)"
	if [ -n "$id" ] && [ "$(tunnel_api DELETE "dns_records/$id" | jq -r .success 2>/dev/null)" = "true" ]; then
		grep -vxF "$1" "$TUNNEL_DIR/records" 2>/dev/null >"$TUNNEL_DIR/records.new"; mv "$TUNNEL_DIR/records.new" "$TUNNEL_DIR/records"
		return 0
	fi
	warn "the DNS record of $1 is still there; the name answers 404"
	return 1
}

# One at a time: two worktrees made at once would each write the list without the other
tunnel_lock() {
	local n=0
	mkdir -p "$TUNNEL_DIR/names"
	until mkdir "$TUNNEL_DIR/lock" 2>/dev/null; do
		n=$((n + 1)); [ "$n" -lt 60 ] || die "another grove is publishing (or was cut off: remove $TUNNEL_DIR/lock)"
		sleep 1
	done
	trap 'rmdir "$TUNNEL_DIR/lock" 2>/dev/null' EXIT
}

tunnel_name() { # add|remove <worktree>
	local list="$TUNNEL_DIR/names/$PROJECT" wt="${2:-}" host label
	grove_require_zone
	[ "$NAMING" = "free" ] || die "this project publishes fixed slots: grove publish"
	[[ "$wt" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] && [ "$wt" != main ] || die "a name is small letters, digits and hyphens"
	host="$(tunnel_host "$wt")"; label="${host%%.*}"
	[ "${#label}" -le 63 ] || die "$label has ${#label} characters, and a DNS name allows 63: choose a shorter name"
	[ -n "$(tunnel_id)" ] || die "no tunnel for $ZONE on this computer yet: grove tunnel setup"
	tunnel_lock
	touch "$list"; cp "$list" "$list.before"
	grep -vxF "$wt" "$list.before" >"$list"
	[ "$1" = add ] && printf '%s\n' "$wt" >>"$list"
	# In a shell of its own, since a refusal ends it: the list then goes back
	if ! (tunnel_publish) >/dev/null; then mv "$list.before" "$list"; die "$host was not changed"; fi
	rm -f "$list.before"
	if [ "$1" = add ]; then ok "https://$host/"; else tunnel_record_remove "$host" && ok "$host is gone"; return 0; fi
}

tunnel_unpublish() {
	grove_require_zone
	[ -f "$TUNNEL_DIR/sites/$PROJECT" ] || { ok "$PROJECT was not published"; return 0; }
	local new; new="$(mktemp -d)" || die "could not create a temp folder"
	local hosts; hosts="$(sed -n 's/^  - hostname: //p' "$TUNNEL_DIR/sites/$PROJECT")"
	cp "$TUNNEL_DIR/sites/"* "$new/"; rm -f "$new/$PROJECT"
	tunnel_apply "$new"; rm -rf "$new"
	local host
	for host in $hosts; do tunnel_record_remove "$host"; done
	rm -f "$TUNNEL_DIR/names/$PROJECT"
	ok "$PROJECT is no longer served"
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
	host="$(tunnel_hosts | head -1)"
	[ -n "$host" ] || return "$rc"
	code="$(curl -s -o /dev/null --max-time 15 -w '%{http_code}' "https://$host/" 2>/dev/null)"
	case "$code" in
	000) bad "https://$host/ does not answer (a new name takes a minute; else: grove publish)"; rc=1 ;;
	5*)  bad "https://$host/ answers $code: is the project started?"; rc=1 ;;
	*)   ok "https://$host/ answers $code" ;;
	esac
	return "$rc"
}
