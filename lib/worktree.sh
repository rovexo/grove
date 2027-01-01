#!/usr/bin/env bash
#
# The worktree engine: build, list, land and release per-worktree dev sites.
#
# Sourced by bin/grove after lib/config.sh, so every GROVE_* setting and every profile default is
# already resolved by the time anything here runs.
#
# THE ONE IDEA. Every path a worktree needs declares HOW it comes to exist — not whether it is
# copied. Five strategies cover what four hand-written implementations used to express as two
# hardcoded lists (things to `cp`, things to `mkdir`) plus exceptions bolted on the side:
#
#   clone      copy-on-write clone from the main checkout (`cp -c`), host-side
#   empty      the directory is created, its contents are never copied
#   link       a RELATIVE symlink to the main checkout
#   container  copied INSIDE the container, and excluded from file sync
#   fresh      not created; a GROVE_POST_CREATE command produces it
#   skip       not created at all
#
# `container` is the one that earns the design. A Magento vendor/ is ~80k files: cloning it host-side
# is instant on APFS, but then the file sync has to notice and propagate all 80k into the container,
# and watch them forever after. Copying it where it already lives and excluding it from sync removes
# both costs — and because the exclusion is DERIVED from the strategy rather than configured next to
# it, the two cannot drift apart.

# --- where things are -----------------------------------------------------------------------------

# The MAIN checkout, even when grove is invoked from inside a worktree. `--git-common-dir` points at
# the shared .git in every worktree, so its parent is the main working tree — unlike --show-toplevel,
# which answers the worktree you happen to be standing in.
#
# EVERY git and stack call below runs against this, never against $PWD. That is what makes `grove
# merge` safe to run from inside the worktree it is landing, which is where a session naturally is.
grove_main_root() {
	local common
	common="$(git -C "${1:-$PROJECT_ROOT}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || {
		printf '%s' "$PROJECT_ROOT"; return 0
	}
	[ -n "$common" ] || { printf '%s' "$PROJECT_ROOT"; return 0; }
	(cd "$(dirname "$common")" && pwd)
}

MAIN_ROOT="$(grove_main_root "$PROJECT_ROOT")"
WORKTREES_DIR="$MAIN_ROOT/$WORKTREES_REL"

# Both the stack CLI and git resolve "which project?" from the caller's working directory. Run from
# a sibling repo's directory they silently target THAT project — a list run with the wrong cwd once
# read another project's MySQL and reported this project's databases missing. Pin it, once.
# shellcheck disable=SC2034   # lib/hooks.sh reads it
GROVE_CALLER_PWD="$(pwd -P)"
cd "$MAIN_ROOT" 2>/dev/null || true

# --- logging --------------------------------------------------------------------------------------
# Hook stdout is reserved (WorktreeCreate's stdout IS the worktree path) and hook stderr surfaces in
# the session as an error, so a log file is the only place a trace can go without either breaking the
# contract or alarming the user.
GROVE_LOG_FILE="$MAIN_ROOT/${GROVE_LOG:-gitignored/grove-worktrees.log}"

grove_log() {
	mkdir -p "$(dirname "$GROVE_LOG_FILE")" 2>/dev/null || return 0
	printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${GROVE_TAG:-grove}" "$*" >>"$GROVE_LOG_FILE" 2>/dev/null || true
}

# --- naming -----------------------------------------------------------------------------------------
# A worktree's name is the single input every other name is derived from. With NAMING="slots" it is
# wt1…wtN, which is what lets one static vhost serve every worktree: the name is in the hostname and
# the path, so routing needs no per-worktree state. The session's own descriptive name survives on
# the branch.

grove_wt_dir()   { printf '%s/%s' "$WORKTREES_DIR" "$1"; }
grove_wt_docroot() { if [ -n "$DOCROOT" ]; then printf '%s/%s' "$(grove_wt_dir "$1")" "$DOCROOT"; else grove_wt_dir "$1"; fi; }

# The container's view of a worktree. Worktrees live inside the project directory, which the stack
# already mounts, so this needs no extra mount and no symlink.
grove_wt_container_dir() { printf '%s/%s/%s' "$CONTAINER_ROOT" "$WORKTREES_REL" "$1"; }

# Public: one label under the zone. NOT wt1.project.zone — DNS and TLS wildcards match exactly one
# label, so a two-level name is reachable by neither the wildcard record nor the wildcard
# certificate. Everything flat, always.
# The same name as a regular expression, with the given expression where the worktree is
grove_public_re() { # <expression>
	if [ -n "${GROVE_PUBLIC_PREFIX:-}" ]; then printf '%s-%s\\.%s' "$(grove_re "$GROVE_PUBLIC_PREFIX$PROJECT")" "$1" "$(grove_re "$ZONE")"
	else printf '%s-%s\\.%s' "$1" "$(grove_re "$PROJECT")" "$(grove_re "$ZONE")"; fi
}
grove_wt_host()  { grove_public_host "$1"; }
grove_wt_local_host() { printf '%s-%s.%s' "$PROJECT" "$1" "$LOCAL_ZONE"; }
# THE address: the public name, or the local one where the project says so (GROVE_PRIMARY_NAME="local").
grove_wt_url()   { if [ -n "$ZONE" ] && [ "$PRIMARY_NAME" != "local" ]; then printf 'https://%s' "$(grove_wt_host "$1")"; else printf 'https://%s' "$(grove_wt_local_host "$1")"; fi; }

# MySQL identifiers cannot carry a hyphen unquoted, and free-form worktree names can. Sanitise once,
# here, so no caller has to remember to quote.
grove_wt_db() { printf '%s%s' "${GROVE_DB_PREFIX:-}" "$(printf '%s' "$1" | tr -c 'a-zA-Z0-9_' '_')"; }

grove_main_host() { printf '%s.%s' "$PROJECT" "$LOCAL_ZONE"; }

# Is this directory an actual worktree of this repository, or just a directory sitting where one used
# to be?
#
# THE DIRECTORY EXISTING IS NOT THE SAME AS THE SLOT BEING TAKEN. Removing a worktree deletes the
# directory, but anything watching the filesystem recreates it moments later — PhpStorm has done
# exactly that, writing .idea/workspace.xml into a path that had just been torn down. Keying "in use"
# off `-d` then costs that slot permanently.
#
# `git worktree list --porcelain` is the authority. Matching the WHOLE line keeps `wt1` from matching
# `wt10`.
grove_is_worktree() {
	local dir="$1"
	[ -d "$dir" ] || return 1
	git -C "$MAIN_ROOT" worktree list --porcelain 2>/dev/null | grep -qxF "worktree $dir"
}

# Uncommitted work in a worktree's submodules, one entry per line, with the submodule in front.
grove_submodules_dirty() { # <wt-path>
	local wt="$1" sub
	while IFS= read -r sub; do
		[ -n "$sub" ] && [ -d "$wt/$sub" ] || continue
		# Only a checkout of its own. In an empty directory `git -C` walks up and answers for the worktree.
		[ -e "$wt/$sub/.git" ] || continue
		git -C "$wt/$sub" status --porcelain 2>/dev/null | sed "s|^\(...\)|\1$sub/|"
	done <<EOF
$SUBMODULES
EOF
}

# Is this path one of the submodules?
grove_is_submodule() { [ -n "$1" ] && printf '%s\n' "$SUBMODULES" | grep -qxF "$1"; }

