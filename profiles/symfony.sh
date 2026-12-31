# shellcheck shell=bash disable=SC2034
#
# Symfony. The application may sit below the checkout's root (GROVE_APP_ROOT="docroot").

GROVE_DOCROOT="${GROVE_APP}public"
GROVE_CONFIG_FILE="${GROVE_APP}.env.local"

GROVE_PATHS=(
	# Created, never copied: the compiled container holds the other checkout's absolute paths.
	"${GROVE_APP}var/cache:empty"
	"${GROVE_APP}var/log:empty"

	# A copy, not a link: Composer's autoloader works out the application's path from its own location, so
	# a linked vendor/ would load the main checkout's classes.
	"${GROVE_APP}vendor:clone"
	"${GROVE_APP}node_modules:link"
)

grove_profile_main_db() { # <main-root>
	sed -nE "s|^DATABASE_URL=[\"']?[a-z0-9+]+://[^/]*/([^?\"']*).*|\\1|p" "$1/${GROVE_APP}.env.local" 2>/dev/null | head -1
}

# The secret is the main site's: the seeded database may hold what it encrypted.
grove_profile_write_config() { # <main-root> <wt-path> <name> <db> <local-host> <container-dir>
	local main_root="$1" wt="$2" db="$4" local_host="$5"
	[ -f "$main_root/${GROVE_APP}.env.local" ] || return 1
	sed -E \
		-e "s|^(DATABASE_URL=[\"']?[a-z0-9+]+://[^/]*/)[^?\"']*|\\1$db|" \
		-e "s#^(DEFAULT_URI=[\"']?)https?://[^\"'/]*#\\1https://$local_host#" \
		"$main_root/${GROVE_APP}.env.local" >"$wt/${GROVE_APP}.env.local" 2>/dev/null || return 1
	chmod 600 "$wt/${GROVE_APP}.env.local"
}

grove_profile_nginx_locations() {
	cat <<'EOF'
    location / {
        absolute_redirect off;
        try_files $uri $uri/ /index.php?$query_string;
    }

    location = /favicon.ico { access_log off; log_not_found off; }
    location = /robots.txt  { access_log off; log_not_found off; }
EOF
}
