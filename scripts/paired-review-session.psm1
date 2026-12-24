# Live reviewer dispatch dependency. Publication remains the operation owner's
# responsibility; saved results or caller-constructed data never grant passage.

# The review providers: $true switches a provider on, $false off. A provider
# that is off replaces no other one, can still be the author of a change, and
# reviews nothing but changes to this module, which Codex and Claude always
# review: no table can then lock out the change that corrects it. The table is
# part of the release and not a setting of a project, so that a session cannot
# switch off its own reviewer.
# Gemini 4 Neon is off (operator decision 2026-12-23): on recorded changes with
# known defects its reviews took several times as long as those of the other
# two and named fewer of the defects.
$CrgReviewProviders = [ordered]@{
  codex  = $true
  claude = $true
  gemini = $false
}

function Get-CrgPairedSessionCommand {
  param([object]$Runtime, [string]$Module, [string]$Name)
  $relative = 'scripts/' + $Module + '.psm1'
  if ($null -eq $Runtime -or $Runtime.Payloads -isnot [System.Collections.IDictionary] -or
      $relative -cnotin @($Runtime.Payloads.Keys)) { throw "paired dispatch requires retained runtime payload '$relative'" }
  $commands = @(Get-Command -Name $Name -Module $Module -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  if ($commands.Count -ne 1 -or
      -not [string]::Equals($commands[0].Module.Path, $Runtime.Payloads[$relative].Path, [StringComparison]::OrdinalIgnoreCase)) {
    throw "paired dispatch requires the selected runtime's '$Module/$Name' command"
  }
  return $commands[0]
}

function Get-CrgPairedSessionDigest {
  param([byte[]]$Bytes)
  $sha = [Security.Cryptography.SHA256]::Create()
  try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
  finally { $sha.Dispose() }
}

function Get-CrgPairedSessionPolicy {
  param([object]$CapturedInput, [string]$AuthoringAgent, [string]$OperationId)
  # Ordinal: -ceq/-cne/-cin and string overloads compare by culture and ignore characters such as U+00AD.
  if (-not [System.Linq.Enumerable]::Contains([string[]]@('codex', 'claude', 'gemini'), [string]$AuthoringAgent, [StringComparer]::Ordinal)) { throw 'paired dispatch requires the canonical authoring agent, not a reviewer override' }
  if ([string]$OperationId -cnotmatch '\A[0-9a-f]{32}\z') { throw 'paired dispatch requires the captured operation id' }
  $protectedChange = $false
  $changedLines = 0
  foreach ($domain in @('public', 'private')) {
    # The size is the added plus the removed lines, from the summary line that
    # ends Git's stat; Git does not translate that line. An unchanged domain
    # has an empty stat, and a binary file counts no lines.
    $stat = $CapturedInput.Bundle.Buffers[$domain + '.stat']
    if ($stat -isnot [byte[]]) { throw 'paired dispatch lacks the captured per-domain change size' }
    if ($stat.Length -ne 0) {
      $summary = [regex]::Match([Text.Encoding]::ASCII.GetString($stat), '(?:\A|\n) [0-9]+ files? changed(?:, ([0-9]+) insertions?\(\+\))?(?:, ([0-9]+) deletions?\(-\))?\n\z')
      if (-not $summary.Success) { throw 'paired dispatch cannot read the size of the captured change' }
      $changedLines += [int]$summary.Groups[1].Value + [int]$summary.Groups[2].Value
    }
    $bytes = $CapturedInput.Bundle.Buffers[$domain + '.name-status']
    if ($bytes -isnot [byte[]]) { throw 'paired dispatch lacks captured per-domain change names' }
    $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    foreach ($line in @($text -split '\r?\n', 0)) {
      if ($line.Length -eq 0) { continue }
      $columns = @($line -split "`t", 0)
      if ($columns.Count -lt 2 -or $columns.Count -gt 3 -or $columns[0] -cnotmatch '\A(?:[ACDMRTUXB]|[CR][0-9]{1,3})\z') {
        throw 'paired dispatch cannot classify a captured change-name record'
      }
      foreach ($path in $columns[1..($columns.Count - 1)]) {
        # A change to code that decides which providers review must itself
        # pass Codex and Claude, or a single provider could approve a change
        # to its own scheduling: this module, which schedules the legs of a
        # launcher review. Both rename endpoints participate; unrelated
        # filenames are not heuristics.
        if ([string]::Equals($path, 'scripts/paired-review-session.psm1', [StringComparison]::Ordinal)) { $protectedChange = $true }
      }
    }
  }
  $large = $changedLines -gt 400
  [string[]]$providers = @('codex', 'claude')
  if (-not $protectedChange) {
    $enabled = [string[]]@($CrgReviewProviders.Keys | Where-Object { $CrgReviewProviders[$_] })
    if ($enabled.Count -eq 0) { throw 'no review provider is switched on ($CrgReviewProviders in scripts/paired-review-session.psm1)' }
    # Another provider than the author's is preferred and not required: with no
    # other one on, the author's own reviews the change (operator decision
    # 2026-12-23), as after exhaustion.
    $reviewers = [string[]]@($enabled | Where-Object { -not [string]::Equals($_, $AuthoringAgent, [StringComparison]::Ordinal) })
    if ($reviewers.Count -eq 0) { $reviewers = $enabled }
    # The gate draws the operation id at random for each new operation, so a
    # session does not set its reviewer, and a resumed operation keeps its id,
    # so Invoke-CrgCentralResume derives the recorded schedule again. A stored
    # turn that flips on every run was not built (2026-12-07): the authoring
    # session can rewrite a file in the project's private Git directory, and
    # resume would need the turn recorded with the receipt.
    $provider = $reviewers[[Convert]::ToInt32($OperationId.Substring(31, 1), 16) % $reviewers.Count]
    # One review of a large change misses too many defects. Two reviews, each
    # with its own closing question, find more than two with the same one. The
    # receipt reader refuses Gemini in a receipt of two legs, so another enabled
    # provider takes both; without one, Gemini reviews the change once.
    $isGemini = [string]::Equals($provider, 'gemini', [StringComparison]::Ordinal)
    if ($large -and $isGemini -and $reviewers.Count -gt 1) { $provider = $reviewers[0]; $isGemini = $false }
    $providers = if ($large -and -not $isGemini) { @($provider, $provider) } else { @($provider) }
  }
  [string[]]$questions = if ($providers.Count -eq 1) { @('results') } else { @('state', 'results') }
  $legs = for ($i = 0; $i -lt $providers.Count; $i++) {
    [pscustomobject]@{ Leg = ($i + 1); PreferredProvider = $providers[$i]; RequiredPassCount = 1; Question = $questions[$i] }
  }
  # By the provider that runs, so a replacement after exhaustion has its own.
  $efforts = @{ codex = 'high'; claude = $(if ($large) { 'xhigh' } else { 'high' }); gemini = 'xhigh' }
  return [pscustomobject]@{ Legs = @($legs); Efforts = $efforts; MaximumAttempts = 2 }
}

function Get-CrgPairedSessionEnvironment {
  # Read raw names so case-variant Git selectors cannot survive a dictionary
  # round-trip. No environment values are logged or persisted by this builder.
  if (-not ('CrgPairedSession.EnvironmentV1' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
namespace CrgPairedSession {
  public static class EnvironmentV1 {
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern IntPtr GetEnvironmentStringsW();
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern bool FreeEnvironmentStringsW(IntPtr block);
    public static string[] Capture() {
      IntPtr block = GetEnvironmentStringsW();
      if (block == IntPtr.Zero) { throw new Win32Exception(Marshal.GetLastWin32Error(), "paired raw environment capture failed"); }
      try {
        List<string> entries = new List<string>();
        IntPtr cursor = block;
        while (true) {
          string entry = Marshal.PtrToStringUni(cursor);
          if (entry == null) { throw new InvalidOperationException("paired raw environment entry is unavailable"); }
          if (entry.Length == 0) { return entries.ToArray(); }
          entries.Add(entry);
          cursor = IntPtr.Add(cursor, checked((entry.Length + 1) * 2));
        }
      } finally {
        if (!FreeEnvironmentStringsW(block)) { throw new Win32Exception(Marshal.GetLastWin32Error(), "paired raw environment release failed"); }
      }
    }
  }
}
'@ -ErrorAction Stop
  }
  $effectivePath = [Environment]::GetEnvironmentVariable('Path', [EnvironmentVariableTarget]::Process)
  if ([string]::IsNullOrEmpty($effectivePath)) { throw 'paired dispatch requires a nonempty executable search path' }
  $entries = New-Object 'System.Collections.Generic.List[string]'
  foreach ($entry in [CrgPairedSession.EnvironmentV1]::Capture()) {
    $separator = if ($entry.StartsWith('=', [StringComparison]::Ordinal)) { $entry.IndexOf([char]'=', 1) } else { $entry.IndexOf([char]'=') }
    if ($separator -le 0) { throw 'paired raw environment entry has invalid name/value grammar' }
    $name = $entry.Substring(0, $separator)
    if ($name -imatch '\A(?:GIT_|CROSS_REVIEW_)' -or [string]::Equals($name, 'Path', [StringComparison]::OrdinalIgnoreCase)) { continue }
    $entries.Add($entry)
  }
  $entries.Add('Path=' + $effectivePath)
  $entries.Add('GIT_NO_REPLACE_OBJECTS=1')
  $entries.Add('GIT_NO_LAZY_FETCH=1')
  return ,$entries.ToArray()
}

function Open-CrgPairedSessionOutput {
  param([object]$Runtime, [string]$PrivateGitDir, [string]$OperationId)
  if ($PrivateGitDir -cnotmatch '\A[A-Za-z]:\\' -or $PrivateGitDir.Contains('/') -or
      -not [string]::Equals([IO.Path]::GetFullPath($PrivateGitDir), $PrivateGitDir, [StringComparison]::Ordinal) -or $OperationId -cnotmatch '\A[0-9a-f]{32}\z') {
    throw 'paired output requires the captured private database and operation identity'
  }
  $command = Get-CrgPairedSessionCommand -Runtime $Runtime -Module paired-diff -Name New-CrgPairedInputSnapshot
  return & $command.Module {
    param([string]$Root, [string]$Operation)
    $custody = @{
      DirectoryPins = [System.Collections.Generic.List[object]]::new()
      OwnedDirectories = [System.Collections.Generic.List[object]]::new()
      ControlFiles = [System.Collections.Generic.List[object]]::new()
    }
    $complete = $false
    try {
      Initialize-CrgAttributeNeutralNative
      $parent = Enter-CrgAttributeNeutralDirectoryChain -Path $Root -Pins $custody.DirectoryPins -DenyLeafRename
      foreach ($leaf in @('crg-review-state', 'runs', $Operation)) {
        $path = Join-Path $parent.Path $leaf
        if ([IO.Directory]::Exists($path)) {
          $errorCode = 0
          $handle = [CrgAttributeNeutral.NativeV1]::OpenPinnedDirectoryNoFollowDenyRename($path, [ref]$errorCode)
          if ($null -eq $handle -or $handle.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinaryDirectory($handle)) {
            if ($null -ne $handle) { $handle.Dispose() }
            throw "private review-state directory custody failed (Win32 error $errorCode)"
          }
          $parent = [pscustomobject]@{ Path = $path; Handle = $handle; Label = 'retained private review state'; DeniesRename = $true }
          $custody.DirectoryPins.Add($parent)
        } else {
          $parent = New-CrgAttributeNeutralOwnedDirectory -Custody $custody -Parent $parent -Leaf $leaf -Path $path -Label 'private review-state directory'
        }
      }
      Assert-CrgAttributeNeutralContextStable -Context @{ Custody = $custody } -Boundary 'private review output'
      $complete = $true
      return [pscustomobject]@{ Root = $parent.Path; Parent = $parent; Custody = $custody; Closed = $false }
    } finally {
      if (-not $complete) {
        # Review state is durable forensics, including failed setup. Do not
        # recursively remove an existing operation or guess stale ownership.
        foreach ($record in $custody.OwnedDirectories) { $record.Handle.Dispose() }
        foreach ($record in $custody.DirectoryPins) { $record.Handle.Dispose() }
      }
    }
  } -Root $PrivateGitDir -Operation $OperationId
}

function New-CrgPairedSessionAttempt {
  param([object]$Runtime, [object]$Output, [int]$Leg, [int]$Attempt)
  if ($Output.Closed -or $Leg -notin @(1, 2) -or $Attempt -notin @(1, 2, 3)) { throw 'paired attempt requires an open output owner and a bounded schedule' }
  $command = Get-CrgPairedSessionCommand -Runtime $Runtime -Module paired-diff -Name New-CrgPairedInputSnapshot
  return & $command.Module {
    param([object]$Output, [int]$Leg, [int]$Attempt)
    $leaf = 'leg-' + $Leg + '-attempt-' + $Attempt + '-' + [guid]::NewGuid().ToString('N')
    $directory = New-CrgAttributeNeutralOwnedDirectory -Custody $Output.Custody -Parent $Output.Parent -Leaf $leaf -Path (Join-Path $Output.Root $leaf) -Label 'private current review attempt'
    Assert-CrgAttributeNeutralContextStable -Context @{ Custody = $Output.Custody } -Boundary 'private current review attempt'
    return $directory
  } -Output $Output -Leg $Leg -Attempt $Attempt
}

function Read-CrgPairedSessionFile {
  param([object]$Directory, [string]$Leaf, [int]$Maximum, [System.Collections.Generic.List[object]]$Readers)
  $handle = $null; $stream = $null; $errorCode = 0
  try {
    $handle = [CrgAttributeNeutral.NativeV1]::OpenReadFileRelative($Directory.Handle, $Leaf, [ref]$errorCode)
    if ($null -eq $handle -or $handle.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinarySingleLinkFile($handle)) {
      throw "paired current evidence is not a retained ordinary single-link file (Win32 error $errorCode)"
    }
    $stream = [IO.FileStream]::new($handle, [IO.FileAccess]::Read); $handle = $null
    if ($stream.Length -gt $Maximum) { throw 'paired current evidence exceeds the acquisition bound' }
    $bytes = New-Object byte[] ([int]$stream.Length)
    $offset = 0
    while ($offset -lt $bytes.Length) {
      $count = $stream.Read($bytes, $offset, $bytes.Length - $offset)
      if ($count -le 0) { throw 'paired current evidence was truncated during retained acquisition' }
      $offset += $count
    }
    $Readers.Add($stream); $stream = $null
    return ,$bytes
  } finally {
    if ($null -ne $stream) { $stream.Dispose() }
    if ($null -ne $handle) { $handle.Dispose() }
  }
}

# Quiescent stays false when the end of the reviewer and its descendants cannot
# be confirmed; what they still use must then not be released.
function Stop-CrgPairedReviewLeg {
  param([object]$Review, [System.Collections.IDictionary]$Commands)
  if ($null -eq $Review.Process) { return }
  try {
    $stopped = @(& $Commands['Stop-CrgPairedReviewProcess'] -Session $Review.Process -TimeoutMilliseconds 10000)
    if ($stopped.Count -ne 1 -or -not $stopped[0].Quiescent) { return }
    $closed = @(& $Commands['Close-CrgPairedReviewProcess'] -Session $Review.Process)
    if ($closed.Count -eq 1 -and $closed[0].Closed -and $closed[0].Quiescent -and $null -eq $closed[0].Error) { $Review.Process = $null; $Review.Quiescent = $true }
  } catch { }
}

function Invoke-CrgPairedReviewSessionCore {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$Runtime,
    [Parameter(Mandatory = $true)][object]$CapturedInput,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:codex|claude|gemini)\z', Options = 'None')][string]$AuthoringAgent,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:paired-v1|first-attachment-v1)\z', Options = 'None')][string]$Origin,
    [Diagnostics.Stopwatch]$PhaseTimer)
  if ($null -eq $Runtime -or $Runtime.Id -cnotmatch '\A[0-9a-f]{64}\z' -or
      $Runtime.Payloads -isnot [System.Collections.IDictionary] -or
      $null -eq $CapturedInput -or $CapturedInput.HasChanges -isnot [bool] -or
      ([string]::Equals($Origin, 'paired-v1', [StringComparison]::Ordinal) -and -not $CapturedInput.HasChanges)) {
    throw 'paired dispatch requires one retained runtime and captured input for the explicit origin'
  }
  $writePhaseTiming = if ($null -ne $PhaseTimer) { Get-CrgPairedSessionCommand -Runtime $Runtime -Module central-context -Name Write-CrgPhaseTiming }
  $firstNames = @{
    'Read-CrgReviewUnitBytes' = 'Read-CrgFirstAttachmentUnitBytes'
    'Read-CrgSuccessfulPairArtifactBytes' = 'Read-CrgSuccessfulFirstAttachmentArtifactBytes'
    'Read-CrgPairArtifactBytes' = 'Read-CrgFirstAttachmentArtifactBytes'
    'Read-CrgPairExhaustionBytes' = 'Read-CrgFirstAttachmentExhaustionBytes'
    'Read-CrgPreparedPairDescriptorBytes' = 'Read-CrgPreparedFirstAttachmentDescriptorBytes'
  }
  $commands = @{}
  foreach ($item in @(
    @{ Module = 'paired-diff'; Names = @('New-CrgPairedInputSnapshot', 'Assert-CrgPairedInputSnapshot', 'Close-CrgPairedInputSnapshot') },
    @{ Module = 'paired-process'; Names = @('Start-CrgPairedReviewProcess', 'Wait-CrgPairedReviewProcess', 'Complete-CrgPairedReviewProcess', 'Stop-CrgPairedReviewProcess', 'Close-CrgPairedReviewProcess') },
    @{ Module = 'paired-governance'; Names = @('Read-CrgReviewUnitBytes', 'Read-CrgSuccessfulPairArtifactBytes', 'Read-CrgPairArtifactBytes', 'Read-CrgPairExhaustionBytes', 'Get-CrgPairNonBlockingFindingLines', 'Write-CrgPairNonBlockingFindings', 'Get-CrgPairTaskReminderText') },
    @{ Module = 'paired-review-input'; Names = @('Read-CrgPreparedPairDescriptorBytes') }
  )) {
    foreach ($name in $item.Names) {
      $selectedName = $name
      if ([string]::Equals($Origin, 'first-attachment-v1', [StringComparison]::Ordinal) -and $firstNames.ContainsKey($name)) { $selectedName = $firstNames[$name] }
      $commands[$name] = Get-CrgPairedSessionCommand -Runtime $Runtime -Module $item.Module -Name $selectedName
    }
  }
  foreach ($relative in @('scripts/codex/auto-review.ps1', 'scripts/claude/auto-review.ps1', 'scripts/gemini/auto-review.ps1', 'scripts/gemini/search-mcp.ps1', 'scripts/codex/review-prompt-template.md', 'scripts/review-liveness.psm1', 'scripts/review-common.ps1')) {
    if ($relative -cnotin @($Runtime.Payloads.Keys) -or $Runtime.Payloads[$relative].Bytes -isnot [byte[]] -or
        -not [string]::Equals($Runtime.Payloads[$relative].Path, (Join-Path $Runtime.Root $relative.Replace('/', '\')), [StringComparison]::Ordinal)) {
      throw 'paired dispatch lacks an exact retained provider or template payload'
    }
  }
  $template = $Runtime.Payloads['scripts/codex/review-prompt-template.md'].Bytes
  $output = $null; $snapshot = $null; $reviews = @(); $allQuiescent = $true; $failed = $false; $dispatchError = $null
  $readers = New-Object 'System.Collections.Generic.List[object]'
  $transcripts = New-Object 'System.Collections.Generic.List[object]'
  try {
    # Full materialization validation precedes policy classification or launch;
    # ignore mutable caller metadata when deriving the live artifact pins.
    $descriptor = & $commands['Read-CrgPreparedPairDescriptorBytes'] -Bytes $CapturedInput.Bundle.DescriptorBytes -ExpectedSha256 $CapturedInput.Bundle.DescriptorSha256 -GoverningConfigBytes $CapturedInput.PreparationSources.governing.ConfigBytes
    $formats = @{ PublicObjectFormat = $descriptor.Fields['public-object-format']; PrivateObjectFormat = $descriptor.Fields['private-object-format'] }
    $unitBytes = $CapturedInput.Bundle.Buffers['review-unit.txt']
    $unit = & $commands['Read-CrgReviewUnitBytes'] -Bytes $unitBytes @formats
    if (-not [string]::Equals($unit.Fields['runtime-manifest-sha256'], $Runtime.Id, [StringComparison]::Ordinal)) { throw 'paired input differs from the retained runtime' }
    $snapshot = & $commands['New-CrgPairedInputSnapshot'] -CapturedInput $CapturedInput -RuntimeTemplateBytes $template -TempParent $unit.Fields['private-git-dir'] -PreparedOrigin $Origin
    $pins = @{
      ReviewUnitBytes = $unitBytes; PublicObjectFormat = $formats.PublicObjectFormat; PrivateObjectFormat = $formats.PrivateObjectFormat
      DescriptorSha256 = $snapshot.PreparedPairSha256; DisplayDiffSha256 = $descriptor.Fields['display-diff-sha256']
    }
    $policy = Get-CrgPairedSessionPolicy -CapturedInput $CapturedInput -AuthoringAgent $AuthoringAgent -OperationId $unit.Fields['operation-id']
    $environmentEntries = Get-CrgPairedSessionEnvironment
    $output = Open-CrgPairedSessionOutput -Runtime $Runtime -PrivateGitDir $unit.Fields['private-git-dir'] -OperationId $unit.Fields['operation-id']
    $engine = Join-Path $PSHOME $(if ($PSVersionTable.PSEdition -ceq 'Desktop') { 'powershell.exe' } else { 'pwsh.exe' })
    Write-Host '[paired-review] reviewing captured software and private governance...'
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.review-preparation' }
    # The legs run side by side, and each ends by itself: whatever ends one is
    # kept as its Failure while the others go on, so that the author receives
    # the findings of the whole round at once. Process is set from the launch
    # to the confirmed close; a session that is stopped leaves it set, and the
    # finally below then ends the reviewers. Quiescent is false from before the
    # launch: a session stopped inside the launch leaves a reviewer that runs
    # and no Process to end it with.
    $reviews = @(foreach ($leg in $policy.Legs) {
      [pscustomobject]@{ Leg = $leg; Backend = $leg.PreferredProvider; AttemptNumber = 1; Attempt = $null; Transcript = $null
        Process = $null; Quiescent = $true; Drain = $null; Timer = $null; Failure = $null; Passed = $null
        Records = (New-Object 'System.Collections.Generic.List[object]') }
    })
    $running = New-Object 'System.Collections.Generic.Queue[object]'
    foreach ($review in $reviews) { $running.Enqueue($review) }
    while ($running.Count -ne 0) {
      $review = $running.Dequeue()
      try {
        $leg = $review.Leg; $backend = $review.Backend; $attemptNumber = $review.AttemptNumber
        $attemptTiming = if ($null -ne $writePhaseTiming) { "leg=$($leg.Leg) attempt=$attemptNumber provider=$backend" }
        if ($null -eq $review.Process) {
          $review.Timer = [Diagnostics.Stopwatch]::StartNew()
          & $commands['Assert-CrgPairedInputSnapshot'] -Snapshot $snapshot
          $review.Attempt = New-CrgPairedSessionAttempt -Runtime $Runtime -Output $output -Leg $leg.Leg -Attempt $attemptNumber
          $errorCode = 0
          $handle = [CrgAttributeNeutral.NativeV1]::CreateOwnedFileRelative($review.Attempt.Handle, 'transcript.log', [ref]$errorCode)
          if ($null -eq $handle -or $handle.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinarySingleLinkFile($handle)) {
            if ($null -ne $handle) { $handle.Dispose() }
            throw "paired transcript create-new custody failed (Win32 error $errorCode)"
          }
          try { $review.Transcript = [IO.FileStream]::new($handle, [IO.FileAccess]::ReadWrite) }
          catch { $handle.Dispose(); throw }
          $transcripts.Add($review.Transcript)
          $arguments = @('-NoProfile', '-NonInteractive', '-File', $Runtime.Payloads['scripts/' + $backend + '/auto-review.ps1'].Path,
            '-PreparedPairPath', $snapshot.PreparedPairPath, '-PreparedPairSha256', $snapshot.PreparedPairSha256,
            '-PreparedPublicTreeSha256', $snapshot.PublicTreeSha256, '-PreparedPrivateTreeSha256', $snapshot.PrivateTreeSha256,
            '-OutDir', $review.Attempt.Path, '-PreparedOrigin', $Origin, '-ReasoningEffort', $policy.Efforts[$backend], '-Question', $leg.Question)
          if ($backend -ceq 'codex') { $arguments += @('-ReviewPasses', [string]$leg.RequiredPassCount) }
          $review.Quiescent = $false
          try {
            $review.Process = & $commands['Start-CrgPairedReviewProcess'] -ApplicationName $engine -Arguments $arguments -WorkingDirectory $snapshot.Root -EnvironmentEntries $environmentEntries -TranscriptStream $review.Transcript
          } catch {
            $failure = $_.Exception
            while ($null -ne $failure -and -not $failure.Data.Contains('CrgPairedProcessSession')) { $failure = $failure.InnerException }
            if ($null -ne $failure) { $review.Process = $failure.Data['CrgPairedProcessSession'] }
            else { $review.Quiescent = $true }
            throw
          }
          $review.Drain = $null
          if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $review.Timer -Phase "commit.reviewer-startup $attemptTiming" }
          $running.Enqueue($review)
          continue
        }
        # A short wait, so that the end of one review is seen while another
        # one is still running.
        $observations = @(& $commands['Wait-CrgPairedReviewProcess'] -Session $review.Process -TimeoutMilliseconds 500)
        if ($observations.Count -ne 1 -or ($null -ne $observations[0].Error -and $observations[0].Error -cne 'drain-timeout')) { throw 'paired review process observation failed' }
        if (-not $observations[0].Quiescent) {
          if ($observations[0].ExitObserved) {
            # Root exit ends review execution, not ownership of descendants.
            # A bounded interval grants drain time before owned cleanup.
            if ($null -eq $review.Drain) {
              $review.Drain = [Diagnostics.Stopwatch]::StartNew()
              Write-Host '[paired-review] reviewer host exited; waiting up to 10 seconds for descendant drain.'
            } elseif ($review.Drain.ElapsedMilliseconds -ge 10000) { throw 'paired reviewer host exited but descendants did not drain within the additional 10-second interval; owned termination is required' }
          }
          $running.Enqueue($review)
          continue
        }
        $observations = @(& $commands['Complete-CrgPairedReviewProcess'] -Session $review.Process -TimeoutMilliseconds 0)
        if ($observations.Count -ne 1) { throw 'paired review completion returned an invalid observation count' }
        $observation = $observations[0]
        if (-not $observation.ProcessCreated -or -not $observation.ExitObserved -or $observation.ActiveProcesses -ne 0 -or
            -not $observation.Quiescent -or -not $observation.Closed -or $null -ne $observation.Error) { throw 'paired review completion did not establish actual root exit and complete descendant drain' }
        $review.Process = $null; $review.Quiescent = $true
        $attempt = $review.Attempt; $transcript = $review.Transcript
        if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $review.Timer -Phase "commit.reviewer-execution $attemptTiming" }
        & $commands['Assert-CrgPairedInputSnapshot'] -Snapshot $snapshot
        $transcript.Flush($true)
        if ($transcript.Length -gt 67108864) { throw 'paired wrapper transcript exceeds the acquisition bound' }
        $null = $transcript.Seek(0, [IO.SeekOrigin]::Begin)
        $transcriptBytes = New-Object byte[] ([int]$transcript.Length)
        $offset = 0
        while ($offset -lt $transcriptBytes.Length) {
          $count = $transcript.Read($transcriptBytes, $offset, $transcriptBytes.Length - $offset)
          if ($count -le 0) { throw 'paired wrapper transcript was truncated during retained acquisition' }
          $offset += $count
        }
        if ($observation.ExitCode -notin @(0, 4)) { throw "paired review did not pass (exit $($observation.ExitCode)); private attempt evidence: $($attempt.Path)" }
        $scopePrefix = if ([string]::Equals($Origin, 'paired-v1', [StringComparison]::Ordinal)) { 'paired-' } else { 'first-attachment-' }
        $stemPattern = '\Areview-[0-9]{8}-[0-9]{6}-' + $scopePrefix + $unit.ReviewUnitSha256.Substring(0, 12)
        $leaves = @([IO.Directory]::EnumerateFileSystemEntries($attempt.Path) | ForEach-Object { [IO.Path]::GetFileName($_) })
        $verdicts = @($leaves | Where-Object { $_ -cmatch ($stemPattern + '\.md\z') })
        $exhaustions = @($leaves | Where-Object { $_ -cmatch ($stemPattern + '\.exhaustion\.json\z') })
        if ($verdicts.Count -gt 1 -or $exhaustions.Count -gt 1) { throw 'paired attempt contains ambiguous current evidence' }
        $verdictBytes = $null; $exhaustionBytes = $null; $verdictDigest = '-'; $exhaustionDigest = '-'
        if ($verdicts.Count -eq 1) {
          $verdictBytes = Read-CrgPairedSessionFile -Directory $attempt -Leaf $verdicts[0] -Maximum 16777216 -Readers $readers
          $verdictDigest = Get-CrgPairedSessionDigest -Bytes $verdictBytes
        }
        if ($observation.ExitCode -eq 0) {
          if ($verdicts.Count -ne 1 -or $exhaustions.Count -ne 0) { throw 'paired success requires one current verdict and no exhaustion sidecar' }
          $successful = & $commands['Read-CrgSuccessfulPairArtifactBytes'] -Bytes $verdictBytes @pins -ExpectedBackend $backend -ScheduledPassCount $leg.RequiredPassCount
          if ([string]::Equals($backend, 'codex', [StringComparison]::Ordinal) -and -not [string]::Equals($successful.Effort, $policy.Efforts[$backend], [StringComparison]::Ordinal)) { throw 'paired successful effort differs from the scheduled effort' }
          # The notice printed once every leg has ended needs only the
          # finding lines, so the decoded verdict is not kept for it. Taking
          # them is display work: a failure is reported with that notice and
          # never fails the review.
          $findingLines = $null; $findingError = ''
          try { $findingLines = @(& $commands['Get-CrgPairNonBlockingFindingLines'] -VerdictText $successful.VerdictText) } catch { $findingError = $_.Exception.Message }
          $review.Passed = [pscustomobject]@{ Provider = $backend; Directory = $attempt.Path; Leaf = $verdicts[0]; FindingLines = $findingLines; FindingError = $findingError }
        } else {
          if ($attemptNumber -ge $policy.MaximumAttempts -or $exhaustions.Count -ne 1) { throw 'paired exhausted attempt cannot satisfy this review leg' }
          if ($backend -ceq 'codex' -and $verdicts.Count -ne 1) { throw 'paired Codex exhaustion is missing the producer-required forensic verdict' }
          if ($verdicts.Count -eq 1) {
            if (($verdicts[0] -replace '\.md$', '') -cne ($exhaustions[0] -replace '\.exhaustion\.json$', '')) { throw 'paired exhaustion and verdict stems differ' }
            $null = & $commands['Read-CrgPairArtifactBytes'] -Bytes $verdictBytes @pins -ExpectedBackend $backend
          }
          $exhaustionBytes = Read-CrgPairedSessionFile -Directory $attempt -Leaf $exhaustions[0] -Maximum 16777216 -Readers $readers
          $exhaustion = & $commands['Read-CrgPairExhaustionBytes'] -Bytes $exhaustionBytes @pins -ExpectedBackend $backend -ScheduledPassCount $leg.RequiredPassCount
          $exhaustionDigest = $exhaustion.ExhaustionSha256
        }
        $review.Records.Add([pscustomobject]@{
          Leg = $leg.Leg; Attempt = $attemptNumber; ActualProvider = $backend; ScheduledPassCount = $leg.RequiredPassCount
          ObservedExit = [int]$observation.ExitCode; TranscriptSha256 = (Get-CrgPairedSessionDigest -Bytes $transcriptBytes)
          VerdictSha256 = $verdictDigest; ExhaustionSha256 = $exhaustionDigest; Directory = $attempt.Path
          VerdictFileName = if ($verdicts.Count -eq 1) { $verdicts[0] } else { $null }
          TranscriptBytes = $transcriptBytes; VerdictBytes = $verdictBytes; ExhaustionBytes = $exhaustionBytes
        })
        if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $review.Timer -Phase "commit.reviewer-evidence $attemptTiming" }
        if ($observation.ExitCode -eq 0) { continue }
        # Reached for Codex and Claude alone: the Gemini host reports no
        # exhaustion, and the exhaustion reader above refuses that backend.
        $other = if ($backend -ceq 'claude') { 'codex' } else { 'claude' }
        if (-not $CrgReviewProviders[$other]) { throw "$backend has reached its usage limit and $other is switched off" }
        $review.Backend = $other
        $review.AttemptNumber++
        $running.Enqueue($review)
      } catch {
        $review.Failure = $_.Exception
        Stop-CrgPairedReviewLeg -Review $review -Commands $commands
      }
    }
    # The reviews have clocks of their own; the next phase starts here.
    if ($null -ne $PhaseTimer) { $PhaseTimer.Restart() }
    $failures = @($reviews | Where-Object { $null -ne $_.Failure })
    if ($failures.Count -eq 0) { Write-Host '[paired-review] captured-pair review PASS - covers this source diff only, not target execution or deployment readiness; publication guards remain required.' }
    # Console projection for the submitting session only. The review outcome is
    # already decided, so a print failure is reported on stderr, in a guard of
    # its own (Write-Warning throws under $WarningPreference = 'Stop'), and
    # never changes the outcome; $null keeps stray pipeline output out of this
    # function's result. The reminder and each verdict have their own block so
    # one failed print cannot suppress the others.
    foreach ($passed in @($reviews | Where-Object { $null -ne $_.Passed } | ForEach-Object { $_.Passed })) {
      try {
        Write-Host "[paired-review] $($passed.Provider) verdict: $(Join-Path $passed.Directory $passed.Leaf)"
        if ($null -eq $passed.FindingLines) { throw $passed.FindingError }
        $null = & $commands['Write-CrgPairNonBlockingFindings'] -FindingLines $passed.FindingLines -LogTag 'paired-review'
      } catch { try { [Console]::Error.WriteLine("[paired-review] WARN: the $($passed.Provider) verdict's non-blocking findings could not be printed ($($_.Exception.Message))") } catch { } }
    }
    if ($failures.Count -ne 0) {
      throw [InvalidOperationException]::new((@($failures | ForEach-Object { "leg $($_.Leg.Leg) ($($_.Backend)): $($_.Failure.Message)" }) -join "`n"), $failures[0].Failure)
    }
    try { Write-Host "[paired-review] $(& $commands['Get-CrgPairTaskReminderText'])" }
    catch { try { [Console]::Error.WriteLine("[paired-review] WARN: the task reminder could not be printed ($($_.Exception.Message))") } catch { } }
    return [pscustomobject]@{
      ReviewUnitSha256 = $unit.ReviewUnitSha256; DescriptorSha256 = $snapshot.PreparedPairSha256
      ReviewLegs = $policy.Legs; ReviewAttempts = @($reviews | ForEach-Object { $_.Records }); OutputRoot = $output.Root
      ValidationState = 'current-invocation-reviewed-pair'; ReadyForPublication = $false
    }
  } catch {
    $failed = $true; $dispatchError = $_.Exception
    throw
  } finally {
    foreach ($review in $reviews) {
      Stop-CrgPairedReviewLeg -Review $review -Commands $commands
      if (-not $review.Quiescent) { $allQuiescent = $false }
    }
    foreach ($reader in $readers) { $reader.Dispose() }
    if ($allQuiescent) {
      if ($failed -and $null -ne $output) {
        Write-Host "[paired-review] failed dispatch evidence remains private under $($output.Root)"
        foreach ($transcript in $transcripts) {
          try {
            $transcript.Flush($true)
            $length = [int][Math]::Min(65536L, $transcript.Length)
            $null = $transcript.Seek(-$length, [IO.SeekOrigin]::End)
            $tail = New-Object byte[] $length
            $offset = 0
            while ($offset -lt $length) {
              $count = $transcript.Read($tail, $offset, $length - $offset)
              if ($count -le 0) { throw 'diagnostic transcript read was incomplete' }
              $offset += $count
            }
            # Diagnostic projection only; raw retained bytes define evidence.
            if ($transcript.Length -gt $length) { Write-Host '[paired-review] transcript tail follows; complete transcript retained privately.' }
            Write-Host ([Text.Encoding]::UTF8.GetString($tail))
          } catch { Write-Warning 'private failed-dispatch transcript projection is unavailable' }
        }
      }
      foreach ($transcript in $transcripts) { $transcript.Dispose() }
      try {
        if ($null -ne $snapshot) {
          $closedInput = & $commands['Close-CrgPairedInputSnapshot'] -Snapshot $snapshot
          if (-not $closedInput.Ok) { throw "paired input cleanup retained uncertain state: $($closedInput.Reason)" }
        }
      } finally {
        if ($null -ne $output) {
          foreach ($record in $output.Custody.OwnedDirectories) { $record.Handle.Dispose() }
          foreach ($record in $output.Custody.DirectoryPins) { $record.Handle.Dispose() }
          $output.Closed = $true
        }
      }
    } else {
      # This error takes the place of the one being thrown, so it carries that one along.
      $cause = if ($null -ne $dispatchError) { "; the review had ended with: $($dispatchError.Message)" } else { '' }
      $uncertain = [InvalidOperationException]::new("paired review descendant drain is unconfirmed; input, output and native ownership remain retained$cause", $dispatchError)
      $uncertain.Data['CrgPairedProcessSession'] = @($reviews | Where-Object { $null -ne $_.Process } | ForEach-Object { $_.Process })
      $uncertain.Data['CrgPairedInputSnapshot'] = $snapshot
      $uncertain.Data['CrgPairedOutputOwner'] = $output
      $uncertain.Data['CrgPairedTranscripts'] = $transcripts
      throw $uncertain
    }
  }
}

function Invoke-CrgPairedReviewSession {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$Runtime,
    [Parameter(Mandatory = $true)][object]$CapturedInput,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:codex|claude|gemini)\z', Options = 'None')][string]$AuthoringAgent,
    [Diagnostics.Stopwatch]$PhaseTimer)
  return Invoke-CrgPairedReviewSessionCore @PSBoundParameters -Origin 'paired-v1'
}

function Invoke-CrgFirstAttachmentReviewSession {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$Runtime,
    [Parameter(Mandatory = $true)][object]$CapturedInput,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:codex|claude|gemini)\z', Options = 'None')][string]$AuthoringAgent)
  return Invoke-CrgPairedReviewSessionCore @PSBoundParameters -Origin 'first-attachment-v1'
}

Export-ModuleMember -Function Invoke-CrgPairedReviewSession, Invoke-CrgFirstAttachmentReviewSession
