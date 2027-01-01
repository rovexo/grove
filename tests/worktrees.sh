#!/usr/bin/env bash
#
# The worktree half: seeding through a file, the hooks, several submodules, the note, merge and merge-abort.
# No root, no DNS, no proxy, no container stack: `ddev` is a stub that keeps its databases as files.

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
G="$HERE/bin/grove"
S="$(mktemp -d)"; S="$(cd "$S" && pwd -P)"
trap 'rm -rf "$S"' EXIT
export CLAUDE_CONFIG_DIR="$S/claude"
unset CLAUDE_PROJECT_DIR

pass=0; fail=0
is() { if [ "$2" = "$3" ]; then pass=$((pass+1)); printf '  PASS %s\n' "$1"; else fail=$((fail+1)); printf '  FAIL %s\n       expected: %s\n       got:      %s\n' "$1" "$2" "$3"; fi; }
has() { case "$3" in *"$2"*) is "$1" y y ;; *) is "$1" "contains: $2" "$3" ;; esac; }
hasnt() { case "$3" in *"$2"*) is "$1" "without: $2" "$3" ;; *) is "$1" y y ;; esac; }
there() { [ -e "$1" ] && echo yes || echo no; }

mkdir -p "$S/bin" "$S/db" "$S/claude/projects"
cat >"$S/bin/ddev" <<EOF
#!/bin/bash
S="$S"
EOF
cat >>"$S/bin/ddev" <<'EOF'
echo "$*" >>"$S/ddev.log"
[ -e "$S/hangs" ] && { sleep 60 & wait; }
case "$1" in
describe) echo '{"raw":{"status":"running"}}' ;;
export-db)
	[ -e "$S/dump-fails" ] && exit 1
	[ -e "$S/dump-empty" ] && exit 0
	echo "INSERT a VALUES ('https://shop.ddev.site/x','https://dev-shop.grove.test/x');"
	[ -e "$S/dump-cut" ] && exit 0
	echo '-- Dump completed on 2026-12-31' ;;
mysql)
	db=""; for a in "$@"; do case "$a" in mysql|-*) ;; *) db="$a" ;; esac; done
	if [ -n "$db" ]; then cat >"$S/db/$db"
	else sql="$(cat)"; echo "$sql" >>"$S/sql.log"; case "$sql" in *schemata*) n="$(echo "$sql" | sed "s/.*='\(.*\)'.*/\1/")"; [ -e "$S/db-silent" ] || { [ -e "$S/db/$n" ] && echo 1 || echo 0; } ;; *"CREATE DATABASE"*) ;; *DROP*) rm -f "$S/db/$(echo "$sql" | awk '{print $5}' | tr -d '`;')" ;; esac; fi ;;
esac
exit 0
EOF
chmod +x "$S/bin/ddev"
export PATH="$S/bin:$PATH"