# Does this worktree still hold work? Prints every dirty entry, or nothing when it is clean.
#
# THIS IS LOAD-BEARING, not cosmetic. The WorktreeRemove hook refuses to release a worktree that
# still holds work — so anything grove ITSELF created that reads as "work" occupies a slot forever
# and nothing ever gives it back.
#
# Three groups are excluded, each for its own reason:
#
#   grove's own files   the two notes, the provisioning marker, the metadata, and the hook config it
#                       syncs in from the main checkout.
#   declared paths      every path in GROVE_PATHS, but ONLY when git reports it as untracked (`??`).
#                       grove created those, so they are not the session's doing. Restricting the
#                       exclusion to untracked entries is what keeps it honest: if a project declares
#                       a path that is actually tracked, a real modification inside it still counts.
#                       (The symlink a `link` strategy makes is the case that forced this — a
#                       .gitignore of `/node_modules/` matches a directory and NOT a symlink, so the
#                       link grove just made showed up as the session's untracked work.)
#   the submodule path  always reads as modified from the outer worktree: it holds a LINKED WORKTREE
#                       of the submodule repo, not the checkout the gitlink expects. The submodule's
#                       own status is checked separately by the caller.
grove_worktree_dirty() {
	local wt="$1" line status path rel keep

	git -C "$wt" status --porcelain 2>/dev/null | while IFS= read -r line; do
		[ -n "$line" ] || continue
		status="$(printf '%s' "$line" | cut -c1-2)"
		path="$(printf '%s' "$line" | cut -c4-)"
		path="${path%/}"

		case "$path" in
		WORKTREE-SITE.md|CLAUDE.local.md|.grove-meta|.grove-provision-pending|.grove-provision-lock) continue ;;
		.cbx-session|.cbx-provision-pending|.cbx-provision-lock) continue ;;   # see LEGACY MARKERS
		# grove copies these from the main checkout. Only as long as they are that copy: an edit made here is work.
		.claude/settings.json|.claude/hooks|.claude/hooks/*)
			diff -rq "$MAIN_ROOT/$path" "$wt/$path" >/dev/null 2>&1 && continue ;;
		esac
		if grove_is_submodule "$path"; then continue; fi
		# The platform config file, at ANY status rather than only untracked: grove rewrites it for
		# every worktree, so its modification is grove's doing and never the session's.
		if [ -n "$CONFIG_FILE" ] && [ "$path" = "$CONFIG_FILE" ]; then continue; fi

		if [ "$status" = "??" ]; then
			keep=1
			while IFS= read -r rel; do
				[ -n "$rel" ] || continue
				case "$path" in "$rel"|"$rel"/*) keep=0; break ;; esac
			done <<EOF
$(grove_each_path | cut -f1)
EOF
			[ "$keep" -eq 0 ] && continue
		fi

		printf '%s\n' "$line"
	done
}

# --- the path strategies ------------------------------------------------------------------------
# GROVE_PATHS is an array of "path:strategy" because paths carry slashes and therefore cannot be
# variable names. LAST ENTRY PER PATH WINS, so a project overrides one line of a profile by
# appending one line — no merge semantics, no restating the list.

# Prints "path<TAB>strategy" for each path, de-duplicated to the last entry, in declaration order so
# a parent is always created before its child. Index-addressed rather than "${arr[@]}"-expanded:
# bash 3.2 errors on expanding an empty array under `set -u`.
grove_each_path() {
	local n i j p s dup
	n="${#GROVE_PATHS[@]}"
	i=0
	while [ "$i" -lt "$n" ]; do
		p="${GROVE_PATHS[$i]%%:*}"
		s="${GROVE_PATHS[$i]#*:}"
		dup=0
		j=$((i + 1))
		while [ "$j" -lt "$n" ]; do
			[ "${GROVE_PATHS[$j]%%:*}" = "$p" ] && { dup=1; break; }
			j=$((j + 1))
		done
		[ "$dup" -eq 0 ] && [ -n "$p" ] && [ "$p" != "$s" ] && printf '%s\t%s\n' "$p" "$s"
		i=$((i + 1))
	done
}

# Every path declared `container`. The sync exclusion is generated from this and nothing else, which
# is the point: one fact, one place, impossible to get out of step with the copy that needs it.
grove_container_paths() { grove_each_path | awk -F'\t' '$2 == "container" { print $1 }'; }

# --- keeping grove's own creations out of git -------------------------------------------------------
#
# NOT optional, and not tidiness. Every path grove creates is local runtime data — but git does not
# know that, so an ordinary `git add -A` in a worktree stages it and the next merge carries it into
# the MAIN CHECKOUT. For a `link` path that is destructive rather than merely untidy: the merge
# replaces the main checkout's real directory with a symlink pointing at itself.
#
# The trap is easy to walk into because a .gitignore usually looks like it covers this already —
# `/node_modules/` with a trailing slash matches a DIRECTORY and not the SYMLINK grove puts there,
# so the one path where the consequence is worst is the one most likely to slip through.
#
# So grove states the rules itself, in git's own mechanism for local ignores. The block is written to
# the SHARED info/exclude (all worktrees and the main checkout resolve to the same file), which is
# right: these paths are local data in every checkout, not just in a worktree. Ignore rules never
# affect TRACKED files, so a project that genuinely tracks something under a declared path is
# unaffected.
GROVE_EXCLUDE_BEGIN="# >>> grove: paths grove creates in worktrees. Managed block — do not edit inside the markers."
GROVE_EXCLUDE_END="# <<< grove"

grove_write_excludes() {
	local ex tmp rel
	ex="$(git -C "$MAIN_ROOT" rev-parse --path-format=absolute --git-path info/exclude 2>/dev/null)" || return 0
	[ -n "$ex" ] || return 0
	mkdir -p "$(dirname "$ex")" 2>/dev/null

	tmp="$(mktemp)" || return 0
	# Drop any previous block, then append the current one — so a changed path list replaces rather
	# than accumulates.
	if [ -f "$ex" ]; then
		awk -v b="$GROVE_EXCLUDE_BEGIN" -v e="$GROVE_EXCLUDE_END" '
			$0 == b { skip = 1 } !skip { print } $0 == e { skip = 0 }
		' "$ex" >"$tmp"
	fi
	{
		printf '%s\n' "$GROVE_EXCLUDE_BEGIN"
		printf '/%s/\n' "${WORKTREES_REL#/}"
		printf '/WORKTREE-SITE.md\n/CLAUDE.local.md\n/.grove-meta\n/.grove-provision-pending\n/.grove-provision-lock\n'
		printf '/.cbx-session\n/.cbx-provision-pending\n/.cbx-provision-lock\n'
		[ -n "$CONFIG_FILE" ] && printf '/%s\n' "$CONFIG_FILE"
		while IFS= read -r rel; do
			[ -n "$rel" ] || continue
			printf '/%s\n' "$rel"
		done <<EOF
$(grove_each_path | cut -f1)
EOF
		printf '%s\n' "$GROVE_EXCLUDE_END"
	} >>"$tmp"
	cat "$tmp" >"$ex" 2>/dev/null
	rm -f "$tmp"
	grove_log "refreshed the managed ignore block in $ex"
}

# Would merging this branch change a path grove manages? If so the merge must not proceed: those
# paths hold each checkout's OWN local data, and carrying one checkout's copy into another is at best
# meaningless and at worst destructive (see grove_write_excludes). This catches the case the ignore
# block cannot — a branch that already committed such a path before grove was wired in.
grove_merge_touches_managed() { # <branch>  -> prints the offending paths
	local branch="$1" changed rel
	changed="$(git -C "$MAIN_ROOT" diff --name-only "HEAD...$branch" 2>/dev/null)"
	[ -n "$changed" ] || return 0
	while IFS= read -r rel; do
		[ -n "$rel" ] || continue
		printf '%s\n' "$changed" | awk -v p="$rel" '$0 == p || index($0, p "/") == 1 { print }'
	done <<EOF
$(grove_each_path | cut -f1)
EOF
}

# Apply one path's strategy into a freshly created worktree. Never fatal: a worktree missing an
# upload directory is a degraded site, not a broken checkout.
grove_apply_path() { # <wt-path> <rel> <strategy>
	local wt="$1" rel="$2" strategy="$3" src="$MAIN_ROOT/$2" dst="$1/$2"

	case "$strategy" in
	clone)
		[ -e "$src" ] || { grove_log "clone: $rel does not exist in the main checkout — skipped"; return 0; }
		if [ -d "$src" ]; then
			mkdir -p "$dst" 2>/dev/null
			# The `src/.` form MERGES into an existing destination. A plain `cp -R src dst` would
			# nest src INSIDE dst when dst already exists — which is how a port once lost its
			# credentials file. -c asks APFS for a copy-on-write clone, so a 60 MB directory is
			# free; it is ignored on filesystems that cannot do it, hence the plain-cp fallback.
			cp -Rc "$src/." "$dst/" 2>/dev/null || cp -R "$src/." "$dst/" 2>/dev/null \
				|| grove_log "WARN: could not clone $rel"
		else
			mkdir -p "$(dirname "$dst")" 2>/dev/null
			cp -c "$src" "$dst" 2>/dev/null || cp "$src" "$dst" 2>/dev/null \
				|| grove_log "WARN: could not clone $rel"
		fi
		;;
	empty)
		mkdir -p "$dst" 2>/dev/null || grove_log "WARN: could not create $rel"
		# Belt and braces: if some parent path's clone dragged content in, empty it rather than ship
		# a worktree that lies about its own history. Inheriting a cache means the other site's
		# compiled absolute paths; inheriting tmp means its half-finished uploads and locks; and
		# inheriting logs is the worst of the three, because the first thing anyone does with a fresh
		# site is read the log to find out why it misbehaves — entries from another site, timestamped
		# before this worktree existed, send you debugging a problem that was never yours.
		# Truncate rather than delete, so ownership and permissions survive.
		find "$dst" -type f ! -name 'index.html' ! -name '.htaccess' ! -name '.gitkeep' \
			-exec sh -c ': > "$1"' _ {} \; 2>/dev/null
		;;
	link)
		[ -e "$src" ] || { grove_log "link: $rel does not exist in the main checkout — skipped"; return 0; }
		[ -e "$dst" ] && return 0
		mkdir -p "$(dirname "$dst")" 2>/dev/null
		# RELATIVE, always. File sync carries symlinks verbatim, so an absolute /Users/... target is
		# broken the moment it is read inside the container.
		local up depth i
		depth="$(printf '%s' "$WORKTREES_REL/x/$rel" | awk -F/ '{print NF-1}')"
		up=""; i=0
		while [ "$i" -lt "$depth" ]; do up="../$up"; i=$((i + 1)); done
		ln -s "${up}${rel}" "$dst" 2>/dev/null || grove_log "WARN: could not link $rel"
		;;
	container)
		# Host-side: nothing at all, deliberately. The copy happens inside the container, and the
		# sync is told to ignore the path so it never carries those files either way.
		mkdir -p "$dst" 2>/dev/null
		;;
	fresh)
		# Produced by a GROVE_POST_CREATE command (composer install and friends) rather than copied.
		;;
	skip) ;;
	*)
		grove_log "WARN: unknown strategy '$strategy' for $rel — treated as skip"
		;;
	esac
}

# --- the stack ------------------------------------------------------------------------------------
# One indirection over "what runs this project's site", so `none` is a real answer rather than a
# broken one: worktrees, branches and merges work identically without a container; there is simply no
# database to seed and no URL to hand out.

# Run a command for at most so many seconds; 124 when it was cut off. macOS has no `timeout`. An `alarm` carried
# over an exec does nothing to a Go program, and killing ddev alone leaves its own children holding the pipe that
# our caller reads, so the command gets a process group and the whole group goes.
grove_limited() { # <seconds> <command>...
	perl -e '
		my $limit = shift; my $pid = fork; defined $pid or exit 125;
		if (!$pid) { setpgrp(0, 0); exec { $ARGV[0] } @ARGV; exit 127 }
		my $end = sub { kill "KILL", -$pid; kill "KILL", $pid; waitpid $pid, 0; exit shift };
		$SIG{ALRM} = sub { $end->(124) }; $SIG{INT} = sub { $end->(130) }; $SIG{TERM} = sub { $end->(143) };
		alarm $limit; waitpid $pid, 0;
		exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
	' "$@"
}

# What a healthy stack answers in a second or two. When Docker hangs, ddev waits for it without end, and so did
# `list` and `info`. Generous, because a computer under load is slow without being broken.
STACK_TIMEOUT="${GROVE_STACK_TIMEOUT:-30}"
GROVE_STACK_SILENT=""

grove_stack_running() {
	local answer rc
	case "$STACK" in
	ddev)
		command -v ddev >/dev/null 2>&1 || return 1
		# Asked once: a command that asks at several steps would wait the whole time at each of them
		[ -z "$GROVE_STACK_SILENT" ] || return 1
		answer="$(grove_limited "$STACK_TIMEOUT" ddev describe -j 2>/dev/null)"; rc=$?
		if [ "$rc" -eq 124 ]; then
			GROVE_STACK_SILENT=1
			printf 'warning: ddev gave no answer in %s seconds (does Docker hang?) — going on as if the site were stopped\n' "$STACK_TIMEOUT" >&2
			return 1
		fi
		[ "$(printf '%s' "$answer" | jq -r '.raw.status // empty' 2>/dev/null)" = "running" ]
		;;
	none) return 1 ;;
	*)    return 1 ;;
	esac
}

# Run a command inside the stack's web container.
grove_stack_exec() { # <shell command>
	case "$STACK" in
	ddev) (cd "$MAIN_ROOT" && ddev exec bash -c "$1") ;;
	*)    return 1 ;;
	esac
}

# --- databases --------------------------------------------------------------------------------------
#
# Every call goes through the stack's own export/import/mysql with host-side pipes and stdin. That is
# not a style preference: `ddev exec bash -c "mysql -e \"…\`db\`…\""` puts three shells between here
# and MySQL, and the backticks MySQL wants around an identifier are command substitution to two of
# them. A hook lost its database to exactly that.

# The database the MAIN site uses. A profile that can read it from the platform's config file defines
# grove_profile_main_db; otherwise the stack's default database name is the right answer.
grove_main_db() {
	if command -v grove_profile_main_db >/dev/null 2>&1; then
		local db; db="$(grove_profile_main_db "$MAIN_ROOT")"
		[ -n "$db" ] && { printf '%s' "$db"; return 0; }
	fi
	printf '%s' "${GROVE_MAIN_DB:-db}"
}

grove_db_count() { # <name> -> 1, 0, or nothing when the server gives no answer
	[ "$STACK" = "ddev" ] || return 0
	printf "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='%s';\n" "$1" \
		| (cd "$MAIN_ROOT" && grove_limited "$STACK_TIMEOUT" ddev mysql -uroot -proot -N 2>/dev/null) | tr -d '[:space:]'
}
grove_db_exists() { [ "$(grove_db_count "$1")" = "1" ]; }

# Copy the main site's database into a worktree's own, rewriting the site's hostname on the way
# through. Platforms store their own base URL in the database (Joomla/ConfigBox in a settings table,
# WordPress in wp_options, Magento in core_config_data); left alone, the worktree site would send
# visitors — and tests — straight back to the shared site.
grove_db_seed() { # <name>
	local wt="$1" db main_db
	db="$(grove_wt_db "$wt")"; main_db="$(grove_main_db)"

	case "$DB_SEED" in
	none) return 0 ;;
	empty)
		case "$STACK" in
		ddev) printf 'CREATE DATABASE IF NOT EXISTS %s;\n' "$db" | (cd "$MAIN_ROOT" && ddev mysql -uroot -proot >/dev/null 2>&1) ;;
		*) return 1 ;;
		esac
		return $?
		;;
	esac

	# The hostname rewrites, built up rather than written inline: the PUBLIC one only exists when this
	# project has a zone. Without that guard a worktree-only project (no GROVE_ZONE) would substitute
	# on the pattern "project." — where the trailing dot is a regex ANY-CHARACTER — and rewrite every
	# occurrence of the project's name throughout the dump. A corrupted database is a bad way to find
	# out that a setting was empty.
	local rewrite pub
	rewrite="s/$(grove_re "$(grove_main_host)")/$(grove_wt_local_host "$wt")/g"
	if [ -n "$ZONE" ]; then
		pub="${GROVE_MAIN_PUBLIC_HOST:-$(grove_public_host)}"
		rewrite="$rewrite;s/$(grove_re "$pub")/$(grove_wt_host "$wt")/g"
	fi

	case "$STACK" in
	ddev) grove_db_copy "$main_db" "$db" "$rewrite" ;;
	*) return 1 ;;
	esac
}

# Copy one database into another, through a file. <from> <to> [<sed script>]
#
# THROUGH A FILE, NEVER THROUGH ONE PIPE. Piped, mysqldump holds its locks on the MAIN database for as long as
# the import takes, and every write of the shared site queues up behind a worktree being made. The file also
# makes the dump checkable: a pipe hands the import whatever came before the dump died, and a site with half
# its tables answers 200.
#
# AND NEVER `ddev import-db`. It waits for the file sync first, which hardly settles while several sessions
# write. For a WordPress project it also rewrites the MAIN site's wp-config.php with new keys: every sign-in
# ends and whatever was encrypted with the old ones is lost.
grove_db_copy() {
	local from="$1" to="$2" rewrite="${3:-}" dump rc=1
	[ -n "$to" ] && [ "$to" != "$from" ] || { grove_log "REFUSING to seed '$to' from '$from'"; return 1; }
	dump="$(mktemp "${TMPDIR:-/tmp}/grove-seed-$to.XXXXXX")" || return 1

	if ! (cd "$MAIN_ROOT" && ddev export-db --database="$from" --gzip=false) >"$dump" 2>>"$GROVE_LOG_FILE"; then
		grove_log "the dump of $from failed"
	elif ! tail -c 400 "$dump" | grep -q '^-- Dump completed'; then
		grove_log "the dump of $from is empty or cut off — $to was not touched"
	else
		if { [ -z "$rewrite" ] || { LC_ALL=C sed -e "$rewrite" "$dump" >"$dump.sql" && mv "$dump.sql" "$dump"; }; } \
			&& printf 'DROP DATABASE IF EXISTS `%s`; CREATE DATABASE `%s`; GRANT ALL ON `%s`.* TO "db"@"%%";\n' "$to" "$to" "$to" \
				| (cd "$MAIN_ROOT" && ddev mysql -uroot -proot) >/dev/null 2>>"$GROVE_LOG_FILE" \
			&& (cd "$MAIN_ROOT" && ddev mysql -uroot -proot "$to") <"$dump" >/dev/null 2>>"$GROVE_LOG_FILE"; then
			rc=0
		else
			grove_log "loading the dump of $from into $to failed"
		fi
	fi
	rm -f "$dump" "$dump.sql"
	return "$rc"
}

grove_db_drop() { # <name>
	case "$STACK" in
	ddev) printf 'DROP DATABASE IF EXISTS %s;\n' "$(grove_wt_db "$1")" | (cd "$MAIN_ROOT" && ddev mysql -uroot -proot >/dev/null 2>&1) ;;
	*) return 1 ;;
	esac
}

# --- container-side work ----------------------------------------------------------------------------

# Is this path genuinely excluded from the stack's file sync? Checked against the file grove itself
# writes, so the answer is about what the stack is actually configured to do rather than what the
# .grove.conf intended. A stack with no sync at all (a plain bind mount) answers no, correctly: there
# the container and the host are the same files and nothing can be excluded from anything.
grove_sync_excluded() { # <rel>
	case "$STACK" in
	ddev)
		[ -f "$MAIN_ROOT/.ddev/mutagen/mutagen.yml" ] || return 1
		grep -qF "\"/$WORKTREES_REL/*/$1\"" "$MAIN_ROOT/.ddev/mutagen/mutagen.yml" 2>/dev/null
		;;
	*) return 1 ;;
	esac
}

