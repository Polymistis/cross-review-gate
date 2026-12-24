# Adversarial review wrapper for Codex CLI. This file holds what is particular
# to Codex: the arguments, the concurrent passes and the reading of their
# results. The flow around those is Invoke-CrgReviewHost in
# scripts/review-common.ps1, which every wrapper runs.
#
# ISOLATION MODEL (redesign to prevent reviewer worktree corruption):
#
# The reviewer is NEVER given the live git repo. Earlier this wrapper ran
# `codex exec --dangerously-bypass-approvals-and-sandbox` with cwd = the live
# worktree and a prompt telling Codex to fetch the diff via git. Codex (an
# autonomous agent carrying its own plugin-marketplace git scaffolding) spliced
# a foreign tree into `.git/worktrees/<wt>/index`, producing thousands of
# phantom missing blobs, failing `git fsck`, and self-blocking every commit.
#
# Now: the prepared review evidence -- the exact diff and the COMPLETE
# source tree at the reviewed revision -- is copied into a throwaway
# directory OUTSIDE any git repo and outside the ACL-restricted repo path.
# Codex is invoked there with NO bypass and sandbox/approval locked down
# via per-invocation `-s read-only -c approval_policy="never"` flags
# (NOT via global config:
# the user runs Codex outside the review process too) and NO
# git: it can read the full codebase to do integration-boundary review, but
# there is physically no `.git` to corrupt and no write capability. The
# scratch tree is deleted after the verdict is parsed.
#
# Exit codes (2026-07 severity contract: only BLOCKER aborts; QUALITY is a
# non-blocking finding):
#   0 = PASS. Sub-cases that all pass the gate:
#       (a) CLEAN - no findings, verdict line is `VERDICT: CLEAN`
#       (b) NOTE-only - one or more NOTE findings (informational), no
#           BLOCKER or QUALITY, verdict line is `VERDICT: NON-BLOCKING`.
#       (c) QUALITY-only - one or more QUALITY findings, no BLOCKER,
#           verdict line is `VERDICT: NON-BLOCKING` (a line under the
#           retired NON-BLOCKER prefix is refused, exit 3). QUALITY does NOT
#           abort the gate; the
#           QUALITY and NOTE findings are shown to the submitting session,
#           grouped by what each cites, to fix, keep as a task or drop: the
#           paired session shows them from the verdict file
#           (paired-governance.psm1). The gate records none of them as a task.
#       A consumer should treat a NOTE- or QUALITY-bearing verdict as a
#       pass WITH awareness that the verdict file still contains those entries
#       (do not relabel it CLEAN).
#   1 = RETIRED (was: QUALITY/NON-BLOCKING). The 2026-07 contract made QUALITY
#       non-blocking, so this wrapper no longer returns 1. Documented so a stray
#       exit 1 from an OLD cached wrapper is recognizable; the gates treat an
#       unexpected exit 1 as fail-closed. (A pre-rewrite verdict with no category
#       block is still malformed -> exit 3, regardless of prefix.)
#   2 = BLOCKED. One or more BLOCKER findings WITH a present `VERDICT:` line
#       (even a wrong/malformed-word one -- BLOCKER takes precedence over an
#       inconsistent line). BLOCKER findings with NO `VERDICT:` line are
#       malformed output and fail closed (exit 3), not exit 2.
#   3 = invocation failure (a start PowerShell refuses, an error the wrapper
#       does not handle, codex error, bundling error,
#       malformed verdict line -- INCLUDING a BLOCKER verdict with a
#       missing/duplicate `VERDICT:` line, etc.), and a passing review whose
#       artifact the paired review session's successful-artifact reader
#       refuses
#   4 = TOKEN EXHAUSTION (operator fallback ruling 2026-08-22: when one backend
#       runs out of tokens, the fallback is the other). A fail-closed variant
#       of exit 3, returned ONLY when every errored pass's events NDJSON
#       carries a CLI-OWNED error record (top-level `type: "error"` /
#       `"turn.failed"`; Get-CodexCliErrorMessage) whose message matches the
#       token-exhaustion signature (Test-CodexTokenExhaustionText), no
#       produced body -- collected OR errored
#       (Resolve-CodexErroredPassEvidence) -- is malformed, AND no BLOCKER
#       verdict exists anywhere (a BLOCKER wins over exhaustion -> exit 2,
#       never 4 -- a fallback must never be able to pass a diff a reviewer
#       already blocked). The classification is durable: a `.exhaustion.json`
#       sidecar is written beside the verdict artifact, and a failed sidecar
#       write DOWNGRADES the exit to 3 (no fallback offer without evidence).
#       A parent with no fallback support treats 4 like any unexpected code
#       and fails closed, so the contract degrades safely.
#
# Fails CLOSED: any ambiguity (no verdict file, malformed verdict, bundling
# failure) is exit 3, never a silent pass.
#
# Flags the paired review session supplies besides the prepared input:
#   -ReviewPasses <1..10>  number of INDEPENDENT review passes (run CONCURRENTLY;
#                          gate blocks on the union).
#   -ReasoningEffort <minimal|low|medium|high|xhigh|max>  Codex reasoning-effort
#                          tier. The wrapper PINS every pass to it via
#                          `-c model_reasoning_effort="<tier>"` (so the pass runs
#                          at exactly the stamped REVIEW-EFFORT).
#   -Question <state|results>
#                          the closing question of the prompt
#                          (Add-CrgReviewQuestion).
#   -OutDir <path>         the private attempt directory the paired session
#                          owns (docs/paired-review-input-v1.md); the shared
#                          input reader validates it.

