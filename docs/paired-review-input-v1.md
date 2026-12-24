# Paired review input v1

Status: central integration contract, 2026-09-06. The shared pure preparation
module, byte-buffer descriptor/bundle reader and constructor, retained input
materializer, native file reader and explicit provider-host branches are implemented.
Live scheduling, paired evidence collection and publication remain dependent
integration work; no attached review/commit capability follows
from importing these modules.
The v1 descriptor below covers ordinary pairs with existing parents and a
preceding completed pair only. Initial attachment/governance review needs a
separate integration contract; never fabricate parents, a previous receipt or
historical PASS to force initial attachment through this ordinary-pair ABI.

## Shared preparation boundary

`scripts/review-preparation.psm1` exports exactly these helpers, which it
dot-sources from `scripts/review-common.ps1`, the same implementation the review
wrappers use:

| Function | Responsibility |
|---|---|
| `Resolve-ConsistencyDocConfig` | Existing explicit path-value normalization. |
| `Test-ConsistencyDocInNameStatus` | Exact configured-path participation. |
| `Test-PlanConsistencyEvidenceEnvelope` | Existing finite envelope validation. |
| `New-PlanConsistencyEvidenceEnvelope` | Existing finite envelope construction. |
| `Get-TouchedPlanLines` | Raw patch section/hunk parsing. |
| `Get-PlanConsistencyReport` | Existing documentary consistency production. |
| `ConvertFrom-ProjectModeDeclaration` | Existing declaration-byte grammar. |
| `Format-ProjectModeBlock` | Existing governing/candidate mode presentation. |
| `Join-ReviewPromptAssembly` | Existing prompt assembly separators/order. |

`ConvertFrom-ProjectModeDeclaration` uses unlimited split count `0`, which
preserves the declaration grammar on both PowerShell 5.1 and 7 (a negative count
is right-limited on PowerShell 7). `Format-ProjectModeBlock -ConfiguredUnitTestPolicy`
is central-only; the wrappers never pass it. Import performs no Git/provider I/O
and does not load an executable wrapper, extract an AST, or discover ambient
policy. The central runtime inventories and pins both the module and
`scripts/review-common.ps1` before a host imports the module from that runtime.

These helpers do not establish descriptor custody, repository identity, object
availability, mode acquisition, review success, or commit authority. The
central compiler/reader must validate explicit inputs and call the helpers only
after the applicable acquisition checks.

## Internal PreparedPair invocation

The integration interface is the `PreparedPair` parameter set, the only
parameter set of each Codex, Claude and Gemini review host:

```text
-PreparedPairPath <absolute descriptor path>
-PreparedPairSha256 <expected descriptor SHA-256>
-PreparedPublicTreeSha256 <expected public listing SHA-256>
-PreparedPrivateTreeSha256 <expected private listing SHA-256>
-OutDir <owned private attempt directory>
-ReasoningEffort <reasoning level>
-Question <state|results>
```

A host declares its parameters on the script block that holds the wrapper
and not on the file, so that a start PowerShell refuses ends with exit 3
("How a host starts" in `scripts/review-common.ps1`). `Get-Command -Syntax`
on a host file therefore shows no parameters.

The level and the question come from the review schedule ("Review schedule"
below), never from ambient child configuration. Claude receives the level in
`CLAUDE_CODE_EFFORT_LEVEL`, Codex as `model_reasoning_effort`, and Gemini as the
end of the `agy` model ID, which carries its reasoning tier. The transcript of
the attempt names it; the artifact records it as `REVIEW-EFFORT` for Codex and
holds `n/a` for Claude and Gemini. The question selects the last section of the
prompt (`Add-CrgReviewQuestion` in `scripts/review-common.ps1`). Codex also
requires explicit `ReviewPasses`; Claude and Gemini run one pass.
No environment variable chooses a different pair or preparation.
The descriptor is input, never a receipt, PASS token or publication capability.
The two listing pins cover fixed public.tree/private.tree transfer files beside
the descriptor. These preserve the original full per-domain Git listings,
including directory entries. No listing is reconstructed from leaf inventory,
and no synthetic Git object or combined tree is created. These live-parent
transfer pins extend the internal host invocation, not descriptor v1
or the stable project configuration schema.

The live coordinator retains the expected descriptor digest, review-unit ID,
both tree OIDs, runtime identity and scheduling requirements independently in
memory. The child validates a bounded captured descriptor and all referenced
bytes before provider launch. The parent owns shared input lifetime until every
launched child is quiescent; each attempt owns a separate output/scratch area.
Read-only provider tools, ancestor-instruction checks, Git-environment isolation,
native lifetime custody and existing actual child-exit validation remain required.
Matching files alone cannot supply any of those guarantees.

### Provider-host connection

A review host is `scripts/<backend>/auto-review.ps1` running the flow in
`scripts/review-common.ps1`, which every host dot-sources. `Invoke-CrgReviewHost`
in that file owns what the hosts have in common: process setup, the paired
input, the scratch folder, the provider snapshot, the check of the folders
above the review root for instruction files, removal of the Git variables for
the review program, the heartbeat, the kept liveness log, the verdict artifact
and the cleanup. The host's own file holds the provider part and passes it as
a provider description: the names the flow needs, an optional `Prepare` for
what precedes the review invocation (checks, which may start the review
program for a capability probe), an optional `SnapshotArguments` for
further arguments of that provider's snapshot (`GeminiRuntimePaths` is the
only name the flow forwards), `Invoke` to run the review
program, an
optional `KeepLogs` to copy the program's own logs after the flow has asked
the heartbeat to stop (an unconfirmed stop is reported and the copy still
runs), and `Resolve` to classify the result into a gate exit, an artifact
body, summary lines and, for exit 4, the exhaustion classification. The flow
writes the exhaustion sidecar from that classification, after the verdict
artifact when the outcome has one; when the sidecar cannot be written, the
flow exits 3 and tries to keep the failure text the classification carries
(a failed write of that text only warns). The
comment above `Invoke-CrgReviewHost` lists the members. The flow imports the
paired modules from the executed release.

Files under `%TEMP%` are reached by name, and a name can lead to another
file at each use. The stream file and stderr file of the Claude and Gemini
hosts and every host's liveness log are therefore written, and copied into
the attempt
folder, without a path: through `Open-CrgPairedHostScratchFile`, a handle
opened by the file's name inside the scratch folder's own handle and checked
to be the file the scratch created. The folders above the scratch folder
take no part, so this adds no condition to the ones `New-CrgPairedHostScratch`
already sets. The Claude and Gemini hosts run their review program through
`Invoke-NativeStreamCapture`, which returns the result record taken from the
lines as they arrived and does not read it back from the stream file. The
heartbeat appends to the liveness log through a stream the flow opens that
way; where the stream cannot be opened the heartbeat reports to the console
only and the review goes on.

