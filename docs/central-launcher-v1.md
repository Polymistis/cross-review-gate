# Central launcher ABI 4

Status: live integration drafted, 2026-09-07. Depends on
`central-runtime-v1.md` and the byte parsers in `private-governance-v1.md`.
The stable launcher selects one retained release for status, attachment, staging,
paired review/publication, recovery and public-push enforcement. Source integration
is not evidence of a completed consumer deployment.

## Files and ordinary entry

Central-only source payloads:

- `scripts/central-launcher.ps1`: stable loader, installed as `<store>/launcher.ps1`.
- `scripts/central-transport.psm1`: bounded local client/host transport retained from installed-origin provenance.
- `scripts/central-context.psm1`: release-local operation entry and paired capture.
- `scripts/private-governance.psm1`: validated attachment/configuration byte parsers.

Append these files only to the central source inventory, never to
`Get-CrgCurrentFileList`.

```text
bootstrap.ps1 -InstallRuntimeLauncher -RuntimeStore <absolute-directory>
  -ReleaseId <published-release-manifest-sha256>
<store>/launcher.ps1 -TargetRepo <absolute-public-worktree-root> -Status
<store>/launcher.ps1 -TargetRepo <root> -Open
<store>/launcher.ps1 -TargetRepo <root> -Review (-All | -Paths <literal-relative-paths>)
  -AuthoringAgent codex|claude|gemini [-MessageFile <in-project-path>]
<store>/launcher.ps1 -TargetRepo <root> -Review -Land (-All | -Paths <literal-relative-paths>)
  -AuthoringAgent codex|claude|gemini -MessageFile <in-project-path>
<store>/launcher.ps1 -TargetRepo <root> -Stage -All
<store>/launcher.ps1 -TargetRepo <root> -Stage -Paths <relative-paths>
<store>/launcher.ps1 -TargetRepo <root> -Commit -MessageFile <path>
  -AuthoringAgent codex|claude|gemini
<store>/launcher.ps1 -TargetRepo <root> -Resume
<store>/launcher.ps1 -TargetRepo <root> -Attach -MessageFile <path>
  -AuthoringAgent codex|claude|gemini [-PrivateGitDir <existing-or-new-private-database>]
```

The bootstrap form is a parameter description, not a multiline shell example.
`TargetRepo` must identify the actual public worktree root; current-directory and
ancestor fallback never select a project. Source checkout execution is not a
launcher-install substitute. The stable parameter sets expose the complete ABI
now; validated operation data goes to release-local `Invoke-CrgCentralOperation`.
The context imports the complete manifest-owned operation dependencies before
dispatch. AuthoringAgent declares the implementer, not a reviewer or provider;
runtime policy selects the reviewer. An ordinary change goes to one of the two
providers other than the author, picked by the operation id, which is drawn
for each new operation and kept by a resume; a change to `scripts/paired-review-session.psm1` goes to Codex and Claude
in separate legs. Positively identified exhaustion of Codex or Claude moves
the leg to the other of those two; a Gemini leg has no fallback.
Owned requests carry a separate admitted namespace binding. The operation-read
boundary verifies that binding under the original project lock and preserves the
selected implementation and full signature. Read facades retain the admission
guard. Resume uses captured leg requirements and accepts no new author override.
Operation data has `Name` (`Open`, `Status`, `Review`, `ReviewAndCommit`, `Stage`,
`Commit`, `Resume`, `Attach` or `PushCheck`), `All` (boolean), `Paths` (string
array populated for explicit worktree review or stage paths), `MessageFile`, and
canonical lowercase `AuthoringAgent`, optional initial `PrivateGitDir` and native
push input.
PushCheck is the installed pre-push entry, with exact bounded stdin bytes and
original PushRemoteName/PushRemoteLocation arguments. No provider override follows.
The stable entry validates parameter combinations and
bounded nonempty input strings; release-local implementations validate path meaning
and governing policy before any mutation or review.

