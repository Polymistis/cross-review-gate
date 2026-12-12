# Current owned review is the only publication authority. Retention records
# identify prior work and recovery inputs, never permission for a new operation.
$script:CrgUncertainCentralOperations = New-Object 'System.Collections.Generic.List[object]'

function Get-CrgPublicationCommand {
  param([object]$Runtime, [string]$Module, [string]$Name)
  $relative = 'scripts/' + $Module + '.psm1'
  $commands = @(Get-Command -Name $Name -Module $Module -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  # Ordinal: -ceq/-cne compare by culture and ignore characters such as U+00AD.
  if ($null -eq $Runtime -or $Runtime.Payloads -isnot [System.Collections.IDictionary] -or
      -not [System.Linq.Enumerable]::Contains([string[]]@($Runtime.Payloads.Keys), [string]$relative, [System.StringComparer]::Ordinal) -or $commands.Count -ne 1 -or
      -not [string]::Equals($commands[0].Module.Path, $Runtime.Payloads[$relative].Path, [System.StringComparison]::Ordinal)) { throw "central publication requires retained '$Module/$Name'" }
  return $commands[0]
}

function Get-CrgPublicationDigest {
  param([byte[]]$Bytes)
  if ($null -eq $Bytes) { throw 'publication digest requires captured bytes' }
  $sha = [Security.Cryptography.SHA256]::Create()
  try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
  finally { $sha.Dispose() }
}

function Save-CrgUncertainCentralOperation {
  param([object]$Operation, [object]$GuardCustody, [Exception]$Failure)
  $cause = $Failure; $uncertain = $false
  while ($null -ne $cause) {
    if ($cause.Data['CrgCentralOperationRetained'] -eq $true) { return $true }
    foreach ($key in $cause.Data.Keys) {
      if ([System.Linq.Enumerable]::Contains([string[]]@('CrgPairedProcessSession', 'CrgPairRetentionUncertainReference', 'CrgUncertainGitChild', 'CrgPairedStageReadOwner', 'CrgCentralHistoryPins', 'CrgPairedWorktreeCandidate'), [string]$key, [System.StringComparer]::Ordinal)) { $uncertain = $true }
    }
    $cause = $cause.InnerException
  }
  if (-not $uncertain) { return $false }
  $runtime = $Operation.Runtime
  while ($null -ne $runtime.OriginalRuntime) { $runtime = $runtime.OriginalRuntime }
  if ($runtime.RetainFailure -is [scriptblock]) {
    $Failure.Data['CrgCentralRuntimeOwners'] = & $runtime.RetainFailure
  }
  $script:CrgUncertainCentralOperations.Add([pscustomobject]@{ Operation = $Operation; GuardCustody = $GuardCustody; Failure = $Failure })
  $Failure.Data['CrgCentralOperationRetained'] = $true
  return $true
}

function Assert-CrgCentralCapturedState {
  param([object]$Operation, [object]$CapturedInput,
    [ValidatePattern('\A(?:paired-v1|first-attachment-v1)\z', Options = 'None')][string]$Origin,
    [System.Collections.IDictionary]$ExpectedRefs, [AllowNull()][byte[]]$ExpectedPointerBytes,
    [AllowNull()][byte[]]$ExpectedHandoffBytes, [object]$PostCommitResult,
    [switch]$BeforeWorktreePublication, [switch]$WorktreeLanding, [object]$WorktreeCandidate)
  if (($WorktreeLanding -and ($BeforeWorktreePublication -or -not [StringComparer]::Ordinal.Equals($Origin, 'paired-v1'))) -or
      ($null -ne $WorktreeCandidate -and -not $WorktreeLanding)) { throw 'invalid worktree publication state' }
  $captureIndexes = $true
  if ($PSBoundParameters.ContainsKey('PostCommitResult')) {
    if ($PostCommitResult -isnot [pscustomobject] -or $PostCommitResult -is [array] -or $PostCommitResult.Invoked -isnot [bool] -or
        $PostCommitResult.ReadyForPublication -isnot [bool] -or $PostCommitResult.ReadyForPublication -or
        $PostCommitResult.Invoked -ne ($null -ne $PostCommitResult.PSObject.Properties['Result']) -or
        ($PostCommitResult.Invoked -and ($PostCommitResult.Result.ExitCode -isnot [int] -or $PostCommitResult.Result.ExitCode -ne 0))) { throw 'invalid Git LFS post-commit guard result' }
    # A disabled hook leaves the just-verified indexes under the same read custody.
    $captureIndexes = $PostCommitResult.Invoked
  }
  $project = $Operation.ProjectContext; $runtime = $Operation.Runtime
  $assertReads = Get-CrgPublicationCommand -Runtime $runtime -Module paired-operation -Name Assert-CrgPairedOperationReads
  & $assertReads -Owner $Operation.ReadOwner
  $getIndex = Get-CrgPublicationCommand -Runtime $runtime -Module central-context -Name Get-CrgCentralIndexTree
  $assertGitState = & $getIndex.Module { Get-Command Assert-CrgCentralGitState -CommandType Function }
  & $assertGitState -Context $runtime -PublicGitDir $project.Domains.public.GitDir -PrivateGitDir $project.Domains.private.GitDir -PublicRef $project.Domains.public.Ref
  $retention = Get-CrgPublicationCommand -Runtime $runtime -Module paired-retention -Name Read-CrgCompletedPairRetention
  if ($captureIndexes -and -not $BeforeWorktreePublication) {
    $indexState = if ($WorktreeLanding) { 'worktree-index-tree' } else { 'copied-index-tree' }
    $trees = @{}
    foreach ($domain in @('public', 'private')) {
      $captured = $CapturedInput.Indexes[$domain]
      if ($null -eq $captured -or $captured.TreeBytes -isnot [byte[]] -or
          -not [StringComparer]::Ordinal.Equals($captured.Domain, $domain) -or
          -not [StringComparer]::Ordinal.Equals($captured.ValidationState, $indexState)) { throw "central $domain candidate tree has no validated listing to recheck" }
      if ($WorktreeLanding) {
        # Selected entries may share the live index with unrelated staged edits.
        # The reviewed commit takes its tree from the exact live object namespace.
        if (-not [StringComparer]::Ordinal.Equals($captured.TreeOid, $CapturedInput.Bundle.Metadata.ReviewUnit.Fields[$domain + '-tree'])) { throw "central $domain tree differs from the review unit" }
        $trees[$domain] = $captured.TreeOid
        continue
      }
      $index = & $getIndex.Module {
        param($Project, $Domain)
        Get-CrgCentralCopiedIndexIdentity -ProjectContext $Project -Domain $Domain
      } $project $domain
      if (-not [StringComparer]::Ordinal.Equals($index.TreeOid, $captured.TreeOid)) { throw "central $domain staged tree changed from the reviewed candidate" }
      $trees[$domain] = $index.TreeOid
    }
    $listings = & $getIndex.Module {
      param($Project, $PublicTree, $PrivateTree)
      Read-CrgCentralPairedTreeListings -ProjectContext $Project -PublicTree $PublicTree -PrivateTree $PrivateTree
    } $project $trees.public $trees.private
    foreach ($domain in @('public', 'private')) {
      if (-not [StringComparer]::Ordinal.Equals((Get-CrgPublicationDigest -Bytes $listings[$domain]), (Get-CrgPublicationDigest -Bytes $CapturedInput.Indexes[$domain].TreeBytes))) { throw "central $domain tree listing differs from the reviewed candidate" }
    }
    if ($WorktreeLanding) {
      if ($null -ne $WorktreeCandidate) {
        $assertCandidate = Get-CrgPublicationCommand -Runtime $runtime -Module paired-git-operation -Name Assert-CrgPairedWorktreeCandidate
        $null = & $assertCandidate -Candidate $WorktreeCandidate
      }
      $assertProjection = Get-CrgPublicationCommand -Runtime $runtime -Module paired-worktree-publication -Name Assert-CrgPairedWorktreeIndexProjection
      $null = & $assertProjection -Operation $Operation -CapturedInput $CapturedInput
    }
  }
  foreach ($domain in @('public', 'private')) {
    $actualRef = & $retention.Module { param($Project, $Domain) Get-CrgRetentionRef -ProjectContext $Project -Domain $Domain -Ref $Project.Domains[$Domain].Ref } $project $domain
    if ($null -eq $actualRef) { $actualRef = 'absent' }
    if (-not [string]::Equals($actualRef, $ExpectedRefs[$domain], [System.StringComparison]::Ordinal)) { throw "central $domain branch differs from the expected publication state" }
  }
  foreach ($binding in @(@('crg-pair', $ExpectedPointerBytes), @('crg-handoff', $ExpectedHandoffBytes))) {
    $file = & $runtime.ReadFile -Path (Join-Path $project.Domains.public.GitDir $binding[0]) -Maximum 16384 -AllowAbsent
    if ($null -eq $binding[1]) {
      if ($file.Present -isnot [bool] -or $file.Present) { throw "central '$($binding[0])' appeared after capture" }
    } elseif (-not $file.Present -or -not [string]::Equals((Get-CrgPublicationDigest -Bytes $file.Bytes), (Get-CrgPublicationDigest -Bytes $binding[1]), [System.StringComparison]::Ordinal)) { throw "central '$($binding[0])' differs from the captured publication record" }
  }
  $attachment = & $runtime.ReadFile -Path (Join-Path $project.Domains.public.GitDir 'crg-attachment') -Maximum 16384 -AllowAbsent
  if ([string]::Equals($Origin, 'paired-v1', [System.StringComparison]::Ordinal)) {
    if (-not $attachment.Present -or -not [string]::Equals((Get-CrgPublicationDigest -Bytes $attachment.Bytes), (Get-CrgPublicationDigest -Bytes $Operation.AttachmentBytes), [System.StringComparison]::Ordinal)) { throw 'central attachment changed during publication' }
  } elseif ($attachment.Present -and -not [string]::Equals((Get-CrgPublicationDigest -Bytes $attachment.Bytes), (Get-CrgPublicationDigest -Bytes $Operation.AttachmentBytes), [System.StringComparison]::Ordinal)) { throw 'initial attachment conflicts with the reviewed proposal' }
  & $assertReads -Owner $Operation.ReadOwner
}

function Invoke-CrgCentralAuthorLint {
  param([object]$Operation, [object]$CapturedInput, [string]$Origin)
  $Runtime = $Operation.Runtime
  $payload = $Runtime.Payloads['scripts/shared/author-lint.ps1']
  if ($null -eq $payload -or $payload.Bytes -isnot [byte[]] -or -not [string]::Equals($payload.Path, (Join-Path $Runtime.Root 'scripts\shared\author-lint.ps1'), [System.StringComparison]::Ordinal)) { throw 'central author-lint payload is not retained' }
  $arguments = @{}
  $name = if ([string]::Equals($Origin, 'paired-v1', [System.StringComparison]::Ordinal)) { 'PairedInput' } else { 'FirstAttachmentInput' }
  $inputData = @{ Runtime = $Runtime; CapturedInput = $CapturedInput }
  $fields = $CapturedInput.Bundle.Metadata.ReviewUnit.Fields
  $originalPrivateParent = $fields['private-parent']
  if ([string]::Equals($Origin, 'first-attachment-v1', [System.StringComparison]::Ordinal) -and -not [string]::Equals($originalPrivateParent, 'absent', [System.StringComparison]::Ordinal)) {
    # Mandatory review runs from the recorded baseline. Added-line attribution is
    # independently derived from the original adopted parent while the operation
    # owns the exact private namespace, never from the possibly advanced ref.
    $private = $Operation.ProjectContext.Domains.private
    $candidateTree = $CapturedInput.Indexes.private.TreeOid
    if (-not [string]::Equals($fields['private-tree'], $candidateTree, [System.StringComparison]::Ordinal)) { throw 'first-attachment lint attribution differs from the captured private identity' }
    $retention = Get-CrgPublicationCommand -Runtime $Runtime -Module paired-retention -Name Read-CrgCompletedPairRetention
    $parentCommit = & $retention.Module {
      param($ProjectContext, $ParentOid)
      $commit = Read-CrgRetentionCommit -ProjectContext $ProjectContext -Domain private -Oid $ParentOid
      $null = Read-CrgRetentionObject -ProjectContext $ProjectContext -Domain private -Oid $commit.TreeOid -Type tree -Maximum 16777216
      return $commit
    } $Operation.ProjectContext $originalPrivateParent
    if ($null -eq $parentCommit -or $parentCommit.TreeOid -isnot [string]) { throw 'first-attachment lint attribution could not verify the original private parent tree' }
    $parentTree = $parentCommit.TreeOid
    $capture = Get-CrgPublicationCommand -Runtime $Runtime -Module paired-diff -Name Get-CrgPairedGitDiffEvidence
    $diff = & $capture -ProjectContext $Operation.ProjectContext -Domain private -ParentTree $parentTree -CandidateTree $candidateTree -TempParent $private.GitDir
    if ($diff.Ok -isnot [bool] -or -not $diff.Ok -or -not [string]::Equals($diff.Domain, 'private', [System.StringComparison]::Ordinal) -or
        -not [string]::Equals($diff.ParentTree, $parentTree, [System.StringComparison]::Ordinal) -or
        -not [string]::Equals($diff.CandidateTree, $candidateTree, [System.StringComparison]::Ordinal) -or
        $diff.PatchBytes -isnot [byte[]] -or $diff.NameStatusBytes -isnot [byte[]]) {
      $inner = if ($diff.Failure -is [Exception]) { $diff.Failure } else { $null }
      throw [InvalidOperationException]::new("first-attachment private lint attribution failed: $($diff.Reason)", $inner)
    }
    $inputData['PrivateAttribution'] = @{
      Domain = 'private'; Parent = $originalPrivateParent; ParentTree = $parentTree; CandidateTree = $candidateTree
      PatchBytes = $diff.PatchBytes; NameStatusBytes = $diff.NameStatusBytes
    }
  }
  $arguments[$name] = $inputData
  $result = @(& $payload.Path @arguments)
  if ($result.Count -ne 1 -or $result[0].ExitCode -notin @(0, 3) -or
      -not [string]::Equals($result[0].ReviewUnitSha256, $CapturedInput.Bundle.Metadata.ReviewUnit.ReviewUnitSha256, [System.StringComparison]::Ordinal)) { throw 'central author-lint returned an invalid result' }
  Write-Host $result[0].Report
  if ($result[0].ExitCode -eq 3) { throw 'central author-lint reported ERROR-tier findings; review has not started' }
}

function New-CrgCentralReceipt {
  param([object]$Operation, [object]$CapturedInput, [object]$Review,
    [System.Collections.IDictionary]$Results, [string]$Origin)
  $runtime = $Operation.Runtime; $project = $Operation.ProjectContext
  $name = if ([string]::Equals($Origin, 'paired-v1', [System.StringComparison]::Ordinal)) { 'New-CrgPairReceiptBytes' } else { 'New-CrgFirstAttachmentReceiptBytes' }
  $constructor = Get-CrgPublicationCommand -Runtime $runtime -Module paired-governance -Name $name
  $unit = $CapturedInput.Bundle.Metadata.ReviewUnit
  $fields = [ordered]@{}
  foreach ($key in $unit.Fields.Keys) { $fields.Add($key, $unit.Fields[$key]) }
  foreach ($domain in @('public', 'private')) { $fields.Add($domain + '-result', $Results[$domain]) }
  $legs = @($Review.ReviewLegs | ForEach-Object {
    [ordered]@{ leg = [string]$_.Leg; 'preferred-provider' = $_.PreferredProvider; 'required-pass-count' = [string]$_.RequiredPassCount }
  })
  $attempts = @($Review.ReviewAttempts | ForEach-Object {
    [ordered]@{ leg = [string]$_.Leg; attempt = [string]$_.Attempt; 'actual-provider' = $_.ActualProvider
      'scheduled-pass-count' = [string]$_.ScheduledPassCount; 'observed-exit' = [string]$_.ObservedExit
      'transcript-sha256' = $_.TranscriptSha256; 'verdict-sha256' = $_.VerdictSha256; 'exhaustion-sha256' = $_.ExhaustionSha256 }
  })
  return ,(& $constructor -Fields $fields -ReviewLegs $legs -ReviewAttempts $attempts -PublicObjectFormat $project.Domains.public.ObjectFormat -PrivateObjectFormat $project.Domains.private.ObjectFormat)
}

function Invoke-CrgCentralCapturedPublication {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$Operation,
    [Parameter(Mandatory = $true)][object]$CapturedInput,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:paired-v1|first-attachment-v1)\z', Options = 'None')][string]$Origin,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:codex|claude|gemini)\z', Options = 'None')][string]$AuthoringAgent,
    [Diagnostics.Stopwatch]$PhaseTimer)
  Invoke-CrgCentralCandidateReview @PSBoundParameters
}