Other files are still reached by name. After a run that did not end cleanly
the Claude host reads the stream file and the stderr file by name, for its
authentication guidance and for the stderr lines it prints. The Codex host
and its per-pass runner reach all of their working files by name: the
argument list, the prompt, and each pass's exit code, verdict, events and
stderr files. The heartbeat samples the sizes of the files it watches by
name. When the heartbeat's stop is not confirmed, the flow leaves the
scratch folder in place and names it in a warning.

A file that the Gemini host hands to `agy` by path is held first.
`Open-CrgPairedHostFileHold` opens the file once by its path and then holds
that file's own path from the root of its volume, with every link and every
substituted drive letter resolved: every folder is opened by its name inside
the handle of the folder above it, never through a link, and held against
renaming and deletion, and the file is held against writing, renaming and
deletion and must be the file the path led to. The hold carries the path
spelled by the volume's GUID name, which a changed drive letter does not
redirect. It needs a file on a local volume that has a GUID name, below
folders the caller can list; where a hold cannot be taken the Gemini host
exits 3. Held this way:

- The `agy` program. The Gemini host's `Get-GeminiReviewCapability` holds
  the path before the version check, and the check
  (`Invoke-CrgReviewProgramVersionProbe`, which the Claude host uses too,
  with its own path) and the launch start the program by the volume
  spelling. The path of an installed program may pass through links: the
  hold is then taken on the path of the file the links lead to.
- The session settings file, written through a handle, then held, read back
  through the hold and handed to `agy` in the volume spelling. This hold is
  taken before the snapshot is made, so the folders from the volume root
  down to the scratch folder are held when the snapshot derives the paths
  it writes into its harness. `Open-CrgPairedHostScratchFileHold` also ties
  the hold to the scratch folder's own path: the held file must lie in the
  folder the scratch's handle holds, and every folder of the scratch
  folder's path, opened without following a link, must be the held folder
  at the same depth; otherwise the Gemini host exits 3.
- The harness programs of the Gemini snapshot: the PowerShell program and
  the file server script, named in the snapshot's
  configuration by the volume spelling (the script as `\\?\Volume{...}`,
  the PowerShell program as `\\.\Volume{...}`; the comment at the Gemini
  host's `Get-GeminiSnapshotArguments` records why). The script is a
  file of the executed release: `Assert-CrgPairedHostRuntimeFile` requires
  the held file to have the length and SHA-256 the release manifest gives
  for it.

The holds of programs and scripts end with the host process, because the
host cannot confirm when the last program started from them has ended. A
host that exits while descendants of `agy` still run leaves those paths
unheld from then on. Where the review session started the host, the
session terminates what is left after a bounded interval; a host started
any other way has no such owner. Such a host has exited 3, so no verdict
rests on what runs after its exit. The
settings hold is in the context's `Holds`: the flow disposes those, and then
removes the scratch folder, once the paired completion is confirmed (the
review program's descendants have ended, the retained input is unchanged
and the snapshot is removed) and the heartbeat's stop is confirmed;
otherwise it does neither.

The Gemini snapshot names its root by drive letter in the inventory's root
line and in the file server's arguments, as the published snapshot does;
the file server takes no other spelling. `agy` itself takes the agent definition
and the file server configuration from its working folder, and found the
agent definition only when that folder was named through a drive letter
(the comment at the Gemini host's `RunInReviewRoot` records the runs; the
file server configuration was not run under the other
spellings). On that path the folders
from the volume root to the scratch folder are held by the settings hold,
and the review root, its folders and its files by the snapshot. The drive
letter is not held: made to lead elsewhere while `agy` starts, it gives
`agy` another folder's agent text and file server command. The
tool limits of the session settings do not come from that folder. A drive letter changed while a review runs is
not handled. A new entry in a held folder is not prevented either: the
shared flow lists the snapshot's folders before the launch and after a run
that returned a verdict (`Assert-CrgPairedInputSnapshot`) and observes
nothing in between, so an entry that is in `.agents` only while `agy` runs
is not seen.

`Save-CrgReviewHostForensicCopy` keeps each log through
`Write-CrgPairedHostEvidence`, under a name that must be free. The stream
and stderr files of the Claude and Gemini hosts and the liveness log are
read through a handle, as above, and the Codex host's files by name. The source is opened
refusing writers, so that a complete copy is of a file that did not change
while it was read, and a copy takes the length the source shows once it is
open and no more. A file is kept as `<name>.partial-copy`, with a warning
that says which case applies: when another handle on the file refused that
open and the file was read as it stood, when the capture of the program's
output did not complete or a write to the file failed, and, for the
liveness log, when the heartbeat was not confirmed stopped. The complete
name says that the file was at rest and was copied whole. It does not say
that the writer wrote every record it meant to: a heartbeat that had to
drop an append says so on the console, once.

The host performs no
ambient Git scope capture, loose prompt/mode/consistency lookup or
public/default output selection.

`Open-CrgPairedHostInput` in `paired-preparation` accepts the internal invocation
fields plus HostScriptPath and Backend. The executed path must have the selected
`releases/<manifest-digest>/scripts/<backend>/auto-review.ps1` shape; the bounded
held manifest hashes to that identity. Read the prompt template from the same
release, acquire the parent snapshot through `Open-CrgPairedReadContext`, run the
complete file/bundle reader with the supplied pins and assert the exact namespace.
The live coordinator independently verifies and retains all runtime payloads;
the child path/hash check cannot authenticate an unapproved release by itself.

OutDir must already be the coordinator-owned private directory
`<private-git-dir>/crg-review-state/runs/<operation-id>/<attempt>` named by the
captured unit. Attempt names are bounded lowercase ASCII letters/digits/hyphens.
No public logs path or environment-selected pending destination participates.
The private coordinator owns path custody and output retention through child
completion. Runtime/input readers remain held by the host as well.

`New-CrgPairedHostScratch -Prefix -FileNames` in `paired-diff` creates the
host's scratch folder under `%TEMP%` and, inside it, every working file the
run writes, each as a new entry through its parent's handle; a taken name
and a device name are refused. It keeps a handle on the folder and on each
file until `Close-CrgPairedHostScratch -Scratch`. The handle on the folder
denies rename and deletion of the folder. The handle on a file has attribute access only and
shares everything, so the host, its runner and the provider program write and
read the file by path as before, and a file that no writer reached stays
empty. A host passes the folder handle to the provider snapshot constructor as
`-ExpectedTempParentHandle` and closes the scratch only after
`Complete-CrgPairedHostInput` returned true.

`Close-CrgPairedHostScratch` deletes exactly the files the scratch was created
with and then the folder; it lists nothing and deletes nothing by path. A file
is deleted through a handle that excludes every other reader, writer and
deleter, and only when that handle and the handle held since creation show the
same file while both are open. Another entry under the name, a file not
confirmed to be an ordinary single-link file and a file that cannot be opened
exclusively within a short fixed time are left in place; no attribute is
changed. A deletion counts when the name is then absent from the held folder
(Win32 error 2). The folder is deleted only when it is then empty, so a file written under
a name the scratch was not created with keeps the folder in place. The hold on
the folder has no delete access, because the provider snapshot pins the
folder, so the close exchanges it for an owning handle and requires the same
folder; a folder that cannot be opened again as the same folder is reported
as not removed.

`Ok` is true only when the folder's name is confirmed absent from `%TEMP%` and
`Left` is empty. `Left` names, with the reason, each file or folder that is
not confirmed removed. A host prints `Left` as warnings and keeps the exit
code of the review. When paired completion is unconfirmed the host does not
close the scratch, leaves the folder in place and exits 3, as before. These
functions use a native type of their own in `paired-diff`, separate from
`CrgAttributeNeutral.NativeV1`, whose members are fixed.

`New-CrgPairedProviderSnapshot -InputBundle -RuntimeTemplateBytes -TempParent
-Backend` revalidates and copies the input into a separate owned provider root
(and accepts optional `-ExpectedTempParentHandle` to verify the opened scratch
parent matches a retained handle identity).
For a live review, `Open-CrgPairedHostInput` binds the private constructor to
the authenticated bundle and held read context from the executed runtime.
Provider scratch setup receives the runtime manifest and scratch state. The
bound constructor accepts scratch and provider options and materializes the
authenticated input. The provider snapshot still verifies the complete path
set and digests through the new file and directory holds before use.
The original parent input remains unchanged. Evidence files retain the fixed
names above directly beside REVIEW_SRC. Codex receives a runtime-owned root
AGENTS.md trust frame; candidate instructions remain exclusively under REVIEW_SRC.
For `-Backend gemini`, `-GeminiRuntimePaths` supplies runtime-owned
`PowerShellExe`, `McpServerScript`, and `AgentSystemPrompt`
values (each path by drive letter, or by the volume's GUID as a host that
holds the files names it) and materializes an isolated `.agents/` harness beside `REVIEW_SRC`
(`snapshot-inventory.txt` in `crg-gemini-snapshot-inventory v1` format with
explicit empty `dir` records,
`agents/crg-reviewer/agent.md`, and
`plugins/crg/{plugin,mcp_config}.json` using LF-only UTF-8). The
`scripts/gemini/search-mcp.ps1` stdio MCP server verifies `snapshot-inventory.txt`
against `-InventorySha256` and exposes read-only `list_files`, `read_file`, and
`grep_files` tools. It serves the files of that inventory by relative path and
no others, refuses a link and a file with a second name, and serves bytes only
with the length and SHA-256 the inventory gives; it holds checked text in memory,
so that a search does not read the files again.
`agy` cuts a tool answer above 10,240 bytes and drops its middle, so an answer
holds one page that stays below. The first line of an answer to `read_file` gives
the lines shown and names every remaining page of the requested range (above a
fixed number of pages, the place where to go on); that of `grep_files` and
`list_files` counts what did not fit, per file or folder. The line stands before
any file content, so that no content can pass for it.
`scripts/gemini/auto-review.ps1` is the Gemini review host: the shared flow
with Gemini's provider part, launching `agy` 1.5.21 or newer in headless
`stream-json` mode with `--agent crg-reviewer` and a session settings file
that carries the tool limits: review is requested for an action no allow
rule covers, the only allow rule is `mcp(crg_search/*)`, and deny rules name
commands, file writes, built-in file reads and URL access. The host documents the tool restrictions and the limits of verification. The agent definition and the file server are
the second layer. As the Codex and Claude hosts do, the host removes the
trailing whitespace of the response and gives that one text to the shared
classifier and to the artifact.
The host adds no verdict rule of its own. It does not check that the
stream shows the capture being read, and it checks no layout of a verdict
beyond that classifier and the refusal named below. The reader of successful
artifacts gives a Gemini body to the same classifier and refuses a body with
a line that begins, after spaces or tabs, with `=`, as for Claude; the host
ends such a run with exit 3.
The host takes `agy` from its
installer's folder (`agy\bin` below the user's local application data
folder, asked of the system and not read from a variable) and from
nowhere else. The CLI may retain conversation data in its user profile. The host requests no retention setting. The host never returns
exit 4: every `ERROR` result record
fails closed as exit 3, because no `agy` exhaustion error text is known, and
the exhaustion readers refuse `gemini`.
`Open-CrgPairedHostInput` supplies the
Gemini tool rules, and `bootstrap.ps1` packages the Gemini scripts into a
release. "Review schedule" below says when Gemini reviews.
The delivered prompt combines fixed paired framing, governing mode, compiled
governing `PROMPT.md` and the closing question. Reviewers receive the scope's policy-authority
statements inline. The prepared-file reader compares `SCOPE.md` against the
scope rendered from the pinned unit before the host includes the complete file
as captured data. Larger scopes and other renderings remain available through
the evidence file. The host includes the complete canonical consistency
envelope for `skipped-not-configured` and `skipped-not-in-diff`. Reviewers read
a produced envelope, the complete diff and the commit message from the
snapshot. Existing provider tool restrictions,
ancestor-instruction checks, launch, liveness and semantic verdict logic remain.
Codex additionally corroborates each runner's reported exit file with that
current Process object's observed exit; a mismatch is invocation failure, never
exhaustion or a verdict.

