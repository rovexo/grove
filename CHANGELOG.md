# Changelog

## 0.4.2 — 2027-01-01

- **`grove merge` refuses to land on no branch.** When the main checkout, or a submodule in it that would receive
  commits, has a detached HEAD, it names the folder and merges nothing. Before, git made the merge there and pushing the
  main branch left the commits behind.

## 0.4.1 — 2027-01-01

- **`grove remove` names the branches it deleted**, and those it kept because their work is not merged. It did both
  without a word.
- **`list` and `info` come back when Docker hangs.** ddev gets 30 seconds to answer (`GROVE_STACK_TIMEOUT`), then grove
  says so and goes on as if the site were stopped. Before, both waited without end.
- **`grove <command> --help` shows the help** instead of taking `--help` for a worktree's name.
- `info` shows when a worktree was made also for those that grove did not make.

## 0.4.0 — 2026-12-31

For projects that replace their own worktree scripts with grove. `GROVE_SUBMODULE` and every other setting mean what
they meant.

- **Seeding goes through a file** and never through `ddev import-db`: the dump is checked for its last line before the
  worktree's database is touched, the main database is locked only while it is read, and a WordPress project's main
  `wp-config.php` is left alone.
- **The on-edit hook finds the worktree by the working directory**, so a session that was moved into one gets its site
  built too. Before, only a session started there did.
- **`GROVE_SUBMODULES=(…)`**: several submodules, each with its own linked worktree and branch, checked, landed and
  released together.
- **`grove merge-abort`** drops a landing that stopped on a conflict in the main checkout.
- **`GROVE_NOTE_FILE`** adds the project's own lines to every worktree's note; **`GROVE_PRIMARY_NAME="local"`** makes the
  local name the address a session works with.
- **`GROVE_SITE_REMOVE`** may be a command line of its own, for what a project keeps per worktree besides the site.
- **`list` and `info` name the session** that has a worktree. Its transcript is found by its id, wherever Claude Code
  filed it, so the idle time is right for sessions started inside a worktree.
- An allocation lock left by a killed process no longer makes every later create wait a minute.
- Uncommitted work in a submodule shows in `list` and `info`, not only when removing.
- Worktrees made by a project's earlier scripts (`.cbx-session`, `.cbx-provision-pending`) are understood as they are.

## 0.3.1 — 2026-12-31

- **`grove tunnel add|remove <worktree>`** publishes a single freely named worktree (`GROVE_NAMING="free"`) and takes
  it back. A name too long for DNS (63 characters with prefix and project) is refused before anything changes.
- **A name's DNS record goes with it**, on `remove` and on `unpublish`, and only when it leads to this tunnel.
- **Publishing no longer interrupts the other sites**: the new container connects before the old one stops. If it does not
  connect, the old one goes on with its rules.

## 0.3.0 — 2026-12-31

For projects that share a zone and a computer but not a platform. Nothing changes for a project that sets
none of the new values.

- **`GROVE_PUBLISH="tunnel"`** publishes through a Cloudflare Tunnel: one small container per zone, made by
  `grove tunnel setup`. No certificate, no renewal, no forwarded ports, no address to follow, no proxy in macOS, no
  sudo and no pinned port. A name nobody claims answers 404.
- **`GROVE_PUBLIC_PREFIX="dev-"`** makes the names `dev-<project>[-<worktree>].<domain>`, which Cloudflare's free
  certificate covers directly under a company's domain. The tunnel makes one DNS record per name, never a wildcard,
  and never overwrites one.
- **`GROVE_PUBLIC_MAIN=1`** publishes the main site too, as `<project>.<zone>`.
- **`GROVE_UPSTREAM_HOST="local"`** for apps that keep their address in their settings (WordPress, Magento): they
  hear the stack's local name, and get the public one in the header `GROVE_PUBLIC_HOST_HEADER` names.
- **`GROVE_SITE_COMMAND`** hands building, reseeding and removing a worktree's site to the project's own script;
  grove keeps the names, the branches and the landing.
