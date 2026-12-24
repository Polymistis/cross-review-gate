# cross-review-gate

**Windows / PowerShell.** See [VERSION](VERSION) for the current package version.

Version 3.2.6 accepts the literal `<runtime-store>\launcher.ps1` in the matching
discovery sections of `AGENTS.md` and `CLAUDE.md`. Existing absolute launcher
paths remain valid for the corresponding installation. See
[central deployment](docs/central-deployment-v1.md#prepare-the-first-project-attachment)
for adoption on another computer.

For an urgent GitHub update during review, see
[Operator publication](#operator-publication).

Version 2.7 supplies a read-only central launcher and an installation-managed
local gate host. Project operations use independent project locks and retain
review and recovery state in the project. Normal sandboxed sessions need no
permission exception or writable access to the central installation. See
[sandbox execution](docs/sandbox-execution-v1.md).

Version 2.4.1 fixes pushes from attached projects under Git for Windows.
Version 2.4.2 states the code unit-test ban to reviewers in the operator's
global wording. Version 2.4.3 fixes Stage, Open and Commit refusals when the
gate starts from a project subfolder. Version 2.4.4 moves the warn-only stall
heartbeat into one shared `scripts/review-liveness.psm1` module that trusted
review copies carry beside the wrappers. Portable archives
now ship an explicit operator document list.

Version 2.5 keeps the code unit-test ban as the default and lets a centrally
attached project loosen it through reviewed `unit-tests` records in
`.crg-project/project.conf`: while the project is in prototype mode, or under
named folders. Reviews apply the scope the preceding approved configuration
selects.

Version 2.6 keeps review findings. These features belonged to the ordinary
(not paired) Codex and Claude reviews, which 2.12.0 removed: a passing
review added its QUALITY and NOTE findings as tasks in the per-user
`TASKS.md` (removed in 2.8.0), and the retry of a blocked staged review
needed a remediation record first. A passing review's findings are not
shown to any later review; blocked rounds were shown to a later staged
review of the same working tree and HEAD. Identity decisions and comparisons of outside field values (verdict
and record fields, Git output, paths) are ordinal rather than by culture;
the Codex wrapper's `-ReasoningEffort` and
the launcher's `-AuthoringAgent` keep `ValidateSet` binding (a culture
match) and are then mapped ordinally to the exact listed spelling, and
2.6.0 still found verdict lines with culture matches. The
bootstrap changed; take its hash from the release record.
Version 2.6.1 accepts a verdict line only in its exact form at the start of
its line, in the review hosts as in the log readers, and refuses near-miss
severity prefixes in any culture; reaches the follow-up index, its lock and
the seal records only through the held logs folder Git names, with one
PowerShell promoter for the commit and merge gates; shows skipped
housekeeping on a passing gate; and reads non-ASCII Git paths and reference
names as Git reports them. Its PowerShell entry points put back the console
code pages they change; the hook's promoter child leaves that to the commit
wrapper. The bootstrap changed again; take its hash from the release record.
Version 2.6.2 has the hook's promoter child put back the console code pages
itself, so a gated commit no longer
leaves the console on UTF-8; has bootstrap raise a console code-page
failure around a Git call to its caller, whose recovery puts back a gate
file moved aside during install, instead of ending the run; has the
isolated Git helpers of bootstrap and the project-values renderer confirm a
Git child's exit after any failure before releasing it, and raise a failed
console input code-page restore only after that exit; stops the worker
audit on a failed UTF-8
switch instead of reporting misdecoded commit subjects; names the author
lint's console failures; makes every inline native-type compile stop on
failure; and drops an uncalled bootstrap function. The bootstrap changed
again; take its hash from the release record.
Version 2.6.3 has bootstrap's blob reader enforce its byte bound while
reading, confirm its Git child's exit after any failure, and return an
empty blob as bytes, so an empty tracked `.gitattributes` is verified
rather than refused; gives the central runtime's Git cleanup its bounded
wait even when stopping the child fails; refuses an install whose
custody-artifact exclude file cannot be located instead of continuing
without its patterns; and has every copy of the console code-page helper
refuse a loaded helper type that lacks a member it calls. The bootstrap
changed again; take its hash from the release record.
Version 2.6.4 has bootstrap's and the commit wrapper's path and reference
captures read Git output as bytes and decode it as UTF-8 instead of
switching the shared console's output code page for each call, so a run
killed during one of them no longer leaves that code page changed (Git
input setup and the review wrappers still switch console encodings and put
them back in a `finally`); holds the default pre-commit dispatcher open with
shared reads from its hash check until `git commit` returns; bounds the
captures of bootstrap's Git output helpers (the path and reference capture,
the blob readers and the isolated Git process, whose every caller now has a
stdout limit), the commit wrapper and the central status, object batch,
retention and renderer Git helpers, refusing one that
overflowed, and keeps the namespace pins of retention and the related
owners when a Git child's exit cannot be confirmed; and runs the follow-up
promoter in a hidden console of its own, showing its output as Unicode on a
console without changing the committer's code pages. The bootstrap changed
again; take its hash from the release record.
Version 2.6.5 switches console encodings only inside the running process,
never on the console window it shares with the invoking shell, so a killed
run leaves that console as it was (Git input setup, the review wrappers,
author-lint, the merge gate and the worker audit); in the central status,
object-batch and retention runners, the attribute-neutral diff runner and
the merge gate's identity runner, confirms that a failed Git child
has exited and every holder of its output pipes has closed them before
anything it uses is released, keeping the index copy, history control file, admission owners,
private initialization pins, attribute-neutral context and the launcher's runtime
owners when that cannot be shown; and bounds the remaining Git captures (the
project-mode declaration, the reviewed tree listing, the attribute-neutral
runner's errors, the merge gate's identity runner and the claude version probe)
and the waits for the attribute-neutral and identity runners to exit.
The bootstrap changed again; take its hash from the release record.
Version 2.6.6 extends that confirmation to bootstrap's identifier capture,
blob reader and isolated helper, the renderer's Git helper and the commit
wrapper's path capture. A failed Git child that cannot be confirmed ended is
raised as uncertain instead of being released; from then on the process
keeps, until it ends, the private attribute contexts, the renderer's
scratch and pins, and everything the bootstrap and renderer top-level
cleanups would otherwise release, and a refused cleanup reports the
original failure. `Read-CrgGitBytes` and the claude version probe bound
their waits for the process to exit and keep, rather than dispose, a
process still running after them, together with the checkout folder holds
and TASKS.md index guard released after it; `Read-CrgGitBytes` still
decides a failed read from the root's exit alone. The bootstrap changed
again; take its hash from the release record.
Version 2.6.7 shortens the central discovery section in each attached
project's `AGENTS.md` and `CLAUDE.md`.
The bootstrap did not change.
Version 2.6.8 lets an attached linked worktree move. Receipts identify a
linked worktree by the Git directory, which a move leaves in place, instead of
the recorded folder, and Open, Stage, Commit, Resume and PushCheck require
Git's back-link to name the current folder; after `git worktree move`, or a
manual move followed by `git worktree repair`, the worktree keeps working, and
an unrepaired move is refused with the repair command. Main checkouts,
`--separate-git-dir` repositories, absorbed submodules and the pre-activation
Attach paths still match the recorded folder. Operation-lock
refusals now report only what the Win32 error establishes. The bootstrap did
not change.
Version 2.6.9 documented approval-based launches from sandboxed agent sessions.
The discovery section gave the launcher command form, stated what
launcher commands write and which review providers receive the staged changes,
and tells a sandboxed agent to request approval to run each launcher command
outside the sandbox; packaged `docs/central-deployment-v1.md` (Agent sessions
and sandboxes) describes the limits. The operation-lock access-denied refusal
names the sandbox remedy. The bootstrap did not change.