The coordinator supplies exactly one nonempty, case-exact Path entry in the
raw child environment. The host asserts that native block instead of repairing
inherited aliases through a managed setter; PowerShell 7 can bind a
null string as empty and leave an alias present. A different/ambiguous child
environment refuses rather than changing the captured executable search path.
Before provider/helper children launch, the host joins a fresh non-breakaway
Windows job used to count the host and all descendants. Unsupported assignment
refuses before launch. The outer coordinator separately owns kill-on-close
lifetime containment for the entire review host; local accounting is not a
substitute for that parent duty. `Complete-CrgPairedHostInput -HostInput
-ProviderSnapshot` accepts a null snapshot on early failure and returns one
boolean. After a bounded drain, require only the current host to remain in the
local job before exact snapshot cleanup. Unavailable counts, remaining children,
changed input or unconfirmed cleanup preserve scratch and force invocation
failure. Read leases are disposed without deleting the parent input. No root
process exit or artifact alone proves descendant quiescence.

`paired-process.psm1` supplies the parent-owned launch boundary, independently
of the host's local child accounting. `Start-CrgPairedReviewProcess` accepts an
explicit executable, argument array, working directory and raw environment
entries. Create the review host suspended, assign a private non-breakaway
kill-on-close job, then resume; failed assignment never resumes the process.
The raw environment must contain exactly one nonempty case-exact Path entry.
An optional caller-owned writable synchronous TranscriptStream supplies one
duplicated handle for combined stdout/stderr; no output path is accepted by
the process primitive. The caller retains the private stream and reads/hashes
the transcript only after complete job quiescence. Standard input and the
default inherited-output form remain unchanged. Provider selection/exhaustion
details stay in the private transcript rather than changing caller-facing PASS.
The caller owns policy, canonical environment construction and input/output
custody; this primitive does not discover a provider or grant review authority.

