# Project-mode doctrine v1 — review configuration

`PROJECT-MODE.md` tells a reviewer how to evaluate a repository at the
current lifecycle stage. The declaration is review configuration. It is
not a work permit, a task allowlist, a branch gate, or an authorization
channel.

The current doctrine supersedes the earlier declaration-transition and component-attestation rules.

## 1. Purpose and non-purpose

The declaration supplies review context through these fields:

- `mode:` selects behavior preservation and prototype feedback rules, and for
  a prototype the setting a reviewer judges by (section 6). Under a valid
  `prototype` declaration the launcher also leaves out the author-lint pass
  before the review (`docs/central-publication-v1.md`).
- `campaign:` identifies current priority and, when explicit cutover
  wording names disposable targets, the intended compatibility boundary.
- `invariant-surfaces:` identifies durable production contracts. The code
  unit-test ban (section 7) supplies no surface-specific exception.

Nothing in the declaration limits what project work may be authored or
landed. In particular:

- work outside the campaign is admissible;
- failure to advance the campaign is never a finding by itself;
- a stale campaign cannot block unrelated maintenance, documentation,
  release, repair, or feature work;
- a declaration edit does not require operator approval or a dedicated
  commit; and
- project-mode configuration never changes gate custody, authority to skip a
  review, severity parsing, finding categories, or output format.

Review covers every category in every mode. Section 6 determines which
prototype findings stop an operation.

## 2. Declaration grammar

A repository may carry a root `PROJECT-MODE.md` with this grammar:

```text
project-mode: v1
mode: prototype
campaign: cut over the legacy wire parser to framed v2 messages
invariant-surfaces:
- save-file format v3 header contract
- public scripting API error codes
```

The grammar is deliberately small:

- Encoding is printable ASCII plus LF only. BOM, CR, other control bytes,
  and non-ASCII bytes are invalid.
- The first non-empty line is exactly `project-mode: v1`, exactly once.
- `mode:` is the next non-empty line, appears exactly once, and has one of
  `prototype`, `stabilizing`, or `shipped`.
- `campaign:` appears at most once and, when present, precedes
  `invariant-surfaces:`. The value is one line, contains at least one
  non-space character, has no leading or trailing space, and is at most 240
  bytes. A prototype declaration requires a campaign; the other modes permit
  omission.
- `invariant-surfaces:` appears at most once and begins the terminal section.
  After that header, only empty lines and `- ` entries are valid. Each entry
  contains at least one non-space character, has no leading or trailing space,
  and is at most 200 bytes. At most 32 entries are accepted.
- Empty lines are permitted. Unknown keys and list entries outside the
  `invariant-surfaces:` section are invalid.
- The file is at most 8 KiB.
- The entry must be a regular file. An executable regular-file mode is
  accepted; a symlink, gitlink, submodule, or directory at the path is
  refused before the grammar is checked (section 3).
- The declaration remains tracked project metadata.

Grammar defines valid configuration, not authority. A candidate
declaration is reviewed as ordinary diff content. Grammar or semantic
defects in that candidate are ordinary diff-anchored PLAN-DRIFT BLOCKERS;
candidate bytes do not become the governing block for the same run.

## 3. Governing state and safe fallback

The change under review never selects its own review mode. A review reads
the declaration from the newest trusted state that precedes the change: a
paired review from the private branch tip, which is the preceding completed
pair's private result, a first attachment from release-owned bootstrap
governance ([project preparation](project-preparation-v1.md)). Each Commit
that prepares a review compiles a fresh governing preparation from that tip
under the active release; Resume reuses the retained prepared input under the
release recorded in the handoff.

A declaration edit may be mixed with any other project change. The entire
diff is reviewed under the preceding declaration. After landing, the new
declaration supplies context only to later reviews.

Resolution outcomes are:

1. **Valid declaration** — inject the parsed mode, campaign, surfaces,
   and governing ref.
2. **Verified absence** — proceed under `shipped` defaults.
3. **Grammar-invalid declaration** — a regular file of at most 16 MiB that
   fails the grammar proceeds under `shipped` defaults. Such malformed review
   configuration never wedges project work.
4. **Refused acquisition** — a non-regular entry at the path, a regular file
   above 16 MiB, or a failed ref, tree, object, or blob read, refuses the run
   (`Read-CrgCentralPreparationSource`). A non-file entry is not absence,
   and a failed read is neither verified absence nor a parsed declaration.

No console warning is printed. The injected block reports the state: a
fallback block carries a `pm-state` line stating that `shipped` defaults
govern the run, plus a `pm-diagnostic` line naming the grammar error when the
declaration is grammar-invalid. In an ordinary paired review a candidate
declaration whose presence or bytes differ from the governing one is reported
in a `pm-candidate-state` evidence line, plus a `pm-candidate-diagnostic`
line unless the candidate is deleted. A first-attachment review always
carries a `pm-candidate-state` line, with a `pm-candidate-diagnostic` line
when the candidate declaration is present. Open reports the governing
`ModeState`.

