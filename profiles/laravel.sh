# shellcheck shell=bash disable=SC2034
#
# Laravel. The application may sit below the checkout's root (GROVE_APP_ROOT="docroot").

GROVE_DOCROOT="${GROVE_APP}public"
GROVE_CONFIG_FILE="${GROVE_APP}.env"

GROVE_PATHS=(
	"${GROVE_APP}storage/app:clone"

	# Created, never copied. A cached config or view holds the OTHER checkout's absolute paths, and another
	# site's log sends you after a problem that was never yours.
	"${GROVE_APP}storage/framework/cache/data:empty"
	"${GROVE_APP}storage/framework/sessions:empty"
	"${GROVE_APP}storage/framework/views:empty"
	"${GROVE_APP}storage/logs:empty"
	"${GROVE_APP}bootstrap/cache:empty"

	# A copy, not a link: Composer's autoloader works out the application's path from its own location, so
	# a linked vendor/ would load the main checkout's classes.
	"${GROVE_APP}vendor:clone"
	"${GROVE_APP}node_modules:link"
)

grove_profile_main_db() { # <main-root>
	sed -nE "s|^DB_DATABASE=[\"']?([^\"']*).*|\\1|p" "$1/${GROVE_APP}.env" 2>/dev/null | head -1
}

# The key is the main site's: the seeded database holds what that key encrypted.
grove_profile_write_config() { # <main-root> <wt-path> <name> <db> <local-host> <container-dir>
	local main_root="$1" wt="$2" db="$4" local_host="$5"
	[ -f "$main_root/${GROVE_APP}.env" ] || return 1
	sed -E \
		-e "s|^(DB_DATABASE=[\"']?)[^\"']*|\\1$db|" \
		-e "s#^(APP_URL=[\"']?)https?://[^\"'/]*#\\1https://$local_host#" \
		"$main_root/${GROVE_APP}.env" >"$wt/${GROVE_APP}.env" 2>/dev/null || return 1
	chmod 600 "$wt/${GROVE_APP}.env"
}

grove_profile_nginx_locations() {
	cat <<'EOF'
    location / {
        absolute_redirect off;
        try_files $uri $uri/ /index.php?$query_string;
    }

    location = /favicon.ico { access_log off; log_not_found off; }
    location = /robots.txt  { access_log off; log_not_found off; }

    error_page 404 /index.php;
EOF
}