c() { git -C "$1" -c user.name=t -c user.email=t@example.test -c protocol.file.allow=always "${@:2}"; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.test
g() { local p="$1"; shift; GROVE_PROJECT_ROOT="$S/$p" "$G" "$@" 2>&1; }
hook() { local dir="$1"; shift; (cd "$dir" && "$G" hook "$@") 2>/dev/null; }

git init -q -b master "$S/one"; echo 1 >"$S/one/f"; c "$S/one" add -A; c "$S/one" commit -q -m one
git init -q -b master "$S/two"; echo 1 >"$S/two/f"; c "$S/two" add -A; c "$S/two" commit -q -m two
mkdir -p "$S/shop/.ddev" "$S/shop/docroot" "$S/shop/docs" "$S/shop/tools"
cat >"$S/shop/.grove.conf" <<'EOF'
GROVE_PROJECT="shop"
GROVE_ZONE="grove.test"
GROVE_PUBLIC_PREFIX="dev-"
GROVE_PUBLIC_MAIN=1
GROVE_SLOTS=3
GROVE_PLATFORM="joomla"
GROVE_APP_ROOT="docroot"
GROVE_SUBMODULES=("comp" "app/code/two")
GROVE_PRIMARY_NAME="local"
GROVE_NOTE_FILE="docs/note.md"
GROVE_SITE_REMOVE="tools/release.sh now"
EOF
printf '<?php\n\tpublic $db = %sdb%s;\n' "'" "'" >"$S/shop/docroot/configuration.php"
printf '/docroot/configuration.php\n/gitignored/\n' >"$S/shop/.gitignore"
printf 'Run the tests with BASE_URL={url} on {db} in {dir}; shared: {main_url}\n' >"$S/shop/docs/note.md"
printf '#!/bin/sh\necho "$* folder=$([ -d .claude/worktrees/$2 ] && echo there)" >>"%s/release.log"\n[ ! -e "%s/release-fails" ]\n' "$S" "$S" >"$S/shop/tools/release.sh"; chmod +x "$S/shop/tools/release.sh"
git init -q -b main "$S/shop"
c "$S/shop" submodule add -q "$S/one" comp 2>/dev/null; c "$S/shop" submodule add -q "$S/two" app/code/two 2>/dev/null
c "$S/shop" add -A; c "$S/shop" commit -q -m start
WT="$S/shop/.claude/worktrees"
make() { printf '{"name":"%s","cwd":"%s","session_id":"%s"}' "$1" "$S/shop" "${2:-}" | hook "$S/shop" create; }

echo "1. several submodules, the note, the local name"
mkdir -p "$WT/.alloc.lock"; touch -t "$(date -v-9M +%Y%m%d%H%M)" "$WT/.alloc.lock"; t="$(date +%s)"
p="$(make first 11112222-aaaa)"
is "a lock left behind does not hold it up" yes "$([ $(($(date +%s) - t)) -lt 45 ] && [ ! -e "$WT/.alloc.lock" ] && echo yes || echo no)"
is "the hook answers with the path" "$WT/wt1" "$p"
is "the first submodule has its own branch" worktree-first "$(git -C "$p/comp" symbolic-ref --short HEAD)"
is "…and the second" worktree-first "$(git -C "$p/app/code/two" symbolic-ref --short HEAD)"
n="$(cat "$p/WORKTREE-SITE.md")"
has "the local address is the site" '| Site | https://shop-wt1.ddev.site |' "$n"
has "…and the public one is named second" 'https://dev-shop-wt1.grove.test (from anywhere' "$n"
has "the note names both submodules" '(`comp`, `app/code/two`)' "$n"
has "…and the session" 'claude --resume 11112222-aaaa' "$n"
has "the project's own lines are in it" 'BASE_URL=https://shop-wt1.ddev.site on wt1 in /var/www/html/.claude/worktrees/wt1; shared: https://shop.ddev.site' "$n"
has "list shows who has it" "11112222" "$(g shop list)"
has "…and the local address" "https://shop-wt1.ddev.site" "$(g shop list)"
is "a fresh worktree is clean" "" "$(git -C "$p" status --porcelain)"

echo "2. on-edit finds the worktree"
: >"$S/ddev.log"
is "an edit in the main checkout does nothing" "" "$(hook "$S/shop" on-edit </dev/null)$(cat "$S/ddev.log")"
CLAUDE_PROJECT_DIR="$S/shop" hook "$p/docs" on-edit </dev/null >/dev/null
is "a session moved into one: by its working directory" yes "$(there "$S/db/wt1")"
is "…and the marker goes" no "$(there "$p/.grove-provision-pending")"
p2="$(make second)"
CLAUDE_PROJECT_DIR="$p2" hook "$S/shop" on-edit </dev/null >/dev/null
is "a session started in one: by its project folder" yes "$(there "$S/db/wt2")"
rm "$S/db/wt2"; touch "$p2/.cbx-provision-pending"
has "an older script's marker counts as not built" "not built yet" "$(g shop list | grep '^wt2')"
hook "$p2" on-edit </dev/null >/dev/null
is "…is built" yes "$(there "$S/db/wt2")"
is "…and cleared" no "$(there "$p2/.cbx-provision-pending")"

echo theirs >"$S/db/wt2"; touch "$p2/.cbx-provision-pending"; : >"$S/ddev.log"
has "an old marker beside a database: it is built" "site ready" "$(g shop list | grep '^wt2')"
hook "$p2" on-edit </dev/null >/dev/null; is "…and an edit does not seed over it" theirs "$(cat "$S/db/wt2")"
touch "$p2/.cbx-provision-pending" "$S/db-silent"
hook "$p2" on-edit </dev/null >/dev/null; is "…nor when the server does not say" theirs "$(cat "$S/db/wt2")"; rm "$S/db-silent"
rm "$p2/.cbx-provision-pending"; touch "$p2/.grove-provision-pending"; rm "$S/db/wt2"
CLAUDE_PROJECT_DIR="$p2" hook "$S" on-edit </dev/null >/dev/null; is "from outside any project, the session's own counts" yes "$(there "$S/db/wt2")"
is "with no project at all it is silent" "0" "$(cd "$S" && "$G" hook on-edit </dev/null 2>&1; echo $?)"

echo "3. seeding"
has "the local name is the slot's" "https://shop-wt1.ddev.site/x" "$(cat "$S/db/wt1")"
has "…and the public one" "https://dev-shop-wt1.grove.test/x" "$(cat "$S/db/wt1")"
hasnt "import-db is never used" import-db "$(cat "$S/ddev.log")"
has "the database is made and granted first" 'CREATE DATABASE `wt1`; GRANT ALL ON `wt1`.*' "$(cat "$S/sql.log")"
is "no dump is left behind" "" "$(ls "${TMPDIR:-/tmp}" | grep 'grove-seed-wt[12]\.')"
for how in fails empty cut; do
	echo old >"$S/db/wt1"; : >"$S/sql.log"; touch "$S/dump-$how"
	g shop sync-db wt1 >/dev/null; is "a dump that $how: sync-db fails" 1 $?
	is "…and the worktree's database is untouched" "old" "$(cat "$S/db/wt1")$(cat "$S/sql.log")"
	rm "$S/dump-$how"
done
g shop sync-db wt1 >/dev/null; is "a whole one replaces it" 0 $?
has "…" "Dump completed" "$(cat "$S/db/wt1")"

echo "4. idle time and older markers"
mkdir -p "$S/claude/projects/-some-other-folder"; touch -t "$(date -v-5H +%Y%m%d%H%M)" "$S/claude/projects/-some-other-folder/11112222-aaaa.jsonl"
has "the transcript is found in any project folder" "5h" "$(g shop list | grep '^wt1')"
rm "$p2/.grove-meta"
printf 'session_id=99998888-bbbb\nsession_name=x\nbranch=b\nslot=wt2\ncreated=2026-12-30 10:00\n' >"$p2/.cbx-session"
touch -t "$(date -v-7H +%Y%m%d%H%M)" "$S/claude/projects/-some-other-folder/99998888-bbbb.jsonl"
has "a worktree of the older scripts: its session" 99998888 "$(g shop list | grep '^wt2')"
has "…its idle time" "7h" "$(g shop list | grep '^wt2')"
has "…its age" "2026-12-30 10:00" "$(g shop info wt2)"
hasnt "…and its files are not work" "uncommitted" "$(g shop list | grep '^wt2')"
rm "$p2/.cbx-session"; touch -t 202612290222 "$p2/.git"
has "a worktree without any note: when git added it" "2026-12-29 02:22" "$(g shop info wt2)"

echo "4b. a stack that does not answer, and help"
touch "$S/hangs"; t=$SECONDS; out="$(GROVE_STACK_TIMEOUT=2 g shop list)"; rc=$?
is "list comes back when ddev hangs" "0 yes" "$rc $([ $((SECONDS - t)) -lt 20 ] && echo yes || echo no)"
has "…and says why" "no answer in 2 seconds" "$out"
has "…with the worktrees" "wt2" "$out"
has "info as well" "no answer in 2 seconds" "$(GROVE_STACK_TIMEOUT=2 g shop info wt1)"; rm "$S/hangs"
hasnt "a stack that answers is not complained about" "no answer" "$(g shop list)"
for cmd in merge remove create info; do has "$cmd --help is help" "Worktrees" "$(g shop $cmd --help)"; done
is "…and makes no worktree" "" "$(git -C "$S/shop" branch --list '*help*')"

echo "5. removing"
echo x >"$p/app/code/two/new"; out="$(g shop remove wt1)"; is "work in the second submodule keeps it" 1 $?
has "…and is named" "app/code/two/new" "$out"
printf '{"worktree_path":"%s"}' "$p" | hook "$S/shop" remove; is "…for the hook too" yes "$(there "$p/.git")"
rm "$p/app/code/two/new"
touch "$S/release-fails"; out="$(g shop remove wt2)"; has "the project's step may refuse, and says so" "did not succeed" "$out"; rm "$S/release-fails"
has "the deleted branches are named" "Deleted branch worktree-second in app/code/two (merged)." "$out"
has "…the project's own too" "Deleted branch worktree-second in the project (merged)." "$out"
is "…the worktree goes" no "$(there "$p2")"
is "…the database too" no "$(there "$S/db/wt2")"
is "the step ran while the folder was there" "now wt2 folder=there" "$(cat "$S/release.log")"
is "both submodules forgot it" "" "$(git -C "$S/shop/comp" worktree list | grep wt2)$(git -C "$S/shop/app/code/two" worktree list | grep wt2)"
is "…and their empty branches" "" "$(git -C "$S/shop/comp" branch --list worktree-second)$(git -C "$S/shop/app/code/two" branch --list worktree-second)"

echo "6. merge and merge-abort"
echo a >"$p/comp/a"; c "$p/comp" add -A; c "$p/comp" commit -q -m a
echo b >"$p/app/code/two/b"; c "$p/app/code/two" add -A; c "$p/app/code/two" commit -q -m b
before="$(git -C "$S/shop/comp" rev-parse HEAD)"; two="$(git -C "$S/shop/app/code/two" symbolic-ref --short HEAD 2>/dev/null || echo master)"
git -C "$S/shop/app/code/two" checkout -q --detach; out="$(g shop merge wt1 --keep)"; is "a submodule on no branch stops it" 1 $?
has "…and is named" "$S/shop/app/code/two" "$out"
hasnt "…only that one" "$S/shop/comp" "$out"
is "…before anything is merged" "$before" "$(git -C "$S/shop/comp" rev-parse HEAD)"
git -C "$S/shop/app/code/two" checkout -q "$two"
git -C "$S/shop" checkout -q --detach; g shop merge wt1 --keep >/dev/null; is "the project on no branch as well" 1 $?; git -C "$S/shop" checkout -q main
g shop merge wt1 --keep >/dev/null; is "both submodules land" 0 $?
is "…the files" "a b" "$(cat "$S/shop/comp/a") $(cat "$S/shop/app/code/two/b")"
is "…and the pointers" "" "$(git -C "$S/shop" status --porcelain)"
is "--keep keeps the worktree" yes "$(there "$p/.git")"
is "nothing to abort" "No merge in progress — nothing to abort." "$(g shop merge-abort)"
# Both pointers have moved on both sides: only pointers unmerged, so grove settles it
c "$p" commit -qam "pointers"
for d in comp app/code/two; do echo m >"$S/shop/$d/m"; c "$S/shop/$d" add -A; c "$S/shop/$d" commit -q -m m; done; c "$S/shop" commit -qam "main moves"
for d in comp app/code/two; do echo w >"$p/$d/w"; c "$p/$d" add -A; c "$p/$d" commit -q -m w; done; c "$p" commit -qam "worktree moves"
g shop merge wt1 --keep >"$S/out"; is "pointer conflicts in both are settled" 0 $?
is "…with everything in" "m w m w" "$(cd "$S/shop" && cat comp/m comp/w app/code/two/m app/code/two/w | tr '\n' ' ' | sed 's/ $//')"
is "…and nothing left over" "" "$(git -C "$S/shop" status --porcelain)"
echo ours >"$S/shop/app/code/two/f"; c "$S/shop/app/code/two" commit -qam ours; c "$S/shop" commit -qam ours
echo theirs >"$p/app/code/two/f"; c "$p/app/code/two" commit -qam theirs
has "a real conflict stops" "merge-abort" "$(g shop merge wt1 --keep)"
is "…with the merge open" 0 "$(git -C "$S/shop/app/code/two" rev-parse -q --verify MERGE_HEAD >/dev/null; echo $?)"
has "merge-abort drops it" "Aborted" "$(g shop merge-abort)"
is "…completely" "" "$(git -C "$S/shop" status --porcelain)$(git -C "$S/shop/app/code/two" status --porcelain)"
echo ours >"$S/shop/.gitignore.x"; c "$S/shop" add -A; c "$S/shop" commit -qm x; echo theirs >"$p/.gitignore.x"; c "$p" add .gitignore.x; c "$p" commit -qm x
c "$p/app/code/two" reset -q --hard HEAD~1; c "$p" add -A
c "$p" diff --cached --quiet || c "$p" commit -qm pointer
g shop merge wt1 --keep >/dev/null; is "a conflict in the project itself stops as well" 1 $?
has "…and is aborted" "Aborted" "$(g shop merge-abort)"
is "…completely" "" "$(git -C "$S/shop" status --porcelain)"

echo "7. one submodule in the old way"
mkdir -p "$S/old"; printf 'GROVE_PROJECT="old"\nGROVE_SUBMODULE="comp"\nGROVE_SLOTS=1\nGROVE_STACK="none"\n' >"$S/old/.grove.conf"
git init -q -b main "$S/old"; c "$S/old" submodule add -q "$S/one" comp 2>/dev/null; c "$S/old" add -A; c "$S/old" commit -q -m start
g old create thing >/dev/null; is "GROVE_SUBMODULE still works" worktree-thing "$(git -C "$S/old/.claude/worktrees/wt1/comp" symbolic-ref --short HEAD)"
echo x >"$S/old/.claude/worktrees/wt1/comp/x"; c "$S/old/.claude/worktrees/wt1/comp" add -A; c "$S/old/.claude/worktrees/wt1/comp" commit -qm x
has "a branch with unmerged work is kept, and named" "Kept branch worktree-thing in comp (not merged)." "$(g old remove wt1)"
is "…and it is there" "  worktree-thing" "$(git -C "$S/old/comp" branch --list worktree-thing)"
is "…and goes" "0" "$(git -C "$S/old/comp" worktree list | grep -c wt1)"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