The review-log age-prune of version 2.3, which 2.8.0 removed, never deleted
files without an operator-configured safe-delete tool.

Version 2.2 adds a shared machine-local runtime with project configuration and
separate private governance history. Software and local LLM work remain
subject to mandatory combined review; private instructions, plans and review
records stay outside public software history. Central deployment is
documented in [INSTALL.md](INSTALL.md) and
[central deployment](docs/central-deployment-v1.md).

A review gate that runs **independent AI agents in cross-review**:
when one agent authors a change, ANOTHER reviews it. The central
launcher publishes a submitted change only after its review passes, and
the private governance branch moves only through the launcher. Commits
made on the public branch outside the launcher are not reviewed; the next
launcher review covers only the submitted change: the proposed commit
message, the software change staged above the public tip and the private
governance change staged above the private branch tip
(`docs/central-publication-v1.md`). Findings are categorized into
BLOCKER / QUALITY / NOTE tiers with strict fail-closed semantics. Only
BLOCKER findings block (2026-07 severity contract): QUALITY findings
pass the gate as non-blocking findings; NOTE is informational. A passing
review shows its non-blocking findings to the session that submitted the
change, for that session to fix, keep as a task or drop;
the gate itself records none as work for a later session, and a passing
review's findings are not shown to any later review. PASS lines state
that a review covers the source diff only, not target execution or
deployment readiness, and a passing review also prints a reminder to
delete any task the change completes from `TASKS.md` and every other
task list once the change has landed, since task lists hold unfinished
work only (`docs/review-feedback-v1.md`).