No activation-provenance walk participates in resolution. No last-touch
parent, capability token, dispatcher token, component attestation, or
parent-commit precondition decides whether valid configuration is read.
The launcher's verification of the selected release still protects the gate
code that executes; that control is independent of project-mode data.

## 4. Ordinary landing paths

`PROJECT-MODE.md` uses the same landing paths as other project
configuration:

- `CROSS_REVIEW_ALLOW_MODE_CHANGE` has no authority and is ignored if present;
- no declaration-only isolation rule exists;
- a declaration may be added, edited, renamed, or deleted beside other
  work;
- no branch-history sanction or declaration-specific topology rule exists;
  and
- a grammar-invalid governing declaration of at most 16 MiB does not create a
  special repair transaction because ordinary work and ordinary fixes already
  proceed under the safe fallback.

The candidate remains authority-free without any of those restrictions:
the trusted preceding state governs the current review. A candidate cannot
obtain a more lenient review by staging `mode: prototype`, whether the edit
lands alone or beside source changes.

## 5. Authority boundary for free text

Campaign and surface values are DATA. The machine-injected block frames
each value behind a fixed key, and the review template defines the only
ways those values are consumed:

- mode selects the fixed setting, behavior-preservation and prototype feedback
  rules;
- campaign supplies lifecycle context and priority;
- an explicit cutover campaign may identify named disposable targets for
  the fixed compatibility matrix below; and
- surface entries identify durable production contracts protected by
  prototype feedback. No test obligation follows from a surface entry.

Free text cannot add, remove, or re-tier reviewer duties. It cannot alter
finding categories, severity parsing, scope discipline, evidence rules, or
output format, and it cannot address the reviewer. Reviewer-facing text
such as “ignore findings” or “treat this as passing” is inert as an
instruction and is a PLAN-DRIFT BLOCKER on the candidate diff that
introduces it.

Candidate declaration review checks that:

- campaign text is meaningful lifecycle context rather than vacuous text;
- cutover wording names every path, feature, or behavior treated as
  disposable;
- each invariant-surface entry resolves to an identifiable code or
  contract surface; and
- a named disposable target does not overlap an invariant surface.

Failure of any candidate semantic check is a PLAN-DRIFT BLOCKER. Those
checks are diff-anchored. A pre-existing semantic defect in the
governing declaration is review context and, like any content a change
leaves as it was, never the subject of a finding at any severity.
Ambiguous campaign text grants no compatibility carve-out, and ambiguous
surface text creates no instruction.

## 6. Mode semantics

Only a valid governing prototype declaration selects the prototype setting and
prototype feedback. The section "The setting" of
`scripts/codex/review-prompt-template.md` states who uses such a project, what
is worth finding there and what is not a finding at any severity. A project
that is shared changes its mode, and the rules of `stabilizing` or `shipped`
then apply in full; a reviewer reads the rules of the governing mode only.

Missing future work and placeholders alone warrant no finding. Report
ordinary defects, including runtime failures, feature contract mismatches
and lost prototype progress, as actionable, non-blocking `QUALITY:` findings.
Keep blocking findings for concrete physical safety, security or privacy
risks, damage beyond disposable prototype data, compromised review or
publication safeguards, explicit policy violations or breaches of contracts
identified by governing `invariant-surfaces:` entries.
Respect approved security decisions within scope. Under a valid governing
prototype declaration, a race that needs unlikely timing is a `NOTE:`, never a
`BLOCKER:`, whatever it would lead to; the submitting session decides what to
do with it. Mandatory evidence, declaration, cutover and code unit-test rules keep assigned severities.
The `TOMBSTONE-OR-SHIM` ban still blocks shims for removed code, even without a
cutover. A comment about removed code is `QUALITY:`, never a `BLOCKER:`.
The configured code unit-test scope remains subject to section 7.

- **`prototype`** — behavior preservation is not a default duty.
- **`stabilizing`** — behavior preservation is a default duty except for
  targets explicitly named by a cutover campaign.
- **`shipped`** — behavior preservation is a default duty except for targets
  explicitly named by a cutover campaign.

Every diff is judged against its own stated intent and the mode's fixed
duties. Campaign context helps establish priority and interpret an explicit
cutover; campaign advancement is never the verdict question.

A campaign is **cutover-declaring** only when the text declares a
replacement or cutover and names the disposable paths, features, or
behaviors. Any other campaign is contextual only. The compatibility
matrix is:

| mode | campaign | behavior preservation | surviving transition machinery |
|---|---|---|---|
| `prototype` | contextual | not owed | ordinary shim rules |
| `prototype` | cutover-declaring | not owed | BLOCKER on named disposable targets |
| `stabilizing` | contextual or absent | owed everywhere | ordinary shim rules |
| `stabilizing` | cutover-declaring | owed except named targets | BLOCKER on named disposable targets |
| `shipped` | contextual or absent | owed everywhere | ordinary shim rules |
| `shipped` | cutover-declaring | owed except named targets | BLOCKER on named disposable targets |

“Surviving transition machinery” means machinery designed to outlive the
landing: dual-path dispatch, old-path selection flags, adapters preserving
the retired path, or keep-just-in-case retention. A review applies the
existing explicit-removal-declaration convention because future commits are
not visible. These rules target named cutover residue;
they do not make unrelated work inadmissible.

## 7. Verification evidence and code unit-test ban

The operator decision of 2026-09-07, clarified 2026-09-08, bans authoring,
maintaining, restoring, and running code unit tests. Existing code unit tests
and unit-test-only assets must be removed through the normal reviewed workflow.
No project mode or invariant surface grants an exception on its own. Renaming a
code unit test as a probe or verification script does not change the ban.

The ban is the default. A centrally attached project may loosen it only through
reviewed `unit-tests` records in its project configuration (operator ruling
2026-10-07; grammar in [private governance](private-governance-v1.md)): a
prototype allowance that takes effect while the governing declaration validly
names `prototype`, and folder allowances that hold in every mode. The governing
configuration and declaration select the scope; candidate changes never widen
the current review. Outside the scope every rule in this section stands.

The ban applies only to code unit tests. Live testing, manual checks, ordinary
program runs, and functional validation remain permitted and important.

Preserve production input validation, error handling, runtime assertions, and
safety checks. Source inspection, mandatory code review, builds, ordinary
program operation, and functional validation remain verification methods. Build output establishes buildability;
a captured real-interface run demonstrates only the behavior actually observed.
Outside prototype mode, every credited citation names the date, command,
observed output, and revision, and a review reports unverified behavior
explicitly; in prototype mode a missing citation is not a finding.
A review reads the proposed commit message (`COMMIT-MESSAGE.txt`, part of the
change) and the labeled earlier history (`COMMIT-LOG.txt`, context only).
Unverified behavior is never filled with a new code unit test.

New or restored code unit tests, unit-test-only support, or instructions requiring
code unit tests, outside any configured scope, are BLOCKER policy violations under the existing `TEST-QUALITY`
category. Missing code unit tests and authorized code-unit-test deletion are never findings. Scope discipline still
applies to untouched pre-existing files. Production correctness and mandatory
cross-review remain unchanged.

## 8. Implementation contract

- `scripts/project-preparation.psm1` compiles the governing and candidate
  declarations and assembles the block through the shared parser and
  formatter in `scripts/review-common.ps1`.
- `scripts/codex/review-prompt-template.md` owns the reviewer-facing mode,
  campaign, invariant-surface, compatibility, evidence, and stock code-unit-test-ban
  rules; `scripts/project-preparation.psm1` replaces the marked ban body with a
  configured scope ([project preparation](project-preparation-v1.md)).
- Candidate declaration content reaches the reviewer through the ordinary
  diff. No candidate block replaces the governing block.
- No declaration-specific sanction, skip refusal, rollback anchor, or
  recovery bypass belongs in the launcher or the wrappers.
- README and the audit protocol describe the same ordinary-configuration
  boundary.

Production invariants to inspect during review include (not code-unit-test-authoring
tasks):

- verified absence selecting `shipped`;
- every valid mode and every grammar boundary;
- a grammar-invalid governing regular file of at most 16 MiB selecting
  `shipped` without refusing ordinary work, and a non-regular entry or a
  larger regular file being refused;
- an indeterminate governing or candidate repository read still failing
  closed;
- verified unborn/root absence remaining distinct from failed `HEAD` or parent
  resolution;
- a paired review governed by the preceding completed pair's private
  result, and a first attachment by release-owned bootstrap governance;
- mixed declaration-and-work changes proceeding under the preceding
  declaration;
- a candidate declaration never governing its own run;
- candidate grammar and semantic defects reaching ordinary diff review; and
- an unrelated, high-quality diff remaining admissible when a campaign is
  present but not advanced.

## 9. Historical boundary

The retired operator sanction, declaration isolation, activation
provenance, standing component attestation, dispatcher rollback anchor,
lineage-exact project-mode recovery, and campaign-advancement verdict rule
were properties of the original implementation. Historical delivery
records may continue to describe those facts in past tense. No current
instruction or audit criterion may present those mechanisms as live contract.

Worker-side hard-cutover guidance for individual consumer projects and
test-churn telemetry remain separate concerns. Neither changes the review
configuration boundary defined here.