- **`GROVE_WIRE`** says which files `grove wire` owns (`hostnames`, `vhost`, `self-connect`, `sync`), and
  `GROVE_HOSTNAMES_FILE` where the hostnames go.
- **`GROVE_SYNC_IGNORE`** adds to the sync's ignore list, with folders-only entries and exceptions.
- **`grove wire --check`** compares and writes nothing; exit 1 when a file is out of date.
- **`grove status`** warns about a hand-written site block that wins over grove's, and about a main name nobody claims.
- **Profiles `laravel` and `symfony`.**
- **`GROVE_SUBMODULE_BASE="checkout"`** starts a worktree's submodule from the commit the main checkout stands on.
- **An edit to `.claude/settings.json` or `.claude/hooks/` counts as uncommitted work.** `remove` skipped both
  because grove copies them in, and so destroyed changes made there without a word.
- **`GROVE_ACME_EMAIL` is required only by what registers with the certificate authority**, so a project that joins
  an existing zone no longer needs one.

## 0.2.8 — 2026-08-17

A worktree's site is built lazily and takes minutes, so "it has a URL" and "that URL serves
something" are two different facts — and grove could only report the first. Every reader now
distinguishes **not built yet / building / ready / failed**, and the marker files they read from say
which.

- **A failed build reported itself as ready.** The pending marker was cleared whether the build
  succeeded or not, so `list`, `info` and the worktree's own note all said the site was up for one
  that had never come up — and the retry silently stopped working, because the next `Edit`/`Write`
  found no marker and did nothing. The hook's own comment said the marker was kept; the code removed
  it. It now survives, carrying what failed and when.
- **`grove list` says which of the four states each worktree is in**, including `site ready` — an
  uncomplaining row was previously indistinguishable from one whose site state nobody checked. A
  build in flight shows what it is doing and for how long: `building 4m — post-create: bin/magento
  setup:di:compile`.
- **`grove info` adds a `build` line** with the same state plus the remedy, the failure count and the
  path to the build output.
- **The worktree's own note (`WORKTREE-SITE.md` / `CLAUDE.local.md`) states the site's state**, so a
  session that lands in a worktree mid-build is told to wait rather than left to conclude the site is
  broken.
- **A killed build is named as one rather than disappearing.** The on-edit hook's timeout is a hard
  kill and a Magento `di:compile` outruns it comfortably; that left a lock nobody would ever release,
  which every later build would have found held. A lock whose process is gone now reads as
  `BUILD CUT OFF`, is broken by the next build, and is logged loudly — the container-side child it
  spawned outlives the parent and may still be running.
- **One build at a time, whoever asks.** The lock was taken by the on-edit hook alone, leaving
  `grove provision` free to start a second seed against the same database while the hook's was still
  running. It moved into `grove_provision`, where every entry point passes.
- **Failed builds stop being retried on every edit.** With the marker now surviving, the retry is
  real — and for a build that fails reproducibly that is minutes per keystroke. Two automatic
  attempts, then grove says so and names `grove provision <name>`, which is never capped.
- **`grove wire` says the on-edit timeout has to outlast the slowest `GROVE_POST_CREATE` command**,
  which is the thing that makes a build get cut off in the first place.

## 0.2.7 — 2026-08-12

**`grove unpublish` — the inverse of publish, which did not exist.** Tearing two test projects off
`dev.configbox.at` had to be done entirely by hand: edit the shared zone block, remember the registry,
reload, then a launchd teardown whose two steps only work one way round. That is precisely the
sequence a tool should own.

- **`grove unpublish`** removes this project's matcher from the zone's Caddy block and its row from
  `projects.tsv`, then reloads over the admin API. **No root** — it stages and adapts before it
  reloads, the same way publish does, so a config that does not parse never reaches the live proxy.
- **A project can be the zone's DEFAULT upstream** — the trailing `reverse_proxy` with no matcher —
  and removing that one would leave a block with matchers and no default, 404ing every unclaimed name
  out of Caddy itself. grove now promotes another project into the position (`--promote <project>`
  chooses), by **moving** its block rather than generating one: only the block knows that project's
  real scheme, headers and transport. When there is nothing to promote it refuses and says why.