# Delete a worktree's whole directory INSIDE the container.
#
# Removing the worktree host-side is not enough, and the reason is the `container` strategy itself:
# the file sync has been told to ignore those paths, so it will not carry their deletion either — and
# it refuses to remove a directory tree that still holds ignored content, which strands the ENTIRE
# worktree in the container rather than just the excluded path.
#
# Two consequences, one of them a correctness bug rather than mere waste. The obvious one is garbage:
# a Magento vendor/ per abandoned worktree, forever. The sharp one is that the vhost keeps serving
# that stale copy at its URL, and the next session handed the same slot would be looking at the
# previous session's files.
#
# The path is rebuilt here from CONTAINER_ROOT and the name rather than taken from a caller, and
# refuses anything that is not inside the worktrees directory: this is an `rm -rf` running as root
# inside a container that has the project mounted.
grove_container_purge() { # <name>
	local name="$1" cdir base
	[ -n "$name" ] || return 1
	case "$name" in */*|.|..|"") return 1 ;; esac
	grove_stack_running || return 0
	base="$CONTAINER_ROOT/$WORKTREES_REL"
	cdir="$base/$name"
	grove_stack_exec "case '$cdir' in '$base'/?*) rm -rf '$cdir' ;; *) exit 1 ;; esac" >/dev/null 2>&1 \
		|| { grove_log "WARN: could not purge the container-side copy at $cdir"; return 1; }
	grove_log "purged the container-side directory $cdir"
}

# Copy every `container` path from the main checkout's in-container location into the worktree's.
# Fast, because it never leaves the container; and the files are excluded from sync, so nothing
# propagates back out.
grove_container_copies() { # <name>
	local wt="$1" rel cdir cmd all=0
	cdir="$(grove_wt_container_dir "$wt")"
	while IFS= read -r rel; do
		[ -n "$rel" ] || continue

		# THE COPY IS DESTRUCTIVE, AND ONLY SAFE BECAUSE THE PATH IS EXCLUDED FROM SYNC. The `rm -rf`
		# below runs inside the container; if the path is still synced, that deletion propagates
		# straight back to the host — the same mechanism that made an early version of this delete a
		# freshly checked-out worktree. And where the project directory is bind-mounted rather than
		# synced, container-side and host-side are the SAME FILES, so it deletes them outright.
		#
		# Both cases are ordinary: a project that ran `grove create` before `grove wire`, or added a
		# `container` path without re-wiring. So the exclusion is verified rather than assumed, and a
		# path that cannot be verified is skipped with an instruction rather than risked.
		if ! grove_sync_excluded "$rel"; then
			grove_log "REFUSING the container-side copy of $rel — it is not excluded from file sync"
			printf 'grove: %s is declared `container` but is not excluded from file sync.\n' "$rel" >&2
			printf '       Copying it container-side would propagate back to the host (or, on a\n' >&2
			printf '       bind-mounted stack, delete the host files outright). Run: grove wire\n' >&2
			all=1
			continue
		fi

		# Cleared first rather than merged into: a slot can be reused, and `cp -a` over a previous
		# session's tree would leave that session's files behind wherever the new one has none.
		cmd="rm -rf '$cdir/$rel' && mkdir -p '$cdir/$rel' && cp -a '$CONTAINER_ROOT/$rel/.' '$cdir/$rel/' 2>/dev/null"
		# `</dev/null` is load-bearing. The list being iterated arrives on STDIN via the heredoc
		# below, and `ddev exec` reads stdin — so without this it swallows every remaining line and
		# the loop ends after the FIRST path, silently. One `container` path works perfectly; two do
		# not, which means it works everywhere except the platform the strategy exists for, since
		# Magento's vendor and generated always come as a pair.
		if grove_stack_exec "$cmd" </dev/null >/dev/null 2>&1; then
			grove_log "container-side copy: $rel"
		else
			grove_log "WARN: container-side copy of $rel failed"
			all=1
		fi
	done <<EOF
$(grove_container_paths)
EOF
	return "$all"
}

# Create every `empty` path INSIDE the container as well.
#
# Not redundant with the host-side mkdir. A path the file sync ignores is one the sync will not
# CREATE either, so the empty directories made host-side never appear in the container — and an app
# running with no tmp and no cache fails three layers away from anything naming the sync. Cheap
# enough to do unconditionally rather than trying to work out which paths are ignored.
grove_container_runtime_dirs() { # <name>
	local wt="$1" rel cdir dirs=""
	cdir="$(grove_wt_container_dir "$wt")"
	while IFS= read -r rel; do
		[ -n "$rel" ] || continue
		dirs="$dirs '$cdir/$rel'"
	done <<EOF
$(grove_each_path | awk -F'\t' '$2 == "empty" { print $1 }')
EOF
	[ -n "$dirs" ] || return 0
	grove_stack_exec "mkdir -p $dirs && chmod 0777 $dirs" >/dev/null 2>&1
}

# --- the site config -------------------------------------------------------------------------------

# A platform's own config file (configuration.php, wp-config.php, app/etc/env.php) names the database
# and, on some platforms, absolute paths — so it is REWRITTEN for the worktree, never copied. The
# profile owns the rewrite; a profile that has nothing to rewrite defines nothing and this is a no-op.
grove_write_site_config() { # <name>
	command -v grove_profile_write_config >/dev/null 2>&1 || return 0
	grove_profile_write_config \
		"$MAIN_ROOT" "$(grove_wt_dir "$1")" "$1" "$(grove_wt_db "$1")" \
		"$(grove_wt_local_host "$1")" "$(grove_wt_container_dir "$1")"
}

# --- per-worktree metadata --------------------------------------------------------------------------
# A small file at the worktree root recording what created it. `list` and `info` read it back rather
# than re-deriving facts from the filesystem, and the transcript path it carries is what lets `list`
# say how long the owning session has been idle without scraping a log.
GROVE_META=".grove-meta"

grove_meta_write() { # <wt-path> <key> <value>...
	local wt="$1"; shift
	printf '%s\n' "$*" >>"$wt/$GROVE_META" 2>/dev/null || true
}

grove_meta_get() { # <wt-path> <key>
	[ -f "$1/$GROVE_META" ] || return 1
	sed -n "s/^$2=//p" "$1/$GROVE_META" 2>/dev/null | tail -1
}

# LEGACY MARKERS. grove grew out of a project's own scripts, and a worktree those made is still a worktree when
# the project changes over: its `.cbx-session` names the owner, its `.cbx-provision-pending` says that the site
# has still to be built. Both are read here and written nowhere.
grove_session_id() { # <wt-path>
	local sid; sid="$(grove_meta_get "$1" SESSION_ID)"
	[ -n "$sid" ] || sid="$(sed -n 's/^session_id=//p' "$1/.cbx-session" 2>/dev/null | head -1 | grep -vx unknown)"
	printf '%s' "$sid"
}

grove_created() { # <wt-path>
	local c; c="$(grove_meta_get "$1" CREATED)"
	[ -n "$c" ] || c="$(sed -n 's/^created=//p' "$1/.cbx-session" 2>/dev/null | head -1)"
	# A worktree grove did not make, and its maker left no note: git wrote this file when it was added
	[ -n "$c" ] || c="$(stat -f %Sm -t '%Y-%m-%d %H:%M' "$1/.git" 2>/dev/null)"
	printf '%s' "$c"
}

# --- create -------------------------------------------------------------------------------------
#
# Sets GROVE_NEW_NAME / GROVE_NEW_PATH / GROVE_NEW_BRANCH and prints NOTHING to stdout — the
# WorktreeCreate hook's stdout is the worktree path and must carry nothing else, so every caller
# decides for itself what to say.

grove_allocate() { # <slug> -> echoes the worktree name
	local slug="$1" i candidate

	if [ "$NAMING" != "slots" ]; then
		printf '%s' "$slug"
		return 0
	fi

	i=1
	while [ "$i" -le "$SLOTS" ]; do
		candidate="wt$i"
		# `-e` rather than grove_is_worktree: a leftover directory must not be handed out either,
		# because `git worktree add` would refuse it. `list` reports those so they can be cleared.
		if [ ! -e "$(grove_wt_dir "$candidate")" ]; then
			printf '%s' "$candidate"
			return 0
		fi
		i=$((i + 1))
	done
	return 1
}

grove_slug() { # <raw name>
	local s
	s="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')"
	[ -n "$s" ] || s="session-$$"
	printf '%s' "$s"
}

grove_submodules_prune() {
	local sub
	while IFS= read -r sub; do
		[ -n "$sub" ] && [ -e "$MAIN_ROOT/$sub/.git" ] && git -C "$MAIN_ROOT/$sub" worktree prune >/dev/null 2>&1
	done <<EOF
$SUBMODULES
EOF
	return 0
}

grove_create() { # <name> [<base-ref>] [<session-id>] [<transcript>]
	local raw="${1:-}" base="${2:-HEAD}" session_id="${3:-}" transcript="${4:-}"
	local slug name wt branch lock_held=0 n add_err

	slug="$(grove_slug "$raw")"
	mkdir -p "$WORKTREES_DIR" || { grove_log "FATAL: cannot create $WORKTREES_DIR"; return 1; }

	# Keep worktrees out of Time Machine. Each is a disposable clone of the checkout and its site,
	# rebuilt on demand from tracked sources — nothing a backup should carry. The exclusion is an
	# xattr on the PARENT and therefore sticky, so every worktree made inside it is covered;
	# re-applying it here is what covers a fresh clone, where the directory did not exist until the
	# line above made it.
	command -v tmutil >/dev/null 2>&1 && tmutil addexclusion "$WORKTREES_DIR" >/dev/null 2>&1

	# Two sessions can ask for isolation in the same instant, so picking a free name and claiming it
	# has to be atomic. mkdir is the portable atomic test-and-set.
	local lock="$WORKTREES_DIR/.alloc.lock"
	# It is held for seconds. An old one was left by a process that was killed; kept, it makes every later
	# create wait a minute and then go on without a lock.
	[ -z "$(find "$lock" -maxdepth 0 -mmin +5 2>/dev/null)" ] || { grove_log "removing an allocation lock somebody left behind"; rmdir "$lock" 2>/dev/null; }
	n=0
	while [ "$n" -lt 120 ]; do
		if mkdir "$lock" 2>/dev/null; then lock_held=1; break; fi
		sleep 0.5
		n=$((n + 1))
	done
	[ "$lock_held" -eq 1 ] || grove_log "WARN: allocation lock timed out; proceeding without it"

	# Drop registrations whose directory is gone — a worktree removed by hand, or by Claude Code's
	# periodic sweep, which does not fire WorktreeRemove. Without this the slot looks busy forever.
	git -C "$MAIN_ROOT" worktree prune >/dev/null 2>&1
	grove_submodules_prune

	name="$(grove_allocate "$slug")" || name=""
	if [ -z "$name" ]; then
		# Every slot busy. Still give the session an isolated checkout — plenty of work (code, docs,
		# review) needs no running site — it just gets no URL and no database.
		name="noslot-$slug-$$"
		grove_log "all $SLOTS slots in use; creating $name without a site"
	fi
	wt="$(grove_wt_dir "$name")"

	# A reused slot can still hold the previous session's container-side files: the teardown that
	# should have purged them is best-effort (Claude Code's periodic sweep removes worktrees without
	# firing WorktreeRemove at all), and the file sync cannot clear what it is told to ignore.
	#
	# BEFORE the checkout, never after. The sync is bidirectional: deleting the container's copy of a
	# path that EXISTS on the host propagates that deletion straight back, and a purge run after
	# `git worktree add` therefore deletes the files git has just checked out — leaving a directory
	# holding nothing but grove's own creations and a worktree git immediately calls prunable.
	# Allocation only ever returns a name whose host directory does not exist, so here the two sides
	# already agree and there is nothing for the sync to carry.
	grove_container_purge "$name"

	branch="${BRANCH_PREFIX}${slug}"
	n=2
	while git -C "$MAIN_ROOT" show-ref --verify --quiet "refs/heads/$branch"; do
		branch="${BRANCH_PREFIX}${slug}-$n"; n=$((n + 1))
	done

	# Stderr is captured and logged only on failure: a successful add spews checkout progress
	# ("Updating files: NN% …") there, which lands in the log as one unreadable line.
	if ! add_err="$(git -C "$MAIN_ROOT" worktree add -b "$branch" "$wt" "$base" 2>&1 >/dev/null)"; then
		printf '%s\n' "$add_err" | tr '\r' '\n' >>"$GROVE_LOG_FILE" 2>/dev/null
		[ "$lock_held" -eq 1 ] && rmdir "$lock" 2>/dev/null
		grove_log "FATAL: git worktree add failed (base=$base, path=$wt)"
		return 1
	fi
	[ "$lock_held" -eq 1 ] && rmdir "$lock" 2>/dev/null
	grove_log "created worktree $wt on $branch from $base (name=$raw)"

	# Before a single strategy runs: teach git that everything grove is about to create is local
	# data. Doing it after would leave a window in which `git add -A` could stage it.
	grove_write_excludes

	# --- the submodule ---------------------------------------------------------------------------
	# A LINKED WORKTREE of the submodule repository, never a clone. A plain `git worktree add` leaves
	# the submodule directory EMPTY, and `git submodule update --init` cannot fix it: it clones from
	# origin, which need not have the pinned commit — submodule work is often committed locally and
	# pushed rarely. The only object store that certainly has it is the main checkout's own, so we
	# link that. Objects stay shared and commits made in the worktree are visible to the main
	# checkout immediately.
	local sub sub_branch="" sub_branches=""
	while IFS= read -r sub <&3; do
		[ -n "$sub" ] || continue
		sub_branch="$(grove_add_submodule "$wt" "$sub" "$branch")" || return 1
		sub_branches="${sub_branches:+$sub_branches }$sub_branch"
	done 3<<EOF
$SUBMODULES
EOF

	# ============================================================================================
	# Past this point nothing is fatal: an unprovisioned site is a degraded session, not a broken one.
	# ============================================================================================

	local rel strategy
	while IFS="$(printf '\t')" read -r rel strategy; do
		[ -n "$rel" ] || continue
		grove_apply_path "$wt" "$rel" "$strategy"
	done <<EOF
$(grove_each_path)
EOF

	# The worktree's own identity, in one predictable file at its root.
	#
	# DB and URL are here for the APPLICATION, not for grove: a platform profile rewrites the config
	# file it knows about (configuration.php, wp-config.php, env.php), but a `plain` project has no
	# such file and grove cannot invent one. Without this, grove seeds a per-worktree database that
	# the app has no way to learn the name of — so every worktree faithfully serves its own docroot
	# out of the MAIN database, which looks like isolation right up until it matters. Two lines of
	# app code reading this file is all a plain project needs.
	{
		printf 'NAME=%s\n' "$name"
		printf 'BRANCH=%s\n' "$branch"
		printf 'SUB_BRANCH=%s\n' "$sub_branches"
		printf 'CREATED=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
		printf 'SESSION_ID=%s\n' "$session_id"
		printf 'TRANSCRIPT=%s\n' "$transcript"
		if grove_has_site "$name"; then
			printf 'DB=%s\n' "$(grove_wt_db "$name")"
			printf 'URL=%s\n' "$(grove_wt_url "$name")"
			[ "$STACK" = "ddev" ] && printf 'LOCAL_URL=https://%s\n' "$(grove_wt_local_host "$name")"
		fi
	} >"$wt/$GROVE_META" 2>/dev/null

	# Returned to the caller in variables rather than on stdout: the WorktreeCreate hook's stdout is
	# the worktree path and must carry nothing else. They are read from bin/grove and lib/hooks.sh,
	# which is not visible from inside this file — hence the disables.
	# shellcheck disable=SC2034
	GROVE_NEW_NAME="$name"
	# shellcheck disable=SC2034
	GROVE_NEW_PATH="$wt"
	# shellcheck disable=SC2034
	GROVE_NEW_BRANCH="$branch"
	# shellcheck disable=SC2034
	GROVE_NEW_SUB_BRANCH="$sub_branches"

	# --- the site ---------------------------------------------------------------------------------
	# DEFERRED BY DEFAULT. Seeding a database is the one slow step, and most sessions never need it:
	# a session that answers a question, reads code or edits a doc uses the checkout and never loads
	# the site. Paying a dump-and-import on every session — including the ones that end two messages
	# later — is the wrong default. So a marker is left instead, and the first file change builds it.
	GROVE_NEW_URL=""
	# shellcheck disable=SC2034
	GROVE_NEW_DB=""
	if grove_has_site "$name"; then
		GROVE_NEW_URL="$(grove_wt_url "$name")"
		# shellcheck disable=SC2034
		GROVE_NEW_DB="$(grove_wt_db "$name")"
		if [ "$PROVISION" = "eager" ]; then
			grove_provision "$name" || grove_log "WARN: eager provisioning failed for $name"
		else
			: >"$wt/.grove-provision-pending" 2>/dev/null
			grove_log "site deferred: builds on the first Edit/Write (marker .grove-provision-pending)"
		fi
	fi

	grove_write_note "$name"
	grove_sync_hook_config "$wt"
	grove_log "done: $wt ${GROVE_NEW_URL:+($GROVE_NEW_URL)}"
	return 0
}

# One submodule's linked worktree, on a branch of its own. Prints the branch.
grove_add_submodule() { # <wt-path> <submodule> <branch>
	local wt="$1" sub="$2" branch="$3" sub_main="$MAIN_ROOT/$2" sub_wt="$1/$2" pinned sub_branch n err
	pinned="$(git -C "$wt" rev-parse --verify --quiet "HEAD:$sub" 2>/dev/null)"
	[ "$SUBMODULE_BASE" = "checkout" ] && pinned="$(git -C "$sub_main" rev-parse HEAD)"
	if [ -z "$pinned" ] || ! git -C "$sub_main" cat-file -e "${pinned}^{commit}" 2>/dev/null; then
		# The base commit pins a submodule commit this machine has never seen (someone else's push). Falling
		# back to the local submodule HEAD gives a working site; the gitlink then reads as modified in the
		# worktree, which is visible and harmless.
		grove_log "WARN: pinned commit ${pinned:-<none>} of $sub not available locally; using the submodule's HEAD"
		pinned="$(git -C "$sub_main" rev-parse HEAD)"
	fi
	rmdir "$sub_wt" 2>/dev/null
	sub_branch="$branch"
	n=2
	while git -C "$sub_main" show-ref --verify --quiet "refs/heads/$sub_branch"; do
		sub_branch="$branch-$n"; n=$((n + 1))
	done
	if ! err="$(git -C "$sub_main" worktree add -b "$sub_branch" "$sub_wt" "$pinned" 2>&1 >/dev/null)"; then
		printf '%s\n' "$err" | tr '\r' '\n' >>"$GROVE_LOG_FILE" 2>/dev/null
		grove_log "FATAL: could not add the submodule worktree at $sub_wt"
		return 1
	fi
	grove_log "submodule worktree $sub at $pinned on $sub_branch"
	printf '%s' "$sub_branch"
}

# Can this worktree have a site at all? Slot naming gives it a hostname the static vhost already
# serves; a noslot-* overflow worktree and a `free`-named one have no such name, and a project whose
# stack is `none` has nowhere to serve anything.
grove_has_site() { # <name>
	[ "$STACK" != "none" ] || return 1
	[ "$NAMING" != "slots" ] && return 1
	case "$1" in wt[0-9]*) return 0 ;; *) return 1 ;; esac
}

# --- what state is the site in? ---------------------------------------------------------------------
#
# A worktree's site is not built the moment the worktree exists — provisioning is deferred by default
# and takes minutes on a real platform. So "there is a URL" and "that URL serves anything" are two
# different facts, and everything that reports on a worktree has to be able to tell them apart.
#
# Two files carry the whole state, and BOTH already exist for other reasons — which is why no third
# one is introduced here. A new marker name would have to be added to grove_write_excludes AND to the
# case arm in grove_worktree_dirty, and one forgotten there reads as the session's own untracked work:
# the WorktreeRemove hook then refuses to release the slot, forever.
#
#   .grove-provision-pending   this worktree still wants a build. Its CONTENTS, when it has any,
#                              describe the attempt that failed.
#   .grove-provision-lock/     a build is running. A directory because mkdir is the portable atomic
#                              test-and-set; the status file inside it is written by the holder alone
#                              and so needs no atomicity of its own.

grove_pending_file() { printf '%s/.grove-provision-pending' "$(grove_wt_dir "$1")"; }
grove_lock_dir()     { printf '%s/.grove-provision-lock' "$(grove_wt_dir "$1")"; }
grove_lock_field()   { sed -n "s/^$2=//p" "$(grove_lock_dir "$1")/status" 2>/dev/null | tail -1; }
grove_marker_field() { sed -n "s/^$2=//p" "$(grove_pending_file "$1")" 2>/dev/null | tail -1; }

# One word, and the ONLY place those two files are interpreted — list, info, the note and the on-edit
# hook all ask this rather than testing for markers themselves, so they cannot disagree about what a
# worktree is doing.
#
#   none         this worktree cannot have a site at all
#   ready        built, and the build finished cleanly
#   pending      wants a build; nothing is running. The next Edit/Write starts one.
#   building     a build holds the lock and its process is alive
#   interrupted  the lock is held by a process that is gone — the build was killed part-way
#   failed       a build reached a real step and failed there
#
# `interrupted` is not an exotic case on this platform: `grove wire` gives the on-edit hook a timeout,
# that timeout is a hard kill, and a Magento post-create step outruns it comfortably. Naming it is the
# difference between "nothing happened and I don't know why" and one sentence of remedy.
grove_build_state() { # <name>
	local pid
	grove_has_site "$1" || { printf 'none'; return 0; }

	if [ -d "$(grove_lock_dir "$1")" ]; then
		pid="$(grove_lock_field "$1" PID)"
		if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then printf 'building'; else printf 'interrupted'; fi
		return 0
	fi
	if [ ! -f "$(grove_pending_file "$1")" ]; then
		if [ -f "$(grove_wt_dir "$1")/.cbx-provision-pending" ] && ! grove_db_exists "$(grove_wt_db "$1")"; then printf 'pending'; else printf 'ready'; fi
		return 0
	fi
	# `interrupted` OUTLIVES the lock it was diagnosed from. The next build breaks that stale lock, so
	# a state derived from the lock alone would forget the cut-off the moment anything retried — and
	# with it the count that stops a build which times out every single time from being retried on
	# every single edit, forever.
	case "$(grove_marker_field "$1" FAILED_KIND)" in
	cutoff) printf 'interrupted' ;;
	'')     printf 'pending' ;;
	*)      printf 'failed' ;;
	esac
}

# A short elapsed time, in the one unit that carries information at that scale. Rounded rather than
# truncated throughout, for the same reason grove_list rounds days: this number exists to be judged by
# eye, and 110 seconds reported as "1m" reads as half the wait it is.
grove_since() { # <epoch> -> 45s | 3m | 2h | 4d
	local then="${1:-}" d
	[ -n "$then" ] || return 0
	case "$then" in *[!0-9]*|'') return 0 ;; esac
	d=$(( $(date +%s) - then ))
	[ "$d" -lt 0 ] && d=0
	if   [ "$d" -lt 90 ];     then printf '%ss' "$d"
	elif [ "$d" -lt 5400 ];   then printf '%sm' "$(( (d + 30) / 60 ))"
	elif [ "$d" -lt 172800 ]; then printf '%sh' "$(( (d + 1800) / 3600 ))"
	else                           printf '%sd' "$(( (d + 43200) / 86400 ))"
	fi
}

# The human detail behind a state: how long, and doing what. Empty when the state says it all.
grove_build_detail() { # <name> <state>
	local name="$1" step
	case "$2" in
	building)
		step="$(grove_lock_field "$name" STEP)"
		printf '%s%s' "$(grove_since "$(grove_lock_field "$name" STARTED)")" "${step:+ — $step}"
		;;
	interrupted)
		# Two sources, because this state is diagnosed twice: once off a lock whose owner has died —
		# where the only timestamp is when the build STARTED — and again from the record left behind
		# when a later build broke that lock.
		if [ -d "$(grove_lock_dir "$name")" ]; then
			step="$(grove_lock_field "$name" STEP)"
			printf 'started %s ago%s' "$(grove_since "$(grove_lock_field "$name" STARTED)")" "${step:+ at: $step}"
		else
			step="$(grove_marker_field "$name" FAILED_STEP)"
			printf '%s ago%s' "$(grove_since "$(grove_marker_field "$name" FAILED_AT)")" "${step:+ at: $step}"
		fi
		;;
	failed)
		step="$(grove_marker_field "$name" FAILED_STEP)"
		printf '%s ago%s' "$(grove_since "$(grove_marker_field "$name" FAILED_AT)")" "${step:+ at: $step}"
		;;
	esac
}

# How many times a build of this worktree has failed in a row. The on-edit hook stops retrying after
# a couple, because with the marker now surviving a failure the retry is EVERY subsequent edit — and
# a Magento build that fails reproducibly would otherwise cost minutes per keystroke.
#
# Always a number, never an empty string: the caller compares it with `-ge`, and bash answers an
# empty left-hand side with "unary operator expected" — an error message, on a hook's stderr, in the
# ordinary case where the marker carries no count at all.
grove_build_failures() { # <name>
	local n; n="$(grove_marker_field "$1" FAILED_COUNT)"
	case "$n" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$n" ;; esac
}

# Write the "this attempt did not finish" record into the pending marker — which therefore stays,
# which is what makes the next file change a retry rather than a no-op.
#
# Read the count BEFORE opening the redirection, never inside it: `>` truncates its target as the
# group starts, so counting in there would read the file this very write has just emptied and every
# failure would look like the first.
grove_build_record_failure() { # <name> <kind: failed|cutoff> <step>
	local n; n=$(( $(grove_build_failures "$1") + 1 ))
	{
		printf 'FAILED_AT=%s\n' "$(date +%s)"
		printf 'FAILED_KIND=%s\n' "$2"
		printf 'FAILED_STEP=%s\n' "$3"
		printf 'FAILED_COUNT=%s\n' "$n"
	} >"$(grove_pending_file "$1")" 2>/dev/null || true
}

# Claim the build for this process. Returns 1 when someone else genuinely has it.
grove_build_lock() { # <name>
	local lock step; lock="$(grove_lock_dir "$1")"
	if ! mkdir "$lock" 2>/dev/null; then
		[ "$(grove_build_state "$1")" = "building" ] && return 1

		# The remains of a build that was killed. Breaking it is right — otherwise one timed-out hook
		# costs the worktree its site permanently, since every later attempt would find the lock held.
		#
		# But say so loudly: `grove_stack_exec` spawns the container-side work as a CHILD, and that
		# child outlives the grove that was killed. A composer or di:compile started by the dead build
		# can still be running, and this one cannot see it.
		step="$(grove_lock_field "$1" STEP)"
		grove_log "WARN: breaking a stale build lock in $1 — the process that held it is gone (was: ${step:-?})."
		grove_log "      Anything it started INSIDE the container may still be running; this build cannot see it."
		# Recorded, because breaking the lock is the ONLY moment anyone observes that a build was cut
		# off — the build itself was killed and wrote nothing. Without this the count never rises, and
		# a build that times out every time is retried on every edit for the life of the worktree.
		grove_build_record_failure "$1" cutoff "${step:-unknown step}"
		rm -rf "$lock" 2>/dev/null
		mkdir "$lock" 2>/dev/null || return 1
	fi
	grove_build_step "$1" "starting"
}

# Record what the build is doing now. This is the whole point of the exercise: "building 4m" says
# only that something is happening, while "building 4m — post-create: bin/magento setup:di:compile"
# tells the reader whether to wait or to go and look.
grove_build_step() { # <name> <step>
	local lock started
	lock="$(grove_lock_dir "$1")"
	[ -d "$lock" ] || return 0
	# STARTED survives every step. It is what the elapsed time is measured from, and re-stamping it
	# per step would reset the clock and make a long build look like it had only just begun.
	started="$(grove_lock_field "$1" STARTED)"
	[ -n "$started" ] || started="$(date +%s)"
	{
		printf 'PID=%s\n' "$$"
		printf 'STARTED=%s\n' "$started"
		printf 'STEP=%s\n' "$2"
	} >"$lock/status" 2>/dev/null || true
}

grove_build_unlock() { rm -rf "$(grove_lock_dir "$1")" 2>/dev/null; }

# --- provision ---------------------------------------------------------------------------------
# Everything create deliberately deferred, and everything a worktree made while the stack was down
# never got. Idempotent by construction, so the on-edit hook, the CLI and a retry all do the same.
#
# The guards, the lock and the reporting live here; the work itself is grove_build. Split for one
# concrete reason: the lock has to be released on EVERY exit path, and an EXIT trap cannot do that
# job in a function — `grove_create` calls this and keeps working afterwards, so a trap would hold
# the lock past the build and clobber whatever the caller had set.
grove_provision() { # <name>
	local name="$1" wt rc
	wt="$(grove_wt_dir "$name")"

	grove_is_worktree "$wt" || { printf 'error: %s is not a worktree\n' "$name" >&2; return 1; }
	grove_has_site "$name" || { grove_log "$name has no site to build (naming=$NAMING, stack=$STACK)"; rm -f "$wt/.grove-provision-pending" "$wt/.cbx-provision-pending"; return 0; }
	grove_stack_running || { printf 'error: the %s stack is not running\n' "$STACK" >&2; return 1; }

	# ONE BUILD AT A TIME, whoever asks. The lock used to be taken by the on-edit hook alone, which
	# left `grove provision` free to start a second seed against the same database while the hook's
	# was still running. It belongs here, where every entry point passes through.
	#
	# On STDERR, like every other message this function emits, and not for tidiness: with
	# PROVISION=eager this runs inside grove_create, which runs inside the WorktreeCreate hook — whose
	# STDOUT IS THE WORKTREE PATH and may carry nothing else. A line printed there would be prepended
	# to the path Claude Code then tries to use.
	if ! grove_build_lock "$name"; then
		printf 'grove: %s is already building (%s) — leaving it alone.\n' \
			"$name" "$(grove_build_detail "$name" building)" >&2
		return 0
	fi

	# The note says "being built right now" for as long as that is true. Its reader is not the session
	# that triggered this — that one is blocked in the Edit tool until the hook returns — but a second
	# session finding the worktree, and the same session re-reading after a hook timeout cut the build
	# off mid-flight.
	grove_write_note "$name"

	grove_build "$name"
	rc=$?
	grove_build_unlock "$name"
	# Written after the unlock, so the note states the outcome rather than describing a build that has
	# already finished. A session reading it mid-flight must not see the "no site" text either.
	grove_write_note "$name"
	return "$rc"
}

# The project's own site builder, run from the main checkout (GROVE_SITE_COMMAND). Unquoted on purpose:
# the setting is a command line, and may carry arguments of its own.
grove_site_command() { # <verb> <name>
	# shellcheck disable=SC2086
	(cd "$MAIN_ROOT" && $SITE_COMMAND "$1" "$2")
}

# The build itself. Runs with the lock held, and reports its progress into it step by step.
grove_build() { # <name>
	local name="$1" wt rc=0 failed="" cpaths
	wt="$(grove_wt_dir "$name")"

	# The project builds its own site: one step, and its exit status is the whole answer. Everything below
	# is grove's own way of doing the same job and must not run on top of it — a second seed would empty
	# the database the command has just filled.
	if [ -n "$SITE_COMMAND" ]; then
		grove_build_step "$name" "$SITE_COMMAND provision $name"
		if grove_site_command provision "$name" >>"$GROVE_LOG_FILE" 2>&1; then
			rm -f "$wt/.grove-provision-pending" "$wt/.cbx-provision-pending"
			grove_meta_write "$wt" "BUILT=$(date '+%Y-%m-%d %H:%M:%S')"
			grove_log "$name: built by $SITE_COMMAND — $(grove_wt_url "$name")"
			return 0
		fi
		grove_build_record_failure "$name" failed "$SITE_COMMAND provision $name"
		grove_log "$name: build FAILED at: $SITE_COMMAND provision $name"
		return 1
	fi

	if [ "$DB_SEED" != "none" ]; then
		grove_build_step "$name" "seeding the database from $(grove_main_db)"
		if grove_db_seed "$name"; then
			grove_log "database $(grove_wt_db "$name") seeded from $(grove_main_db)"
		else
			grove_log "WARN: database seeding failed for $(grove_wt_db "$name")"
			failed="seeding the database"; rc=1
		fi
	fi

	grove_build_step "$name" "writing the site config"
	grove_write_site_config "$name" || grove_log "WARN: could not write the worktree's site config"

	# Anything the platform keeps in its DATABASE rather than its config file. Magento's base URLs are
	# the case that forced this: the seed rewrites hostnames textually, so a worktree inherits whatever
	# shape the MAIN store used — and if that is the local name, the platform redirects every public
	# request straight back to a hostname that only resolves on this machine. Textual rewriting cannot
	# fix that; it needs a statement about what the worktree's canonical URL now is.
	if command -v grove_profile_post_seed >/dev/null 2>&1; then
		grove_build_step "$name" "the $PLATFORM profile's post-seed step"
		grove_profile_post_seed "$MAIN_ROOT" "$(grove_wt_dir "$name")" "$name" \
			"$(grove_wt_db "$name")" "$(grove_wt_url "$name")" "https://$(grove_wt_local_host "$name")" \
			|| grove_log "WARN: the profile's post-seed step failed"
	fi

	# A failed `container` copy IS a failed provision, not a warning: for the platform this strategy
	# exists for, a missing vendor/ means the site cannot boot at all.
	cpaths="$(grove_container_paths | tr '\n' ' ')"
	[ -n "$cpaths" ] && grove_build_step "$name" "copying ${cpaths% } inside the container"
	grove_container_copies "$name" || { [ -n "$failed" ] || failed="the container-side copies"; rc=1; }
	grove_container_runtime_dirs "$name"

	# Post-create commands run LAST and inside the container, because that is where the toolchain
	# lives. They are the slow part (a Magento di:compile is minutes), which is precisely why the
	# default is to arrive here on the first file change rather than during create — and why the step
	# is named: this is where a build that looks stuck actually is.
	local i cmd cdir
	cdir="$(grove_wt_container_dir "$name")"
	i=0
	while [ "$i" -lt "${#GROVE_POST_CREATE[@]}" ]; do
		cmd="${GROVE_POST_CREATE[$i]}"
		grove_log "post-create: $cmd"
		grove_build_step "$name" "post-create: $cmd"
		grove_stack_exec "cd '$cdir' && $cmd" >>"$GROVE_LOG_FILE" 2>&1 \
			|| { grove_log "WARN: post-create command failed: $cmd"; [ -n "$failed" ] || failed="post-create: $cmd"; rc=1; }
		i=$((i + 1))
	done

	if [ "$rc" -eq 0 ]; then
		rm -f "$wt/.grove-provision-pending" "$wt/.cbx-provision-pending"
		grove_meta_write "$wt" "BUILT=$(date '+%Y-%m-%d %H:%M:%S')"
		grove_log "$name: built — $(grove_wt_url "$name")"
		return 0
	fi

	# THE MARKER SURVIVES A FAILED BUILD, and its contents say what went wrong.
	#
	# Clearing it regardless of the outcome — which is what this did — made a failed build
	# indistinguishable from a finished one: `list`, `info` and the worktree's own note all read
	# "ready" for a site that had never come up, and the next Edit/Write, which IS the retry, found no
	# marker and did nothing. The hook's own comment said the marker was kept; the code removed it.
	grove_build_record_failure "$name" failed "$failed"
	grove_log "$name: build FAILED at: $failed"
	return "$rc"
}

# --- telling the session where it landed ------------------------------------------------------------
#
# Not a command, and the easiest thing in the whole design to forget: a worktree nobody knows about is
# useless. The note is written TWICE, on purpose.
#
#   WORKTREE-SITE.md   — read by any agent that lists the worktree root, subagents included.
#   CLAUDE.local.md    — auto-loaded by Claude Code as project memory for a session whose project
#                        directory is this worktree. This channel needs no hook registration at all,
#                        which is load-bearing: a session INSIDE a worktree reads THAT WORKTREE's
#                        committed .claude/settings.json, so hook config that exists only
#                        uncommitted never fires there. Without this copy the context hook silently
#                        does nothing in exactly the case it exists for.
# The project's own lines (GROVE_NOTE_FILE), from the checkout the settings came from.
# {name} {url} {local_url} {db} {dir} {main_url} stand for this worktree's values; {dir} is its folder in the
# container.
grove_project_note() { # <name>
	[ -n "$NOTE_FILE" ] && [ -f "$PROJECT_ROOT/$NOTE_FILE" ] || return 0
	sed -e "s|{name}|$1|g" -e "s|{url}|$(grove_wt_url "$1")|g" -e "s|{local_url}|https://$(grove_wt_local_host "$1")|g" \
		-e "s|{db}|$(grove_wt_db "$1")|g" -e "s|{dir}|$(grove_wt_container_dir "$1")|g" \
		-e "s|{main_url}|https://$(grove_main_host)|g" "$PROJECT_ROOT/$NOTE_FILE"
	echo
}

grove_write_note() { # <name>
	local name="$1" wt url db branch state detail sub sid
	wt="$(grove_wt_dir "$name")"
	[ -d "$wt" ] || return 0
	branch="$(grove_meta_get "$wt" BRANCH)"
	[ -n "$branch" ] || branch="$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null)"

	url=""; db=""
	state="$(grove_build_state "$name")"
	detail="$(grove_build_detail "$name" "$state")"
	if grove_has_site "$name"; then
		url="$(grove_wt_url "$name")"; db="$(grove_wt_db "$name")"
	fi

	{
		echo "# This worktree"
		echo
		if [ -n "$url" ]; then
			echo "You are in an isolated git worktree (\`$name\`, branch \`$branch\`) with your OWN site,"
			echo "database and data directories — a copy of the shared dev site taken when this worktree was"
			echo "created. Changing it cannot affect the main site or any other session."
			echo
			echo "| | |"
			echo "|---|---|"
			echo "| Site | $url |"
			if [ "$PRIMARY_NAME" = "local" ]; then
				[ -n "$ZONE" ] && echo "| Public name | https://$(grove_wt_host "$name") (from anywhere; work with the one above) |"
			elif [ "$STACK" = "ddev" ]; then
				echo "| Local name | https://$(grove_wt_local_host "$name") |"
			fi
			echo "| Database | \`$db\` (the main site's \`$(grove_main_db)\` is off-limits) |"
			echo "| Branch | \`$branch\` |"
			while IFS= read -r sub; do
				[ -n "$sub" ] && [ -e "$wt/$sub/.git" ] || continue
				echo "| Submodule branch | \`$(git -C "$wt/$sub" symbolic-ref --quiet --short HEAD 2>/dev/null || echo '(detached)')\` (in $sub) |"
			done <<EOF
$SUBMODULES
EOF
			sid="$(grove_session_id "$wt")"
			[ -n "$sid" ] && echo "| Session | \`$sid\` · resume: \`claude --resume $sid\` |"
			case "$state" in
			ready) echo "| Site state | **ready** — built $(grove_meta_get "$wt" BUILT) |" ;;
			building) echo "| Site state | **being built right now** ($detail) |" ;;
			pending) echo "| Site state | not built yet |" ;;
			interrupted) echo "| Site state | **the last build was cut off** ($detail) |" ;;
			failed) echo "| Site state | **the last build failed** ($detail) |" ;;
			esac
			echo
			case "$state" in
			building)
				echo "**The site is being built as you read this** ($detail)."
				echo
				echo "Nothing to do but wait. It is one build at a time, so starting another does nothing;"
				echo "\`grove list\` in the main checkout shows how far along it is."
				echo
				;;
			pending)
				echo "**The site is not built yet.** It builds itself on your first file change (that is the"
				echo "\`.grove-provision-pending\` marker) — or run \`grove provision $name\` to do it now."
				echo
				;;
			interrupted|failed)
				echo "**The last build did not finish** ($detail)."
				echo
				echo "The site may be partly up or not up at all; treat what it serves as unreliable until a"
				echo "build completes."
				echo
				echo "Your next file change retries it automatically, up to a couple of attempts. If it keeps"
				echo "failing, run it from a terminal instead — the on-edit hook has a timeout, and a long"
				echo "build (composer, di:compile) can simply outrun it, which is what \"cut off\" means above:"
				echo
				echo '```bash'
				echo "grove provision $name"
				echo '```'
				echo
				echo "The build's own output is in \`${GROVE_LOG_FILE#"$MAIN_ROOT"/}\`."
				echo
				;;
			esac
			case "$state" in
			pending|building|interrupted|failed)
				echo "**A file can be in HEAD before it is on disk here.** The checkout is still filling in"
				echo "behind you, and on a synced stack the container's view lags the host's. If an edit fails"
				echo "with \"file does not exist\" for something \`git show HEAD:<path>\` clearly has, that is"
				echo "this — not a broken worktree. Materialise the one file you need and carry on:"
				echo
				echo '```bash'
				echo "git checkout HEAD -- <path>"
				echo '```'
				echo
				;;
			esac
		else
			echo "You are in an isolated git worktree (\`$name\`, branch \`$branch\`) with NO site of its own."
			echo "File edits, commits and merges all work normally; there is just nothing to browser-test here."
			echo "Treat the shared dev site as READ-ONLY — do not run tests or fixtures against it."
			echo
		fi
		if [ -n "$SUBMODULES" ]; then
			echo "Each submodule ($(printf '%s\n' "$SUBMODULES" | sed 's/.*/`&`/' | paste -sd, - | sed 's/,/, /g')) is a LINKED WORKTREE of its repository, not a clone."
			echo "Commit work there as usual; the main checkout sees those commits immediately. (\`git status\` at"
			echo "the worktree root always shows it as modified — that is the linked-worktree setup, not your"
			echo "doing.)"
			echo
		fi
		echo "## Rules"
		echo
		if [ "$STACK" != "none" ]; then
			echo "- **Never restart, stop or delete the stack** — one $STACK project serves the main site and"
			echo "  every other session's site. Taking it down takes all of them down."
		fi
		echo "- **Commit your work before the session ends.** Committed work survives on the branch;"
		echo "  uncommitted work keeps this worktree occupying its slot until someone force-removes it."
		echo "- **Do not run \`grove remove\` or \`grove sync-db\` on your own worktree from in here** — that is"
		echo "  main-checkout plumbing."
		echo
		grove_project_note "$name"
		echo "## When the work is finished"
		echo
		echo "Never run a bare \`git merge\` into the main branch from in here: it is checked out in the main"
		echo "checkout, and git refuses to move a branch that is checked out elsewhere. Landing goes through"
		echo "grove, whose git calls all run against the main checkout — which is what makes it safe to invoke"
		echo "from inside this worktree:"
		echo
		echo '```bash'
		echo "grove merge $name --keep   # land the work; this worktree stays fully up"
		echo '```'
		echo
		echo "\`--keep\` leaves the worktree, its branch and its site untouched, so you keep working and can"
		echo "merge again later — each run lands only the commits since the last. Without \`--keep\` the whole"
		echo "thing is released afterwards, and since that deletes the directory you are standing in, leave"
		echo "the worktree first (ExitWorktree) and run it from the main checkout."
		echo
		echo "_Written by grove. Do not edit — it is rewritten whenever the worktree's site changes._"
	} >"$wt/WORKTREE-SITE.md" 2>/dev/null || grove_log "WARN: could not write WORKTREE-SITE.md"

	cp "$wt/WORKTREE-SITE.md" "$wt/CLAUDE.local.md" 2>/dev/null || grove_log "WARN: could not write CLAUDE.local.md"
}

