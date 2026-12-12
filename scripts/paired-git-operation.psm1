# Effective-config Git plumbing only. No review, attachment or publication grant.
# Every child belongs to the existing native owner; caller custody remains borrowed.

$script:CrgGitInventoryMaximumBytes = 16777216
$script:CrgGitInventoryMaximumRecords = 100000
# Git tags inventory records with one status byte and one space.
$script:CrgGitInventoryTagBytes = 2

function Get-CrgOperationGitCommand {
  param([object]$Runtime, [string]$Module, [string]$Name)
  $relative = 'scripts/' + $Module + '.psm1'
  $commands = @(Get-Command -Name $Name -Module $Module -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  # Ordinal: -ceq/-cne/-cin and string overloads compare by culture and ignore characters such as U+00AD.
  if ($null -eq $Runtime -or $Runtime.Payloads -isnot [System.Collections.IDictionary] -or
      $relative -cnotin @($Runtime.Payloads.Keys) -or $Runtime.Payloads[$relative].Bytes -isnot [byte[]] -or
      -not [string]::Equals($Runtime.Payloads[$relative].Path, (Join-Path $Runtime.Root $relative.Replace('/', '\')), [StringComparison]::Ordinal) -or
      $commands.Count -ne 1 -or -not [string]::Equals($commands[0].Module.Path, $Runtime.Payloads[$relative].Path, [StringComparison]::OrdinalIgnoreCase)) {
    throw "effective Git requires the retained '$Module/$Name' command"
  }
  return $commands[0]
}

function Get-CrgOperationGitDigest {
  param([byte[]]$Bytes, [string]$ObjectFormat, [ValidatePattern('\A(?:commit|blob|tree)\z', Options = 'None')][string]$ObjectKind = 'commit')
  $hash = if ([string]::Equals($ObjectFormat, 'sha1', [StringComparison]::Ordinal)) { [Security.Cryptography.SHA1]::Create() } else { [Security.Cryptography.SHA256]::Create() }
  try {
    if (-not [string]::IsNullOrEmpty($ObjectFormat)) {
      if (-not ([string]::Equals($ObjectFormat, 'sha1', [StringComparison]::Ordinal) -or [string]::Equals($ObjectFormat, 'sha256', [StringComparison]::Ordinal))) { throw 'effective Git object format is invalid' }
      $header = [Text.Encoding]::ASCII.GetBytes($ObjectKind + ' ' + $Bytes.Length.ToString([Globalization.CultureInfo]::InvariantCulture) + [char]0)
      $null = $hash.TransformBlock($header, 0, $header.Length, $null, 0)
    }
    $null = $hash.TransformFinalBlock($Bytes, 0, $Bytes.Length)
    return ([BitConverter]::ToString($hash.Hash)).Replace('-', '').ToLowerInvariant()
  } finally { $hash.Dispose() }
}

function Read-CrgOperationGitTreeEntries {
  param($Parser, [string]$ObjectFormat, [string]$Oid, [byte[]]$Bytes)
  $entries = & $Parser -Bytes $Bytes -ObjectFormat $ObjectFormat
  # ls-tree identifies the argument but does not authenticate storage content.
  # Reconstruct each directory object from immediate children in Git order.
  $trees = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  $trees.Add('', @{ Oid = $Oid; Bytes = [IO.MemoryStream]::new() })
  try {
    foreach ($entry in $entries) {
      $separator = $entry.Path.LastIndexOf([char]'/')
      $parent = if ($separator -lt 0) { '' } else { $entry.Path.Substring(0, $separator) }
      $stream = $trees[$parent].Bytes
      $mode = $entry.Mode.TrimStart([char]'0')
      $prefix = [Text.UTF8Encoding]::new($false,$true).GetBytes($mode + ' ' + $entry.Path.Substring($separator + 1) + [char]0)
      $stream.Write($prefix, 0, $prefix.Length)
      for ($i = 0; $i -lt $entry.Oid.Length; $i += 2) { $stream.WriteByte([Convert]::ToByte($entry.Oid.Substring($i,2),16)) }
      if ($entry.Mode -ceq '040000') { $trees.Add($entry.Path, @{ Oid = $entry.Oid; Bytes = [IO.MemoryStream]::new() }) }
    }
    foreach ($tree in $trees.get_Values()) {
      $digest = Get-CrgOperationGitDigest -Bytes $tree.Bytes.ToArray() -ObjectFormat $ObjectFormat -ObjectKind tree
      if (-not [StringComparer]::Ordinal.Equals($digest, $tree.Oid)) { throw "tree listing differs from recorded object identity '$($tree.Oid)'" }
    }
  } finally { foreach ($tree in $trees.get_Values()) { $tree.Bytes.Dispose() } }
  return ,$entries
}

function Assert-CrgOperationGitOid {
  param([string]$Oid, [string]$ObjectFormat)
  $width = if ([string]::Equals($ObjectFormat, 'sha1', [StringComparison]::Ordinal)) { 40 } elseif ([string]::Equals($ObjectFormat, 'sha256', [StringComparison]::Ordinal)) { 64 } else { throw 'effective Git object format is invalid' }
  if ($Oid -cnotmatch ('\A[0-9a-f]{' + $width + '}\z') -or $Oid -cmatch '\A0+\z') { throw 'effective Git requires a canonical nonzero object identity' }
}

function Get-CrgOperationGitEnvironment {
  param([object]$Runtime, [string]$IndexPath)
  $initializer = Get-CrgOperationGitCommand -Runtime $Runtime -Module paired-review-session -Name Invoke-CrgPairedReviewSession
  $raw = & $initializer.Module {
    # Reuse the retained native raw-block reader, not a lossy environment map.
    $null = Get-CrgPairedSessionEnvironment
    return ,([CrgPairedSession.EnvironmentV1]::Capture())
  }
  $path = [Environment]::GetEnvironmentVariable('Path', [EnvironmentVariableTarget]::Process)
  if ([string]::IsNullOrEmpty($path)) { throw 'effective Git requires a nonempty process Path' }
  $entries = New-Object 'System.Collections.Generic.List[string]'
  $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  foreach ($entry in $raw) {
    if ([string]::IsNullOrEmpty($entry) -or $entry.Contains([char]0)) { throw 'effective Git raw environment is malformed' }
    $separator = if ($entry.StartsWith('=', [StringComparison]::Ordinal)) { $entry.IndexOf([char]'=', 1) } else { $entry.IndexOf([char]'=') }
    if ($separator -le 0) { throw 'effective Git raw environment lacks a name boundary' }
    $name = $entry.Substring(0, $separator)
    if ($name -imatch '\AGIT_(?:CONFIG(?:_.*)?|ATTR_.*|GRAFT_FILE|SHALLOW_FILE|DIR|WORK_TREE|INDEX_FILE|COMMON_DIR|OBJECT_DIRECTORY|ALTERNATE_OBJECT_DIRECTORIES|NAMESPACE|REFERENCE_BACKEND|REPLACE_REF_BASE|CEILING_DIRECTORIES|DISCOVERY_ACROSS_FILESYSTEM|EXEC_PATH|TEMPLATE_DIR|LITERAL_PATHSPECS|GLOB_PATHSPECS|NOGLOB_PATHSPECS|ICASE_PATHSPECS)\z') {
      throw "effective Git refuses ambient authority carrier '$name'"
    }
    if ([string]::Equals($name, 'Path', [StringComparison]::OrdinalIgnoreCase) -or $name -imatch '\AGIT_(?:NO_REPLACE_OBJECTS|NO_LAZY_FETCH|OPTIONAL_LOCKS)\z' -or $name -imatch '\ACROSS_REVIEW_') { continue }
    # HOME/XDG, ordinary config lookup and legitimate author/committer metadata
    # remain exact. Ambiguous raw duplicate spellings are not resolved by guess.
    if (-not $seen.Add($name)) { throw "effective Git refuses duplicate raw environment name '$name'" }
    $entries.Add($entry)
  }
  $entries.Add('Path=' + $path)
  $entries.Add('GIT_NO_REPLACE_OBJECTS=1'); $entries.Add('GIT_NO_LAZY_FETCH=1'); $entries.Add('GIT_OPTIONAL_LOCKS=0')
  if (-not [string]::IsNullOrEmpty($IndexPath)) { $entries.Add('GIT_INDEX_FILE=' + $IndexPath) }
  return ,$entries.ToArray()
}

function Open-CrgOperationGitState {
  param([object]$ProjectContext, [object]$OperationLock, [string]$Domain, [string]$IndexPath, [switch]$ReviewRead)
  if ($null -eq $ProjectContext -or $ProjectContext.Schema -ne 1 -or
      $ProjectContext.Domains -isnot [System.Collections.IDictionary] -or $ProjectContext.Domains.Count -ne 2 -or
      -not ([string]::Equals($Domain, 'public', [StringComparison]::Ordinal) -or [string]::Equals($Domain, 'private', [StringComparison]::Ordinal)) -or $null -eq $ProjectContext.Runtime -or
      $ProjectContext.Runtime.Id -cnotmatch '\A[0-9a-f]{64}\z' -or $ProjectContext.Runtime.ReadFile -isnot [scriptblock]) { throw 'effective Git requires a retained two-domain project context' }
  $runtime = $ProjectContext.Runtime
  $commands = @{}
  foreach ($item in @(
    @{ Module = 'paired-diff'; Names = @('Assert-CrgPairedOperationLock', 'New-CrgPairedIndexCopy') },
    @{ Module = 'paired-process'; Names = @('Start-CrgPairedReviewProcess', 'Wait-CrgPairedReviewProcess', 'Complete-CrgPairedReviewProcess', 'Stop-CrgPairedReviewProcess', 'Close-CrgPairedReviewProcess') },
    @{ Module = 'private-governance'; Names = @('Read-CrgAttachmentBytes') }
  )) { foreach ($name in $item.Names) { $commands[$name] = Get-CrgOperationGitCommand -Runtime $runtime -Module $item.Module -Name $name } }
  & $commands['Assert-CrgPairedOperationLock'] -Lock $OperationLock
  $paths = New-Object 'System.Collections.Generic.List[string]'
  $paths.Add($ProjectContext.Root); $paths.Add($ProjectContext.GitExe)
  foreach ($name in @('public', 'private')) {
    if (-not $ProjectContext.Domains.Contains($name)) { throw 'effective Git domain is absent' }
    $selected = $ProjectContext.Domains[$name]
    foreach ($path in @($selected.GitDir, $selected.CommonDir, $selected.ObjectDir, $selected.IndexPath)) { $paths.Add($path) }
    if (-not ([string]::Equals($selected.ObjectFormat, 'sha1', [StringComparison]::Ordinal) -or [string]::Equals($selected.ObjectFormat, 'sha256', [StringComparison]::Ordinal)) -or
        -not [string]::Equals($selected.ObjectDir, (Join-Path $selected.CommonDir 'objects'), [StringComparison]::Ordinal)) { throw 'effective Git object namespace is invalid' }
    $expectedIndex = if ($name -ceq 'public') { Join-Path $selected.GitDir 'index' } else { Join-Path $ProjectContext.Domains.public.GitDir 'crg-private-index' }
    if (-not [string]::Equals($selected.IndexPath, $expectedIndex, [StringComparison]::Ordinal)) { throw 'effective Git index is not the fixed context-associated index' }
    & $commands['Read-CrgAttachmentBytes'].Module { param($Ref) Assert-CrgGovernanceBranchRef -Ref $Ref } $selected.Ref
    if ([string]::Equals($name, 'private', [StringComparison]::Ordinal) -and [string]::Equals($selected.Parent, 'absent', [StringComparison]::Ordinal)) { continue }
    Assert-CrgOperationGitOid -Oid $selected.Parent -ObjectFormat $selected.ObjectFormat
  }
  & $commands['Read-CrgAttachmentBytes'].Module {
    param($Paths)
    foreach ($path in $Paths) {
      Assert-CrgGovernancePath -Path $path -Absolute -AllowGitMetadata
      if (-not [string]::Equals([IO.Path]::GetFullPath($path), $path, [StringComparison]::Ordinal)) { throw 'effective Git path is not canonical' }
    }
  } $paths.ToArray()
  if (-not [string]::Equals($OperationLock.PublicGitDirectory, $ProjectContext.Domains.public.GitDir, [StringComparison]::Ordinal) -or
      -not [string]::Equals($ProjectContext.Domains.private.GitDir, $ProjectContext.Domains.private.CommonDir, [StringComparison]::Ordinal) -or
      [string]::Equals($ProjectContext.Domains.public.CommonDir, $ProjectContext.Domains.private.CommonDir, [StringComparison]::OrdinalIgnoreCase)) { throw 'effective Git lock or domain separation differs from the captured project' }
  if (-not [string]::IsNullOrEmpty($IndexPath) -and -not [string]::Equals($IndexPath, $ProjectContext.Domains[$Domain].IndexPath, [StringComparison]::Ordinal)) { throw 'effective Git refuses a caller-selected index path' }
  $environment = Get-CrgOperationGitEnvironment -Runtime $runtime -IndexPath $IndexPath
  $gitFile = & $runtime.ReadFile -Path $ProjectContext.GitExe -Maximum 16777216
  if ($null -eq $gitFile -or $gitFile.Present -ne $true -or $gitFile.Bytes -isnot [byte[]] -or
      -not [string]::Equals($gitFile.Path, $ProjectContext.GitExe, [StringComparison]::Ordinal) -or $gitFile.Stream -isnot [IO.FileStream] -or
      -not $gitFile.Stream.CanRead -or $gitFile.Stream.CanWrite -or $gitFile.Stream.SafeFileHandle.IsClosed) { throw 'effective Git requires the borrowed retained executable stream' }
  $native = $commands['New-CrgPairedIndexCopy'].Module
  $custody = @{ DirectoryPins = (New-Object 'System.Collections.Generic.List[object]'); OwnedDirectories = (New-Object 'System.Collections.Generic.List[object]'); ControlFiles = (New-Object 'System.Collections.Generic.List[object]') }
  $state = [pscustomobject]@{ ProjectContext = $ProjectContext; OperationLock = $OperationLock; Domain = $Domain; Commands = $commands
    NativeModule = $native; Custody = $custody; EnvironmentEntries = $environment; GitFile = $gitFile; Directory = $null; CandidateRepository = $null
    CandidateAttributePins = [Collections.Generic.List[object]]::new(); InventoryGitDir = $null; InventorySettings = @()
    GitParent = $null; GitSha256 = (Get-CrgOperationGitDigest -Bytes $gitFile.Bytes)
    Session = $null; Transcript = $null; BorrowedTranscriptHandle = $null; TranscriptRecord = $null; TranscriptAddedRef = $false
    LfsExecutable = $null; LfsExecutableCommands = $null; InputStream = $null; InputHandle = $null; InputRecord = $null; InputAddedRef = $false
    Observations = (New-Object 'System.Collections.Generic.List[object]'); Closed = $false }
  try {
    $state.Directory = & $native {
      param($State)
      Initialize-CrgAttributeNeutralNative
      $paths = @($State.ProjectContext.Root, [IO.Path]::GetDirectoryName($State.ProjectContext.GitExe))
      foreach ($name in @('public', 'private')) {
        $domain = $State.ProjectContext.Domains[$name]
        $paths += @($domain.GitDir, $domain.CommonDir, $domain.ObjectDir)
      }
      # Acquire ancestor roots strongly before a child chain can introduce a
      # weaker pin for the same path; native custody cannot upgrade in place.
      foreach ($path in @($paths | Sort-Object Length)) {
        $null = Enter-CrgAttributeNeutralDirectoryChain -Path $path -Pins $State.Custody.DirectoryPins -DenyLeafRename
      }
      $State.GitParent = Enter-CrgAttributeNeutralDirectoryChain -Path ([IO.Path]::GetDirectoryName($State.ProjectContext.GitExe)) -Pins $State.Custody.DirectoryPins -DenyLeafRename
      $parent = Enter-CrgAttributeNeutralDirectoryChain -Path $State.ProjectContext.Domains.private.GitDir -Pins $State.Custody.DirectoryPins -DenyLeafRename
      $leaf = '.crg-git-operation-' + [guid]::NewGuid().ToString('N')
      New-CrgAttributeNeutralOwnedDirectory -Custody $State.Custody -Parent $parent -Leaf $leaf -Path (Join-Path $parent.Path $leaf) -Label 'private effective Git operation'
    } $state
    if ($ReviewRead) {
      # Even read-only Git can open configured trace sinks or refresh a split
      # backing file. Configuration discovery and namespace checks use an
      # absent owned index before either kind of candidate storage exists.
      $state.EnvironmentEntries = @($environment | Where-Object { $_ -inotmatch '\A(?:GIT_(?:INDEX_FILE|TRACE[^=]*|REDIRECT_STD(?:ERR|IN|OUT))|LANG|LC_ALL)=' }) +
        @(('GIT_INDEX_FILE='+(Join-Path $state.Directory.Path 'unused-index')), 'LC_ALL=C', 'LANG=C','GIT_TRACE2=0','GIT_TRACE2_EVENT=0','GIT_TRACE2_PERF=0')
    }
    return $state
  } catch { $null = & $native { param($Custody) Close-CrgAttributeNeutralContext -Custody $Custody } $custody; throw }
}

function Assert-CrgOperationGitState {
  param([object]$State)
  if ($State.Closed) { throw 'effective Git custody is closed' }
  & $State.Commands['Assert-CrgPairedOperationLock'] -Lock $State.OperationLock
  & $State.NativeModule {
    param($Custody)
    # Match the existing PS5 operation-lock caller: generic lists reached
    # through a property must become concrete arrays before the shared check.
    $snapshot = @{ DirectoryPins = $Custody.DirectoryPins.ToArray(); OwnedDirectories = $Custody.OwnedDirectories.ToArray(); ControlFiles = $Custody.ControlFiles.ToArray() }
    Assert-CrgAttributeNeutralContextStable -Context @{ Custody = $snapshot } -Boundary 'effective Git child'
  } $State.Custody
  $errorCode = 0; $probe = $null
  try {
    # Installed executable hard links are read-only aliases, not mutable
    # project/evidence leaves. Keep the latter single-link checks unchanged.
    $probe = [CrgAttributeNeutral.NativeV1]::OpenReadFileRelative($State.GitParent.Handle, [IO.Path]::GetFileName($State.ProjectContext.GitExe), [ref]$errorCode)
    if ($null -eq $probe -or $probe.IsInvalid -or $State.GitFile.Stream.SafeFileHandle.IsClosed -or
        -not [CrgAttributeNeutral.NativeV1]::IsOrdinaryFile($probe) -or
        -not [CrgAttributeNeutral.NativeV1]::IsOrdinaryFile($State.GitFile.Stream.SafeFileHandle) -or
        -not [CrgAttributeNeutral.NativeV1]::SameIdentity($probe, $State.GitFile.Stream.SafeFileHandle)) { throw 'effective Git executable lost retained relative identity' }
    $actual = & $State.NativeModule { param($Handle) Get-CrgOwnedBinaryFileDigest -Record @{ Handle = $Handle } } $State.GitFile.Stream.SafeFileHandle
    if ($actual.Length -ne $State.GitFile.Bytes.Length -or $actual.Sha256 -cne $State.GitSha256 -or
        (Get-CrgOperationGitDigest -Bytes $State.GitFile.Bytes) -cne $State.GitSha256) { throw 'effective Git executable differs from the retained bytes' }
  } finally { if ($null -ne $probe) { $probe.Dispose() } }
  if ($null -ne $State.LfsExecutable) { & $State.LfsExecutableCommands.Assert -Owner $State.LfsExecutable }
  foreach ($pin in $State.CandidateAttributePins) {
    $errorCode = 0
    if (-not [CrgAttributeNeutral.NativeV1]::PathNamesExactHandle($pin.Path,$pin.Handle,$false,[ref]$errorCode)) { throw 'candidate attributes lost their captured identity' }
  }
}

function Close-CrgOperationGitTranscript {
  param([object]$State)
  if ($null -ne $State.Transcript) { $State.Transcript.Dispose(); $State.Transcript = $null }
  if ($null -ne $State.BorrowedTranscriptHandle) { $State.BorrowedTranscriptHandle.Dispose(); $State.BorrowedTranscriptHandle = $null }
  if ($State.TranscriptAddedRef) { $State.TranscriptRecord.Handle.DangerousRelease(); $State.TranscriptAddedRef = $false }
  $State.TranscriptRecord = $null
}

function Close-CrgOperationGitInput {
  param([object]$State)
  if ($null -ne $State.Session) { throw 'effective Git input release requires confirmed child quiescence' }
  if ($null -ne $State.InputStream) { $State.InputStream.Dispose(); $State.InputStream = $null }
  if ($null -ne $State.InputHandle) { $State.InputHandle.Dispose(); $State.InputHandle = $null }
  if ($State.InputAddedRef) { $State.InputRecord.Handle.DangerousRelease(); $State.InputAddedRef = $false }
  $State.InputRecord = $null
}

function Close-CrgOperationGitState {
  param([object]$State)
  if ($null -ne $State.Session) {
    try {
      $stopped = @(& $State.Commands['Stop-CrgPairedReviewProcess'] -Session $State.Session -TimeoutMilliseconds 60000)
      if ($stopped.Count -ne 1 -or -not $stopped[0].Quiescent -or $null -ne $stopped[0].Error) { throw 'effective Git child stop is unconfirmed' }
      $closed = @(& $State.Commands['Close-CrgPairedReviewProcess'] -Session $State.Session)
      if ($closed.Count -ne 1 -or -not $closed[0].Closed -or -not $closed[0].Quiescent -or $null -ne $closed[0].Error) { throw 'effective Git child close is unconfirmed' }
      $State.Session = $null
    } catch {
      # The state keeps every stream/pin plus the borrowed runtime and operation
      # lock reachable. Never release namespace custody on uncertain child exit.
      $failure = [InvalidOperationException]::new('effective Git descendant cleanup is unconfirmed; retain the operation and all child custody', $_.Exception)
      $failure.Data['CrgPairedProcessSession'] = $State.Session
      $failure.Data['CrgPairedGitOperationState'] = $State
      throw $failure
    }
  }
  Close-CrgOperationGitTranscript -State $State
  Close-CrgOperationGitInput -State $State
  if ($null -ne $State.LfsExecutable) { & $State.LfsExecutableCommands.Close -Owner $State.LfsExecutable; $State.LfsExecutable = $null }
  foreach ($pin in $State.CandidateAttributePins) { $pin.Handle.Dispose() }
  $closed = & $State.NativeModule { param($Custody) Close-CrgAttributeNeutralContext -Custody $Custody } $State.Custody
  $State.Closed = $true
  if (-not $closed.Ok) { throw "effective Git exact scratch cleanup failed: $($closed.Reason)" }
}

function Get-CrgOperationGitPrefix {
  param([object]$State)
  if ($null -ne $State.InventoryGitDir) {
    return @('--no-pager', ('--git-dir='+$State.InventoryGitDir), ('--work-tree='+$State.ProjectContext.Root), '-c','core.fsmonitor=false',
      '-c','core.splitIndex=false','-c','gc.auto=0','-c','maintenance.auto=false') + $State.InventorySettings
  }
  if ($null -ne $State.CandidateRepository) {
    $repo = $State.CandidateRepository
    return @('--no-pager', "--git-dir=$($repo.GitDir)", "--work-tree=$($repo.WorkTree)", '-c', ('core.hooksPath=' + $repo.Empty.Path),
      '-c', 'core.fsmonitor=false', '-c', 'core.splitIndex=false', '-c', 'core.sparseCheckout=false', '-c', 'gc.auto=0', '-c', 'maintenance.auto=false',
      '-c', 'core.bigFileThreshold=2147483647')
  }
  $selected = $State.ProjectContext.Domains[$State.Domain]
  # The outgoing-commit enumeration binds GIT_GRAFT_FILE to an owned empty
  # file; Git 2.55 then prints a graft-deprecation hint on stderr even for an
  # empty file, which the merged transcript would carry into every result.
  return @('--no-pager', "--git-dir=$($selected.GitDir)", "--work-tree=$($State.ProjectContext.Root)",
    '-c', 'core.fsmonitor=false', '-c', 'gc.auto=0', '-c', 'maintenance.auto=false', '-c', 'advice.graftFileDeprecated=false')
}

function Invoke-CrgOperationGitChild {
  param([object]$State, [string[]]$Arguments, [int]$Maximum = 65536,
    [ValidateRange(1000, 600000)][int]$TimeoutMilliseconds = 120000, [switch]$LfsPrePush, [switch]$LfsPostCommit, [object]$InputRecord)
  Assert-CrgOperationGitState -State $State
  if ($LfsPrePush -and $LfsPostCommit) { throw 'effective Git cannot select two Git LFS hook routes' }
  if ($null -ne $State.Session) { throw 'effective Git cannot launch over an outstanding child' }
  Close-CrgOperationGitTranscript -State $State
  $errorCode = 0
  $leaf = 'output-' + $State.Observations.Count + '.bin'
  $handle = [CrgAttributeNeutral.NativeV1]::CreateOwnedFileRelative($State.Directory.Handle, $leaf, [ref]$errorCode)
  if ($null -eq $handle -or $handle.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinarySingleLinkFile($handle)) {
    if ($null -ne $handle) { $handle.Dispose() }
    throw "effective Git transcript create-new failed (Win32 error $errorCode)"
  }
  $State.TranscriptRecord = [pscustomobject]@{ Path = (Join-Path $State.Directory.Path $leaf); Handle = $handle; Label = 'effective Git transcript' }
  $State.Custody.ControlFiles.Add($State.TranscriptRecord)
  $added = $false; $handle.DangerousAddRef([ref]$added); $State.TranscriptAddedRef = $added
  $State.BorrowedTranscriptHandle = [Microsoft.Win32.SafeHandles.SafeFileHandle]::new($handle.DangerousGetHandle(), $false)
  $State.Transcript = [IO.FileStream]::new($State.BorrowedTranscriptHandle, [IO.FileAccess]::ReadWrite, 8192, $false)
  $selected = $State.ProjectContext.Domains[$State.Domain]
  $verb = $Arguments[0]
  # Literal path selection is a Git global option, not the command.
  if ([string]::Equals($verb, '--literal-pathspecs', [StringComparison]::Ordinal)) { $verb = $Arguments[1] }
  $prefix = @(Get-CrgOperationGitPrefix -State $State)
  $hooksPath = $null
  $lfsHook = $LfsPrePush -or $LfsPostCommit
  if ($null -eq $State.CandidateRepository -and ([System.Linq.Enumerable]::Contains([string[]]@('add', 'update-index', 'read-tree', 'update-ref'), [string]$verb, [StringComparer]::Ordinal) -or $lfsHook)) {
    $binding = Get-CrgOperationGitCommand -Runtime $State.ProjectContext.Runtime -Module central-guards -Name Get-CrgCentralGuardBinding
    $hooksPath = & $binding -ProjectContext $State.ProjectContext -OperationLock $State.OperationLock -Domain $State.Domain
    $hookPattern = '\A' + [regex]::Escape((Join-Path $State.ProjectContext.Domains.private.GitDir '.crg-hooks-')) + '[0-9a-f]{32}\\' + $State.Domain + '\z'
    if ($hooksPath -isnot [string] -or $hooksPath -cnotmatch $hookPattern) { throw 'effective Git requires the admitted private hook projection for this domain' }
  }
  if ($null -ne $hooksPath) { $prefix += @('-c', ('core.hooksPath=' + $hooksPath)) }
  $launch = @{ ApplicationName = $State.ProjectContext.GitExe; Arguments = ($prefix + $Arguments)
    WorkingDirectory = $State.ProjectContext.Root; EnvironmentEntries = $State.EnvironmentEntries; TranscriptStream = $State.Transcript }
  if ($null -ne $State.CandidateRepository) { $launch.WorkingDirectory = [IO.Path]::GetPathRoot($State.Directory.Path) }
  $batchCommit = $Arguments.Count -eq 2 -and [string]::Equals($Arguments[0], 'cat-file', [StringComparison]::Ordinal) -and [string]::Equals($Arguments[1], '--batch', [StringComparison]::Ordinal)
  $landingIndexInput = $null -eq $State.CandidateRepository -and $Arguments.Count -eq 3 -and
    [string]::Equals($Arguments[0],'update-index',[StringComparison]::Ordinal) -and
    [string]::Equals($Arguments[1],'-z',[StringComparison]::Ordinal) -and [string]::Equals($Arguments[2],'--index-info',[StringComparison]::Ordinal)
  if (($LfsPrePush -or $batchCommit -or $landingIndexInput) -ne ($null -ne $InputRecord)) { throw 'effective Git requires owned input for the selected command' }
  if ($landingIndexInput) {
    # Updating the publication projection must not expire the author's shared
    # backing. Harden every structure this particular child can write.
    $launch.Arguments = $prefix + @('-c','splitIndex.sharedIndexExpire=never','-c','splitIndex.maxPercentChange=100','-c','core.fsync=all') + $Arguments
  }
  if ($null -ne $InputRecord) {
    if ($null -ne $State.InputRecord -or -not $State.Custody.ControlFiles.Contains($InputRecord)) { throw 'effective Git requires an available input owned by this operation' }
    $State.InputRecord = $InputRecord
    $added = $false; $InputRecord.Handle.DangerousAddRef([ref]$added); $State.InputAddedRef = $added
    $State.InputHandle = [Microsoft.Win32.SafeHandles.SafeFileHandle]::new($InputRecord.Handle.DangerousGetHandle(), $false)
    $State.InputStream = [IO.FileStream]::new($State.InputHandle, [IO.FileAccess]::Read, 8192, $false)
    if (-not $State.InputStream.CanRead -or $State.InputStream.SafeFileHandle.IsClosed) { throw 'effective Git input stream lost retained readable custody' }
    $State.InputStream.Position = 0
    $launch.InputStream = $State.InputStream
  }
  $lifetime = $TimeoutMilliseconds
  if ($lfsHook) {
    if ($State.Domain -cne 'public' -or $null -eq $State.LfsExecutable -or
        ($LfsPrePush -and ($null -eq $State.InputStream -or $Arguments.Count -ne 4 -or -not [string]::Equals($Arguments[0], 'pre-push', [StringComparison]::Ordinal) -or -not [string]::Equals($Arguments[1], '--', [StringComparison]::Ordinal))) -or
        ($LfsPostCommit -and ($Arguments.Count -ne 1 -or -not [string]::Equals($Arguments[0], 'post-commit', [StringComparison]::Ordinal)))) { throw 'Git LFS launch requires one exact owned stock hook route' }
    $launch.ApplicationName = $State.LfsExecutable.Record.Path
    $launch.Arguments = $Arguments
    # Git LFS launches Git internally. Supply only the already admitted public
    # association; ambient selectors were rejected by state acquisition.
    $launch.EnvironmentEntries = $State.EnvironmentEntries + @(('GIT_DIR=' + $selected.GitDir), ('GIT_WORK_TREE=' + $State.ProjectContext.Root),
      'GIT_CONFIG_COUNT=1', 'GIT_CONFIG_KEY_0=core.hooksPath', ('GIT_CONFIG_VALUE_0=' + $hooksPath))
    $lifetime = 1800000
    $lfsLabel = if ($LfsPrePush) { 'pre-push' } else { 'post-commit' }
    $lfsPrefix = if ($LfsPrePush) { '[paired-push]' } else { '[paired-publication]' }
    if ($LfsPrePush) { Write-Host '[paired-push] completed-pair history validated; Git LFS pre-push is running...' }
    else { Write-Host '[paired-publication] reviewed public result reached; Git LFS post-commit is running...' }
  }
  try {
    $State.Session = & $State.Commands['Start-CrgPairedReviewProcess'] @launch
  } catch {
    $failure = $_.Exception
    while ($null -ne $failure -and -not $failure.Data.Contains('CrgPairedProcessSession')) { $failure = $failure.InnerException }
    if ($null -ne $failure) { $State.Session = $failure.Data['CrgPairedProcessSession'] }
    throw
  }
  $timer = [Diagnostics.Stopwatch]::StartNew()
  $nextProgress = 15000
  do {
    $observed = @(& $State.Commands['Wait-CrgPairedReviewProcess'] -Session $State.Session -TimeoutMilliseconds 250)
    if ($observed.Count -ne 1) { throw 'effective Git child observation count is invalid' }
    if ($State.Transcript.Length -gt $Maximum) { throw 'effective Git merged output exceeds its acquisition bound' }
    if ($observed[0].Quiescent) { break }
    if ($null -ne $observed[0].Error -and $observed[0].Error -cne 'drain-timeout') { throw 'effective Git child observation failed' }
    if ($timer.ElapsedMilliseconds -ge $lifetime) { throw 'effective Git child exceeded the owned lifetime bound' }
    if ($lfsHook -and $timer.ElapsedMilliseconds -ge $nextProgress) {
      Write-Host ("$lfsPrefix Git LFS $lfsLabel remains active ({0}s); operation custody is retained." -f [int]$timer.Elapsed.TotalSeconds)
      $nextProgress += 15000
    }
  } while ($true)
  $completed = @(& $State.Commands['Complete-CrgPairedReviewProcess'] -Session $State.Session -TimeoutMilliseconds 0)
  if ($completed.Count -ne 1 -or -not $completed[0].ProcessCreated -or -not $completed[0].ExitObserved -or
      -not $completed[0].Quiescent -or -not $completed[0].Closed -or $completed[0].ActiveProcesses -ne 0 -or
      $null -ne $completed[0].Error -or $null -eq $completed[0].ExitCode) { throw 'effective Git lacks a complete owned child exit' }
  $State.Session = $null
  if ($null -ne $InputRecord) { Close-CrgOperationGitInput -State $State }
  Assert-CrgOperationGitState -State $State
  # Whole-job quiescence makes the owned scratch output ready for an in-process read.
  $State.Transcript.Flush(); $State.Transcript.Position = 0
  if ($State.Transcript.Length -gt $Maximum) { throw 'effective Git merged output exceeds its completed bound' }
  $bytes = New-Object byte[] ([int]$State.Transcript.Length)
  $offset = 0
  while ($offset -lt $bytes.Length) {
    $count = $State.Transcript.Read($bytes, $offset, $bytes.Length - $offset)
    if ($count -le 0) { throw 'effective Git transcript was truncated under custody' }
    $offset += $count
  }
  $result = [pscustomobject]@{ Bytes = $bytes; ExitCode = [int]$completed[0].ExitCode; Observation = $completed[0]; ReadyForPublication = $false }
  $State.Observations.Add($result)
  return $result
}

function Get-CrgOperationGitLine {
  param([object]$Result, [switch]$AllowEmpty)
  $text = [Text.UTF8Encoding]::new($false, $true).GetString($Result.Bytes)
  $pattern = if ($AllowEmpty) { '\A[^\x00-\x1f\x7f]*\n\z' } else { '\A[^\x00-\x1f\x7f]+\n\z' }
  if ($Result.ExitCode -ne 0 -or $text -cnotmatch $pattern) { throw 'effective Git returned failure or noncanonical merged output' }
  return $text.Substring(0, $text.Length - 1)
}

function Assert-CrgOperationGitNamespace {
  param([object]$State)
  $selected = $State.ProjectContext.Domains[$State.Domain]
  $maximumLineBytes = 65536
  $arguments = @('rev-parse', '--path-format=absolute', '--git-common-dir', '--git-path', 'objects', '--show-object-format')
  $result = Invoke-CrgOperationGitChild -State $State -Arguments $arguments -Maximum (3 * $maximumLineBytes)
  $encoding = [Text.UTF8Encoding]::new($false, $true)
  $output = $encoding.GetString($result.Bytes)
  if ($result.ExitCode -ne 0 -or $output -cnotmatch '\A(?:[^\x00-\x1f\x7f]+\n){3}\z') { throw 'effective Git returned failure or noncanonical merged output' }
  $lines = $output.Substring(0, $output.Length - 1).Split([char]10)
  foreach ($line in $lines) {
    if ($encoding.GetByteCount($line) + 1 -gt $maximumLineBytes) { throw 'effective Git namespace line exceeds its acquisition bound' }
  }
  if (-not [string]::Equals($lines[0].Replace('/', '\'), $selected.CommonDir, [StringComparison]::Ordinal) -or
      -not [string]::Equals($lines[1].Replace('/', '\'), $selected.ObjectDir, [StringComparison]::Ordinal) -or
      -not [string]::Equals($lines[2], $selected.ObjectFormat, [StringComparison]::Ordinal)) { throw 'effective Git namespace differs from the captured domain' }
  foreach ($leaf in @('alternates', 'http-alternates')) {
    $file = & $State.ProjectContext.Runtime.ReadFile -Path (Join-Path $selected.ObjectDir ('info/' + $leaf)) -Maximum 65536 -AllowAbsent
    if ($null -eq $file -or $file.Present -isnot [bool] -or $file.Present) { throw 'effective Git requires positively absent object alternates' }
  }
}

function Read-CrgOperationGitRef {
  param([object]$State)
  $ref = $State.ProjectContext.Domains[$State.Domain].Ref
  $retention = Get-CrgOperationGitCommand -Runtime $State.ProjectContext.Runtime -Module paired-retention -Name Read-CrgCompletedPairRetention
  $probe = & $retention.Module {
    param($ProjectContext, $Domain, $Ref)
    Get-CrgDirectLooseRefProbe -ProjectContext $ProjectContext -Domain $Domain -Ref $Ref
  } $State.ProjectContext $State.Domain $ref
  if ($null -ne $probe) {
    $direct = Invoke-CrgOperationGitChild -State $State -Arguments $probe.Arguments
    if ($direct.ExitCode -ne 0) { throw 'effective Git direct-ref probe failed' }
    $text = [Text.UTF8Encoding]::new($false, $true).GetString($direct.Bytes)
    if ($text -cmatch ($probe.RowPattern + '\n\z')) {
      $oid = [string]$Matches[1]
      Assert-CrgOperationGitOid -Oid $oid -ObjectFormat $State.ProjectContext.Domains[$State.Domain].ObjectFormat
      return $oid
    }
  }
  $symbolic = Invoke-CrgOperationGitChild -State $State -Arguments @('symbolic-ref', '--quiet', '--no-recurse', $ref)
  if ($symbolic.ExitCode -ne 1 -or $symbolic.Bytes.Length -ne 0) { throw 'effective Git branch is symbolic or indeterminate' }
  $exists = Invoke-CrgOperationGitChild -State $State -Arguments @('show-ref', '--verify', '--quiet', $ref)
  if ($exists.Bytes.Length -ne 0 -or $exists.ExitCode -notin @(0, 1)) { throw 'effective Git branch existence is indeterminate' }
  if ($exists.ExitCode -eq 1) { return 'absent' }
  $line = Get-CrgOperationGitLine -Result (Invoke-CrgOperationGitChild -State $State -Arguments @('for-each-ref', '--count=2', '--format=%(refname) %(objectname) %(symref)', $ref))
  if ($line -cnotmatch ('\A' + [regex]::Escape($ref) + ' ([0-9a-f]+) \z')) { throw 'effective Git branch is not one exact direct reference' }
  $oid = [string]$Matches[1]
  Assert-CrgOperationGitOid -Oid $oid -ObjectFormat $State.ProjectContext.Domains[$State.Domain].ObjectFormat
  return $oid
}

function Read-CrgOperationGitCommit {
  param([object]$State, [string]$Oid)
  $format = $State.ProjectContext.Domains[$State.Domain].ObjectFormat
  Assert-CrgOperationGitOid -Oid $Oid -ObjectFormat $format
  $request = [Text.Encoding]::ASCII.GetBytes($Oid + [char]10)
  $inputRecord = & $State.NativeModule {
    param($State, $Bytes, $Digest)
    New-CrgOwnedBinaryFile -Custody $State.Custody -Parent $State.Directory -Leaf ('commit-' + $State.Observations.Count + '.stdin') -Bytes $Bytes -ExpectedSha256 $Digest -CachedFlush
  } $State $request (Get-CrgOperationGitDigest -Bytes $request)
  $maximum = 2097152
  $prefix = $Oid + ' commit '
  $maxHeader = $prefix.Length + $maximum.ToString([Globalization.CultureInfo]::InvariantCulture).Length
  $frame = Invoke-CrgOperationGitChild -State $State -Arguments @('cat-file', '--batch') -InputRecord $inputRecord -Maximum ($maxHeader + 1 + $maximum + 1)
  $end = [Array]::IndexOf($frame.Bytes, [byte]10, 0, [Math]::Min($frame.Bytes.Length, $maxHeader + 1))
  $length = $frame.Bytes.Length - $end - 2
  if ($frame.ExitCode -ne 0 -or $end -lt 0 -or $length -lt 0 -or $length -gt $maximum -or $frame.Bytes[-1] -ne 10 -or
      -not [string]::Equals([Text.Encoding]::ASCII.GetString($frame.Bytes, 0, $end), $prefix + $length.ToString([Globalization.CultureInfo]::InvariantCulture), [StringComparison]::Ordinal)) { throw 'effective Git requires one complete batch record for the exact commit' }
  # Preserve the merged transcript in the observation and expose only object bytes to the commit parser.
  $result = $frame.PSObject.Copy()
  $result.Bytes = New-Object byte[] $length
  [Array]::Copy($frame.Bytes, $end + 1, $result.Bytes, 0, $length)
  if ((Get-CrgOperationGitDigest -Bytes $result.Bytes -ObjectFormat $format) -cne $Oid) { throw 'effective Git raw commit differs from its object identity' }
  $separator = -1
  for ($i = 0; $i -lt $result.Bytes.Length - 1; $i++) { if ($result.Bytes[$i] -eq 10 -and $result.Bytes[$i + 1] -eq 10) { $separator = $i; break } }
  if ($separator -lt 0) { throw 'effective Git commit lacks its raw message boundary' }
  $lines = [Text.Encoding]::GetEncoding(28591).GetString($result.Bytes, 0, $separator) -split "`n", 0
  if ($lines[0] -cnotmatch '\Atree ([0-9a-f]+)\z') { throw 'effective Git commit lacks its leading tree' }
  $tree = [string]$Matches[1]; Assert-CrgOperationGitOid -Oid $tree -ObjectFormat $format
  $parents = New-Object 'System.Collections.Generic.List[string]'
  foreach ($line in $lines | Select-Object -Skip 1) {
    if ($line.StartsWith('tree ', [StringComparison]::Ordinal)) { throw 'effective Git commit repeats its tree' }
    if ($line.StartsWith('parent ', [StringComparison]::Ordinal)) {
      $parent = $line.Substring(7); Assert-CrgOperationGitOid -Oid $parent -ObjectFormat $format; $parents.Add($parent)
    }
  }
  $message = New-Object byte[] ($result.Bytes.Length - $separator - 2)
  [Array]::Copy($result.Bytes, $separator + 2, $message, 0, $message.Length)
  return [pscustomobject]@{ TreeOid = $tree; Parents = $parents.ToArray(); MessageBytes = $message; Raw = $result
    AuthorRecords = @($lines | Where-Object { $_.StartsWith('author ', [StringComparison]::Ordinal) })
    CommitterRecords = @($lines | Where-Object { $_.StartsWith('committer ', [StringComparison]::Ordinal) }) }
}

function Read-CrgOperationGitIdentity {
  param([object]$State, [string]$Kind)
  if ($State.Domain -ceq 'private') {
    # Both result commits represent one public project operation. Resolve the
    # project identity from that project's effective Git configuration rather
    # than requiring or inventing identity configuration in private storage.
    $publicState = Open-CrgOperationGitState -ProjectContext $State.ProjectContext -OperationLock $State.OperationLock -Domain public -IndexPath $null
    try {
      Assert-CrgOperationGitNamespace -State $publicState
      return Read-CrgOperationGitIdentity -State $publicState -Kind $Kind
    } catch {
      $_.Exception.Data['CrgPairedGitIdentityObservations'] = $publicState.Observations.ToArray()
      throw
    } finally { Close-CrgOperationGitState -State $publicState }
  }
  $variable = if ([string]::Equals($Kind, 'Author', [StringComparison]::Ordinal)) { 'GIT_AUTHOR_IDENT' } elseif ([string]::Equals($Kind, 'Committer', [StringComparison]::Ordinal)) { 'GIT_COMMITTER_IDENT' } else { throw 'effective Git identity kind is invalid' }
  $result = Invoke-CrgOperationGitChild -State $State -Arguments @('var', $variable)
  $line = Get-CrgOperationGitLine -Result $result
  if ($line -cnotmatch '\A([^<>\r\n]+) <([^<>\r\n]+)> ([0-9]+) ([+-][0-9]{4})\z') { throw 'effective Git identity output is not canonical' }
  return [pscustomobject]@{ Name = $Matches[1]; Email = $Matches[2]; Date = '@' + $Matches[3] + ' ' + $Matches[4]; Text = $line; Raw = $result }
}

function Invoke-CrgOperationGitCapability {
  param([object]$ProjectContext, [object]$OperationLock, [string]$Domain, [string]$IndexPath,
    [string]$Capability, [string]$Kind, [string]$TreeOid, [string]$ParentOid, [byte[]]$MessageBytes,
    [string]$ExpectedOldOid, [string]$NewOid)
  if (-not [System.Linq.Enumerable]::Contains([string[]]@('HooksPath', 'Identity', 'ResultCommit', 'ExpectedRef'), [string]$Capability, [StringComparer]::Ordinal)) { throw 'effective Git capability is unsupported' }
  $state = Open-CrgOperationGitState -ProjectContext $ProjectContext -OperationLock $OperationLock -Domain $Domain -IndexPath $IndexPath
  try {
    Assert-CrgOperationGitNamespace -State $state
    $selected = $ProjectContext.Domains[$Domain]
    $value = $null; $result = $null
    switch -CaseSensitive ($Capability) {
      'HooksPath' {
        $result = Invoke-CrgOperationGitChild -State $state -Arguments @('config', '--get', 'core.hooksPath')
        if ($result.ExitCode -eq 1 -and $result.Bytes.Length -eq 0) { $value = [pscustomobject]@{ State = 'unset'; Value = $null } }
        elseif ($result.ExitCode -eq 0) { $value = [pscustomobject]@{ State = 'set'; Value = (Get-CrgOperationGitLine -Result $result -AllowEmpty) } }
        else { throw 'effective Git hooksPath lookup is indeterminate' }
      }
      'Identity' { $identity = Read-CrgOperationGitIdentity -State $state -Kind $Kind; $result = $identity.Raw; $value = $identity.Text }
      'ResultCommit' {
        Assert-CrgOperationGitOid -Oid $TreeOid -ObjectFormat $selected.ObjectFormat
        if (-not [string]::Equals($ParentOid, $selected.Parent, [StringComparison]::Ordinal) -or
            ([string]::Equals($ParentOid, 'absent', [StringComparison]::Ordinal) -and -not [string]::Equals($Domain, 'private', [StringComparison]::Ordinal))) { throw 'effective Git result parent differs from the captured domain' }
        $validateMessage = Get-CrgOperationGitCommand -Runtime $ProjectContext.Runtime -Module paired-preparation -Name Assert-CrgPairedMessageBytes
        & $validateMessage -Bytes $MessageBytes
        if ((Read-CrgOperationGitRef -State $state) -cne $ParentOid) { throw 'effective Git result branch changed from the captured parent' }
        if ($ParentOid -cne 'absent') { $null = Read-CrgOperationGitCommit -State $state -Oid $ParentOid }
        if (-not [string]::Equals((Get-CrgOperationGitLine -Result (Invoke-CrgOperationGitChild -State $state -Arguments @('cat-file', '-t', $TreeOid))), 'tree', [StringComparison]::Ordinal)) { throw 'effective Git candidate is not an actual tree object' }
        $messageCopy = [byte[]]$MessageBytes.Clone(); $digest = Get-CrgOperationGitDigest -Bytes $messageCopy
        $message = & $state.NativeModule {
          param($State, $Bytes, $Digest)
          New-CrgOwnedBinaryFile -Custody $State.Custody -Parent $State.Directory -Leaf 'message.bin' -Bytes $Bytes -ExpectedSha256 $Digest
        } $state $messageCopy $digest
        $author = Read-CrgOperationGitIdentity -State $state -Kind Author
        $committer = Read-CrgOperationGitIdentity -State $state -Kind Committer
        # Freeze the actual effective identities, including dates, for this result
        # child. Keep ordinary config sources available for every other Git need.
        $environment = New-Object 'System.Collections.Generic.List[string]'
        foreach ($entry in $state.EnvironmentEntries) { if ($entry -inotmatch '\AGIT_(?:AUTHOR|COMMITTER)_(?:NAME|EMAIL|DATE)=') { $environment.Add($entry) } }
        foreach ($pair in @(@('AUTHOR', $author), @('COMMITTER', $committer))) {
          $environment.Add('GIT_' + $pair[0] + '_NAME=' + $pair[1].Name)
          $environment.Add('GIT_' + $pair[0] + '_EMAIL=' + $pair[1].Email)
          $environment.Add('GIT_' + $pair[0] + '_DATE=' + $pair[1].Date)
        }
        $state.EnvironmentEntries = $environment.ToArray()
        $arguments = @('commit-tree', $TreeOid)
        if ($ParentOid -cne 'absent') { $arguments += @('-p', $ParentOid) }
        $arguments += @('-F', $message.Path)
        $result = Invoke-CrgOperationGitChild -State $state -Arguments $arguments
        $oid = Get-CrgOperationGitLine -Result $result; Assert-CrgOperationGitOid -Oid $oid -ObjectFormat $selected.ObjectFormat
        $commit = Read-CrgOperationGitCommit -State $state -Oid $oid
        $parents = if ($ParentOid -ceq 'absent') { 0 } else { 1 }
        if ($commit.TreeOid -cne $TreeOid -or $commit.Parents.Count -ne $parents -or
            ($parents -eq 1 -and $commit.Parents[0] -cne $ParentOid) -or
            (Get-CrgOperationGitDigest -Bytes $commit.MessageBytes) -cne $digest) { throw 'effective Git result differs from the exact tree, ancestry or agreed message bytes' }
        # Header extraction preserves historical non-UTF8 bytes through Latin-1;
        # newly resolved identities must exactly match the UTF-8 result headers.
        $latin = [Text.Encoding]::GetEncoding(28591); $utf8 = [Text.UTF8Encoding]::new($false, $true)
        if ($commit.AuthorRecords.Count -ne 1 -or $commit.CommitterRecords.Count -ne 1 -or
            (Get-CrgOperationGitDigest -Bytes ($latin.GetBytes($commit.AuthorRecords[0]))) -cne (Get-CrgOperationGitDigest -Bytes ($utf8.GetBytes('author ' + $author.Text))) -or
            (Get-CrgOperationGitDigest -Bytes ($latin.GetBytes($commit.CommitterRecords[0]))) -cne (Get-CrgOperationGitDigest -Bytes ($utf8.GetBytes('committer ' + $committer.Text)))) { throw 'effective Git result differs from the captured ordinary author or committer identity' }
        if ((Read-CrgOperationGitRef -State $state) -cne $ParentOid) { throw 'effective Git result creation observed a changed branch' }
        $value = [pscustomobject]@{ Oid = $oid; TreeOid = $TreeOid; ParentOid = $ParentOid; MessageSha256 = $digest; Author = $author.Text; Committer = $committer.Text }
      }
      'ExpectedRef' {
        Assert-CrgOperationGitOid -Oid $NewOid -ObjectFormat $selected.ObjectFormat
        if (-not [string]::Equals($ExpectedOldOid, $selected.Parent, [StringComparison]::Ordinal) -or
            ([string]::Equals($ExpectedOldOid, 'absent', [StringComparison]::Ordinal) -and -not [string]::Equals($Domain, 'private', [StringComparison]::Ordinal))) { throw 'effective Git expected-old differs from the captured domain parent' }
        $commit = Read-CrgOperationGitCommit -State $state -Oid $NewOid
        $parents = if ($ExpectedOldOid -ceq 'absent') { 0 } else { 1 }
        if ($commit.Parents.Count -ne $parents -or ($parents -eq 1 -and $commit.Parents[0] -cne $ExpectedOldOid)) { throw 'effective Git replacement is not the captured parent successor' }
        if ((Read-CrgOperationGitRef -State $state) -cne $ExpectedOldOid) { throw 'effective Git reference differs from expected-old before mutation' }
        $old = if ($ExpectedOldOid -ceq 'absent') { '0' * $NewOid.Length } else { $ExpectedOldOid }
        $result = Invoke-CrgOperationGitChild -State $state -Arguments @('update-ref', '--no-deref', $selected.Ref, $NewOid, $old)
        # A successful hook may still print diagnostics. Merged nonempty output
        # is never promoted to a canonical successful command response.
        if ($result.ExitCode -ne 0 -or $result.Bytes.Length -ne 0) { throw 'effective Git reference update failed or returned noncanonical merged output; inspect actual refs' }
        if ((Read-CrgOperationGitRef -State $state) -cne $NewOid) { throw 'effective Git expected-old update failed exact direct-ref reread' }
        $value = [pscustomobject]@{ Ref = $selected.Ref; OldOid = $ExpectedOldOid; NewOid = $NewOid }
      }
    }
    Assert-CrgOperationGitState -State $state
    return [pscustomobject]@{ Capability = $Capability; Domain = $Domain; Bytes = $result.Bytes; ExitCode = $result.ExitCode
      Observation = $result.Observation; Checks = $state.Observations.ToArray(); Value = $value; ReadyForPublication = $false }
  } catch {
    $_.Exception.Data['CrgPairedGitObservations'] = $state.Observations.ToArray()
    throw
  } finally { Close-CrgOperationGitState -State $state }
}

function Get-CrgPairedGitHooksPath {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:public|private)\z', Options = 'None')][string]$Domain, [string]$IndexPath)
  Invoke-CrgOperationGitCapability @PSBoundParameters -Capability HooksPath
}

function Get-CrgPairedGitIdentity {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:public|private)\z', Options = 'None')][string]$Domain,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:Author|Committer)\z', Options = 'None')][string]$Kind, [string]$IndexPath)
  Invoke-CrgOperationGitCapability @PSBoundParameters -Capability Identity
}

function New-CrgPairedGitResultCommit {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:public|private)\z', Options = 'None')][string]$Domain,
    [Parameter(Mandatory = $true)][string]$TreeOid, [Parameter(Mandatory = $true)][string]$ParentOid,
    [Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$MessageBytes, [string]$IndexPath)
  Invoke-CrgOperationGitCapability @PSBoundParameters -Capability ResultCommit
}

function Set-CrgPairedGitExpectedRef {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:public|private)\z', Options = 'None')][string]$Domain,
    [Parameter(Mandatory = $true)][string]$ExpectedOldOid, [Parameter(Mandatory = $true)][string]$NewOid, [string]$IndexPath)
  Invoke-CrgOperationGitCapability @PSBoundParameters -Capability ExpectedRef
}

