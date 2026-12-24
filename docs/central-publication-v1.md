# Live paired publication and recovery

The central launcher invokes release-local code for each operation. The source
integration has not itself deployed a consumer. `first-attachment-v1.md` owns
initial database admission/migration; `central-guards-v1.md` owns non-review
guards. Existing immutable input and retention contracts remain authoritative.

## Ordinary operation

`-Review` captures the explicitly selected paths against the admitted public and
private parents. Gate-owned Git storage holds the candidate objects and the
reviewer sees the sealed evidence. Candidate capture and review preserve the
author's files, live indexes, live Git object stores, and refs. A review-only
request finishes at the verdict. Staged content outside the selection remains
outside the candidate.

`-Review -Land` uses that same review. Before the review starts, the publisher
checks the guards, promotes the verified candidate objects, and refuses a selected
path whose live index entry is neither the parent's nor the selected content. The
publisher also refuses an index lock file (`index.lock` or `crg-private-index.lock`)
that still exists after a few seconds and would block the landing. An interrupted
command leaves such a file behind; delete the file when no Git command is running
in the checkout. A request that does not land leaves the promoted objects
unreferenced, as staging does.

### The checkout during a review

Commit and `-Review -Land` hold the project lock twice: for the capture and the
checks before the review, and for the landing after the review has passed. A
review without `-Land` holds it for the capture only. Each interval takes
seconds, or a few minutes on a large project. During the review the lock, both
indexes and the project's files are free, so editing, staging, Status, push,
another review and another landing work in the same checkout. The installed host
only keeps the project folder and its Git folders from being moved or removed
until the operation ends. An operation that meets the held lock waits for up to
three minutes. First attachment and Resume hold the lock through their review.

The verdict stays in the memory of the process that obtained it. When that
process ends during the review, no publication is pending and the next operation
starts normally. These remain on disk: the unreferenced objects; in the private
Git directory, the operation's folder under `crg-review-state/runs/` with its
transcripts and any verdicts, as after every review, and the `crg-paired-input-*`
folder with a copy of the reviewed content; and the reviewer's scratch folder
under `%TEMP%`. A completed review removes the last two; after an interrupted one
they can be deleted by hand. When only the caller ends, the review goes on and
lands.

One checkout reviews a file for landing only once at a time (compared without
letter case). A Commit or `-Review -Land` with a file that is already under such
a review names the file and is refused before its own review starts. Send the
request again when the other review has ended. That covers a correction, a
repeated call and a second Commit that finds the files of the first still staged.
Submit separate changes at the same time with `-Review -Land -Paths`. A review
without `-Land` is never refused for this reason and causes no such refusal.

The landing publishes the captured content, whatever the checkout holds by then:

- Reviewed index entries that still hold the parent's content are set to the
  reviewed content. Everything staged during the review stays staged, on top of
  the landed content where the path is the same.
- A landing that is not admitted, for example during a merge or with another
  branch checked out, waits for up to 30 minutes and prints the reason.
- When another change landed during the review and touches none of the same files
  (compared without letter case), the reviewed change is placed on the new
  branch tips with `git merge-tree` and captured there again. Public diff and
  private diff must equal the reviewed ones byte for byte.
- When the other change touches one of the same files, as a commit made with plain
  Git can, the operation names the files and stops. Nothing lands, and the change
  needs a new complete review.

The author lint and the review ran against the earlier tips. Private rules that
landed meanwhile apply from the next review on.

### Staged and committed work

`-Open` admits the actual attachment and preceding completed pair, then reports
the governing private configuration, project mode and instruction state.
Admission requires the private branch at the preceding pair's private result,
since only the gate writes the private database. Admission accepts the public
branch tip whatever commit it is: the preceding public result, a descendant
reached through commits made outside the gate, an earlier commit after a reset,
or an unrelated commit after a rewrite (operator decision 2026-11-23). Commits
made outside the gate are not reviewed; the next review covers only the
submitted changes against those two parents. A changed public result takes the
captured public branch tip as its sole parent. The staged interface takes the
candidate from both staging areas. `-Stage` classifies literal public/private paths
before either index changes. Partial staging failures report the actual index state.