# Carry the MAIN checkout's current hook config into the worktree, overwriting the committed copies.
# Same reason as CLAUDE.local.md above: the session in here runs the worktree's own committed
# settings.json, and that is whatever was last committed rather than what is configured today. Once
# the config IS committed the two are identical and this is a no-op. grove_worktree_dirty excludes
# both paths, so the overwrite never reads as session work.
grove_sync_hook_config() { # <wt-path>
	[ -f "$MAIN_ROOT/.claude/settings.json" ] || return 0
	mkdir -p "$1/.claude/hooks" 2>/dev/null
	cp -p "$MAIN_ROOT/.claude/settings.json" "$1/.claude/settings.json" 2>/dev/null \
		|| grove_log "WARN: could not sync settings.json"
	if [ -d "$MAIN_ROOT/.claude/hooks" ]; then
		cp -p "$MAIN_ROOT/.claude/hooks/"* "$1/.claude/hooks/" 2>/dev/null || true
	fi
}

# --- remove ---------------------------------------------------------------------------------------
# Delete a removed worktree's branch if it is merged, and say which of the two happened: a branch that is
# silently gone looks lost, and one that silently stays is work nobody knows is waiting.
grove_branch_drop() { # <submodule, or empty for the project> <branch>
	local repo="$MAIN_ROOT${1:+/$1}" where="${1:-the project}"
	git -C "$repo" show-ref --verify --quiet "refs/heads/$2" || return 0
	if git -C "$repo" branch -d "$2" >/dev/null 2>&1; then
		printf 'Deleted branch %s in %s (merged).\n' "$2" "$where"
	else
		printf 'Kept branch %s in %s (not merged).\n' "$2" "$where"
	fi
}