This package contains the central launcher and its release-local
modules, the Codex, Claude and Gemini backend wrappers, the shared review
prompt template, an author-side mechanical pre-pass linter that the
launcher runs before review outside prototype mode, an audit protocol for the review surface itself, and a bootstrap
script that publishes releases into a central runtime store, installs
the store's launcher and activates a release.

## Why

Adversarial review of every commit catches real defects that single-
author iteration misses. Cross-review (one agent reviews the other's
work) preserves the adversarial property even when the project's
work is itself agent-driven — neither agent is reviewing its own
output, which tends to produce friendly self-reviews. The verdict
format pins the contract so any tool that produces compliant output
can be slotted in as a backend.

## Concepts

- **Backends**: `codex` (Codex CLI / `gpt-6.3-astra`), `claude`
  (Claude Code CLI / `claude-opus-5-6`) and `gemini` (Antigravity `agy`
  CLI / Gemini 4 Neon). Each can act as IMPLEMENTER (the committer) or
  REVIEWER (the gate). `$CrgReviewProviders` at the top of
  `scripts/paired-review-session.psm1` switches each REVIEWER on or off;
  Gemini is off. A change to the table takes effect with the next activated
  release. "Review schedule" in `docs/paired-review-input-v1.md` gives the
  reasoning effort of a review.
- **`-AuthoringAgent` names the IMPLEMENTER** (not the reviewer). The
  launcher's `-Commit` and `-Attach` take `-AuthoringAgent codex|claude|gemini`,
  and the runtime policy selects the reviewer among the providers that are
  switched on and are not the author; between two, the operation id that the
  gate draws at random picks one. The author's own provider reviews when no
  other one is on, after token exhaustion, and in a change to the schedule
  itself (the last two below). A resumed operation keeps its id and its
  schedule. No caller option selects or skips a provider.
- **One or two reviewers, by size**: a small change has one review leg. A
  large one has two legs that run at the same time, each a separate complete
  review of the whole candidate with its own closing question. A change to
  `scripts/paired-review-session.psm1`, which schedules the review legs, has
  two legs at any size, one preferring Codex and one preferring Claude. Every
  leg runs to its end and every leg must pass, so the author receives all
  findings of a round together. The limit and the providers are in "Review
  schedule" in `docs/paired-review-input-v1.md`.
- **Token-exhaustion fallback**: a wrapper exit 4 means
  POSITIVELY-IDENTIFIED token exhaustion (the wrapper recognized a
  CLI-owned limit signature and wrote a durable `.exhaustion.json`
  sidecar; anything ambiguous stays exit 3, fail-closed, never
  fallback-eligible). The review leg's next attempt then runs on the
  other of Codex and Claude, when that one is switched on, with the leg's
  question and its own reasoning effort.
  Cross-review is preferred; a fallback landing on the author's own
  provider is an internally recorded self-review accepted over a stalled
  gate. Routing is automatic and per operation. Provider identity and
  exhaustion remain in the durable verdict headers and sidecars. When no
  provider can produce a verdict, the gate fails closed.