Export-ModuleMember -Function Get-CrgPairedGitHooksPath, Get-CrgPairedGitIdentity, New-CrgPairedGitResultCommit, Set-CrgPairedGitExpectedRef

function Assert-CrgOperationGitLiteralPaths {
  param([object]$Runtime, [AllowNull()][string[]]$Paths)
  if ($null -eq $Paths -or $Paths.Count -gt 100000) { throw 'staging requires an explicit bounded literal path array' }
  $parser = Get-CrgOperationGitCommand -Runtime $Runtime -Module private-governance -Name Read-CrgAttachmentBytes
  & $parser.Module {
    param([string[]]$Paths)
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in $Paths) {
      Assert-CrgGovernancePath -Path $path
      if (-not $seen.Add($path)) { throw 'staging paths contain duplicate or case-aliased names' }
    }
  } -Paths $Paths
}

function Read-CrgOperationGitInventory {
  param([object]$State, [object]$Result, [string]$Kind, [switch]$IncludeVisibility)
  if ($Result.ExitCode -ne 0 -or ($Result.Bytes.Length -gt 0 -and $Result.Bytes[$Result.Bytes.Length - 1] -ne 0)) { throw 'staging inventory failed or lacks its final NUL' }
  $text = [Text.UTF8Encoding]::new($false, $true).GetString($Result.Bytes)
  $entries = [Collections.Generic.List[object]]::new(); $leaves = [Collections.Generic.List[string]]::new()
  $records = if ($text.Length -eq 0) { @() } else { @($text.Substring(0, $text.Length - 1).Split([char]0)) }
  if ($records.Count -gt $script:CrgGitInventoryMaximumRecords) { throw 'staging inventory exceeds the record limit' }
  if ($IncludeVisibility -and $Result.Bytes.Length - ($script:CrgGitInventoryTagBytes * $records.Count) -gt $script:CrgGitInventoryMaximumBytes) { throw 'combined staging inventory exceeds the acquisition bound' }
  $width = if ([string]::Equals($State.ProjectContext.Domains[$State.Domain].ObjectFormat, 'sha1', [StringComparison]::Ordinal)) { 40 } else { 64 }
  foreach ($record in $records) {
    if ([string]::Equals($Kind, 'Tracked', [StringComparison]::Ordinal)) {
      $flag = 'H'
      if ($IncludeVisibility) {
        if ($record -cnotmatch '\A([HShs]) ') { throw 'staging index visibility is unmerged or unsupported' }
        $flag = [string]$Matches[1]
        $record = $record.Substring($script:CrgGitInventoryTagBytes)
      }
      if ($record -cnotmatch ('\A(100644|100755|120000|160000) ([0-9a-f]{' + $width + '}) 0\t(.+)\z')) { throw 'staging refuses unmerged or malformed index entries' }
      $entries.Add([pscustomobject]@{ Path = [string]$Matches[3]; Mode = [string]$Matches[1]; Oid = [string]$Matches[2]; SkipWorktree = $flag -cin @('S', 's'); AssumeUnchanged = $flag -cin @('h', 's') })
      $leaves.Add([string]$Matches[3])
    } elseif ($record.EndsWith('/', [StringComparison]::Ordinal)) {
      # Without --directory, ls-files --others returns a folder as one
      # slash-terminated record, in place of its files, when Git recognises
      # the folder as a separate checkout through its own .git entry: a nested
      # repository or a linked work folder. The name is never staged, so the
      # leaf rules do not apply; applying them let a folder name stop every
      # Stage of a project (found 2026-11-28). The record must still be
      # canonical, and the rule is the set Windows itself reserves in a name:
      # < > : " | ? * \ and the characters below U+0020. Any other name can be
      # a real folder and must not stop Stage; U+007F is one (a stricter
      # pattern was withdrawn in review, 2026-11-29). The transcript merges Git's
      # diagnostics, each of which carries a colon and a line feed, so none
      # can pass as a folder record. What a folder record means for private
      # paths is decided by Read-CrgPairedOperationUntrackedListings in
      # paired-operation.psm1.
      $folder = $record.Substring(0, $record.Length - 1)
      if ($folder -cnotmatch '\A[^<>:"|?*\\\x00-\x1f]+\z') { throw 'staging inventory holds a malformed folder record' }
      foreach ($part in $folder.Split([char]'/')) {
        if ($part.Length -eq 0 -or [string]::Equals($part, '.', [StringComparison]::Ordinal) -or [string]::Equals($part, '..', [StringComparison]::Ordinal)) { throw 'staging inventory holds a malformed folder record' }
      }
      $entries.Add([pscustomobject]@{ Path = $folder; FolderRecord = $true })
    } else { $entries.Add([pscustomobject]@{ Path = $record; FolderRecord = $false }); $leaves.Add($record) }
  }
  Assert-CrgOperationGitLiteralPaths -Runtime $State.ProjectContext.Runtime -Paths $leaves.ToArray()
  return ,$entries.ToArray()
}