grove_remove() { # <name> [-f]
	local name="$1" force="${2:-}" wt branch sub sub_branch dirty
	wt="$(grove_wt_dir "$name")"

	# A leftover directory git does not know as a worktree: just delete it. Running the worktree
	# machinery on it would aim at the MAIN CHECKOUT instead — `git -C` walks UP out of a plain
	# directory — so `symbolic-ref` would answer the main branch and a teardown could act on the wrong
	# repository. Refusing early is the difference between a clear message and a dangerous one.
	if [ -d "$wt" ] && ! grove_is_worktree "$wt"; then
		printf 'Removing leftover directory %s (not a worktree — nothing of git'\''s is in it)\n' "$wt"
		rm -rf "$wt"
	fi

	if grove_is_worktree "$wt"; then
		dirty="$(grove_worktree_dirty "$wt"; grove_submodules_dirty "$wt")"
		if [ -n "$dirty" ] && [ "$force" != "-f" ] && [ "$force" != "--force" ]; then
			printf 'error: %s has uncommitted changes or untracked files:\n' "$name" >&2
			printf '%s\n' "$dirty" | head -20 >&2
			printf 'Re-run with --force to destroy them.\n' >&2
			return 1
		fi
		# While its files are still there: the command may read the slot's settings to know what to drop.
		case "$SITE_REMOVE" in
		0|'') ;;
		1)	if [ -n "$SITE_COMMAND" ] && grove_has_site "$name" && grove_stack_running; then
				grove_site_command remove "$name" >>"$GROVE_LOG_FILE" 2>&1 \
					|| grove_log "WARN: $SITE_COMMAND remove $name failed"
			fi ;;
		*)	# A command line of its own. Its refusal is reported and not overruled: it may be protecting work.
			if grove_has_site "$name"; then
				# shellcheck disable=SC2086
				if ! (cd "$MAIN_ROOT" && $SITE_REMOVE "$name") >>"$GROVE_LOG_FILE" 2>&1 </dev/null; then
					grove_log "WARN: $SITE_REMOVE $name failed"
					printf 'warning: "%s %s" did not succeed, so what it looks after is still there — see %s\n' "$SITE_REMOVE" "$name" "$GROVE_LOG_FILE" >&2
				fi
			fi ;;
		esac
		branch="$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null)"
		local gone=""
		while IFS= read -r sub; do
			[ -n "$sub" ] || continue
			sub_branch="$([ -e "$wt/$sub/.git" ] && git -C "$wt/$sub" symbolic-ref --quiet --short HEAD 2>/dev/null)"
			# Only when git knows it as a worktree of the submodule repo — otherwise `worktree remove`
			# prints a bare "is not a working tree" fatal over an otherwise clean teardown.
			if git -C "$MAIN_ROOT/$sub" worktree list --porcelain 2>/dev/null | grep -qxF "worktree $wt/$sub"; then
				git -C "$MAIN_ROOT/$sub" worktree remove --force "$wt/$sub" >/dev/null 2>&1
			fi
			[ -n "$sub_branch" ] && gone="$gone$sub	$sub_branch