- **The promoted default lands at the END of the zone block.** A matcher-less `reverse_proxy` matches
  every request and is terminal, so above another project's matcher it would swallow that project's
  traffic entirely — the same silent 200-with-the-wrong-site as 0.2.5's matcher bug, arriving from the
  other direction. Verified end to end against a scratch zone with live upstreams, not by reading the
  generated file.
- **The last project takes the zone block with it**, and the site file is removed rather than left as
  an empty stub (an import glob that matches nothing is a warning, not an error).
- **`grove unpublish-zone`** removes the zone's certificate store, ACME account, renewal script and
  timer. It refuses while the proxy still serves the zone — that directory is what the block's `tls`
  line points at, so removing it early breaks Caddy at its next restart and takes every other project
  on the machine with it — and while `projects.tsv` still lists projects, which `--force` overrides
  for a registry that has gone stale on its own.
- **And it needs no root for any of that**, including the root-owned `renew.log` the timer wrote:
  unlinking a file is a write to the **directory** that holds it, not to the file, and that directory
  is yours. (Verified against the real root-owned log on this machine rather than assumed — the belief
  that it needed `sudo` is what the command was first built around.) The only genuinely privileged
  step left in grove's whole lifecycle is the LaunchDaemon plist, because `/Library/LaunchDaemons` is
  root's: run under `sudo` the command does everything, in the order `launchctl bootout` **before**
  removing the plist (the reverse leaves the job loaded until reboot, firing nightly into a `renew.sh`
  that no longer exists); run as yourself it does everything else and names that one step.
- **The removal is checked rather than announced.** An unwritable file is no obstacle to `rm -rf`, but
  a subdirectory owned by root — what a `sudo grove cert` leaves behind — survives it. The command now
  confirms the directory is actually gone, because reporting success over a certificate still on disk
  is worse than reporting the failure.
- **The registry and the proxy config drift apart in practice** (a hand teardown leaves a row with no
  matcher; a registry written by root leaves a matcher with no row). Each is now handled on its own
  rather than one being a precondition for the other.
- **Neither command touches DNS.** The zone's wildcard record is the user's, and one pointing at a
  private LAN address serves nothing.

## 0.2.6 — 2026-08-11

Both found by checking the public hostnames end to end after 0.2.5's matcher fix.

- **`publish` now applies a changed slot count.** It saw its own matcher already present and stopped,
  so raising `GROVE_SLOTS` never reached the proxy: the new slots stayed unclaimed and were answered
  by whichever project owns the zone default — a 200 with another project's site. Its own block is
  now stripped and rewritten, making publish idempotent AND able to apply changes.
- **`status` checks that the published slots match the configured ones**, which a code comment had
  claimed for a release without it being true. It names the gap (`wt4…wt5 would answer with whichever
  project owns the zone default`) rather than leaving it to be discovered.

## 0.2.5 — 2026-08-11

Found by standing up a real Magento 2.4.7 store from scratch — composer install, `setup:install`,
OpenSearch, `vendor/` kept out of the file sync — and putting a second project on an already-served
zone. **Multi-project-per-zone had never actually worked**, and its failure was silent.

- **The proxy matcher matched nothing.** Caddy's `host` matcher supports a wildcard only as an entire
  leading label, so `*-project.zone.tld` parses and then matches no request at all: everything fell
  through to whichever project served the zone by default. The second project on a zone answered
  **200 with the first project's site** — a working-looking setup serving the wrong thing. grove now
  enumerates the concrete slot hostnames, which Caddy matches exactly.
- **And it could not have claimed one anyway**: a mid-label wildcard is not a valid certificate
  subject, so `*-project.zone.tld` as a site address is rejected outright — even with the certificate
  supplied explicitly.