- **Verdict contract**: every review emits per-category enumeration
  (8 categories: PLAN-DRIFT, SILENT-FAILURE, TOMBSTONE-OR-SHIM,
  CROSS-CRATE-CONTRACT, LOADER-OR-ASSET-EDGE, CONVENTION-ADHERENCE,
  TEST-QUALITY, DOC-VS-CODE-DRIFT) + a `VERDICT:` line
  (CLEAN / NON-BLOCKING / BLOCKED) + per-severity entries. Wrapper
  parses this and exits 0 (clean / NOTE-only / QUALITY-only — QUALITY
  is a non-blocking finding under the 2026-07 severity contract; exit 1 is
  RETIRED and treated as fail-closed by the gates), 2 (BLOCKER),
  3 (malformed / fail-closed), or 4 (positively-identified token
  exhaustion — fallback-eligible, see the token-exhaustion fallback
  above; a parent with no fallback support treats it like any
  unexpected code and fails closed). Verdict artifacts carry a
  `REVIEW-SEVERITY-CONTRACT: blocker-only` header line as the
  contract-era stamp.
- **Project mode (`PROJECT-MODE.md`)**: a repo MAY declare its
  lifecycle phase in a root `PROJECT-MODE.md` (`mode:
  prototype|stabilizing|shipped`, an optional campaign line required for
  `prototype`, and optional declared invariant surfaces — grammar and full
  doctrine in `docs/project-mode-doctrine-v1.md`).
  In prototype mode, the reviewer judges by the prompt template's section
  `## The setting`: one operator is the only user. Unfinished features alone
  warrant no finding. Ordinary product defects receive non-blocking feedback. Safety, security, privacy,
  damage beyond disposable prototype data, review and publication safeguards,
  explicit policy and declared invariants retain blocking protection; in
  prototype mode a race that needs unlikely timing is a NOTE.
  Review remains mandatory. The preceding approved mode governs each review.
  Code unit tests are banned by default, including on declared invariant
  surfaces; agent and reviewer instructions prohibit authoring, restoring,
  maintaining, or running code unit tests. Existing code unit tests and
  unit-test-only assets are removed through the applicable reviewed workflow.
  A centrally attached project's reviewed configuration can loosen the ban
  for prototype mode or named folders (`docs/private-governance-v1.md`). Live testing, manual
  checks, ordinary program runs, and functional validation remain permitted
  and important. Preserve production validation and verify through source
  inspection, builds, ordinary program operation, and functional validation.
  The campaign is review
  context and priority, never a work allowlist: unrelated work is judged
  against its own stated intent and cannot fail merely for not advancing
  the campaign. A declaration edit is ordinary reviewed configuration and
  may land beside other work; the declaration from the trusted state before
  the change governs that review, so the candidate never selects the rules
  used to judge itself. A grammar-invalid governing declaration of at most
  16 MiB selects `shipped` defaults, reported in the review's injected
  project-mode block, rather than blocking project work; a larger file is
  refused.
  Outside prototype mode, completion is argued with
  the evidence contract (date + command + observed output + named
  revision per citation; build output, captured ordinary operation, and
  functional validation), not with test volume or banned code
  unit-test execution.
- **Trust boundary**: the wrappers materialize a read-only snapshot
  of the reviewed source into `REVIEW_SRC/` under a fresh per-run scratch
  root under `%TEMP%` (`crg-review-<random>/reviewroot/REVIEW_SRC/` for the
  Codex wrapper, `crg-claude-review-<random>/reviewroot/REVIEW_SRC/` for the
  Claude wrapper) and run the reviewer with locked-down tool access.
  Reviewed-tree CLAUDE.md / AGENTS.md cannot influence the reviewer.

## Prerequisites

- Windows + Windows PowerShell 5.1 (`powershell.exe`).
  The wrappers are PowerShell; porting to bash is not in this package.
- Git 2.41 or later — bootstrap's source-publication provenance proof requires
  the global `--attr-source=<tree>` option on `check-attr` and on
  `hash-object --path --stdin`. Bootstrap runs behavioral probes for both
  commands and refuses publication when either capability is absent.
  The launcher's evidence diffs also pin `--no-relative`
  (available since Git 2.28)