function Read-CrgOperationGitPublicInventory {
  param([object]$State, [object]$Result)
  # Each listing keeps the original record and byte limits. Git prefixes
  # untracked names (including opaque folders) with "? "; tracked records
  # already carry the visibility tag needed by the staged-entry parser.
  if ($result.ExitCode -ne 0) { throw 'staging cannot acquire public inventory' }
  $bytes = $result.Bytes
  $tracked = [IO.MemoryStream]::new(); $untracked = [IO.MemoryStream]::new()
  $trackedCount = 0; $untrackedCount = 0
  try {
    for ($start = 0; $start -lt $bytes.Length; $start = $end + 1) {
      $end = [Array]::IndexOf($bytes, [byte]0, $start)
      $payloadStart = $start + $script:CrgGitInventoryTagBytes
      if ($end -le $payloadStart -or $bytes[$payloadStart - 1] -ne 32) { throw 'staging public inventory has a malformed tagged record' }
      if ($bytes[$start] -eq 63) {
        $length = $end - $payloadStart + 1
        $untrackedCount++
        if ($untrackedCount -gt $script:CrgGitInventoryMaximumRecords -or $untracked.Length + $length -gt $script:CrgGitInventoryMaximumBytes) { throw 'untracked staging inventory exceeds the acquisition bound' }
        $untracked.Write($bytes, $payloadStart, $length)
      } else {
        $length = $end - $start + 1
        $trackedCount++
        if ($trackedCount -gt $script:CrgGitInventoryMaximumRecords -or
            $tracked.Length + $length - $script:CrgGitInventoryTagBytes * $trackedCount -gt $script:CrgGitInventoryMaximumBytes) { throw 'tracked staging inventory exceeds the acquisition bound' }
        $tracked.Write($bytes, $start, $length)
      }
    }
    $value = @{}
    foreach ($kind in @('Tracked', 'Untracked')) {
      $isTracked = [string]::Equals($kind, 'Tracked', [StringComparison]::Ordinal)
      $stream = if ($isTracked) { $tracked } else { $untracked }
      $entries = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
      Add-CrgOperationGitInventory -State $State -Result @{ ExitCode = 0; Bytes = $stream.ToArray() } -Kind $kind -IncludeVisibility:$isTracked -Entries $entries
      $value[$kind] = @($entries.get_Values() | ForEach-Object { $_ })
    }
    return $value
  } finally { $tracked.Dispose(); $untracked.Dispose() }
}

function Get-CrgPairedGitStageInventory {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:public|private)\z', Options = 'None')][string]$Domain,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:Tracked|Untracked|Ignored|PublicInventory)\z', Options = 'None')][string]$Kind,
    [AllowEmptyCollection()][string[]]$Paths = @())
  Assert-CrgOperationGitInventoryRequest $ProjectContext $Domain $Kind $Paths
  $state = Open-CrgOperationGitState -ProjectContext $ProjectContext -OperationLock $OperationLock -Domain $Domain -IndexPath $ProjectContext.Domains[$Domain].IndexPath
  try {
    Assert-CrgOperationGitNamespace -State $state
    return Read-CrgOperationGitStageInventory -State $state -Kind $Kind -Paths $Paths
  } catch { $_.Exception.Data['CrgPairedGitObservations'] = $state.Observations.ToArray(); throw }
  finally { Close-CrgOperationGitState -State $state }
}