Open, Stage and Commit still read the tip's public tree, and Commit's
commit-log capture still reads the commits it lists from the tip
(`paired-git-capture-v1.md`). Every existing validation and capture bound on
what these operations read, including the indexes and the working files Stage
reads, is unchanged and applies to every commit and file, whoever made it. When
both trees hold a leaf at a configured role path, the private leaf binds the
role, so Open, Stage and Commit are not refused for that duplicate at the tip;
staging that path removes the public leaf from the public index, as every gate
candidate requires, and stages the working file as the private document, which
requires the working file to pass Stage's own checks and size limit like any
staged file.

`-Commit -MessageFile <path> -AuthoringAgent codex|claude|gemini` captures both indexes,
the agreed UTF-8 message and immutable prepared review input. Relative message
paths are anchored at the explicit worktree root; supported message files remain
within that project namespace. Both unchanged ordinary trees report no change.
Initial attachment still requires review when adoption changes neither tree.

Message files require non-whitespace strict UTF-8 text, at most 1048576 bytes,
without a BOM or NUL, and ending with LF. Admission rejects unsupported framing
before review or attachment migration. Message bytes are never normalized after
capture; result commits must preserve the exact reviewed bytes.

The coordinator runs one author-lint pass, followed by the complete current
review schedule. The pass is left out under a valid governing `prototype`
declaration: no class that the pass refuses is a finding under those review
rules, and its advisory lines are not worth the time it takes on long documents.
AuthoringAgent is
implementer identity, not provider selection. Only positively identified
exhaustion activates the automatic fallback. A saved receipt, caller boolean or
parsed artifact alone supplies no publication credit.

After live PASS, guards, reviewed trees, reviewed index entries, direct refs and
exact association metadata are checked under the project lock. The retained
public `HEAD` must still name the captured public ref, and both domains must
remain free of merge, rebase, cherry-pick, revert and sequencer state. Publication then writes the exact reviewed message to the private
object store and verifies the returned blob ID and byte-for-byte readback. This
also applies when initial attachment reuses both commits. Changed results retain
real sole parents and exact agreed message bytes. Unchanged sides keep existing
commits. Immutable retention is completed before a durable handoff. Publication
order is private ref, public ref, owned stock Git LFS post-commit for a changed
LFS public result, completed-pair
pointer, then exact handoff removal. Initial publication also establishes the
unique private-ref association and required guards/instructions before activating
the public attachment. Success requires final-state rereads.

The indexes and the listings of the reviewed trees are compared once after the
review, before the result commits are built. Those commits take their trees from
the reviewed object IDs, so the later checks read only refs, association metadata
and operation state. Resume repeats the comparison at its later checks.

The public `HEAD` is read-held while the project lock is held: from admission to
the end of the checks before the review, and from the landing's admission to final
publication. Both domains' absent operation-marker observations are retained and
revalidated over the same intervals. Both indexes and any split-index backing files
are read-held from their first read in each interval: in the capture, and in a
landing when it sets the reviewed index entries, which follows any placement on
moved branch tips. Where that step replaces an index, it releases the old file
under Git's own index lock and holds the new one. Resume holds `HEAD` through its
review and sets the index entries after it; first attachment holds `HEAD` and the
indexes through the review.
`Release-CrgPairedOperationReadFiles -Owner -Paths` releases only the canonical
project metadata paths undergoing replacement; explicit branch ref updates and
hook installation release neither index nor `HEAD` custody. Association and
pending-proposal publication/cleanup follow the same exact-path rule. Full read
release remains reserved for actual staging/migration phases and final teardown;
first attachment recaptures all required observations afterward.

`paired-state.psm1` mutates only fixed bounded public-Git-directory records under
the actual operation lock. Exact old bytes are retained before any replacement.
Create-new candidates are durably written and hashed, with handle-relative
no-replace publication. Old records move to an exact recovery name first. No
recursive cleanup or overwrite of an unexpected replacement is permitted.

### Open, Stage and Commit phase timing

The release-local host worker reports completed phases through the existing
progress output. Reviewer attempt lines include the leg, attempt, and provider
between the phase name and elapsed time. If a timing write fails, the worker or
wrapper attempts a warning on standard error naming the phase.

```text
[crg-timing] phase=<name> elapsed-ms=<integer>
[crg-timing] phase=<name> leg=<leg> attempt=<attempt> provider=<provider> elapsed-ms=<integer>
```

