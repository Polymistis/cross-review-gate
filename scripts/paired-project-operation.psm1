# Attached-project operation admission. A preceding receipt identifies governance;
# only a new owned review can authorize a subsequent publication.

function Get-CrgProjectOperationCommand {
  param([string]$Module, [string]$Name)
  $commands = @(Get-Command -Name $Name -Module $Module -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  if ($commands.Count -ne 1) { throw "project operation requires one retained '$Module/$Name' command" }
  return $commands[0]
}

function Open-CrgPairedProjectOperation {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][string]$TargetRepo,
    [Parameter(Mandatory = $true)][object]$Runtime, [switch]$Recovery, [switch]$MeasureAdmission)
  if ($null -eq $Runtime -or $Runtime.ReadFile -isnot [scriptblock] -or
      $Runtime.Id -cnotmatch '\A[0-9a-f]{64}\z' -or $Runtime.Payloads -isnot [System.Collections.IDictionary]) { throw 'project operation requires the retained launcher runtime' }
  $admissionTimer = if ($MeasureAdmission -and -not $Recovery) { [Diagnostics.Stopwatch]::StartNew() }
  $writePhaseTiming = if ($null -ne $admissionTimer) {
    $command = Get-CrgProjectOperationCommand -Module central-context -Name Write-CrgPhaseTiming
    if (-not [string]::Equals($command.Module.Path, $Runtime.Payloads['scripts/central-context.psm1'].Path, [StringComparison]::Ordinal)) { throw 'project admission timing requires the selected runtime central-context module' }
    $command
  }
  $capture = Get-CrgProjectOperationCommand -Module central-context -Name Get-CrgCentralProjectContext
  $readPaths = & $capture.Module { Get-Command Get-CrgStatusGitWorktreePaths -CommandType Function }
  $assertPath = & $capture.Module { Get-Command Assert-CrgContextAbsolutePath -CommandType Function }
  & $assertPath -Path $TargetRepo
  $gitExe = & $capture.Module { Get-CrgCentralGitExecutable }
  $commands = @{}
  foreach ($item in @(
    @{ Module = 'paired-diff'; Names = @('Open-CrgPairedOperationLock', 'Close-CrgPairedOperationLock') },
    @{ Module = 'paired-operation'; Names = @('Open-CrgPairedOperationReads', 'Assert-CrgPairedOperationReads', 'Close-CrgPairedOperationReads', 'Open-CrgPairedExecutableRead', 'Close-CrgPairedExecutableRead') },
    @{ Module = 'private-governance'; Names = @('Read-CrgAttachmentBytes') },
    @{ Module = 'paired-governance'; Names = @('Read-CrgCompletedPairPointerBytes') },
    @{ Module = 'paired-retention'; Names = @('Read-CrgCompletedPairRetention') }
  )) { foreach ($name in $item.Names) { $commands[$name] = Get-CrgProjectOperationCommand -Module $item.Module -Name $name } }
  $roots = New-Object 'System.Collections.Generic.List[string]'
  $lock = $null; $reads = $null; $initialReads = $null; $gitOwner = $null; $complete = $false; $retainOwners = $false
  try {
    # Installed Git may legitimately have hard-linked executable aliases. Hold
    # a dedicated read-only owner before any Git probe; project/payload files
    # keep the stronger single-link ownership required for mutation and cleanup.
    $gitOwner = & $commands['Open-CrgPairedExecutableRead'] -Path $gitExe
    $root, $gitDir, $commonDir = & $readPaths -Root $TargetRepo -GitExe $gitExe -IncludeCommonDir
    if (-not [string]::Equals($TargetRepo, $root, [StringComparison]::OrdinalIgnoreCase)) { throw 'project operation target is not the actual public worktree root' }
    foreach ($path in @($root, $gitDir, $commonDir)) {
      & $assertPath -Path $path
      if (-not $roots.Contains($path)) { $roots.Add($path) }
    }
    $lock = & $commands['Open-CrgPairedOperationLock'] -PublicGitDirectory $gitDir
    # Only the guard installed on the selected opener can authorize private
    # directory custody before the operation itself has read the attachment.
    $admittedAttachment = $null
    if (-not $Recovery -and $null -ne $Runtime.PSObject.Properties['HostAdmission'] -and $null -ne $Runtime.HostAdmission) {
      $opener = $commands['Open-CrgPairedOperationReads']
      $guard = & $opener.Module { Get-Variable -Scope Script -Name CrgHostReadAdmission -ValueOnly -ErrorAction SilentlyContinue }
      if ([object]::ReferenceEquals($guard, $Runtime.HostAdmission) -and
          [string]::Equals($opener.Module.Path, $Runtime.Payloads['scripts/paired-operation.psm1'].Path, [StringComparison]::Ordinal)) {
        $admittedAttachment = $guard.Binding.Selectors | Where-Object { $_.Name -ceq 'attachment' -and $_.Present }
        if ($null -ne $admittedAttachment -and -not $roots.Contains($guard.Binding.PrivateGitDir)) { $roots.Add($guard.Binding.PrivateGitDir) }
      }
    }
    $initialReads = & $commands['Open-CrgPairedOperationReads'] -Runtime $Runtime -OperationLock $lock -ProjectRoots $roots.ToArray() -ExecutableReads @($gitOwner)
    $attachmentFile = & $initialReads.Runtime.ReadFile -Path (Join-Path $gitDir 'crg-attachment') -Maximum 16384 -AllowAbsent:$Recovery
    $attachmentLeaf = 'crg-attachment'
    if (-not $attachmentFile.Present) {
      $attachmentLeaf = 'crg-attachment-pending'
      $attachmentFile = & $initialReads.Runtime.ReadFile -Path (Join-Path $gitDir $attachmentLeaf) -Maximum 16384
    }
    $attachment = & $commands['Read-CrgAttachmentBytes'] -Bytes $attachmentFile.Bytes
    if (-not [string]::Equals($attachment.RuntimeStore, $Runtime.Store, [StringComparison]::OrdinalIgnoreCase)) { throw 'project attachment selects another runtime store' }
    if ($null -ne $admittedAttachment) {
      $sha = [Security.Cryptography.SHA256]::Create()
      try { $digest = ([BitConverter]::ToString($sha.ComputeHash($attachmentFile.Bytes))).Replace('-', '').ToLowerInvariant() }
      finally { $sha.Dispose() }
      if (-not [string]::Equals($digest, $admittedAttachment.Sha256, [StringComparison]::Ordinal) -or
          -not [string]::Equals($attachment.PrivateGitDir, $guard.Binding.PrivateGitDir, [StringComparison]::Ordinal)) { throw 'project attachment differs from the admitted private namespace' }
      $reads = $initialReads; $initialReads = $null
    } else {
      if (-not $roots.Contains($attachment.PrivateGitDir)) { $roots.Add($attachment.PrivateGitDir) }
      # Without a host-proven attachment, overlap both owners across discovery.
      $reads = & $commands['Open-CrgPairedOperationReads'] -Runtime $Runtime -OperationLock $lock -ProjectRoots $roots.ToArray() -ExecutableReads @($gitOwner)
      $currentAttachment = & $reads.Runtime.ReadFile -Path (Join-Path $gitDir $attachmentLeaf) -Maximum 16384
      if (-not [Linq.Enumerable]::SequenceEqual([byte[]]$attachmentFile.Bytes, [byte[]]$currentAttachment.Bytes)) { throw 'project attachment changed during operation custody acquisition' }
      & $commands['Close-CrgPairedOperationReads'] -Owner $initialReads; $initialReads = $null
    }
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $admissionTimer -Phase 'admission.custody' }
    if ($Recovery) {
      $pendingCapture = Get-CrgProjectOperationCommand -Module first-attachment-context -Name Get-CrgCentralFirstAttachmentProjectContext
      $project = & $pendingCapture -TargetRepo $TargetRepo -Context $reads.Runtime -AttachmentBytes $attachmentFile.Bytes -PendingRecovery
    } else { $project = & $capture -TargetRepo $TargetRepo -Context $reads.Runtime }
    # Ordinal: -cne compares by culture and ignores characters such as U+00AD.
    if (-not [string]::Equals($project.Domains.public.GitDir, $gitDir, [StringComparison]::Ordinal) -or
        -not [string]::Equals($project.Domains.public.CommonDir, $commonDir, [StringComparison]::Ordinal) -or
        -not [string]::Equals($project.Domains.private.GitDir, $attachment.PrivateGitDir, [StringComparison]::Ordinal)) { throw 'captured project namespace differs from the held operation roots' }
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $admissionTimer -Phase 'admission.context' }
    $pending = & $reads.Runtime.ReadFile -Path (Join-Path $gitDir 'crg-handoff') -Maximum 16384 -AllowAbsent
    if ($Recovery) {
      if ($null -eq $pending -or -not $pending.Present -or $Runtime.ResumeHandoffSha256 -cnotmatch '\A[0-9a-f]{64}\z') { throw 'recovery admission requires the selected exact handoff' }
      $sha = [Security.Cryptography.SHA256]::Create()
      try { $digest = ([BitConverter]::ToString($sha.ComputeHash($pending.Bytes))).Replace('-', '').ToLowerInvariant() }
      finally { $sha.Dispose() }
      if ($digest -cne $Runtime.ResumeHandoffSha256) { throw 'handoff changed after recorded runtime selection' }
      $pointer = & $reads.Runtime.ReadFile -Path (Join-Path $gitDir 'crg-pair') -Maximum 256 -AllowAbsent
      & $commands['Assert-CrgPairedOperationReads'] -Owner $reads
      $complete = $true
      return [pscustomobject]@{ Runtime = $reads.Runtime; OriginalRuntime = $Runtime; ProjectContext = $project
        OperationLock = $lock; ReadOwner = $reads; GitExecutableOwner = $gitOwner; GuardCustody = $null
        AttachmentBytes = [byte[]]$attachmentFile.Bytes.Clone(); PendingBytes = [byte[]]$pending.Bytes.Clone()
        PointerBytes = $(if ($pointer.Present) { [byte[]]$pointer.Bytes.Clone() } else { $null })
        ValidationState = 'held-recovery-namespace-only'; ReadyForPublication = $false }
    }
    if ($null -eq $pending -or $pending.Present -isnot [bool] -or $pending.Present) { throw 'project has pending or indeterminate paired publication; Resume is required before another operation' }
    $pointerFile = & $reads.Runtime.ReadFile -Path (Join-Path $gitDir 'crg-pair') -Maximum 256
    $pointer = & $commands['Read-CrgCompletedPairPointerBytes'] -Bytes $pointerFile.Bytes
    $retentionModule = $commands['Read-CrgCompletedPairRetention'].Module
    # A central upgrade changes the current prompt compiler, not the preceding
    # pair's identity. Validate the immutable anchor without pretending that the
    # current runtime compiled that older receipt's prepared review buffers.
    $record = & $retentionModule {
      param($ProjectContext, $Pointer)
      Read-CrgRetentionRecord -ProjectContext $ProjectContext -ReceiptSha256 $Pointer.ReceiptSha256 -ExpectedOrigin $Pointer.Origin
    } $project $pointer
    & $retentionModule {
      param($ProjectContext, $Fields, $Origin)
      Assert-CrgRetentionAttachment -ProjectContext $ProjectContext -Fields $Fields -Origin $Origin
      $expected = @{ 'project-id' = $ProjectContext.Status.ProjectId
        'public-git-dir' = $ProjectContext.Domains.public.GitDir; 'public-common-dir' = $ProjectContext.Domains.public.CommonDir
        'private-git-dir' = $ProjectContext.Domains.private.GitDir; 'public-ref' = $ProjectContext.Domains.public.Ref
        'private-ref' = $ProjectContext.Domains.private.Ref }
      # Attachment bytes can survive a worktree move. Match receipt namespace
      # fields separately; matching the attachment digest alone does not bind them.
      # For a linked worktree the context's FolderBinding is 'git-back-link':
      # the Git directory, which a move leaves in place, is matched and Git's
      # back-link already tied the current folder to it, so every receipt check
      # skips public-worktree there. Matching the folder would strand every move.
      if (-not [string]::Equals($ProjectContext.FolderBinding, 'git-back-link', [StringComparison]::Ordinal)) { $expected['public-worktree'] = $ProjectContext.Root }
      foreach ($name in $expected.Keys) { if (-not [string]::Equals($Fields[$name], $expected[$name], [StringComparison]::Ordinal)) { throw "preceding receipt association differs at '$name' (recorded '$($Fields[$name])', current '$($expected[$name])')" } }
      # Admission does not compare the public branch tip with the preceding pair
      # (operator decision 2026-11-23); only its direct ref is reread against the
      # captured tip. The existing checks and bounds on what the operation reads
      # from the tip still apply (docs/central-publication-v1.md). Only the gate
      # writes the private database, so its tip must still be the preceding
      # pair's private result.
      $public = $ProjectContext.Domains.public
      $resultRef = 'refs/crg-results/' + $Fields['public-result']
      $publicRefs = Get-CrgAdmissionPublicLooseRefs -ProjectContext $ProjectContext -BranchRef $public.Ref -ResultRef $resultRef
      $branchOid = if ($null -ne $publicRefs) { $publicRefs.Branch } else { Get-CrgRetentionRef -ProjectContext $ProjectContext -Domain public -Ref $public.Ref }
      if (-not [string]::Equals($branchOid, $public.Parent, [StringComparison]::Ordinal)) { throw 'public branch changed during operation admission' }
      $private = $ProjectContext.Domains.private
      if (-not [string]::Equals($Fields['private-result'], $private.Parent, [StringComparison]::Ordinal) -or -not [string]::Equals($Fields['private-tree'], $private.ParentTree, [StringComparison]::Ordinal) -or
          -not [string]::Equals((Get-CrgRetentionRef -ProjectContext $ProjectContext -Domain private -Ref $private.Ref), $private.Parent, [StringComparison]::Ordinal)) { throw 'private branch does not match the preceding completed pair' }
      $resultOid = if ($null -ne $publicRefs) { $publicRefs.Result } else { Get-CrgRetentionRef -ProjectContext $ProjectContext -Domain public -Ref $resultRef }
      if (-not [string]::Equals($resultOid, $Fields['public-result'], [StringComparison]::Ordinal)) { throw 'preceding public result retention is absent or conflicting' }
    } $project $record.Receipt.Fields $pointer.Origin
    & $commands['Assert-CrgPairedOperationReads'] -Owner $reads
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $admissionTimer -Phase 'admission.previous-record' }
    $complete = $true
    return [pscustomobject]@{ Runtime = $reads.Runtime; ProjectContext = $project; OperationLock = $lock; ReadOwner = $reads; GitExecutableOwner = $gitOwner
      AttachmentBytes = [byte[]]$attachmentFile.Bytes.Clone(); PointerBytes = [byte[]]$pointerFile.Bytes.Clone()
      PreviousReceiptBytes = $record.ReceiptBytes; PreviousReceipt = $record.Receipt
      ValidationState = 'held-project-and-preceding-pair'; ReadyForPublication = $false }
  } catch {
    # Admission's status, capture and retention Git reads raise a child whose
    # exit they cannot confirm as an uncertain failure. That child can still be
    # running under the held reads, lock and Git executable lease, so they stay
    # open on the failure (CrgProjectAdmissionOwners) instead of being released
    # under it.
    $marked = $_.Exception
    while ($null -ne $marked) {
      foreach ($key in $marked.Data.Keys) {
        if ([System.Linq.Enumerable]::Contains([string[]]@('CrgPairedProcessSession', 'CrgPairRetentionUncertainReference', 'CrgUncertainGitChild', 'CrgPairedStageReadOwner', 'CrgCentralHistoryPins'), [string]$key, [System.StringComparer]::Ordinal)) { $retainOwners = $true }
      }
      $marked = $marked.InnerException
    }
    if ($retainOwners) { $_.Exception.Data['CrgProjectAdmissionOwners'] = [pscustomobject]@{ Reads = $reads; InitialReads = $initialReads; OperationLock = $lock; GitExecutableOwner = $gitOwner } }
    throw
  } finally {
    if (-not $complete -and -not $retainOwners) {
      # No reviewer or hook child is launched by admission. If a future caller
      # has admitted children, that caller must establish quiescence separately.
      try {
        if ($null -ne $reads) { & $commands['Close-CrgPairedOperationReads'] -Owner $reads }
        if ($null -ne $initialReads) { & $commands['Close-CrgPairedOperationReads'] -Owner $initialReads }
      } finally {
        try { if ($null -ne $lock) { & $commands['Close-CrgPairedOperationLock'] -Lock $lock; if (-not $lock.Closed) { throw 'project operation lock cleanup is unconfirmed' } } }
        finally { if ($null -ne $gitOwner) { & $commands['Close-CrgPairedExecutableRead'] -Owner $gitOwner } }
      }
    }
  }
}

function Close-CrgPairedProjectOperation {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$Operation)
  if ($null -eq $Operation -or $null -eq $Operation.ReadOwner -or $null -eq $Operation.OperationLock -or $null -eq $Operation.GitExecutableOwner) { throw 'project operation has no retained read/lock/executable ownership' }
  $closeReads = Get-CrgProjectOperationCommand -Module paired-operation -Name Close-CrgPairedOperationReads
  $closeLock = Get-CrgProjectOperationCommand -Module paired-diff -Name Close-CrgPairedOperationLock
  # Complete current children before calling: persisted flags cannot establish
  # quiescence, and the read owner independently asserts the actual native lock.
  & $closeReads -Owner $Operation.ReadOwner
  & $closeLock -Lock $Operation.OperationLock
  if (-not $Operation.OperationLock.Closed) { throw 'project operation lock cleanup is unconfirmed' }
  $closeExecutable = Get-CrgProjectOperationCommand -Module paired-operation -Name Close-CrgPairedExecutableRead
  & $closeExecutable -Owner $Operation.GitExecutableOwner
}

Export-ModuleMember -Function Open-CrgPairedProjectOperation, Close-CrgPairedProjectOperation