"
		done <<EOF
$SUBMODULES
EOF
		git -C "$MAIN_ROOT" worktree remove --force "$wt" >/dev/null 2>&1 \
			|| grove_log "WARN: git worktree remove failed for $wt"
		# -d only deletes a branch whose commits are already merged, so committed-but-unmerged work
		# survives as a branch rather than being destroyed here.
		while IFS="$(printf '\t')" read -r sub sub_branch; do
			[ -n "$sub_branch" ] && grove_branch_drop "$sub" "$sub_branch"
		done <<EOF
$gone
EOF
		[ -n "${branch:-}" ] && grove_branch_drop "" "$branch"
	fi

	git -C "$MAIN_ROOT" worktree prune >/dev/null 2>&1
	grove_submodules_prune

	if grove_has_site "$name" && grove_stack_running; then
		grove_db_drop "$name" && printf 'Dropped database %s.\n' "$(grove_wt_db "$name")"
	fi
	# The container keeps its own copy of anything sync-ignored, so it has to be told explicitly.
	grove_container_purge "$name"
	printf '%s is free.\n' "$name"
	grove_log "released $name"
}

# --- merge ------------------------------------------------------------------------------------------
#
# THE post-review path, and the fiddliest thing grove absorbs. The submodule's branch is merged first,
# so the outer pointer bump can reference the already-merged commit.
#
# With --keep the teardown is skipped entirely: worktree, branch, site and database stay up, the
# session keeps working on the same branch, and a later merge lands only the commits since — both
# rev-list guards below count HEAD..branch, so an already-landed history is simply a no-op.
grove_merge() { # <name> [--keep]
	local name="$1" keep="${2:-}" wt branch sub sub_main sub_branch dirty unmerged real
	case "$keep" in ""|--keep|-k) ;; *) printf 'error: unknown merge option %s (only --keep)\n' "$keep" >&2; return 1 ;; esac

	wt="$(grove_wt_dir "$name")"
	if ! grove_is_worktree "$wt"; then
		if [ -d "$wt" ]; then
			printf 'error: %s has a leftover directory but no worktree — clear it with: grove remove %s\n' "$name" "$name" >&2
		else
			printf 'error: %s has no worktree (for leftover branches, see: grove prune-merged)\n' "$name" >&2
		fi
		return 1
	fi

	branch="$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null)" \
		|| { printf 'error: %s is on a detached HEAD — nothing safe to merge\n' "$name" >&2; return 1; }
	[ -n "$branch" ] || { printf 'error: %s is on a detached HEAD — nothing safe to merge\n' "$name" >&2; return 1; }

	# Uncommitted work cannot be merged; there is deliberately no --force here.
	dirty="$(grove_worktree_dirty "$wt"; grove_submodules_dirty "$wt")"
	if [ -n "$dirty" ]; then
		printf 'error: %s has uncommitted changes — commit them (in the worktree) before merging:\n' "$name" >&2
		printf '%s\n' "$dirty" | head -20 >&2
		return 1
	fi

	# Refuse to carry a grove-managed path across. These hold each checkout's own local data, so
	# merging one checkout's copy into another is meaningless at best — and for a `link` path it
	# replaces the target checkout's real directory with a symlink pointing at itself.
	local managed; managed="$(grove_merge_touches_managed "$branch")"
	if [ -n "$managed" ]; then
		printf 'error: %s changes paths grove manages as local data:\n' "$branch" >&2
		printf '%s\n' "$managed" | sort -u | sed 's/^/       /' >&2
		printf 'Merging them would overwrite the main checkout'\''s own copies. Drop them from the branch\n' >&2
		printf 'first (git rm --cached <path> && commit), then re-run.\n' >&2
		return 1
	fi

	# 0. Everything that receives commits must be ON a branch. Git merges into a detached HEAD without a word, and
	#    what it makes there is on no branch: pushing the main branch leaves it behind. Asked for all of them before
	#    the first merge, so that a refusal leaves nothing half landed.
	local detached=""
	while IFS= read -r sub <&3; do
		[ -n "$sub" ] && [ -e "$wt/$sub/.git" ] || continue
		sub_branch="$(git -C "$wt/$sub" symbolic-ref --quiet --short HEAD 2>/dev/null)"
		[ -n "$sub_branch" ] && [ "$(git -C "$MAIN_ROOT/$sub" rev-list --count "HEAD..$sub_branch" 2>/dev/null)" != "0" ] || continue
		git -C "$MAIN_ROOT/$sub" symbolic-ref --quiet HEAD >/dev/null 2>&1 || detached="$detached       $MAIN_ROOT/$sub
"
	done 3<<EOF
$SUBMODULES
EOF
	git -C "$MAIN_ROOT" symbolic-ref --quiet HEAD >/dev/null 2>&1 || detached="$detached       $MAIN_ROOT
"
	if [ -n "$detached" ]; then
		printf 'error: nothing was merged — these are on no branch (detached HEAD), so the merge would be on none either:\n%s' "$detached" >&2
		printf 'Check out the branch to land on there (for example git checkout master), then re-run.\n' >&2
		return 1
	fi

	# 1. Each submodule's branch into that submodule's current branch.
	while IFS= read -r sub <&3; do
		[ -n "$sub" ] && [ -e "$wt/$sub/.git" ] || continue
		sub_main="$MAIN_ROOT/$sub"
		sub_branch="$(git -C "$wt/$sub" symbolic-ref --quiet --short HEAD 2>/dev/null)"
		[ -n "$sub_branch" ] && [ "$(git -C "$sub_main" rev-list --count "HEAD..$sub_branch" 2>/dev/null)" != "0" ] || continue
		printf 'Merging submodule branch %s into %s …\n' "$sub_branch" "$(git -C "$sub_main" symbolic-ref --short HEAD)"
		git -C "$sub_main" -c core.commitGraph=false merge --no-edit "$sub_branch" || {
			printf 'error: the submodule merge has conflicts — resolve in %s (or grove merge-abort), then re-run\n' "$sub_main" >&2
			return 1
		}
	done 3<<EOF
$SUBMODULES
EOF

	# 2. This repo's branch into the main checkout's current branch.
	#
	# With a submodule, the pointer ALWAYS conflicts here, by construction: step 1 has just moved the
	# submodule's branch, so the outer branch's recorded pointer and it no longer share a merge base.
	# Git stops with "Failed to merge submodule … (commits don't follow merge-base)". That is expected
	# rather than something to hand back — the submodule was merged a moment ago, so its current HEAD
	# is by definition the pointer this merge should record.
	#
	# `core.commitGraph=false` is not cosmetic. Resolving a submodule conflict makes git read commits
	# out of the submodule's object store, and in this layout — one shared git dir with a linked
	# worktree per slot — that lookup goes wrong and git aborts with
	#     fatal: invalid commit position. commit-graph is likely corrupt
	# which is misleading: nothing is corrupt, both graphs verify and every object is present. With the
	# graph off git takes the other code path and reports the ordinary conflict, which is resolved below.
	if [ "$(git -C "$MAIN_ROOT" rev-list --count "HEAD..$branch" 2>/dev/null)" != "0" ]; then
		printf 'Merging %s into %s …\n' "$branch" "$(git -C "$MAIN_ROOT" symbolic-ref --short HEAD)"
		git -C "$MAIN_ROOT" -c core.commitGraph=false merge --no-edit "$branch" || {
			# Auto-resolve ONLY when submodule pointers are all that is unmerged. A real content conflict,
			# or anything else alongside them, still stops for a human.
			unmerged="$(git -C "$MAIN_ROOT" diff --name-only --diff-filter=U)"
			real="$(while IFS= read -r sub; do grove_is_submodule "$sub" || printf '%s' "$sub"; done <<EOF
$unmerged
EOF
)"
			if [ -z "$unmerged" ] || [ -n "$real" ]; then
				printf 'error: merge has conflicts — resolve in %s (or grove merge-abort), then re-run\n' "$MAIN_ROOT" >&2
				return 1
			fi
			printf 'Resolving the expected submodule-pointer conflict to the submodule'\''s merged HEAD …\n'
			printf '%s\n' "$unmerged" | tr '\n' '\0' | (cd "$MAIN_ROOT" && xargs -0 git add --) \
				&& git -C "$MAIN_ROOT" -c core.commitGraph=false commit --no-edit || {
					printf 'error: could not complete the merge in %s\n' "$MAIN_ROOT" >&2
					return 1
				}
		}
	fi

	# 3. Bump the submodule pointer when the merges left it behind. Pathspec-limited, so no unrelated
	#    staged work in the main checkout can ride along on this commit.
	while IFS= read -r sub <&3; do
		[ -n "$sub" ] || continue
		[ "$(git -C "$MAIN_ROOT" rev-parse "HEAD:$sub" 2>/dev/null)" != "$(git -C "$MAIN_ROOT/$sub" rev-parse HEAD 2>/dev/null)" ] || continue
		printf 'Bumping the %s submodule pointer …\n' "$sub"
		git -C "$MAIN_ROOT" commit -m "chore: bump the $sub submodule for $branch" -- "$sub" \
			|| { printf 'error: could not commit the submodule bump\n' >&2; return 1; }
	done 3<<EOF
$SUBMODULES
EOF

	# 4. Teardown — the branches are merged now, so remove's `branch -d` finally succeeds.
	if [ -n "$keep" ]; then
		printf 'Landed. %s stays up — branch %s continues; merge again to land later commits.\n' "$name" "$branch"
	else
		grove_remove "$name"
	fi
}

# A `merge` that hits a conflict stops with the merge IN PROGRESS in the main checkout — a submodule, the outer
# repository, or both — and every later `merge` fails on it. A session confined to its worktree cannot reach
# there. When it has resolved the conflict on ITS branch instead (merged the main branch into it), this drops
# the stale attempt and `merge` lands cleanly. Nothing is lost: what was being merged is on the branches.
grove_merge_abort() {
	local repo sub any=0
	while IFS= read -r sub <&3; do
		repo="$MAIN_ROOT${sub:+/$sub}"
		git -C "$repo" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 || continue
		printf 'Aborting the merge in progress in %s …\n' "$repo"
		git -C "$repo" -c core.commitGraph=false merge --abort || return 1
		any=1
	done 3<<EOF
$SUBMODULES

EOF
	if [ "$any" = "0" ]; then printf 'No merge in progress — nothing to abort.\n'
	else printf 'Aborted. Run grove merge again once the branch carries the resolution.\n'; fi
}

