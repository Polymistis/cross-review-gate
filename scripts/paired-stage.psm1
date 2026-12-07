# Ordinary two-index staging. Classification precedes writes; staging is not a
# review receipt or an atomic transaction across the two Git databases.

function Get-CrgStageCommand {
  param([object]$Runtime, [string]$Module, [string]$Name)
  $commands = @(Get-Command -Name $Name -Module $Module -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  $relative = 'scripts/' + $Module + '.psm1'
  if ($Runtime.Payloads -isnot [Collections.IDictionary] -or $relative -cnotin @($Runtime.Payloads.Keys) -or
      $commands.Count -ne 1 -or -not [string]::Equals($commands[0].Module.Path, $Runtime.Payloads[$relative].Path, [StringComparison]::OrdinalIgnoreCase)) {
    throw "staging requires the retained '$Module/$Name' command"
  }
  return $commands[0]
}

function Read-CrgStageWorkingLeaf {
  param([object]$WorkingReads, [object]$ReadCommand, [object[]]$RootPins, [string]$Path,
    [bool]$CaptureBytes, [Collections.Generic.List[object]]$Pins, [switch]$RetainAbsence)
  return & $ReadCommand.Module {
    param($Owner, $Reader, $RootPins, $RelativePath, $Capture, $Pins, $RetainAbsence)
    $state = Get-CrgOperationReadState -Owner $Owner
    & $state.AssertLock -Lock $state.OperationLock
    $parts = @($RelativePath -split '/', 0)
    # Check retained names before any absence or file-replacement return, including
    # a case alias whose retained spelling differs. Phase boundaries check all pins.
    $selectedPins = [Collections.Generic.List[object]]::new($RootPins)
    $parent = $RootPins[-1]
    foreach ($leaf in $parts) {
      $path = Join-Path $parent.Path $leaf
      if (-not $state.Directories.TryGetValue($path, [ref]$parent)) { break }
      $selectedPins.Add($parent)
    }
    & $state.NativeModule {
      param($SelectedPins)
      Assert-CrgAttributeNeutralContextStable -Context @{ Custody = @{ DirectoryPins = $SelectedPins.ToArray(); OwnedDirectories = @(); ControlFiles = @() } } -Boundary 'staging working directories'
    } $selectedPins
    $parent = $RootPins[-1]
    for ($i = 0; $i -lt $parts.Count; $i++) {
      $leaf = $parts[$i]; $path = Join-Path $parent.Path $leaf; $errorCode = 0; $probe = $null
      try {
        $probe = [CrgAttributeNeutral.NativeV1]::OpenReadDirectoryRelative($parent.Handle, $leaf, [ref]$errorCode)
        if ($null -ne $probe -and -not $probe.IsInvalid) {
          if (-not [CrgAttributeNeutral.NativeV1]::IsOrdinaryDirectory($probe)) { throw 'staging refuses a reparse or nonordinary working directory' }
          $parent = Get-CrgOperationReadDirectory -State $state -Path $path
          if (-not [CrgAttributeNeutral.NativeV1]::SameIdentity($probe, $parent.Handle)) { throw 'staging working directory changed during retained acquisition' }
          if ($i -eq $parts.Count - 1) { return [pscustomobject]@{ Kind = 'directory'; Bytes = $null } }
          continue
        }
        if ($errorCode -in @(2, 3)) {
          # Recheck the first missing component under its held parent when review captures a deletion.
          if ($RetainAbsence) { $null = $state.AbsentPaths.Add($path) }
          return [pscustomobject]@{ Kind = 'absent'; Bytes = $null }
        }
        if ($errorCode -ne 267) { throw "staging cannot classify the working path (Win32 error $errorCode)" }
      } finally { if ($null -ne $probe) { $probe.Dispose() } }
      $file = [CrgAttributeNeutral.NativeV1]::OpenReadFileRelative($parent.Handle, $leaf, [ref]$errorCode)
      if ($null -eq $file -or $file.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinaryFile($file)) {
        if ($null -ne $file) { $file.Dispose() }
        throw "staging requires an ordinary no-follow working file (Win32 error $errorCode)"
      }
      $Pins.Add($file)
      # A directory-to-file replacement positively removes old descendant paths.
      if ($i -lt $parts.Count - 1) { return [pscustomobject]@{ Kind = 'absent'; Bytes = $null } }
      if ($Capture) {
        # Only this guarded read may use the directory chain of the selected file.
        $state.StageCapturePath = $path
        try { $record = & $Reader -Path $path -Maximum 16777216 }
        finally { $state.StageCapturePath = $null }
        if ($null -eq $record -or $record.Present -ne $true -or $record.Bytes -isnot [byte[]]) { throw 'private staging lost captured ordinary bytes' }
        return [pscustomobject]@{ Kind = 'file'; Bytes = [byte[]]$record.Bytes.Clone() }
      }
      return [pscustomobject]@{ Kind = 'file'; Bytes = $null }
    }
    throw 'staging working path has no leaf'
  } -Owner $WorkingReads -Reader $WorkingReads.Runtime.ReadFile -RootPins $RootPins -RelativePath $Path -Capture $CaptureBytes -Pins $Pins -RetainAbsence ([bool]$RetainAbsence)
}

function Get-CrgPairedStageIndexState {
  param([object]$Operation)
  $states = [ordered]@{}
  foreach ($domain in @('public', 'private')) {
    $path = $Operation.ProjectContext.Domains[$domain].IndexPath
    try {
      $record = & $Operation.Runtime.ReadFile -Path $path -Maximum 67108864 -AllowAbsent
      if ($null -eq $record -or $record.Present -isnot [bool] -or $record.Bytes -isnot [byte[]]) { throw 'index acquisition returned no complete record' }
      $sha = [Security.Cryptography.SHA256]::Create()
      try { $digest = if ($record.Present) { ([BitConverter]::ToString($sha.ComputeHash($record.Bytes))).Replace('-', '').ToLowerInvariant() } else { $null } }
      finally { $sha.Dispose() }
      $states[$domain] = [pscustomobject]@{ Path = $path; State = if ($record.Present) { 'present' } else { 'absent' }; Sha256 = $digest }
    } catch { $states[$domain] = [pscustomobject]@{ Path = $path; State = 'unavailable'; Sha256 = $null } }
  }
  return $states
}

function Invoke-CrgPairedStage {
  [CmdletBinding(DefaultParameterSetName = 'Paths')]
  param([Parameter(Mandatory = $true)][object]$Operation,
    [Parameter(Mandatory = $true, ParameterSetName = 'All')][switch]$All,
    [Parameter(Mandatory = $true, ParameterSetName = 'Paths')][ValidateNotNullOrEmpty()][string[]]$Paths,
    [Parameter(ParameterSetName = 'Paths')][switch]$PendingAttachment,
    [Diagnostics.Stopwatch]$PhaseTimer)
  Invoke-CrgPairedSelection @PSBoundParameters
}

function Invoke-CrgPairedWorktreeSelection {
  [CmdletBinding(DefaultParameterSetName = 'Paths')]
  param([Parameter(Mandatory = $true)][object]$Operation,
    [Parameter(Mandatory = $true, ParameterSetName = 'All')][switch]$All,
    [Parameter(Mandatory = $true, ParameterSetName = 'Paths')][ValidateNotNullOrEmpty()][string[]]$Paths,
    [Parameter(Mandatory = $true)][byte[]]$MessageBytes, [ValidateNotNullOrEmpty()][string]$MessagePath, [Diagnostics.Stopwatch]$PhaseTimer)
  $close = Get-CrgStageCommand -Runtime $Operation.Runtime -Module paired-git-operation -Name Close-CrgPairedWorktreeCandidate
  $handoff = [pscustomobject]@{ Result = $null; Retain = $false }
  try {
    Invoke-CrgPairedSelection @PSBoundParameters -ReviewHandoff $handoff
    return $handoff.Result
  } catch {
    # Candidate ownership transfers only after the last source recheck and working-read cleanup.
    $failure = $_.Exception
    if ($null -ne $handoff.Result -and $null -ne $handoff.Result.PSObject.Properties['Candidate'] -and $null -ne $handoff.Result.Candidate) {
      if ($handoff.Retain) { $failure.Data['CrgPairedWorktreeCandidate'] = $handoff.Result.Candidate }
      else {
        try { $null = & $close -Candidate $handoff.Result.Candidate }
        catch {
          $_.Exception.Data['CrgPairedWorktreeCandidate'] = $handoff.Result.Candidate
          $_.Exception.Data['CrgWorktreeSelectionFailure'] = $failure
          throw
        }
      }
    }
    throw
  }
}

function Invoke-CrgPairedSelection {
  [CmdletBinding(DefaultParameterSetName = 'Paths')]
  param([Parameter(Mandatory = $true)][object]$Operation,
    [Parameter(Mandatory = $true, ParameterSetName = 'All')][switch]$All,
    [Parameter(Mandatory = $true, ParameterSetName = 'Paths')][ValidateNotNullOrEmpty()][string[]]$Paths,
    [Parameter(ParameterSetName = 'Paths')][switch]$PendingAttachment,
    [Diagnostics.Stopwatch]$PhaseTimer, [byte[]]$MessageBytes, [string]$MessagePath, [object]$ReviewHandoff)
  $WorktreeReview = $null -ne $ReviewHandoff
  $pendingStage = [bool]$PendingAttachment
  $expectedState = if ($pendingStage) { 'held-pending-attachment-candidate' } else { 'held-project-and-preceding-pair' }
  if ($null -eq $Operation -or $Operation.ValidationState -cne $expectedState -or
      $null -eq $Operation.ReadOwner -or $null -eq $Operation.OperationLock -or $null -eq $Operation.GitExecutableOwner -or
      ($PSCmdlet.ParameterSetName -ceq 'All' -and (-not $All -or $pendingStage)) -or
      ($pendingStage -and ($WorktreeReview -or $null -eq $Operation.GuardCustody))) { throw 'selection requires the current admitted operation and explicit scope' }
  $runtime = $Operation.Runtime; $project = $Operation.ProjectContext
  $writePhaseTiming = if ($null -ne $PhaseTimer) { Get-CrgStageCommand -Runtime $runtime -Module central-context -Name Write-CrgPhaseTiming }
  $commands = @{}
  foreach ($item in @(
    @{ Module = 'private-governance'; Names = @('Read-CrgProjectConfigBytes', 'Get-CrgPathOwnership') }
    @{ Module = 'central-context'; Names = @('Read-CrgCentralPreparationSource', 'Read-CrgCentralBlobBytes') }
    if ($WorktreeReview) {
      @{ Module = 'paired-preparation'; Names = @('New-CrgCentralWorktreeReviewInput') }
      @{ Module = 'paired-git-operation'; Names = @('Open-CrgPairedWorktreeInventory', 'Get-CrgPairedGitWorktreeInventory', 'Close-CrgPairedWorktreeInventory') }
    }
    else {
      @{ Module = 'central-guards'; Names = @('Open-CrgCentralGuardCustody', 'Get-CrgCentralGuardBinding', 'Close-CrgCentralGuardCustody') }
      @{ Module = 'paired-operation'; Names = @('Release-CrgPairedOperationReadFiles') }
      @{ Module = 'paired-git-operation'; Names = @('Get-CrgPairedGitStageInventory', 'Set-CrgPairedGitPrivateIndex', 'Add-CrgPairedGitPublicPaths', 'Remove-CrgPairedGitIndexPaths') }
    }
    # Preparation resolves this parser by module name. Bind that name to the retained runtime before capture.
    @{ Module = 'paired-tree'; Names = @('Read-CrgGitTreeBytes') }
    @{ Module = 'paired-operation'; Names = @('Open-CrgPairedOperationReads', 'Read-CrgPairedOperationUntrackedListings', 'Assert-CrgPairedOperationFolderCustody', 'Assert-CrgPairedOperationReads', 'Close-CrgPairedOperationReads') }
  )) { foreach ($name in $item.Names) { $commands[$name] = Get-CrgStageCommand -Runtime $runtime -Module $item.Module -Name $name } }
  $workingReads = $null; $guard = $null; $inventoryLease = $null; $ownsGuard = -not ($pendingStage -or $WorktreeReview)
  $pins = [Collections.Generic.List[object]]::new(); $preserveCustody = $false; $writesStarted = $false; $selectionFailure = $null
  $retainSelection = {
    param([Exception]$Cause)
    if ($WorktreeReview) { $ReviewHandoff.Retain = $true }
    $Cause.Data['CrgPairedStageReadOwner'] = $workingReads; $Cause.Data['CrgPairedStagePins'] = $pins
    $Cause.Data['CrgPairedStageOperation'] = $Operation
    if ($null -ne $guard) { $Cause.Data['CrgCentralGuardCustody'] = $guard }
    if ($null -ne $inventoryLease) { $Cause.Data['CrgPairedWorktreeInventory'] = $inventoryLease }
  }
  try {
    $common = @{ ProjectContext = $project; OperationLock = $Operation.OperationLock }
    $controlPath = $null
    if ($WorktreeReview -and $PSBoundParameters.ContainsKey('MessagePath')) {
      & $commands['Get-CrgPathOwnership'].Module { param($Path) Assert-CrgGovernancePath -Path $Path -AllowGitMetadata } $MessagePath
      # A short Windows name can identify the captured message without spelling the Git leaf.
      $controlPath = & $commands['Open-CrgPairedOperationReads'].Module {
        param($Owner, $Root, $Relative)
        $state = Get-CrgOperationReadState -Owner $Owner
        $file = $state.Files[(Join-Path $Root ($Relative.Replace('/', '\')))]
        if ($null -eq $file) { throw 'worktree review message path must identify the held message file' }
        $rootPin = Get-CrgOperationReadDirectory -State $state -Path $Root
        & $state.NativeModule { Initialize-CrgHostScratchNative }
        $prefix = [CrgHostScratch.NativeV3]::VolumePathOf($rootPin.Handle)
        $path = [CrgHostScratch.NativeV3]::VolumePathOf($file.Handle)
        if ([string]::IsNullOrEmpty($prefix) -or [string]::IsNullOrEmpty($path) -or -not $path.StartsWith($prefix + '\', [StringComparison]::OrdinalIgnoreCase)) {
          throw 'worktree review message must identify a file beneath the held project root'
        }
        return $path.Substring($prefix.Length + 1).Replace('\', '/')
      } $Operation.ReadOwner $project.Root $MessagePath
      foreach ($path in $Paths) {
        if ([StringComparer]::OrdinalIgnoreCase.Equals($path, $controlPath) -or [StringComparer]::OrdinalIgnoreCase.Equals($path, $MessagePath)) {
          throw "selected literal path '$path' is the review message file"
        }
      }
    }
    if ($pendingStage) { $guard = $Operation.GuardCustody }
    elseif ($ownsGuard) { $guard = & $commands['Open-CrgCentralGuardCustody'] @common -Origin paired-v1 }
    if (-not $WorktreeReview) {
      foreach ($domain in @('public', 'private')) { $null = & $commands['Get-CrgCentralGuardBinding'] @common -Domain $domain }
    }
    $before = Get-CrgPairedStageIndexState -Operation $Operation
    if ($before.public.State -cne 'present' -or $before.private.State -cne 'present') { throw 'staging requires both existing fixed indexes before classification' }
    if ($WorktreeReview) {
      # Native Git listings can refresh the shared backing file of a split index.
      $inventoryLease = & $commands['Open-CrgPairedWorktreeInventory'] @common
      $inventory = $commands['Get-CrgPairedGitWorktreeInventory']
    } else { $inventory = $commands['Get-CrgPairedGitStageInventory'] }
    $privateInventory = @((& $inventory @common -Domain private -Kind Tracked).Value)
    if ($pendingStage) {
      # Ordinal: -ceq, Select-Object -Unique and @{} keys compare by culture and ignore characters such as U+00AD.
      $governingConfigEntry = @($privateInventory | Where-Object { [string]::Equals($_.Path, '.crg-project/project.conf', [StringComparison]::Ordinal) })
      if ($governingConfigEntry.Count -gt 1 -or ($governingConfigEntry.Count -eq 1 -and $governingConfigEntry[0].Mode -cnotin @('100644', '100755'))) { throw 'pending attachment staged project configuration is malformed' }
      if ($governingConfigEntry.Count -eq 1) {
        $governingConfigBytes = & $commands['Read-CrgCentralBlobBytes'] -ProjectContext $project -Domain private -BlobOid $governingConfigEntry[0].Oid -Maximum 65536
        $governingConfig = & $commands['Read-CrgProjectConfigBytes'] -Bytes $governingConfigBytes
        $source = [pscustomobject]@{ Config = $governingConfig; ConfigBytes = $governingConfigBytes }
      } else { $source = $null }
    } else {
      $source = & $commands['Read-CrgCentralPreparationSource'] -ProjectContext $project -PublicTreeOid $project.Domains.public.ParentTree -PrivateTreeOid $project.Domains.private.ParentTree -IncludePrivateEntries -IncludePublicEntries:$WorktreeReview
    }
    [string[]]$selection = @()
    if (-not $All) { $selection = [string[]]$Paths.Clone() }
    $configPath = '.crg-project/project.conf'; $configSelected = [bool]$All
    foreach ($path in $selection) {
      if ([string]::Equals($configPath, $path, [StringComparison]::Ordinal) -or $configPath.StartsWith($path + '/', [StringComparison]::Ordinal)) { $configSelected = $true }
    }
    if ([StringComparer]::OrdinalIgnoreCase.Equals($controlPath, $configPath)) { $configSelected = $false }
    if ($pendingStage -and $null -eq $source -and -not $configSelected) { throw 'pending attachment staging requires explicit selection of the missing project configuration' }
    $roots = @([System.Linq.Enumerable]::Distinct([string[]]@($project.Root, $project.Domains.public.GitDir, $project.Domains.public.CommonDir, $project.Domains.private.GitDir), [StringComparer]::Ordinal))
    # Working files use a separate owner: releasing mutable index-read leases
    # must not release the captured config or selected public/private file pins.
    $workingReads = & $commands['Open-CrgPairedOperationReads'] -Runtime $runtime -OperationLock $Operation.OperationLock -ProjectRoots $roots -ExecutableReads @($Operation.GitExecutableOwner)
    $workingRootPins = @(& $commands['Open-CrgPairedOperationReads'].Module {
      param($Owner, $Root)
      (Get-CrgOperationReadDirectoryChain -State (Get-CrgOperationReadState -Owner $Owner) -Path $Root).ToArray()
    } $workingReads $project.Root)
    # Unselected working config is not part of the resulting staged candidate.
    # Using it here can drop a staged reservation before public Git filters run.
    if ($configSelected) {
      $candidate = & $workingReads.Runtime.ReadFile -Path (Join-Path $project.Root $configPath) -Maximum 65536
      $candidateBytes = [byte[]]$candidate.Bytes.Clone()
    } elseif ($WorktreeReview) {
      # Unselected policy comes from the parent used to seed both review trees.
      $candidateBytes = [byte[]]$source.ConfigBytes.Clone()
    } else {
      $entry = @($privateInventory | Where-Object { [string]::Equals($_.Path, $configPath, [StringComparison]::Ordinal) })
      if ($entry.Count -ne 1 -or $entry[0].Mode -cnotin @('100644', '100755')) { throw 'unselected project configuration must be an existing regular private index entry' }
      if (-not $pendingStage -and [string]::Equals($entry[0].Oid, $source.Sources.Config.Entry.Oid, [StringComparison]::Ordinal)) {
        # The governing capture verified this exact private blob. Keep the candidate buffer independent.
        $candidateBytes = [byte[]]$source.ConfigBytes.Clone()
      } else {
        $candidateBytes = & $commands['Read-CrgCentralBlobBytes'] -ProjectContext $project -Domain private -BlobOid $entry[0].Oid -Maximum 65536
      }
    }
    $config = & $commands['Read-CrgProjectConfigBytes'] -Bytes $candidateBytes
    if ($pendingStage -and $null -eq $source) {
      # No private configuration exists when migration failed before its first
      # write. The explicitly selected working configuration establishes both
      # sides of this initial classification; every preserved private entry is
      # still required below to remain private under that exact configuration.
      $source = [pscustomobject]@{ Config = $config; ConfigBytes = $candidateBytes }
    }
    $privateSelectors = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($path in @('.crg-project', 'AGENTS.md', 'CLAUDE.md', 'CROSS-REVIEW-VALUES.md', 'PROJECT-MODE.md', 'PLAN.md', 'History.md') +
        @($source.Config.PrivateDirectories) + @($source.Config.PrivateFiles) + @($config.PrivateDirectories) + @($config.PrivateFiles)) { $null = $privateSelectors.Add($path) }
    $null = & $commands['Get-CrgPathOwnership'] -GoverningConfigBytes $source.ConfigBytes -CandidateConfigBytes $candidateBytes -Paths $selection
    $directorySelectors = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($path in @('.crg-project') + @($source.Config.PrivateDirectories) + @($config.PrivateDirectories)) { $null = $directorySelectors.Add($path) }
    $listings = & $commands['Read-CrgPairedOperationUntrackedListings'] @common -Owner $workingReads -Inventory $inventory -IncludeTracked -IgnoredPaths @($privateSelectors | ForEach-Object { $_ }) `
      -PrivateDirectories @($directorySelectors | ForEach-Object { $_ }) -PrivateFiles @($privateSelectors | Where-Object { -not $directorySelectors.Contains($_) })
    $inventories = @{
      public = $listings.Tracked
      private = $privateInventory
      untracked = $listings.Untracked
      ignored = $listings.Ignored
    }
    $allPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $tracked = @{ public = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase); private = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase) }
    $publicUntracked = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($name in @('public', 'private', 'untracked', 'ignored')) {
      foreach ($entry in $inventories[$name]) {
        $null = $allPaths.Add($entry.Path)
        if ($name -cin @('public', 'private')) { $tracked[$name].Add($entry.Path, $entry) }
        if ($name -ceq 'untracked') { $null = $publicUntracked.Add($entry.Path) }
      }
    }
    $oldPrivate = if ($pendingStage) { @() }
      else { ,$source.PrivateEntries }
    foreach ($entry in $oldPrivate) { if ($entry.Mode -cne '040000') { $null = $allPaths.Add($entry.Path) } }
    $baseline = $tracked
    if ($WorktreeReview) {
      # The real indexes supply visibility flags and working inventory. Only the
      # admitted parents supply entries, modes and removals for the review trees.
      $baseline = @{}
      foreach ($domain in @('public', 'private')) {
        $baseline[$domain] = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        $parentEntries = $source.($domain + 'Entries')
        if ($parentEntries -isnot [object[]] -or -not [StringComparer]::Ordinal.Equals($source.($domain + 'TreeOid'), $project.Domains[$domain].ParentTree)) {
          throw "worktree selection requires the captured $domain parent entries"
        }
        foreach ($entry in $parentEntries) {
          if ($entry.Mode -ceq '040000') { continue }
          $baseline[$domain].Add($entry.Path, $entry)
          $null = $allPaths.Add($entry.Path)
        }
      }
    }
    $ownership = & $commands['Get-CrgPathOwnership'] -GoverningConfigBytes $source.ConfigBytes -CandidateConfigBytes $candidateBytes -Paths @($allPaths | ForEach-Object { $_ })
    $owners = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase); foreach ($entry in $ownership) { $owners.Add($entry.Path, $entry.Ownership) }
    foreach ($entry in @($oldPrivate) + @($baseline.private.get_Values())) {
      if ($entry.Mode -cne '040000' -and $owners[$entry.Path] -cne 'private') { throw "existing private tracked path '$($entry.Path)' requires explicit configuration mapping" }
    }
    $publicAdd = [Collections.Generic.List[string]]::new(); $publicRemove = [Collections.Generic.List[string]]::new()
    if ($WorktreeReview) { $publicEntries = [Collections.Generic.List[object]]::new() }
    $privateAdd = [Collections.Generic.List[object]]::new(); $privateRemove = [Collections.Generic.List[object]]::new()
    $literalSelectors = [Collections.Generic.HashSet[string]]::new($selection, [StringComparer]::Ordinal)
    $selected = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($entry in $ownership) {
      # Literal file selectors can enumerate a replacement directory's children.
      # Such public children still require ordinary public ignore eligibility.
      if ($entry.Ownership -ceq 'public' -and -not $baseline.public.ContainsKey($entry.Path) -and -not $tracked.public.ContainsKey($entry.Path) -and -not $publicUntracked.Contains($entry.Path)) { continue }
      $include = [bool]$All
      if ($literalSelectors.Count -gt 0) {
        # Overlapping literal selections each need an eligible match.
        $literal = $entry.Path
        while ($true) {
          if ($literalSelectors.Contains($literal)) {
            $include = $true
            $null = $selected.Add($literal)
          }
          $slash = $literal.LastIndexOf([char]'/')
          if ($slash -lt 0) { break }
          $literal = $literal.Substring(0, $slash)
        }
      }
      if (-not $include -or [StringComparer]::OrdinalIgnoreCase.Equals($entry.Path, $controlPath)) { continue }
      if ($pendingStage -and $entry.Ownership -cne 'private') { throw "pending attachment staging requires private ownership for selected path '$($entry.Path)'" }
      $hidden = $false
      foreach ($domain in @('public', 'private')) {
        if ($tracked[$domain].ContainsKey($entry.Path) -and ($tracked[$domain][$entry.Path].SkipWorktree -or $tracked[$domain][$entry.Path].AssumeUnchanged)) { $hidden = $true }
      }
      # Git's invisible working entries must not become accidental deletions.
      # Explicit selection requires resolving the visibility flag first.
      if ($hidden) {
        if (-not $All -or $entry.Ownership -ceq 'private') { throw "selected/private path '$($entry.Path)' has skip-worktree or assume-unchanged state requiring explicit resolution" }
        continue
      }
      $leaf = Read-CrgStageWorkingLeaf -WorkingReads $workingReads -ReadCommand $commands['Open-CrgPairedOperationReads'] -RootPins $workingRootPins -Path $entry.Path -CaptureBytes:($entry.Ownership -ceq 'private') -Pins $pins -RetainAbsence:$WorktreeReview
      if ($entry.Ownership -ceq 'private') {
        if ($baseline.public.ContainsKey($entry.Path)) { $publicRemove.Add($entry.Path) }
        if ($leaf.Kind -ceq 'file') {
          $mode = '100644'
          foreach ($domain in @('public', 'private')) {
            if ($baseline[$domain].ContainsKey($entry.Path)) {
              $mode = $baseline[$domain][$entry.Path].Mode
              if ($mode -cnotin @('100644', '100755')) { throw 'private staging cannot reinterpret a tracked nonregular leaf' }
            }
          }
          $privateAdd.Add([pscustomobject]@{ Path = $entry.Path; Mode = $mode; Bytes = $leaf.Bytes })
        } elseif ($baseline.private.ContainsKey($entry.Path)) {
          $privateRemove.Add([pscustomobject]@{ Path = $entry.Path; Mode = '0'; Bytes = $null })
        }
      } elseif ($leaf.Kind -ceq 'file' -or ($leaf.Kind -ceq 'directory' -and
          (($tracked.public.ContainsKey($entry.Path) -and $tracked.public[$entry.Path].Mode -ceq '160000') -or
           ($WorktreeReview -and $baseline.public.ContainsKey($entry.Path) -and $baseline.public[$entry.Path].Mode -ceq '160000')))) {
        $publicAdd.Add($entry.Path)
        if ($WorktreeReview) {
          $mode = if ($leaf.Kind -ceq 'directory') { '160000' } elseif ($baseline.public.ContainsKey($entry.Path) -and $baseline.public[$entry.Path].Mode -ceq '100755') { '100755' } else { '100644' }
          $publicEntries.Add([pscustomobject]@{ Path = $entry.Path; Kind = $leaf.Kind; Mode = $mode })
        }
      } elseif ($baseline.public.ContainsKey($entry.Path)) { $publicRemove.Add($entry.Path) }
    }
    foreach ($path in $selection) { if (-not $selected.Contains($path)) { throw "selected literal path '$path' has no tracked or eligible untracked leaf" } }
    $publicAncestors = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($path in $publicAdd) {
      $ancestor = $path
      while (($slash = $ancestor.LastIndexOf([char]'/')) -ge 0) {
        $ancestor = $ancestor.Substring(0, $slash)
        # An earlier traversal already covered every prefix above a shared ancestor.
        if (-not $publicAncestors.Add($ancestor)) { break }
      }
    }
    $exclusions = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($entry in $ownership) {
      if ($entry.Ownership -cne 'private') { continue }
      # A former private file can become a directory containing public leaves;
      # a literal Git exclusion otherwise reserves descendants too. Explicit
      # private-directory reservations are added separately below.
      if (-not $publicAncestors.Contains($entry.Path)) { $null = $exclusions.Add($entry.Path) }
    }
    foreach ($path in @($source.Config.PrivateDirectories) + @($config.PrivateDirectories)) { $null = $exclusions.Add($path) }
    $privateEntries = @($privateRemove.ToArray() + $privateAdd.ToArray())
    $privateExclusions = [string[]]@($exclusions | ForEach-Object { $_ })
    $assertWorking = {
      & $commands['Assert-CrgPairedOperationReads'] -Owner $workingReads
      if ($listings.Folders.Count -gt 0) { & $commands['Assert-CrgPairedOperationFolderCustody'] -Owner $workingReads -Endpoints $listings.Endpoints }
    }
    if ($null -ne $writePhaseTiming) {
      $phase = if ($WorktreeReview) { 'review.selection' } else { 'stage.preparation' }
      & $writePhaseTiming -Timer $PhaseTimer -Phase $phase
    }
    & $assertWorking
    & $commands['Assert-CrgPairedOperationReads'] -Owner $Operation.ReadOwner
    if ($WorktreeReview) {
      $capture = [pscustomobject]@{
        PublicPaths = $publicAdd.ToArray(); PublicEntries = $publicEntries.ToArray(); PublicRemovedPaths = $publicRemove.ToArray()
        PrivateEntries = $privateEntries; PrivateExclusions = $privateExclusions; GoverningSource = $source
        CandidateConfigBytes = $candidateBytes; WorkingReads = $workingReads; FolderEndpoints = $listings.Endpoints
      }
      $ReviewHandoff.Result = & $commands['New-CrgCentralWorktreeReviewInput'] -Operation $Operation -Selection $capture -MessageBytes $MessageBytes -PhaseTimer $PhaseTimer
      if ($ReviewHandoff.Result -isnot [pscustomobject] -or $ReviewHandoff.Result -is [array] -or
          $null -eq $ReviewHandoff.Result.CapturedInput -or $null -eq $ReviewHandoff.Result.Candidate) {
        throw 'worktree preparation did not return a sealed input and candidate owner'
      }
      & $assertWorking
      & $commands['Assert-CrgPairedOperationReads'] -Owner $Operation.ReadOwner
      return
    }
    & $commands['Release-CrgPairedOperationReadFiles'] -Owner $Operation.ReadOwner
    $writesStarted = $true
    # Remove old leaf entries first for legitimate file/directory transitions.
    $null = & $commands['Remove-CrgPairedGitIndexPaths'] @common -Domain public -Paths $publicRemove.ToArray()
    $null = & $commands['Set-CrgPairedGitPrivateIndex'] @common -Entries $privateEntries
    $null = & $commands['Add-CrgPairedGitPublicPaths'] @common -Paths $publicAdd.ToArray() -PrivateExclusions $privateExclusions
    & $assertWorking
    $after = Get-CrgPairedStageIndexState -Operation $Operation
    if ($after.public.State -cne 'present' -or $after.private.State -cne 'present') { throw 'staging completed Git writes but cannot acquire both resulting indexes' }
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'stage.index-update' }
    return [pscustomobject]@{ PublicPaths = $publicAdd.ToArray(); PublicRemovedPaths = $publicRemove.ToArray()
      PrivatePaths = @($privateRemove.ToArray() + $privateAdd.ToArray() | ForEach-Object { $_.Path })
      Before = $before; After = $after; ValidationState = 'staged-two-indexes'; ReadyForPublication = $false }
  } catch {
    $selectionFailure = $_.Exception; $failure = $selectionFailure
    while ($null -ne $failure) {
      if ($failure.Data.Contains('CrgPairedProcessSession') -or $failure.Data.Contains('CrgPairedGitOperationState') -or
          $failure.Data.Contains('CrgCentralGuardCustody') -or $failure.Data.Contains('CrgUncertainGitChild') -or
          ($WorktreeReview -and ($failure.Data.Contains('CrgPairRetentionUncertainReference') -or $failure.Data.Contains('CrgCentralHistoryPins')))) { $preserveCustody = $true; break }
      $failure = $failure.InnerException
    }
    if ($preserveCustody) {
      & $retainSelection $selectionFailure
    } elseif ($writesStarted) {
      $state = Get-CrgPairedStageIndexState -Operation $Operation
      $_.Exception.Data['CrgPairedStageIndexState'] = $state
      Write-Host "[paired-stage] partial failure: public index=$($state.public.State), private index=$($state.private.State); no rollback was attempted."
    }
    throw
  } finally {
    if (-not $preserveCustody) {
      if ($null -ne $inventoryLease) {
        try { & $commands['Close-CrgPairedWorktreeInventory'] -Inventory $inventoryLease }
        catch {
          if ($null -ne $selectionFailure) { $_.Exception.Data['CrgWorktreeSelectionFailure'] = $selectionFailure }
          & $retainSelection $_.Exception
          throw
        }
      }
      try { if ($ownsGuard -and $null -ne $guard) { & $commands['Close-CrgCentralGuardCustody'] -GuardCustody $guard } }
      finally {
        foreach ($pin in $pins) { $pin.Dispose() }
        if ($null -ne $workingReads) { & $commands['Close-CrgPairedOperationReads'] -Owner $workingReads }
      }
    }
  }
}

Export-ModuleMember -Function Invoke-CrgPairedStage, Invoke-CrgPairedWorktreeSelection
