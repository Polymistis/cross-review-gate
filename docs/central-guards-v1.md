# Central publication guards v1

`scripts/central-guards.psm1` owns the attached shape's non-review publication
guards and native-hook boundary. Mandatory live review remains coordinator-owned.
The module does not review, stage, construct result commits, update refs, activate
attachments, push public Git refs, or grant authority from a receipt or caller
environment flag. An admitted Git LFS pre-push transfer follows the history check.

## Coordinator interface

- `Open-CrgCentralGuardCustody -ProjectContext -OperationLock -Origin` accepts
  `paired-v1` or `first-attachment-v1` and returns an opaque, process-local owner.
  The exact original owner is required; copied objects do not represent custody.
  An owner lives no longer than the project lock, so a Commit or a landing opens
  one for the checks before the review and another for the landing.
- `Get-CrgCentralGuardBinding -ProjectContext -OperationLock -Domain` requires
  the current guard owner for that exact project and lock and returns only the
  admitted domain's retained execution projection at
  `<private-git-dir>/.crg-hooks-<guid>/<domain>`. The caller passes that path as
  command-scoped `core.hooksPath`, which wins over every configuration file.
- `Assert-CrgCentralPublicationGuards -ProjectContext -OperationLock
  -CapturedInput -Origin -GuardCustody` runs before and after live review. Both
  effective Git configurations must positively leave `core.hooksPath` unset;
  empty configured values still refuse. Both captured trees must satisfy the
  governing/candidate private-ownership union and namespace/shape contract.
- `Install-CrgCentralGuards -GuardCustody` belongs only to first attachment,
  after live review and durable handoff, before final attachment activation.
  The result reports preserved recovery paths, not publication authority.
- `Close-CrgCentralGuardCustody -GuardCustody` requires coordinator-established
  child quiescence. Keep the owner with the operation/runtime on unconfirmed
  child exit; no mutable boolean or persisted review result establishes cleanup.

The coordinator separately verifies actual refs, parents, public/private indexes
and trees, attachment/completed-pair state, message bytes and prepared buffers;
`central-publication-v1.md` says when. Parsed captured-tree objects are not
those live checks. The coordinator also owns the existing author-lint prepass;
the guard module does not duplicate that run.

Effective Git operations retain the existing raw-environment/namespace checks
and actual child lifetime owner. Runtime and reviewer code come from the retained
central release rather than project-local TRACKED/LOCAL execution copies. Neither
project mode nor private configuration grants work permission or review bypass.

Stage acquires the same ordinary guard before staging
inventory or writes. Guard custody remains held across private object/index
writes and public filtered staging through child quiescence. Unconfirmed cleanup
retains the guard with the stage operation rather than releasing hook custody.
Hook-capable Git mutations bind command-scoped `core.hooksPath` to the admitted
private execution projection, preventing mutable local/global/included
configuration from redirecting hook execution after admission. The publication
guards refuse a custom path; ordinary effective Git configuration otherwise remains in
use. Recorded new private initialization adds only missing components of an exact
minimal bare layout without invoking `git init`, templates or hooks. Read-only
namespace corroboration precedes the initialization-complete record; index/ref
operations still require the admitted guard projection. Copied-index capture
separately binds hook lookup to a retained ordinary empty-file sentinel, not a
directory, so no executable placeholder spawns a child on that capture path.

## Native hook ownership

Both databases receive a `pre-commit` shim that always refuses raw `git commit`
and names the stable launcher. No receipt path, environment switch, private-index
argument, or special commit message admits a raw commit. Internal reviewed
publication uses the coordinator's existing `commit-tree` and expected-old refs.

The public database also receives `pre-push`. Git-for-Windows supplies the actual
non-bare hook working directory; `pwd -W` passes that worktree root to the absolute
Windows PowerShell host and stable launcher `-PushCheck`. Shared common-directory
hooks never embed the first worktree root. Hook bytes depend on the stable store
path, not the active release, so routine central activation does not rewrite hooks.
The launcher preserves native pre-push stdin bytes and both remote arguments,
and fails on validation errors. Without an admitted Git LFS hook composition,
`-PushCheck` performs no network request. With that composition, the history
check precedes the preserved Git LFS pre-push transfer; Git remains owner of
the eventual public ref push.