function Invoke-CrgCentralCandidateReview {
  param([object]$Operation, [object]$CapturedInput, [string]$Origin, [string]$AuthoringAgent,
    [Diagnostics.Stopwatch]$PhaseTimer, [object]$WorktreeCandidate, [switch]$FeedbackOnly)
  $runtime = $Operation.Runtime; $project = $Operation.ProjectContext
  $writePhaseTiming = if ($null -ne $PhaseTimer) { Get-CrgPublicationCommand -Runtime $runtime -Module central-context -Name Write-CrgPhaseTiming }
  $guard = $null; $retained = $false; $ownsGuard = [string]::Equals($Origin, 'paired-v1', [System.StringComparison]::Ordinal)
  $publicationTimer = if ($null -ne $writePhaseTiming -and $ownsGuard) { [Diagnostics.Stopwatch]::StartNew() }
  $openGuard = Get-CrgPublicationCommand -Runtime $runtime -Module central-guards -Name Open-CrgCentralGuardCustody
  $assertGuard = Get-CrgPublicationCommand -Runtime $runtime -Module central-guards -Name Assert-CrgCentralPublicationGuards
  $closeGuard = Get-CrgPublicationCommand -Runtime $runtime -Module central-guards -Name Close-CrgCentralGuardCustody
  $releaseReads = Get-CrgPublicationCommand -Runtime $runtime -Module paired-operation -Name Release-CrgPairedOperationReadFiles
  $writeState = Get-CrgPublicationCommand -Runtime $runtime -Module paired-state -Name Write-CrgPairState
  $removeHandoff = Get-CrgPublicationCommand -Runtime $runtime -Module paired-state -Name Remove-CrgPairHandoff
  $results = [ordered]@{ public = $project.Domains.public.Parent; private = $project.Domains.private.Parent }
  $expected = [ordered]@{ public = $results.public; private = $results.private }
  $pointerBytes = $null
  if ([string]::Equals($Origin, 'paired-v1', [System.StringComparison]::Ordinal)) { $pointerBytes = $Operation.PointerBytes }
  $precedingHandoffBytes = $null
  $candidateState = @{}
  if ([string]::Equals($Origin, 'first-attachment-v1', [System.StringComparison]::Ordinal) -and $null -ne $Operation.PSObject.Properties['CorrectionAnchor']) {
    $precedingHandoffBytes = $Operation.CorrectionAnchor.HandoffBytes
  }
  try {
    if ($null -eq $WorktreeCandidate) {
      if ($ownsGuard) { $guard = & $openGuard -ProjectContext $project -OperationLock $Operation.OperationLock -Origin $Origin }
      else { $guard = $Operation.GuardCustody }
      & $assertGuard -ProjectContext $project -OperationLock $Operation.OperationLock -CapturedInput $CapturedInput -Origin $Origin -GuardCustody $guard
    }
    Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin -ExpectedRefs $expected -ExpectedPointerBytes $pointerBytes -ExpectedHandoffBytes $precedingHandoffBytes -BeforeWorktreePublication:($null -ne $WorktreeCandidate)
    $assertInstructions = Get-CrgPublicationCommand -Runtime $runtime -Module central-instructions -Name Assert-CrgCentralInstructionDiscovery
    $null = & $assertInstructions -Operation $Operation -CapturedInput $CapturedInput -RequireWorkingBytes:([string]::Equals($Origin, 'first-attachment-v1', [System.StringComparison]::Ordinal))
    if ($null -ne $publicationTimer) { & $writePhaseTiming -Timer $publicationTimer -Phase 'commit.preparation-publication-checks' }
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.preparation' }
    Invoke-CrgCentralAuthorLint -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.lint' }
    $reviewName = if ([string]::Equals($Origin, 'paired-v1', [System.StringComparison]::Ordinal)) { 'Invoke-CrgPairedReviewSession' } else { 'Invoke-CrgFirstAttachmentReviewSession' }
    $reviewer = Get-CrgPublicationCommand -Runtime $runtime -Module paired-review-session -Name $reviewName
    # This call owns reviewer children and validates current exits/artifacts.
    # No parameter accepts a saved review result, receipt, or permission flag.
    $reviewArguments = @{ Runtime = $runtime; CapturedInput = $CapturedInput; AuthoringAgent = $AuthoringAgent }
    if ($null -ne $PhaseTimer) { $reviewArguments.PhaseTimer = $PhaseTimer }
    $review = & $reviewer @reviewArguments
    $unit = $CapturedInput.Bundle.Metadata.ReviewUnit
    if ($review -isnot [pscustomobject] -or $review -is [array] -or
        -not [StringComparer]::Ordinal.Equals($review.ValidationState, 'current-invocation-reviewed-pair') -or
        $review.ReviewUnitSha256 -cnotmatch '\A[0-9a-f]{64}\z' -or $review.DescriptorSha256 -cnotmatch '\A[0-9a-f]{64}\z' -or
        -not [string]::Equals($review.ReviewUnitSha256, $unit.ReviewUnitSha256, [System.StringComparison]::Ordinal) -or
        -not [string]::Equals($review.DescriptorSha256, $CapturedInput.Bundle.DescriptorSha256, [System.StringComparison]::Ordinal)) { throw 'current review does not bind the captured publication input' }
    $message = $CapturedInput.Bundle.Buffers['COMMIT-MESSAGE.txt']
    if ($message -isnot [byte[]] -or
        -not [StringComparer]::Ordinal.Equals((Get-CrgPublicationDigest -Bytes $message), $unit.Fields['message-sha256'])) { throw 'captured publication message differs from the reviewed digest' }
    if ($null -ne $WorktreeCandidate) {
      if ($FeedbackOnly) {
        return [pscustomobject]@{ Status = 'reviewed'; Verdict = 'PASS'; Runtime = $runtime.Id
          ReviewUnitSha256 = $review.ReviewUnitSha256; DescriptorSha256 = $review.DescriptorSha256; ReviewOutput = $review.OutputRoot }
      }
      Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin -ExpectedRefs $expected -ExpectedPointerBytes $pointerBytes -BeforeWorktreePublication
      $guard = & $openGuard -ProjectContext $project -OperationLock $Operation.OperationLock -Origin $Origin
      & $assertGuard -ProjectContext $project -OperationLock $Operation.OperationLock -CapturedInput $CapturedInput -Origin $Origin -GuardCustody $guard
      $publish = Get-CrgPublicationCommand -Runtime $runtime -Module paired-worktree-objects -Name Publish-CrgPairedWorktreeObjects
      $setProjection = Get-CrgPublicationCommand -Runtime $runtime -Module paired-worktree-publication -Name Set-CrgPairedWorktreeIndexProjection
      $null = & $publish -Candidate $WorktreeCandidate -Operation $Operation -CapturedInput $CapturedInput
      $null = & $setProjection -Operation $Operation -CapturedInput $CapturedInput
      $candidateState.WorktreeCandidate = $WorktreeCandidate
      $candidateState.WorktreeLanding = $true
    }
    & $assertGuard -ProjectContext $project -OperationLock $Operation.OperationLock -CapturedInput $CapturedInput -Origin $Origin -GuardCustody $guard
    Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin -ExpectedRefs $expected -ExpectedPointerBytes $pointerBytes -ExpectedHandoffBytes $precedingHandoffBytes @candidateState
    # Retention requires the message even when initial attachment reuses both commits.
    $writeMessage = Get-CrgPublicationCommand -Runtime $runtime -Module central-context -Name Write-CrgCentralPrivateMessageBlob
    $messageOid = & $writeMessage -ProjectContext $project -Bytes $message
    if (-not [StringComparer]::Ordinal.Equals($messageOid, $unit.Fields['message-private-blob'])) { throw 'private message object write differs from the reviewed blob identity' }
    $newCommit = Get-CrgPublicationCommand -Runtime $runtime -Module paired-git-operation -Name New-CrgPairedGitResultCommit
    foreach ($domain in @('private', 'public')) {
      $selected = $project.Domains[$domain]
      if ([string]::Equals($selected.Parent, 'absent', [System.StringComparison]::Ordinal) -or
          -not [string]::Equals($CapturedInput.Indexes[$domain].TreeOid, $selected.ParentTree, [System.StringComparison]::Ordinal)) {
        $commit = & $newCommit -ProjectContext $project -OperationLock $Operation.OperationLock -Domain $domain -TreeOid $CapturedInput.Indexes[$domain].TreeOid -ParentOid $selected.Parent -MessageBytes $message
        $results[$domain] = $commit.Value.Oid
      }
    }
    $receiptBytes = New-CrgCentralReceipt -Operation $Operation -CapturedInput $CapturedInput -Review $review -Results $results -Origin $Origin
    $retentionName = if ([string]::Equals($Origin, 'paired-v1', [System.StringComparison]::Ordinal)) { 'Write-CrgPairRetention' } else { 'Write-CrgFirstAttachmentRetention' }
    $retain = Get-CrgPublicationCommand -Runtime $runtime -Module paired-retention -Name $retentionName
    $retentionArguments = @{ ProjectContext = $project; OperationLock = $Operation.OperationLock; ReceiptBytes = $receiptBytes; CapturedInput = $CapturedInput; ReviewAttempts = $review.ReviewAttempts }
    if ([string]::Equals($Origin, 'first-attachment-v1', [System.StringComparison]::Ordinal)) { $retentionArguments.AttachmentBytes = $Operation.AttachmentBytes }
    elseif ($null -ne $PhaseTimer) { $retentionArguments.PhaseTimer = $PhaseTimer }
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.result-preparation' }
    $record = & $retain @retentionArguments
    if ($ownsGuard -and $null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.retention-revalidation' }
    $handoffName = if ([string]::Equals($Origin, 'paired-v1', [System.StringComparison]::Ordinal)) { 'New-CrgPairHandoffBytes' } else { 'New-CrgFirstAttachmentHandoffBytes' }
    $newHandoff = Get-CrgPublicationCommand -Runtime $runtime -Module paired-governance -Name $handoffName
    $handoffArguments = @{ ReceiptBytes = $receiptBytes; PublicObjectFormat = $project.Domains.public.ObjectFormat; PrivateObjectFormat = $project.Domains.private.ObjectFormat }
    if ($null -ne $WorktreeCandidate) { $handoffArguments.WorktreeCandidate = $true }
    $handoff = & $newHandoff @handoffArguments
    if ($null -ne $precedingHandoffBytes) {
      $assertCorrection = Get-CrgPublicationCommand -Runtime $runtime -Module central-attachment -Name Assert-CrgCentralAttachmentCorrectionCandidate
      $null = & $assertCorrection -Operation $Operation -Anchor $Operation.CorrectionAnchor -RequireChanges
      Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin -ExpectedRefs $expected -ExpectedPointerBytes $pointerBytes -ExpectedHandoffBytes $precedingHandoffBytes
    }
    & $releaseReads -Owner $Operation.ReadOwner -Paths @((Join-Path $project.Domains.public.GitDir 'crg-handoff'))
    & $writeState -ProjectContext $project -OperationLock $Operation.OperationLock -Leaf crg-handoff -ExpectedBytes $precedingHandoffBytes -Bytes $handoff
    if ([string]::Equals($Origin, 'first-attachment-v1', [System.StringComparison]::Ordinal)) {
      $associate = Get-CrgPublicationCommand -Runtime $runtime -Module central-attachment -Name Complete-CrgCentralAttachmentAssociation
      $null = & $associate -Operation $Operation
    }
    # The durable handoff precedes every branch update. After any failure,
    # Resume inspects actual refs and obtains a fresh review of retained input.
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.handoff' }
    if ($null -ne $publicationTimer) { $publicationTimer.Restart() }
    Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin -ExpectedRefs $expected -ExpectedPointerBytes $pointerBytes -ExpectedHandoffBytes $handoff @candidateState
    if ($null -ne $publicationTimer) { & $writePhaseTiming -Timer $publicationTimer -Phase 'commit.ref-movement-pre-checks' }
    $update = Get-CrgPublicationCommand -Runtime $runtime -Module paired-git-operation -Name Set-CrgPairedGitExpectedRef
    foreach ($domain in @('private', 'public')) {
      if (-not [string]::Equals($results[$domain], $expected[$domain], [System.StringComparison]::Ordinal)) {
        $null = & $update -ProjectContext $project -OperationLock $Operation.OperationLock -Domain $domain -ExpectedOldOid $expected[$domain] -NewOid $results[$domain]
        $expected[$domain] = $results[$domain]
      }
    }
    if ($null -ne $publicationTimer) { & $writePhaseTiming -Timer $publicationTimer -Phase 'commit.ref-movement-updates' }
    Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin -ExpectedRefs $expected -ExpectedPointerBytes $pointerBytes -ExpectedHandoffBytes $handoff @candidateState
    if ($null -ne $publicationTimer) { & $writePhaseTiming -Timer $publicationTimer -Phase 'commit.ref-movement-post-checks' }
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.ref-movement' }
    if (-not [string]::Equals($record.Receipt.Fields['public-parent'], $record.Receipt.Fields['public-result'], [System.StringComparison]::Ordinal)) {
      $postCommit = Get-CrgPublicationCommand -Runtime $runtime -Module central-guards -Name Invoke-CrgCentralLfsPostCommit
      $postCommitResult = & $postCommit -ProjectContext $project -OperationLock $Operation.OperationLock -GuardCustody $guard -ExpectedPublicOid $record.Receipt.Fields['public-result']
      Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin -ExpectedRefs $expected -ExpectedPointerBytes $pointerBytes -ExpectedHandoffBytes $handoff -PostCommitResult $postCommitResult @candidateState
    }
    if ([string]::Equals($Origin, 'first-attachment-v1', [System.StringComparison]::Ordinal)) {
      $installGuards = Get-CrgPublicationCommand -Runtime $runtime -Module central-guards -Name Install-CrgCentralGuards
      $syncInstructions = Get-CrgPublicationCommand -Runtime $runtime -Module central-instructions -Name Sync-CrgCentralInstructions
      $null = & $syncInstructions -Operation $Operation -Initial -CapturedInput $CapturedInput -ReceiptBytes $receiptBytes
      $null = & $installGuards -GuardCustody $guard
    }
    $newPointer = Get-CrgPublicationCommand -Runtime $runtime -Module paired-governance -Name New-CrgCompletedPairPointerBytes
    $completed = & $newPointer -Origin $Origin -ReceiptSha256 $record.ReceiptSha256
    & $releaseReads -Owner $Operation.ReadOwner -Paths @((Join-Path $project.Domains.public.GitDir 'crg-pair'))
    & $writeState -ProjectContext $project -OperationLock $Operation.OperationLock -Leaf crg-pair -ExpectedBytes $pointerBytes -Bytes $completed
    if ([string]::Equals($Origin, 'first-attachment-v1', [System.StringComparison]::Ordinal)) {
      & $releaseReads -Owner $Operation.ReadOwner -Paths @((Join-Path $project.Domains.public.GitDir 'crg-attachment'))
      & $writeState -ProjectContext $project -OperationLock $Operation.OperationLock -Leaf crg-attachment -Bytes $Operation.AttachmentBytes
    }
    Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin -ExpectedRefs $expected -ExpectedPointerBytes $completed -ExpectedHandoffBytes $handoff @candidateState
    & $releaseReads -Owner $Operation.ReadOwner -Paths @((Join-Path $project.Domains.public.GitDir 'crg-handoff'))
    & $removeHandoff -ProjectContext $project -OperationLock $Operation.OperationLock -ExpectedBytes $handoff
    Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin 'paired-v1' -ExpectedRefs $expected -ExpectedPointerBytes $completed @candidateState
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.finalization' }
    return [pscustomobject]@{ Status = 'completed'; Origin = $Origin; Runtime = $runtime.Id; ReceiptSha256 = $record.ReceiptSha256
      PublicCommit = $results.public; PrivateCommit = $results.private; ReviewOutput = $review.OutputRoot }
  } catch {
    $retained = Save-CrgUncertainCentralOperation -Operation $Operation -GuardCustody $guard -Failure $_.Exception
    throw
  } finally {
    if (-not $retained -and $ownsGuard -and $null -ne $guard) { & $closeGuard -GuardCustody $guard }
  }
}

function Invoke-CrgCentralWorktreeReview {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][string]$TargetRepo, [Parameter(Mandatory = $true)][object]$Context,
    [Parameter(Mandatory = $true)][object]$Request, [Diagnostics.Stopwatch]$PhaseTimer)
  $feedbackOnly = [StringComparer]::Ordinal.Equals($Request.Name, 'Review')
  if ((-not $feedbackOnly -and -not [StringComparer]::Ordinal.Equals($Request.Name, 'ReviewAndCommit')) -or
      $Request.All -isnot [bool] -or $Request.Paths -isnot [array] -or $Request.All -eq ($Request.Paths.Count -gt 0) -or
      -not [Linq.Enumerable]::Contains([string[]]@('codex', 'claude', 'gemini'), [string]$Request.AuthoringAgent, [StringComparer]::Ordinal)) { throw 'worktree review requires an explicit selection, author and review operation' }
  if ($null -ne $Request.MessageFile -and $Request.MessageFile -isnot [string]) { throw 'worktree review requires a message path string' }
  $messagePath = $null
  if (-not [string]::IsNullOrEmpty($Request.MessageFile)) {
    $messagePath = [IO.Path]::GetFullPath([IO.Path]::Combine($TargetRepo, $Request.MessageFile))
    if (-not $messagePath.StartsWith(($TargetRepo.TrimEnd('\') + '\'), [StringComparison]::OrdinalIgnoreCase)) { throw 'worktree review message must remain inside the admitted project' }
  } elseif (-not $feedbackOnly) { throw 'landing a reviewed worktree candidate requires a message file' }
  $open = Get-CrgPublicationCommand -Runtime $Context -Module paired-project-operation -Name Open-CrgPairedProjectOperation
  $close = Get-CrgPublicationCommand -Runtime $Context -Module paired-project-operation -Name Close-CrgPairedProjectOperation
  $closeCandidate = Get-CrgPublicationCommand -Runtime $Context -Module paired-git-operation -Name Close-CrgPairedWorktreeCandidate
  $select = Get-CrgPublicationCommand -Runtime $Context -Module paired-stage -Name Invoke-CrgPairedWorktreeSelection
  $writePhaseTiming = if ($null -ne $PhaseTimer) { Get-CrgPublicationCommand -Runtime $Context -Module central-context -Name Write-CrgPhaseTiming }
  $operation = & $open -TargetRepo $TargetRepo -Runtime $Context -MeasureAdmission:($null -ne $PhaseTimer)
  $candidate = $null; $retained = $false
  try {
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'review.admission' }
    if ($null -eq $messagePath) { $messageBytes = [Text.Encoding]::UTF8.GetBytes("Gate-generated review note. No author commit message was supplied.`n") }
    else {
      $message = & $operation.Runtime.ReadFile -Path $messagePath -Maximum 1048576
      if ($message.Present -isnot [bool] -or -not $message.Present -or $message.Bytes -isnot [byte[]]) { throw 'worktree review could not capture the selected message file' }
      $messageBytes = $message.Bytes
    }
    $arguments = @{ Operation = $operation; MessageBytes = $messageBytes; PhaseTimer = $PhaseTimer }
    if ($null -ne $messagePath) { $arguments.MessagePath = $messagePath.Substring($TargetRepo.TrimEnd('\').Length + 1).Replace('\', '/') }
    if ($Request.All) { $arguments.All = $true } else { $arguments.Paths = $Request.Paths }
    $selection = & $select @arguments
    $candidate = $selection.Candidate; $captured = $selection.CapturedInput
    if ($selection -isnot [pscustomobject] -or $selection -is [array] -or $null -eq $candidate -or $captured.HasChanges -isnot [bool]) { throw 'worktree selection did not return a candidate and captured input' }
    if (-not $captured.HasChanges) { return [pscustomobject]@{ Status = 'no-change'; Runtime = $Context.Id } }
    if ($captured.Bundle.Buffers -isnot [Collections.IDictionary] -or $captured.Bundle.Buffers['COMMIT-MESSAGE.txt'] -isnot [byte[]] -or
        -not [Linq.Enumerable]::SequenceEqual([byte[]]$messageBytes, [byte[]]$captured.Bundle.Buffers['COMMIT-MESSAGE.txt'])) { throw 'worktree selection did not seal the requested message' }
    return Invoke-CrgCentralCandidateReview -Operation $operation -CapturedInput $captured -Origin paired-v1 -AuthoringAgent $Request.AuthoringAgent -PhaseTimer $PhaseTimer -WorktreeCandidate $candidate -FeedbackOnly:$feedbackOnly
  } catch {
    $retained = Save-CrgUncertainCentralOperation -Operation $operation -Failure $_.Exception
    if ($retained -and $null -ne $candidate) { $_.Exception.Data['CrgPairedWorktreeCandidate'] = $candidate }
    throw
  } finally {
    if (-not $retained) {
      if ($null -ne $candidate) {
        try { $null = & $closeCandidate -Candidate $candidate }
        catch {
          $_.Exception.Data['CrgPairedWorktreeCandidate'] = $candidate
          $null = Save-CrgUncertainCentralOperation -Operation $operation -Failure $_.Exception
          throw
        }
      }
      & $close -Operation $operation
    }
  }
}

function Invoke-CrgCentralCommit {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][string]$TargetRepo, [Parameter(Mandatory = $true)][object]$Context,
    [Parameter(Mandatory = $true)][string]$MessageFile,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:codex|claude|gemini)\z', Options = 'None')][string]$AuthoringAgent,
    [Diagnostics.Stopwatch]$PhaseTimer)
  $writePhaseTiming = if ($null -ne $PhaseTimer) { Get-CrgPublicationCommand -Runtime $Context -Module central-context -Name Write-CrgPhaseTiming }
  $open = Get-CrgPublicationCommand -Runtime $Context -Module paired-project-operation -Name Open-CrgPairedProjectOperation
  $close = Get-CrgPublicationCommand -Runtime $Context -Module paired-project-operation -Name Close-CrgPairedProjectOperation
  $operation = & $open -TargetRepo $TargetRepo -Runtime $Context -MeasureAdmission:($null -ne $PhaseTimer)
  $retained = $false
  try {
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.admission' }
    $preparationTimer = if ($null -ne $writePhaseTiming) { [Diagnostics.Stopwatch]::StartNew() }
    $messagePath = if ([IO.Path]::IsPathRooted($MessageFile)) { [IO.Path]::GetFullPath($MessageFile) }
      else { [IO.Path]::GetFullPath((Join-Path $TargetRepo $MessageFile)) }
    $message = & $operation.Runtime.ReadFile -Path $messagePath -Maximum 1048576
    $capture = Get-CrgPublicationCommand -Runtime $operation.Runtime -Module paired-preparation -Name Get-CrgCentralStagedReviewInput
    $input = & $capture -ProjectContext $operation.ProjectContext -OperationId ([guid]::NewGuid().ToString('N')) -PreviousPairSha256 $operation.PreviousReceipt.ReceiptSha256 -MessageBytes $message.Bytes -TempParent $operation.ProjectContext.Domains.private.GitDir -MaximumBlobBytes 33554432 -PreparationTimer $preparationTimer
    if (-not $input.HasChanges) {
      if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.preparation' }
      return [pscustomobject]@{ Status = 'no-change'; Runtime = $Context.Id }
    }
    return Invoke-CrgCentralCapturedPublication -Operation $operation -CapturedInput $input -Origin paired-v1 -AuthoringAgent $AuthoringAgent -PhaseTimer $PhaseTimer
  } catch {
    $retained = Save-CrgUncertainCentralOperation -Operation $operation -Failure $_.Exception
    throw
  } finally { if (-not $retained) { & $close -Operation $operation } }
}

function Invoke-CrgCentralAttach {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][string]$TargetRepo, [Parameter(Mandatory = $true)][object]$Context,
    [Parameter(Mandatory = $true)][string]$MessageFile,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:codex|claude|gemini)\z', Options = 'None')][string]$AuthoringAgent, [string]$PrivateGitDir)
  $open = Get-CrgPublicationCommand -Runtime $Context -Module central-attachment -Name Open-CrgCentralAttachment
  $close = Get-CrgPublicationCommand -Runtime $Context -Module central-attachment -Name Close-CrgCentralAttachment
  $parameters = @{ Runtime = $Context; TargetRepo = $TargetRepo; MessageFile = $MessageFile; AuthoringAgent = $AuthoringAgent }
  if (-not [string]::IsNullOrEmpty($PrivateGitDir)) { $parameters.PrivateGitDir = $PrivateGitDir }
  $operation = $null
  $retained = $false
  try {
    $operation = & $open @parameters
    $result = Invoke-CrgCentralCapturedPublication -Operation $operation -CapturedInput $operation.CapturedInput -Origin first-attachment-v1 -AuthoringAgent $AuthoringAgent
    $cleanup = Get-CrgPublicationCommand -Runtime $operation.Runtime -Module central-attachment -Name Remove-CrgCentralAttachmentProposal
    $null = & $cleanup -Operation $operation
    return $result
  } catch {
    if ($null -eq $operation) {
      $cause = $_.Exception
      while ($null -ne $cause) {
        if ($cause.Data.Contains('CrgCentralAttachmentOperation')) { $operation = $cause.Data['CrgCentralAttachmentOperation']; break }
        $cause = $cause.InnerException
      }
    }
    $retained = Save-CrgUncertainCentralOperation -Operation $operation -GuardCustody $operation.GuardCustody -Failure $_.Exception
    throw
  } finally { if (-not $retained -and $null -ne $operation) { & $close -Operation $operation } }
}

