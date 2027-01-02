# workflows

Reusable GitHub Actions workflows and composite actions for the fleet
(every repo in `fleet.json`; `jq '.repos|length' fleet.json` is the count).
Consumers reference `@main`.

| Component | Kind | Consumers |
|---|---|---|
| `.github/workflows/reusable-pr-auto-review.yml` | reusable workflow | all |
| `.github/workflows/reusable-auto-merge.yml` | reusable workflow | all |
| `.github/workflows/reusable-claude.yml` | reusable workflow | all |
| `.github/workflows/reusable-mcp-ci.yml` | reusable workflow | node repos |
| `.github/workflows/reusable-cloudflare-deploy.yml` | reusable workflow | web repos (OpenNext → Cloudflare Workers) |
| `.github/workflows/reusable-fly-deploy.yml` | reusable workflow | repos with a Fly.io backend |
| `.github/workflows/reusable-deploy-failure-issue.yml` | reusable workflow | any deploy that should file a `deploy-failed` issue when it goes red |
| `.github/workflows/reusable-dependabot-lockfix.yml` | reusable workflow | repos with derived lockfiles dependabot can't refresh |
| `.github/workflows/reusable-release-please.yml` | reusable workflow | MCP repos by default (via `templates/release-please-reusable.yml`; `reusable_release: ""` opts out) |
| `.github/actions/arm-gate` | composite action | bespoke-CI repos (gradle, swift), and `reusable-mcp-ci.yml`'s gate job |
| `.github/actions/report-ci-gated` | composite action | the last step of the same bespoke CI jobs, and `reusable-mcp-ci.yml`'s `ci` job |
| `templates/ci-gradle.yml` | starter template | Gradle/KMP repos |
| `templates/ci-swift.yml` | stub template | renders `ci.yml` for SwiftPM repos with `ci: swift` (the `swift-*-automation` packages) |
| `templates/release-please-library.yml` | stub template | renders `release-please.yml` for npm libraries with `release: library` (mcp-utils, opencode-copilot-plugin) |
| `templates/dependabot-lockfix-{npm,gradle,gradle-verify,fpx-setup}.yml` | stub templates | repos with `lockfix` set in `fleet.json` |
| `templates/dependabot-{npm,gradle,swift,uv,actions}.yml` | repo-config template | renders `.github/dependabot.yml`; ecosystem picked by `dependabot` in `fleet.json` |
| `templates/release-please-config.json` | repo-config template | renders `release-please-config.json`; repos with `release_config: mcp` |
| `templates/release-notes.yml` | repo-config template | renders `.github/release.yml`; all repos unless `release_notes: none` |
| `.github/actions/mcp-publish` | composite action | MCP publishers, and npm libraries via `templates/release-please-library.yml` |
| `.github/actions/install-mcp-publisher` | composite action | via mcp-publish |
| `.github/actions/apple-signing`, `apple-signing-cleanup`, `asc-upload`, `apple-build-number` | composite actions | Apple deploy jobs on the shared self-hosted Mac (see [Apple signing actions](#apple-signing-actions)) |
| `.github/actions/deploy-failure-issue`, `fly-builder-wait` | composite actions | `reusable-fly-deploy.yml` and hand-rolled deploys (see [Deploy hardening](#deploy-hardening)) |
| `.github/actions/play-deploy` | composite action | Google Play deploy jobs (see [Google Play deploy](#google-play-deploy)) |
| `.github/workflows/fleet-catalog.yml` | this repo's own nightly schedule | none — builds `catalog.json` from each public fleet repo's `mint.yaml`, or each `packages/*/mint.yaml` of a monorepo (`scripts/build-fleet-catalog.py`, kinds in `catalog-kinds.json`) and publishes it to https://chrischall.github.io/workflows/catalog.json, mcp-host's `FLEET_CATALOG_URL` |

The pipeline contract: non-release PR → auto-review emits a mandatory
`pass|warn|fail` verdict → `pass` or `warn` adds `ready-to-merge` → label arms
native auto-merge and fires deferred CI (the required check) → merge on green.

**The auto-merge stub's event.** `auto-merge.yml` runs on `pull_request` by
default. GitHub blocks `pull_request_target` on public repositories by default
from 2026-12-02 (each run a `startup_failure`), which silently stopped every
PR in the fleet from arming. A private repo sets `auto_merge_event:
"pull_request_target"` in fleet.json and keeps it, because there dependabot
runs still see the release PAT. On `pull_request` a dependabot run sees only
Dependabot secrets, so without a `RELEASE_PAT` Dependabot secret it arms with
`GITHUB_TOKEN`; that merge fires no `push` workflow, and release-please picks
the bump up on the next push to main.

One commit gets **one verdict at a time**. Opening a PR with `--label` fires
`opened` and `labeled` back-to-back into separate concurrency groups (shared
ones let the second cancel the first, #182), so two LLM reviews of the same
diff used to race — and they can disagree. The younger run now stands down
while an older run of the same workflow is reviewing the same head SHA; run ids
give both runs the same total order, so exactly one proceeds and neither waits
on the other. A re-review triggered by a label *after* the first verdict lands
is not a duplicate and still runs. `/auto-review` never yields to the automatic
review — it is the fork path, and the only path for a PR that edits the caller
stub — but a second `/auto-review` stands down while an earlier one is still
reviewing the same head (zillow-mcp#297 typed it twice and got two rounds,
the second overwriting the first's follow-up checklist). Once that review
finishes, `/auto-review` re-reviews as before.

A `fail` does not merely decline to arm — it **de-arms**, removing
`ready-to-merge` *and* calling `gh pr merge --disable-auto`. Both are needed:
the label is only the trigger, and once auto-merge is enabled GitHub merges on
green whatever happens to the label afterwards. This is what stops a PR another
run armed a minute earlier from merging on a red review
(`chrischall/fetchproxy#274`). The same two-part de-arm applies wherever the
pipeline withdraws an arming, including `rereview_on_push`'s de-arm on a new
commit.

Deferred CI blocks un-armed PRs in one of two gate modes: legacy `fail` (the
required `ci / ci` job fails red until armed) or `status` (a yellow
`ci-gated: pending` commit status blocks instead and the `ci / ci` job is
*skipped* while un-armed — no misleading green for a build that never ran, and
red then only ever means a real failure). Status mode needs the stub to grant
`statuses: write` and the ruleset to require the `ci-gated` context
(`scripts/update-ruleset.sh <repo> --execute`, which also converges the rest of
the fleet standard: deletion and force-push blocked, pull request required,
auto-merge on, squash-only, delete branch on merge, private vulnerability
reporting on when the repo is public); flip both together.
`scripts/update-ruleset.sh --audit --all` lists every fleet repo's gaps from
that standard without changing anything — each gap is a silent failure mode,
so run it after bootstrapping a repo and whenever a merge happens that the
pipeline should have held. It also checks delete-branch-on-merge and private
vulnerability reporting on the owners' repos that `fleet.json` omits (this
repo, a few private tools; not forks), where merged branches otherwise pile up
unnoticed. A listed repo with `ruleset_audit: "branch-cleanup"` is held to that
same reduced check and refused by `--execute`: mcp-host-app is listed that way,
so its stubs are under the drift sweep while its audit stays what it was when it was
deliberately left out of `fleet.json`.

**Private vulnerability reporting** is on for every public repo (owner decision
2026-12-30). With it off, which is how GitHub creates a repo, someone who finds a
real hole can only report it in a public issue. It is a per-repo toggle, so a
private repo that is made public later needs `update-ruleset.sh <repo> --execute`
again; until then `--audit` lists it as a gap.

Status mode also suppresses the duplicate CI run a non-arming label would
trigger on an already-armed PR (#12) — unsafe to suppress in fail mode, where
a green skip would overwrite a legitimately red check on the same SHA.
It further refuses to revert a *terminal* `ci-gated` (success/failure/error) on
a SHA back to `pending`: the status is last-writer-wins and the arming decision
reads labels from the event payload, a snapshot taken when GitHub queued the
delivery, so a late or duplicate delivery would otherwise re-decide a commit
whose CI already ran. `honeybook-mcp#160` wedged that way — a green status
reverted to pending four seconds later by a duplicate `synchronize` carrying
pre-arming labels, leaving a PR armed for auto-merge and blocked on a required
status with no further event coming to clear it (#188).
Fork PRs cannot post their OWN `ci-gated`: their `GITHUB_TOKEN` is capped
read-only whatever the stub requests, so the POST 403s. The `ci` job therefore
posts nothing for them. Bespoke-CI repos get the same rule from the
`report-ci-gated` action, their last step (`templates/ci-gradle.yml` shows the
shape).

An UN-ARMED fork does not build at all. It used to — on the reasoning that the
unreported `ci-gated` context blocked the merge anyway — but `ci-fork-status.yml`
now reports that context, and running unreviewed fork code before a maintainer
has looked is the thing worth not doing. A fork waits for `ready-to-merge`
exactly as a same-repo PR does — plus, being a fork, the reviewed-commit status
described under "Reviewing a fork PR" below. The decision lives in ONE place,
`.github/actions/arm-gate/action.yml`: `reusable-mcp-ci.yml`'s gate job calls it
with `defer-failure: true` (fail mode then hands `msg` to the `ci` job instead of
failing the gate job). `scripts/gate.test.sh` pins that wiring and runs the
action's matrix both ways.

**Release PRs skip the coverage pass.** On a release-please PR (head branch
`release-please--…`) `reusable-mcp-ci.yml` runs `release-test-command` (default
`npm test`) instead of the repo's `test-command`: such a PR only bumps the
version and the changelog, and every change in it was tested, with coverage
where the repo runs it, when it merged. Every other PR runs `test-command`
(`fleet.json`'s `test_command`) as before; a repo that needs more on a release
PR passes its own `release-test-command`.

**Confirm-gate lint.** After build and tests, `reusable-mcp-ci.yml` starts
every MCP server the repo builds over stdio and runs mcp-utils'
`scripts/audit-annotations.mjs` against its `tools/list`. A server is the bin of
a root or workspace package with an `@modelcontextprotocol/server`/`sdk`
dependency: its only bin file, or, when it ships several (a server plus a
helper CLI), the bin named after the package. A tool with a boolean `confirm`
input fails CI (fleet-audit#945); writes without `confirmToken` are listed, not
failed. Servers start with only `PATH` and `HOME`, so one that serves nothing but
a healthcheck fails too: its real tools went unseen. A server that registers
tools only once configured gets **placeholder** `KEY=value` lines from the
repo's `.github/confirm-gate-lint.env` (never a real secret). The script is
cloned from mcp-utils at the release tag in the step's `MCP_UTILS_LINT_TAG`, so a
rule change reaches the fleet only when that line is bumped.
`confirm-gate-lint: false` opts a repo out.

**Surface lint (strict).** The same audit also prints mcp-utils' surface
checks as `::warning` annotations: a tool without an explicit
`destructiveHint`/`openWorldHint`, a `manifest.json` `tools[]` roster that
differs from the served tools, env vars the server reads but no manifest /
`server.json` / `.mcp.json` declares (or declares but never reads), and plugin
MCP config mistakes. CI runs it with `--strict`, so any of these fails the
build with an error naming the surface warnings (every fleet repo was clean
under mcp-utils v3.0.2 when this was turned on). `strict-surface-lint: false`
is the per-repo emergency opt-out: the warnings stay visible but no longer
fail CI.

**FS-confinement lint.** The same step, in a repo that ships a server, also
runs mcp-utils' `scripts/audit-fs-confinement.mjs` over the repo's source (tests,
`node_modules` and build output skipped). A call to `fileBlob`, `readFileHead` or
`resolveOutputDir` imported from `@chrischall/mcp-utils` that passes no
`allowedRoots` in its own arguments fails CI with an annotation at the call
(fleet-audit#945): a model-chosen path with no confinement.
`resolveOutputDir(undefined, …)` is exempt. It is read from the same tag.
`fs-confinement-lint: false` opts a repo out.

**Reviewing a fork PR.** Auto-review cannot run on a fork through
`pull_request`: GitHub withholds secrets from fork runs, so the reviewer has no
credential, and `pull_request_target` — the usual answer — is rejected by
Anthropic's OIDC backend. A maintainer therefore asks for it explicitly:

```
/auto-review
```

as a PR comment. `issue_comment` fires in the BASE repo with secrets intact, and
the `context` job checks `author_association` before anything runs — so a fork's
own author cannot trigger a review of their own PR. That command IS the gate:
unlike the same-repo path, no event starts a fork review on its own.

A fork verdict ARMS on `pass` only — unlike a same-repo PR, a `warn` holds it:
a fork's nits are the contributor's to fix, and after the merge nobody will, so
they are cleared on the PR and `/auto-review` re-run until it passes. The
command is the human gate, and a fork reaches the review no other way. Arming
is what starts a fork's CI: the arm-gate stops deferring, the real build runs,
and `ci-fork-status` posts the true `ci-gated`. It arms ONE commit: the review
also posts an `auto-review/armed` status on the SHA it passed, and the gate and
`ci-fork-status` build and report only a head that carries it. The label stays
on when the fork pushes again (a fork run cannot remove it), so a new commit
stays deferred until `/auto-review` passes it too. The status is posted with
the release PAT, which therefore needs commit-status write. It does not start a merge —
auto-merge excludes forks by head repo, so a fork PR still waits for a human to
press merge.

**Merging a fork PR.** `templates/ci-fork-status.yml` closes this: it triggers
on `workflow_run`, which fires in the BASE repo where the token really does
have `statuses: write`, and mirrors the completed run's conclusion into
`ci-gated`. So a fork PR now goes green on its own and no maintainer has to
hand-post a status.

That was a deliberate weakening of a fail-safe — previously the fork path could
only ever leave the gate closed. Two human gates remain and it rests on them:
GitHub holds fork runs at `action_required` until a maintainer approves them
(for a first-time contributor, under the default setting), and a fork is armed
only when a maintainer types `/auto-review` on it — never by an event, only from
an author_association the repo trusts, and only for the commit that review
passed. The reporter mirrors a run only if the PR is labelled, its head carries
that commit's `auto-review/armed` status, and the run was created after it —
a run created earlier deferred its build and concluded `success` anyway.
Auto-merge excludes forks regardless, so what arming a fork buys is CI, not a
merge.

A repo that has not had the stub rolled out yet still has the old behaviour —
nothing posts `ci-gated` and the merge stays blocked. There, post it yourself
after reading the run:

```sh
gh api repos/<owner>/<repo>/statuses/<head-sha> \
  -f state=success -f context=ci-gated \
  -f description="fork PR - CI verified by maintainer"
gh pr merge <n> --squash          # no --admin needed once the context is green
```

`gh pr merge --admin` does **not** help: it bypasses classic branch protection,
not a repository **ruleset**, which only yields to an entry in its
`bypass_actors` list. Adding yourself there works, but loosens every rule in the
ruleset for every PR — posting one status for one SHA does not.
Any review that surfaced findings — a `warn`/`fail` verdict, or a `pass`
whose structured output still lists nits — also opens or updates a per-PR
`auto-review-followup` issue holding every finding (linked from the verdict
comment): `pass`/`warn` still auto-merge — the issue carries the nits
forward — while `fail` keeps a human in the loop. When a later review pass on
the same PR comes back **clean** (a `pass` with no findings), that is taken as
proof the findings were addressed: the pipeline appends `Closes #<issue>` to
the PR body so the issue closes on merge. It links rather than closing outright
because the fix is not on the default branch yet, and it does this only on a
clean re-review — on `warn`/`fail` the convention still holds that deferred
items stay open. The one exit that path cannot cover is a PR that closes
**without** merging (a duplicate, a superseded branch): nothing would ever
close its follow-up issue, and the issue reads exactly like a live one.
`followup-orphan-sweep.yml` walks the fleet daily for that state and comments
on the issue plus labels it `orphaned-followup` — deliberately without closing
it, because a finding on an abandoned PR is often still true of `main` (that is
the mcp-host case in #139, where the abandoned nit shipped uncorrected).
The checklist is regenerated on every review round, so it carries prior tick
state forward — matched on the exact finding text, never on a reworded one —
and stamps the commit the round reviewed, since a round judging a stale diff
can re-list a finding that is already fixed. Release-please PRs follow the same gate, except the
review is triggered by adding `release-ready` (not on open): `release-ready`
starts the review, the review's `pass`/`warn` adds `ready-to-merge`, and only
then does deferred CI run — so CI never runs ahead of a successful review.

**A lost label event.** A same-repo PR arms on one event, `labeled` with
`ready-to-merge`, and that one event starts both the auto-merge arm and the
deferred CI. When GitHub drops it, as it did in the 2026-12-02 Actions outage
(#400), the PR sits labelled, `ci-gated: pending`, with auto-merge off.
Close-and-reopen starts CI but does not arm an ordinary PR, and `gh pr merge
--auto` is refused once the PR is green. `stuck-arm-sweep.yml` handles it: once
an hour it re-labels such a PR (label at least 30 minutes old, head not newer
than the label, no auto-merge disable or force-push since, CI not red, label
from the release identity or a writer). That covers either run going missing:
auto-merge off, or auto-merge on with `ci-gated` still pending. It does this at most once per head
commit and leaves a comment each time. A PR still stuck after that is listed
in the run summary for a person. Forks are only listed, because a fork
re-arms through `/auto-review`. To recover by hand, take the label off and put
it back.

A verdict is bound to the commit it reviewed, which is why
`rereview_on_push` exists. Once a PR is armed, a force-push replaces the code
but not the standing verdict or the arming label, so the PR can merge on a
review describing code it no longer contains — that is how
`opencode-copilot-plugin#7` merged. Setting the input re-runs the review on
`synchronize`, at the cost of a review per push.

Without it, a push after the label is left unarmed on purpose: the sweep skips
a head newer than its label, and nothing else re-arms it. So
`reusable-auto-merge.yml` says so on the PR (#409): one marker comment after
the push, saying either that the new commit will merge unreviewed (auto-merge
still on) or that the PR will not merge on its own (auto-merge off), and how to
go on: comment `/auto-review`, or re-apply `ready-to-merge` to arm without a
re-review. The comment goes when the label is applied again; a PR whose label a
re-review removed gets none.

It is opt-in per repo, off by default, and recorded in `fleet.json` as
`"rereview_on_push": "true"` rather than hand-edited into a stub — a hand-edit
there is silently reverted by the next `rollout.sh --execute` (issue #76).
`rollout.sh` drops the line entirely when the value is empty, so repos that do
not opt in render byte-identical stubs; a bare `rereview_on_push:` would pass
an explicit null where the caller means unset. Currently one repo carries it,
as the canary for #126 — flipping the default would change review behaviour in
every repo at once, which is a separate decision from having the input.

`mcp-publish` is a composite action (not a reusable workflow) on purpose:
npm trusted publishing and mcp-publisher validate the OIDC token's workflow
identity, which must remain the consuming repo's own `release-please.yml`.

The release-please half went the other way (#283). By default a repo's stub
calls
`reusable-release-please.yml`, which runs release-please, credits contributors
and resolves **whether and what to publish** — one derivation of tag and
version for both the fresh-release path and a `republish_tag` dispatch, the
escape hatch for a release whose tag and GitHub Release were cut but whose
publish never ran (creditkarma-mcp, homes-mcp and onehome-mcp, 2026-09-14).
The publish job itself stays in the stub, so the OIDC identity above does not
move. It became the default after real releases in eight canary repos;
`"reusable_release": ""` in `fleet.json` keeps a repo on the inline stub, and `scripts/release-ref.test.sh` pins the
resolver.

Its publish steps are **idempotent and independently gated**, because the
recovery for a half-finished release is re-running the workflow. npm skips a
version it already has; the MCP Registry treats `cannot publish duplicate
version` as published; and ClawHub publishing and release-artifact attachment
run under `!cancelled()` so an upstream publish failure cannot skip them. One
step in the middle also *waits*: npm indexes a publish asynchronously, so a
version can be accepted and still 404 for the MCP Registry seconds later, and
the registry refuses to register what it cannot see. `scripts/npm-index.test.sh`
and `scripts/mcp-registry-publish.test.sh` pin all of it. The failure these
prevent is quiet and expensive — gogcli-mcp v2.28.0 published nine packages to
npm correctly, then shipped a release with **zero** artifacts because one
package indexed slowly and the resulting red step skipped everything after it.

`arm-gate` is the deferred-merge gate as a composite action so bespoke CI jobs
(Gradle/KMP, Swift) — which carry repo-specific build steps and so can't call a
reusable workflow — still get the one load-bearing rule centrally: an un-armed
PR FAILS the required `ci` check rather than skipping it (a skipped required
check counts as satisfied and would let the merge button go live before CI ran).
Drop it in as the first step of the CI job; `templates/ci-gradle.yml` is a
ready-to-adapt Gradle/KMP starting point that uses it.

`report-ci-gated` is the other half: the last step of the same job, under
`if: always()`, flips `ci-gated` to the real outcome. It replaces the ~35-line
reporter that was copied into every bespoke CI file — copies that disagreed
about a cancelled run. The rule is now one place: a cancelled run posts
`error` ("CI cancelled — not a failure, re-run to retry"), which blocks the
merge exactly as `failure` does and is treated as terminal by every reader of
`ci-gated`. `reusable-mcp-ci.yml`'s `ci` job calls it too.

`reusable-cloudflare-deploy.yml` standardizes shipping a Next.js `web/` app to
Cloudflare Workers via OpenNext (`npm ci` → `opennextjs-cloudflare build` →
`deploy`), authed with a `CLOUDFLARE_API_TOKEN` repo secret + a non-secret
account-id input. An optional `java-version` provisions a Temurin JDK first for
apps with a JVM/Gradle prebuild (a shared KMP engine). Onboard a repo by copying
`templates/deploy-web.yml` (swap `__ACCOUNT_ID__`); see
`docs/cloudflare-web-deploy.md`. Live consumers: allotmint-clients/web (with a
JDK prebuild) and curtaincall/web (plain).

`reusable-fly-deploy.yml` deploys a repo's Fly.io backend. It takes a `ref`
so a release deploys the released source rather than whatever `main` happens to
be. Setting `fly_dir` in `fleet.json` makes `rollout.sh` append a `deploy-runner`
job to the repo's `release-please.yml`, gated on `release_created == 'true'`
(the fragment is `templates/fragments/deploy-fly-job.yml`). The job passes
`FLY_API_TOKEN` explicitly (never `secrets: inherit`, which would hand a deploy
workflow every secret the repo holds, `RELEASE_PAT` included), scopes itself to
`contents: read`, and warns-and-passes when the token is absent, so a missing
secret never reports an otherwise-good release as broken. Any job that must run
against the new backend should `needs: deploy-runner`.

It exists because hand-deployed services drift: one hosted MCP server had
drifted far enough to keep serving a tool schema its repo had already replaced.

#### Deploy hardening

`reusable-fly-deploy.yml` also carries, **all opt-in and off by default**, what
the hand-rolled allotmint, curtaincall and mcp-host deploys had and it lacked:

| input | what it does |
| --- | --- |
| `rollback-on-failure` | captures the live image first and redeploys it if the health probe fails or is cancelled mid-probe. A failed build or deploy step never rolls back. Tune the probe with `health-attempts`, `health-interval-seconds`, `health-consecutive`. |
| `shared-builder-repos` (+ secret `BUILDER_WAIT_TOKEN`) | waits, via the `fly-builder-wait` action, while another repo's build is on the Fly builder this repo shares. Fails open and is capped at 30 min, so it can delay a release but never stop one. |
| `failure-issue` | opens or comments on a `deploy-failed` issue on failure and closes it on the next success, via the `deploy-failure-issue` action. Keyed on `failure-issue-workflow`. |
| `create-app`, `app`, `flyctl-version`, `deploy-timeout-minutes` | first-deploy `apps create`, an explicit app name, a pinned flyctl, and a step cap so a stalled build fails (and is reported) instead of being cancelled by the job timeout. |

The file has **no top-level `permissions:`** on purpose. A called workflow that
requests a scope its caller did not grant fails at startup, even in a job that
would be skipped. Requesting `issues: write` would break every
`contents: read` caller, the rollout fragment included. The deploy job pins
itself to `contents: read`. The failure-issue job requests nothing, so a caller
that sets `failure-issue: true` grants `issues: write` (and `actions: read`, to
name the failing step) on its calling job.

The build step is named `Fly build and deploy` because `fly-builder-wait`
recognises another repo's in-progress build by step-name prefix (`Fly build` or
the hand-rolled deploys' `Build + push native image`). Renaming it silently
removes the deploy from the cross-repo queue.

`reusable-deploy-failure-issue.yml` wraps the same action as a job of its own,
for a deploy that is not a Fly deploy. Call it with `if: failure()` after the
deploy job, or from a `workflow_run` listener that passes the triggering run's
`conclusion`, `run-id`, `run-attempt`, `run-url` and `head_branch`. The issue
is keyed on `<!-- deploy-failed:<workflow> -->` in its body, not on its title,
so each deploy keeps one thread and repeats comment on it. It is opened with
the job's `GITHUB_TOKEN`, so the author is github-actions and the owner is
notified. An issue opened with the owner's own PAT notifies nobody. This
reconciles mcp-host's and mcp-host-app's diverged in-repo copies: mcp-host-app's
close-on-success is the default (`close-on-success: false` keeps mcp-host's
close-by-hand). Its repo-specific log summariser becomes `failed-log-lines: N`
or the caller's own `details`. `scripts/deploy-actions.test.sh` runs both
actions' scripts against a stub `gh` and pins the reusable's wiring.

`reusable-dependabot-lockfix.yml` regenerates derived lockfiles on dependabot
PRs and pushes them back with the release PAT (so CI retriggers), for bumps
dependabot can't fully materialize itself: npm repos whose root
package-lock.json embeds a `file:` package the security updater bumps in
isolation, and Gradle/KMP repos whose `kotlin-js-store/yarn.lock` only a
gradle run can refresh. Call from a stub on `pull_request_target`
(types: [opened, synchronize]) passing the repo's release PAT; runs are
double-guarded to PRs both authored and triggered by dependabot[bot], and the
PR head is checked out without credentials so the lockfix command never sees
the PAT. The stub must grant `contents: read` — a `permissions: {}` caller
startup-fails, since the called job requests `contents: read` for checkout.
Onboard a repo by setting `lockfix: npm|gradle|gradle-verify|fpx-setup` in `fleet.json`
and running `scripts/rollout.sh`; off-board by clearing `lockfix` there and
deleting the rendered stub, in that order — the file alone comes back on the
next rollout. Live consumer: curtaincall (gradle). untappd-mcp was the npm one
until its `file:`-linked package moved to its own repo and the derived lockfile
stopped existing (untappd-mcp#105, #83).

The npm, gradle and gradle-verify stubs run on `pull_request_target`, so they
work only in private repos (see "The auto-merge stub's event" above).

`lockfix: fpx-setup` is for MCP repos whose fpx skill ships a verbatim copy of
`@fetchproxy/cli`'s `skill-reference/SETUP.md` with a test pinning the two
equal. Any CLI release that edits the text turns their dependabot bump red
(alphaportal-mcp#126), so the stub re-copies the file and pushes it back. These
repos are public, so it runs on `pull_request`, where a dependabot run sees
only Dependabot secrets: **the repo needs `RELEASE_PAT` as a Dependabot
secret**, or the push fails and the PR stays red. It needs `@fetchproxy/cli` in
the lockfile; a repo that carries the copy without the dependency has nothing
for dependabot to bump, and fails the stub's command if opted in.

`lockfix: gradle-verify` is for Gradle repos with dependency verification on
(`gradle/verification-metadata.xml`), where every Gradle dependabot bump
otherwise fails CI `Dependency verification failed` until someone regenerates
the file by hand. Its stub upgrades `kotlin-js-store/yarn.lock`, then runs
`./gradlew --write-verification-metadata sha256 --continue
<lockfix_gradle_tasks> -x test -x check` on ubuntu, adds the other-OS
host-tool checksums an ubuntu run cannot record (`host-tool-checksums`: aapt2,
kotlin-native-prebuilt, the Kotlin/JS node distribution), and pushes the
result back; `append-only-paths` makes the push job refuse any patch that
removes or changes an existing line of the metadata, and — because an
addition alone can loosen verification — any added line that is not a new
component, a new artifact, its 64-hex sha256, or a closing tag (so no
`<trust>` rule, `<also-trust>`, or second checksum for a listed artifact). A
refused patch leaves the PR red for a human, which is also what happens when a
Gradle wrapper bump rewrites the file's header. The stub assumes a Kotlin/JS
repo (it runs `kotlinUpgradeYarnLock`). A build task that fails
after resolution only warns, so a bump that breaks compilation still gets its
checksums and CI shows the real error. `lockfix_gradle_tasks` (fleet.json,
default empty) is the task list: **every Gradle task CI runs on Linux, plus any
property that widens resolution** — allotmint's `-Pallotmint.iosKlibs`, which
declares the iOS targets on Linux so their klibs are resolved and checksummed.
A task CI runs that the list omits leaves its graph unrecorded, and CI keeps
failing verification. It is a hard error for `gradle-verify` to have an empty
list, or for any other `lockfix` value to have one set.

Rollout tooling: `fleet.json` (per-repo parameters), `scripts/rollout.sh`
(stub-conversion PRs; `--check` reports drift without opening one, `--only
<stub>[,<stub>...]` narrows any mode to the named stubs, each named by
destination basename minus extension so it reaches files outside
`.github/workflows/` too — pass a list to sync several in ONE PR per repo
(the three repo-config stubs one at a time is three PRs per repo, 213 across
the fleet instead of 75) — prefer it for
single-template rollouts, since full regeneration reverts hand-edits, #76;
`--reason <text>` adds a "Why this change" section to the PR body — use it
whenever the motive lives here rather than in the consumer, or the reviewer
there sees a diff and no reason for it),
`scripts/update-ruleset.sh` (required-check rename). `fleet-drift.yml` runs
`--check` across the whole fleet daily and maintains one marker-tagged drift
issue, so a hand-edited stub or unrolled template change surfaces the day it
happens instead of during the next sweep.

The auto-review catches the hand-edit earlier, in the PR that makes it.
`scripts/stub-edit-check.sh` renders the repo from `fleet.json` and, if the PR
leaves a generated file different, the review adds a nit saying to record the
change here too. That turns a `pass` into a `warn`, so a same-repo PR still
arms and the follow-up issue carries the nit; a fork PR, which arms on `pass`
only, is held. If the check itself fails, the review goes ahead without it.

### Verifying a publish

`scripts/verify-publish.sh <repo>` compares a repo's `.release-please-manifest.json`
version to what is actually on npm (exit 1 tagged-but-not-published, 2 unknown,
0 in sync or nothing to check).

**A green tag is not a green publish.** release-please cuts the tag and creates
the GitHub Release in one job; npm publish is a separate one. When it fails the
repo looks released from every angle except the only one a consumer sees —
`ofw-mcp` shipped v2.6.0, v2.6.1 and v2.6.2 that way with npm sitting on 2.5.0,
and nothing was red.

Not yet on a schedule — see the note under Labels.

### Labels

`labels.json` is the fleet's canonical label set and `scripts/ensure-labels.sh
<repo>` applies it (`--check` reports drift, exit 1). `rollout.sh` calls it, so
every rollout keeps a repo's labels true.

Two families, both load-bearing and both failing **quietly**:

| family | what breaks when one is missing |
| --- | --- |
| pipeline (`ready-to-merge`, `release-ready`, `auto-review-followup`, …) | the workflow that wanted it does not error — it just does not find it |
| release-notes (`enhancement`, `bug`, `refactor`, `ci`, …) | `.github/release.yml` categorises by label, so the category is valid, real, and matches nothing; those PRs land in "Other Changes" |

The audit that prompted this found **0 of 81 repos fully correct**: 169 missing
labels and 168 wrong colours. `refactor` was absent from 36 repos, `ci` from 8;
`test` existed in 11 different colours and `ci` in 12. **Every colour is unique across both families**, and hue carries meaning:
amber is `release-ready` alone, purples are review, reds darken from `bug` to
`security`, blues are informational. That is not cosmetic — `fbca04` was worn
by `release-ready`, `auto-review-followup` and `ci` at once, so on a PR list an
automation state and a changelog category were the same swatch, and `test` was
a pale blue indistinguishable from `refactor`. Colours are **not** chosen to
minimise churn: `ensure-labels.sh` rewrites every label on every repo
regardless, so plurality buys nothing operationally and a legible palette is
worth more. The exceptions are `enhancement`/`bug`/`documentation` (GitHub
defaults) and `dependencies`/`github_actions` (Dependabot defaults), kept
because fighting those conventions costs more than it buys. The `--check`
comparison is case-insensitive, because the same label exists as both `FBCA04`
and `fbca04` and rewriting 71 repos to change nothing is not drift.

`feature`/`fix` were dropped from `release.yml`: they were aliases for
`enhancement`/`bug` and existed in 2 of 81 repos, so the categories they fed
matched almost nothing.

**Neither `ensure-labels.sh --check` nor `verify-publish.sh` runs on a
schedule yet.** `fleet-drift.yml` sweeps `rollout.sh --check` only, so a repo
whose stubs match `fleet.json` is reported healthy however wrong its labels or
its published version are. Wiring both into that sweep was attempted and
reverted: the added checkers need an exit-code escalation (1 beats 2; a MISSING
checker exiting 127 must read as unchecked, never healthy) and the first
attempt broke four existing cases in `fleet-drift.test.sh` for a cause not yet
found. Both scripts work standalone in the meantime.

`scripts/labels.test.sh` pins the contract nothing else checks — **every label
`release.yml` categorises by must exist in `labels.json`**. If they drift
apart the only symptom is a changelog section that stays empty forever. It
also asserts no workflow defines a colour for a label `labels.json` already
owns, since `followup-orphan-sweep.yml` creates `orphaned-followup` on demand
and two definitions would mean the colour depends on who reached the repo
first.

### Apple signing actions

Four composite actions for the TestFlight / App Store Connect / Developer ID
jobs, all of which run on the org's one shared, non-ephemeral self-hosted Mac.
Each keeps its bash in a sibling `.sh` that `scripts/apple-actions.test.sh`
runs against stub `security` and `asc`.

- `apple-build-number` — `run_number*100 + run_attempt` (override with
  `build-number`), plus an optional `marketing-version` normalised to `X.Y.Z`.
- `apple-signing` — job-scoped keychain (random password, prepended to the
  user search list, default/login keychains untouched), `.p12`s imported with
  `-T` for named tools (never `-A`), profiles by ASC id or base64 env var
  installed by UUID and recorded only if this job created them, the ASC key as
  a job-local `.p8` with `ASC_BYPASS_KEYCHAIN` + an empty job-local
  `ASC_CONFIG_PATH`, and `DEVELOPER_DIR`. Secrets are read from env vars the
  inputs **name** (defaults: `DIST_CERT_P12_B64`/`DIST_CERT_PASSWORD`,
  `ASC_KEY_ID`/`ASC_ISSUER_ID`/`ASC_PRIVATE_KEY_B64`), because a composite
  action has no `secrets` context — map them on the step's `env:`.
- `apple-signing-cleanup` — the other half. Composite actions have no post
  step, so it must be the job's **last** step, under `if: always()`. Restores
  the search list (keeping entries someone else added mid-job), deletes the
  keychain, removes only the recorded profiles, and never fails the job.
- `asc-upload` — `asc publish testflight` for an `.ipa` or `.pkg`; `group:
  internal` attaches to every internal beta group, blank uploads only. Checks
  the runner's asc supports every flag before uploading.

```yaml
    runs-on: [self-hosted, macOS]
    steps:
      - uses: actions/checkout@v7.0.1
      - id: ver
        uses: chrischall/workflows/.github/actions/apple-build-number@main
        with:
          marketing-version: ${{ inputs.marketing_version }}
      - uses: chrischall/workflows/.github/actions/apple-signing@main
        env:
          DIST_CERT_P12_B64: ${{ secrets.DIST_CERT_P12_B64 }}
          DIST_CERT_PASSWORD: ${{ secrets.DIST_CERT_PASSWORD }}
          ASC_KEY_ID: ${{ secrets.ASC_KEY_ID }}
          ASC_ISSUER_ID: ${{ secrets.ASC_ISSUER_ID }}
          ASC_PRIVATE_KEY_B64: ${{ secrets.ASC_PRIVATE_KEY_B64 }}
        with:
          profile-ids: |
            4322ZZ3WLW
      # ... archive + export using $ASC_PRIVATE_KEY_PATH etc. ...
      - uses: chrischall/workflows/.github/actions/asc-upload@main
        with:
          app-id: "1234567890"
          ipa: build/App.ipa
          group: internal
      - if: always()
        uses: chrischall/workflows/.github/actions/apple-signing-cleanup@main
```

### Google Play deploy

`play-deploy` is one composite action for the nullnet apps' `deploy-play.yml`
(allotmint, curtaincall, encore, mcp-host-app). It decodes the shared upload
keystore and the Play service account under `$RUNNER_TEMP`, resolves the
versionCode, runs the bundle task, refuses an unsigned bundle, runs an
optional `verify-command`, uploads the `.aab` as an artifact **before**
publishing (Play refuses API uploads until a first bundle goes up by hand, so
a failed first run's artifact is the bootstrap route), publishes, and removes
every signing file under `if: always()` as its own last step. Its bash is
`deploy.sh`, tested by `scripts/play-deploy.test.sh` against a stub
`./gradlew`.

It is an action, not a reusable workflow, because each repo keeps parts of
the job that differ: the runner (ubuntu or the self-hosted Mac), the
`google-play` environment gate and ref guards, JDK / Android SDK setup, and
tests, which need no secrets and run before it.

- **Secrets** are read from env vars the inputs **name** (defaults
  `PLAY_UPLOAD_KEYSTORE_JKS_B64`, `PLAY_UPLOAD_KEYSTORE_PASSWORD`,
  `PLAY_UPLOAD_KEY_PASSWORD`, `PLAY_SERVICE_ACCOUNT_JSON_B64`; alias
  `encore-upload`). Map them on the step's `env:`. Passwords reach only the
  Gradle processes, never `$GITHUB_ENV`.
- **`signing: env`** gives Gradle `UPLOAD_KEYSTORE_PATH` /
  `UPLOAD_KEYSTORE_PASSWORD` / `UPLOAD_KEY_PASSWORD` / `UPLOAD_KEY_ALIAS`
  (allotmint, curtaincall). **`signing: properties`** writes a
  `keystore.properties` with `upload-keystore.jks` beside it, at
  `properties-file` (default under `$RUNNER_TEMP`), optionally announced
  through `properties-env` (encore: `properties-file:
  android/keystore.properties`; mcp-host-app: `properties-env:
  MCPHOST_KEYSTORE_PROPERTIES`).
- **versionCode**: `version-code-scheme: run-attempt` (`run_number*100 +
  run_attempt`, the default) or `run-plus-1000` (encore's and mcp-host-app's
  current sequence). Keep each repo on the scheme it has: Play rejects a
  versionCode at or below any it has seen. Passed as
  `-P<version-code-property>` (encore and mcp-host-app: `androidVersionCode`);
  `version-name` is passed only when given.
- **Publish**: `upload-google-play` (the standard: `r0adkll/upload-google-play`
  with `package-name`, `track`, `status`, `mapping-file`), `gradle` (the
  repo's gradle-play-publisher `publish-task`, whose track is set in its
  `play {}` block), or `none`.

```yaml
    runs-on: [self-hosted, macOS]
    environment: google-play
    steps:
      - uses: actions/checkout@v7.0.1
      # ... JDK, Android SDK, tests ...
      - uses: chrischall/workflows/.github/actions/play-deploy@main
        env:
          PLAY_UPLOAD_KEYSTORE_JKS_B64: ${{ secrets.PLAY_UPLOAD_KEYSTORE_JKS_B64 }}
          PLAY_UPLOAD_KEYSTORE_PASSWORD: ${{ secrets.PLAY_UPLOAD_KEYSTORE_PASSWORD }}
          PLAY_UPLOAD_KEY_PASSWORD: ${{ secrets.PLAY_UPLOAD_KEY_PASSWORD }}
          PLAY_SERVICE_ACCOUNT_JSON_B64: ${{ secrets.PLAY_SERVICE_ACCOUNT_JSON_B64 }}
        with:
          package-name: app.nullnet.encore
          track: ${{ inputs.track || 'internal' }}
          status: ${{ inputs.status || 'completed' }}
          signing: properties
          properties-file: android/keystore.properties
          version-code-scheme: run-plus-1000
          version-code-property: androidVersionCode
          gradle-flags: --no-daemon
          mapping-file: android/build/outputs/mapping/release/mapping.txt
          verify-command: android/scripts/verify-minified-serializers.sh "$AAB_PATH"
          app-name: Encore
```

### Repo-config templates (outside `.github/workflows/`)

Three of the fleet's config files are not workflows, and until they were
templated nothing rendered them — so they drifted in the dark, with no
`--check` and no daily sweep watching:

| file | before | shape of the drift |
| --- | --- | --- |
| `.github/dependabot.yml` | 72 repos, 17 variants | mostly a missing trailing newline, `vitest` vs `"vitest"`, and **three repos carrying three differently-worded comments about the same bug** |
| `release-please-config.json` | 79 repos, **78 unique copies** | JSON whitespace — but 8 repos had drifted to **no `changelog-sections` at all**, i.e. no release policy |
| `.github/release.yml` | 36 repos | simply **absent from 45** |

The stage rollout.sh builds is therefore repo-shaped rather than a flat bag of
workflow files: every mode walks it with `find`, and `--check` derives the
contents-API path from the same repo-relative path. A file staged flat would
have landed in `.github/workflows/`, where neither dependabot nor
release-please would ever look — a rollout that reports success and changes
nothing.

**Choosing `dependabot`**: by the repo's BUILD MANIFEST, not by what it
happens to have. `npm` for a root `package.json`, `gradle` for a root
`build.gradle(.kts)`, `swift` for a root `Package.swift`, `uv` for a root
`pyproject.toml` with a committed `uv.lock`, `actions` only when there is
none of those. The initial
classification was a one-time heuristic that checked for `package.json` and
fell through to `actions` — which silently gave `encore` and
`aikidsbook-backend` an actions-only config despite root `build.gradle.kts`,
leaving every Kotlin/AGP/Compose dependency untracked. The same fall-through
left `apple-swift-mcp` and the three `swift-*-automation` packages on
`actions` with SwiftPM dependencies, and `outlook-to-pdf` with a uv project
(fleet-audit#360, #640). A wrong value here is invisible: the config is valid
and dependabot simply watches nothing.

**`ci` and `release` modes.** `ci`: `standard` renders `ci.yml` (the
`reusable-mcp-ci.yml` stub, with `build_command`/`test_command`) and
`ci-fork-status.yml`; `swift` renders `ci.yml` from `templates/ci-swift.yml`, a
gated SwiftPM build/test/lint on the shared self-hosted Mac that skips fork PRs
outright (so no `ci-fork-status.yml`), tuned by `swift_timeout` and
`swift_lint_command` (empty drops the lint step); `custom` renders no CI stub
and `none` means the repo has no gated CI at all, which `update-ruleset.sh`
reads as "require no `ci-gated` status" — so a repo whose CI is ungated
(nullnet's `check.yml`) stays `none`, because `custom` would require a status
nothing posts. `release`: `mcp` renders the MCP release stub (`mcp-publish`
with skill/.mcpb/registry/ClawHub); `library` renders
`templates/release-please-library.yml`, the same reusable release-please plus
an npm-only `mcp-publish` publish job that runs `test_command`, waits until npm
serves what it published (`wait-for-npm`, fatal there) and is bound to main,
with `publish_environment` naming the GitHub environment when the package's npm
Trusted Publisher requires one; `custom` and `none` render nothing (`custom`
when the repo keeps a hand-written release workflow). An unknown value of
either is a hard error.

Two npm publishers stay `release: custom` on purpose. **fetchproxy** publishes
five `@fetchproxy/*` workspaces in dependency order with `npm ci
--ignore-scripts` behind the `npm-publish` environment, rewrites cross-package
caret ranges on every release PR (`sync-cross-deps`), and ships release
candidates to the `next` dist-tag from a separate dispatch workflow; the
library stub covers none of that, and `mcp-publish` publishes workspaces in
`npm query` order with scripts on. **mcp-host** publishes only `packages/cli`
without installing anything (the composite always runs a root `npm ci` + build
beside the OIDC identity) and sequences two deploys in the same workflow.
mcp-utils stays `ci: custom`: it depends on the MCP server SDK and ships two
non-server bins, which the standard CI's confirm-gate and fs-confinement lints
reject as an ambiguous server bin.

`fleet.json` keys: `lockfix` (`npm`|`gradle`|`gradle-verify`|`fpx-setup`, or empty; see
the lockfix section above), `lockfix_gradle_tasks` (`gradle-verify` only),
`dependabot` (`npm`|`gradle`|`swift`|`uv`|`actions`|`none`),
`dependabot_ignore` (a fragment name, see below), `dependabot_groups` (a
fragment name, see below), `dependabot_extra`
(comma-separated `<ecosystem>:<directory>`, see below),
`dependabot_extra_ignore` (comma-separated `<ecosystem>:<fragment>`, see
below), `release_config`
(`mcp`|`none`), `release_notes` (`on`|`none`), `package_name`, `release_type`,
`version_files` (comma-separated), the optional release-please keys
`bump_minor_pre_major`, `initial_version`, `include_v_in_tag`,
`include_component_in_tag`, `swift_timeout` and `swift_lint_command` (`ci:
swift`), `publish_environment` (`release: library`), and `ruleset_audit`
(empty or `branch-cleanup`; read by `update-ruleset.sh` only).

**An empty optional release-please key means the key is ABSENT from the
rendered config, not defaulted.** That distinction is load-bearing:
`bump-minor-pre-major` is a per-repo choice, so a sync must never flip it:
dropping it from a pre-1.0 repo makes its next breaking change bump 0.x
straight to 1.0.0, a major nobody chose (encore-ios #39), and adding it holds
back a major the repo chose (22 repos dropped it on 2026-09-20, #294). Three repos leave
`include-*-in-tag` unset and two of those tag as `<name>-v<version>`; writing
an explicit value where there was none could change the tag scheme, and
release-please finds the previous release *by tag*.

**A repo-specific `ignore:` block is a fragment, not a reason to opt out.**
`templates/fragments/dependabot-ignore-<name>.yml`, selected by
`dependabot_ignore`. `curtaincall` (a permanent javax-namespace JAXB hold) was
opted out of the dependabot template purely to protect one block — which also
cost it the vitest pin and every future fix. The splice marker is a *comment* line: a bare `__X__` at
column 0 renders to a top-level scalar and breaks the template parse, the same
shape as the placeholder that took out two repos' release workflows. An
unknown fragment name is a hard error, because the quiet failure is a config
that looks right and has simply lost the hold.

**A manifest below the root is `dependabot_extra`, not a hand edit.**
`dependabot` picks the ROOT ecosystem; `dependabot_extra` adds further
directories as `<ecosystem>:<directory>` pairs. `curtaincall`
(`npm:/web,npm:/ops/uptime-worker`) and `allotmint` (`npm:/web`) are gradle
repos with Next.js/Worker apps beside the KMP build; with one ecosystem per
repo their npm projects got no Dependabot updates at all, and allotmint's
`next` sat two critical advisories behind (#307).

All extras of one ecosystem render as **one** update entry with
`directories: [...]`, from `templates/fragments/dependabot-extra-<ecosystem>.yml`,
spliced in before the github-actions entry. Dependabot groups never span update
entries, so one entry per directory sent curtaincall the same vitest,
typescript and `@types/node` majors twice; a group inside one multi-directory
entry is one PR "across N directories". An extra in an ecosystem the template
already has (the root one, or `github-actions`) merges into that entry instead,
its `directory: /` becoming `directories: [/, ...]` — and so it inherits that
entry's `dependabot_ignore` hold. A separate extra entry does not: a hold is
written for one ecosystem. The npm fragment carries the root template's
`fix`/`chore` prefixes, groups and exact-name vitest pin.

A repo-specific GROUP is `dependabot_groups`: it splices
`templates/fragments/dependabot-groups-<name>.yml` in as the first group of the
root entry. Placement is cosmetic: dependabot hands a dependency to the MOST
SPECIFIC matching group (see `templates/dependabot-npm.yml`), so a fragment
must name its dependencies EXACTLY — a wildcard scores ~100 and loses to the
unpatterned `gradle-dependencies` (500); encore#251 lost SKIE that way. Only a
template carrying the `# __DEPENDABOT_GROUPS__` marker accepts one (gradle
today); anything else, or an unknown name, is a hard error. `encore`
(`skie`) keeps SKIE in a PR of its own: SKIE disables itself off a Mac, so the
ubuntu lockfix can never pin a SKIE bump, and that PR is the one that needs a
Mac regeneration (mcp-host-app#424).

A hold on a separate extra entry is `dependabot_extra_ignore`: `<ecosystem>:<name>`
splices the same `templates/fragments/dependabot-ignore-<name>.yml` shape into
that ecosystem's extra entry. `curtaincall` and `allotmint`
(`npm:next-lint-peers`) hold their Next.js apps below TypeScript 7, which
typescript-eslint cannot load yet (curtaincall#375, allotmint#389). The hold covers every directory in the entry, so write it to
spare the ones it does not concern — `next-lint-peers` holds `typescript` by
major rather than by ceiling because the uptime worker in the same entry
already runs 7. And hold only what is still unloadable: the fragment also held
ESLint 10 until curtaincall#402 worked around the plugin crash, and the
leftover ceiling then kept 10.x patches out of /web. Hard errors: no `<ecosystem>:` prefix, an unknown
fragment, the same ecosystem twice, and an ecosystem with no separate extra
entry (a hold on the root entry, or on extras merged into it, is
`dependabot_ignore`).

Hard errors, because the quiet failure is a valid config that never looks in
the directory that needed it: an ecosystem name that is not `^[a-z-]+$` or has
no fragment (only `npm` does today), a directory that is not an absolute repo
path or contains a `..` segment, a duplicate of the template's own `/` entry,
and the same pair listed twice. Repos without the key render byte-identically:
the `# __DEPENDABOT_EXTRA__` marker is deleted.

**Every update entry batches its majors and its security fixes.** Majors stay
out of the minor/patch groups (a major is never a drive-by merge) but get
groups of their own rather than none — before, each major was its own PR and
curtaincall's first multi-directory run opened 11. npm has `production-majors`
and `dev-majors` (split by dependency type so the prefix stays `fix`/`chore`),
gradle, swift and uv `majors`, github-actions `actions-majors`. Swift and uv
split by update type alone: dependabot documents `dependency-type` groups for
neither, and swift has no `prefix-development` either, so every swift bump is
`fix`. The `vitest` group still
wins vitest and `@vitest/coverage-v8` majors: its exact names score 1000
against a pattern-less group's 500. Every entry also has a `security` group
(`applies-to: security-updates`, `patterns: ["*"]`) so a same-day advisory
batch is one PR; every other group omits `applies-to` and so stays
version-updates only. `scripts/validate-render.rb` asserts all of this for
every repo in `fleet.json`. There is deliberately no `cooldown`.

**`none` renders NO FILE, not an empty one.** That is the escape hatch for a
config that is deliberately bespoke, and it exists so a regeneration cannot
quietly revert a hand-written reason (#76). Two repos use `dependabot: none`
today — `StoryMint` (per-target Swift package directories) and `PassMint` (a
worker-only npm directory); `curtaincall` was moved off it onto a
`dependabot_ignore` fragment, and `gogcli-mcp` onto the stock config. Twenty-one repos set
`release_config: none` — their `extra-files` stamp versions into monorepo
paths the shared template does not have — and `gogcli-mcp` sets
`release_notes: none` for a `⚠️ Required gogcli version` category keyed on a
`gogcli-bump` label that means nothing in the other 80 repos.

`package_name` is **not** derivable from the repo name: **16 of the 60**
templated repos publish under a scoped `@chrischall/<name>`. (The repos whose
published name differs entirely — `gogcli-mcp-monorepo`,
`opencode-m365-copilot` — are bespoke monorepos that set
`release_config: none`, so they never reach this template at all.) An unset one
used to render `"package-name": ""`, which release-please accepts and then tags
as an empty component, so rollout.sh now fails loudly instead.

`--only` names the **destination basename**, not the template filename:
`.github/release.yml` is `--only release`, even though it renders from
`templates/release-notes.yml`. `rollout.test.sh` asserts that every
`--only <name>` a template recommends in its own header actually resolves — a
wrong instruction there is cheap now and expensive once it has rendered into
81 repos.

**Registering a repo does not back-fill the templates it missed.** A
`fleet.json` entry enrols a repo in every rollout from that day FORWARD; every
template that landed before it stays absent, because nothing replays past
rollouts. So a newly registered repo needs a `scripts/rollout.sh <repo>
--execute` sweep as well as its entry — the entry alone is half the job, and
the half that is missing is silent.

`myatriumhealth-mcp` is the worked example (#221). It was registered on
2026-09-03; `ci-fork-status.yml` had landed on 2026-08-30 and been rolled out
four days earlier, so the repo never received it. The registration PR's own
message — "without this entry the repo silently misses every fleet-wide
rollout" — was true and still left the gap, because it describes the future
tense only. The cost was concrete rather than cosmetic: `ci-gated` is a
REQUIRED status check there, and a fork PR cannot post it (GitHub caps
`GITHUB_TOKEN` to read-only for `pull_request` runs from a fork), so every
external contribution to that repo was unmergeable without a maintainer
hand-posting a status. Nobody noticed because nobody had opened one.

The daily drift sweep is what caught it, one day later, which is the sweep
working as designed — but it is a net, not a step. Roll the stubs out when you
register.

`scripts/new-repo.sh <owner/repo>` is the step. With no mode it prints the
order. `--files <checkout>` writes the generated files and refuses to overwrite
one that differs, `--settings` applies labels, merge settings and the ruleset,
`--npm` (the owner, in a terminal) creates the npm package and its trusted
publisher so that 0.1.0 is published by GitHub Actions, and `--check` reports every gap and exits 0 only when there are none (2 means
something could not be checked, which is not a pass).
Design: `docs/superpowers/specs/2026-06-12-fleet-reusable-workflows-design.md`.

`docs/fleet-conventions.md` is the canonical home for the technical conventions
the MCP repos share — publishing constraints, bundling and `.mcpb` rules, stdio,
versioning guards, write-verification, transport archetypes, testing traps. Link
to it from a repo's `CLAUDE.md` instead of copying a section into it.