Read owners pin both default hook directories and every relevant ordinary,
single-link hook file. Every operation, first attachment included, holds hook
files as concurrent read owners. All worktrees of a repository share the
common-directory hooks, while the operation lock covers one worktree, so a
publication-capable owner would refuse every sibling worktree's gate operation
for as long as custody lasts. First attachment therefore takes one only for a
present install target (`pre-commit`, public `pre-push` and their `.crg-sha256`
attestations) whose bytes differ from the required dispatcher. A share-all bridge
proven to be the admitted file stays open while the read owner is exchanged, and
custody refuses unless the publication-capable owner names that same file with
the admitted bytes; equal bytes in another file do not qualify. Matching and absent targets
need no replacement access. A sharing violation on a hook reports that another
handle, possibly a gate operation in another worktree, holds it in a conflicting
mode. Foreign/custom hooks, nonordinary occupants, indeterminate presence, and
unknown active hook material refuse. Configured hook redirection refuses an
attachment and a publication. Standard inactive
`.sample` files and named gate recovery material remain untouched. Existing custom
`prepare-commit-msg`, `commit-msg`, `reference-transaction`, or other hooks cannot
be silently omitted because internal publication does not run raw `git commit`.
Ordinary UTF-8 `pre-commit.<label>.bak` files are inert historical backups,
not hook entrypoints. The bounded label admits ASCII letters, digits, `_`, `-`
and `.`. These files remain byte/identity-held and are never run, rewritten or
deleted; every real hook name retains the original guard checks.

Execution does not revisit mutable absent names in the live hook directories.
The private projection copies admitted hook bytes and fills every absent name in
the supported catalog, including `post-index-change`, with an explicit retained
no-effect script. The absent `reference-transaction` script drains stdin before
successful exit. Projection files and directories remain identity/byte-held
through dependent child execution. No placeholder is written into the live hook
directory, and custom hooks are still refused rather than suppressed.

This absence model serves only the runtime's closed owned Git operations, not
arbitrary Git commands or protocol-bearing server hooks. Consumers require the
registered guard owner for the exact project/lock and validate the domain's
private projection path. Installation refreshes the execution projection after
live hook changes; all projection generations remain retained until confirmed
child quiescence permits exact cleanup.

First attachment accepts an absent hook, the exact central shim, or an exact
recognized stock CRG pre-commit dispatcher plus matching v1 digest. Recognized
stock digests are derived from the literal dispatcher in the legacy bootstrap dispatcher
and released `v2.1.0:bootstrap.ps1`, each with LF and CRLF bytes. A capability
marker and self-supplied matching sidecar alone do not classify custom code as
stock. Other legacy variants require explicit preservation/adoption work.

The supported Git LFS composition is the exact LF-only stock `post-checkout`,
`post-commit`, `post-merge`, and `pre-push` wrappers emitted by the installed LFS
3.7.1. Fixed wrapper-byte
digests classify this bounded compatibility case; changed or incomplete wrappers
still refuse. The three post hooks retain the original bytes and file identities.
The old pre-push wrapper is preserved through the same no-replace recovery path
as the old CRG dispatcher. Private custom hooks remain unsupported. LFS use is
derived from the held public hook composition, never a caller flag or environment
grant, and cannot remove the history check.

`commit-tree` does not execute Git's native post-commit hook. After a changed
public ref reaches the reviewed result, the coordinator therefore invokes the
retained distribution `git-lfs.exe post-commit` directly under the admitted
public Git/worktree association, ordinary effective environment and private hook
projection. The completed-pair pointer remains unpublished until that owned
child exits successfully. Resume repeats the invocation from immutable receipt
parent/result fields even when interruption already advanced the public ref.
This preserves stock Git LFS handling of effective lockable attributes without
granting execution to arbitrary or custom hook source.

Installation creates and flushes candidate bytes under retained parents, moves
the exact preceding hook/attestation to `.crg-prior-<leaf>-<random32>`, and uses
no-replace publication for the new name. Prior bytes are not deleted. On failure,
the held prior is restored only into a free destination; conflicting occupants
survive with a recovery diagnostic. A crash can leave partial hook installation
and prior files. First-attachment resume rechecks recognized occupants and requires
fresh review before completing installation; ordinary attached operations refuse
missing or mismatched central hooks. No atomic multi-hook replacement is claimed.