# Delete fully-merged worktree branches — what a session leaves behind when its worktree is already
# gone (clean exit, or Claude Code's periodic sweep) and its work has since been merged. `branch -d`
# refuses unmerged branches and branches checked out in a live worktree, so this can never destroy
# work; it only collects garbage.
grove_prune_merged() {
	local repo label sub b any=0
	# The empty line at the end stands for this repository itself
	while IFS= read -r sub <&3; do
		repo="$MAIN_ROOT${sub:+/$sub}"
		label="${sub:-this repo}"
		git -C "$repo" worktree prune >/dev/null 2>&1
		while IFS= read -r b; do
			[ -n "$b" ] || continue
			if git -C "$repo" branch -d "$b" >/dev/null 2>&1; then
				printf 'Deleted merged branch %s (%s)\n' "$b" "$label"
				any=1
			fi
		done <<EOF
$(git -C "$repo" branch --list "${BRANCH_PREFIX}*" --merged HEAD --format '%(refname:short)' 2>/dev/null)
EOF
	done 3<<EOF
$SUBMODULES

EOF
	[ "$any" = "1" ] || printf 'Nothing to prune — no fully-merged %s* branches.\n' "$BRANCH_PREFIX"
}

# --- how long since the session holding a worktree last did anything ---------------------------------
#
# Hours since the owning session's transcript was last written, or empty when it cannot be
# established. Purely informational: `list` shows it so a worktree nobody is using stops looking
# exactly like one somebody is.
#
# WHY THIS SIGNAL. Two tempting ones are wrong. "Clean tree + fully merged" is NOT abandonment — it is
# precisely the state a healthy session sits in after `merge --keep`, so reclaiming on it kills live
# sessions. And directory mtime lies: anything watching the filesystem touches a worktree without a
# session being near it (PhpStorm wrote .idea/workspace.xml into a path seconds after teardown).
#
# Best-effort by construction. When any link is missing this returns EMPTY and the caller must render
# that as "unknown" — never as "idle". A missing record is an absence of evidence, and treating it as
# evidence of absence is how a live session loses its site.
grove_idle_hours() { # <wt-path>
	local wt="$1" transcript sid mtime
	transcript="$(grove_meta_get "$wt" TRANSCRIPT)"
	if [ -z "$transcript" ] || [ ! -f "$transcript" ]; then
		sid="$(grove_session_id "$wt")"
		[ -n "$sid" ] || return 0
		# SEARCHED BY ID, not predicted. Claude Code names the directory after the folder the session STARTED
		# in: for a session in a worktree that is the worktree's, and one that was moved keeps its first.
		transcript="$(find "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects" -maxdepth 2 -name "$sid.jsonl" 2>/dev/null | head -1)"
	fi
	[ -f "$transcript" ] || return 0
	mtime="$(stat -f %m "$transcript" 2>/dev/null)" || return 0
	[ -n "$mtime" ] || return 0
	printf '%s' "$(( ( $(date +%s) - mtime ) / 3600 ))"
}

grove_list() {
	local stack_up="no"; grove_stack_running && stack_up="yes"
	local i name dir url state notes

	printf '%-20s  %-32s  %-42s  %-8s  %s\n' "WORKTREE" "BRANCH" "SITE" "SESSION" "STATE"

	if [ "$NAMING" = "slots" ]; then
		i=1
		while [ "$i" -le "$SLOTS" ]; do
			name="wt$i"; i=$((i + 1))
			dir="$(grove_wt_dir "$name")"
			url="$(grove_has_site "$name" && grove_wt_url "$name")"
			if ! grove_is_worktree "$dir"; then
				notes=""
				[ -d "$dir" ] && notes="stale directory — safe to delete"
				if [ "$stack_up" = "yes" ] && grove_db_exists "$(grove_wt_db "$name")"; then
					notes="${notes:+$notes; }stale database — a reused slot reseeds it"
				fi
				state="free"
				[ -n "$notes" ] && state="free ($notes)"
				printf '%-20s  %-32s  %-42s  %-8s  %s\n' "$name" "-" "-" "-" "$state"
				continue
			fi
			grove_list_row "$name" "$dir" "$stack_up"
		done
	fi

	# Worktrees that are not slots: `free` naming, and the noslot-* overflow ones that were created
	# while every slot was busy. Nothing ever prunes those, so at minimum they must be visible.
	for dir in "$WORKTREES_DIR"/*; do
		[ -d "$dir" ] || continue
		name="$(basename "$dir")"
		case "$name" in wt[0-9]*) [ "$NAMING" = "slots" ] && continue ;; esac
		grove_is_worktree "$dir" || continue
		grove_list_row "$name" "$dir" "$stack_up"
	done

	[ "$stack_up" = "no" ] && [ "$STACK" != "none" ] && \
		printf '\n(the %s stack is not running — database state unknown)\n' "$STACK"
	return 0
}

grove_list_row() { # <name> <dir> <stack-up>
	local name="$1" dir="$2" stack_up="$3" branch state url idle bstate detail sid
	branch="$(git -C "$dir" symbolic-ref --quiet --short HEAD 2>/dev/null || echo '(detached)')"
	state="in use"
	[ -n "$(grove_worktree_dirty "$dir"; grove_submodules_dirty "$dir")" ] && state="in use, uncommitted changes"
	url="-"
	if grove_has_site "$name"; then
		url="$(grove_wt_url "$name")"
		# THE ROW SAYS WHICH OF THE THREE IT IS, always — including "ready". A row that simply omits
		# any complaint is not the same signal: it reads identically to one whose site state nobody
		# checked, which is exactly the ambiguity this column exists to remove.
		#
		# Uppercase is reserved for what needs attention, matching NO DATABASE below. A build in
		# flight is information, not a problem, so it does not shout.
		bstate="$(grove_build_state "$name")"
		detail="$(grove_build_detail "$name" "$bstate")"
		case "$bstate" in
		building)    state="$state, building ${detail}" ;;
		pending)     state="$state, site not built yet" ;;
		interrupted) state="$state, BUILD CUT OFF ${detail}" ;;
		failed)      state="$state, BUILD FAILED ${detail}" ;;
		ready)
			state="$state, site ready"
			# Only meaningful once a build has finished: during one the seed is legitimately mid-flight.
			if [ "$stack_up" = "yes" ] && ! grove_db_exists "$(grove_wt_db "$name")"; then
				state="$state, NO DATABASE"
			fi
			;;
		esac
	fi
	idle="$(grove_idle_hours "$dir")"
	if [ -n "$idle" ]; then
		# Hours below two days, then whole days ROUNDED rather than truncated — 44h reported as "1d"
		# reads as half the neglect it is, and this number exists to be judged by eye.
		if [ "$idle" -ge 48 ]; then
			state="$state, idle $(( (idle + 12) / 24 ))d"
		else
			state="$state, idle ${idle}h"
		fi
	else
		state="$state, idle unknown"
	fi
	# Eight characters tell two sessions apart by eye; `info` has the whole id and the command to resume it.
	sid="$(grove_session_id "$dir")"
	printf '%-20s  %-32s  %-42s  %-8s  %s\n' "$name" "$branch" "$url" "$(printf '%.8s' "${sid:--}")" "$state"
}

grove_info() { # <name>
	local name="$1" wt branch ahead bstate detail built sub sid
	wt="$(grove_wt_dir "$name")"
	grove_is_worktree "$wt" || { printf 'error: %s is not a worktree\n' "$name" >&2; return 1; }
	branch="$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null || echo '(detached)')"

	printf '\n  %-16s %s\n' "worktree" "$name"
	printf '  %-16s %s\n' "path" "$wt"
	printf '  %-16s %s\n' "branch" "$branch"
	while IFS= read -r sub; do
		[ -n "$sub" ] && [ -e "$wt/$sub/.git" ] || continue
		printf '  %-16s %s (%s)\n' "submodule branch" "$(git -C "$wt/$sub" symbolic-ref --quiet --short HEAD 2>/dev/null || echo '-')" "$sub"
	done <<EOF
$SUBMODULES
EOF
	printf '  %-16s %s\n' "created" "$(grove_created "$wt")"
	sid="$(grove_session_id "$wt")"
	printf '  %-16s %s\n' "session" "${sid:+$sid — claude --resume }${sid:-unknown}"
	printf '  %-16s %s\n' "profile" "$PLATFORM"

	if grove_has_site "$name"; then
		printf '  %-16s %s\n' "site" "$(grove_wt_url "$name")"
		[ "$STACK" = "ddev" ] && printf '  %-16s https://%s\n' "local name" "$(grove_wt_local_host "$name")"
		printf '  %-16s %s\n' "container path" "$(grove_wt_container_dir "$name")"
		printf '  %-16s %s' "database" "$(grove_wt_db "$name")"
		if grove_stack_running; then
			grove_db_exists "$(grove_wt_db "$name")" && printf ' (present)' || printf ' (MISSING)'
		fi
		printf '\n'

		# The same states `list` reports, with the one line of remedy that does not fit in a column.
		bstate="$(grove_build_state "$name")"
		detail="$(grove_build_detail "$name" "$bstate")"
		built="$(grove_meta_get "$wt" BUILT)"
		case "$bstate" in
		ready)
			printf '  %-16s ready%s\n' "build" "${built:+ (built $built)}"
			;;
		building)
			printf '  %-16s building %s\n' "build" "$detail"
			printf '  %-16s %s\n' "" "one build at a time; another grove provision would be refused"
			;;
		pending)
			printf '  %-16s not built yet — builds on the first file change\n' "build"
			printf '  %-16s %s\n' "" "or now, with: grove provision $name"
			;;
		interrupted|failed)
			printf '  %-16s %s — %s\n' "build" \
				"$([ "$bstate" = "failed" ] && printf 'FAILED' || printf 'CUT OFF part-way')" "$detail"
			printf '  %-16s %s\n' "" "retry: grove provision $name   (a terminal has no hook timeout)"
			printf '  %-16s failed attempts so far: %s\n' "" "$(grove_build_failures "$name")"
			printf '  %-16s output: %s\n' "" "$GROVE_LOG_FILE"
			;;
		esac
	else
		printf '  %-16s %s\n' "site" "none (naming=$NAMING, stack=$STACK)"
	fi

	ahead="$(git -C "$MAIN_ROOT" rev-list --count "HEAD..$branch" 2>/dev/null)"
	printf '  %-16s %s\n' "commits to land" "${ahead:-?}"
	local dirty; dirty="$(grove_worktree_dirty "$wt"; grove_submodules_dirty "$wt")"
	printf '  %-16s %s\n' "working tree" "$([ -n "$dirty" ] && echo 'dirty' || echo 'clean')"

	printf '\n  paths\n'
	local rel strategy
	while IFS="$(printf '\t')" read -r rel strategy; do
		[ -n "$rel" ] || continue
		printf '    %-28s %s\n' "$rel" "$strategy"
	done <<EOF
$(grove_each_path)
EOF
	printf '\n'
}

# Run a command in a worktree — inside the container when there is one, since that is where the
# toolchain lives and where the paths in a site's config resolve.
grove_shell() { # <name> [command...]
	local name="$1"; shift
	local wt; wt="$(grove_wt_dir "$name")"
	grove_is_worktree "$wt" || { printf 'error: %s is not a worktree\n' "$name" >&2; return 1; }

	if [ "$STACK" = "none" ] || ! grove_stack_running; then
		if [ "$#" -eq 0 ]; then (cd "$wt" && exec "${SHELL:-/bin/bash}"); else (cd "$wt" && eval "$*"); fi
		return $?
	fi
	local cdir; cdir="$(grove_wt_container_dir "$name")"
	if [ "$#" -eq 0 ]; then
		(cd "$MAIN_ROOT" && ddev ssh --dir "$cdir")
	else
		grove_stack_exec "cd '$cdir' && $*"
	fi
}

grove_sync_db() { # <name>
	local name="$1"
	grove_has_site "$name" || { printf 'error: %s has no database of its own\n' "$name" >&2; return 1; }
	grove_is_worktree "$(grove_wt_dir "$name")" || { printf 'error: %s is not a worktree\n' "$name" >&2; return 1; }
	grove_stack_running || { printf 'error: the %s stack is not running\n' "$STACK" >&2; return 1; }
	if [ -n "$SITE_COMMAND" ]; then
		grove_site_command reseed "$name" || { printf 'error: %s reseed %s failed\n' "$SITE_COMMAND" "$name" >&2; return 1; }
		printf 'Done — %s\n' "$(grove_wt_url "$name")"
		return 0
	fi
	printf 'Re-seeding %s from %s …\n' "$(grove_wt_db "$name")" "$(grove_main_db)"
	grove_db_seed "$name" || { printf 'error: seeding failed\n' >&2; return 1; }
	grove_write_site_config "$name"
	# Same reason as in provision: a textual hostname rewrite cannot say what the worktree's canonical
	# URL now IS, and re-seeding restores the main store's answer to that question.
	if command -v grove_profile_post_seed >/dev/null 2>&1; then
		grove_profile_post_seed "$MAIN_ROOT" "$(grove_wt_dir "$name")" "$name" \
			"$(grove_wt_db "$name")" "$(grove_wt_url "$name")" "https://$(grove_wt_local_host "$name")" \
			|| grove_log "WARN: the profile's post-seed step failed"
	fi
	printf 'Done — %s\n' "$(grove_wt_url "$name")"
}

# --- wire: everything grove DERIVES rather than asks for ---------------------------------------------
#
# The point of one declaration per path is that the rest follows from it. Nothing below is a setting:
# the hostname list comes from the slot count, the vhost from the docroot, the sync-ignore list from
# whichever paths declared `container`. Re-running this is safe and is how a changed slot count or a
# changed path list gets applied.

grove_re() { printf '%s' "$1" | sed 's/\./\\./g'; }   # a hostname, escaped for an nginx regex

# Every derived file goes through here, content on stdin. `wire --check` compares instead of writing, which
# is what lets a project's checks notice that somebody edited a derived file or changed .grove.conf without
# deriving again.
GROVE_WIRE_CHECK=0
GROVE_WIRE_STALE=0
grove_wire_put() { # <file> [<note>]
	local f="$1" new
	new="$(mktemp)" || return 1
	cat >"$new"
	if [ -f "$f" ] && cmp -s "$new" "$f"; then
		printf '  up to date  %s\n' "${f#"$MAIN_ROOT"/}"
	elif [ "$GROVE_WIRE_CHECK" = "1" ]; then
		printf '  OUT OF DATE %s\n' "${f#"$MAIN_ROOT"/}"
		GROVE_WIRE_STALE=1
	else
		mkdir -p "$(dirname "$f")" && cat "$new" >"$f" || { rm -f "$new"; return 1; }
		printf '  wrote       %s%s\n' "${f#"$MAIN_ROOT"/}" "${2:-}"
	fi
	rm -f "$new"
}

grove_wires() { case " $WIRE " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

grove_wire_hostnames() {
	local f="$MAIN_ROOT/$HOSTNAMES_FILE" i out
	out="$(mktemp)" || return 1
	{
		echo "# Generated by grove — do not edit. Re-run: grove wire"
		echo "#"
		echo "# One hostname per serving slot. ddev merges every .ddev/config.*.yaml into config.yaml, so"
		echo "# these are additive and config.yaml stays the stock project config."
		echo "#"
		echo "# Registering the hostname here is what makes ddev-router route it and mkcert include it in the"
		echo "# project certificate — an unregistered hostname never reaches the web server at all. Changing"
		echo "# the list needs a \`ddev restart\`."
		echo "#"
		echo "# Multi-level names (wt1.$PROJECT.$LOCAL_ZONE) do NOT work: the wildcard DNS for $LOCAL_ZONE covers"
		echo "# a single label only. Hence the flat form."
		echo "additional_hostnames:"
		i=1
		while [ "$i" -le "$SLOTS" ]; do printf '    - %s-wt%s\n' "$PROJECT" "$i"; i=$((i + 1)); done
	} >"$out"
	grove_wire_put "$f" " ($SLOTS hostnames)" <"$out"
	rm -f "$out"
}

grove_wire_self_connect() {
	local f="$MAIN_ROOT/$SELF_CONNECT_FILE" i out
	out="$(mktemp)" || return 1
	{
		echo "# Generated by grove — do not edit. Re-run: grove wire"
		echo "#"
		echo "# The site's own names point at the container itself. An application that calls its own URL (a"
		echo "# scheduled job, a webhook it sends to itself) would otherwise leave through the host: slower, and"
		echo "# impossible where another program holds port 443 there."
		echo "services:"
		echo "  web:"
		echo "    extra_hosts:"
		printf '      - "%s.%s:127.0.0.1"\n' "$PROJECT" "$LOCAL_ZONE"
		i=1
		while [ "$i" -le "$SLOTS" ]; do printf '      - "%s-wt%s.%s:127.0.0.1"\n' "$PROJECT" "$i" "$LOCAL_ZONE"; i=$((i + 1)); done
		if [ -n "$ZONE" ]; then
			[ "${GROVE_PUBLIC_MAIN:-0}" = "1" ] && printf '      - "%s:127.0.0.1"\n' "$(grove_public_host)"
			i=1
			while [ "$i" -le "$SLOTS" ]; do printf '      - "%s:127.0.0.1"\n' "$(grove_public_host "wt$i")"; i=$((i + 1)); done
		fi
	} >"$out"
	grove_wire_put "$f" <"$out"
	rm -f "$out"
}

grove_wire_vhost() {
	local f="$MAIN_ROOT/.ddev/nginx_full/grove-worktrees.conf" root out
	out="$(mktemp)" || return 1
	root="$CONTAINER_ROOT/$WORKTREES_REL/\$grovewt"
	[ -n "$DOCROOT" ] && root="$root/$DOCROOT"

	{
		cat <<EOF
# Generated by grove — do not edit. Re-run: grove wire
#
# Serves every per-worktree site from ONE server block. The worktree name is captured out of the Host
# header and substituted into \`root\`, so adding a worktree needs no change here and no reload.
#
# Why a regex rather than one symlink per slot: re-pointing a symlinked docroot needs a php-fpm reload
# to clear the realpath and opcode caches, and a stale cache serves the PREVIOUS worktree's files — a
# failure that reads as "my edits don't show up". A literal path per request has no such state.
#
# Deliberately NOT carrying ddev's generated-file marker — this file is grove's and ddev must leave it
# alone. The marker is spelled with an underscore here (#_ddev-generated) precisely so that saying so
# does not itself trip ddev's scan for it.

# Which worktree a request is for, derived from the Host header — local and public names both. A
# \`map\` rather than a named capture in server_name because nginx will not let two regexes in one
# server_name share a capture name.
map \$host \$grovewt {
    ~^$(grove_re "$PROJECT")-(?<localwt>wt[0-9]+)\.$(grove_re "$LOCAL_ZONE")\$   \$localwt;
EOF
		[ -n "$ZONE" ] && printf '    ~^%s$   $publicwt;\n' "$(grove_public_re '(?<publicwt>wt[0-9]+)')"
		cat <<EOF
    default                                                     "";
}

server {
    server_name ~^$(grove_re "$PROJECT")-wt[0-9]+\.$(grove_re "$LOCAL_ZONE")\$$([ -n "$ZONE" ] && printf '\n                ~^%s$' "$(grove_public_re 'wt[0-9]+')");
    root $root;

    # A worktree is a seeded copy of a real site on a guessable public name. Keep it out of search
    # results — the copy carries the original's content and, often, its licence keys.
    add_header X-Robots-Tag "noindex, nofollow, noarchive, nosnippet" always;

    listen 80;
    listen 443 ssl;
    ssl_certificate /etc/ssl/certs/master.crt;
    ssl_certificate_key /etc/ssl/certs/master.key;

    include /etc/nginx/monitoring.conf;
    index index.php index.htm index.html;
    sendfile off;
    error_log /dev/stdout info;
    access_log /var/log/nginx/access.log;

EOF
		if command -v grove_profile_nginx_locations >/dev/null 2>&1; then
			grove_profile_nginx_locations
		else
			cat <<'EOF'
    location / {
        absolute_redirect off;
        try_files $uri $uri/ /index.php?$query_string;
    }
EOF
		fi
		cat <<'EOF'

    location ~ \.php$ {
        try_files $uri =404;
        fastcgi_split_path_info ^(.+\.php)(/.+)$;
        fastcgi_pass unix:/run/php/php-fpm.sock;
        fastcgi_buffers 16 16k;
        fastcgi_buffer_size 32k;
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        fastcgi_param SCRIPT_NAME $fastcgi_script_name;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_intercept_errors off;
        # The only wall-clock limit in the request path, kept long enough to sit on a debugger
        # breakpoint without a 504.
        fastcgi_read_timeout 3600s;
        fastcgi_param SERVER_NAME $host;
        fastcgi_param HTTPS $fcgi_https;
    }

    # Hidden files, and the usual backup/config/source leftovers.
    location ~* /\.(?!well-known\/) { deny all; }
    location ~* (?:\.(?:bak|conf|dist|fla|in[ci]|log|psd|sh|sql|sw[op])|~)$ { deny all; }

    include /etc/nginx/common.d/*.conf;
    include /mnt/ddev_config/nginx/*.conf;
}
EOF
	} >"$out"
	grove_wire_put "$f" <"$out"
	rm -f "$out"
}

# What the file sync leaves alone, one pattern per line, quoted for YAML. Two sources:
#
#   `container` paths   derived, so the copy and the exclusion cannot drift. That is the whole reason the
#                       strategy exists.
#   GROVE_SYNC_IGNORE   what never has a role in the container: test results, analysis caches, built
#                       packages. The sync agent inside the container POLLS the whole tree, so every file it
#                       is told about costs CPU and memory for as long as the project runs.
#
# How an entry is written decides where it counts, because the sync's own rule (a pattern with a slash is
# anchored to the sync root) silently leaves every worktree out:
#
#   node_modules          no slash: at every depth
#   tests/test-results    with a slash: in the main checkout and in every worktree
#   /docroot/images       leading slash: in the main checkout only
#   scratch/*/            trailing slash: folders only, a file directly in scratch/ still syncs
#   !scratch/shared       an exception to an entry above it
grove_sync_patterns() {
	local i=0 e no rel
	grove_container_paths | while IFS= read -r rel; do
		[ -n "$rel" ] && printf '"/%s/*/%s"\n' "$WORKTREES_REL" "$rel"
	done
	while [ "$i" -lt "${#GROVE_SYNC_IGNORE[@]}" ]; do
		e="${GROVE_SYNC_IGNORE[$i]}"; i=$((i + 1))
		no=""
		case "$e" in '!'*) no='!'; e="${e#!}" ;; esac
		case "$e" in
		'')  ;;
		/*)  printf '"%s%s"\n' "$no" "$e" ;;
		*/*) printf '"%s/%s"\n"%s/%s/*/%s"\n' "$no" "$e" "$no" "$WORKTREES_REL" "$e" ;;
		*)   printf '"%s%s"\n' "$no" "$e" ;;
		esac
	done
	# An overflow worktree has no hostname and no database, so nothing in the container ever serves it.
	[ "$NAMING" = "slots" ] && printf '"/%s/noslot-*"\n' "$WORKTREES_REL"
	return 0
}