function Assert-CrgOperationGitInventoryRequest {
  param($ProjectContext,[string]$Domain,[string]$Kind,[AllowEmptyCollection()][string[]]$Paths)
  Assert-CrgOperationGitLiteralPaths -Runtime $ProjectContext.Runtime -Paths $Paths
  if ([string]::Equals($Kind, 'Ignored', [StringComparison]::Ordinal) -and $Paths.Count -eq 0) { throw 'ignored private inventory requires explicit private selectors' }
  $combinedPublic = [string]::Equals($Kind, 'PublicInventory', [StringComparison]::Ordinal)
  if ($combinedPublic -and (-not [string]::Equals($Domain, 'public', [StringComparison]::Ordinal) -or $Paths.Count -ne 0)) { throw 'combined staging inventory requires the whole public worktree' }
}

function Read-CrgOperationGitStageInventory {
  param($State,[string]$Kind,[AllowEmptyCollection()][string[]]$Paths)
  $Domain=$State.Domain
  if ([string]::Equals($Kind,'PublicInventory',[StringComparison]::Ordinal)) {
    # Allow the tagged byte budget and acquisition time of both listings.
    $maximum = 2 * ($script:CrgGitInventoryMaximumBytes + $script:CrgGitInventoryTagBytes * $script:CrgGitInventoryMaximumRecords)
    $result = Invoke-CrgOperationGitChild -State $state -Arguments @('--literal-pathspecs', 'ls-files', '-v', '--stage', '--others', '--exclude-standard', '-z', '--') -Maximum $maximum -TimeoutMilliseconds 240000
    $value = Read-CrgOperationGitPublicInventory -State $state -Result $result
    return [pscustomobject]@{ Domain = $Domain; Kind = $Kind; Value = $value; Checks = $state.Observations.ToArray(); ReadyForPublication = $false }
  }
  $entries = Read-CrgOperationGitLiteralInventory -State $state -Kind $Kind -Paths $Paths
  # A scoped inventory still checks whole-index visibility, including entries
  # outside its pathspecs.
  if ([string]::Equals($Kind, 'Tracked', [StringComparison]::Ordinal) -and $Paths.Count -gt 0) {
    $flags = Invoke-CrgOperationGitChild -State $state -Arguments @('--literal-pathspecs', 'ls-files', '-v', '-z') -Maximum $script:CrgGitInventoryMaximumBytes -TimeoutMilliseconds 120000
    if ($flags.ExitCode -ne 0 -or ($flags.Bytes.Length -gt 0 -and $flags.Bytes[$flags.Bytes.Length - 1] -ne 0)) { throw 'staging cannot acquire index visibility flags' }
    $flagsText = [Text.UTF8Encoding]::new($false, $true).GetString($flags.Bytes)
    $flagged = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if ($flagsText.Length -gt 0) {
      foreach ($record in $flagsText.Substring(0, $flagsText.Length - 1).Split([char]0)) {
        if ($record -cnotmatch '\A([HShs]) (.+)\z') { throw 'staging index visibility is unmerged or unsupported' }
        $flag = [string]$Matches[1]; $path = [string]$Matches[2]
        if ($entries.ContainsKey($path)) {
          if (-not $flagged.Add($path)) { throw 'staging index visibility repeats a tracked path' }
          $entries[$path].SkipWorktree = $flag -cin @('S', 's'); $entries[$path].AssumeUnchanged = $flag -cin @('h', 's')
        }
      }
    }
    if ($flagged.Count -ne $entries.get_Count()) { throw 'tracked index inventory changed before visibility acquisition' }
  }
  return [pscustomobject]@{ Domain = $Domain; Kind = $Kind; Value = @($entries.get_Values() | ForEach-Object { $_ }); Checks = $state.Observations.ToArray(); ReadyForPublication = $false }
}

function Get-CrgOperationGitCommandBound {
  param([object]$State, [string[]]$Arguments, [switch]$IndexWrite)
  $prefix = @($State.ProjectContext.GitExe) + @(Get-CrgOperationGitPrefix -State $State)
  if ($IndexWrite) {
    # The write child admits only a hook projection of this exact name shape.
    $hookPathShape = (Join-Path $State.ProjectContext.Domains.private.GitDir '.crg-hooks-') + ('0' * 32) + '\' + $State.Domain
    $prefix += @('-c', "core.hooksPath=$hookPathShape")
  }
  # Windows quoting at most doubles each UTF-16 argument, plus two quotes and a space.
  $bound = 0
  foreach ($argument in $prefix + $Arguments) { $bound += 2 * $argument.Length + 3 }
  return $bound
}

function Remove-CrgOperationGitIndexPaths {
  param([object]$State, [string[]]$Paths)
  $command = @('--literal-pathspecs', 'update-index', '--force-remove', '--')
  $commandBound = Get-CrgOperationGitCommandBound -State $State -Arguments $command -IndexWrite
  $start = 0
  while ($start -lt $Paths.Count) {
    $end = $start
    $bound = $commandBound
    do {
      $bound += 2 * $Paths[$end].Length + 3
      # The native launcher remains authoritative if a singleton's bound exceeds the limit.
      if ($end -gt $start -and $bound -ge 32767) { break }
      $end++
    } while ($end -lt $Paths.Count -and ($end - $start) * 10000 -lt 600000)
    $result = Invoke-CrgOperationGitChild -State $State -Arguments ($command + $Paths[$start..($end - 1)]) -TimeoutMilliseconds ([Math]::Max(120000, ($end - $start) * 10000))
    if ($result.ExitCode -ne 0 -or $result.Bytes.Length -ne 0) { throw 'index removal failed; inspect both actual indexes before continuing' }
    $start = $end
  }
}

function Remove-CrgPairedGitIndexPaths {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:public|private)\z', Options = 'None')][string]$Domain,
    [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Paths)
  Assert-CrgOperationGitLiteralPaths -Runtime $ProjectContext.Runtime -Paths $Paths
  if ($Paths.Count -eq 0) { return }
  $state = Open-CrgOperationGitState -ProjectContext $ProjectContext -OperationLock $OperationLock -Domain $Domain -IndexPath $ProjectContext.Domains[$Domain].IndexPath
  try {
    Assert-CrgOperationGitNamespace -State $state
    Remove-CrgOperationGitIndexPaths -State $state -Paths $Paths
    return [pscustomobject]@{ Domain = $Domain; RemovedPaths = [string[]]$Paths.Clone(); Checks = $state.Observations.ToArray(); ReadyForPublication = $false }
  } catch { $_.Exception.Data['CrgPairedGitObservations'] = $state.Observations.ToArray(); throw }
  finally { Close-CrgOperationGitState -State $state }
}

function Set-CrgPairedGitPrivateIndex {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Entries)
  if ($null -eq $Entries -or $Entries.Count -gt 100000) { throw 'private staging requires a bounded entry array' }
  Assert-CrgOperationGitLiteralPaths -Runtime $ProjectContext.Runtime -Paths @($Entries | ForEach-Object { $_.Path })
  $captured = [Collections.Generic.List[object]]::new()
  foreach ($entry in $Entries) {
    if (-not [System.Linq.Enumerable]::Contains([string[]]@('0', '100644', '100755'), [string]$entry.Mode, [StringComparer]::Ordinal) -or
        ($entry.Mode -ceq '0' -and $null -ne $entry.Bytes) -or
        ($entry.Mode -cne '0' -and ($entry.Bytes -isnot [byte[]] -or $entry.Bytes.Length -gt 16777216))) { throw 'private staging requires explicit removal or bounded ordinary raw file bytes' }
    $bytes = if ($entry.Mode -ceq '0') { $null } else { ,([byte[]]$entry.Bytes.Clone()) }
    $captured.Add([pscustomobject]@{ Path = [string]$entry.Path; Mode = [string]$entry.Mode; Bytes = $bytes })
  }
  if ($captured.Count -eq 0) { return }
  $state = Open-CrgOperationGitState -ProjectContext $ProjectContext -OperationLock $OperationLock -Domain private -IndexPath $ProjectContext.Domains.private.IndexPath
  try {
    Assert-CrgOperationGitNamespace -State $state
    $hashCommand = @('hash-object', '-w', '--no-filters', '--')
    $cacheInfoCommand = @('update-index', '--add')
    $batch = [Collections.Generic.List[object]]::new()
    $removals = [Collections.Generic.List[string]]::new()
    $entryTimeout = 10000
    $maxBatchEntries = [int](600000 / $entryTimeout)
    $format = $ProjectContext.Domains.private.ObjectFormat
    $oidWidth = if ([string]::Equals($format, 'sha1', [StringComparison]::Ordinal)) { 40 } else { 64 }

    $hashCommandBound = Get-CrgOperationGitCommandBound -State $state -Arguments $hashCommand
    $cacheInfoCommandBound = Get-CrgOperationGitCommandBound -State $state -Arguments $cacheInfoCommand -IndexWrite
    $flushBatch = {
      if ($batch.Count -eq 0) { return }
      $paths = [Collections.Generic.List[string]]::new()
      $cacheInfo = [Collections.Generic.List[string]]::new()
      $expectedOutput = [Text.StringBuilder]::new()
      foreach ($blob in $batch) {
        $paths.Add($blob.BlobPath)
        $null = $expectedOutput.Append($blob.Oid).Append("`n")
        # Repeated cacheinfo callbacks retain the per-leaf conflict checks in
        # one index transaction. Stdin index-info would enable replacement.
        $cacheInfo.AddRange([string[]]@('--cacheinfo', $blob.Mode, $blob.Oid, $blob.Path))
      }
      $timeout = [Math]::Max(120000, $batch.Count * $entryTimeout)
      $result = Invoke-CrgOperationGitChild -State $state -Arguments ($hashCommand + $paths.ToArray()) -Maximum ($expectedOutput.Length + 65536) -TimeoutMilliseconds $timeout
      if ($result.ExitCode -ne 0) { throw "private raw blob batch Git hash-object failed (exit code $($result.ExitCode))" }
      $output = [Text.UTF8Encoding]::new($false, $true).GetString($result.Bytes)
      if (-not [string]::Equals($output, $expectedOutput.ToString(), [StringComparison]::Ordinal)) {
        throw 'private raw blob batch differs from captured working bytes'
      }
      $result = Invoke-CrgOperationGitChild -State $state -Arguments ($cacheInfoCommand + $cacheInfo.ToArray()) -TimeoutMilliseconds $timeout
      if ($result.ExitCode -ne 0 -or $result.Bytes.Length -ne 0) { throw 'private index update failed; inspect both actual indexes before continuing' }
      $batch.Clear()
    }

    $hashArgumentBound = 0
    $cacheInfoArgumentBound = 0
    $position = 0
    foreach ($entry in $captured) {
      if ($entry.Mode -ceq '0') {
        & $flushBatch
        $hashArgumentBound = 0
        $cacheInfoArgumentBound = 0
        $removals.Add($entry.Path)
      } else {
        if ($removals.Count -gt 0) {
          Remove-CrgOperationGitIndexPaths -State $state -Paths $removals.ToArray()
          $removals.Clear()
        }
        $leaf = 'blob-' + $position + '.bin'
        $predictedPath = Join-Path $state.Directory.Path $leaf
        $hashEntryBound = 2 * $predictedPath.Length + 3
        $cacheInfoEntryBound = 2 * ('--cacheinfo'.Length + $entry.Mode.Length + $oidWidth + $entry.Path.Length) + 12
        if ($batch.Count -gt 0 -and ($batch.Count -ge $maxBatchEntries -or
            $hashCommandBound + $hashArgumentBound + $hashEntryBound -ge 32767 -or
            $cacheInfoCommandBound + $cacheInfoArgumentBound + $cacheInfoEntryBound -ge 32767)) {
          & $flushBatch
          $hashArgumentBound = 0
          $cacheInfoArgumentBound = 0
        }
        $digest = Get-CrgOperationGitDigest -Bytes $entry.Bytes
        $owned = & $state.NativeModule {
          param($State, $Bytes, $Digest, $Leaf)
          New-CrgOwnedBinaryFile -Custody $State.Custody -Parent $State.Directory -Leaf $Leaf -Bytes $Bytes -ExpectedSha256 $Digest
        } $state $entry.Bytes $digest $leaf
        if (-not [string]::Equals($predictedPath, $owned.Path, [StringComparison]::Ordinal)) {
          throw 'private raw blob path differs from the path used to bound the Git command'
        }
        $expected = Get-CrgOperationGitDigest -Bytes $entry.Bytes -ObjectFormat $format -ObjectKind blob
        $batch.Add([pscustomobject]@{ BlobPath = $owned.Path; Mode = $entry.Mode; Oid = $expected; Path = $entry.Path })
        $hashArgumentBound += $hashEntryBound
        $cacheInfoArgumentBound += $cacheInfoEntryBound
      }
      $position++
    }
    & $flushBatch
    if ($removals.Count -gt 0) { Remove-CrgOperationGitIndexPaths -State $state -Paths $removals.ToArray() }
    return [pscustomobject]@{ Domain = 'private'; UpdatedPaths = @($captured | ForEach-Object { $_.Path }); Checks = $state.Observations.ToArray(); ReadyForPublication = $false }
  } catch { $_.Exception.Data['CrgPairedGitObservations'] = $state.Observations.ToArray(); throw }
  finally { Close-CrgOperationGitState -State $state }
}

# Single-kind inventories can span several literal argument batches, so the
# acquisition byte bound covers all batches together.
# The batch list stays local because PowerShell unrolls returned
# arrays, losing an empty batch or splitting a single batch into separate paths.
# The result is keyed by path. PowerShell resolves a member name on a
# dictionary to a key of that name before the property, so a path named
# Values, Keys or Count shadows the property: read those through get_Values(),
# get_Keys() and get_Count().
function Get-CrgOperationGitLiteralBatches {
  param([AllowEmptyCollection()][string[]]$Paths)
  $batches = [Collections.Generic.List[object]]::new(); $batch = [Collections.Generic.List[string]]::new(); $length = 0
  foreach ($path in $Paths) {
    if ($path.Length -gt 8000) { throw 'staging literal path exceeds the native argument bound' }
    if ($length + $path.Length + 4 -gt 8000) { $batches.Add($batch.ToArray()); $batch.Clear(); $length = 0 }
    $batch.Add($path); $length += $path.Length + 4
  }
  if ($batch.Count -gt 0 -or $batches.Count -eq 0) { $batches.Add($batch.ToArray()) }
  return ,$batches
}

function Read-CrgOperationGitLiteralInventory {
  param([object]$State, [ValidatePattern('\A(?:Tracked|Untracked|Ignored)\z', Options = 'None')][string]$Kind, [AllowEmptyCollection()][string[]]$Paths)
  $arguments = @('--literal-pathspecs', 'ls-files', '-z')
  $includeVisibility = [string]::Equals($Kind, 'Tracked', [StringComparison]::Ordinal) -and $Paths.Count -eq 0
  $maximum = $script:CrgGitInventoryMaximumBytes
  if ([string]::Equals($Kind, 'Tracked', [StringComparison]::Ordinal)) { $arguments += '--stage' } else { $arguments += '--others'; if ([string]::Equals($Kind, 'Untracked', [StringComparison]::Ordinal)) { $arguments += '--exclude-standard' } }
  if ($includeVisibility) {
    # One index snapshot binds visibility to the exact staged entry. Allow its
    # tag and space per bounded record, then enforce the original staged bound.
    $arguments += '-v'
    $maximum += $script:CrgGitInventoryTagBytes * $script:CrgGitInventoryMaximumRecords
  }
  $batches = Get-CrgOperationGitLiteralBatches $Paths
  $entries = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  $totalBytes = 0
  foreach ($pathsBatch in $batches) {
    $result = Invoke-CrgOperationGitChild -State $State -Arguments ($arguments + @('--') + $pathsBatch) -Maximum $maximum -TimeoutMilliseconds 120000
    $totalBytes += $result.Bytes.Length
    if ($totalBytes -gt $maximum) { throw 'combined staging inventory exceeds the acquisition bound' }
    Add-CrgOperationGitInventory -State $State -Result $result -Kind $Kind -IncludeVisibility:$includeVisibility -Entries $entries
  }
  return $entries
}

function Add-CrgOperationGitInventory {
  param([object]$State, [object]$Result, [string]$Kind, [switch]$IncludeVisibility, [Collections.Generic.Dictionary[string,object]]$Entries)
  foreach ($entry in (Read-CrgOperationGitInventory -State $State -Result $Result -Kind $Kind -IncludeVisibility:$IncludeVisibility)) {
    if (-not $Entries.ContainsKey($entry.Path)) { $Entries.Add($entry.Path, $entry) }
    # First-wins dedup must not drop a folder record behind a file record of
    # the same name, or the reverse: no listing of one folder returns both.
    elseif (-not [string]::Equals($Kind, 'Tracked', [StringComparison]::Ordinal) -and $Entries[$entry.Path].FolderRecord -ne $entry.FolderRecord) { throw 'staging inventory lists one name as both a file and a folder record' }
  }
}

function Read-CrgOperationGitStagedLiteralMap {
  param([object]$State, [string[]]$Paths)
  if ($null -eq $Paths -or $Paths.Count -eq 0) { throw 'staged path inventory requires an explicit path array' }
  return (Read-CrgOperationGitLiteralInventory -State $State -Kind Tracked -Paths $Paths)
}

function Add-CrgPairedGitPublicPaths {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Paths,
    [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$PrivateExclusions)
  Assert-CrgOperationGitLiteralPaths -Runtime $ProjectContext.Runtime -Paths $Paths
  Assert-CrgOperationGitLiteralPaths -Runtime $ProjectContext.Runtime -Paths $PrivateExclusions
  if ($Paths.Count -eq 0) { return }
  if ($PrivateExclusions.Count -eq 0) { throw 'public staging requires explicit private exclusions' }
  # Git 2.55 pathspec matching of untracked files under negative pathspecs is
  # order-dependent; negatives are not passed to git. Exclusion is enforced by
  # refusing a private prefix of any positive, then by comparing the private
  # entries of the public index before and after the add: selection-mode
  # staging leaves unselected private-owned paths in the public index on
  # purpose (the public commit check refuses them later), so only an entry the
  # add created or rewrote is this function's failure.
  $exclusionSet = [Collections.Generic.HashSet[string]]::new([string[]]$PrivateExclusions, [StringComparer]::Ordinal)
  foreach ($path in $Paths) {
    # Walk the positive's ancestor prefixes instead of scanning every exclusion:
    # both arrays can reach the literal-path bound, so the nested scan would be
    # the operation's largest cost on a wide stage.
    $candidate = $path
    while ($true) {
      if ($exclusionSet.Contains($candidate)) { throw "public staging refuses positive path '$path' under private exclusion '$candidate'" }
      $slash = $candidate.LastIndexOf([char]'/')
      if ($slash -lt 0) { break }
      $candidate = $candidate.Substring(0, $slash)
    }
  }
  $state = Open-CrgOperationGitState -ProjectContext $ProjectContext -OperationLock $OperationLock -Domain public -IndexPath $ProjectContext.Domains.public.IndexPath
  try {
    Assert-CrgOperationGitNamespace -State $state
    $specs = @($Paths | ForEach-Object { ':(top,literal)' + $_ })
    $bytes = [Text.UTF8Encoding]::new($false, $true).GetBytes(($specs -join [char]0) + [char]0)
    if ($bytes.Length -gt 16777216) { throw 'public staging pathspec inventory exceeds its bound' }
    $digest = Get-CrgOperationGitDigest -Bytes $bytes
    $owned = & $state.NativeModule {
      param($State, $Bytes, $Digest)
      New-CrgOwnedBinaryFile -Custody $State.Custody -Parent $State.Directory -Leaf 'public-pathspecs.bin' -Bytes $Bytes -ExpectedSha256 $Digest
    } $state $bytes $digest
    $privateBefore = Read-CrgOperationGitStagedLiteralMap -State $state -Paths $PrivateExclusions
    # --force stays: the caller's eligibility classification decides what is
    # staged, so a selected path under an ignore rule is added, not refused.
    $result = Invoke-CrgOperationGitChild -State $state -Arguments @('add', '--force', ('--pathspec-from-file=' + $owned.Path), '--pathspec-file-nul') -Maximum 1048576 -TimeoutMilliseconds 600000
    if ($result.ExitCode -ne 0) { throw 'public staging failed; inspect both actual indexes before continuing' }
    $positives = Read-CrgOperationGitStagedLiteralMap -State $state -Paths $Paths
    foreach ($path in $Paths) {
      if (-not $positives.ContainsKey($path)) { throw "public staging left positive path '$path' out of the public index" }
    }
    $privateAfter = Read-CrgOperationGitStagedLiteralMap -State $state -Paths $PrivateExclusions
    foreach ($entry in $privateAfter.get_Values()) {
      if (-not $privateBefore.ContainsKey($entry.Path)) { throw "public staging added private path '$($entry.Path)' to the public index" }
      $before = $privateBefore[$entry.Path]
      if ($before.Mode -cne $entry.Mode -or $before.Oid -cne $entry.Oid) { throw "public staging rewrote private path '$($entry.Path)' in the public index" }
    }
    return [pscustomobject]@{ Domain = 'public'; UpdatedPaths = [string[]]$Paths.Clone(); DiagnosticBytes = $result.Bytes; Checks = $state.Observations.ToArray(); ReadyForPublication = $false }
  } catch { $_.Exception.Data['CrgPairedGitObservations'] = $state.Observations.ToArray(); throw }
  finally { Close-CrgOperationGitState -State $state }
}