## Public push boundary

The native hook obtains the current worktree through Git-for-Windows `pwd -W`.
The PushCheck boundary converts that drive-qualified slash spelling to native
backslashes, validates the canonical local path, and corroborates the actual Git
root before opening the paired operation. Only redundant matching hook-exported
repository selectors are cleared temporarily; the original values are restored
when the operation ends. Other operation path contracts remain unchanged.

`Invoke-CrgCentralPushCheck -ProjectContext -OperationLock -InputBytes -RemoteName
-RemoteLocation` consumes exact native pre-push stdin, bounded to 1 MiB, and the
original bounded remote arguments. Complete LF-only records identify
public branch/tag updates with canonical object IDs. Duplicate/malformed refs
and unsupported ref namespaces refuse.
Git peels annotated commit tags; a tag on another object lists no commits. Deletions carry no
new objects but retain the project/guard admission checks.

Opening the paired operation refuses a pending handoff, a missing preceding
receipt or public result ref, and a private branch that differs from that
receipt's private result. The push check does not repeat those checks.

The completed-pair pointer names the newest receipt. One Git batch reads the
text of the receipts under `refs/crg-pairs/`, and the chain is followed through
`previous-pair` to the first attachment. A missing, damaged or repeated older
receipt ends the walk, and the checked history then starts at the oldest public
parent read so far. The push is not refused for that: the result's
`OutsideGateCommits` line names the missing receipt and the commit after which
commits were checked. A missing or damaged newest receipt refuses the push, and
so does an object that Git cannot read. The receipts and their evidence are
not validated again: retention validated each one before publication, and a
receipt never changes afterwards. Only the gate writes the private database.
Historical PASS never authorizes a new commit.

One `git rev-list` lists every commit reachable from the pushed tips after the
first attachment's public parent, or after the later start named above,
including intermediate commits; remote-old
objects need not exist locally. A listed commit that a receipt in the chain
records as a changed public result is a gate commit. Any other listed commit is
not refused for lacking such a receipt (operator decision 2026-11-23): the
result's `OutsideGateCommits` line gives their count and a bounded list of short
IDs. A linked worktree carries its own attachment and chain, so the line includes
a commit reviewed under another attachment. The push check applies no
private-path check; gate candidates get that check before publication.
Git output that exceeds its size or time bound refuses the push.

When exact stock LFS hooks are admitted, `Invoke-CrgPairedGitLfsPrePush` runs only
after that history check. The owned Git executable supplies its actual
Git-for-Windows `libexec/git-core` directory; the adjacent `bin/git-lfs.exe` is
retained and launched directly, not the PATH forwarding shim. Captured stdin is
flushed into a handle-relative private scratch file and inherited through a
read-only duplicate of the held stream. No shell spool or pathname reopen feeds
the child. The existing explicit inherited-handle allowlist and suspended-launch
private job remain unchanged. The LFS operation alone has a 30-minute lifetime
bound, 15-second progress updates and 16-MiB private output limit; ordinary Git
deadlines are unchanged. Any failure refuses the public push. Input, transcript,
executable and project owners remain retained until whole-job quiescence;
unconfirmed descendant cleanup preserves the exception's operation owners.

Because direct Git LFS launches Git internally, the gate generates a bounded
internal `GIT_CONFIG_COUNT` binding for `core.hooksPath` alongside the captured
public Git/worktree association. Nested Git therefore uses the same admitted
public execution projection; ambient configuration selectors remain refused.

No private object, receipt, config, instruction, alternate, or private reference is
written into the public object database by capture or the push check. Both actual
object namespaces remain distinct and alternate-free. These are path/authority
checks, not content-secret detection or a claim to remove previously public data.

Provider/model authorization, review routing, merge panels, package activation
and arbitrary private synchronization remain outside this
module. Verification uses source inspection, static parsing, builds, normal
authorized operation, and functional validation. Code unit tests or renamed
code unit tests are not authorized; live testing, manual checks, ordinary
program runs, and functional validation remain permitted.