Each review leg has its own clock, which starts with each attempt, so the
phases of two legs overlap. For the other phases a monotonic clock starts at
release-local operation admission, after the client connection, installed host
authorization and association checks, and selected release loading. Stage
timing includes operation cleanup through lock release.
Open and Commit timing end before final operation teardown. For a no-change
Commit, the last timing line is `commit.preparation`.

| Phase | End of interval |
| --- | --- |
| `open.admission`, `stage.admission`, `commit.admission` | Project operation opening completes with a held lock and validated context. Stage includes active or pending attachment selection. |
| `open.governing-preparation` | Governing source capture, preparation validation and project mode selection finish. |
| `open.instruction-sync` | Instruction synchronization and the following retained-read checks finish. |
| `stage.preparation` | Ownership classification, working-file capture and selection checks finish. |
| `stage.index-update` | Both resulting indexes have been reacquired after the final pre-write checks, index writes and working-read checks. |
| `stage.correction-validation` | Pending attachment staging releases its working reads and finishes the correction check, when that check applies. |
| `stage.finalization` | Stage cleanup finishes after a successful index update and any applicable correction check. The interval starts after the preceding Stage phase and includes the remaining guard, read and lock cleanup. |
| `commit.preparation` | Message and staged review input capture, publication guard and discovery checks finish. A no-change Commit ends this interval after staged input capture. |
| `commit.lint` | The author-lint call returns, at once when the governing mode leaves the pass out. |
| `commit.review-preparation` | Review input materialization, scheduling and output preparation finish before the first attempt. |
| `commit.reviewer-startup` | Attempt preparation and owned reviewer process launch finish. The reviewer process resumes during launch. |
| `commit.reviewer-execution` | The worker confirms reviewer process exit and descendant drain. This interval starts after the worker writes the startup timing line. |
| `commit.reviewer-evidence` | The attempt's transcript and verdict or exhaustion evidence have been acquired and validated. |
| `commit.landing-admission` | Reviewer session cleanup, the wait for the project lock, project operation opening and any placement on moved branch tips finish. The interval starts when every review leg has ended. |
| `commit.result-preparation` | Guard acquisition, the update and check of the reviewed index entries, captured-state checks, private message blob write and verification, result commit creation and retention argument preparation finish. |
| `commit.retention-validation` | The writer acquires the object namespaces and completes the first full payload validation. |
| `commit.retention-storage` | The writer checks the initial retention refs and creates the private record if missing. |
| `commit.retention-revalidation` | The independent storage read compares every requested leaf and validates the full payload. The writer creates a missing public result ref, rereads both final refs and releases namespace custody. |
| `commit.handoff` | The durable handoff is written. |
| `commit.ref-movement-pre-checks` | The captured-state check before branch updates finishes. The subphase clock starts after the `commit.handoff` line. |
| `commit.ref-movement-updates` | Ref update command discovery and expected-old updates for changed branches finish. The subphase clock restarts after the pre-checks line. |
| `commit.ref-movement` | The preceding captured-state check and the expected-old branch updates finish. The aggregate interval starts after the `commit.handoff` line and includes the subphase output. |
| `commit.finalization` | Any required Git LFS post-commit, pointer activation, handoff removal and the captured-state checks before and after them finish. |

Timed Open, Stage and Commit on an attached project report admission subphases
from a separate clock that starts inside the project opener and restarts after
each line. The aggregate admission line still measures from release-local
dispatch through completion of project opening.

| Subphase | End of interval |
| --- | --- |
| `admission.custody` | Git executable and worktree custody, the operation lock, and attachment verification are established. |
| `admission.context` | The captured Git context matches the held project namespace. |
| `admission.previous-record` | Pending-state, preceding-record, ref and retained-read checks finish. |

Ordinary host Commit reports completed subphases within `commit.preparation`.
The staged-input clock starts after `commit.admission` and restarts after each
of the indexes, sources and bundle lines. Within `commit.preparation-sources`,
a detail clock starts before diff capture and restarts after preparation source,
policy and tree validation, just before candidate blob acquisition. The
publication clock starts before publication command discovery. The aggregate
clock also includes subphase output and the transition from staged input capture
to publication setup. A no-change Commit reports the indexes subphase and then
the aggregate.