# The whole wrapper, its param block first, is a script block that this try
# dot-sources with the arguments of the file, so that a start PowerShell
# refuses, like an error the wrapper does not handle, ends with exit 3 in
# the catch at the end of the file. "How a host starts" in
# scripts/review-common.ps1 gives the reason and what was tried. The block
# is not indented: it is the file.
try { . {
[CmdletBinding(DefaultParameterSetName = 'PreparedPair')]
param(
  [Parameter(Mandatory = $true, ParameterSetName = 'PreparedPair')]
  [ValidateNotNullOrEmpty()]
  [string]$PreparedPairPath,

  [Parameter(Mandatory = $true, ParameterSetName = 'PreparedPair')]
  [ValidatePattern('(?-i)\A[0-9a-f]{64}\z')]
  [string]$PreparedPairSha256,

  [Parameter(Mandatory = $true, ParameterSetName = 'PreparedPair')]
  [ValidatePattern('(?-i)\A[0-9a-f]{64}\z')]
  [string]$PreparedPublicTreeSha256,

  [Parameter(Mandatory = $true, ParameterSetName = 'PreparedPair')]
  [ValidatePattern('(?-i)\A[0-9a-f]{64}\z')]
  [string]$PreparedPrivateTreeSha256,

  [Parameter(ParameterSetName = 'PreparedPair')]
  [ValidatePattern('(?-i)\A(?:paired-v1|first-attachment-v1)\z')]
  [string]$PreparedOrigin = 'paired-v1',

  [Parameter(Mandatory = $true, ParameterSetName = 'PreparedPair')]
  [string]$OutDir,

  # Number of INDEPENDENT codex review passes to run and combine. A single
  # pass over a dense diff is non-exhaustive + non-deterministic (each run
  # surfaces a different subset of the real findings), which is why the gate
  # historically dribbled one nitpick per commit-round. Running N passes and
  # blocking on the UNION returns far more findings in a single gate run. The
  # gate fails closed if ANY pass errors or is malformed.
  [Parameter(Mandatory = $true, ParameterSetName = 'PreparedPair')]
  [ValidateRange(1, 10)]
  [int]$ReviewPasses,

  # Codex reasoning-effort tier for this review invocation, PINNED on every
  # pass via `-c model_reasoning_effort=...` and stamped as REVIEW-EFFORT.
  # An invalid value is refused by ValidateSet or, when ValidateSet's culture
  # match let it through (U+00AD, say), by the exact-spelling lookup after
  # binding; either ends the invocation with exit 3. The empty member stays
  # in the set although no tier is empty: a value of only U+00AD matches it
  # by culture and so reaches the lookup and its message, which callers of
  # the prepared-pair interface have seen since the set was written.
  [Parameter(Mandatory = $true, ParameterSetName = 'PreparedPair')]
  [ValidateSet('', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max')]
  [string]$ReasoningEffort,

  # The closing question of the prompt, from the schedule in
  # Get-CrgPairedSessionPolicy (paired-review-session.psm1).
  [Parameter(Mandatory = $true, ParameterSetName = 'PreparedPair')]
  [ValidatePattern('(?-i)\A(?:state|results)\z')]
  [string]$Question
)

$ErrorActionPreference = 'Stop'
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

# Dot-sourced, so that the shared functions run in this script's own scope
# (the file's header gives the reason).
try {
  . (Join-Path (Split-Path -Parent $PSScriptRoot) 'review-common.ps1')
} catch {
  Write-Host "[auto-review] ERROR: the shared review functions could not be loaded ($($_.Exception.Message)) - failing closed."
  exit 3
}

# ValidateSet compares by culture and admits spellings such as one containing
# U+00AD; keep only an exact listed value so later ordinal comparisons hold.
$crgEffortCanonical = @(@('minimal', 'low', 'medium', 'high', 'xhigh', 'max') | Where-Object { [string]::Equals($_, $ReasoningEffort, [System.StringComparison]::OrdinalIgnoreCase) })
if ($crgEffortCanonical.Count -ne 1) {
  Write-Host "[auto-review] ERROR: -ReasoningEffort '$ReasoningEffort' is not one of minimal, low, medium, high, xhigh, max."
  exit 3
}
$ReasoningEffort = $crgEffortCanonical[0]

# Combine the per-pass Get-VerdictExitCode results from an N-pass review into a
# single gate exit code via UNION semantics.
#
# Contract:
#   - Fail closed (exit 3) if any pass errored/produced no verdict ($PassErrored),
#     if fewer than $ExpectedPasses results were collected, or if ANY pass's own
#     verdict was malformed (its $Cls.ExitCode -eq 3). A pass we cannot trust
#     makes the union unreliable, so the whole gate fails closed.
#   - Otherwise the gate blocks on the UNION: exit 2 if ANY pass found a BLOCKER;
#     else exit 0 (every pass was CLEAN, NOTE-only, or QUALITY-only). Under the
#     2026-07 severity contract QUALITY is NON-BLOCKING, so it does not escalate
#     the union exit -- only a BLOCKER in any pass raises it to 2 (malformed/errored
#     passes fail closed at 3, above). QualityMax and NoteMax are still returned
#     so the caller shows the union's non-blocking findings.
function Get-CombinedReviewExit {
  param(
    [object[]]$PassResults,
    [bool]$PassErrored,
    [int]$ExpectedPasses
  )

  $res = [pscustomobject]@{
    ExitCode   = 3
    Diagnostic = ''
    BlockerMax = 0
    QualityMax = 0
    NoteMax    = 0
  }

  if ($PassErrored) {
    $res.Diagnostic = 'one or more review passes errored or produced no verdict'
    return $res
  }

  $results = @($PassResults)
  if ($results.Count -lt $ExpectedPasses) {
    $res.Diagnostic = "expected $ExpectedPasses review passes, only $($results.Count) completed"
    return $res
  }

  # Only $anyMalformed and $anyBlocker drive the union exit; QUALITY and NOTE are
  # NON-blocking (2026-07 severity contract), so the loop tracks their MAX counts
  # (QualityMax/NoteMax, for the caller's non-blocking findings notice) but the union never gates
  # on them.
  $anyMalformed = $false
  $anyBlocker = $false
  foreach ($pr in $results) {
    $c = $pr.Cls
    if ($null -eq $c) { $anyMalformed = $true; continue }
    if ($c.ExitCode -eq 3) { $anyMalformed = $true }
    if ($c.BlockerCount -gt 0) { $anyBlocker = $true }
    if ($c.BlockerCount -gt $res.BlockerMax) { $res.BlockerMax = $c.BlockerCount }
    $qWithLegacy = $c.QualityCount + $c.LegacyNbCount
    if ($qWithLegacy -gt $res.QualityMax) { $res.QualityMax = $qWithLegacy }
    if ($c.NoteCount -gt $res.NoteMax) { $res.NoteMax = $c.NoteCount }
  }

  if ($anyMalformed) {
    $res.Diagnostic = 'at least one pass produced a malformed verdict'
    $res.ExitCode = 3
    return $res
  }
  if ($anyBlocker) { $res.ExitCode = 2; return $res }
  # QUALITY no longer escalates the union exit (2026-07 severity contract): a
  # union whose worst finding is QUALITY PASSES. QualityMax
  # was tracked above so the caller shows those findings as non-blocking.
  $res.ExitCode = 0
  return $res
}

# Extract CLI-OWNED error messages from the codex `--json` events NDJSON --
# the ONLY channel the exhaustion recognizer reads (stderr carries wrapped
# model text and is never consulted for this). Recognized record shapes:
# `{"type":"error","message":<string>}` and
# `{"type":"turn.failed","error":{"message":<string>}}`. Unknown well-formed
# typed objects are ignored (the CLI adds record types freely); an
# unparseable line, a non-object line, a typeless object, or a recognized
# error record with a malformed shape sets MalformedStream -- a malformed
# stream is never fallback-eligible. Forgery boundary: all model/tool text
# lives inside `item.*` records' JSON string fields, and a raw newline cannot
# exist inside a JSON string, so reviewed content can never mint a top-level
# record. Pure.
function Get-CodexCliErrorMessage {
  param([string]$EventsText)
  $msgs = @()
  $malformed = $false
  if ([string]::IsNullOrWhiteSpace($EventsText)) { return @{ Messages = $msgs; MalformedStream = $false } }
  foreach ($ln in ($EventsText -split "(?:\r\n|\n|\r)")) {
    if ([string]::IsNullOrWhiteSpace($ln)) { continue }
    $obj = $null
    try { $obj = ConvertFrom-CrgUniqueJson -Text $ln -RequireObject } catch { $malformed = $true; continue }
    if ($null -eq $obj -or -not ($obj -is [System.Management.Automation.PSCustomObject])) { $malformed = $true; continue }
    # Ordinal: -ceq compares by culture and ignores characters such as U+00AD.
    $typeProps = @($obj.PSObject.Properties | Where-Object { [string]::Equals($_.Name, 'type', [System.StringComparison]::Ordinal) })
    if ($typeProps.Count -ne 1 -or -not ($typeProps[0].Value -is [string])) { $malformed = $true; continue }
    $t = [string]$typeProps[0].Value
    if ([string]::Equals($t, 'error', [System.StringComparison]::Ordinal)) {
      $mProps = @($obj.PSObject.Properties | Where-Object { [string]::Equals($_.Name, 'message', [System.StringComparison]::Ordinal) })
      if ($mProps.Count -eq 1 -and $mProps[0].Value -is [string]) { $msgs += [string]$mProps[0].Value } else { $malformed = $true }
    } elseif ([string]::Equals($t, 'turn.failed', [System.StringComparison]::Ordinal)) {
      $emOk = $false
      $eProps = @($obj.PSObject.Properties | Where-Object { [string]::Equals($_.Name, 'error', [System.StringComparison]::Ordinal) })
      if ($eProps.Count -eq 1 -and $null -ne $eProps[0].Value -and ($eProps[0].Value -is [System.Management.Automation.PSCustomObject])) {
        $emProps = @($eProps[0].Value.PSObject.Properties | Where-Object { [string]::Equals($_.Name, 'message', [System.StringComparison]::Ordinal) })
        if ($emProps.Count -eq 1 -and $emProps[0].Value -is [string]) { $msgs += [string]$emProps[0].Value; $emOk = $true }
      }
      if (-not $emOk) { $malformed = $true }
    }
  }
  return @{ Messages = $msgs; MalformedStream = $malformed }
}

# Token-exhaustion signature recognizer over a CLI-owned error message.
# Case-insensitive substring/regex semantics. TRANSIENTS ARE DELIBERATELY
# EXCLUDED -- `rate limit`, HTTP 429, overloaded, timeout, and the CLI's
# capacity message all retry-resolve and must fail closed (exit 3), never
# trigger a fallback. Pure.
function Test-CodexTokenExhaustionText {
  param([string]$Text)
  if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
  $t = $Text.ToLowerInvariant()
  $limitSignatures = @(
    'hit your usage limit',
    'usage limit (reached|exceeded)',
    'usage_limit_reached',
    'insufficient_quota',
    'out of (workspace )?credits',
    '(workspace |usage )?credits? (balance )?(is |are |has been |have been )?(depleted|exhausted|used up)',
    'credit (limit|balance) (reached|exceeded|depleted|exhausted)',
    'spend (cap|limit) (reached|exceeded|hit)'
  )
  foreach ($sig in $limitSignatures) {
    if ($t -match $sig) { return $true }
  }
  return $false
}

# Classify ONE errored pass into the exit-4 guard inputs. Rule: ANY non-empty
# body on an errored pass vetoes the fallback -- a well-formed BLOCKER body
# sets BodyBlocker (BLOCKER wins over exhaustion), every other non-empty body
# sets BodyMalformed (an ambiguous fragment is never fallback-eligible). Only
# a BODYLESS errored pass whose events carry a clean exhaustion signature
# leaves both vetoes clear. Pure.
function Resolve-CodexErroredPassEvidence {
  param([string]$BodyText, [string]$EventsText)
  $bodyBlocker = $false
  $bodyMalformed = $false
  if (-not [string]::IsNullOrWhiteSpace($BodyText)) {
    $bodyCls = Get-VerdictExitCode -Verdict $BodyText
    if ($bodyCls.ExitCode -eq 2) { $bodyBlocker = $true } else { $bodyMalformed = $true }
  }
  $cem = Get-CodexCliErrorMessage -EventsText $EventsText
  $exhausted = $false
  foreach ($cliMsg in @($cem.Messages)) {
    if (Test-CodexTokenExhaustionText -Text $cliMsg) { $exhausted = $true; break }
  }
  return @{
    BodyBlocker     = $bodyBlocker
    BodyMalformed   = $bodyMalformed
    EventsMalformed = [bool]$cem.MalformedStream
    Exhausted       = $exhausted
  }
}

# Derive the authoritative gate exit from the combined union plus the
# errored-pass evidence. The whole derivation is scoped to EXHAUSTION runs
# (every errored pass positively identified, nothing malformed): only there
# does the fail-closed 3 upgrade to the fallback-eligible 4, and only there
# does a BLOCKER anywhere promote to 2 instead (a fallback must never
# re-review a blocked diff). A NON-exhaustion partial failure keeps the
# pre-existing fail-closed 3 unchanged, blocker or not -- the scoping
# preserves the pre-fallback exit contract outside the exhaustion case. The
# `ErroredPassCount -gt 0` guard keeps a vacuously-true all-exhausted flag
# (zero errored passes) from minting a 4. Pure.
function Resolve-CodexGateExit {
  param(
    [int]$CombinedExit,
    [int]$ErroredPassCount,
    [bool]$AllErroredExhausted,
    [bool]$AnyMalformedPass,
    [bool]$AnyBlockerPass
  )
  if ($CombinedExit -eq 3 -and -not $AnyMalformedPass -and
      $ErroredPassCount -gt 0 -and $AllErroredExhausted) {
    if ($AnyBlockerPass) { return 2 }
    return 4
  }
  return $CombinedExit
}

# Runs under $ErrorActionPreference = 'Continue', which Invoke-CrgReviewHost
# sets around a provider's Invoke. The pass logs are copied here and not in a
# KeepLogs part: the heartbeat is given each pass's process, so a copy after
# the passes ended does not read as a stall.
function Invoke-CodexReview {
  param($Context)
  $pairedHostInput = $Context.HostInput
  $work = $Context.Work
  $reviewRoot = $Context.ReviewRoot
  $fullPrompt = $Context.FullPrompt

  # codex exec with sandbox + approval EXPLICITLY locked down via the
  # per-invocation `-s read-only` and `-c approval_policy="never"`
  # flags below. This wrapper intentionally does NOT rely on
  # `~/.codex/config.toml` defaults: the
  # user uses Codex outside the review process (workspace-write, normal
  # approval) and globally pinning the review's read-only/never defaults
  # in the user config would neuter every general Codex session on this
  # machine. The flags carry the lockdown into THIS invocation only.
  # NO bypass flag. -C points
  # the working root at the TRUSTED scratch root (NOT the reviewed tree, so a
  # candidate AGENTS.md cannot become reviewer instructions); the prompt
  # arrives on stdin. stdout (JSONL events) is redirected by THIS wrapper
  # (regular user) to a scratch file - not a Codex action - so neither the
  # sandbox nor the repo ACL is involved.
  # --skip-git-repo-check: the root is DELIBERATELY git-less (that is the
  # whole isolation guarantee). Codex otherwise refuses to run outside a git
  # repo / trusted dir. This flag only acknowledges "not a repo, proceed" - it
  # does NOT relax the sandbox; the per-invocation `-s read-only` lockdown
  # below still applies.
  # Base codex args. Per-pass `-o <verdict>` and the `-` stdin marker are
  # appended inside the multi-pass review loop below.
  $reviewModel = 'gpt-6.3-astra'
  $codexArgsBase = @(
    'exec',
    '--model', $reviewModel,
    '--json',
    '--skip-git-repo-check',
    # Lock down sandbox + approval per-invocation. Do NOT delegate to the
    # user's `~/.codex/config.toml`: that file is shared with the user's
    # general (non-review) Codex sessions, and setting a global default of
    # `read-only` + `never` there would neuter every interactive Codex run
    # on the machine. The review's lockdown belongs to the review, not the
    # user's global Codex defaults.
    # `-s` is a documented `codex exec` flag (`--sandbox <SANDBOX_MODE>`).
    # `approval_policy` has NO dedicated flag in the CLI; the generic
    # `-c <key=value>` config override is the documented way to set it
    # per-invocation -- the value is parsed as TOML, so the string must
    # be quoted as `"never"`.
    '-s', 'read-only',
    '-c', 'approval_policy="never"',
    '-C', $reviewRoot
  )

  # Keep the requested effort and the REVIEW-EFFORT stamp on the same value.
  $codexArgsBase += @('-c', ('model_reasoning_effort="' + $ReasoningEffort + '"'))
  Write-Host "[auto-review] requested for all passes: model=$reviewModel model_reasoning_effort=$ReasoningEffort (stamped as REVIEW-EFFORT)"

  # Heartbeat: each pass's codex CLI (now run in a concurrent child runner)
  # redirects ALL output to per-pass files (events-$pass.jsonl +
  # codex-$pass.stderr.log), so without a beat this wrapper's own output (the
  # paired session's attempt transcript) shows no progress during the
  # (multi-minute) concurrent review while the parent blocks on WaitForExit,
  # and a stalled review reads the same as a working one. The
  # heartbeat thread runs in the PARENT and keeps emitting while the children run.
  # The beats watch the per-pass events NDJSON in the run scratch dir -- the
  # codex CLI streams an event per action into them, so a working pass grows
  # its file and a stalled one goes quiet, which the beat escalates on after
  # the resolved threshold (docs/reviewer-liveness-design.md).
  $passResults = @()
  $passErrored = $false
  # Exit-4 evidence accumulators. $allErroredExhausted starts $true and is
  # ANDed down per errored pass; the zero-errored vacuous case is guarded in
  # Resolve-CodexGateExit (ErroredPassCount -gt 0).
  $erroredPassCount = 0
  $allErroredExhausted = $true
  $erroredBodyMalformed = $false
  $erroredBodyBlocker = $false
  # The N review passes run concurrently. They are independent (same prompt,
  # separate -o files); the gate blocks on the deterministic UNION of their
  # findings (Get-CombinedReviewExit).
  #
  # Start-Process child runners (NOT Start-Job): Start-Job loses the
  # wrapper's UTF-8 native-pipe encoding pin AND its native array-arg
  # handling (both load-bearing -- the prompt + verdict carry multi-byte
  # glyphs, and the codex argv is an array). Each pass runs in a generated
  # `.ps1` runner that re-pins the exact UTF-8 console/output encodings,
  # reads the SHARED prompt file (UTF-8 no-BOM, written once below), and
  # pipes it to `& codex @args` with a per-pass `-o verdict-N.md`. The
  # runner writes $LASTEXITCODE to exit-N.txt; a missing/unparsable exit
  # file OR a missing/empty verdict means that pass errored -> fail closed.
  # All N children share the one $reviewRoot, which codex reads under
  # `-s read-only`.

  $promptShared = Join-Path $work 'prompt.txt'
  [System.IO.File]::WriteAllText($promptShared, $fullPrompt, $utf8NoBom)

  # Serialize the SHARED base codex args (one per line, UTF-8 no-BOM) so each
  # runner reconstructs the exact argv array the parent would have used. The
  # per-pass `-o <verdict>` and the `-` stdin marker are appended by the
  # runner (they differ per pass). Line-delimited is safe here: every base
  # arg is a CLI flag, a fixed token, the %TEMP% $reviewRoot path, or the
  # ValidateSet-constrained effort override -- none can contain a newline.
  $codexArgsFile = Join-Path $work 'codex-args.txt'
  [System.IO.File]::WriteAllLines($codexArgsFile, [string[]]$codexArgsBase, $utf8NoBom)

  # ASCII-only source: the whole wrapper is BOM-less UTF-8 that PS 5.1 reads
  # as ANSI, so a non-ASCII character here would be garbled.
  $runnerPath = Join-Path $work 'pass-runner.ps1'
  $runnerBody = @'
param([Parameter(Mandatory=$true)][int]$PassIndex)
$ErrorActionPreference = 'Continue'
# Re-pin UTF-8 exactly like the parent wrapper so the native pipe to codex and
# the -o verdict output preserve multi-byte glyphs (em-dashes etc.). A
# Start-Job child would lose this; a fresh powershell.exe child must redo it,
# through the parent's process-local helper, inserted below when this file is
# written, since a runner sharing the parent's console would otherwise leave
# that console's code pages changed. A switch that fails ends the runner
# before its exit file is written, which the parent fails closed.
#CRG-PROCESS-CONSOLE-ENCODING-HELPER#
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = $utf8NoBom
$null = Set-CrgProcessConsoleEncoding -ConsoleInput -Encoding $utf8NoBom
$null = Set-CrgProcessConsoleEncoding -Encoding $utf8NoBom
$work = $PSScriptRoot
$promptShared  = Join-Path $work 'prompt.txt'
$codexArgsFile = Join-Path $work 'codex-args.txt'
$verdictPath = Join-Path $work ("verdict-$PassIndex.md")
$eventsPath  = Join-Path $work ("events-$PassIndex.jsonl")
$stderrPath  = Join-Path $work ("codex-$PassIndex.stderr.log")
$exitPath    = Join-Path $work ("exit-$PassIndex.txt")
# Reconstruct the codex argv: shared base + this pass's -o verdict + stdin
# marker. ReadAllLines drops the trailing newline; no empty-arg risk because
# WriteAllLines emitted exactly one line per non-empty base arg.
$baseArgs = [System.IO.File]::ReadAllLines($codexArgsFile, $utf8NoBom)
$codexArgs = @($baseArgs) + @('-o', $verdictPath, '-')
$prompt = [System.IO.File]::ReadAllText($promptShared, [System.Text.Encoding]::UTF8)
# Default the exit file to a non-zero sentinel BEFORE invoking codex, so a
# crash that kills this child before it can write the real code still leaves a
# fail-closed marker for the parent (missing/non-zero -> pass errored).
[System.IO.File]::WriteAllText($exitPath, '999', $utf8NoBom)
$prompt | & codex @codexArgs > $eventsPath 2> $stderrPath
$realExit = $LASTEXITCODE
[System.IO.File]::WriteAllText($exitPath, ([string]$realExit), $utf8NoBom)
exit $realExit
'@
  $runnerBody = $runnerBody.Replace('#CRG-PROCESS-CONSOLE-ENCODING-HELPER#', ("function Set-CrgProcessConsoleEncoding {" + ${function:Set-CrgProcessConsoleEncoding}.ToString() + "}"))
  [System.IO.File]::WriteAllText($runnerPath, $runnerBody, $utf8NoBom)

  # REVIEW-DURATION-SECS anchors HERE, at reviewer launch (the design's
  # launch-to-header interval), and monotonically, so wrapper setup time
  # and clock steps never contaminate the stamp.
  $Context.Stopwatch.Start()
  $procs = @{}
  $pairedProcessExits = @{}
  for ($pass = 1; $pass -le $ReviewPasses; $pass++) {
    Write-Host "[auto-review] launching review pass $pass/$ReviewPasses (concurrent; gate blocks on the union) ..."
    Set-CrgNoReplaceObjects
    $procs[$pass] = Start-Process -FilePath 'powershell.exe' `
      -ArgumentList (Convert-ToProcArgString -ArgList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $runnerPath, "$pass")) `
      -WindowStyle Hidden -PassThru
    if ($null -eq $procs[$pass]) { throw 'paired provider runner launch returned no process' }
    $null = $procs[$pass].Handle
  }

  # Start the evidence beat with each pass file mapped to its RUNNER's
  # process id: quiet + live owner is the stall shape; quiet + dead owner
  # is completion or a crash the exit handling below reports on its own.
  $pidSpecParts = @()
  foreach ($pass in ($procs.Keys | Sort-Object)) {
    if ($null -ne $procs[$pass]) { $pidSpecParts += "events-$pass.jsonl=$($procs[$pass].Id)" }
  }
  $Context.Heartbeat.Start("codex-$($pairedHostInput.ScopeTag)-$PID", 30000, $work, 'events-*.jsonl', $Context.StallMs, $Context.LivenessLog, ([string]::Join(';', $pidSpecParts)))

  # WaitForExit on each child in turn is sufficient: the longest pass
  # dominates, and the heartbeat thread keeps reporting meanwhile.
  foreach ($pass in ($procs.Keys | Sort-Object)) {
    $p = $procs[$pass]
    if ($null -ne $p) {
      $p.WaitForExit()
      if (-not $p.HasExited) { throw 'paired provider runner has not exited' }
      $pairedProcessExits[$pass] = $p.ExitCode
    } else {
      Write-Host "[auto-review] WARN: pass $pass process handle is null (Start-Process failed)"
    }
  }

  for ($pass = 1; $pass -le $ReviewPasses; $pass++) {
    $passVerdictRaw = Join-Path $work ("verdict-$pass.md")
    $passEventsRaw  = Join-Path $work ("events-$pass.jsonl")
    $passStderrRaw  = Join-Path $work ("codex-$pass.stderr.log")
    $passExitRaw    = Join-Path $work ("exit-$pass.txt")

    $null = Save-CrgReviewHostForensicCopy -HostInput $Context.HostInput -Source $passEventsRaw -Destination ($Context.Stem + "-pass$pass.jsonl") -Label "pass $pass events" -LogTag '[auto-review]'
    $null = Save-CrgReviewHostForensicCopy -HostInput $Context.HostInput -Source $passStderrRaw -Destination ($Context.Stem + "-pass$pass.stderr.log") -Label "pass $pass stderr" -LogTag '[auto-review]'

    # The runner pre-seeds '999' in exit-N.txt before invoking codex and
    # overwrites it with the real code on completion, so a missing or
    # unparsable file means the pass errored.
    $passExit = $null
    if (Test-Path $passExitRaw) {
      $exitRawText = ([System.IO.File]::ReadAllText($passExitRaw, [System.Text.Encoding]::UTF8)).Trim()
      $parsedExit = 0
      if ([int]::TryParse($exitRawText, [ref]$parsedExit)) { $passExit = $parsedExit }
    }
    if (-not $pairedProcessExits.ContainsKey($pass) -or
        $null -eq $passExit -or $pairedProcessExits[$pass] -ne $passExit) {
      $passExit = $null
      $erroredBodyMalformed = $true
      Write-Host "[auto-review] ERROR: paired pass $pass exit-file evidence differs from the observed runner exit."
    }

    $passVerdictText = ''
    if (Test-Path $passVerdictRaw) {
      $passVerdictText = [System.IO.File]::ReadAllText($passVerdictRaw, [System.Text.Encoding]::UTF8)
    }

    if ($null -eq $passExit -or $passExit -ne 0 -or [string]::IsNullOrWhiteSpace($passVerdictText)) {
      $passErrored = $true
      $erroredPassCount++
      $exitDisp = if ($null -eq $passExit) { 'missing/unparsable' } else { "$passExit" }
      Write-Host "[auto-review] pass $pass FAILED: codex exit $exitDisp; verdict present = $([bool](-not [string]::IsNullOrWhiteSpace($passVerdictText)))"
      if (Test-Path $passEventsRaw) { Write-Host "[auto-review] tail of pass $pass events:"; Get-Content $passEventsRaw -Tail 15 | ForEach-Object { Write-Host "  $_" } }
      if (Test-Path $passStderrRaw) { Write-Host "[auto-review] tail of pass $pass stderr:"; Get-Content $passStderrRaw -Tail 15 | ForEach-Object { Write-Host "  $_" } }
      # Exit-4 evidence for THIS errored pass: classify the body (any
      # non-empty body vetoes the fallback -- BLOCKER wins, anything else is
      # ambiguity) and scan the CLI-owned events records for the exhaustion
      # signature. A malformed events stream is never fallback-eligible.
      $passEventsText = ''
      if (Test-Path $passEventsRaw) {
        $passEventsText = [System.IO.File]::ReadAllText($passEventsRaw, [System.Text.Encoding]::UTF8)
      }
      $evidence = Resolve-CodexErroredPassEvidence -BodyText $passVerdictText -EventsText $passEventsText
      if ($evidence.BodyBlocker) { $erroredBodyBlocker = $true }
      if ($evidence.BodyMalformed) { $erroredBodyMalformed = $true }
      if ($evidence.EventsMalformed) {
        $erroredBodyMalformed = $true
        Write-Host "[auto-review] pass $pass events stream carries malformed CLI records - never fallback-eligible (fail closed)"
      }
      if (-not $evidence.Exhausted) { $allErroredExhausted = $false }
      # A non-empty errored-pass body is kept beside the verdict without a
      # generated header: the text the classifier read, encoded again as
      # UTF-8. A failed preservation only warns, because the classification
      # above already stands.
      if (-not [string]::IsNullOrWhiteSpace($passVerdictText)) {
        $erroredBodyFile = $Context.Stem + "-pass$pass.errored.txt"
        try {
          Write-CrgPairedHostEvidence -HostInput $pairedHostInput -Path $erroredBodyFile -Bytes $utf8NoBom.GetBytes($passVerdictText)
          Write-Host "[auto-review] preserved errored pass $pass body -> $erroredBodyFile"
        } catch {
          Write-Host "[auto-review] WARN: could not preserve errored pass $pass body to '$erroredBodyFile' ($($_.Exception.Message)) - the classification above still stands"
        }
      }
      continue
    }

    # One text is classified and published, the response without its
    # trailing white space, so that the reader of the artifact classifies
    # the text this host classified.
    $passVerdictText = $passVerdictText.TrimEnd()
    $cls = Get-VerdictExitCode -Verdict $passVerdictText
    $passResults += [pscustomobject]@{ Pass = $pass; Verdict = $passVerdictText; Cls = $cls }
    $passDiag = if ($cls.Diagnostic) { " [$($cls.Diagnostic)]" } else { '' }
    $qDisp = $cls.QualityCount + $cls.LegacyNbCount
    Write-Host "[auto-review] pass $pass verdict: $($cls.VerdictText)  BLOCKER=$($cls.BlockerCount) QUALITY=$qDisp NOTE=$($cls.NoteCount)$passDiag"
  }

  $Context.State.PassResults = $passResults
  $Context.State.PassErrored = $passErrored
  $Context.State.ErroredPassCount = $erroredPassCount
  $Context.State.AllErroredExhausted = $allErroredExhausted
  $Context.State.ErroredBodyMalformed = $erroredBodyMalformed
  $Context.State.ErroredBodyBlocker = $erroredBodyBlocker
}

function Resolve-CodexReview {
  param($Context)
  $passResults = @($Context.State.PassResults)
  $passErrored = [bool]$Context.State.PassErrored
  $erroredPassCount = [int]$Context.State.ErroredPassCount
  $allErroredExhausted = [bool]$Context.State.AllErroredExhausted
  $erroredBodyMalformed = [bool]$Context.State.ErroredBodyMalformed
  $erroredBodyBlocker = [bool]$Context.State.ErroredBodyBlocker

  # Authoritative gate exit = the UNION of the review passes.
  # Fails CLOSED if any pass errored or was malformed; otherwise blocks
  # on the union severity (any BLOCKER -> 2; else 0 -- QUALITY is non-blocking under
  # the 2026-07 severity contract and is shown as a non-blocking finding, not an abort).
  $combined = Get-CombinedReviewExit -PassResults $passResults -PassErrored $passErrored -ExpectedPasses $ReviewPasses

  # Artifact: a deterministic per-pass concatenation. Its framing is a
  # contract: Read-CrgSuccessfulPairArtifactBytes (paired-governance.psm1)
  # accepts a passing artifact only in exactly this shape.
  $concatParts = @($passResults | ForEach-Object {
    "===== REVIEW PASS $($_.Pass)/$ReviewPasses =====`n$($_.Verdict)`n"
  })
  $artifact = if ($concatParts.Count -gt 0) { ($concatParts -join "`n") } else { "(no verdict produced)`n" }
  $artifactKind = 'per-pass concatenation (deterministic)'

  # If the gate failed closed (a pass errored / was malformed), the artifact so
  # far is the concatenation of only the SUCCESSFUL passes -- which can look
  # clean. Prepend an unambiguous fail-closed banner with a BLOCKED verdict so
  # a reader of the retained artifact never takes a fail-closed run as passing.
  if ($combined.ExitCode -eq 3) {
    $artifact = "===== GATE FAILED CLOSED =====`n$($combined.Diagnostic)`n`nVERDICT: BLOCKED`n`n" + $artifact
    $artifactKind = "$artifactKind + fail-closed banner"
  }

  $summary = @(
    "$ReviewPasses-pass review ($artifactKind)",
    "union findings (max across passes): BLOCKER=$($combined.BlockerMax)  QUALITY=$($combined.QualityMax)  NOTE=$($combined.NoteMax)",
    $(if ($combined.Diagnostic) { "$($combined.Diagnostic) - failing closed" } else { '' })
  )
  # Exit-4 derivation: a fail-closed union whose errored passes ALL carry the
  # positively-identified exhaustion signature (and no malformed evidence, and
  # no BLOCKER anywhere) upgrades to the fallback-eligible exit 4. The .md
  # artifact keeps the STANDARD fail-closed banner; the process exit and the
  # sidecar carry the exhaustion classification.
  $gateExit = Resolve-CodexGateExit -CombinedExit $combined.ExitCode `
    -ErroredPassCount $erroredPassCount `
    -AllErroredExhausted $allErroredExhausted `
    -AnyMalformedPass ((@($passResults | Where-Object { $null -eq $_.Cls -or $_.Cls.ExitCode -eq 3 }).Count -gt 0) -or $erroredBodyMalformed) `
    -AnyBlockerPass ((@($passResults | Where-Object { $null -ne $_.Cls -and $_.Cls.ExitCode -eq 2 }).Count -gt 0) -or $erroredBodyBlocker)
  $outcome = @{ GateExit = [int]$gateExit; VerdictText = [string]$artifact; SummaryLines = $summary }
  if ($gateExit -eq 4) {
    Write-Host "[auto-review] TOKEN EXHAUSTION positively identified on every errored pass ($erroredPassCount of $ReviewPasses) - reporting exit 4 (fallback-eligible) instead of fail-closed."
    $outcome.Exhaustion = @{ SignatureClass = 'cli-limit-signature'; ProcessOutcome = "errored-passes-$erroredPassCount-of-$ReviewPasses" }
  }
  $Context.Outcome = $outcome
}

# Scratch lives under %TEMP%: a `CodexSandboxUsers` Deny ACE on the
# repository path is what originally forced the sandbox bypass. Nothing
# checks that %TEMP% lies outside every repository. Codex reads here under
# the read-only sandbox passed via the
# `-s read-only` flag in Invoke-CodexReview (NOT via global config -- see
# the note there). The working root holds no Git repository; what codex can
# reach by an absolute path is governed by that sandbox and the file
# permissions.
#
# CRITICAL trust boundary (BLOCKER caught by the gate reviewing its own
# change): Codex auto-loads AGENTS.md (and similar) from its
# working root + ancestors as its OWN instructions. If the working root were
# the reviewed tree, a candidate commit could ship an AGENTS.md that rewrites
# the review contract and forces a CLEAN verdict. So Codex runs from a
# TRUSTED root the wrapper builds; the untrusted reviewed source goes in a
# non-instruction SUBDIR (REVIEW_SRC/, a descendant - never auto-loaded as
# instructions), and a trusted root AGENTS.md restates the contract and
# marks REVIEW_SRC/ as untrusted data.
#
# Every file this wrapper, its pass runner and the codex CLI write into the
# scratch folder is named here.
$scratchFileNames = [System.Collections.Generic.List[string]]::new()
foreach ($scratchFileName in @('prompt.txt', 'codex-args.txt', 'pass-runner.ps1')) { $scratchFileNames.Add($scratchFileName) }
for ($scratchPass = 1; $scratchPass -le $ReviewPasses; $scratchPass++) {
  foreach ($scratchFileName in @("verdict-$scratchPass.md", "events-$scratchPass.jsonl", "codex-$scratchPass.stderr.log", "exit-$scratchPass.txt")) { $scratchFileNames.Add($scratchFileName) }
}

Invoke-CrgReviewHost -PreparedPairPath $PreparedPairPath -PreparedPairSha256 $PreparedPairSha256 `
  -PreparedPublicTreeSha256 $PreparedPublicTreeSha256 -PreparedPrivateTreeSha256 $PreparedPrivateTreeSha256 `
  -PreparedOrigin $PreparedOrigin -OutDir $OutDir -Question $Question -Provider @{
    Name                 = 'codex'
    LogTag               = '[auto-review]'
    HostScriptPath       = $PSCommandPath
    ScratchPrefix        = 'crg-review-'
    ScratchFileNames     = $scratchFileNames.ToArray()
    InstructionFileNames = @('AGENTS.md', 'AGENTS.override.md', 'codex.md', 'CODEX.md')
    # codex takes its working root from `-C`.
    RunInReviewRoot      = $false
    # Every pass is pinned to this tier, so the stamp matches what ran.
    Effort               = $ReasoningEffort
    ScheduledPassCount   = $ReviewPasses
    Invoke               = ${function:Invoke-CodexReview}
    Resolve              = ${function:Resolve-CodexReview}
  }
} @args }
catch {
  Write-Host "[auto-review] ERROR: PowerShell refused the arguments of this review host, or the host stopped on an error it does not handle: $([regex]::Replace($_.Exception.Message, '[^\x20-\x7E]', '?'))"
  Write-Host "[auto-review]        $([regex]::Replace([string]$_.ScriptStackTrace, '[^\x20-\x7E]+', ' / '))"
  Write-Host "[auto-review]        An invocation error, not a review finding. Failing closed."
  exit 3
}