function Initialize-CrgPairedPrivateIndex {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock)
  $index = & $ProjectContext.Runtime.ReadFile -Path $ProjectContext.Domains.private.IndexPath -Maximum 67108864 -AllowAbsent
  if ($null -eq $index -or $index.Present -isnot [bool] -or $index.Present) { throw 'private index initialization requires positively absent fixed index; existing staged state must be adopted, not reset' }
  $state = Open-CrgOperationGitState -ProjectContext $ProjectContext -OperationLock $OperationLock -Domain private -IndexPath $ProjectContext.Domains.private.IndexPath
  try {
    Assert-CrgOperationGitNamespace -State $state
    $parent = $ProjectContext.Domains.private.Parent
    if ((Read-CrgOperationGitRef -State $state) -cne $parent) { throw 'private index initialization parent changed' }
    # The operation lock does not exclude ordinary Git writers. Never let
    # read-tree replace the fixed index after a non-reserving absence read.
    # Same-filesystem scratch permits a final atomic no-replace publication,
    # including when the private object database occupies a different volume.
    $scratch = & $state.NativeModule {
      param($State)
      $parent = Enter-CrgAttributeNeutralDirectoryChain -Path $State.ProjectContext.Domains.public.GitDir -Pins $State.Custody.DirectoryPins -DenyLeafRename
      $leaf = '.crg-index-initialize-' + [guid]::NewGuid().ToString('N')
      $directory = New-CrgAttributeNeutralOwnedDirectory -Custody $State.Custody -Parent $parent -Leaf $leaf -Path (Join-Path $parent.Path $leaf) -Label 'private index initialization scratch'
      return [pscustomobject]@{ Parent = $parent; Directory = $directory; IndexPath = (Join-Path $directory.Path 'index') }
    } $state
    $state.EnvironmentEntries = @($state.EnvironmentEntries | Where-Object { -not $_.StartsWith('GIT_INDEX_FILE=', [StringComparison]::OrdinalIgnoreCase) }) +
      @(('GIT_INDEX_FILE=' + $scratch.IndexPath), 'GIT_CONFIG_COUNT=1', 'GIT_CONFIG_KEY_0=core.splitIndex', 'GIT_CONFIG_VALUE_0=false')
    # The new movable index must be self-contained, not a split/sparse view
    # whose backing path changes when the index reaches the fixed destination.
    $arguments = @('read-tree', '--no-sparse-checkout') + $(if ($parent -ceq 'absent') { @('--empty') } else { @($parent) })
    $result = Invoke-CrgOperationGitChild -State $state -Arguments $arguments
    if ($result.ExitCode -ne 0 -or $result.Bytes.Length -ne 0) { throw 'private index initialization failed; preserve and inspect the partial attachment' }
    & $state.NativeModule {
      param($State, $Scratch)
      $errorCode = 0
      $handle = [CrgAttributeNeutral.NativeV1]::OpenPublicationFileRelative($Scratch.Directory.Handle, 'index', [ref]$errorCode)
      if ($null -eq $handle -or $handle.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinarySingleLinkFile($handle)) {
        if ($null -ne $handle) { $handle.Dispose() }
        throw "initialized temporary index lacks ordinary publication custody (Win32 error $errorCode)"
      }
      $record = [pscustomobject]@{ Path = $Scratch.IndexPath; Handle = $handle; Label = 'initialized temporary private index' }
      $State.Custody.ControlFiles.Add($record)
      $actual = Get-CrgOwnedBinaryFileDigest -Record $record
      if ($actual.Length -lt 32 -or $actual.Length -gt 67108864) { throw 'initialized temporary index exceeds the fixed-index byte bound' }
      Assert-CrgPairedOperationLock -Lock $State.OperationLock
      $custody = @{ DirectoryPins = $State.Custody.DirectoryPins.ToArray(); OwnedDirectories = $State.Custody.OwnedDirectories.ToArray(); ControlFiles = $State.Custody.ControlFiles.ToArray() }
      Assert-CrgAttributeNeutralContextStable -Context @{ Custody = $custody } -Boundary 'private index initialization publication'
      if (-not [CrgAttributeNeutral.NativeV1]::RenamePublicationFileRelative($handle, $Scratch.Parent.Handle, 'crg-private-index', [ref]$errorCode)) {
        throw "private index no-replace publication failed (Win32 error $errorCode); any concurrent fixed index remains preserved"
      }
      # The published file is permanent staged state, never scratch cleanup.
      $null = $State.Custody.ControlFiles.Remove($record)
      try {
        if (-not [CrgAttributeNeutral.NativeV1]::PathNamesExactHandle($State.ProjectContext.Domains.private.IndexPath, $handle, $false, [ref]$errorCode)) { throw 'initialized fixed index lost exact publication identity' }
        $published = Get-CrgOwnedBinaryFileDigest -Record $record
        if ($published.Length -ne $actual.Length -or $published.Sha256 -cne $actual.Sha256) { throw 'initialized fixed index differs from the held temporary bytes' }
      } finally { $handle.Dispose() }
    } $state $scratch
    return [pscustomobject]@{ IndexPath = $ProjectContext.Domains.private.IndexPath; Checks = $state.Observations.ToArray(); ReadyForPublication = $false }
  } catch { $_.Exception.Data['CrgPairedGitObservations'] = $state.Observations.ToArray(); throw }
  finally { Close-CrgOperationGitState -State $state }
}

Export-ModuleMember -Function Get-CrgPairedGitStageInventory, Remove-CrgPairedGitIndexPaths, Set-CrgPairedGitPrivateIndex, Add-CrgPairedGitPublicPaths, Initialize-CrgPairedPrivateIndex

function Initialize-CrgPairedPrivateDatabase {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][object]$OwnedDirectory, [Parameter(Mandatory = $true)][byte[]]$AttachmentBytes)
  $domain = $ProjectContext.Domains.private
  if (-not [string]::Equals($domain.Parent, 'absent', [StringComparison]::Ordinal) -or -not [string]::Equals($OwnedDirectory.Path, $domain.GitDir, [StringComparison]::Ordinal) -or
      -not [string]::Equals($domain.GitDir, $domain.CommonDir, [StringComparison]::Ordinal) -or
      -not [string]::Equals($domain.ObjectFormat, $ProjectContext.Domains.public.ObjectFormat, [StringComparison]::Ordinal)) { throw 'private database initialization requires the proposed absent same-format domain' }
  $runtime = $ProjectContext.Runtime
  $assertLock = Get-CrgOperationGitCommand -Runtime $runtime -Module paired-diff -Name Assert-CrgPairedOperationLock
  $readAttachment = Get-CrgOperationGitCommand -Runtime $runtime -Module private-governance -Name Read-CrgAttachmentBytes
  $capture = Get-CrgOperationGitCommand -Runtime $runtime -Module central-context -Name Read-CrgCentralTreeBytes
  & $assertLock -Lock $OperationLock
  if (-not [string]::Equals($OperationLock.PublicGitDirectory, $ProjectContext.Domains.public.GitDir, [StringComparison]::Ordinal)) { throw 'private initialization requires the actual public operation lock' }
  $attachment = & $readAttachment -Bytes $AttachmentBytes
  if (-not [string]::Equals($attachment.PrivateGitDir, $domain.GitDir, [StringComparison]::Ordinal) -or -not [string]::Equals($attachment.PrivateRef, $domain.Ref, [StringComparison]::Ordinal) -or
      -not [string]::Equals($attachment.PublicRef, $ProjectContext.Domains.public.Ref, [StringComparison]::Ordinal) -or -not [string]::Equals($attachment.RuntimeStore, $runtime.Store, [StringComparison]::Ordinal) -or
      -not [string]::Equals($domain.Ref, ('refs/heads/crg-' + $attachment.ProjectId), [StringComparison]::Ordinal) -or
      -not ([string]::Equals($domain.ObjectFormat, 'sha1', [StringComparison]::Ordinal) -or [string]::Equals($domain.ObjectFormat, 'sha256', [StringComparison]::Ordinal))) { throw 'private initialization differs from the new-database proposal' }
  $expectedText = @('crg-private-initialization v1', ('attachment-sha256 ' + (Get-CrgOperationGitDigest -Bytes $AttachmentBytes)),
    ('public-git-dir ' + $ProjectContext.Domains.public.GitDir), ('object-format ' + $domain.ObjectFormat)) -join "`n"
  $expectedBytes = [Text.UTF8Encoding]::new($false).GetBytes($expectedText + "`n")
  foreach ($item in @(@{ Leaf = 'crg-attachment-pending'; Bytes = $AttachmentBytes }, @{ Leaf = 'crg-attachment-initialization'; Bytes = $expectedBytes })) {
    $record = & $runtime.ReadFile -Path (Join-Path $OperationLock.PublicGitDirectory $item.Leaf) -Maximum 65536
    if ($record.Bytes -isnot [byte[]] -or (Get-CrgOperationGitDigest -Bytes $record.Bytes) -cne (Get-CrgOperationGitDigest -Bytes $item.Bytes)) { throw 'private initialization requires exact durable proposal and initialization records' }
  }
  $completed = & $runtime.ReadFile -Path (Join-Path $OperationLock.PublicGitDirectory 'crg-attachment-initialized') -Maximum 65536 -AllowAbsent
  if ($completed.Present) { throw 'completed private initialization must use ordinary database admission, never initialization' }
  $config = "[core]`n`trepositoryformatversion = " + $(if ([string]::Equals($domain.ObjectFormat, 'sha1', [StringComparison]::Ordinal)) { '0' } else { '1' }) + "`n`tfilemode = false`n`tbare = true`n"
  if ([string]::Equals($domain.ObjectFormat, 'sha256', [StringComparison]::Ordinal)) { $config += "[extensions]`n`tobjectformat = sha256`n" }
  $texts = [System.Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
  $texts.Add('HEAD', ('ref: ' + $domain.Ref + "`n")); $texts.Add('config', $config)
  # git init rewrites metadata through intermediate states. A recorded new
  # database instead grows monotonically from absent/exact layout components;
  # adoption never gains permission to rewrite a config, ref or object store.
  & $assertLock.Module {
    param($Project, $Lock, $Owner, $Texts, $Capture)
    Initialize-CrgAttributeNeutralNative
    $pins = New-Object 'System.Collections.Generic.List[object]'
    $directories = [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    foreach ($layout in @('', 'objects', 'objects\info', 'objects\pack', 'refs', 'refs\heads', 'refs\tags')) { $directories.Add($layout, $null) }
    $present = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $retainPins = $false
    try {
      $root = Enter-CrgAttributeNeutralDirectoryChain -Path $Owner.Path -Pins $pins -DenyLeafRename
      if ($Owner.Handle -isnot [Microsoft.Win32.SafeHandles.SafeFileHandle] -or $Owner.Handle.IsClosed -or $Owner.Handle.IsInvalid -or
          -not [CrgAttributeNeutral.NativeV1]::SameIdentity($root.Handle, $Owner.Handle)) { throw 'private initialization lost its retained ordinary directory identity' }
      $directories[''] = $root
      foreach ($relative in @($directories.Keys)) {
        $directory = $directories[$relative]
        if ($null -eq $directory) { continue }
        foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($directory.Path)) {
          $leaf = [IO.Path]::GetFileName($path)
          $child = if ($relative.Length -eq 0) { $leaf } else { $relative + '\' + $leaf }
          if ($directories.Contains($child)) {
            $directories[$child] = Enter-CrgAttributeNeutralDirectoryChain -Path $path -Pins $pins -DenyLeafRename
            continue
          }
          $scratch = $relative.Length -eq 0 -and $leaf -cmatch '\A\.crg-initialize-(HEAD|config)-[0-9a-f]{32}\z'
          $target = if ($scratch) { $Matches[1] } else { $leaf }
          if ($relative.Length -ne 0 -or -not $Texts.ContainsKey($target)) { throw 'private initialization contains foreign layout data; no existing file or directory is removed' }
          $expected = [Text.UTF8Encoding]::new($false).GetBytes($Texts[$target])
          $file = & $Project.Runtime.ReadFile -Path $path -Maximum $expected.Length
          $actual = [Text.UTF8Encoding]::new($false, $true).GetString($file.Bytes)
          if (($scratch -and -not $Texts[$target].StartsWith($actual, [StringComparison]::Ordinal)) -or
              (-not $scratch -and -not [string]::Equals($actual, $Texts[$target], [StringComparison]::Ordinal))) { throw 'private initialization metadata differs from the exact proposed layout; existing bytes remain preserved' }
          if (-not $scratch) { $null = $present.Add($target) }
        }
      }
      foreach ($relative in @($directories.Keys)) {
        if ($null -ne $directories[$relative]) { continue }
        $parentName = [IO.Path]::GetDirectoryName($relative)
        if ($null -eq $parentName) { $parentName = '' }
        $parent = $directories[$parentName]; $errorCode = 0
        $handle = [CrgAttributeNeutral.NativeV1]::CreatePersistentDirectoryRelative($parent.Handle, [IO.Path]::GetFileName($relative), [ref]$errorCode)
        if ($null -eq $handle -or $handle.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinaryDirectory($handle)) {
          if ($null -ne $handle) { $handle.Dispose() }
          throw "private initialization create-new directory failed (Win32 error $errorCode); retry the recorded proposal"
        }
        $record = [pscustomobject]@{ Path = (Join-Path $root.Path $relative); Handle = $handle; DeniesRename = $true; Label = 'private initialization directory' }
        $pins.Add($record); $directories[$relative] = $record
      }
      foreach ($leaf in @('config', 'HEAD')) {
        if ($present.Contains($leaf)) { continue }
        $handle = $null; $published = $false; $errorCode = 0
        try {
          $scratchLeaf = '.crg-initialize-' + $leaf + '-' + [guid]::NewGuid().ToString('N')
          $handle = [CrgAttributeNeutral.NativeV1]::CreatePublicationFileRelative($root.Handle, $scratchLeaf, [ref]$errorCode)
          if ($null -eq $handle -or $handle.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinarySingleLinkFile($handle)) { throw "private initialization metadata creation failed (Win32 error $errorCode)" }
          if (-not [CrgAttributeNeutral.NativeV1]::WriteUtf8Exact($handle, $Texts[$leaf], [ref]$errorCode)) { throw "private initialization durable metadata write failed (Win32 error $errorCode)" }
          if (-not [CrgAttributeNeutral.NativeV1]::RenamePublicationFileRelative($handle, $root.Handle, $leaf, [ref]$errorCode)) { throw "private initialization no-replace publication failed (Win32 error $errorCode)" }
          $published = $true
        } finally {
          if ($null -ne $handle) {
            if (-not $published -and -not $handle.IsInvalid) { $null = [CrgAttributeNeutral.NativeV1]::DeleteHeldExact($handle, $false, [ref]$errorCode) }
            $handle.Dispose()
          }
        }
        $file = & $Project.Runtime.ReadFile -Path (Join-Path $root.Path $leaf) -Maximum 16384
        if (-not [string]::Equals([Text.UTF8Encoding]::new($false, $true).GetString($file.Bytes), $Texts[$leaf], [StringComparison]::Ordinal)) { throw 'initialized metadata failed exact retained readback' }
      }
      Assert-CrgPairedOperationLock -Lock $Lock
      # The existing read-only capture route creates no private operation
      # scratch between layout completion and the durable completion record.
      & $Capture.Module {
        param($Project)
        $domain = $Project.Domains.private
        $prefix = @("--git-dir=$($domain.GitDir)", "--work-tree=$($Project.Root)")
        foreach ($probe in @(
          @{ Args = @('rev-parse', '--path-format=absolute', '--git-common-dir'); Expected = $domain.CommonDir; Path = $true },
          @{ Args = @('rev-parse', '--path-format=absolute', '--git-path', 'objects'); Expected = $domain.ObjectDir; Path = $true },
          @{ Args = @('rev-parse', '--show-object-format'); Expected = $domain.ObjectFormat; Path = $false },
          @{ Args = @('symbolic-ref', '--no-recurse', '-q', 'HEAD'); Expected = $domain.Ref; Path = $false }
        )) {
          $line = Get-CrgStatusGitLine -Arguments ($prefix + $probe.Args) -GitExe $Project.GitExe
          if ($probe.Path) { $line = $line.Replace('/', '\') }
          if (-not [string]::Equals($line, $probe.Expected, [StringComparison]::Ordinal)) { throw 'initialized private namespace differs from the recorded proposal' }
        }
        $refs = Invoke-CrgStatusGit -Arguments ($prefix + @('for-each-ref', '--count=1', '--format=%(refname)')) -GitExe $Project.GitExe -Maximum 16384
        if ($refs.Length -ne 0) { throw 'new private initialization contains an existing ref' }
      } $Project
      Assert-CrgPairedOperationLock -Lock $Lock
    } catch {
      # The layout probes raise a Git child whose exit they cannot confirm as
      # an uncertain failure; that child can still be reading the new private
      # namespace, so its directory pins stay open on the failure
      # (CrgPrivateInitializationPins) instead of being released under it.
      $marked = $_.Exception
      while ($null -ne $marked) {
        foreach ($key in $marked.Data.Keys) {
          if ([System.Linq.Enumerable]::Contains([string[]]@('CrgPairedProcessSession', 'CrgPairRetentionUncertainReference', 'CrgUncertainGitChild', 'CrgPairedStageReadOwner', 'CrgCentralHistoryPins'), [string]$key, [System.StringComparer]::Ordinal)) { $retainPins = $true }
        }
        $marked = $marked.InnerException
      }
      if ($retainPins) { $_.Exception.Data['CrgPrivateInitializationPins'] = $pins }
      throw
    } finally { if (-not $retainPins) { for ($index = $pins.Count - 1; $index -ge 0; $index--) { $pins[$index].Handle.Dispose() } } }
  } $ProjectContext $OperationLock $OwnedDirectory $texts $capture
  return [pscustomobject]@{ GitDir = $domain.GitDir; ReadyForPublication = $false }
}

function Write-CrgPairedPrivateEmptyTree {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock)
  $state = Open-CrgOperationGitState -ProjectContext $ProjectContext -OperationLock $OperationLock -Domain private -IndexPath $ProjectContext.Domains.private.IndexPath
  try {
    Assert-CrgOperationGitNamespace -State $state
    $bytes = [byte[]]@(); $digest = Get-CrgOperationGitDigest -Bytes $bytes
    $owned = & $state.NativeModule {
      param($State, $Bytes, $Digest)
      New-CrgOwnedBinaryFile -Custody $State.Custody -Parent $State.Directory -Leaf 'empty-tree.bin' -Bytes $Bytes -ExpectedSha256 $Digest
    } $state $bytes $digest
    $oid = Get-CrgOperationGitLine -Result (Invoke-CrgOperationGitChild -State $state -Arguments @('hash-object', '-w', '-t', 'tree', '--no-filters', '--', $owned.Path))
    if (-not [string]::Equals($oid, (Get-CrgOperationGitDigest -Bytes $bytes -ObjectFormat $ProjectContext.Domains.private.ObjectFormat -ObjectKind tree), [StringComparison]::Ordinal)) { throw 'private empty tree has an unexpected object identity' }
    return [pscustomobject]@{ Oid = $oid; Checks = $state.Observations.ToArray(); ReadyForPublication = $false }
  } catch { $_.Exception.Data['CrgPairedGitObservations'] = $state.Observations.ToArray(); throw }
  finally { Close-CrgOperationGitState -State $state }
}

Export-ModuleMember -Function Initialize-CrgPairedPrivateDatabase, Write-CrgPairedPrivateEmptyTree

function Get-CrgPairedGitOutgoingCommits {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][string]$TipOid, [Parameter(Mandatory = $true)][string]$BoundaryOid)
  $format = $ProjectContext.Domains.public.ObjectFormat
  Assert-CrgOperationGitOid -Oid $TipOid -ObjectFormat $format
  Assert-CrgOperationGitOid -Oid $BoundaryOid -ObjectFormat $format
  $state = Open-CrgOperationGitState -ProjectContext $ProjectContext -OperationLock $OperationLock -Domain public -IndexPath $ProjectContext.Domains.public.IndexPath
  try {
    Assert-CrgOperationGitNamespace -State $state
    foreach ($directory in @($ProjectContext.Domains.public.GitDir, $ProjectContext.Domains.public.CommonDir)) {
      foreach ($leaf in @('shallow', 'info/grafts')) {
        $record = & $ProjectContext.Runtime.ReadFile -Path (Join-Path $directory $leaf) -Maximum 65536 -AllowAbsent
        if ($null -eq $record -or $record.Present -isnot [bool] -or $record.Present) { throw 'outgoing commit enumeration requires complete ungrafted history' }
      }
    }
    # Absence alone cannot keep a later graft/shallow insertion out of rev-list.
    # Bind this owned enumeration to immutable empty history controls instead.
    $emptyDigest = Get-CrgOperationGitDigest -Bytes ([byte[]]@())
    $historyControl = & $state.NativeModule {
      param($State, $Digest)
      New-CrgOwnedBinaryFile -Custody $State.Custody -Parent $State.Directory -Leaf 'history-control' -Bytes ([byte[]]@()) -ExpectedSha256 $Digest
    } $state $emptyDigest
    $state.EnvironmentEntries += @(('GIT_GRAFT_FILE=' + $historyControl.Path), ('GIT_SHALLOW_FILE=' + $historyControl.Path))
    $tip = Get-CrgOperationGitLine -Result (Invoke-CrgOperationGitChild -State $state -Arguments @('rev-parse', '--verify', '--end-of-options', ($TipOid + '^{commit}')))
    Assert-CrgOperationGitOid -Oid $tip -ObjectFormat $format
    $null = Read-CrgOperationGitCommit -State $state -Oid $tip
    $null = Read-CrgOperationGitCommit -State $state -Oid $BoundaryOid
    $result = Invoke-CrgOperationGitChild -State $state -Arguments @('rev-list', '--topo-order', '--end-of-options', $tip, ('^' + $BoundaryOid)) -Maximum 16777216 -TimeoutMilliseconds 120000
    $actualControl = & $state.NativeModule { param($Record) Get-CrgOwnedBinaryFileDigest -Record $Record } $historyControl
    if ($actualControl.Length -ne 0 -or $actualControl.Sha256 -cne $emptyDigest) { throw 'outgoing history control differs from the retained empty bytes' }
    $text = [Text.UTF8Encoding]::new($false, $true).GetString($result.Bytes)
    if ($result.ExitCode -ne 0 -or ($text.Length -gt 0 -and -not $text.EndsWith("`n", [StringComparison]::Ordinal))) { throw 'outgoing commit enumeration failed or returned incomplete output' }
    $oids = [Collections.Generic.List[string]]::new(); $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if ($text.Length -gt 0) {
      foreach ($oid in $text.Substring(0, $text.Length - 1).Split([char]10)) {
        Assert-CrgOperationGitOid -Oid $oid -ObjectFormat $format
        if (-not $seen.Add($oid)) { throw 'outgoing commit enumeration contains a duplicate object' }
        $oids.Add($oid)
      }
    }
    return [pscustomobject]@{ Value = [pscustomobject]@{ TipCommitOid = $tip; CommitOids = $oids.ToArray() }; Checks = $state.Observations.ToArray(); ReadyForPublication = $false }
  } catch { $_.Exception.Data['CrgPairedGitObservations'] = $state.Observations.ToArray(); throw }
  finally { Close-CrgOperationGitState -State $state }
}