`Wait-CrgPairedReviewProcess` observes actual root exit and whole-job active
process count while retaining ownership. `Complete-CrgPairedReviewProcess`
closes only after observed root exit and zero active processes.
`Stop-CrgPairedReviewProcess` requests termination and bounded drain but retains
handles; `Close-CrgPairedReviewProcess` performs the same quiescence check before
closing. Each returns one observation with exit/count/quiescence/closed/error
fields. Timeout or unavailable observation preserves ownership and inputs, never
permits cleanup or fallback. An uncertain failed launch carries the retained
session and observation in exception data for subsequent cancellation/drain.
These functions do not replace the live coordinator or successful artifact reader.

A passing paired review prints the non-blocking findings of each successful
attempt to the submitting session: one line with the provider and the verdict
file path, then QUALITY findings citing product code or configuration, QUALITY
findings citing records or documentation, and NOTE findings, in that order.
One reminder line follows, telling the session to delete a task the change
completes from its task lists once the change has landed: the session prints
it before central publication commits the result or recovery finalizes the
retained result. The print is
console output only; a print failure is reported on standard error, leaves
the PASS unchanged, and does not stop the next verdict's print or the
reminder. No separate follow-up record is written; the
findings stay in the review evidence. Each attempt's directory under
`<private-git-dir>/crg-review-state/runs/` keeps the coordinator's
`transcript.log`, the attempt's verdict when one was produced, and any
exhaustion sidecar the attempt wrote. When
central publication commits the reviewed result, receipt retention also
stores each counted attempt's transcript, and its verdict and exhaustion
sidecar when the receipt records them, as `leg-N-attempt-N.transcript`,
`.verdict` and `.exhaustion` records under the private
`refs/crg-pairs/<receipt-sha256>` (`docs/paired-retention-v1.md`).

`Write-CrgPairedHostEvidence -HostInput -Path` writes the verdict, the
exhaustion sidecar and a preserved errored body into OutDir from `-Bytes`,
and a copied activity, error or liveness log from `-Source` with
`-SourceLength`, the number of bytes to take. The file is created
new under a `.partial` name relative to the held OutDir, written and flushed
through the handle that creation returned, and renamed through that handle;
the rename refuses an existing name. `Assert-CrgPairedHostSuccessArtifact
-HostInput -ArtifactBytes -ScheduledPassCount` runs the origin's
successful-artifact reader over the bytes a host is about to report as passed.
When that reader refuses them, the host exits 3 and keeps the artifact as
`.refused.txt` in place of the verdict file. The JSON records that a
host's classifiers read are decoded with `ConvertFrom-CrgUniqueJson`
(`scripts/review-common.ps1`), which refuses a repeated member name.

`Write-CrgPairedExhaustionSidecar -HostInput -Path -Backend -SignatureClass
-ProcessOutcome` exclusively writes the existing `token-exhaustion` kind with
paired-v1 identity instead of reviewTreeOid. The host calls this writer only
after the unchanged positive provider-specific classifier succeeds. Missing
durable evidence prevents exit4. No synthetic verdict accompanies positive
verdict absence, and a parent must validate the entire identity and current
attempt outcome before scheduling the existing full-leg substitute.

`Read-CrgPairExhaustionBytes` in paired-governance accepts the captured unit,
object formats, descriptor/display digests, expected backend and scheduled pass
count alongside the complete sidecar bytes. Validate the exact twelve-field
flat machine-string schema without collapsing duplicate keys, including full
paired identity, scope, calendar-valid producer timestamp and the actual
provider-specific signature/outcome grammar. Unknown or legacy single-tree
fields refuse. Codex errored-pass counts must fit the scheduled complete leg;
Claude requires the existing single-pass invocation/error-envelope outcome.
The reader performs no file or provider operations and returns
ReadyForPublication=false. Matching metadata never proves actual exit4,
positive classification or complete descendant drain; the live parent owns
those observations before automatic substitution.

### Byte-buffer API implemented before host integration

`scripts/paired-review-input.psm1` exposes:

```text
Read-CrgPreparedPairDescriptorBytes -Bytes -ExpectedSha256 -GoverningConfigBytes
Read-CrgPreparedPairBundleBytes -DescriptorBytes -ExpectedDescriptorSha256
  -Buffers -GoverningConfigBytes -CandidateConfigBytes
  -PublicTreeBytes -PrivateTreeBytes -RuntimeTemplateBytes -ContextBlobBuffers
```

`Buffers` is an exact, case-sensitive fixed-name map of byte arrays for the
bundle table below. `ContextBlobBuffers` maps each inventoried blob leaf's exact
canonical path to byte-array content; gitlinks have no blob buffer. Empty arrays
are valid content, null/non-byte values are not. Parameters are explicit data,
not filesystem selectors. The caller owns bounded acquisition and custody.

The caller imports `private-governance`, `paired-governance`, `paired-tree`,
`review-preparation` and `project-preparation` from the same retained approved
runtime. RuntimeTemplateBytes is the exact independently retained runtime prompt
template, including document-role policy boundaries. The byte reader resolves
exported dependencies among already imported functions by module and command
name. Candidate preparation reading resolves the private paired candidate reader
within the module of the selected governing reader. Mode rendering resolves the
private formatter and applicable ref validator within the exact selected
project-preparation module. Missing or ambiguous
dependencies refuse without ambient module autoload. Module names do not
authenticate runtime files, so retained-runtime provenance remains an explicit
caller obligation.

The descriptor reader checks exact grammar/digest and consistency selection
against `Read-CrgProjectConfigBytes` output. The bundle reader reuses
`Read-CrgReviewUnitBytes` and `Read-CrgPairedTreeBytes`, checks all fixed digests,
leaf identity/content correspondence and finite consistency evidence. The
candidate config bytes must equal the regular private candidate leaf at
`.crg-project/project.conf`. A touched report is recomputed from the selected
candidate blob and raw-domain patch; a malformed/indeterminate or mismatching
envelope refuses. An alleged untouched name-status cannot hide a positively
parsed section in that raw patch. Leaf and message bytes also reproduce the
named Git blob OIDs using the respective object format; existence, retention
and listing-to-pinned-tree provenance still require the caller's actual capture.
Live capture passes its checked tree entries and leaf map to the private
constructor. The constructor verifies the listings, object formats and
recompiled ownership configurations against that result before building the
inventory. The prepared-file reader independently builds its tree model and
owns the listing bytes used for caller pin checks before reading any context
leaf.

Both preparation buffers must match exact compilation with the required kind,
unit runtime identity and supplied runtime template. Within a single pair, the
compiler can reuse the governing render under the complete candidate byte
comparison specified in `project-preparation-v1.md`. Each config must match
the corresponding explicit config input. PROMPT.md must equal the governing
compiled prompt. PROJECT-MODE.txt must equal New-CrgPairedModeBlockBytes with the
unit's private-parent OID. Candidate values and mode are checked against regular
private candidate blobs; candidate role paths must resolve to regular blobs.
Non-file mode presence refuses here rather than inventing absent-mode evidence;
metadata tree parsing alone does not implement non-file materialization support.
Governing inputs still require independent preceding-tree provenance.