- **Site blocks are per ZONE, not per project.** Caddy permits one definition of a site, so two
  projects each owning a file redefined it and the whole config was rejected with "ambiguous site
  definition". Existing installs are migrated by finding the file that defines the zone and renaming
  it; projects then share that block and add matchers to it.
- **A project could not see the other projects on its machine.** The config reader took the machine
  Caddyfile plus the project's OWN site file — so a second project could not tell the zone was
  already served, and generated a colliding block. It now reads every imported site file.
- **A profile can act on what the platform keeps in its DATABASE**, via a new post-seed hook. Magento
  stores its base URLs there and redirects anything that does not match: a worktree inherited the main
  store's local hostname and answered every public request with a 302 to a name that resolves only on
  the machine. Up and unreachable at once.
- **Magento static assets 404'd.** `pub/static` is an `empty` path, so every asset is generated on
  demand by `static.php` — which wants the resource without the `/static/` prefix or version segment.
  The locations now follow Magento's own nginx sample.

## 0.2.4 — 2026-08-11

Everything here was found by running the `magento2` profile for the first time, against a checkout
carrying a real 79,252-file `vendor/`. The profile had never been loaded before; three of these four
bugs make it useless on Magento specifically, and every one of them is invisible with a single
`container` path.

- **`GROVE_APP_ROOT`.** Magento is not always at the repository root — one project here is the Magento
  checkout, another keeps it under `docroot/`. Every profile path now hangs off that prefix. Without
  it the profile looked for an `app/etc/env.php` that does not exist and copied a `vendor` that does
  not exist. The concept's "they differ only in docroot" was simply wrong.
- **Only the first `container` path was ever copied.** `ddev exec` reads stdin, and the loop feeds its
  list in on stdin — so the exec swallowed the remaining paths and the loop ended after one. Magento
  always has two (`vendor` and `generated`), so this broke exactly the platform the strategy exists
  for, while working perfectly with one path.
- **The sync-ignore splice silently did nothing with more than one path.** `awk -v` cannot carry an
  embedded newline; it aborts with "newline in string". Same shape as above: fine with one path,
  broken with two.
- **A tracked platform config file made every worktree permanently dirty**, so the remove hook would
  never release the slot. Profiles now declare the file they rewrite, and grove never counts its own
  rewrite as the session's work. (All three real projects gitignore it, so this was latent.)
- The magento2 profile also rewrites Redis/cache `id_prefix` per worktree — two Magento sites sharing
  a prefix read each other's cached configuration.

Measured, since the design rested on an unmeasured claim: a host-side CoW clone of 79k files is
**52-60s**, not "instant" — copy-on-write shares the data but still creates 79k inodes. The
container-side copy is **45s** for the same tree. Comparable up front; the difference is that the
container copy adds nothing to the sync's watch set, per worktree, for the worktree's life.

## 0.2.3 — 2026-08-11

**The renewal timer has never renewed anything.** It called `$PROJECT_ROOT/grove cert` — a path from
when grove was a script inside the project. Once it became an installed binary that path stopped
existing, and the failure took the worst possible shape: the timer fires nightly, the command is not
found, and nothing else happens. Both zones on this machine were on course to serve expired
certificates in November with no warning anywhere. Found by checking what the timer actually runs,
after installing one.

- The renewal script now calls the real binary (resolved at write time, preferring the wrapper on
  PATH) and passes `GROVE_PROJECT_ROOT` — without which a LaunchDaemon starting in `/` cannot find a
  `.grove.conf` and so cannot tell which zone it is renewing.
- It refuses loudly rather than silently if that binary is gone.
- `status` verifies the whole chain — plist, script, and the binary the script calls — because a
  timer that exists is not a timer that works.
- Repairing a timer needs no root: the daemon is root's, but the script it runs is yours. It is
  replaced rather than overwritten, since a root-installed script cannot be written through by its
  owner — only unlinked and rewritten — and it is handed back to you afterwards.
- Writing that script is now checked. An earlier version reported success over a failed write.

## 0.2.2 — 2026-08-11