Export-ModuleMember -Function Get-CrgPairedGitOutgoingCommits

function Open-CrgOperationGitLfsExecutable {
  param([object]$State)
  Assert-CrgOperationGitState -State $State
  if ($State.Domain -cne 'public' -or $null -ne $State.LfsExecutable) { throw 'Git LFS executable acquisition requires one public operation owner' }
  $execPath = (Get-CrgOperationGitLine -Result (Invoke-CrgOperationGitChild -State $State -Arguments @('--exec-path'))).Replace('/', '\')
  & $State.Commands['Read-CrgAttachmentBytes'].Module { param($Path) Assert-CrgGovernancePath -Path $Path -Absolute } $execPath
  if ($execPath -inotmatch '\\libexec\\git-core\z') { throw 'Git LFS requires the supported Git-for-Windows executable layout' }
  # The PATH cmd/git-lfs.exe on Git for Windows is a forwarding shim. Retain
  # and launch the actual adjacent distribution binary, not only that shim.
  $lfsPath = Join-Path ([IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($execPath))) 'bin\git-lfs.exe'
  $State.LfsExecutableCommands = @{}
  foreach ($entry in @(@('Open', 'Open-CrgPairedExecutableRead'), @('Assert', 'Assert-CrgPairedExecutableRead'), @('Close', 'Close-CrgPairedExecutableRead'))) {
    $State.LfsExecutableCommands[$entry[0]] = Get-CrgOperationGitCommand -Runtime $State.ProjectContext.Runtime -Module paired-operation -Name $entry[1]
  }
  $State.LfsExecutable = & $State.LfsExecutableCommands.Open -Path $lfsPath -Maximum 67108864
  Assert-CrgOperationGitState -State $State
}

function Invoke-CrgPairedGitLfsPrePush {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][string]$RemoteName, [Parameter(Mandatory = $true)][string]$RemoteLocation,
    [Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$InputBytes)
  foreach ($argument in @($RemoteName, $RemoteLocation)) {
    if ([string]::IsNullOrWhiteSpace($argument) -or $argument.Length -gt 16384 -or $argument -match '[\x00-\x1f\x7f]') { throw 'Git LFS pre-push requires bounded native remote arguments' }
  }
  if ($null -eq $InputBytes -or $InputBytes.Length -gt 1048576) { throw 'Git LFS pre-push input exceeds the captured native-input bound' }
  $state = Open-CrgOperationGitState -ProjectContext $ProjectContext -OperationLock $OperationLock -Domain public -IndexPath $ProjectContext.Domains.public.IndexPath
  try {
    Assert-CrgOperationGitNamespace -State $state
    Open-CrgOperationGitLfsExecutable -State $state
    $digest = Get-CrgOperationGitDigest -Bytes $InputBytes
    $inputRecord = & $state.NativeModule {
      param($State, $Bytes, $Digest)
      New-CrgOwnedBinaryFile -Custody $State.Custody -Parent $State.Directory -Leaf 'lfs-pre-push.stdin' -Bytes $Bytes -ExpectedSha256 $Digest
    } $state $InputBytes $digest
    $result = Invoke-CrgOperationGitChild -State $state -Arguments @('pre-push', '--', $RemoteName, $RemoteLocation) -Maximum 16777216 -LfsPrePush -InputRecord $inputRecord
    if ($result.ExitCode -ne 0) { throw "Git LFS pre-push failed with exit code $($result.ExitCode); public push is refused" }
    $actual = & $state.NativeModule { param($Record) Get-CrgOwnedBinaryFileDigest -Record $Record } $inputRecord
    if ($actual.Length -ne $InputBytes.Length -or $actual.Sha256 -cne $digest -or (Get-CrgOperationGitDigest -Bytes $InputBytes) -cne $digest) { throw 'Git LFS pre-push input differs from the validated captured bytes' }
    Assert-CrgOperationGitNamespace -State $state
    Write-Host '[paired-push] Git LFS pre-push completed.'
    return [pscustomobject]@{ ExitCode = $result.ExitCode; Checks = $state.Observations.ToArray(); ReadyForPublication = $false }
  } catch { $_.Exception.Data['CrgPairedGitObservations'] = $state.Observations.ToArray(); throw }
  finally { Close-CrgOperationGitState -State $state }
}

function Invoke-CrgPairedGitLfsPostCommit {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][string]$ExpectedPublicOid)
  $state = Open-CrgOperationGitState -ProjectContext $ProjectContext -OperationLock $OperationLock -Domain public -IndexPath $ProjectContext.Domains.public.IndexPath
  try {
    Assert-CrgOperationGitOid -Oid $ExpectedPublicOid -ObjectFormat $ProjectContext.Domains.public.ObjectFormat
    Assert-CrgOperationGitNamespace -State $state
    if ((Read-CrgOperationGitRef -State $state) -cne $ExpectedPublicOid) { throw 'Git LFS post-commit requires the exact reviewed public result at HEAD' }
    $null = Read-CrgOperationGitCommit -State $state -Oid $ExpectedPublicOid
    Open-CrgOperationGitLfsExecutable -State $state
    $result = Invoke-CrgOperationGitChild -State $state -Arguments @('post-commit') -Maximum 16777216 -LfsPostCommit
    if ($result.ExitCode -ne 0) { throw "Git LFS post-commit failed with exit code $($result.ExitCode); paired publication remains incomplete" }
    if ((Read-CrgOperationGitRef -State $state) -cne $ExpectedPublicOid) { throw 'public branch changed during Git LFS post-commit' }
    Assert-CrgOperationGitNamespace -State $state
    Write-Host '[paired-publication] Git LFS post-commit completed.'
    return [pscustomobject]@{ ExitCode = $result.ExitCode; Checks = $state.Observations.ToArray(); ReadyForPublication = $false }
  } catch { $_.Exception.Data['CrgPairedGitObservations'] = $state.Observations.ToArray(); throw }
  finally { Close-CrgOperationGitState -State $state }
}

Export-ModuleMember -Function Invoke-CrgPairedGitLfsPrePush, Invoke-CrgPairedGitLfsPostCommit

# The public token is resolved by reference. Paths and object identities exposed
# for readers never select an operation, a destination or a cleanup handle.
$script:CrgWorktreeCandidates = [Collections.Generic.Dictionary[object,object]]::new()

function New-CrgCandidateDirectory {
  param($State, $Parent, [string]$Leaf)
  return & $State.NativeModule {
    param($Custody,$Parent,$Leaf)
    New-CrgPairedSnapshotOwnedDirectory -Custody $Custody -Parent $Parent -Leaf $Leaf -Path (Join-Path $Parent.Path $Leaf) -Label 'owned worktree candidate directory'
  } $State.Custody $Parent $Leaf
}

function New-CrgCandidateControl {
  param($State, $Parent, [string]$Leaf, [AllowEmptyCollection()][byte[]]$Bytes)
  return & $State.NativeModule {
    param($Custody,$Parent,$Leaf,$Bytes,$Digest)
    New-CrgOwnedBinaryFile -Custody $Custody -Parent $Parent -Leaf $Leaf -Bytes $Bytes -ExpectedSha256 $Digest -CachedFlush
  } $State.Custody $Parent $Leaf $Bytes (Get-CrgOperationGitDigest -Bytes $Bytes)
}

function Read-CrgCandidateGitSettings {
  param($State)
  # Only native conversion settings and clean-driver declarations enter the
  # projection. In particular include, alias, fsmonitor, hooks, smudge and
  # LFS extension command lines never become executable configuration.
  $pattern = '^(core\.(autocrlf|eol|safecrlf|checkroundtripencoding|bigfilethreshold|attributesfile|ignorecase|filemode|symlinks|longpaths)|filter\..*\.(clean|process|required)|lfs\.extension\..*\.clean)$'
  $result = Invoke-CrgOperationGitChild -State $State -Arguments @('config','--null','--get-regexp',$pattern) -Maximum 1048576
  $map = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
  if ($result.ExitCode -eq 1 -and $result.Bytes.Length -eq 0) { return ,$map }
  if ($result.ExitCode -ne 0 -or $result.Bytes.Length -eq 0 -or $result.Bytes[-1] -ne 0) { throw 'candidate Git settings are unavailable' }
  $text = [Text.UTF8Encoding]::new($false,$true).GetString($result.Bytes,0,$result.Bytes.Length-1)
  foreach ($entry in $text.Split([char]0)) {
    $split = $entry.IndexOf([char]10)
    $key = if ($split -lt 0) { $entry } else { $entry.Substring(0,$split) }
    $value = if ($split -lt 0) { 'true' } else { $entry.Substring($split+1) }
    if ($key -cnotmatch $pattern) { throw 'candidate Git setting has an unexpected name' }
    $map[$key] = $value
  }
  return ,$map
}