`-Review` sends `Review` for feedback on selected worktree changes while
preserving working files, indexes and refs. The `-Land` switch sends
`ReviewAndCommit` for fresh review and guarded publication of the exact approved
candidate. Both require `-AuthoringAgent` and one scope, either `-All` or literal
repository-relative `-Paths`. An in-project `-MessageFile` is optional for
feedback and required for landing. The supplied message stays outside the
candidate. Landing preserves unrelated working files and staged changes.

Normalizing selected ordinary public files requires `git var GIT_ATTR_GLOBAL`
and `git var GIT_ATTR_SYSTEM`, available in upstream Git 2.42 and later. Git 2.41
remains supported for existing operations and selections that avoid public-file
normalization. [Git 2.42 `git var` reference](https://git-scm.com/docs/git-var/2.42.0)

Normal calls are read-only clients of the installed host. The host authenticates
the caller and checks project access before invoking a fixed launcher child.
Internal stdin execution selects no alternate executable, review policy or
provider. The installing account's per-user logon entry starts `launcher.ps1
-Serve`; no project session needs permission-policy changes. The protocol,
independent worker ownership and failure transitions are specified in
[sandbox execution](sandbox-execution-v1.md).

Before first attachment activation, the same `Stage -Paths` request can
correct an existing owned pending attachment candidate. The release-local operation
requires the exact pending proposal, its existing private database and fixed indexes,
and either matching complete initialization records or the original record-free
adoption state. Adopted public and private databases may use different supported
Git object formats; initialized new databases retain the recorded common format.
Every selected file or directory expansion must remain private under
the preserved and candidate configurations. `Stage -All` is unavailable in this
state. No attachment review, publication, migration, initialization or adoption is
performed by pending staging; a later ordinary Attach remains mandatory.

The same ABI also supports the narrow published instruction correction described
in `first-attachment-v1.md`: an unactivated first-origin handoff with both refs
already at the recorded results and no completed pointer. Only explicit root
instruction paths may change; public content and other private entries remain
unchanged. Stage and Attach use the active approved release and require a freshly
reviewed successor. No new launcher parameter or Resume override is introduced.

## First installation and provenance

An operator-approved bootstrap fully retains and validates the published release
using the existing central manifest and NativeV4 custody boundary. The selected
release must contain the central payloads listed above and
`scripts/paired-diff.psm1`, which host startup imports, as ordinary manifest
payloads. Copy the exact verified `central-launcher.ps1` bytes create-new to the
stable store path; never execute a bootstrap or launcher from an imported package
to establish approval. Existing matching launcher bytes are idempotent; differing
bytes refuse without an automatic update or Force switch.

ABI 4 `launcher-install` is bounded ASCII/LF metadata:

```text
crg-runtime-launcher v4
launcher-abi 4
release <64-lowercase-hex>
sha256 <64-lowercase-hex>
previous-release -
previous-sha256 -
```

Both predecessor fields hold `-`. The source
release identity and launcher hash record installed-loader provenance, not the
active runtime version or a project pin. The ordinary installed entry
is an operator-custodied trust root;
a self-reported hash is not an independent authority for executing arbitrary code.
Retain the exact source release. Install the provenance record only after the
verified launcher exists; incomplete installation refuses launcher use and can
resume only against the same verified bytes. Foreign metadata is preserved.
A launcher declares its ABI on its first line, `# Stable launcher ABI <n>. `,
after an optional UTF-8 byte-order mark. The ABI 4 launcher also states its ABI
as a value in its code, because PowerShell parses the script before startup
reads `launcher.ps1` again; startup refuses unless the line-1 declaration of
the file it reads and `launcher-install` both name that value. One rule, in one
bootstrap function, applies at source publication, package import, installation
and activation: a manifest or installation record of ABI 4 or later must name
exactly the ABI its launcher declares. Source publication accepts only a source
launcher that declares ABI 4.
The launcher applies the rule to the launcher of every release it opens for
execution. Before it changes or reaffirms
`active-release`, activation applies it to the installed launcher against
`launcher-install` and to the selected release's own launcher against the
selected manifest.

Routine central activation changes only `active-release`. No project
configuration or thin shim changes during a core release activation.
Worktree review requires support in the installed launcher, the transport from
the installed-origin manifest, and the active runtime. Install from an approved
origin with that capability for a fresh store.

## Selection and execution

The launcher derives the store from the installed script location. The loader
contains strict record readers and a narrow read-only native lease: ordinary
directory/file opens and held shape checks, with no project-side central lock.
No installer, generic rooted mutation engine, deletion API, or signing framework
is copied into the launcher. Child opens remain relative to retained directory
handles, with no-follow semantics; untrusted path traversal never supplies code.

1. Retain the actual store directory chain and installation record. Validate the
   exact installed launcher and ABI against recorded installed-origin provenance;
   the ABI is the value in the executing code, which the retained file's line-1
   declaration and `launcher-install` must both name.
2. The owned worker captures `active-release` through a shared read lease and verifies
   the named manifest and all declared payload bytes. Require a supported
   ABI, configuration schema and central entrypoints before importing release code.
3. Retain the selected release subtree and payload files, release the selector
   lease, then import the exact verified context and parser modules. Retained
   files deny byte mutation/replacement through completion. Store/ancestor holds
   allow ordinary central mutation so a later activation can proceed concurrently.
4. Invoke the context module with an internal captured context and explicit
   TargetRepo. Callers cannot supply another release, manifest, private index,
   provider skip, or receipt. Children of future review/commit orchestration must
   inherit the same captured selection rather than read `active-release` again.

The internal context exposes `ReadFile` (held read-only bytes), `RetainFailure`
(preserve actual launcher owners on unconfirmed descendant cleanup). No public
release argument exists. Resume refuses a handoff that a release other than
the active one recorded. Fresh review under recorded
preceding governance/runtime remains required by the paired recovery contract.

Executable activation validates launcher capability. Missing payloads,
mismatched digests, unsupported capability, or lost custody refuse; no source
checkout or old per-project runtime supplies fallback.

## Status inspection and later attachment activation

Status resolves actual public worktree/Git/common-directory identity before
reading `crg-attachment`. Positive absence reports unattached. A present attachment
must match the selected store and public branch, and identify a distinct private
Git database with no public/private object alternates. Git plumbing is local,
explicitly rooted, and isolated from ambient Git directory/config overrides.
Missing objects refuse; the controlled Git child disables lazy promisor fetching.
The installed host binds metadata to the requested project before dispatch, then
the owned worker validates the exact namespace and selector state under the
project operation lock. The empty project lock file can be created during Status;
inspection never writes to the central store.

Read configuration bytes from the captured private branch commit, validate the
regular blob and exact bytes, then call `Read-CrgProjectConfigBytes`. Report the
public/private identities, configuration source, discovery-file presence, and
presence of pending/completed-pair metadata. Private HEAD is inspection data,
not proof of approved governing state. Pending records are not resumed or
interpreted as review acceptance. Status reports metadata inspection separately
from `Open`'s completed-pair admission and reports pending publication as requiring
`Resume`.
No working file, index, ref, hook, mode declaration, or configuration is changed.

Actual attachment activation is a separate reviewed operation: validate and
review the initial private candidate under runtime bootstrap rules, preserve
existing foreign guard behavior, establish the initial approved pair, materialize
reviewed discovery instructions without losing edits, then publish the association
and required public/private guards under the existing custody discipline. No
operator-written attachment record alone enables an unreviewed private workflow.

Static parsing and native compilation are distinct from ordinary installed
operation. Code unit tests are not authorized; live testing, manual checks,
ordinary program runs, and functional validation remain permitted and
important. Deployment records must identify the actual package/release, initial
paired review, final association and subsequent operation; source completion
alone does not meet that boundary.