| Subphase | Measured work |
| --- | --- |
| `commit.preparation-indexes` | Message file and attachment validation, copied-index tree identity capture with `write-tree`, and comparison with the parent trees. A no-change commit also reads the tree listings and validates the private configuration here. |
| `commit.preparation-diff-capture` | Within `commit.preparation-sources`, capture and verify both domains' Git diff evidence and parent and candidate tree listings. |
| `commit.preparation-candidate-blobs` | Within `commit.preparation-sources`, build the blob requests, read and authenticate the full candidate blob context for both domains, and collect the buffers. |
| `commit.preparation-sources` | Diff and tree listing capture, governing and candidate preparation source reads, policy and tree validation, and candidate blob acquisition. |
| `commit.preparation-bundle` | History acquisition and review bundle assembly, including derivation and verification of the message digest and blob ID. |
| `commit.preparation-publication-checks` | Publication setup, guard acquisition and assertion, captured-state rechecks, and instruction discovery. |

The shared `Invoke-CrgReviewHost` starts a separate monotonic clock after
setting the error action preference and initial log tag, before validating the
provider description. During paired dispatch, the wrapper writes lines in the
format `[crg-timing] phase=<name> elapsed-ms=<integer>` to `transcript.log` in
the private attempt directory. The clock restarts after each line. Completed
phases appear in the following order.

| Phase | End of interval |
| --- | --- |
| `review.wrapper-input` | `Open-CrgPairedHostInput` returns the validated prepared input. |
| `review.wrapper-snapshot` | Scratch and provider snapshot creation finish and the review root is assigned. |
| `review.wrapper-preflight` | Instruction checks, optional provider preparation, input and snapshot checks, liveness setup, Git environment cleanup, and any required working-directory switch finish before provider invocation. |

## Recovery

`-Resume` has no new author, message, candidate, provider or release argument.
The loader captures the handoff identity and retains the named original release
before importing live operation modules. Full schema and receipt validation then
binds that same handoff to actual namespaces, results, parents, preceding pair,
prepared bytes, message and recorded compiler. For first attachment both current
indexes must still match the immutable candidate. An ordinary pair has its
reviewed index entries set and checked after the fresh review, as in a landing.

The data-only resume classifier accepts both-old, private-new/public-old and
both-new states; unchanged sides already satisfy the recorded result. A changed
public-new/private-old state or any unrecorded ref refuses, including a public
branch moved by commits made outside the gate while the handoff is pending: the
recorded transaction binds exact old and new public endpoints and its result's
sole parent. An ordinary missing
pointer is accepted only after both refs reached the results: no-replace pointer
publication can have moved the predecessor aside. The immutable predecessor and
handoff remain mandatory; absence supplies no review credit.

Every accepted state runs a fresh complete review under the original governing
runtime. The runtime must independently derive the recorded leg requirements.
Fresh attempt directories and a create-new private recovery correlation record
bind operation ID, receipt ID, review-unit/descriptor/runtime identities and
actual attempt artifact hashes. The original receipt remains unchanged. Another
process loss requires another review, including after both refs already advanced.

Resume publishes only missing recorded ref transitions and bookkeeping. No
replacement commits, invented parents, index reset, receipt rewrite or replayed
PASS is permitted. When immutable receipt fields record a changed public result
under the admitted stock LFS composition, Resume runs owned LFS post-commit after
both refs reach their results, including when the public ref was already advanced
at recovery admission. Interrupted first attachment uses the exact pending
proposal and private-ref association before finishing activation.

For the bounded published instruction correction in `first-attachment-v1.md`,
ordinary Attach starts a freshly reviewed successor instead of resuming the old
candidate. The prior exact handoff remains part of the captured-state checks
through review. After PASS and new immutable retention, the normal expected-byte
writer replaces that handoff; publication then follows the ordinary first-origin
sequence. The old receipt grants no authority and remains retained. This path
requires unchanged public content and governing configuration and is unavailable
after activation or completed-pair publication. Resume itself is unchanged.

## Lifetime and evidence

Actual process ownership and confirmed descendant drain govern cleanup. Native
uncertainty retains project reads, operation lock, executable/runtime leases,
snapshots and guard owners through the exception chain. Persisted flags, PIDs and
historical receipts cannot prove quiescence. Ordinary confirmed failures preserve
durable forensic data and release only owned resources.

Static parsing, literal native compilation and mandatory source reviews remain
separate evidence from actual installed operation. Code unit tests, renamed code
unit tests, and synthetic review receipts are not authorized by this integration;
live testing, manual checks, ordinary program runs, and functional validation
remain permitted and important.