function Get-CrgCandidateConfigText {
  param($State, $Settings, $LfsDirectory)
  $format = $State.ProjectContext.Domains[$State.Domain].ObjectFormat
  $text = [Text.StringBuilder]::new()
  $version = if ($format -ceq 'sha256') { 1 } else { 0 }
  $null = $text.Append("[core]`n repositoryformatversion = $version`n bare = false`n")
  foreach ($key in $Settings.get_Keys()) {
    if (-not $key.StartsWith('core.',[StringComparison]::Ordinal)) { continue }
    $value = $Settings[$key]
    if ($value -match '[\x00-\x1f\x7f]') { throw "unsupported control character in Git normalization setting '$key'" }
    $value = $value.Replace('\','\\').Replace('"','\"')
    $null = $text.Append(' ').Append($key.Substring(5)).Append(' = "').Append($value).Append('"').Append([char]10)
  }
  if ($version -eq 1) { $null = $text.Append("[extensions]`n objectFormat = sha256`n") }
  $drivers = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($key in $Settings.get_Keys()) {
    if ($key -cmatch '^filter\.(.*)\.(clean|process|required)$') { $null = $drivers.Add($Matches[1]) }
  }
  foreach ($driver in $drivers) {
    $prefix = 'filter.' + $driver + '.'
    $clean = $null; $process = $null; $required = $null
    $null = $Settings.TryGetValue($prefix+'clean',[ref]$clean)
    $null = $Settings.TryGetValue($prefix+'process',[ref]$process)
    $null = $Settings.TryGetValue($prefix+'required',[ref]$required)
    if ($driver -match '[\x00-\x1f\x7f]') { throw 'invalid Git clean driver name' }
    $name = $driver.Replace('\','\\').Replace('"','\"')
    $null = $text.Append('[filter "').Append($name).Append('"]').Append([char]10)
    if ($driver -ceq 'lfs' -and
        (([string]::Equals($process,'git-lfs filter-process',[StringComparison]::Ordinal)) -or
         ([string]::IsNullOrEmpty($process) -and [string]::Equals($clean,'git-lfs clean -- %f',[StringComparison]::Ordinal))) -and
        -not @($Settings.get_Keys() | Where-Object { $_ -cmatch '^lfs\.extension\.' -and $Settings[$_].Length -gt 0 }).Count) {
      Open-CrgOperationGitLfsExecutable -State $State
      $exe = $State.LfsExecutable.Record.Path.Replace('\','/')
      if ($exe -match "['`"\x00-\x1f]") { throw 'stock Git LFS executable path cannot be represented in a confined clean command' }
      $command = if ($process) { 'process' } else { 'clean' }
      $verb = if ($process) { 'filter-process' } else { 'clean -- %f' }
      $null = $text.Append(" $command = `"'$exe' $verb`"`n required = true`n[lfs]`n storage = `"").Append($LfsDirectory.Path.Replace('\','/')).Append("`"`n")
    } elseif ($clean -or $process) {
      # A required driver with no program makes Git itself refuse only a leaf
      # to which the effective attributes actually assign this external driver.
      $null = $text.Append(" required = true`n")
    } elseif ($null -ne $required) {
      if ($required -notmatch '\A(?:true|false|yes|no|on|off|[+-]?[0-9]+|)\z') { throw 'malformed required clean-driver flag' }
      $null = $text.Append(" required = $required`n")
    }
  }
  return $text.ToString()
}

function New-CrgCandidateRepository {
  param($State,[switch]$NormalizePublicFiles)
  $source = $State.ProjectContext.Domains[$State.Domain]
  Assert-CrgOperationGitNamespace -State $State
  $gitDir = New-CrgCandidateDirectory $State $State.Directory 'gitdir'
  $empty = New-CrgCandidateDirectory $State $State.Directory 'empty'
  $objects = New-CrgCandidateDirectory $State $gitDir 'objects'
  $objectInfo = New-CrgCandidateDirectory $State $objects 'info'
  $alternateFile = & $State.NativeModule {
    param($Custody,$Parent)
    New-CrgAttributeNeutralControlFile -Custody $Custody -Parent $Parent -Leaf 'alternates' -Path (Join-Path $Parent.Path 'alternates') -Text '' -Label 'candidate object read sources'
  } $State.Custody $objectInfo
  $info = New-CrgCandidateDirectory $State $gitDir 'info'
  $null = New-CrgCandidateDirectory $State $gitDir 'refs'
  $lfs = New-CrgCandidateDirectory $State $State.Directory 'lfs'
  $settings = if ($NormalizePublicFiles) { Read-CrgCandidateGitSettings $State } else { [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal) }
  $utf8 = [Text.UTF8Encoding]::new($false,$true)
  $null = New-CrgCandidateControl $State $gitDir 'HEAD' $utf8.GetBytes($source.Parent + [char]10)
  $null = New-CrgCandidateControl $State $gitDir 'commondir' $utf8.GetBytes(".`n")
  $disableSystemAttributes = $false
  if ($NormalizePublicFiles) {
    $attr = & $State.ProjectContext.Runtime.ReadFile -Path (Join-Path $source.CommonDir 'info/attributes') -Maximum 16777216 -AllowAbsent
    if ($attr.Present) { $null = New-CrgCandidateControl $State $info 'attributes' $attr.Bytes }
    foreach ($name in @('GIT_ATTR_GLOBAL','GIT_ATTR_SYSTEM')) {
      $result=Invoke-CrgOperationGitChild -State $State -Arguments @('var',$name)
      if ($result.ExitCode -eq 129) {
        # The system attributes pathname is a Git build-time choice. An
        # installation-prefix guess cannot establish custody of that file.
        throw "Normalizing selected public worktree files requires Git to report both attribute paths through git var GIT_ATTR_GLOBAL and git var GIT_ATTR_SYSTEM (Git 2.42+). This build does not recognize $name."
      }
      if ($result.ExitCode -eq 1 -and $result.Bytes.Length -eq 0) {
        if ($name -ceq 'GIT_ATTR_GLOBAL') { $settings['core.attributesfile']=(New-CrgCandidateControl $State $State.Directory 'empty-global-attributes' ([byte[]]@())).Path }
        else { $disableSystemAttributes=$true }
        continue
      }
      $path=Get-CrgOperationGitLine -Result $result
      if (-not [IO.Path]::IsPathRooted($path)) { $path=Join-Path $State.ProjectContext.Root $path }
      $path=[IO.Path]::GetFullPath($path.Replace('/','\'))
      # The ordinary project reader intentionally excludes the Git installation
      # and user settings directories. Pin exactly Git's two effective
      # attribute sources. No external data becomes a candidate file.
      & $State.Commands['Read-CrgAttachmentBytes'].Module { param($Path) Assert-CrgGovernancePath -Path $Path -Absolute -AllowGitMetadata } $path
      $present = & $State.NativeModule {
        param($State,$Path)
        $root=[IO.Path]::GetPathRoot($Path)
        $parent=Enter-CrgAttributeNeutralDirectoryChain -Path $root -Pins $State.Custody.DirectoryPins
        $parts=$Path.Substring($root.Length).Split([char]'\')
        for ($i=0;$i -lt $parts.Length;$i++) {
          $errorCode=0; $last=$i -eq $parts.Length-1
          $handle=if ($last) { [CrgAttributeNeutral.NativeV1]::OpenReadFileRelative($parent.Handle,$parts[$i],[ref]$errorCode) }
            else { [CrgAttributeNeutral.NativeV1]::OpenHeldDirectoryRelative($parent.Handle,$parts[$i],[ref]$errorCode) }
          if ($null -eq $handle -or $handle.IsInvalid) {
            if ($null -ne $handle) { $handle.Dispose() }
            if ($errorCode -in @(2,3)) { return $false }
            throw "Git attribute source cannot be held without following links (Win32 $errorCode)"
          }
          $record=[pscustomobject]@{ Path=(Join-Path $parent.Path $parts[$i]); Handle=$handle; Label='effective Git attribute source'; DeniesRename=$true }
          if ($last) {
            if (-not [CrgAttributeNeutral.NativeV1]::IsOrdinarySingleLinkFile($handle)) { $handle.Dispose(); throw 'effective Git attribute source is not an ordinary single-link file' }
            $State.CandidateAttributePins.Add($record)
          } else {
            if (-not [CrgAttributeNeutral.NativeV1]::IsOrdinaryDirectory($handle)) { $handle.Dispose(); throw 'effective Git attribute directory is a reparse point' }
            $State.Custody.DirectoryPins.Add($record); $parent=$record
          }
        }
        return $true
      } $State $path
      if ($name -ceq 'GIT_ATTR_GLOBAL') {
        $settings['core.attributesfile']=if ($present) { $path } else { (New-CrgCandidateControl $State $State.Directory 'empty-global-attributes' ([byte[]]@())).Path }
      } else { $disableSystemAttributes=-not $present }
    }
  }
  $configText = Get-CrgCandidateConfigText $State $settings $lfs
  $null = New-CrgCandidateControl $State $gitDir 'config' $utf8.GetBytes($configText)
  $repo = [pscustomobject]@{ GitDir=$gitDir.Path; GitRecord=$gitDir; WorkTree=$State.ProjectContext.Root; Empty=$empty
    ObjectDir=$objects.Path; Objects=$objects; AlternateFile=$alternateFile; Lfs=$lfs; SourceObjectDir=$source.ObjectDir
    Format=$source.ObjectFormat; IndexPath=(Join-Path $gitDir.Path 'index'); IndexRecord=$null; Tree=$null
    OutputDirectories=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    OutputFiles=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    LooseObjects=[Collections.Generic.List[object]]::new(); LfsObjects=[Collections.Generic.List[object]]::new() }
  $State.CandidateRepository = $repo
  $environment = [Collections.Generic.List[string]]::new()
  foreach ($name in @('SYSTEMROOT','WINDIR','COMSPEC','PATHEXT','HOME','USERPROFILE','XDG_CONFIG_HOME','HOMEDRIVE','HOMEPATH','LOCALAPPDATA','APPDATA')) {
    $value = [Environment]::GetEnvironmentVariable($name)
    if ($null -ne $value) { $environment.Add($name+'='+$value) }
  }
  $environment.Add('Path='+[IO.Path]::GetDirectoryName($State.ProjectContext.GitExe))
  foreach ($entry in @(('TEMP='+$State.Directory.Path),('TMP='+$State.Directory.Path),('GIT_INDEX_FILE='+$repo.IndexPath),
    'GIT_CONFIG_NOSYSTEM=1','GIT_CONFIG_GLOBAL=NUL','GIT_NO_REPLACE_OBJECTS=1','GIT_NO_LAZY_FETCH=1','GIT_OPTIONAL_LOCKS=0','GIT_TERMINAL_PROMPT=0')) { $environment.Add($entry) }
  if ($disableSystemAttributes) { $environment.Add('GIT_ATTR_NOSYSTEM=1') }
  $State.EnvironmentEntries = $environment.ToArray()
  # Git 2.56 refreshes an identical source loose object's mtime when a
  # write finds it through an alternate. Only read-tree (without -u) sees
  # the source. All blob and tree writes run against the standalone ODB.
  $alternate = $source.ObjectDir.Replace('\','/')
  if ($alternate.IndexOfAny([char[]]@(';','"',10,13)) -ge 0) { throw 'source alternate cannot be represented in the candidate Git environment' }
  $State.EnvironmentEntries += 'GIT_ALTERNATE_OBJECT_DIRECTORIES='+$alternate
  try {
    $seed = Invoke-CrgOperationGitChild -State $State -Arguments @('read-tree','--no-sparse-checkout',$source.ParentTree)
    if ($seed.ExitCode -ne 0 -or $seed.Bytes.Length -ne 0) { throw 'candidate could not seed the captured parent tree' }
  } finally { $State.EnvironmentEntries = $environment.ToArray() }
  return $repo
}

function Register-CrgCandidateOutput {
  param($State,$Parent,[string]$Leaf,[switch]$Directory)
  $repo = $State.CandidateRepository
  $path = Join-Path $Parent.Path $Leaf
  $records = if ($Directory) { $repo.OutputDirectories } else { $repo.OutputFiles }
  if ($records.ContainsKey($path)) { return $records[$path] }
  $errorCode = 0
  if ($Directory) {
    $handle = [CrgAttributeNeutral.NativeV1]::OpenHeldDirectoryRelative($Parent.Handle,$Leaf,[ref]$errorCode)
    if ($null -eq $handle -or $handle.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinaryDirectory($handle)) {
      if ($null -ne $handle) { $handle.Dispose() }; throw "candidate output directory lost no-follow custody '$path' (Win32 $errorCode)"
    }
    $record = [pscustomobject]@{ Path=$path; Handle=$handle; Label='candidate Git output directory'; DeferredCleanup=$true; CleanupIdentityBridge=$null; CleanupOwner=$null }
    $State.Custody.OwnedDirectories.Add($record)
  } else {
    $handle = [CrgAttributeNeutral.NativeV1]::OpenReadFileRelative($Parent.Handle,$Leaf,[ref]$errorCode)
    if ($null -eq $handle -or $handle.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinarySingleLinkFile($handle)) {
      if ($null -ne $handle) { $handle.Dispose() }; throw "candidate output file lost single-link custody '$path' (Win32 $errorCode)"
    }
    $record = [pscustomobject]@{ Path=$path; Handle=$handle; Label='candidate Git output'; Sha256=$null; Length=0L }
    $State.Custody.ControlFiles.Add($record)
    $actual = & $State.NativeModule { param($Record) Get-CrgOwnedBinaryFileDigest -Record $Record } $record
    $record.Sha256 = $actual.Sha256; $record.Length = $actual.Length
    # Git creates loose objects read-only on Windows. Holding the no-follow
    # single-link identity excludes rename and replacement during cleanup.
    $attributes = [IO.File]::GetAttributes($path)
    if (($attributes -band [IO.FileAttributes]::ReadOnly) -ne 0) { [IO.File]::SetAttributes($path,($attributes -band (-bnot [IO.FileAttributes]::ReadOnly))) }
  }
  $records.Add($path,$record)
  return $record
}

function Complete-CrgCandidateOutputs {
  param($State)
  $repo = $State.CandidateRepository
  if ($null -eq $repo) { return }
  if ($null -ne $State.Session) { throw 'candidate output admission requires a quiescent Git child' }
  foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($repo.Objects.Path)) {
    $name = [IO.Path]::GetFileName($path)
    if ($name -ceq 'info') { continue }
    if ($name -cnotmatch '\A[0-9a-f]{2}\z') { throw "unexpected candidate object directory '$name'" }
    $folder = Register-CrgCandidateOutput $State $repo.Objects $name -Directory
    foreach ($entryPath in [IO.Directory]::EnumerateFileSystemEntries($folder.Path)) {
      $leaf = [IO.Path]::GetFileName($entryPath); $oid = $name+$leaf
      Assert-CrgOperationGitOid -Oid $oid -ObjectFormat $repo.Format
      if (-not $repo.OutputFiles.ContainsKey($entryPath)) {
        $record = Register-CrgCandidateOutput $State $folder $leaf
        $repo.LooseObjects.Add([pscustomobject]@{ Oid=$oid; Path=$record.Path; Length=$record.Length; Sha256=$record.Sha256 })
      }
    }
  }
  if ([IO.File]::Exists($repo.IndexPath)) { $repo.IndexRecord = Register-CrgCandidateOutput $State $repo.GitRecord 'index' }
  # Stock LFS clean installs stock hooks on first use. Its hooksPath points
  # at this owned directory and none of its hook events runs during capture.
  foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($repo.Empty.Path)) {
    $leaf=[IO.Path]::GetFileName($path)
    if ($leaf -cnotmatch '\A(?:pre-push|post-checkout|post-merge|post-commit)\z') { throw "unrecognized candidate hook output '$leaf'" }
    $null=Register-CrgCandidateOutput $State $repo.Empty $leaf
  }
  foreach ($leaf in @('index.lock')) {
    if ([IO.File]::Exists((Join-Path $repo.GitDir $leaf))) { $null = Register-CrgCandidateOutput $State $repo.GitRecord $leaf }
  }
  # Only the stock process owns this subtree. Every step of enumeration opens
  # the immediate child relative to its held ordinary parent before descending.
  $pending = [Collections.Generic.Queue[object]]::new(); $pending.Enqueue($repo.Lfs)
  while ($pending.Count -gt 0) {
    $parent = $pending.Dequeue()
    foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($parent.Path)) {
      $leaf = [IO.Path]::GetFileName($path)
      if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::Directory) {
        $folder = Register-CrgCandidateOutput $State $parent $leaf -Directory; $pending.Enqueue($folder)
      } elseif (-not $repo.OutputFiles.ContainsKey($path)) {
        $record = Register-CrgCandidateOutput $State $parent $leaf
        if ($path.Substring($repo.Lfs.Path.Length+1) -cmatch '\Aobjects\\([a-f0-9]{2})\\([a-f0-9]{2})\\([a-f0-9]{64})\z') {
          $oid = $Matches[3]
          if (-not $oid.StartsWith($Matches[1]+$Matches[2],[StringComparison]::Ordinal) -or $record.Sha256 -cne $oid) { throw 'stock Git LFS payload differs from its object address' }
          $repo.LfsObjects.Add([pscustomobject]@{ Oid=$oid; Sha256=$oid; Path=$path; Length=$record.Length })
        }
      }
    }
  }
}

function Write-CrgCandidateRawBlobs {
  param($State,[object[]]$Entries,[switch]$SetIndex)
  $index = 0
  while ($index -lt $Entries.Count) {
    $hash = [Collections.Generic.List[string]]::new()
    $cache = [Collections.Generic.List[string]]::new()
    $expected = [Text.StringBuilder]::new()
    $bound = 0
    do {
      $entry = $Entries[$index]
      $leaf = 'raw-'+$State.Observations.Count+'-'+$index+'.bin'
      $path = Join-Path $State.Directory.Path $leaf
      $cost = 2*($path.Length+([string]$entry.Path).Length+96)+12
      if ($hash.Count -gt 0 -and $bound+$cost -gt 28000) { break }
      $bound += $cost
      $oid = Get-CrgOperationGitDigest -Bytes $entry.Bytes -ObjectFormat $State.CandidateRepository.Format -ObjectKind blob
      if ($null -ne $entry.PSObject.Properties['Oid'] -and $entry.Oid -cne $oid) { throw 'candidate baseline blob differs from its verified object identity' }
      $record = New-CrgCandidateControl $State $State.Directory $leaf $entry.Bytes
      $hash.Add($record.Path); $null = $expected.Append($oid).Append([char]10)
      if ($SetIndex) { foreach ($value in @('--cacheinfo',$entry.Mode,$oid,$entry.Path)) { $cache.Add($value) } }
      $index++
    } while ($index -lt $Entries.Count -and $hash.Count -lt 60)
    $result = Invoke-CrgOperationGitChild -State $State -Arguments (@('hash-object','-w','--no-filters','--')+$hash.ToArray()) -TimeoutMilliseconds 600000
    if ($result.ExitCode -ne 0 -or -not [string]::Equals([Text.Encoding]::ASCII.GetString($result.Bytes),$expected.ToString(),[StringComparison]::Ordinal)) { throw 'candidate raw blob write failed exact identity verification' }
    if ($SetIndex) {
      $result = Invoke-CrgOperationGitChild -State $State -Arguments (@('update-index','--add')+$cache.ToArray()) -TimeoutMilliseconds 600000
      if ($result.ExitCode -ne 0 -or $result.Bytes.Length -ne 0) { throw 'candidate private index update failed' }
    }
  }
}

function Read-CrgCandidateGitlink {
  param($State,$Selection,[string]$Relative)
  $working = $Selection.WorkingReads
  $root = Join-Path $State.ProjectContext.Root $Relative
  $dotGit = Join-Path $root '.git'
  $reader = Get-CrgOperationGitCommand -Runtime $State.ProjectContext.Runtime -Module paired-operation -Name Open-CrgPairedOperationReads
  $directory = & $reader.Module {
    param($Owner,$Root,$DotGit)
    $readState=Get-CrgOperationReadState -Owner $Owner
    $parent=Get-CrgOperationReadDirectory -State $readState -Path $Root
    $errorCode=0
    $handle=[CrgAttributeNeutral.NativeV1]::OpenReadDirectoryRelative($parent.Handle,'.git',[ref]$errorCode)
    try {
      if ($null -ne $handle -and -not $handle.IsInvalid) {
        if (-not [CrgAttributeNeutral.NativeV1]::IsOrdinaryDirectory($handle)) { throw 'submodule metadata directory is a reparse point' }
        $pin=Get-CrgOperationReadDirectory -State $readState -Path $DotGit
        if (-not [CrgAttributeNeutral.NativeV1]::SameIdentity($handle,$pin.Handle)) { throw 'submodule metadata directory changed at capture' }
        return $true
      }
      if ($errorCode -notin @(2,3,267)) { throw "submodule metadata cannot be classified (Win32 $errorCode)" }
      return $false
    } finally { if ($null -ne $handle) { $handle.Dispose() } }
  } $working $root $dotGit
  $gitDir=$dotGit
  if (-not $directory) {
    $file=& $working.Runtime.ReadFile -Path $dotGit -Maximum 16384 -AllowAbsent
    if (-not $file.Present) { return $null }
    $text=[Text.UTF8Encoding]::new($false,$true).GetString($file.Bytes)
    if ($text -cnotmatch '\Agitdir: ([^\x00-\x1f]+)\r?\n?\z') { throw "gitlink '$Relative' has a malformed Git directory pointer" }
    $target=$Matches[1].Replace('/','\')
    if (-not [IO.Path]::IsPathRooted($target)) { $target=Join-Path $root $target }
    $gitDir=[IO.Path]::GetFullPath($target)
    $modules=(Join-Path $State.ProjectContext.Domains.public.CommonDir 'modules')+'\'
    if (-not $gitDir.StartsWith($modules,[StringComparison]::OrdinalIgnoreCase)) { throw "gitlink '$Relative' points outside the attached submodule database" }
  }
  $admin = & $reader.Module {
    param($Owner,$GitDir)
    Get-CrgOperationReadDirectory -State (Get-CrgOperationReadState -Owner $Owner) -Path $GitDir
  } $working $gitDir
  $commonRecord=& $working.Runtime.ReadFile -Path (Join-Path $admin.Path 'commondir') -Maximum 16384 -AllowAbsent
  $common=$admin.Path
  if ($commonRecord.Present) {
    $text=[Text.UTF8Encoding]::new($false,$true).GetString($commonRecord.Bytes)
    if ($text -cnotmatch '\A([^\x00-\x1f]+)\r?\n?\z') { throw 'submodule common directory pointer is malformed' }
    $target=$Matches[1].Replace('/','\')
    if (-not [IO.Path]::IsPathRooted($target)) { $target=Join-Path $admin.Path $target }
    $common=[IO.Path]::GetFullPath($target)
    $modules=(Join-Path $State.ProjectContext.Domains.public.CommonDir 'modules')+'\'
    if (-not $common.StartsWith($modules,[StringComparison]::OrdinalIgnoreCase) -and -not [string]::Equals($common,$dotGit,[StringComparison]::OrdinalIgnoreCase)) { throw "gitlink '$Relative' uses an external common directory" }
  }
  foreach ($path in @((Join-Path $admin.Path 'HEAD'),(Join-Path $common 'config'))) {
    $null=& $working.Runtime.ReadFile -Path $path -Maximum 1048576
  }
  foreach ($leaf in @('alternates','http-alternates')) {
    $file=& $working.Runtime.ReadFile -Path (Join-Path $common ('objects/info/'+$leaf)) -Maximum 65536 -AllowAbsent
    if ($file.Present) { throw "gitlink '$Relative' uses an additional object database" }
  }
  $prefix=@(('--git-dir='+$admin.Path),('--work-tree='+$root))
  $oid=Get-CrgOperationGitLine -Result (Invoke-CrgOperationGitChild -State $State -Arguments ($prefix+@('rev-parse','--verify','--end-of-options','HEAD^{commit}')))
  Assert-CrgOperationGitOid -Oid $oid -ObjectFormat $State.CandidateRepository.Format
  $commit=Invoke-CrgOperationGitChild -State $State -Arguments ($prefix+@('cat-file','commit',$oid)) -Maximum 2097152
  if ($commit.ExitCode -ne 0 -or (Get-CrgOperationGitDigest -Bytes $commit.Bytes -ObjectFormat $State.CandidateRepository.Format) -cne $oid) { throw 'submodule HEAD differs from the captured raw commit' }
  return $oid
}

function Set-CrgCandidatePublicEntries {
  param($State,$Selection)
  $paths = $Selection.PublicPaths
  Assert-CrgOperationGitLiteralPaths -Runtime $State.ProjectContext.Runtime -Paths $paths
  Assert-CrgOperationGitLiteralPaths -Runtime $State.ProjectContext.Runtime -Paths $Selection.PublicRemovedPaths
  Assert-CrgOperationGitLiteralPaths -Runtime $State.ProjectContext.Runtime -Paths $Selection.PrivateExclusions
  if ($Selection.PublicRemovedPaths.Count) { Remove-CrgOperationGitIndexPaths $State $Selection.PublicRemovedPaths }
  if ($paths.Count -eq 0) { return }
  if ($Selection.PublicEntries.Count -ne $paths.Count -or $Selection.PrivateExclusions.Count -eq 0) { throw 'candidate public paths lack exact kinds or private exclusions' }
  $excluded = [Collections.Generic.HashSet[string]]::new([string[]]$Selection.PrivateExclusions,[StringComparer]::OrdinalIgnoreCase)
  $regular = [Collections.Generic.List[string]]::new()
  $attributes = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $needed = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  for ($index=0; $index -lt $paths.Count; $index++) {
    $path=$paths[$index]; $entry=$Selection.PublicEntries[$index]
    if (-not [string]::Equals($entry.Path,$path,[StringComparison]::Ordinal)) { throw 'candidate public path kind is not bound to the selected path' }
    $prefix=$path
    while ($true) {
      if ($excluded.Contains($prefix)) { throw "candidate public path '$path' is privately reserved" }
      $last=$prefix.LastIndexOf([char]'/')
      if ($last -lt 0) { break }
      $prefix=$prefix.Substring(0,$last); $null=$attributes.Add($prefix+'/.gitattributes')
    }
    if ($entry.Kind -ceq 'directory' -and $entry.Mode -ceq '160000') {
      $oid=Read-CrgCandidateGitlink $State $Selection $path
      if ($null -ne $oid) {
        $result=Invoke-CrgOperationGitChild -State $State -Arguments @('update-index','--add','--cacheinfo','160000',$oid,$path)
        if ($result.ExitCode -ne 0 -or $result.Bytes.Length -ne 0) { throw "candidate gitlink update failed for '$path'" }
      }
      # Ordinary add preserves the parent gitlink for a deinitialized folder
      # with no nested Git directory, even if ordinary files occupy the folder.
      continue
    }
    if ($entry.Kind -cne 'file' -or $entry.Mode -cnotmatch '\A100(?:644|755)\z') { throw 'candidate public selection contains a nonregular path' }
    $regular.Add($path); $null=$needed.Add($path)
  }
  if ($regular.Count -eq 0) { return }
  $null = $attributes.Add('.gitattributes')
  $fallback = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($path in $attributes) {
    $record = & $Selection.WorkingReads.Runtime.ReadFile -Path (Join-Path $State.ProjectContext.Root $path) -Maximum 16777216 -AllowAbsent
    if (-not $record.Present) { $null = $fallback.Add($path) }
  }
  # The index EOL field uses Git's binary/CRLF classifier. Only crlf and
  # mixed keep text=auto from converting a selected worktree file. The
  # formatter requests no working-tree statistics or object writes.
  $old = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  $classify = [Collections.Generic.List[string]]::new()
  foreach ($entry in $Selection.GoverningSource.PublicEntries) {
    if ($entry.Mode -cnotmatch '\A100(?:644|755)\z') { continue }
    if ($fallback.Contains($entry.Path)) { $old.Add($entry.Path,$entry) }
    elseif ($needed.Contains($entry.Path)) { $old.Add($entry.Path,$entry); $classify.Add($entry.Path) }
  }
  $wanted = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($path in $fallback) { if ($old.ContainsKey($path)) { $null=$wanted.Add($old[$path].Oid) } }
  if ($classify.Count) {
    $saved=$State.EnvironmentEntries
    $State.EnvironmentEntries=$saved+('GIT_ALTERNATE_OBJECT_DIRECTORIES='+$State.CandidateRepository.SourceObjectDir.Replace('\','/'))
    try {
      foreach ($batch in (Get-CrgOperationGitLiteralBatches $classify.ToArray())) {
        $result=Invoke-CrgOperationGitChild -State $State -Arguments (@('--literal-pathspecs','ls-files','-z','--format=%(eolinfo:index)%x09%(objectname)%x09%(path)','--')+$batch) -Maximum $script:CrgGitInventoryMaximumBytes -TimeoutMilliseconds 120000
        if ($result.ExitCode -ne 0 -or $result.Bytes.Length -eq 0 -or $result.Bytes[-1] -ne 0) { throw 'candidate baseline EOL inventory is incomplete' }
        $rows=[Text.UTF8Encoding]::new($false,$true).GetString($result.Bytes,0,$result.Bytes.Length-1).Split([char]0)
        $pending=[Collections.Generic.HashSet[string]]::new([string[]]$batch,[StringComparer]::Ordinal)
        foreach ($row in $rows) {
          if ($row -cnotmatch '\A(lf|crlf|mixed|none|-text)\t([0-9a-f]+)\t([^\x00-\x1f]+)\z') { throw 'candidate baseline EOL inventory contains an invalid row' }
          $kind=$Matches[1]; $oid=$Matches[2]; $path=$Matches[3]
          if (-not $pending.Remove($path) -or -not [string]::Equals($old[$path].Oid,$oid,[StringComparison]::Ordinal)) { throw 'candidate EOL classification differs from the captured parent' }
          if ($kind -ceq 'crlf' -or $kind -ceq 'mixed') { $null=$wanted.Add($oid) }
        }
        if ($pending.Count) { throw 'candidate baseline EOL classification omitted a selected entry' }
      }
    } finally { $State.EnvironmentEntries=$saved }
  }
  $read = Get-CrgOperationGitCommand -Runtime $State.ProjectContext.Runtime -Module central-context -Name Read-CrgCentralObjectBatch
  $requests = [Collections.Generic.List[object]]::new()
  foreach ($oid in $wanted) {
    $requests.Add([pscustomobject]@{ Oid=$oid; Type='blob'; Maximum=[int]::MaxValue })
    if ($requests.Count -ge 32) {
      $data = & $read -ProjectContext $State.ProjectContext -Domain public -Requests $requests.ToArray()
      Write-CrgCandidateRawBlobs $State @(foreach ($key in $data.get_Keys()) { [pscustomobject]@{ Oid=$key; Path=''; Bytes=$data[$key] } })
      $requests.Clear()
    }
  }
  if ($requests.Count -gt 0) {
    $data = & $read -ProjectContext $State.ProjectContext -Domain public -Requests $requests.ToArray()
    Write-CrgCandidateRawBlobs $State @(foreach ($key in $data.get_Keys()) { [pscustomobject]@{ Oid=$key; Path=''; Bytes=$data[$key] } })
  }
  $specs = [Text.UTF8Encoding]::new($false,$true).GetBytes(($regular.ToArray() -join [char]0)+[char]0)
  $record = New-CrgCandidateControl $State $State.Directory 'selected-paths' $specs
  # Nested Git calls made by the pinned LFS clean process see only these
  # explicit selectors. Both Git and LFS can read the selected held leaves
  # directly; neither receives the author's index, Git dir or object store.
  $environment=$State.EnvironmentEntries
  $repo=$State.CandidateRepository
  if ($null -ne $State.LfsExecutable) {
    $null=& $Selection.WorkingReads.Runtime.ReadFile -Path (Join-Path $State.ProjectContext.Root '.lfsconfig') -Maximum 16777216 -AllowAbsent
  }
  $State.EnvironmentEntries=$environment+@( ('GIT_DIR='+$repo.GitDir),('GIT_COMMON_DIR='+$repo.GitDir),('GIT_WORK_TREE='+$repo.WorkTree),
    ('GIT_OBJECT_DIRECTORY='+$repo.ObjectDir),'GIT_CONFIG_COUNT=2','GIT_CONFIG_KEY_0=core.hooksPath',('GIT_CONFIG_VALUE_0='+$repo.Empty.Path),
    'GIT_CONFIG_KEY_1=lfs.storage',('GIT_CONFIG_VALUE_1='+$repo.Lfs.Path))
  try {
    $result = Invoke-CrgOperationGitChild -State $State -Arguments @('--literal-pathspecs','add','--force',('--pathspec-from-file='+$record.Path),'--pathspec-file-nul') -Maximum 1048576 -TimeoutMilliseconds 600000
  } finally { $State.EnvironmentEntries=$environment }
  if ($result.ExitCode -ne 0) { throw ('candidate public normalization failed: '+[Text.UTF8Encoding]::new($false,$false).GetString($result.Bytes)) }
  $updated = Read-CrgOperationGitStagedLiteralMap -State $State -Paths $regular.ToArray()
  foreach ($path in $regular) { if (-not $updated.ContainsKey($path)) { throw "candidate normalization omitted '$path'" } }
}

function Close-CrgCandidateStates {
  param($States)
  foreach ($state in $States.Values) {
    if ($null -ne $state.Session) {
      # The normal close owns the stop/quiescence decision. Do not inspect
      # output names while a Git child can still create or replace them.
      $result = @(& $state.Commands['Stop-CrgPairedReviewProcess'] -Session $state.Session -TimeoutMilliseconds 60000)
      if ($result.Count -ne 1 -or -not $result[0].Quiescent -or $null -ne $result[0].Error) { throw 'candidate child cleanup is unconfirmed' }
      $result = @(& $state.Commands['Close-CrgPairedReviewProcess'] -Session $state.Session)
      if ($result.Count -ne 1 -or -not $result[0].Closed -or -not $result[0].Quiescent -or $null -ne $result[0].Error) { throw 'candidate child close is unconfirmed' }
      $state.Session=$null
    }
    if (-not $state.Closed) {
      Complete-CrgCandidateOutputs $state
      Close-CrgOperationGitState -State $state
    }
  }
}

function Open-CrgPairedWorktreeCandidate {
  [CmdletBinding()]
  param([Parameter(Mandatory=$true)]$ProjectContext,[Parameter(Mandatory=$true)]$OperationLock,[Parameter(Mandatory=$true)]$Selection)
  if ($null -eq $Selection.WorkingReads -or $Selection.WorkingReads.Runtime.ReadFile -isnot [scriptblock] -or
      -not [string]::Equals($Selection.GoverningSource.PublicTreeOid,$ProjectContext.Domains.public.ParentTree,[StringComparison]::Ordinal) -or
      -not [string]::Equals($Selection.GoverningSource.PrivateTreeOid,$ProjectContext.Domains.private.ParentTree,[StringComparison]::Ordinal)) { throw 'candidate requires selection from the captured attached parents' }
  $assertReads = Get-CrgOperationGitCommand -Runtime $ProjectContext.Runtime -Module paired-operation -Name Assert-CrgPairedOperationReads
  & $assertReads -Owner $Selection.WorkingReads
  $states = @{}; $domains=@{}
  try {
    $normalizePublic=$false
    foreach ($entry in $Selection.PublicEntries) {
      if ([string]::Equals($entry.Kind,'file',[StringComparison]::Ordinal)) { $normalizePublic=$true; break }
    }
    foreach ($name in @('private','public')) {
      $state = Open-CrgOperationGitState -ProjectContext $ProjectContext -OperationLock $OperationLock -Domain $name -ReviewRead
      $states.Add($name,$state)
      $repo = New-CrgCandidateRepository $state -NormalizePublicFiles:($name -ceq 'public' -and $normalizePublic)
      if ($name -ceq 'private') {
        Assert-CrgOperationGitLiteralPaths -Runtime $ProjectContext.Runtime -Paths @($Selection.PrivateEntries | ForEach-Object { $_.Path })
        $remove = [Collections.Generic.List[string]]::new(); $add = [Collections.Generic.List[object]]::new()
        foreach ($entry in $Selection.PrivateEntries) {
          if ($entry.Mode -ceq '0' -and $null -eq $entry.Bytes) { $remove.Add($entry.Path) }
          elseif ($entry.Mode -cmatch '\A100(?:644|755)\z' -and $entry.Bytes -is [byte[]] -and $entry.Bytes.Length -le 16777216) { $add.Add($entry) }
          else { throw 'candidate private entry is not a raw regular leaf or explicit removal' }
        }
        if ($remove.Count) { Remove-CrgOperationGitIndexPaths $state $remove.ToArray() }
        Write-CrgCandidateRawBlobs $state $add.ToArray() -SetIndex
      } else { Set-CrgCandidatePublicEntries $state $Selection }
      $repo.Tree = Get-CrgOperationGitLine -Result (Invoke-CrgOperationGitChild -State $state -Arguments @('write-tree','--missing-ok') -TimeoutMilliseconds 600000)
      Assert-CrgOperationGitOid -Oid $repo.Tree -ObjectFormat $repo.Format
      Complete-CrgCandidateOutputs $state
      if ($null -eq $repo.IndexRecord) { throw 'candidate Git index is absent after tree capture' }
      $source = $ProjectContext.Domains[$name]
      # Readers now need both unchanged parent objects and this overlay. From
      # this point onward the candidate repository has no writable Git child.
      $alternate=$source.ObjectDir.Replace('\','/')+[char]10
      $code=0
      if (-not [CrgAttributeNeutral.NativeV1]::WriteUtf8Exact($repo.AlternateFile.Handle,$alternate,[ref]$code) -or
          -not [string]::Equals([CrgAttributeNeutral.NativeV1]::ReadUtf8Exact($repo.AlternateFile.Handle,[ref]$code),$alternate,[StringComparison]::Ordinal)) { throw 'candidate object read source could not be sealed' }
      $domain = [pscustomobject]@{ GitDir=$repo.GitDir; CommonDir=$repo.GitDir; ObjectDir=$repo.ObjectDir; SourceObjectDir=$source.ObjectDir
        Parent=$source.Parent; ParentTree=$source.ParentTree; Tree=$repo.Tree; ObjectFormat=$repo.Format; Ref=$source.Ref; IndexPath=$repo.IndexPath
        IndexSha256=$repo.IndexRecord.Sha256; LooseObjects=@($repo.LooseObjects | ForEach-Object { $_.PSObject.Copy() })
        LfsObjects=@($repo.LfsObjects | ForEach-Object { $_.PSObject.Copy() }) }
      $domains.Add($name,$domain)
    }
    & $assertReads -Owner $Selection.WorkingReads
    $token = [pscustomobject]@{ ProjectContext=$ProjectContext; Root=$states.private.Directory.Path; Domains=$domains }
    $script:CrgWorktreeCandidates.Add($token,[pscustomobject]@{ States=$states; ProjectContext=$ProjectContext })
    return $token
  } catch {
    try { Close-CrgCandidateStates $states }
    catch {
      $_.Exception.Data['CrgPairedGitOperationState']=$states
      foreach ($state in $states.Values) { if ($null -ne $state.Session) { $_.Exception.Data['CrgPairedProcessSession']=$state.Session; break } }
      throw
    }
    throw
  }
}

function Assert-CrgPairedWorktreeCandidate {
  [CmdletBinding()]
  param([Parameter(Mandatory=$true)]$Candidate)
  $owner=$null
  if (-not $script:CrgWorktreeCandidates.TryGetValue($Candidate,[ref]$owner) -or
      -not [object]::ReferenceEquals($Candidate.ProjectContext,$owner.ProjectContext) -or
      -not [string]::Equals($Candidate.Root,$owner.States.private.Directory.Path,[StringComparison]::Ordinal) -or
      $Candidate.Domains -isnot [Collections.IDictionary] -or $Candidate.Domains.Count -ne 2) { throw 'worktree candidate owner is absent or changed' }
  foreach ($name in @('public','private')) {
    $state=$owner.States[$name]; $repo=$state.CandidateRepository; $source=$owner.ProjectContext.Domains[$name]; $view=$Candidate.Domains[$name]
    Assert-CrgOperationGitState -State $state
    $expected=@{ GitDir=$repo.GitDir; CommonDir=$repo.GitDir; ObjectDir=$repo.ObjectDir; SourceObjectDir=$repo.SourceObjectDir; Parent=$source.Parent
      ParentTree=$source.ParentTree; Tree=$repo.Tree; ObjectFormat=$repo.Format; Ref=$source.Ref; IndexPath=$repo.IndexPath; IndexSha256=$repo.IndexRecord.Sha256 }
    foreach ($key in $expected.Keys) {
      if (-not [string]::Equals($view.$key,$expected[$key],[StringComparison]::Ordinal)) { throw "candidate $name $key changed after capture" }
    }
    foreach ($kind in @('LooseObjects','LfsObjects')) {
      if ($view.$kind -isnot [object[]] -or $view.$kind.Length -ne $repo.$kind.Count) { throw 'candidate object inventory changed after capture' }
      for ($i=0;$i -lt $view.$kind.Length;$i++) {
        $entry=$view.$kind[$i]; $record=$repo.OutputFiles[$repo.$kind[$i].Path]
        if (-not [string]::Equals($entry.Path,$record.Path,[StringComparison]::Ordinal) -or $entry.Length -ne $record.Length -or
            -not [string]::Equals($entry.Sha256,$record.Sha256,[StringComparison]::Ordinal)) { throw 'candidate output identity changed after capture' }
        $oid=if ($kind -ceq 'LfsObjects') { $record.Sha256 } else { [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($record.Path))+[IO.Path]::GetFileName($record.Path) }
        if (-not [string]::Equals($entry.Oid,$oid,[StringComparison]::Ordinal)) { throw 'candidate object address changed after capture' }
      }
    }
  }
}

function Close-CrgPairedWorktreeCandidate {
  [CmdletBinding()]
  param([Parameter(Mandatory=$true)]$Candidate)
  $owner=$null
  if (-not $script:CrgWorktreeCandidates.TryGetValue($Candidate,[ref]$owner)) { throw 'candidate has no active owner' }
  try { Close-CrgCandidateStates $owner.States }
  catch { $_.Exception.Data['CrgPairedWorktreeCandidate']=$Candidate; throw }
  $null=$script:CrgWorktreeCandidates.Remove($Candidate)
}

Export-ModuleMember -Function Open-CrgPairedWorktreeCandidate, Assert-CrgPairedWorktreeCandidate, Close-CrgPairedWorktreeCandidate

$script:CrgWorktreeInventories = [Collections.Generic.Dictionary[object,object]]::new()

function Initialize-CrgWorktreeInventoryDomain {
  param($State)
  $source=$State.ProjectContext.Domains[$State.Domain]
  Assert-CrgOperationGitNamespace -State $State
  $directory=New-CrgCandidateDirectory $State $State.Directory 'inventory'
  $copied=& $State.ProjectContext.Runtime.ReadFile -Path $source.IndexPath -Maximum 67108864
  $null=New-CrgCandidateControl $State $directory 'index' $copied.Bytes
  foreach ($file in @('HEAD','config.worktree','info/sparse-checkout')) {
    $sourceFile=& $State.ProjectContext.Runtime.ReadFile -Path (Join-Path $source.GitDir $file) -Maximum 16777216 -AllowAbsent
    if (-not $sourceFile.Present) { if ($file -ceq 'HEAD') { throw 'inventory requires the captured Git HEAD' }; continue }
    if ($file -ceq 'info/sparse-checkout') {
      $info=New-CrgCandidateDirectory $State $directory 'info'
      $null=New-CrgCandidateControl $State $info 'sparse-checkout' $sourceFile.Bytes
    } else { $null=New-CrgCandidateControl $State $directory $file $sourceFile.Bytes }
  }
  # Conditional config includes depend on the original Git directory. Freeze
  # effective listing options there before attaching the scratch gitdir to the
  # real common directory for info/exclude, sparse trees and ordinary objects.
  $settingsPattern='^core\.(excludesfile|ignorecase|filemode|symlinks|precomposeunicode|sparsecheckout|sparsecheckoutcone|untrackedcache|ignorestat|checkstat|trustctime|longpaths)$'
  $settings=Invoke-CrgOperationGitChild -State $State -Arguments @('config','--null','--get-regexp',$settingsPattern) -Maximum 1048576
  if ($settings.ExitCode -eq 0) {
    if ($settings.Bytes.Length -eq 0 -or $settings.Bytes[-1] -ne 0) { throw 'inventory settings are incomplete' }
    $rows=[Text.UTF8Encoding]::new($false,$true).GetString($settings.Bytes,0,$settings.Bytes.Length-1).Split([char]0)
    foreach ($row in $rows) {
      $split=$row.IndexOf([char]10)
      $key=if ($split -ge 0) { $row.Substring(0,$split) } else { $row }
      $value=if ($split -ge 0) { $row.Substring($split+1) } else { 'true' }
      if ($key -cnotmatch $settingsPattern) { throw 'inventory received an unexpected Git setting' }
      $State.InventorySettings+=@('-c',($key+'='+$value))
    }
  } elseif ($settings.ExitCode -ne 1 -or $settings.Bytes.Length -ne 0) { throw 'effective inventory configuration is unavailable' }
  $State.InventoryGitDir=$directory.Path
  $State.EnvironmentEntries=@($State.EnvironmentEntries | Where-Object { $_ -inotmatch '\AGIT_INDEX_FILE=' })+
    @(('GIT_COMMON_DIR='+$source.CommonDir),('GIT_INDEX_FILE='+(Join-Path $directory.Path 'index')))
  # With splitIndex=false Git suppresses the result even after reading a
  # real backing. With true, a plain index can report the zero placeholder.
  $probe=@('-c','core.splitIndex=true','rev-parse','--path-format=absolute','--shared-index-path')
  $result=Invoke-CrgOperationGitChild -State $State -Arguments $probe
  $utf8=[Text.UTF8Encoding]::new($false,$true)
  $text=$utf8.GetString($result.Bytes)
  if ($result.ExitCode -eq 0 -and ($text.Length -eq 0 -or [string]::Equals($text,"`n",[StringComparison]::Ordinal))) { return }
  $width=if ($source.ObjectFormat -ceq 'sha256') { 64 } else { 40 }
  $zero=(Join-Path $directory.Path ('sharedindex.'+('0'*$width)))+"`n"
  if ($result.ExitCode -eq 0 -and [string]::Equals($text.Replace('/','\'),$zero,[StringComparison]::Ordinal)) { return }
  # Ask Git to decode its own index format with BOTH search directories
  # confined to scratch. Discover only the missing exact backing identity.
  # Never ask rev-parse on the author's index: like ls-files it freshens the
  # real backing mtime, even with optional locks disabled (Git 2.56).
  $pattern='\Afatal: '+[regex]::Escape($directory.Path.Replace('\','/'))+'/(sharedindex\.[0-9a-f]{'+$width+'}): index file open failed: No such file or directory\r?\n\z'
  $names=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  if ($result.ExitCode -eq 128 -and $text.Replace('\','/') -cmatch $pattern) { $null=$names.Add($Matches[1]) }
  elseif ($result.ExitCode -ne 0) {
    # Other supported Git builds may phrase a missing-file error differently.
    # Copy only canonical OID names also present as possible link-extension
    # identities in the captured bytes. A fresh native probe decides which
    # backing (if any) the actual index requires.
    $latin=[Text.Encoding]::GetEncoding(28591).GetString($copied.Bytes)
    $offset=0
    while (($offset=$latin.IndexOf('link',$offset,[StringComparison]::Ordinal)) -ge 0) {
      if ($offset+8+$width/2 -le $copied.Bytes.Length) {
        $oid=[BitConverter]::ToString($copied.Bytes,$offset+8,([int]($width/2))).Replace('-','').ToLowerInvariant()
        if ($oid -cnotmatch '\A0+\z') { $null=$names.Add('sharedindex.'+$oid) }
      }
      $offset++
    }
  } else { throw 'plain inventory unexpectedly resolved a shared index before the backing copy' }
  $found=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($leaf in $names) {
    # Git first tries the original gitdir, then the directory of the fixed
    # index (the public worktree metadata for the paired private index).
    $path=Join-Path $source.GitDir $leaf
    $backing=& $State.ProjectContext.Runtime.ReadFile -Path $path -Maximum 67108864 -AllowAbsent
    $other=Join-Path ([IO.Path]::GetDirectoryName($source.IndexPath)) $leaf
    if (-not $backing.Present -and -not [string]::Equals($other,$path,[StringComparison]::OrdinalIgnoreCase)) {
      $backing=& $State.ProjectContext.Runtime.ReadFile -Path $other -Maximum 67108864 -AllowAbsent
    }
    if (-not $backing.Present) { continue }
    $null=New-CrgCandidateControl $State $directory $leaf $backing.Bytes
    $null=$found.Add((Join-Path $directory.Path $leaf))
  }
  $line=(Get-CrgOperationGitLine -Result (Invoke-CrgOperationGitChild -State $State -Arguments $probe)).Replace('/','\')
  if (-not $found.Contains($line)) { throw 'split inventory could not confirm its exact owned backing file' }
}

function Open-CrgPairedWorktreeInventory {
  [CmdletBinding()]
  param([Parameter(Mandatory=$true)]$ProjectContext,[Parameter(Mandatory=$true)]$OperationLock)
  if ($script:CrgWorktreeInventories.ContainsKey($OperationLock)) { throw 'review inventory already belongs to this operation' }
  $token=[pscustomobject]@{ OperationLock=$OperationLock }
  $owner=[pscustomobject]@{ Token=$token; Project=$ProjectContext; States=@{} }
  $script:CrgWorktreeInventories.Add($OperationLock,$owner)
  return $token
}

function Get-CrgPairedGitWorktreeInventory {
  [CmdletBinding()]
  param([Parameter(Mandatory=$true)]$ProjectContext,[Parameter(Mandatory=$true)]$OperationLock,
    [Parameter(Mandatory=$true)][ValidatePattern('\A(?:public|private)\z',Options='None')][string]$Domain,
    [Parameter(Mandatory=$true)][ValidatePattern('\A(?:Tracked|Untracked|Ignored|PublicInventory)\z',Options='None')][string]$Kind,
    [AllowEmptyCollection()][string[]]$Paths=@())
  $owner=$null
  if (-not $script:CrgWorktreeInventories.TryGetValue($OperationLock,[ref]$owner) -or -not [object]::ReferenceEquals($ProjectContext,$owner.Project)) { throw 'review inventory needs the original project and operation owners' }
  Assert-CrgOperationGitInventoryRequest $ProjectContext $Domain $Kind $Paths
  if (-not $owner.States.ContainsKey($Domain)) {
    $state=Open-CrgOperationGitState -ProjectContext $ProjectContext -OperationLock $OperationLock -Domain $Domain -ReviewRead
    $owner.States.Add($Domain,$state)
    Initialize-CrgWorktreeInventoryDomain $state
  }
  return Read-CrgOperationGitStageInventory -State $owner.States[$Domain] -Kind $Kind -Paths $Paths
}

function Close-CrgPairedWorktreeInventory {
  [CmdletBinding()]
  param([Parameter(Mandatory=$true)]$Inventory)
  $owner=$null
  if (-not $script:CrgWorktreeInventories.TryGetValue($Inventory.OperationLock,[ref]$owner) -or -not [object]::ReferenceEquals($Inventory,$owner.Token)) { throw 'review inventory owner is absent' }
  try { foreach ($state in $owner.States.Values) { if (-not $state.Closed) { Close-CrgOperationGitState -State $state } } }
  catch { $_.Exception.Data['CrgPairedWorktreeInventory']=$Inventory; throw }
  $null=$script:CrgWorktreeInventories.Remove($Inventory.OperationLock)
}

Export-ModuleMember -Function Open-CrgPairedWorktreeInventory, Get-CrgPairedGitWorktreeInventory, Close-CrgPairedWorktreeInventory