grove_wire_sync() {
	local f="$MAIN_ROOT/.ddev/mutagen/mutagen.yml" block tmp owned=""
	block="$(mktemp)" && tmp="$(mktemp)" || return 1

	# The block is built in a FILE and spliced in with getline, never handed to `awk -v`: -v processes
	# escape sequences and aborts on an embedded newline, so a list of more than one line would silently
	# not be written.
	{
		printf '        %s\n' "$GROVE_EXCLUDE_BEGIN"
		grove_sync_patterns | sed 's/^/        - /'
		printf '        %s\n' "$GROVE_EXCLUDE_END"
	} >"$block"

	if [ ! -f "$f" ]; then
		{
			echo "# Written by grove. The marked block is derived from .grove.conf; the rest is yours."
			echo "sync:"
			echo "  defaults:"
			echo '    mode: "two-way-resolved"'
			echo '    stageMode: "neighboring"'
			echo "    ignore:"
			echo "      paths:"
			cat "$block"
			printf '        - "%s"\n' .git .tarballs .DS_Store .idea
			echo '        - "/.ddev/db_snapshots"'
			echo '        - "/.ddev/.importdb*"'
			echo "    symlink:"
			echo '      mode: "posix-raw"'
		} >"$tmp"
	else
		# An existing file is EDITED IN PLACE rather than replaced: it is ddev's, and it carries settings
		# (the symlink mode, the .git exclusions) that must survive. The insertion point is unambiguous —
		# the `paths:` list under `ignore:` — and the block is delimited so re-running replaces it.
		#
		# ddev's copy also carries its generated-file marker, which means DDEV REWRITES IT ON EVERY
		# RESTART, dropping the block without a word. Removing the marker is ddev's own way of saying
		# "this one is mine now".
		grep -q '^#ddev-generated' "$f" && owned=" (took ownership from ddev — its marker regenerated the file on every restart)"
		awk -v b="$GROVE_EXCLUDE_BEGIN" -v e="$GROVE_EXCLUDE_END" -v blockfile="$block" '
			/^#ddev-generated/ { next }
			index($0, b) { skip = 1 }
			skip && index($0, e) { skip = 0; next }
			skip { next }
			{ print }
			!done && /^[[:space:]]*ignore:[[:space:]]*$/ { seen_ignore = 1 }
			seen_ignore && !done && /^[[:space:]]*paths:[[:space:]]*$/ {
				while ((getline line < blockfile) > 0) print line
				close(blockfile)
				done = 1
			}
		' "$f" >"$tmp"
		if ! grep -qF "$GROVE_EXCLUDE_BEGIN" "$tmp"; then
			printf '  %s has no ignore.paths list to extend — add these by hand:\n' "${f#"$MAIN_ROOT"/}"
			grove_sync_patterns | sed 's/^/      - /'
			rm -f "$block" "$tmp"
			GROVE_WIRE_STALE=1
			return 0
		fi
	fi

	if ! cmp -s "$tmp" "$f" && [ "$GROVE_WIRE_CHECK" != "1" ]; then
		owned="$owned — then: ddev mutagen reset (a running session keeps the list it was created with)"
	fi
	grove_wire_put "$f" "$owned" <"$tmp"
	rm -f "$block" "$tmp"
}

grove_wire_files() {
	if grove_wires hostnames; then grove_wire_hostnames; fi
	if grove_wires vhost; then grove_wire_vhost; fi
	if grove_wires self-connect; then grove_wire_self_connect; fi
	if grove_wires sync; then grove_wire_sync; fi
	return 0
}

grove_wire() { # [--check]
	case "${1:-}" in
	'') ;;
	--check)
		[ "$STACK" = "ddev" ] || { printf '  stack is "%s" — nothing derived.\n' "$STACK"; return 0; }
		GROVE_WIRE_CHECK=1
		grove_wire_files
		if [ "$GROVE_WIRE_STALE" = "1" ]; then printf '\n  Derive them again: grove wire\n'; return 1; fi
		return 0
		;;
	*) printf 'usage: grove wire [--check]\n' >&2; return 2 ;;
	esac
	printf '\n  Deriving this project'\''s worktree plumbing from .grove.conf\n\n'
	grove_write_excludes
	printf '  refreshed the managed ignore block in %s\n' "$(git -C "$MAIN_ROOT" rev-parse --git-path info/exclude 2>/dev/null)"
	if [ "$STACK" = "ddev" ]; then
		grove_wire_files
		printf '\n  Then, once: ddev restart   (new hostnames only reach the router after one)\n'
	else
		printf '  stack is "%s" — no vhost, no hostnames and no sync list to derive.\n' "$STACK"
	fi

	printf '\n  Wire the hooks into .claude/settings.json:\n\n'
	cat <<'EOF'
      "WorktreeCreate": [{ "hooks": [
        { "type": "command", "command": "grove hook create", "timeout": 300 } ]}],
      "WorktreeRemove": [{ "hooks": [
        { "type": "command", "command": "grove hook remove", "timeout": 120 } ]}],
      "SessionStart":   [{ "hooks": [
        { "type": "command", "command": "grove hook context" } ]}],
      "PostToolUse":    [
        { "matcher": "EnterWorktree", "hooks": [
          { "type": "command", "command": "grove hook context" } ]},
        { "matcher": "Edit|Write", "hooks": [
          { "type": "command", "command": "grove hook on-edit", "timeout": 300 } ]}
      ]
EOF
	printf '\n  That last timeout is a HARD KILL, and it has to outlast the slowest GROVE_POST_CREATE\n'
	printf '  command — a Magento di:compile outruns 300s comfortably. A build cut off by it shows up\n'
	printf '  as "BUILD CUT OFF" in grove list; finishing it is `grove provision <name>` in a terminal,\n'
	printf '  where nothing times out.\n\n'
}