function Invoke-CrgCentralPendingAttachmentStage {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][string]$TargetRepo,
    [Parameter(Mandatory = $true)][object]$Context,
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string[]]$Paths,
    [Diagnostics.Stopwatch]$PhaseTimer)
  $writePhaseTiming = if ($null -ne $PhaseTimer) { Get-CrgPublicationCommand -Runtime $Context -Module central-context -Name Write-CrgPhaseTiming }
  $open = Get-CrgPublicationCommand -Runtime $Context -Module central-attachment -Name Open-CrgCentralAttachment
  $close = Get-CrgPublicationCommand -Runtime $Context -Module central-attachment -Name Close-CrgCentralAttachment
  $stage = Get-CrgPublicationCommand -Runtime $Context -Module paired-stage -Name Invoke-CrgPairedStage
  $operation = $null; $retained = $false
  try {
    $operation = & $open -Runtime $Context -TargetRepo $TargetRepo -StagePaths $Paths
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'stage.admission' }
    $result = & $stage -Operation $operation -Paths $Paths -PendingAttachment -PhaseTimer $PhaseTimer
    if ($null -ne $operation.PSObject.Properties['CorrectionAnchor']) {
      $assertCorrection = Get-CrgPublicationCommand -Runtime $operation.Runtime -Module central-attachment -Name Assert-CrgCentralAttachmentCorrectionCandidate
      $null = & $assertCorrection -Operation $operation -Anchor $operation.CorrectionAnchor -RequireChanges
      if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'stage.correction-validation' }
    }
    $result
  } catch {
    if ($null -eq $operation) {
      $cause = $_.Exception
      while ($null -ne $cause) {
        if ($cause.Data.Contains('CrgCentralAttachmentOperation')) { $operation = $cause.Data['CrgCentralAttachmentOperation']; break }
        $cause = $cause.InnerException
      }
    }
    if ($null -ne $operation) { $retained = Save-CrgUncertainCentralOperation -Operation $operation -GuardCustody $operation.GuardCustody -Failure $_.Exception }
    throw
  } finally { if (-not $retained -and $null -ne $operation) { & $close -Operation $operation } }
  if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'stage.finalization' }
}

Export-ModuleMember -Function Invoke-CrgCentralCommit, Invoke-CrgCentralCapturedPublication, Invoke-CrgCentralAttach, Invoke-CrgCentralPendingAttachmentStage, Invoke-CrgCentralWorktreeReview