- **`status` now checks WHERE the wildcard points, not just that it resolves.** A home connection's
  WAN address moves; when it does the record keeps resolving perfectly to an address that is no
  longer yours, and every public URL on the zone dies from the outside while this machine still looks
  healthy — valid certificate, Caddy serving, local names fine. A silent, total outage that presents
  as nothing at all. Found by setting up a second zone next to one that had been stale for a while.
- The worktree note warns that a file can be in HEAD before it is on disk: the checkout fills in
  behind a session, and on a synced stack the container's view lags the host's. An edit failing with
  "file does not exist" for something HEAD clearly has is that, not a broken worktree.
- The formula is a plain archive URL again — the repository is public, so no token and no auth header.

## 0.2.1 — 2026-08-10

Found by standing the whole tool up on a second zone (dev.configbox.at) with a real app on it.

- **`sudo grove publish-timer`** — status told you to run this and it was not a command. The renewal
  timer genuinely needs root (a LaunchDaemon), but it is per ZONE and needed once ever, so splitting
  it out lets rootless mode keep its no-sudo story for everything else.
- **The worktree is told its own database and URL.** `DB`, `URL` and `LOCAL_URL` join `.grove-meta`.
  A platform profile rewrites the config file it knows; a plain project has none, and without this it
  serves its own docroot out of the main database — isolation that is not.
- `status` no longer says "run `sudo grove publish`" where rootless mode is active and no sudo is
  needed, and no longer reports rootless mode unavailable because the admin API took longer than two
  seconds to answer on a busy machine.
- The Homebrew formula fetches through the API, since the repository is private and Homebrew does not
  authenticate against plain archive URLs — and current Homebrew has dropped the private-repo
  download strategies that used to cover it.

## 0.2.0 — 2026-08-10

grove absorbs worktree management. The lifecycle that lived in four projects — slot allocation,
per-worktree database and vhost, the create/remove hooks — is now the package's, driven by one
declarative list per project.

- **Every path declares a strategy** — `clone`, `empty`, `link`, `container`, `fresh`, `skip` —
  replacing the two hardcoded lists (things to copy, things to create) every implementation carried.
  Last entry per path wins, so a project overrides one line of a profile with one line.
- **Profiles**: `joomla`, `wordpress`, `magento2`, `plain`. Shell files sourced before the project's
  `.grove.conf`, so overriding is assignment and extending is `+=` — no merge semantics to invent.
- **Derived, not configured**: the sync-ignore list comes from whichever paths say `container`, the
  vhost from the docroot, the hostname list from the slot count. `grove wire` writes them.
- **Hook entry points** — `grove hook create|remove|context|on-edit` — because a session never types
  `grove create`: the tool is fired by Claude Code and has to tell the session where it landed.
- `grove create list info shell provision sync-db merge remove prune-merged wire`.
- The public half no longer requires a zone or an ACME email from a project that only wants
  worktrees. `grove status` now reads the imported site file too, so rootless mode stopped reporting
  a missing site block for a project that was serving fine.
- Paths grove creates are written into the repository's local git excludes, and `merge` refuses to
  carry one across — without both, a `link` path committed by `git add -A` replaces the main
  checkout's real directory with a symlink pointing at itself.
- Container-side copies are purged when a worktree is released and before a slot is reused: the file
  sync cannot delete what it has been told to ignore, so it strands the whole worktree otherwise.

## 0.1.0 — 2026-08-10

First release. Extracted from cbx-joomla, where the design was built and proven in use.

- `grove status` / `cert` / `install`.
- One wildcard certificate per **zone**, shared by every project under it — a second project issues
  nothing and installs no timer, it registers against what is already there.
- **Rootless mode**: site blocks in a directory you own, applied over Caddy's admin API. After a
  one-time two-line edit to the machine's Caddyfile, no operation needs root.
- Falls back to editing the root Caddyfile where that setup has not been done.
- Bootstraps a machine with no Caddy at all, and joins one that already has it by claiming a host
  matcher inside the existing zone block.
- Config is staged and parsed before it replaces anything live.
- Dependency checks with install hints; macOS-only, enforced at load.