Returned metadata includes descriptor/unit fields, exact buffer digests,
recompiled preparations, context leaf identities, consistency state and decoded
display buffers. Success
is explicitly `descriptor-metadata-only` or `bundle-metadata-only`, with
`ReadyForReview = false`. The bundle's `PendingBindings` names preceding private
config/values/mode/role provenance, scope/display-diff/history projection,
pinned Git object/diff capture, private message-blob provenance, materialization/
custody and retained runtime. The descriptor's pending fields name governing
config provenance and retained runtime/custody. The compiler owns the preparation
encoding; no returned metadata becomes an approval token.

## Descriptor grammar and fixed bundle

### Staged Git acquisition into the byte constructor

`scripts/paired-preparation.psm1` supplies the dependent internal
`Get-CrgCentralStagedReviewInput -ProjectContext -OperationId -PreviousPairSha256
-MessageBytes -TempParent -MaximumBlobBytes [-PreparationTimer]` interface.
The caller imports the capture, compiler and bundle modules from the retained
runtime first. No launcher operation or public caller override is added here.

The optional `-PreparationTimer` accepts a caller-started `Diagnostics.Stopwatch`.
When supplied, timing requires exactly one imported `Write-CrgPhaseTiming` from
`central-context` at the selected retained runtime module path. The timing writer
reports elapsed milliseconds and restarts the stopwatch at each boundary.
`commit.preparation-indexes` follows copied-index tree identity comparison and,
for unchanged trees, tree listing capture. For changed trees,
`commit.preparation-sources` follows diff, tree listing, preparation source and
context blob capture. `commit.preparation-bundle` follows history acquisition and
bundle assembly, including derivation and verification of the message digest and
blob ID. Timing leaves operation and runtime custody with the live coordinator.

Capture and check the attached project record against the explicit context,
then capture both retained indexes. Two unchanged trees return HasChanges=false
without generating a review unit, diff or message object. Otherwise capture
preceding preparation from the recorded parent trees and candidate preparation
from the staged trees, compile both with the retained runtime prompt bytes,
validate the full preceding/candidate ownership union, and read every blob leaf
from the original domain. Caller bounds apply per blob; no fixed aggregate
project-size quota applies. Every declared context file remains mandatory,
without truncation or omission.
Symlink bytes and gitlink metadata remain data, not materialization support.

Capture both raw-domain diffs and pinned histories, and pass the exact message
bytes to the deterministic constructor for the review-unit digest and private blob
ID. The live coordinator writes and verifies the message object after passing
review and live publication checks. Identity fields come from captured association,
parents, indexes and runtime; only the live coordinator supplies the operation and
preceding-pair IDs. The result retains indexes, both source bindings, context bytes
and assembled bundle. All successful results have ReadyForReview=false.

This command performs Git preparation, not approval. The preceding-pair digest
is an identity input, never proof that current parents were approved. The live
coordinator must establish that relation before calling, retain all source and
scratch custody, and complete object retention, materialization, provider-child
provenance and final guards before publication. No receipt is invented, no ref
or index is rewritten, and no environment variable substitutes for these duties.

### Deterministic byte assembly

`New-CrgPreparedPairBundleBytes` constructs the existing descriptor/bundle from
explicit IdentityFields, PublicObjectFormat, PrivateObjectFormat,
GoverningPreparationBytes, CandidatePreparationBytes, PublicTreeBytes,
PrivateTreeBytes, RuntimeTemplateBytes, ContextBlobBuffers and EvidenceBuffers.
IdentityFields contains only operation/project/attachment, actual public worktree
and Git/common/private Git directories, both refs/parents/candidate trees,
previous-pair and runtime-manifest-sha256. Derived preparation/diff/report/message
digests and the message blob OID are calculated, never accepted as overrides.

EvidenceBuffers is an exact case-sensitive map of raw byte arrays:
public.patch, private.patch, public.stat, private.stat, public.name-status,
private.name-status, public.history, private.history and COMMIT-MESSAGE.txt.
The constructor verifies both preparations, validates the full candidate tree
ownership union and every supplied blob, builds an ordinal context inventory,
and uses the same consistency producer as the reader. PROMPT.md and mode come
only from the compiled preparations. Display diff combines the raw patches beneath
fixed domain labels without changing either raw patch. History capture separately
enumerates pinned commit identities and length-frames exact raw commit-object
bytes, without pretty-format recoding. The assembler verifies each object's Git
identity, the domain's captured parent and bounded distinct entries before display.
`Get-CrgPreparedHistoryBounds` supplies the shared bounds: at most twelve commits
per domain, 2,097,152 bytes per raw commit object, 25,166,818 framed bytes per
domain and 50,331,648 raw object bytes across both domains. The per-object limit
matches verified published commits, including the accepted 1,048,576-byte message
and Git headers. Overflow refuses rather than shortening messages or history.
COMMIT-LOG.txt carries a data-only authority header and machine-authored
domain/commit labels; the header states that its entries are earlier commits,
so a message there is context and never a finding. Every raw content line, including commit metadata, receives
the quote prefix after injective byte escaping: backslash becomes `\x5C`, LF
separates quoted lines, and every other byte outside printable ASCII becomes `\xNN`.
Raw object identity and framing remain separate from that display transformation;
the descriptor binds the displayed channel through retention and fresh-review
recovery. Display escaping does not alter raw patch or message identity.
The rendered history limit is 201,392,128 bytes: four times the combined raw
limit plus 65,536 bytes for fixed authority, domain and commit framing. LF and
quote prefixes consume at most three characters per raw LF; other escaped bytes
consume at most four, so full admitted raw history remains representable.
Prepared file readers require an explicit `MaximumHistoryBytes`, clamped to this
closed limit, independently of `MaximumBufferBytes`. The common provider host
supplies the complete history bound while preserving the ordinary 20 MiB buffer
limit. Retention uses the same history leaf bound without a fixed aggregate
metadata quota. Provider context/request limits remain independent:
valid history can exceed a provider's complete-input capacity without being
malformed; such a failure supplies no review approval or truncation authority.
SCOPE.md derives from the identity fields and states the preceding/candidate
governance boundary. No arbitrary displayed scope, prompt, mode, report or
inventory is accepted. Before return, the bundle reader checks the assembled
bytes and verifies that the preparations compiled in this call match the
origin's governing reader, kinds, buffer digests, unit runtime and template.

Success returns DescriptorBytes, DescriptorSha256, Buffers and Metadata, with
ReadyForReview=false. This is deterministic data assembly, not Git acquisition,
materialization, provider launch or approval. Pinned-history/object provenance,
preceding approval, message retention, and live custody remain caller duties.
Initial attachment still does not use fabricated parents or a previous receipt.
Input/returned byte arrays are data, not an immutable capability; the coordinator
owns lifetime and rechecks exact serialized hashes at the materialization boundary.

