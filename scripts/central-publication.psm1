# Current owned review is the only publication authority. Retention records
# identify prior work and recovery inputs, never permission for a new operation.
$script:CrgUncertainCentralOperations = New-Object 'System.Collections.Generic.List[object]'
$script:CrgContentUnderReview = New-Object 'System.Collections.Generic.List[object]'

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
      if ([System.Linq.Enumerable]::Contains([string[]]@('CrgPairedProcessSession', 'CrgPairRetentionUncertainReference', 'CrgUncertainGitChild', 'CrgPairedStageReadOwner', 'CrgPairedWorktreeCandidate'), [string]$key, [System.StringComparer]::Ordinal)) { $uncertain = $true }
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
    [AllowNull()][byte[]]$ExpectedHandoffBytes,
    [switch]$SkipIndexes, [switch]$WorktreeLanding)
  if ($WorktreeLanding -and ($SkipIndexes -or -not [StringComparer]::Ordinal.Equals($Origin, 'paired-v1'))) { throw 'invalid worktree publication state' }
  $project = $Operation.ProjectContext; $runtime = $Operation.Runtime
  $assertReads = Get-CrgPublicationCommand -Runtime $runtime -Module paired-operation -Name Assert-CrgPairedOperationReads
  & $assertReads -Owner $Operation.ReadOwner
  $getIndex = Get-CrgPublicationCommand -Runtime $runtime -Module central-context -Name Get-CrgCentralIndexTree
  $assertGitState = & $getIndex.Module { Get-Command Assert-CrgCentralGitState -CommandType Function }
  & $assertGitState -Context $runtime -PublicGitDir $project.Domains.public.GitDir -PrivateGitDir $project.Domains.private.GitDir -PublicRef $project.Domains.public.Ref
  $retention = Get-CrgPublicationCommand -Runtime $runtime -Module paired-retention -Name Read-CrgCompletedPairRetention
  if (-not $SkipIndexes) {
    [string[]]$indexStates = if ($WorktreeLanding) { 'copied-index-tree', 'worktree-index-tree' } else { 'copied-index-tree' }
    $trees = @{}
    foreach ($domain in @('public', 'private')) {
      $captured = $CapturedInput.Indexes[$domain]
      if ($null -eq $captured -or $captured.TreeBytes -isnot [byte[]] -or
          -not [StringComparer]::Ordinal.Equals($captured.Domain, $domain) -or
          -not [Linq.Enumerable]::Contains($indexStates, [string]$captured.ValidationState, [StringComparer]::Ordinal)) { throw "central $domain candidate tree has no validated listing to recheck" }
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
  # No class that this check refuses is a finding under the prototype rules. Its
  # advisory lines are given up for the time: tens of seconds on long documents.
  $governing = $CapturedInput.Bundle.Metadata.Preparations['governing']
  if ([string]::Equals($governing.ModeState, 'valid', [System.StringComparison]::Ordinal) -and [string]::Equals($governing.Mode.Mode, 'prototype', [System.StringComparison]::Ordinal)) { return }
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

# Only one review at a time may land a file in a checkout: whichever landed second
# would have been paid for in full and then stop at the landed file. A name ends
# with this process. The second request is refused and does not wait: its files
# can be half edited by the time the first review ends, its session can be gone,
# and it would occupy one of the few workers that all projects share.
function Enter-CrgCentralContentReview {
  param([object]$CapturedInput)
  $checkout = $CapturedInput.Bundle.Metadata.ReviewUnit.Fields['public-git-dir']
  $paths = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
  foreach ($domain in @('public', 'private')) {
    $changes = [Text.UTF8Encoding]::new($false, $true).GetString($CapturedInput.Bundle.Buffers[$domain + '.name-status'])
    foreach ($line in $changes.Split([char]10)) {
      foreach ($path in ($line.Split([char]9) | Select-Object -Skip 1)) { $paths[$path.ToUpperInvariant()] = $path }
    }
  }
  foreach ($key in $paths.Keys) {
    $name = 'crg-review-' + (Get-CrgPublicationDigest -Bytes ([Text.Encoding]::UTF8.GetBytes($checkout + "`n" + $key)))
    $created = $false
    $script:CrgContentUnderReview.Add([Threading.Mutex]::new($false, $name, [ref]$created))
    if ($created) { continue }
    foreach ($mutex in $script:CrgContentUnderReview) { $mutex.Dispose() }
    throw "'$($paths[$key])' is already under review for landing in this checkout, so no review started. Send this request again when that review has ended."
  }
}

# Refuses before the review what the landing would refuse after it. Nothing
# checked here permits a publication: a landing outside this lock takes the lock
# again and checks the state it then holds.
function Assert-CrgCentralReviewStart {
  param([object]$Operation, [object]$CapturedInput, [string]$Origin,
    [Diagnostics.Stopwatch]$PhaseTimer, [switch]$FeedbackOnly)
  $runtime = $Operation.Runtime; $project = $Operation.ProjectContext
  $writePhaseTiming = if ($null -ne $PhaseTimer) { Get-CrgPublicationCommand -Runtime $runtime -Module central-context -Name Write-CrgPhaseTiming }
  $guard = $null; $retained = $false; $ownsGuard = [string]::Equals($Origin, 'paired-v1', [System.StringComparison]::Ordinal)
  $publicationTimer = if ($null -ne $writePhaseTiming -and $ownsGuard) { [Diagnostics.Stopwatch]::StartNew() }
  $openGuard = Get-CrgPublicationCommand -Runtime $runtime -Module central-guards -Name Open-CrgCentralGuardCustody
  $assertGuard = Get-CrgPublicationCommand -Runtime $runtime -Module central-guards -Name Assert-CrgCentralPublicationGuards
  $closeGuard = Get-CrgPublicationCommand -Runtime $runtime -Module central-guards -Name Close-CrgCentralGuardCustody
  $expected = @{ public = $project.Domains.public.Parent; private = $project.Domains.private.Parent }
  $pointerBytes = $null; $handoffBytes = $null
  if ($ownsGuard) { $pointerBytes = $Operation.PointerBytes }
  elseif ($null -ne $Operation.PSObject.Properties['CorrectionAnchor']) { $handoffBytes = $Operation.CorrectionAnchor.HandoffBytes }
  try {
    if (-not $FeedbackOnly) {
      if ($ownsGuard) { $guard = & $openGuard -ProjectContext $project -OperationLock $Operation.OperationLock -Origin $Origin }
      else { $guard = $Operation.GuardCustody }
      & $assertGuard -ProjectContext $project -OperationLock $Operation.OperationLock -CapturedInput $CapturedInput -Origin $Origin -GuardCustody $guard
    }
    # A paired capture still holds the index it read, or sealed its own.
    Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin -ExpectedRefs $expected -ExpectedPointerBytes $pointerBytes -ExpectedHandoffBytes $handoffBytes -SkipIndexes:$ownsGuard
    $assertInstructions = Get-CrgPublicationCommand -Runtime $runtime -Module central-instructions -Name Assert-CrgCentralInstructionDiscovery
    $null = & $assertInstructions -Operation $Operation -CapturedInput $CapturedInput -RequireWorkingBytes:(-not $ownsGuard)
    if ($null -ne $publicationTimer) { & $writePhaseTiming -Timer $publicationTimer -Phase 'commit.preparation-publication-checks' }
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.preparation' }
    if ($ownsGuard -and -not $FeedbackOnly) { Enter-CrgCentralContentReview -CapturedInput $CapturedInput }
    Invoke-CrgCentralAuthorLint -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.lint' }
  } catch {
    $retained = Save-CrgUncertainCentralOperation -Operation $Operation -GuardCustody $guard -Failure $_.Exception
    throw
  } finally {
    if (-not $retained -and $ownsGuard -and $null -ne $guard) { & $closeGuard -GuardCustody $guard }
  }
}

# This call owns reviewer children and validates current exits/artifacts. No
# exported command accepts a saved review result, receipt, or permission flag: a
# verdict reaches its landing only in the memory of the process that obtained it.
function Invoke-CrgCentralReview {
  param([object]$Runtime, [object]$CapturedInput, [string]$Origin, [string]$AuthoringAgent, [Diagnostics.Stopwatch]$PhaseTimer)
  $reviewName = if ([string]::Equals($Origin, 'paired-v1', [System.StringComparison]::Ordinal)) { 'Invoke-CrgPairedReviewSession' } else { 'Invoke-CrgFirstAttachmentReviewSession' }
  $reviewer = Get-CrgPublicationCommand -Runtime $Runtime -Module paired-review-session -Name $reviewName
  $reviewArguments = @{ Runtime = $Runtime; CapturedInput = $CapturedInput; AuthoringAgent = $AuthoringAgent }
  if ($null -ne $PhaseTimer) { $reviewArguments.PhaseTimer = $PhaseTimer }
  $review = & $reviewer @reviewArguments
  $unit = $CapturedInput.Bundle.Metadata.ReviewUnit
  if ($review -isnot [pscustomobject] -or $review -is [array] -or
      -not [StringComparer]::Ordinal.Equals($review.ValidationState, 'current-invocation-reviewed-pair') -or
      $review.ReviewUnitSha256 -cnotmatch '\A[0-9a-f]{64}\z' -or $review.DescriptorSha256 -cnotmatch '\A[0-9a-f]{64}\z' -or
      -not [string]::Equals($review.ReviewUnitSha256, $unit.ReviewUnitSha256, [System.StringComparison]::Ordinal) -or
      -not [string]::Equals($review.DescriptorSha256, $CapturedInput.Bundle.DescriptorSha256, [System.StringComparison]::Ordinal)) { throw 'current review does not bind the captured publication input' }
  return $review
}

function Invoke-CrgCentralLanding {
  param([object]$Operation, [object]$CapturedInput, [string]$Origin, [object]$Review,
    [Diagnostics.Stopwatch]$PhaseTimer, [object]$ReviewedInput)
  $runtime = $Operation.Runtime; $project = $Operation.ProjectContext
  $writePhaseTiming = if ($null -ne $PhaseTimer) { Get-CrgPublicationCommand -Runtime $runtime -Module central-context -Name Write-CrgPhaseTiming }
  $guard = $null; $retained = $false; $ownsGuard = [string]::Equals($Origin, 'paired-v1', [System.StringComparison]::Ordinal)
  $publicationTimer = if ($null -ne $writePhaseTiming -and $ownsGuard) { [Diagnostics.Stopwatch]::new() }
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
  if ([string]::Equals($Origin, 'first-attachment-v1', [System.StringComparison]::Ordinal) -and $null -ne $Operation.PSObject.Properties['CorrectionAnchor']) {
    $precedingHandoffBytes = $Operation.CorrectionAnchor.HandoffBytes
  }
  try {
    $unit = $CapturedInput.Bundle.Metadata.ReviewUnit
    $message = $CapturedInput.Bundle.Buffers['COMMIT-MESSAGE.txt']
    if ($message -isnot [byte[]] -or
        -not [StringComparer]::Ordinal.Equals((Get-CrgPublicationDigest -Bytes $message), $unit.Fields['message-sha256'])) { throw 'captured publication message differs from the reviewed digest' }
    if ($ownsGuard) { $guard = & $openGuard -ProjectContext $project -OperationLock $Operation.OperationLock -Origin $Origin }
    else { $guard = $Operation.GuardCustody }
    & $assertGuard -ProjectContext $project -OperationLock $Operation.OperationLock -CapturedInput $CapturedInput -Origin $Origin -GuardCustody $guard
    if ($ownsGuard) {
      $setProjection = Get-CrgPublicationCommand -Runtime $runtime -Module paired-worktree-publication -Name Set-CrgPairedWorktreeIndexProjection
      $null = & $setProjection -Operation $Operation -CapturedInput $CapturedInput
    }
    # The one index check of a landing. The result commits take their trees
    # from the reviewed object IDs, so a later index change cannot alter them.
    Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin -ExpectedRefs $expected -ExpectedPointerBytes $pointerBytes -ExpectedHandoffBytes $precedingHandoffBytes -WorktreeLanding:$ownsGuard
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
    $receiptBytes = New-CrgCentralReceipt -Operation $Operation -CapturedInput $CapturedInput -Review $Review -Results $results -Origin $Origin
    $retentionName = if ([string]::Equals($Origin, 'paired-v1', [System.StringComparison]::Ordinal)) { 'Write-CrgPairRetention' } else { 'Write-CrgFirstAttachmentRetention' }
    $retain = Get-CrgPublicationCommand -Runtime $runtime -Module paired-retention -Name $retentionName
    $retentionArguments = @{ ProjectContext = $project; OperationLock = $Operation.OperationLock; ReceiptBytes = $receiptBytes; CapturedInput = $CapturedInput; ReviewAttempts = $Review.ReviewAttempts }
    if ([string]::Equals($Origin, 'first-attachment-v1', [System.StringComparison]::Ordinal)) { $retentionArguments.AttachmentBytes = $Operation.AttachmentBytes }
    else {
      if ($null -ne $PhaseTimer) { $retentionArguments.PhaseTimer = $PhaseTimer }
      if ($null -ne $ReviewedInput) { $retentionArguments.ReviewedInput = $ReviewedInput }
    }
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.result-preparation' }
    $record = & $retain @retentionArguments
    if ($ownsGuard -and $null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.retention-revalidation' }
    $handoffName = if ([string]::Equals($Origin, 'paired-v1', [System.StringComparison]::Ordinal)) { 'New-CrgPairHandoffBytes' } else { 'New-CrgFirstAttachmentHandoffBytes' }
    $newHandoff = Get-CrgPublicationCommand -Runtime $runtime -Module paired-governance -Name $handoffName
    $handoffArguments = @{ ReceiptBytes = $receiptBytes; PublicObjectFormat = $project.Domains.public.ObjectFormat; PrivateObjectFormat = $project.Domains.private.ObjectFormat }
    $handoff = & $newHandoff @handoffArguments
    if ($null -ne $precedingHandoffBytes) {
      $assertCorrection = Get-CrgPublicationCommand -Runtime $runtime -Module central-attachment -Name Assert-CrgCentralAttachmentCorrectionCandidate
      $null = & $assertCorrection -Operation $Operation -Anchor $Operation.CorrectionAnchor -RequireChanges
      Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin -ExpectedRefs $expected -ExpectedPointerBytes $pointerBytes -ExpectedHandoffBytes $precedingHandoffBytes -SkipIndexes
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
    Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin -ExpectedRefs $expected -ExpectedPointerBytes $pointerBytes -ExpectedHandoffBytes $handoff -SkipIndexes
    if ($null -ne $publicationTimer) { & $writePhaseTiming -Timer $publicationTimer -Phase 'commit.ref-movement-pre-checks' }
    $update = Get-CrgPublicationCommand -Runtime $runtime -Module paired-git-operation -Name Set-CrgPairedGitExpectedRef
    foreach ($domain in @('private', 'public')) {
      if (-not [string]::Equals($results[$domain], $expected[$domain], [System.StringComparison]::Ordinal)) {
        $null = & $update -ProjectContext $project -OperationLock $Operation.OperationLock -Domain $domain -ExpectedOldOid $expected[$domain] -NewOid $results[$domain]
        $expected[$domain] = $results[$domain]
      }
    }
    if ($null -ne $publicationTimer) { & $writePhaseTiming -Timer $publicationTimer -Phase 'commit.ref-movement-updates' }
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.ref-movement' }
    if (-not [string]::Equals($record.Receipt.Fields['public-parent'], $record.Receipt.Fields['public-result'], [System.StringComparison]::Ordinal)) {
      $postCommit = Get-CrgPublicationCommand -Runtime $runtime -Module central-guards -Name Invoke-CrgCentralLfsPostCommit
      & $postCommit -ProjectContext $project -OperationLock $Operation.OperationLock -GuardCustody $guard -ExpectedPublicOid $record.Receipt.Fields['public-result']
    }
    Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin -ExpectedRefs $expected -ExpectedPointerBytes $pointerBytes -ExpectedHandoffBytes $handoff -SkipIndexes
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
    Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin $Origin -ExpectedRefs $expected -ExpectedPointerBytes $completed -ExpectedHandoffBytes $handoff -SkipIndexes
    & $releaseReads -Owner $Operation.ReadOwner -Paths @((Join-Path $project.Domains.public.GitDir 'crg-handoff'))
    & $removeHandoff -ProjectContext $project -OperationLock $Operation.OperationLock -ExpectedBytes $handoff
    Assert-CrgCentralCapturedState -Operation $Operation -CapturedInput $CapturedInput -Origin 'paired-v1' -ExpectedRefs $expected -ExpectedPointerBytes $completed -SkipIndexes
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.finalization' }
    return [pscustomobject]@{ Status = 'completed'; Origin = $Origin; Runtime = $runtime.Id; ReceiptSha256 = $record.ReceiptSha256
      PublicCommit = $results.public; PrivateCommit = $results.private; ReviewOutput = $Review.OutputRoot }
  } catch {
    $retained = Save-CrgUncertainCentralOperation -Operation $Operation -GuardCustody $guard -Failure $_.Exception
    throw
  } finally {
    if (-not $retained -and $ownsGuard -and $null -ne $guard) { & $closeGuard -GuardCustody $guard }
  }
}

# What keeps a landing out of the checkout ends by itself or with the author's
# next command: another landing, a merge in progress, another branch checked out,
# a landing that waits for Resume. A passed review costs more than the wait.
function Open-CrgCentralLanding {
  param([string]$TargetRepo, [object]$Context)
  $open = Get-CrgPublicationCommand -Runtime $Context -Module paired-project-operation -Name Open-CrgPairedProjectOperation
  $getIndex = Get-CrgPublicationCommand -Runtime $Context -Module central-context -Name Get-CrgCentralIndexTree
  $isUncertain = & $getIndex.Module { Get-Command Test-CrgContextUncertainFailure -CommandType Function }
  $waited = [Diagnostics.Stopwatch]::StartNew(); $shown = ''
  while ($true) {
    try { return & $open -TargetRepo $TargetRepo -Runtime $Context }
    catch {
      if (& $isUncertain -Failure $_.Exception) { throw }
      $reason = $_.Exception.Message
      if ($waited.Elapsed.TotalMinutes -ge 30) { throw [InvalidOperationException]::new("the review passed, but nothing landed, because the checkout refused the landing for 30 minutes: $reason", $_.Exception) }
      if (-not [string]::Equals($reason, $shown, [StringComparison]::Ordinal)) { $shown = $reason; Write-Host "[central-publication] the review passed; the landing waits for up to 30 minutes: $reason" }
    }
    # Each attempt takes the project lock, for which every other operation waits,
    # so attempts stay rare.
    Start-Sleep -Seconds 15
  }
}

# Another change can land while a review runs. A reviewed change that shares no
# file with it is placed on the new branch tips and captured there like any other.
# Both diffs must equal the reviewed ones byte for byte: they are what the review
# passed. A shared file needs a new review, because no reviewer saw the result.
function Get-CrgCentralLandingInput {
  param([object]$Operation, [object]$Reviewed)
  $project = $Operation.ProjectContext; $runtime = $Operation.Runtime
  $fields = $Reviewed.Bundle.Metadata.ReviewUnit.Fields
  if ([string]::Equals($Operation.PreviousReceipt.ReceiptSha256, $fields['previous-pair'], [StringComparison]::Ordinal) -and
      [string]::Equals($project.Domains.public.Parent, $fields['public-parent'], [StringComparison]::Ordinal) -and
      [string]::Equals($project.Domains.private.Parent, $fields['private-parent'], [StringComparison]::Ordinal)) { return $Reviewed }
  $retention = Get-CrgPublicationCommand -Runtime $runtime -Module paired-retention -Name Read-CrgCompletedPairRetention
  $git = {
    param($Project, $Domain, $Arguments, $ExitCodes = @(0))
    $result = Invoke-CrgRetentionGit -ProjectContext $Project -Domain $Domain -Maximum 67108864 -AllowedExitCodes $ExitCodes -Arguments $Arguments
    [pscustomobject]@{ ExitCode = $result.ExitCode; Records = [Text.UTF8Encoding]::new($false, $true).GetString($result.Bytes).Split([char[]]@([char]0), [StringSplitOptions]::RemoveEmptyEntries) }
  }
  $shared = [Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase); $placed = @{}
  foreach ($domain in @('public', 'private')) {
    $base = $Reviewed.PreparationSources.governing.($domain + 'TreeOid')
    $tip = $project.Domains[$domain].ParentTree; $tree = $Reviewed.Indexes[$domain].TreeOid
    $landed, $changed = foreach ($side in @($tip, $tree)) {
      $names = & $retention.Module $git $project $domain @('diff-tree', '-r', '--no-renames', '--name-only', '-z', $base, $side)
      ,[Collections.Generic.HashSet[string]]::new([string[]]$names.Records, [StringComparer]::OrdinalIgnoreCase)
    }
    $landed.IntersectWith($changed)
    $shared.UnionWith($landed)
    if ($shared.Count -gt 0) { continue }
    $merge = & $retention.Module $git $project $domain @('merge-tree', '--write-tree', '--no-messages', '-z', '-X', 'no-renames', ('--merge-base=' + $base), $tip, $tree) @(0, 1)
    $placed[$domain] = $merge.Records[0]
    # Without a shared file the merge refuses only a file of one side that is a
    # folder of the other.
    if ($merge.ExitCode -ne 0) { $shared.UnionWith($changed) }
  }
  if ($shared.Count -gt 0) {
    $names = "'" + (($shared | Select-Object -First 5) -join "', '") + "'"
    if ($shared.Count -gt 5) { $names += ' and other files' }
    throw "nothing landed: another change that landed during the review also touches $names, so this change needs a new complete review"
  }
  $capture = Get-CrgPublicationCommand -Runtime $runtime -Module paired-preparation -Name Get-CrgCentralStagedReviewInput
  $landing = & $capture -ProjectContext $project -OperationId $fields['operation-id'] -PreviousPairSha256 $Operation.PreviousReceipt.ReceiptSha256 -MessageBytes $Reviewed.Bundle.Buffers['COMMIT-MESSAGE.txt'] -TempParent $project.Domains.private.GitDir -MaximumBlobBytes 33554432 -PlacedTrees $placed
  foreach ($name in @('public-diff-sha256', 'private-diff-sha256')) {
    if (-not [string]::Equals($landing.Bundle.Metadata.ReviewUnit.Fields[$name], $fields[$name], [StringComparison]::Ordinal)) { throw "nothing landed: on the new branch tips this change differs from the reviewed one at '$name', so this change needs a new complete review" }
  }
  $assertInstructions = Get-CrgPublicationCommand -Runtime $runtime -Module central-instructions -Name Assert-CrgCentralInstructionDiscovery
  $null = & $assertInstructions -Operation $Operation -CapturedInput $landing
  Write-Host '[central-publication] another change landed during the review and shares no file with this one; this change lands on top of it'
  return $landing
}

# The review runs without the project lock and without a held project file, so
# the checkout stays usable. What lands is the captured content, not what the
# checkout holds by then.
function Invoke-CrgCentralReviewedLanding {
  param([string]$TargetRepo, [object]$Context, [object]$CapturedInput, [string]$AuthoringAgent, [Diagnostics.Stopwatch]$PhaseTimer)
  $close = Get-CrgPublicationCommand -Runtime $Context -Module paired-project-operation -Name Close-CrgPairedProjectOperation
  $review = Invoke-CrgCentralReview -Runtime $Context -CapturedInput $CapturedInput -Origin paired-v1 -AuthoringAgent $AuthoringAgent -PhaseTimer $PhaseTimer
  $operation = Open-CrgCentralLanding -TargetRepo $TargetRepo -Context $Context
  $retained = $false
  try {
    $landing = Get-CrgCentralLandingInput -Operation $operation -Reviewed $CapturedInput
    $arguments = @{ Operation = $operation; CapturedInput = $landing; Origin = 'paired-v1'; Review = $review; PhaseTimer = $PhaseTimer }
    if (-not [object]::ReferenceEquals($landing, $CapturedInput)) { $arguments.ReviewedInput = $CapturedInput }
    if ($null -ne $PhaseTimer) {
      $writePhaseTiming = Get-CrgPublicationCommand -Runtime $Context -Module central-context -Name Write-CrgPhaseTiming
      & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.landing-admission'
    }
    return Invoke-CrgCentralLanding @arguments
  } catch {
    $retained = Save-CrgUncertainCentralOperation -Operation $operation -Failure $_.Exception
    throw
  } finally { if (-not $retained) { & $close -Operation $operation } }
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
    Assert-CrgCentralReviewStart -Operation $operation -CapturedInput $captured -Origin paired-v1 -PhaseTimer $PhaseTimer -FeedbackOnly:$feedbackOnly
    if (-not $feedbackOnly) {
      # The sealed objects are the reviewed content, and the candidate that owns
      # them ends with this lock. A blocked review leaves them unreferenced in
      # the project's object databases, as staging does.
      $publish = Get-CrgPublicationCommand -Runtime $operation.Runtime -Module paired-worktree-objects -Name Publish-CrgPairedWorktreeObjects
      $assertProjection = Get-CrgPublicationCommand -Runtime $operation.Runtime -Module paired-worktree-publication -Name Assert-CrgPairedWorktreeIndexProjection
      $null = & $publish -Candidate $candidate -Operation $operation -CapturedInput $captured
      $null = & $assertProjection -Operation $operation -CapturedInput $captured -BeforeReview
    }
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
  $arguments = @{ CapturedInput = $captured; AuthoringAgent = $Request.AuthoringAgent; PhaseTimer = $PhaseTimer }
  if (-not $feedbackOnly) { return Invoke-CrgCentralReviewedLanding -TargetRepo $TargetRepo -Context $Context @arguments }
  $review = Invoke-CrgCentralReview -Runtime $Context -Origin paired-v1 @arguments
  return [pscustomobject]@{ Status = 'reviewed'; Verdict = 'PASS'; Runtime = $Context.Id
    ReviewUnitSha256 = $review.ReviewUnitSha256; DescriptorSha256 = $review.DescriptorSha256; ReviewOutput = $review.OutputRoot }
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
    Assert-CrgCentralReviewStart -Operation $operation -CapturedInput $input -Origin paired-v1 -PhaseTimer $PhaseTimer
  } catch {
    $retained = Save-CrgUncertainCentralOperation -Operation $operation -Failure $_.Exception
    throw
  } finally { if (-not $retained) { & $close -Operation $operation } }
  return Invoke-CrgCentralReviewedLanding -TargetRepo $TargetRepo -Context $Context -CapturedInput $input -AuthoringAgent $AuthoringAgent -PhaseTimer $PhaseTimer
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
    $candidate = @{ CapturedInput = $operation.CapturedInput; Origin = 'first-attachment-v1' }
    Assert-CrgCentralReviewStart -Operation $operation @candidate
    $review = Invoke-CrgCentralReview -Runtime $operation.Runtime -AuthoringAgent $AuthoringAgent @candidate
    $result = Invoke-CrgCentralLanding -Operation $operation -Review $review @candidate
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

Export-ModuleMember -Function Invoke-CrgCentralCommit, Invoke-CrgCentralAttach, Invoke-CrgCentralPendingAttachmentStage, Invoke-CrgCentralWorktreeReview