- [Codex CLI](https://github.com/openai/codex) installed and
  authenticated with access to GPT-6.3 Astra, AND
- [Claude Code CLI](https://claude.com/claude-code) 2.1.354 or later
  with an active subscription that includes Opus 5.6, installed and
  authenticated. Each reviews the changes of the other, and after exhaustion
  of the other its own. The Claude wrapper requires
  restricted mode and refuses missing, malformed, or older version output
  before launching a review
- Each backend can run review; the audit protocol references
  the backends' wrappers and the shared prompt template

## Install

Installation uses the central runtime launcher. [INSTALL.md](INSTALL.md)
summarises the steps and [central deployment](docs/central-deployment-v1.md)
is the procedure: an operator publishes or imports an approved release into a
machine-local runtime store with `bootstrap.ps1`, installs the store's stable
launcher once, activates the release, and attaches each project with the
launcher's `-Attach`.

## What a project prepares before Attach

The formats and the procedure are in "Prepare the first project attachment" of
`docs/central-deployment-v1.md`.

1. **`.crg-project/project.conf`** — reviewer policy, the optional
   consistency document, private paths and document roles.
2. **Project values in root `CROSS-REVIEW-VALUES.md`** — actual
   `project-context`, `project-hazards`, and `scoped-authority` bodies in the
   three-block grammar of `docs/install-values-v1.md`. Hazard examples use
   SYMBOL ANCHORS (the function / type / system name), not bare
   `file.ext:NNN` line numbers.
3. **The central discovery section** in both `AGENTS.md` and `CLAUDE.md`.
4. **The private plan** the discovery section names (`PLAN.md` by default),
   with a `role` record in the configuration.
5. **`PROJECT-MODE.md`** — the project's mode declaration, prepared as that
   section describes.

## Operator publication

Run `scripts/operator-push.ps1` from a trusted source checkout in a fresh
PowerShell console. This operator command has no launcher switch. Sessions
still require review for every gate landing. Console confirmation prevents
an unattended pipe from approving a push. The console does not authenticate
the person at the keyboard. GitHub credentials and branch rules still apply.

Example paths for a local installation and an attached project follow.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File 'E:\src\cross-review-gate\scripts\operator-push.ps1' -TargetRepo 'E:\src\project' -PushFrom 'E:\src\project-publisher' -Publish
```

- Select the attached `main` checkout with `-TargetRepo`. The push hook
  waits for up to three minutes while a gate operation captures or lands a
  change there. The review between the two does not block the hook; only a
  first attachment and Resume do. For those, use `-PushFrom` with an idle,
  already attached worktree of the same repository, whose gate lock is
  independent.
- Omit `-Publish` for a read-only preview. Both worktrees need the same
  GitHub fetch and push URL on `origin`. Local `main` must already contain
  GitHub `main`. Fetch and integrate any missing commits first. Publication
  uses a normal fast-forward push of the displayed commit to `main`.
- Check the destination, commit and change summary before typing
  the confirmation. Only committed local `main` goes to GitHub.
  Staged edits and uncommitted files under review stay local.
  A failed connection can leave the remote outcome unknown. Check GitHub
  before retrying.

## Layout

```
cross-review-gate/
├── README.md              (this file)
├── INSTALL.md             (installation summary)
├── VERSION                (authoritative package version consumed by bootstrap)
├── bootstrap.ps1          (central runtime publication, launcher installation and activation)
├── .gitignore             (ignores logs/)
├── .gitattributes         (named checkout contracts for rendered-value surfaces)
├── scripts/
│   ├── central-launcher.ps1           (stable launcher, installed into the runtime store)
│   ├── *.psm1                         (release-local launcher operation modules)
│   ├── review-common.ps1              (shared review implementation the wrappers dot-source)
│   ├── codex/
│   │   ├── auto-review.ps1            (Codex backend review wrapper)
│   │   └── review-prompt-template.md  (shared prompt with rendered project values)
│   ├── claude/
│   │   └── auto-review.ps1            (Claude backend review wrapper)
│   ├── gemini/
│   │   ├── auto-review.ps1            (Gemini backend review wrapper)
│   │   └── search-mcp.ps1             (read-only file server for the Gemini reviewer)
│   └── shared/
│       └── author-lint.ps1            (author-side mechanical pre-pass linter)
├── docs/
│   ├── audit-protocol.md              (periodic review-surface audit)
│   └── ...                            (additional product contracts and design
│                                       documents, not exhaustively
│                                       listed here)
└── examples/
    └── project-hazards-example.md     (illustrative hazards for a fictional file importer)
```

## Status / scope

For redistribution, see
the **Before redistributing this package** checklist in
`docs/audit-protocol.md` — search for your identifiers in all
case/separator variants before shipping.

Sub-features documented in `docs/audit-protocol.md` reference some
project-specific paths (such as PLAN.md) as illustrative
examples; the audit protocol is the section most likely to need
adaptation to your project's actual documentation structure.