`prepared-pair.txt` uses strict UTF-8/no BOM, LF only and a final LF. Maximum
16,384 bytes. Reject CR, NUL, DEL, other C0 controls, blank/comment records,
unknown fields, duplicates and different ordering. Fields are exactly:

```text
crg-prepared-pair v1
review-unit-sha256 <sha256>
public-object-format <sha1-or-sha256>
private-object-format <sha1-or-sha256>
consistency-document <selection>
context-inventory-sha256 <sha256>
display-diff-sha256 <sha256>
scope-sha256 <sha256>
prompt-template-sha256 <sha256>
project-mode-block-sha256 <sha256>
public-stat-sha256 <sha256>
private-stat-sha256 <sha256>
public-name-status-sha256 <sha256>
private-name-status-sha256 <sha256>
commit-log-sha256 <sha256>
```

`sha256` is exactly 64 lowercase hexadecimal characters. One ASCII space
separates a field name from the value. `selection` is exactly `-`,
`public <canonical path>`, or `private <canonical path>`, using the scoped
configuration grammar in `private-governance-v1.md`. Object formats are literal
`sha1` or `sha256`, verified against the actual associated databases. No path,
object format or selection is an executable selector or authority override.

All files below have fixed names relative to the owned descriptor directory;
the descriptor cannot redirect a file to an arbitrary path. Digests cover exact
raw bytes without newline normalization. Empty evidence files remain real files
with the digest of empty bytes, not missing-file exceptions.

| Bundle path | Binding |
|---|---|
| `review-unit.txt` | `review-unit-sha256`; exact receipt identity prefix described below. |
| `governing.preparation` | Identity prefix's governing-preparation digest. |
| `candidate.preparation` | Identity prefix's candidate-preparation digest. |
| `public.patch`, `private.patch` | Identity prefix's respective raw-domain diff digests. |
| `PLAN-CONSISTENCY-REPORT.md` | Identity prefix's consistency-envelope digest. |
| `COMMIT-MESSAGE.txt` | Identity prefix's message digest and retained private blob. |
| `context-inventory.txt` | `context-inventory-sha256`. |
| `DIFF.patch` | `display-diff-sha256`. |
| `SCOPE.md` | `scope-sha256`. |
| `PROMPT.md` | `prompt-template-sha256`. |
| `PROJECT-MODE.txt` | `project-mode-block-sha256`. |
| `public.stat`, `private.stat` | Respective stat digests. |
| `public.name-status`, `private.name-status` | Respective name-status digests. |
| `COMMIT-LOG.txt` | `commit-log-sha256`; labeled pinned-domain history only. |
| `REVIEW_SRC/` | Exact validated context inventory and both pinned Git trees. |

`review-unit.txt` is the exact `crg-pair-receipt v1` prefix from that header
through the `message-sha256` record's LF, as defined in
`private-governance-v1.md`. No `review-unit-sha256` record, results or review
attempts occur inside the prefix. This is not a complete receipt. Strictly parse
the prefix with `Read-CrgReviewUnitBytes -Bytes -PublicObjectFormat
-PrivateObjectFormat` from `scripts/paired-governance.psm1`; the result supplies
`Schema`, `ReviewUnitSha256` and `Fields`. Construct prefixes with
`New-CrgReviewUnitBytes -Fields -PublicObjectFormat -PrivateObjectFormat`,
retaining the same canonical receipt identity
validation. Do not introduce another prefix parser, placeholder results or a
historical PASS. The prefix binds operation/project/attachment,
actual database/worktree identities, refs, parents, both trees, preceding pair,
runtime, both preparation buffers, raw patches, report and message. The live
parent corroborates those fields before accepting child output.

The preceding approved preparation supplies compiled configuration, project
values/roles, governing mode and trusted prompt context. The candidate buffer
supplies the distinct proposed preparation for review. The compiler owns the
buffer encoding; the descriptor binds exact already-compiled bytes, not a
second configuration parser. Validate each displayed prompt/mode/scope buffer
against that captured preparation and pinned context before writing the
descriptor. Candidate instructions never become trusted root framing. The
expected descriptor digest binds the entire bundle presentation in addition to
the receipt's review-unit identity; neither digest substitutes for live custody.

## Exact context and collision refusal

### Retained filesystem snapshot

The central-only `paired-diff` module also owns
`New-CrgPairedInputSnapshot -CapturedInput -RuntimeTemplateBytes -TempParent`,
`Assert-CrgPairedInputSnapshot -Snapshot`, and
`Close-CrgPairedInputSnapshot -Snapshot`. Reuse the existing native relative
create-new, ordinary-file/directory identity and exact-cleanup helpers; no
executable wrapper or renderer SelfTest is loaded.

Revalidate the complete captured bundle before creating any snapshot path.
Create a unique owned directory below the explicit private temporary parent,
write the descriptor and fixed buffers, and materialize the exact REVIEW_SRC
namespace. Also retain both raw tree transfer files and return their independent
PublicTreeSha256/PrivateTreeSha256 pins for the host invocation. The v1 descriptor
and fixed bundle remain unchanged. Ordinary binary files are byte-exact;
explicit empty Git directories remain directories. Symlinks and gitlinks are
unsupported by this initial materializer and refuse before creating files.
Every file is created relative to a retained parent and remains read-shared
without write/delete sharing; content hashes and ordinary single-link identity
are checked through retained handles. Recheck the complete path/type set and
digests before passing a snapshot to a host.

The returned snapshot is retained input, not a provider working root or review
approval. `Read-CrgPreparedPairFiles` reads that snapshot using the live caller's
retained `ReadFile -Path -Maximum` callback. The caller supplies the descriptor
and two raw-tree digest pins, expected retained runtime identity/template and
explicit per-buffer/blob byte bounds. Require one present
byte-array result within each bound. Parse the digest-bound descriptor fields
before interpreting object formats, canonically validate private copies of both
preparations, and validate the complete paired tree namespace before resolving
REVIEW_SRC leaves. Before returning metadata, the bundle reader verifies that
the preparations read in this call match the origin's governing reader, kinds,
exact buffer digests, unit runtime and template. Ordinary source bytes remain
exact. This reader supports the same regular-file modes as the materializer.

The callback owns no-follow directory/file leases through child completion;
the live host/coordinator still checks the exact materialized namespace. This
reader neither creates/deletes files nor claims native custody from a callback
result, and returned ReadyForReview remains false. A saved snapshot plus matching
digests cannot establish preceding approval or replace current-run provider and
publication checks.

`Open-CrgPairedReadContext`, `Assert-CrgPairedReadContext` and
`Close-CrgPairedReadContext` provide the host's native input read leases through
the existing paired-diff native boundary. Opens are relative to retained ordinary
directory handles, regular files deny write/delete sharing, and assertions bind
file bytes plus the complete namespace to the validated bundle. Directory readers
share delete access to coexist with the coordinator's retained DELETE-capable
creation handles; the live coordinator still owns namespace custody and must not
release or delete the snapshot before every child is quiescent. Reader close
only releases handles and never deletes coordinator-owned input. No standalone
read context supplies preceding approval or provider-exit evidence.

