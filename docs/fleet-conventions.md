# Fleet conventions

The technical conventions shared across the `*-mcp` repos. This is the
canonical home: link here from a repo's `CLAUDE.md` rather than copying a
section into it. Repo `CLAUDE.md` files should carry only what is true of that
repo and nowhere else.

Policy (PR titles, merge/label rules, auto-review follow-ups) lives in
`~/.claude/CLAUDE.md`, not here. CI pipeline mechanics live in this repo's
`README.md`.

Two companion documents live in `chrischall/mcp-utils`, and each has its own
job:

- [`skills/mcp-fleet-builder/SKILL.md`](https://github.com/chrischall/mcp-utils/blob/main/skills/mcp-fleet-builder/SKILL.md)
  is the *how to build* procedure for a new fleet MCP or fpx skill. This doc
  holds the *rules*. When the two disagree about a rule, this doc wins; fix
  whichever one is stale.
- [`docs/CENTRALIZATION-2026-12.md`](https://github.com/chrischall/mcp-utils/blob/main/docs/CENTRALIZATION-2026-12.md)
  is the migration brief for the 2026-12 centralization. It says what each new
  mcp-utils API replaces and how a repo adopts it. The workflows half of that
  work is [Shared CI, release and deploy building blocks](#shared-ci-release-and-deploy-building-blocks)
  below.

**Pointing a repo `CLAUDE.md` here.** A repo `CLAUDE.md` that restates the
version-file list, "don't bump versions" or the `server.json` length limit
should replace the block with a link to the matching section:
[Don't hand-bump versions or tags](#dont-hand-bump-versions-or-tags),
[The files that carry the version](#the-files-that-carry-the-version), or
[`server.json` description: 100 characters max](#serverjson-description-100-characters-max).
Keep only what differs in that repo, such as an extra `src/` file that carries
the version marker. `scripts/fleet-conventions.test.sh` keeps these headings
stable, so the links do not break.

Most of what follows was learned the hard way in one repo and is recorded here
so the next repo doesn't relearn it. Attributions name where it was found.

---

## Releasing and publishing

**A green tag does not mean a green publish.** The release job and the publish
job are separate. `ofw-mcp` v2.6.0, v2.6.1 and v2.6.2 were all tagged with
GitHub Releases created while npm sat at 2.5.0 — three publish jobs failed
silently and the releases looked done. **After any release, confirm with
`npm view <pkg> version`.** To recover, re-run the failed `release-please.yml`
from the Actions UI: the npm step is idempotent, MCP Registry publish is
idempotent in practice, and `gh release upload --clobber` overwrites.

**A stray `(` in a PR body can silently cost you the release.**
release-please parses the merged commit with `@conventional-commits/parser`, a
strict PEG grammar, and it parses the **body**, not just the subject. One
unclosed `(` before a newline makes the parse throw — and release-please
**catches the throw and skips the commit**. There is no warning anywhere: the
merge is green, `git log` shows the commit in range, and the publish job is
correctly skipped because no release was ever created. The only trace is
`--debug` output:

```
commit could not be parsed: 0a6722d fix(manifest): …
error message: Error: unexpected token '\n' at 30:72, valid tokens [)]
```

`ofw-mcp`#284 lost two days to this, and the assumption that the next release
would sweep the commit up was wrong — the failure is a property of the commit,
so it recurs on every run forever. A scan of every clone since 2026-06-01 found
**21 such commits across 13 repos**, ten of them `feat`/`fix`, every one
missing from its changelog with nothing anywhere reporting it.

**The trap is that the text usually parses exactly as you typed it.** GitHub
hard-wraps the body at 72 columns when it builds the squash commit. A `grep
"registerTool('ofw_"` sitting mid-way through one long line is fine — the
grammar never meets a newline while it waits for `)` — and breaks only once the
wrap puts that `(` at the end of a line. Reproduce it with
`fold -s -w 72`; `ofw-mcp`#283's body parses as written and throws at line 30
folded, which is the line release-please named.

The auto-review pipeline now blocks this before the merge (the
`Check the squash message release-please will read` step, pinned by
`scripts/relmsg.test.sh`): it rebuilds the message from the repo's own squash
settings, parses it as written *and* wrapped, and fails the review — de-arming
the PR — when a commit release-please would have shipped will not parse. Hidden
types (`chore`/`ci`/`test`/`build`) only warn, since dropping one costs nothing.
Fix the body and comment `/auto-review`; no push is needed.

**Which text becomes the commit is a per-repo SETTING, not a convention.** The
fleet standard is `PR_TITLE`/`BLANK`: the PR title alone is the squash commit,
so the title is the release decision. A new GitHub repo starts on
`COMMIT_OR_PR_TITLE`/`COMMIT_MESSAGES`, where a single-commit PR takes its COMMIT
subject instead, which is how `encore-ios`#39 shipped a major bump from a
`refactor!:` commit under a `fix(android):` PR title.
`scripts/update-ruleset.sh <repo> --execute` sets the standard. Check with:

```
gh api repos/<owner>/<repo> --jq '{t: .squash_merge_commit_title, m: .squash_merge_commit_message}'
```

**A repo may ship several skills; they all publish.** `mcp-publish`
auto-discovers three layouts, in strict order: a root `SKILL.md`, else every
`skills/*/SKILL.md`, else every `packages/*/SKILL.md` (a workspace monorepo's
per-package skills). It packages each as its own `<slug>-<version>.skill` and
publishes each to ClawHub under its own slug. A single skill keeps the
repo-level name, so those artifacts are unchanged.

A skill under `skills/<name>/` ships its whole directory. One in a package
directory (any with a `package.json`) ships `SKILL.md` plus `references/`,
`scripts/` and `assets/`, not the package around it. A root `SKILL.md` ships alone.

The order is what keeps it safe to extend: a later layout is consulted only
when every earlier one finds nothing, so adding one can never move a slug a
repo already publishes under — and moving a slug orphans a live ClawHub
listing (see **Unpinning moves the slug** below). It follows that a repo which
resolves ANY skill today is unaffected by a new layout; only repos publishing
nothing can change. `packages/*/` was added for exactly that case: gogcli-mcp
shipped nine per-package skills and published one, because the layout matched
no glob and the count silently came out right for the wrong reason.

Both directory globs are single-level, so `packages/*/SKILL.md` cannot reach
`packages/<pkg>/node_modules/<dep>/SKILL.md`. Publishing a dependency's skill
under our slug would be worse than publishing none.

`scripts/skill-resolve.test.sh` pins all of the above, including the six cases
that assert the pre-existing layouts still resolve exactly as they did.

`skill-path` is now only for deliberately publishing ONE skill out of several —
it is no longer required to avoid a failure. The repos that pinned it under the
old rule were unpinned in August 2026 and now ship their fpx/api companions
alongside the primary skill (`ofw-fpx`, `resy-fpx`, `honeybook-fpx`, `zola-api`,
`tock-fpx`), and `fleet.json` carries no `skill_path` at all.

**Unpinning moves the slug**, which is the part to get right before doing it
again. A pin publishes under the repo-level name; without one, each skill takes
its DIRECTORY name. So `ofw-mcp` became `ofw` and the old ClawHub listing was
orphaned at its last version — safe there only because every listing read 0
installs. `tock-mcp`'s directory is `skills/tock-mcp/`, identical to the repo
name, so it added `tock-fpx` without moving anything.

A pin on a repo shipping exactly one skill is an exact no-op — the
single-candidate branch keeps the repo-level slug either way — but not a
harmless one: it silently withholds the second skill the day one is added.
Nine such pins were removed for that reason.

That hard failure was expensive: it exited before the npm publish, so a repo
that grew a second skill kept tagging releases that shipped nothing. zola-mcp
tagged 1.6.0, 1.6.1 and 1.6.2 while npm stayed at 1.5.0.

**`--provenance` requires a public source repo.** It 422s on a private one.
Trusted publishing itself does not need one: `mcp-publish` reads the repo's
visibility and publishes a private repo without provenance (`duckdojo-mcp`
0.1.0, 2027-01-02, over OIDC with no npm token).

**Create the npm package during setup, so that 0.1.0 is the first automated
publish.** A trusted publisher can only be added to a package that exists. The
owner runs this once, in a terminal, and approves the 2FA prompts:

```bash
scripts/new-repo.sh <owner/repo> --npm
```

It stages and approves `0.0.0`, adds the trusted publisher for
`release-please.yml`, and sets `mfa=publish` so tokens are refused. `0.0.0`
holds only a `package.json` and a README, never the checkout: a published
version cannot be taken back, and the code is not finished yet. No release is
published by hand.

**A new trusted publisher expires after 2 days** unless something is published
through it ([npm docs](https://docs.npmjs.com/trusted-publishers)). If 0.1.0 is
not out by then, run `--npm` again just before arming the release; it replaces
the old one and leaves the package alone. Once GitHub Actions has published, it
does not expire and `--npm` changes nothing.

npm also adds a public `0.0.0-stage` version of its own when a package is first
staged. It is expected, and `latest` never points at it once 0.1.0 is out.

**On an `ENEEDAUTH` publish failure, do not strip `_authToken` from `.npmrc`.**
That removes the registry entry npm needs to even attempt Trusted Publisher.
Strip only `always-auth` (deprecated in npm 11) and leave
`_authToken=${NODE_AUTH_TOKEN}` intact with `NODE_AUTH_TOKEN` unset, so the
placeholder is empty and npm takes the OIDC path. The real culprits are a
workflow-filename mismatch with the Trusted Publisher config on npmjs.com, a
missing `id-token: write` permission, or TP trust never having been configured.
(`fetchproxy` — an earlier version of its own doc described stripping it as the
fix; that was the bug.)

**`.claude-plugin/marketplace.json` is regenerated downstream.** The
`mcp-marketplace` catalog is produced by its `scripts/regen.py` reading each
repo's own file — a version bump here doesn't reach the marketplace until that
regen runs. Plugin `name`s must be unique across the whole catalog.

### `server.json` description: 100 characters max

The MCP Registry caps `server.json`'s `description` at 100 characters. Over
that, `mcp-publisher publish` fails with HTTP 422 (`validation failed: expected
length <= 100, location: body.description`). By then `mcp-publish` has already
published to npm, and the failure skips the steps after it: the ClawHub skill
publish and the `.mcpb`/`.skill` upload to the GitHub Release. The other description fields (`manifest.json`,
`.claude-plugin/plugin.json`, `.claude-plugin/marketplace.json`) have no
published length constraint, so they can carry the longer text. Check before
committing a description change:

```sh
jq -r '.description | length' server.json
```

### First-party dependency bumps

A bump of a package published from a chrischall-owned repo
(`@chrischall/mcp-utils`, `@chrischall/realty-core`, `@fetchproxy/*`, …) is
not a chore **when it is a runtime dependency**: it delivers a real fix or
feature through the consumer, so it is `fix(deps):` (or `feat(deps):`) and is
labelled `bug`/`enhancement`, which files it under Bug Fixes/Features in the
release notes rather than under Dependencies.

**A first-party package that is only a `devDependency` is the exception:** it
ships nothing, so it is `chore(deps-dev):`. A `fix(deps)` there cuts a release
whose artifact is byte-identical to the last one — `realty-core` 0.6.1–0.6.3
were three such no-op releases.

Dependabot already implements this split: the templates set
`commit-message.prefix: "fix"` with `prefix-development: "chore"` and
`include: "scope"`, so a runtime bump arrives as `fix(deps)` and a dev bump as
`chore(deps-dev)` without anyone choosing. The rule matters for bumps made by
hand, and for relabelling a dependabot PR: label a runtime first-party bump
`bug`/`enhancement`, and leave a dev-only one alone.

## Dependabot

**Find a dependency's name from its BRANCH, never from intuition.** An `ignore`
rule naming a dependency that does not exist is valid config that silently
never fires, and dependabot's names do not follow one convention:

    dependabot/gradle/gradle-wrapper-9.7.1            -> `gradle-wrapper`, not `gradle`
    dependabot/gradle/org.springframework.boot-4.2.0  -> bare plugin id, no `:artifact`
    dependabot/npm_and_yarn/vitest/coverage-v8-5.0.0  -> `@vitest/coverage-v8`

A `gradle` rule was written for encore and matched nothing; it was only caught
because two sibling rules in the same fragment DID fire, so one PR survived. A
fragment where every rule was wrong would have looked exactly like one that
worked. An auto-review nit separately argued the bare `org.springframework.boot`
form was invalid Gradle syntax — it is correct, and the branch name proved it.

**Groups are scored by specificity, not listed order.** `PatternSpecificityCalculator`
gives a dependency to the HIGHEST-scoring matching group:

    exact `pattern == name`          1000
    group with NO `patterns` key      500
    pattern with no wildcard          500
    wildcard  100 - 10*wildcards + max(len-5, 0)

So `"@vitest/*"` scores 94 and loses `@vitest/coverage-v8` to a pattern-less
`dev-dependencies` group scoring 500. On a major that group cannot take it
either (minor/patch only), so it escapes into its own PR — and since vitest and
its coverage provider peer-depend at an exact version, neither half installs.
That deadlocked 19 repos on 2026-09-07. Listing the exact name scores 1000 and
pins it. **Wildcards are for reach, exact names are for guarantees.**

**Check whether a "blocked" upgrade is actually scheduled work.** encore's AGP 9
hold was written as "AGP 9 is incompatible with Kotlin Multiplatform", which is
true and led to the wrong conclusion — that the ceiling waits on upstream.
JetBrains ships a
[documented migration](https://kotlinlang.org/docs/multiplatform/multiplatform-project-agp-9-migration.html):
swap `com.android.library` for `com.android.kotlin.multiplatform.library` in the
KMP module and replace its `android {}` block with `kotlin.androidLibrary {}`.
The error message names the incompatibility, not the remedy, so a hold written
straight from CI output will understate what is possible. Record the migration
in the hold, or it reads as indefinite.

**A peer-locked pair must travel together, and a hold is the honest answer when
it cannot.** Where an upstream constraint makes a bump impossible rather than
merely undone, record it as a `dependabot_ignore` fragment with the reasoning,
not as a PR left red. A weekly unmergeable PR trains people to ignore red.
Live examples: `@cloudflare/vitest-plugin` peers on `vitest@^4.1.0 || ^5.0.0`, so
mcp-host holds vitest below 6 (`vitest-major`); SKIE 0.10.15 supports Kotlin only
up to 2.4.20, so encore holds Kotlin below 2.4.21 (`kotlin-skie`; mcp-host-app,
which fleet.json does not template, carries the same hold by hand).

The AGP 9 / Kotlin Multiplatform case used to sit in that list and did not
belong there, which is the trap the paragraph above describes. It was never an
upstream constraint — a documented migration existed the whole time. It was
carried out (encore#168), the fragment was deleted (#264), and the three bumps
it transitively barred — Gradle >= 9.6, Compose 1.12, `androidx.core` >= 1.19 —
all flow again. A hold that reads as permanent deserves a second look before it
earns a place here.

**Pushing a fix onto a dependabot PR loses the release.** A squash merge takes
the PR TITLE, and dependabot titles are `build(deps-dev):` — a hidden type. A
`fix(deps):` commit inside such a PR lands on main and release-please cuts
nothing, so the fix never publishes. Retitle the PR, or force a release
afterwards with an empty `fix` commit. This stranded a widened peer range that
four other repos were waiting on.

**`pull_request` CI builds the MERGE commit, not the branch head.** A dependabot
PR left open while siblings merge goes stale against the base, and the error
names a package unrelated to its own diff — `Missing: tinyexec@1.3.0` on a PR
that never touched vitest, because main had moved to vitest 5 while the branch's
lock still had 4. `npm ci` on the head passes; only the merge fails. Rebase.

**`npm install --package-lock-only` will not upgrade a dependency that still
satisfies its range.** After publishing a fix upstream, a consumer's lock keeps
the old version until `npm update <pkg>` is run explicitly. Publishing does not
reach a lockfile on its own.


## Versioning

### Don't hand-bump versions or tags

release-please owns every version. Never edit a version field by hand, never
create a tag, and never cut a release by any route other than merging the
release PR that release-please opens. A hand bump either collides with the
next release PR or leaves one of the files below behind; a hand tag gives
release-please a release it did not make, and the publish job never runs for
it. The text that becomes the squash commit decides the bump (see "Which text
becomes the commit" above): only `feat`, `fix` and `!`/`BREAKING CHANGE` cut
a release. When a release is needed, land a `fix:`/`feat:` change (an empty
`fix:` commit works) and let release-please propose it.

### The files that carry the version

Every fleet MCP carries the same version in these places, and all of them must
match `package.json`:

- `package.json` `version`: release-please's own file. `package-lock.json`
  follows it on the release PR.
- `.release-please-manifest.json` `["."]`: release-please's record of the last
  release. Never edit it except to seed a new repo at `0.0.0`.
- `manifest.json` `$.version` (the `.mcpb`)
- `server.json` `$.version` (the MCP Registry)
- `server.json` `$.packages[*].version`
- `.claude-plugin/plugin.json` `$.version`
- `.claude-plugin/marketplace.json` `$.plugins[*].version`
- `.claude-plugin/marketplace.json` `$.metadata.version`
- `src/version.ts`: `export const VERSION = '…'; // x-release-please-version`,
  the server's self-reported version.

The JSON entries are exactly the `extra-files` that
`templates/release-please-config.json` renders for `release_config: mcp`.
`scripts/rollout.sh` appends the repo's plain files that carry the marker from
`fleet.json`'s `version_files` (comma-separated, usually just
`src/version.ts`; a few older repos still name `src/index.ts`). A repo with a
version somewhere else, such as a second marker line in `src/`, names only that
extra in its own `CLAUDE.md`. `ioffice-mcp` once found
`.claude-plugin/marketplace.json` `plugins[].source.version` lagging a full
minor version because nothing registered it; a repo that sets that field has to
register it too.

**Register every one in `release-please-config.json`'s `extra-files`, and tag a
non-JSON line with `// x-release-please-version`.** An unregistered file
drifts silently, because release-please trusts its own bump logic.

**Keep the version in one `src/version.ts`** and import it everywhere it is
needed. That gives one marker line and one `extra-files` entry. A repo that
scatters the constant (`index.ts` plus a `SERVER_VERSION` in `auth.ts`)
ends up keeping a "version appears in SEVEN places" list in its `CLAUDE.md`,
and those lists have been miscounted more than once. The list above replaces
them.

**Keep the marker string off every other line.** `versionSyncTest` reads every
line containing `x-release-please-version`. Prose that quotes the marker
belongs nowhere near a version literal.

### The version drift guard

`versionSyncTest` from `@chrischall/mcp-utils/test` fails CI when a line
carrying the `x-release-please-version` marker in `src/` disagrees with
`package.json`. Most of the fleet runs it as `tests/version-sync.test.ts`: 69
MCP repos on 2026-12-05, counted with `grep -rl versionSyncTest
--exclude-dir=node_modules */tests` across the clones. A repo without it is
running unguarded; adopt it rather than hand-rolling a walker (etix,
getyourguide, ofw, redfin, workday and workvivo each carried a 55-line copy,
and redfin's already behaved differently).

`versionSyncTest` covers only the `src/` markers. `checkReleaseFiles` from the
same `/test` entry point, new in the mcp-utils release after 3.12.0, covers
the JSON files: each one equals `package.json`, each is registered in
`extra-files`, `.release-please-manifest.json` agrees, and an
`initial-version`, when set, is `0.1.0`. Pass `versionFiles: ['src/version.ts']`
to also require the `src/` file's registration.

## Bundling and the `.mcpb`

**The `.mcpb` ships no `node_modules`.** Everything follows from that.

**Externalized ⇒ the import must be lazy.** If a dependency is in the bundle
script's `--external` list, import it with `await import()`, never at the top
level, or the bundled server crashes at load. If it's bundled in, an eager
static import is fine. Both halves of this rule are live in the fleet and read
as contradictory out of context: `artsonia` externalizes
`@chrischall/mcp-utils/fetchproxy` and requires lazy; `booli` bundles
`@fetchproxy/server` and uses eager imports. The invariant is *externalized ⇒
lazy*, not one or the other.

**Watch for deps that read data files relative to `__dirname`.** They work in
dev and break once bundled. `musescore-mcp` imports PDFKit's *standalone* build
(`pdfkit/js/pdfkit.standalone.js`), which embeds font data in a virtual FS; the
bare `pdfkit` entry reads `.afm` files from disk on construction and crashes in
any environment without an adjacent `node_modules`.

**What goes in the `.mcpb` is an allowlist — don't keep a `.mcpbignore`.**
With no `.mcpbignore`, `mcp-publish` stages `manifest.json`, `package.json`,
the manifest's `server.entry_point`, `LICENSE`, and the icon/icons/screenshots
the manifest names into a temp dir and packs that. Anything else the server
needs at runtime is declared, either in the publish stub's `mcpb-include`
input (one path per line, relative to the package dir) or in the manifest
(`_meta["io.github.chrischall/mcp-publish"].mcpb_include`, a `0.3`+ manifest
field). A declared path that is missing or leaves the package dir fails the
release. A repo that still has a `.mcpbignore` is packed in place by it, as
before; deleting the file is the switch.

**Add `tests/server-boot.test.ts`.** Spawn the real `dist/bundle.js` with no
`node_modules` and assert the `initialize` + `tools/list` handshake. It is the
only test that catches an eager-import crash or a broken bundle, and several
repos rely on the deferred-config pattern *specifically so* the install-time
`tools/list` probe succeeds without ever testing that it does. Precedent:
`setlist`, `etix`, `tripadvisor`, `musicbrainz`.

## stdio

**stdout is the JSON-RPC channel.** A stray write corrupts the framing.

Node routes `console.log`, `console.debug` **and** `console.info` to stdout —
`debug`/`info` are the ones people miss. Use `console.error` / `console.warn`.
`fetchproxy` PR #68 shipped a `console.debug` keep-alive log that wedged stdio
in the field. In Swift, the same rule applies to `print`.

Load dotenv with `quiet: true` for the same reason.

## Environment variables

**Treat blank, `"undefined"`, `"null"`, and unsubstituted `${FOO}` placeholders
as unset.** This is the canonical defense against MCP hosts forwarding a
`.mcp.json` env block through unexpanded — Claude Desktop does this for unset
`user_config` refs. Use `readEnvVar` from `@chrischall/mcp-utils`. The `.mcpb`
variant is `${user_config.xxx}`.

**Defer the missing-config error; don't throw at startup.** Construct the
client as a module singleton that stores a `configError` instead of throwing,
and re-raise at first tool call. This lets the server boot and answer the
host's install-time `tools/list` probe with no credentials configured. Don't
"fix" it by throwing at startup.

**Cache a genuine missing-config error as permanent, but never cache a
transient one.** A network/5xx/rate-limit failure must retry on the next call;
only a real config error should be sticky. Caching a transient failure as
permanent is the bug this distinction prevents (`skylight`'s
`isPermanentError`; `artsonia`'s `CONFIG_ERROR_MARKER`).

**Never let a credential reach an error message.** `formatApiError` /
`errorResult` in `@chrischall/mcp-utils` run upstream bodies through
`redactSecrets` *before* truncating. Repos with hand-rolled clients that bypass
`createApiClient` are exactly the ones that can regress this. Better still,
keep the key out of the URL entirely, so cache keys and error strings are
key-free by construction (`tripadvisor`).

## Writes

**A 302, a 200, or an echo of your own payload is not proof a write
persisted.** Re-read authoritative state and compare — containment, not
equality. Report `verified: true/false` honestly rather than assuming.
`artsonia` 302s even on payloads it silently drops. OFW's update-in-place
endpoint silently no-ops on subsequent updates *while echoing the posted body
back*, which is why `ofw_save_draft` creates a fresh draft and deletes the old
one instead.

**Read-after-write can return a stale cached body.** Observed independently in
`musicbrainz` (`/ws/2` GETs are cached — bust with a nonce query param) and
`vibo` (a section note read back the old value immediately after a write that
had applied). When verifying a write by re-reading, expect staleness; don't
conclude the write failed from a single immediate read.

**Validate downloaded bytes before writing them.** A paywalled or gated
resource can serve an HTML error page with HTTP 200 that a download API saves
happily. Magic-byte-check, delete the temp, and throw a typed error rather than
writing HTML as a `.pdf` and reporting success (`musescore`).

**Prefer structural gating to runtime checks.** A write mode that simply
*doesn't register* the gated tools cannot be invoked by any host setting or
injected instruction. A runtime `confirm: true` flag is defeatable by an
instruction that passes `confirm: true`. Fail closed on unrecognized mode
values. (`ofw`'s `OFW_WRITE_MODE`.)

**Every write goes through the ONE path that judges its HTTP status.** A write
that reaches the network some other way — a convenience method that calls the
low-level send and parses the body directly — turns a 5xx after the request
landed into a plain parse error that reads as safe-to-retry, instead of
`WriteOutcomeUnknownError` / `status: "unknown"`. If the client has
`submitFormJson`/`sendOnce`-style helpers, a write that bypasses them is a bug,
not a style choice (`insync`'s insurance-card `upload()` did exactly this;
chrischall/insync-mcp#4). A gate that depends on a listing (is this message
unread? is this visit upcoming?) must fail closed when the listing was
truncated — compare the total the API reports to the rows seen, and throw
rather than guess (`insync`, same PR).

**Sandboxed hosts often can't read files under `~/.cache`.** Default downloads
to `~/Downloads/<repo>/`, and offer an inline mode returning bytes as MCP
content blocks.

## Transport archetypes

Name these consistently — the fleet currently uses five names for two patterns,
and `zillow` and `fetchproxy` use "Pattern A" to mean *opposite* things.

- **Pattern A — every call rides through fetchproxy.** Use when the target
  revalidates each request at the session/edge level, so a token or cookie
  lifted out of the browser won't work from Node. (`zillow`, `redfin`,
  `homes`, `hemnet`.)
- **Pattern B — one bootstrap call through fetchproxy, then direct fetch from
  Node.** Use when the site has an endpoint that hands back a usable token, and
  no per-request edge revalidation. (`resy`, `ofw`, `signupgenius`, `zola`.)

The decision rule: **does the edge revalidate every request?** If yes, A. If
no, B — and don't add a transport layer B doesn't need (`signupgenius` removed
one it didn't).

**Anti-bot walls fingerprint the HTTP client itself (TLS/JA3), not the
headers.** A cookie captured from the browser and replayed from Node gets 403'd
while the identical same-origin fetch inside the signed-in tab returns 200
(`alltrails`, verified live; also `booli`, `hemnet`, `musescore`). This is the
load-bearing justification for the whole fetchproxy design.

**So don't reach for IP rotation, TLS impersonation, cycletls,
curl-impersonate, or Playwright.** They replace the user's own session with a
stand-in identity, which defeats the design and adds surface. Detect the wall
and surface an actionable error instead.

**Detect interstitials with a size guard.** Match the marker *and* a body-size
bound (e.g. `captcha-delivery` AND body < 80 KB) so a large SSR page that
merely mentions the string doesn't false-positive. Never body-match a string
that appears in normal signed-in pages — `zillow` deliberately does not match
`/user/login`, because every signed-in page has a "Sign in" nav link.

**A 2xx non-JSON body is an interstitial, not a parse bug.** Surface it as an
actionable error, never a bare `SyntaxError`.

**Multi-domain fetchproxy needs `storageDomain`.** A repo declaring
`domains: ['x.com', 'y.com']` that calls `readLocalStorage` must say which
declared domain to read from or `resolveBaseDomain` throws. Tab matching for
storage reads is host-or-subdomain (`isTabUrlOnOrigin`), not strict prefix.
Note `ensureDomainTab` only opens a tab for the *first* declared domain.

**The declared cookie key list is the security boundary, not HttpOnly status** —
`chrome.cookies.get` sees HttpOnly cookies.

**A multi-tenant SaaS suffix is not a trust boundary.** Every tenant shares
`*.insynchcs.com`-style suffixes, so a redirect check of
`hostname.endsWith('.suffix')` forwards THIS tenant's session cookie to another
tenant's host. Pin redirects — including the FIRST hop of a login handoff — to
the configured origin (scheme + host + port); keep the suffix check only for
validating the env var at boot. Prefer mcp-utils'
`createApiClient({ redirect: 'same-origin' })` / `CookieJar` over a hand-rolled
jar and hop loop (`insync`, chrischall/insync-mcp#4 and #6).

**Changing a capability requires re-pairing the extension.** Until the user
re-pairs, the new capability path errors.

## Testing

**CI mocks the client, so upstream endpoint retirement never surfaces in
tests.** `alltrails` lost a whole endpoint family (retired upstream) and the
breakage was invisible to a green suite. Every repo in the fleet mocks at the
client boundary and has this blind spot. Date live-verification claims, and
give them an expiry action — "re-verify against a real 200 before treating as
confirmed" — rather than asserting them timelessly.

**Some bug classes are structurally unmockable and need a live probe.** Mocked
tests that assert an arg array pass while the live command fails: `gogcli-mcp`
found missing `--force` flags this way (gog gates destructive commands and the
runner injects `--no-input`). Probe with fake IDs — but beware commands that
resolve names via the API first, which error on fake IDs even when gated.

**Record what you tried and what failed, not just what works.** `skylight` tags
each write payload `LIVE-VERIFIED` / `(inferred)` / `not CI-live-verified` and
notes that the old `POST /complete` 404s and a prior `PATCH` was a silent
no-op. `vibo` keeps an explicit "not yet live-round-tripped" list. This is the
single highest-leverage documentation habit in the fleet.

**Vitest, two real traps** (`setlist`):

- An *eager* `mockRejectedValue` combined with a `beforeEach(mockClear)` loses
  vitest's settled-result tracking and mis-reports the rejection as unhandled,
  failing a test whose handler caught it correctly. Reject lazily:
  `mockRequest.mockImplementationOnce(() => Promise.reject(new Error(...)))`.
- A `beforeEach(() => mock.mockReset())` hook plus a fake-timer test whose mock
  returns a never-settling promise wedges into a 10s "Hook timed out" failure
  *after* the assertion passes. Reset inline at the top of the test instead.

**Exclude agent worktrees from test discovery.** Add `**/.claude/**` and
`**/dist/**` to `vitest.config.ts` excludes, or stale worktrees poison
discovery (`fetchproxy`).

**Don't register a tool that can't be driven by a mock client.** Keep tool
logic behind `fetchJson`/`fetchHtml` so tests can exercise it without a live
bridge (`zillow`, `homes`). `@fetchproxy/test-helpers` publishes a drop-in
`FetchproxyServer` mock for exactly this — several repos hand-roll it instead.

## Parsing

**Parse with an entity-decoding parser, never a regex.** homes.com SSR emits
`<script type="application/ld&#x2B;json">` — the literal `application/ld+json`
never appears in the raw bytes, so a naive regex silently misses every JSON-LD
block (`homes`).

**Check whether the page is hydrated client-side before writing DOM
selectors.** MuseScore's fetched HTML has no cards at all; the data is an
entity-encoded JSON store embedded in the markup (`musescore`).

**Never surface fields you incidentally parsed from a state blob** — bot-manager
fields (`bm_*`, `client_ip`, `ja3`/`ja4`) live alongside the real data. Target
only what you need.

**Schemas are `z.looseObject(...)` covering only the fields the code reads**,
validated at the call site via `parseLenient` from `@chrischall/mcp-utils`. Two
modes, split by boundary:

- **lenient** (default) on all read/sync paths: a mismatch warns to stderr and
  the raw response flows on through the existing `??` fallbacks, so a backend
  change degrades gracefully but never silently.
- **strict** at write boundaries: a mismatch throws, because proceeding on an
  unverifiable response risks deleting a draft or mis-reporting a send.

On drift, fall back to the raw response — never an empty projection.

## Response shape

**Read tools answer in the CHEAP shape by default.** `view: 'compact' | 'full'
| 'raw'`, defaulting to `compact`, built with `viewParam`/`resolveView` from
`@chrischall/mcp-utils`.

The default is the whole point. Five repos had grown a projection before this
was written and four made it opt-in — `compact: false` in the schema, with the
tool's own description asking the model to please pass `compact=true`
(`alltrails`, `untappd`). An efficiency that has to be requested is one that
usually is not, and the caller paying for it is the one least able to know it
was available. `booli`, `onthecheap` and `honeybook` had it right.

**`view`, not `detail`/`mode`/`format`/`compact`.** `detail` is already an
upstream passthrough in `alltrails` (`basic|medium|offline` goes into the URL);
`mode` and `format` are taken in `musescore`, `flightaware`, `honeybook`;
`summary` appears 13 times as a payload FIELD; a `compact` boolean cannot
express three rungs, nor say whether `false` meant "everything you understand"
or "everything you received".

**Two parameters survive beside `view` on purpose.** A sweep for uniformity
will flag them as divergence; they are not.

`alltrails` keeps `detail: basic|medium|offline` *alongside* `view` on the same
tools. It is not a competing vocabulary — it is a different axis. `detail` goes
into the AllTrails URL and decides what the API SENDS us; `view` decides what
we forward on. They compose: `alltrails_get_trail(detail:"offline",
view:"full")` is the only way to see route geometry, because `detail` has to
fetch it before `view` can pass it through. Renaming either one would collapse
two independent questions into one parameter.

`honeybook_get_workspace_file` takes `section:
summary|pricing|agreement|payments|all|raw` and no `view`. `section` is
strictly MORE capable here: it selects WHICH part of a proposal-class record to
expand — line items, contract HTML, payment schedule — rather than only how
much of the whole to keep, and its `all`/`raw` values already cover the
`full`/`raw` rungs. Bolting a `view` beside it would give the caller two
overlapping dials with no rule for which wins.

That exception is ONE tool, not the repo. `honeybook`'s `get_project` and
`get_flow` carried the same `section` name over a plain `summary|raw` pair —
which is `view` in different words, not a larger question — so they were
migrated to `compact|raw` rather than grandfathered. A shared spelling is not
by itself evidence that two parameters mean the same thing, in either
direction: check what each one actually selects.

The test for a legitimate exception is not "it is older" or "it works". It is
that the parameter answers a question `view` cannot ask (`alltrails`) or asks a
strictly larger one (`honeybook`). A boolean, a synonym, or an opt-in default
is none of those and gets migrated.

**Register only the rungs the tool honours.** `viewParam(['compact','full'])`
builds a schema that rejects and does not mention `raw`. A value that silently
aliases to another is a lie in the schema, and `raw` is meaningless where a
record is ASSEMBLED from several endpoints rather than passed through from one
(`ofw`'s messages combine a list item, a detail GET and derived fields). A tool
whose output is already narrower than the projection takes no `view` at all.

**`raw` means "no projection". It never means "no normalisation."** A repo that
rewrites values on the way out — timestamps into one zone, ids into a stable
shape — keeps doing so on every rung. Otherwise the rung a caller reaches for
when something already looks wrong is the rung that reintroduces the
inconsistency.

**What compact drops** is what the response already says elsewhere, what is
near-constant across every record, and what another field answers. Decide from
the DATA, not from taste: `ofw` kept `replied` (varies on 442 of 1,335 rows)
and dropped `canReply` (true on 1,330). **Check what only the fat blob
carries** before deleting it — `ofw`'s `fromUser` is the empty string on every
row, so the sender's name existed nowhere but the echo, and compact had to
promote it.

**An optional field is ABSENT, never a default.** "We did not see a count" and
"there are none" are different facts and the second reads as verified. Use
`pruneUndefined`.

**A projection that trips returns the payload WHOLE** — `projectOrRaw` from
`@chrischall/mcp-utils`, warning to stderr, per array rather than per record.
Same rule as the parse fallback above, for the same reason: a half-filled
record is indistinguishable from "there was nothing there". `undefined` from a
projector counts as a failure.

**Project LAST**, after any count, `complete` flag or note is computed from the
records themselves. A projection must never be able to change what a response
claims about its own contents.

**`full` is not necessarily a superset of `compact`.** The names imply it and
the common case obeys it, but a compact rung that DERIVES a field breaks it:
`alltrails_get_trail_photos` signs its image `url` inside the compact
projection, so `full` — AllTrails' whole photo records — does not contain that
field at all. Say so in the tool's `view` note where it happens. A caller who
reads `full` as "compact plus more" and switches rungs to get one extra field
can silently lose another.

**A `view` note must describe what THAT tool's rung does.** Copy-pasted notes
are worse than generic ones: four untappd-mcp tools carried a note promising
check-in fields (`venue`, `rating_score`) on beer-list tools that never return
them, telling the caller to expect something that was never going to be there.

**`view` is OURS and must never reach the upstream API.** Two repos shipped a
handler that forwarded its whole args object into the query string, sending
`view=compact` to the live service on every call — `{ ...args }` in one,
`{ query: args }` in another. If a handler takes `async (args)` and that object
reaches a request or query builder, destructure `{ view, ...args }` first, and
pin it with a test asserting no rung name appears on the wire. Grep for the
spread forms specifically: a scan looking only for `args` as a bare call
argument misses both.

**No formatting whitespace on `compact` or `full`** — `minifiedResult` /
`viewResult`, not `JSON.stringify(data, null, 2)`. Measured at 23% of a 135 KB
`ofw` message page, about 8,000 tokens a call, read by nothing. `raw` stays
indented: that rung exists to be read by a person.

**Whitespace INSIDE a value is content and is never touched.** `JSON.stringify`
gets this right for free; a text-level minifier (a regex over the serialised
text, a collapse of `\s+`) corrupts every message body with a blank line in it.
Pin it with a round-trip test.

`ofw-mcp` is the reference implementation: 126.3 KB -> 39.8 KB on a real
50-message page, -68%.

## Rate limits

**One chokepoint, or the invariant is unenforceable.** MusicBrainz allows 1
req/s and 503s (and can IP-block) beyond it; every call funnels through one
serialized `createThrottle` queue spacing request *starts* ≥1.1s apart, so
concurrent tool calls line up instead of bursting. A code path that reaches
upstream outside the client bypasses the throttle entirely.

Throttle **proactively** rather than retrying reactively. Authenticated writes
against a website session can get the session invalidated by a burst — the
symptom is the first few succeeding and everything after failing (`setlist`).

Retry and fallback branches must key on `ApiError.status`, never on the error
message.

## Documenting an API you reverse-engineered

Keep a `docs/<VENDOR>-API.md` and record **where the knowledge came from**, so
the next drift is cheap to chase. `infinitecampus` names an external upstream
(`schwartzpub/ic_parent_api`) to re-check when the portal updates — the only
repo that does, and the most useful version of this habit.

Some cheap techniques worth knowing:

- **Param validation often runs before auth**, so the whole request surface can
  be verified without a key (`getyourguide`).
- **Validate a GraphQL document unauthenticated**: an auth error means the
  document is valid; a field-validation error means it isn't (`vibo`).
- **Apollo's `documentId` *is* the persisted-query sha256Hash** — read
  `window.__APOLLO_CLIENT__.queryManager` in DevTools rather than logging XHRs
  (`opentable`).
- Read the **live tab**, not the obfuscated bundle, for storage key names —
  `vibo` shipped `token`/`refreshToken` from the bundle when the real keys were
  `x-token`/`x-refresh-token`.
- Apollo's `@rest` directive is client-side; POSTing such a document to
  `/graphql` fails with `UnknownDirective 'rest'` (`onehome`).

## Shared CI, release and deploy building blocks

The 2026-12 centralization moved the copy-pasted CI, release and deploy steps
of the app and library repos into this repo. Inputs, defaults and examples are
in `README.md`; this section gives the rule each one sets, so a repo adopts the
shared piece instead of keeping or re-growing its own copy.

**Report `ci-gated` with `report-ci-gated`, never a hand-written reporter.** A
bespoke CI job (`ci: custom`, gradle, swift) starts with `arm-gate` and ends
with `report-ci-gated` under `if: always()`. The ~35-line reporters it
replaced disagreed about a cancelled run. The rule now lives in one place: a
cancelled run posts `error`, which blocks the merge exactly as `failure` does.

**Apple signing on the shared self-hosted Mac goes through the four Apple
actions.** That Mac is one non-ephemeral runner shared by every Apple job, so
any keychain or provisioning profile a job leaves behind breaks the next
job. Use them in this order:

1. `apple-build-number`: `run_number*100 + run_attempt`.
2. `apple-signing`: a keychain scoped to the job, with `.p12`s imported `-T`
   for named tools (never `-A`), profiles installed by UUID, and the ASC key as
   a `.p8` local to the job.
3. `asc-upload`: TestFlight upload, `group: internal` for every internal group.
4. `apple-signing-cleanup`: the job's **last** step, under `if: always()`. A
   composite action has no post step, so skipping it leaks the keychain.

Secrets reach these actions through env vars that the inputs *name*. A
composite action has no `secrets` context, so map them on the step's `env:`.

**Google Play releases go through `play-deploy`.** It signs, resolves the
versionCode, refuses an unsigned bundle, uploads the `.aab` as an artifact
*before* publishing (the bootstrap route while Play still refuses API uploads),
publishes, and deletes every signing file. Keep each repo on the
`version-code-scheme` it already uses. Play rejects a versionCode at or below
one it has seen, so switching schemes can strand a repo's releases.

**Fly deploys call `reusable-fly-deploy.yml`, and opt in to the hardening the
hand-rolled deploys had.** That means `rollback-on-failure` (redeploy the
captured image when the health probe fails), `shared-builder-repos` (wait, via
`fly-builder-wait`, while another repo's build holds the shared Fly builder),
and `failure-issue` (a `deploy-failed` issue that the next success closes, via
`deploy-failure-issue`). A deploy that is not a Fly deploy gets the same issue
from `reusable-deploy-failure-issue.yml`. Don't rename the `Fly build and
deploy` step: `fly-builder-wait` finds another repo's in-progress build by
that step-name prefix.

**`fleet.json` modes for repos that aren't MCP servers.** `ci: swift` renders
a gated SwiftPM build, test and lint for the `swift-*-automation` packages on
the shared Mac. `release: library` renders release-please plus a publish job
that only publishes to npm (mcp-utils, opencode-copilot-plugin). That job
calls `mcp-publish` with `test-command` (the library's suite runs before
anything is published) and `wait-for-npm: "true"` (fail the release if npm
never serves the version, because no later step would notice). fetchproxy and
mcp-host stay `release: custom`; `README.md` says why.

**The `.mcpb` is packed from an allowlist.** See
[Bundling and the `.mcpb`](#bundling-and-the-mcpb). With no `.mcpbignore`,
`mcp-publish` stages only the files the manifest names, plus whatever
`mcpb-include` declares. Deleting `.mcpbignore` switches a repo over.

**Action pins follow one policy, `scripts/pin-policy.sh`.** Third-party
actions ride an exact release tag, `chrischall/workflows` rides `@main`, and
nothing is pinned to a commit SHA, first-party included. This repo's CI
enforces it here, and the daily fleet-drift sweep audits every fleet repo
against the same script into its own marker issue (report-only).