Provider snapshots additionally project the validated `PLAN-CONSISTENCY-REPORT.md`
bytes to the governing template's canonical
`CODEX_REVIEW_EVIDENCE/PLAN-CONSISTENCY.txt` path under the same retained custody.
The provider-only copy does not change the parent input namespace, descriptor
or compiled prompt bytes.

Candidate instruction files remain below REVIEW_SRC. A review host
still establishes trusted root framing, ancestor-instruction isolation, exact
descriptor acquisition and provider restrictions. No instructions from this
snapshot are implicitly loaded as trusted root policy.

The live owner closes the snapshot only after all launched children are
confirmed quiescent. Close performs the existing identity-matched cleanup;
uncertain cleanup preserves/reports residual paths and never recursively deletes
a replacement. A constructor failure uses the same cleanup without launching a
child. Snapshot objects and descriptor hashes do not establish preceding approval,
current-run PASS or permission to publish.

Capture both complete candidate trees and required unchanged context even when
only one domain changes. Validate both Git namespaces and the union before any
materialization. Retain the existing Windows tree-path/type checks; additionally
reject public/private leaf/type overlap, case aliases, file/directory collisions and paths
contradicting the union of preceding/candidate private inventories. No overwrite
priority, public copy of private objects, private Git alternates or synthetic
combined Git tree is permitted.
Ordinary exact-case directory containers may be shared: public
`docs/requirements.md` and private `docs/PLAN.md` coexist below `docs/`.
Original per-domain directory entries validate each namespace but do not become
duplicate mixed-domain inventory entries.

`context-inventory.txt` is strict UTF-8/no BOM, LF with final LF, starting with
`crg-pair-context v1`. Each following record is exactly:

```text
entry <public-or-private> <mode> <oid> <sha256-or-dash> <canonical path>
```

Records are ordered by canonical path using ordinal comparison; duplicate paths
or Windows aliases refuse. Split the first five spaces only, preserving literal
spaces inside the path. Path admission uses the existing validated Windows
tree-path model through `Read-CrgPairedTreeBytes`, not shell/pathspec
interpretation. Inventory records describe every non-`040000` leaf exactly once,
not directory containers. `oid` must match the named domain's object format and
supplied tree entry; the pure parser cannot authenticate that listing against a
Git database. Blob modes `100644`, `100755` and `120000` carry exact blob-byte
SHA-256 values; mode `160000` carries dash and no blob buffer. Before activation, the materializer
must support every accepted tree-entry type explicitly; a symlink/gitlink cannot
silently become an omitted file or followed external tree. Unsupported entry
types refuse before launch. Metadata acceptance of a symlink/gitlink is not
materialization support or authority to follow a target. Regular-file and
symlink blob entries never accept dash.

`REVIEW_SRC/` contains the canonical union, not an authority-bearing checkout.
Every materialized regular file must match the inventory's raw digest and named
Git blob; no undeclared path may appear. Original domain/mode/OID remain in the
inventory for citations and identity checks. All candidate AGENTS, CLAUDE,
configuration, values, history and mode files stay below this data boundary.
Required unchanged governing context must be distinguishable from proposed
candidate context. The child cannot replace pinned preparation by rereading
live private HEAD, ambient configuration, or loose project files.

## Raw-domain parsing versus displayed evidence

Capture each domain's patch/stat/name-status against the recorded parent and
candidate tree using existing attribute-neutral acquisition. Keep raw patches
unaltered. `DIFF.patch` is the exact labeled combined presentation for reviewers;
display labels and omission evidence may occur there. `display-diff-sha256`
and the artifact's `DIFF-SHA256` always hash those displayed bytes, not either
raw patch, a recomputed approximation, or the context inventory.

The preceding approved `consistency-document` selects either the public or
private raw patch, corresponding name-status and regular candidate document
blob. Public nested requirements remain supported. The configured selection
must match the approved inventory and actual candidate blob. Candidate config
changes are review data and cannot disable the preceding duty or authorize
different rules for the current review.

For a touched configured document, call `Get-PlanConsistencyReport` with exact
candidate text, that domain's raw patch and the exact configured path. Never
feed combined labels, skipped-untracked footers or the other domain's patch
into the parser. Disabled configuration yields `skipped-not-configured`;
verified absence from the selected domain's name-status yields
`skipped-not-in-diff`. Missing/failed acquisition is not verified absence.
Preserve existing supported input decoding and fail-closed diagnostics.

Generate one envelope and validate with `Test-PlanConsistencyEvidenceEnvelope`
before any host launches. A produced report's documentary findings retain
the prompt's treatment (QUALITY only for drift the change adds or causes);
missing/malformed or required indeterminate evidence
retains the existing refusal/BLOCKER boundary. Only validated PreparedPair inputs can
use this shared producer. Every host presents the same report and the same
consistency instructions; the tool rules of the prompt are each provider's
own.

## Explicit paired artifact identity

Paired output extends producer-owned metadata, not the reviewer verdict body
protocol. A Codex, Claude or Gemini host writes exactly these ten header
lines, then one blank line, then the existing semantic verdict body:

```text
REVIEW-INPUT: paired-v1
PREPARED-PAIR-SHA256: <sha256>
REVIEW-UNIT-SHA256: <sha256>
REVIEW-PUBLIC-TREE-OID: <public-oid>
REVIEW-PRIVATE-TREE-OID: <private-oid>
DIFF-SHA256: <display-diff-sha256>
REVIEW-BACKEND: <codex, claude or gemini>
REVIEW-EFFORT: <the requested Codex level, or n/a>
REVIEW-SEVERITY-CONTRACT: blocker-only
REVIEW-DURATION-SECS: <existing canonical duration value>

<existing verdict body>
```

The reader also accepts an artifact with `REVIEW-BACKEND: grok`, which no
host named above writes. Its header carries the lines
`REVIEW-REQUESTED-MODEL:` and `REVIEW-PROVIDER-METADATA:` after these
(`docs/v2.2-grok-reviewer-design.md`).

The wrapper emits metadata from validated captured inputs, never model prose.
`New-CrgPairArtifactBytes` and `Read-CrgPairArtifactBytes` in paired-governance
implement this metadata format. Both take the caller's exact review-unit bytes,
object formats, descriptor/display-diff digests and provider. The constructor
roundtrips through the reader; only the exact outer header supplies identity.
Quoted identity-looking lines in the body remain prose, not metadata. The reader
uses the existing provider effort/duration grammar. The complete artifact is
bounded to the existing artifact acquisition limit.
Returned VerdictText is unclassified: semantic verdict/group validation and
observed current child exit remain separate duties. These pure functions
perform no file I/O or provider calls and cannot enable paired review alone.

`Read-CrgSuccessfulPairArtifactBytes` takes the same reader parameters plus
the live caller's ScheduledPassCount. Classify with the shared pure
Get-VerdictExitCode in scripts/review-common.ps1, the same classifier the review
wrappers use, without changing category, severity or VERDICT precedence.
Claude and Gemini each require one unframed successful body: no line may
begin, after spaces or tabs, with `=`. Codex
requires
the exact producer pass separators, ordered contiguous pass numbers, matching
denominators/count and complete successful bodies; in a Codex body an
unknown or malformed separator, or content before the first separator,
refuses. A failed-closed envelope or any unsuccessful body refuses for
every provider.
Generated group boundaries retain the producer's LF framing; model prose within
a body retains the existing classifier semantics. The general metadata reader
continues to admit unsuccessful forensic bodies and does not gain success authority.
The successful reader returns per-pass classifications with
ReadyForPublication=false: saved successful text cannot prove current child exit,
required policy, runtime custody, completed review scheduling or publication guards.

Reuse existing effort/duration validation and semantic verdict/union checks.
There is deliberately no `REVIEW-TREE-OID`: no single real Git tree identifies
the pair. Paired readers
must recognize this exact era, not loosen legacy header allowlists or accept a
public-only identity as equivalent. Compare both tree OIDs, unit digest,
descriptor digest and displayed diff digest with the live parent's pins, plus
actual backend, required passes, current child exit and semantic result.

Existing private exhaustion evidence must retain this
same paired identity before attached mode activates. Exhaustion still requires the
existing positive classification and complete-leg automatic fallback. Claude
may emit an exhaustion sidecar and exit before constructing a verdict artifact;
record positive absence rather than fabricating a successful/empty verdict.
A protected change touches code that decides which providers review:
`scripts/paired-review-session.psm1`, which schedules the legs of a launcher
review. Protected changes retain separate complete review legs, one for
Codex and one for Claude. Positively identified
exhaustion permits automatic substitution without distinct effective providers;
mandatory pass coverage remains coordinator policy. This contract introduces no provider, quota switch or review bypass.

The smallest downstream change is an explicit paired-context arm in existing
SCOPED authority resolution and artifact projection. Supply the captured
preceding and candidate document bytes with original domain/path/OID and
paired identity; do not let a late default resolve
authority documents through public Git, current private HEAD, loose working
files or public logs. The same rule covers output-path selection, completion
capture and exhaustion sidecars. All paired
evidence remains private. An unchanged legacy reader must refuse paired input
or report unsupported format, never accept a partial single-tree projection.
No existing reader is broadened by this extraction unit.

Every artifact, descriptor and receipt is identity/forensics, never persisted
PASS authority. Only the live coordinator's current-invocation provenance plus
both guard sets can authorize publication. Recovery after process loss performs
fresh exact-pair review under retained preceding governance/runtime, including
when the recorded pair has already advanced both refs. Existing single pending
handoff and finite recovery rules remain owned by `private-governance-v1.md`.

## Integration acceptance boundary

The preparation module's verification is nine-function parity with the single declared
split-count exception, import/export/parse checks and bounded existing-input
function checks. No new suite or provider
invocation is needed for this extraction unit. A later host/coordinator unit
must implement descriptor custody, compiler bindings, both-domain materialization,
exact paired artifact readers/capture and live scheduling together before
claiming combined review works. No legacy inventory removal or runtime AST
loading is a shortcut for that integration. Byte-reader verification covers
only explicit in-memory metadata/content inputs; success cannot certify the
pending compiler, Git or filesystem bindings listed by the returned object.

## Live dispatch and first-attachment host integration

`scripts/paired-review-session.psm1` exports `Invoke-CrgPairedReviewSession` and
`Invoke-CrgFirstAttachmentReviewSession`, each requiring the retained runtime,
captured input and canonical authoring agent (`codex`, `claude`, or `gemini`).
The distinct first-attachment origin
uses runtime bootstrap authority, never a fabricated preceding pair. Every host
accepts `-PreparedOrigin paired-v1|first-attachment-v1` with exact descriptor and
public/private tree-transfer digest pins. Origin-specific readers and artifact
writers reject cross-origin records.

The dispatcher owns each suspended child in a private kill-on-close job, supplies
an explicit standard-handle inheritance allowlist and waits for observed root exit
plus zero active descendants before acquiring verdict evidence or releasing input.
After observing root exit with descendants still active, the coordinator allows
one bounded ten-second drain interval, then fails the leg and terminates what is
left of it. Unconfirmed cleanup retains native, input, output and transcript
custody. This post-exit bound imposes no wall-clock limit on a
reviewer host that remains alive and never substitutes for review acceptance.
Separate required review legs remain separate complete calls even when exhaustion
substitution selects the same effective provider. Saved verdicts supply no live
publication authority. The caller receives current review identity, legs, attempts
and private evidence location; final publication guards remain the caller's duty.

### Review schedule

`Get-CrgPairedSessionPolicy` holds the whole schedule. The size of a change is
its added plus removed lines, public plus private, read from the captured
stats. `$CrgReviewProviders` at the top of the module switches each provider on
or off; Gemini is off, and the comment there gives the reason. The reviewer is
a provider that is on and is not the author; between two, the last digit of the
operation id picks one. With no other provider on, the author's own reviews the
change; with none on at all, the review is refused.

| Change | Leg 1 | Leg 2 |
| --- | --- | --- |
| up to 400 lines | the reviewer, `results` | none |
| above 400 lines | the reviewer, `state` | same provider, `results` |
| changes `scripts/paired-review-session.psm1`, any size | Codex, `state` | Claude, `results` |

The question `state` sends the reviewer through the life of every piece of
state the change touches, `results` through worked cases of every behavior.
Codex reviews at `high`, Claude at `high` up to 400 lines and `xhigh` above,
Gemini at `xhigh`. Above 400 lines another enabled reviewer takes the place of
Gemini; without one, Gemini reviews the change once. The table does not apply
to a change to the module: Codex and Claude both review one, whoever wrote it.
After exhaustion the other of Codex and Claude, if on, takes the leg with the
leg's question and its own level, even when that provider wrote the change: a
review by the author's own provider is accepted over a stalled gate (operator
decision of 2026-08-22).

Two legs run at the same time on the same retained input. Neither prompt
mentions another reviewer. A leg that blocks, fails or is replaced does not
stop the other one; the round passes only when every leg has passed.

### Snapshot ownership and attempts

Snapshot-construction exceptions retain partial ownership and exact cleanup state.
Every host retains the original failure and refuses generic scratch cleanup after
such a failure. No pathname-based retry may reinterpret disposed custody as an
owned snapshot. Successful construction retains the existing exact cleanup path.

Each review leg permits at most two attempts. Central capture and retention
require complete source without a project aggregate quota.

The operator code unit-test ban applies to this integration. Source inspection,
static parse, native compilation, ordinary operation, functional validation,
and mandatory review provide verification. Older fixture or suite references
remain historical; live testing, manual checks, ordinary program runs, and
functional validation remain permitted.
