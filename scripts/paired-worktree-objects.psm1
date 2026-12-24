# Installs the immutable objects of a candidate that the publication
# coordinator still holds. The objects stay unreferenced until a landing, which
# needs the current PASS.

function Open-CrgWorktreeFanout {
  param($Parent, [string]$Leaf, $Pins)
  $path = Join-Path $Parent.Path $Leaf
  if ($Pins.ContainsKey($path)) { return $Pins[$path] }
  $errorCode = 0
  $handle = [CrgAttributeNeutral.NativeV1]::OpenHeldDirectoryRelative($Parent.Handle, $Leaf, [ref]$errorCode)
  if (($null -eq $handle -or $handle.IsInvalid) -and $errorCode -eq 2) {
    if ($null -ne $handle) { $handle.Dispose() }
    $handle = [CrgAttributeNeutral.NativeV1]::CreatePersistentDirectoryRelative($Parent.Handle, $Leaf, [ref]$errorCode)
    if (($null -eq $handle -or $handle.IsInvalid) -and $errorCode -in @(80, 183)) {
      if ($null -ne $handle) { $handle.Dispose() }
      $handle = [CrgAttributeNeutral.NativeV1]::OpenHeldDirectoryRelative($Parent.Handle, $Leaf, [ref]$errorCode)
    }
  }
  if ($null -eq $handle -or $handle.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinaryDirectory($handle)) {
    if ($null -ne $handle) { $handle.Dispose() }
    throw "object directory '$path' cannot be held as an ordinary directory (Win32 error $errorCode)"
  }
  $record = [pscustomobject]@{ Handle = $handle; Path = $path }
  $Pins.Add($path, $record)
  return $record
}

function Copy-CrgWorktreeObjectBytes {
  param($Source, $Target)
  # The streams borrow the capture and create-new handles. Reopening either
  # pathname would lose the ownership established at admission or creation.
  $readRef = $false; $writeRef = $false
  $readHandle = $null; $writeHandle = $null; $reader = $null; $writer = $null
  try {
    $Source.Handle.DangerousAddRef([ref]$readRef)
    $readHandle = [Microsoft.Win32.SafeHandles.SafeFileHandle]::new($Source.Handle.DangerousGetHandle(), $false)
    $Target.DangerousAddRef([ref]$writeRef)
    $writeHandle = [Microsoft.Win32.SafeHandles.SafeFileHandle]::new($Target.DangerousGetHandle(), $false)
    $reader = [IO.FileStream]::new($readHandle, [IO.FileAccess]::Read, 65536, $false)
    $writer = [IO.FileStream]::new($writeHandle, [IO.FileAccess]::ReadWrite, 65536, $false)
    if ($reader.Length -ne $Source.Length -or $writer.Length -ne 0) { throw 'object copy lost its captured or create-new extent' }
    $reader.Position = 0
    $reader.CopyTo($writer, 65536)
    $writer.Flush($true)
  } finally {
    if ($null -ne $writer) { $writer.Dispose() }
    if ($null -ne $reader) { $reader.Dispose() }
    if ($null -ne $writeHandle) { $writeHandle.Dispose() }
    if ($null -ne $readHandle) { $readHandle.Dispose() }
    if ($writeRef) { $Target.DangerousRelease() }
    if ($readRef) { $Source.Handle.DangerousRelease() }
  }
}

function Test-CrgExistingWorktreeObject {
  param($Parent, [string]$Leaf, $Source, $Digest, [switch]$Media)
  $errorCode = 0
  $old = [CrgAttributeNeutral.NativeV1]::OpenReadFileRelative($Parent.Handle, $Leaf, [ref]$errorCode)
  try {
    if ($null -eq $old -or $old.IsInvalid) {
      if ($errorCode -eq 2) { return $false }
      throw "existing object '$Leaf' could not be inspected (Win32 error $errorCode)"
    }
    # A stored object can have several names: a local clone, and Git LFS with a
    # local remote, link the file instead of copying it. The content decides.
    if (-not [CrgAttributeNeutral.NativeV1]::IsOrdinaryFile($old)) { throw "existing object '$Leaf' is a link or not an ordinary file" }
    if ($Media) {
      $actual = & $Digest -Record @{ Handle = $old }
      if ($actual.Length -ne $Source.Length -or -not [StringComparer]::Ordinal.Equals($actual.Sha256, $Source.Sha256)) {
        throw "existing Git LFS object '$Leaf' differs from the reviewed media"
      }
    }
    # Git permits multiple encodings of one loose object. Mandatory retention
    # authenticates the live Git contents by raw object ID before either ref.
    return $true
  } finally { if ($null -ne $old) { $old.Dispose() } }
}

function Publish-CrgWorktreeObjectFile {
  param($Parent, [string]$Leaf, $Source, $Digest, [switch]$Media)
  if (-not [CrgAttributeNeutral.NativeV1]::IsOrdinarySingleLinkFile($Source.Handle)) { throw 'object source lost its held single-link identity' }
  if (Test-CrgExistingWorktreeObject $Parent $Leaf $Source $Digest -Media:$Media) { return }
  $temporary = '.crg-object-' + [guid]::NewGuid().ToString('N')
  $errorCode = 0; $published = $false
  $created = [CrgAttributeNeutral.NativeV1]::CreatePublicationFileRelative($Parent.Handle, $temporary, [ref]$errorCode)
  try {
    if ($null -eq $created -or $created.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinarySingleLinkFile($created)) { throw "object staging file refused (Win32 error $errorCode)" }
    Copy-CrgWorktreeObjectBytes $Source $created
    $actual = & $Digest -Record @{ Handle = $created }
    if ($actual.Length -ne $Source.Length -or -not [StringComparer]::Ordinal.Equals($actual.Sha256, $Source.Sha256)) { throw 'durable object bytes differ from the captured source' }
    if (-not [CrgAttributeNeutral.NativeV1]::RenamePublicationFileRelative($created, $Parent.Handle, $Leaf, [ref]$errorCode)) {
      if ($errorCode -in @(80, 183) -and (Test-CrgExistingWorktreeObject $Parent $Leaf $Source $Digest -Media:$Media)) { return }
      throw "no-replace object publication failed for '$Leaf' (Win32 error $errorCode)"
    }
    $published = $true
    if (-not [CrgAttributeNeutral.NativeV1]::PathNamesExactHandle((Join-Path $Parent.Path $Leaf), $created, $false, [ref]$errorCode)) { throw "published object '$Leaf' lost exact identity" }
  } finally {
    if ($null -ne $created) {
      try {
        if (-not $published -and -not $created.IsInvalid -and -not [CrgAttributeNeutral.NativeV1]::DeleteHeldExact($created, $false, [ref]$errorCode)) {
          throw "object staging file '$(Join-Path $Parent.Path $temporary)' could not be released (Win32 error $errorCode)"
        }
      } finally { $created.Dispose() }
    }
  }
}

function Assert-CrgWorktreeLfsStorage {
  param($Git, $State, $GitDir)
  # Stock Git LFS reads lfs.storage from effective Git configuration. Relative
  # storage is rooted at the common Git directory unless a linked worktree has
  # a separate objects directory. The latter and external stores lack the
  # admitted common-directory authority. "git lfs env" can itself mkdir there.
  $selected = $State.ProjectContext.Domains.public
  if (-not [StringComparer]::Ordinal.Equals($GitDir.Path, $selected.CommonDir)) {
    $errorCode = 0
    $probe = [CrgAttributeNeutral.NativeV1]::OpenHeldDirectoryRelative($GitDir.Handle, 'objects', [ref]$errorCode)
    try {
      if (($null -ne $probe -and -not $probe.IsInvalid) -or $errorCode -ne 2) { throw 'linked worktree has an ambiguous Git LFS storage root' }
    } finally { if ($null -ne $probe) { $probe.Dispose() } }
  }
  $result = & $Git { param($State) Invoke-CrgOperationGitChild -State $State -Arguments @('config','--null','--get','lfs.storage') -Maximum 65536 } $State
  if ($result.ExitCode -eq 1 -and $result.Bytes.Length -eq 0) { return }
  $value = [Text.UTF8Encoding]::new($false, $true).GetString($result.Bytes)
  if ($result.ExitCode -ne 0 -or $value -cnotmatch '\A[^\x00-\x1f\x7f]*\x00\z') { throw 'effective Git LFS storage is unavailable or ambiguous' }
  $value = $value.Substring(0, $value.Length - 1).Replace('/', '\')
  if ($value.Length -eq 0) { return }
  if (-not [IO.Path]::IsPathRooted($value)) { $value = [IO.Path]::Combine($selected.CommonDir, $value) }
  if ($value -cmatch '\A[A-Za-z]:\\' -and
      [StringComparer]::Ordinal.Equals([IO.Path]::GetFullPath($value).TrimEnd([char]'\'), (Join-Path $selected.CommonDir 'lfs'))) { return }
  throw 'effective Git LFS storage differs from the admitted public common-directory media store'
}

function Publish-CrgPairedWorktreeObjects {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)]$Candidate, [Parameter(Mandatory = $true)]$Operation, [Parameter(Mandatory = $true)]$CapturedInput)
  $project = $Operation.ProjectContext
  $relative = 'scripts/paired-git-operation.psm1'
  $commands = @(Get-Command Assert-CrgPairedWorktreeCandidate -Module paired-git-operation -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  if ($commands.Count -ne 1 -or $Operation.Runtime.Payloads -isnot [Collections.IDictionary] -or
      -not [StringComparer]::Ordinal.Equals($commands[0].Module.Path, $Operation.Runtime.Payloads[$relative].Path) -or
      -not [StringComparer]::Ordinal.Equals($Operation.ValidationState, 'held-project-and-preceding-pair') -or
      -not [object]::ReferenceEquals($Operation.Runtime, $project.Runtime) -or -not [object]::ReferenceEquals($Candidate.ProjectContext, $project) -or
      -not [StringComparer]::Ordinal.Equals($CapturedInput.ValidationState, 'captured-worktree-git-input-data')) { throw 'worktree object publication requires the retained candidate owner and admitted project' }
  $git = $commands[0].Module
  & $commands[0] -Candidate $Candidate
  # Look up capture-owned records inside the module that admitted the opaque
  # token. Exposed descriptor paths are never opened as object-copy sources.
  $owner = & $git { param($Token) $script:CrgWorktreeCandidates[$Token] } $Candidate
  $roots = @{}
  foreach ($name in @('public','private')) {
    $state = $owner.States[$name]; $repo = $state.CandidateRepository; $source = $project.Domains[$name]
    if (-not [object]::ReferenceEquals($state.OperationLock, $Operation.OperationLock) -or
        -not [StringComparer]::Ordinal.Equals($repo.Tree, $CapturedInput.Indexes[$name].TreeOid) -or
        -not [StringComparer]::Ordinal.Equals($repo.Tree, $CapturedInput.Bundle.Metadata.ReviewUnit.Fields[$name+'-tree']) -or
        -not [StringComparer]::Ordinal.Equals($repo.SourceObjectDir, $source.ObjectDir) -or
        -not [StringComparer]::Ordinal.Equals($repo.SourceObjectDir, (Join-Path $source.CommonDir 'objects'))) { throw "reviewed $name object namespace or tree differs from capture" }
    $pins = @($state.Custody.DirectoryPins | Where-Object { $_.DeniesRename -and [StringComparer]::Ordinal.Equals($_.Path, $repo.SourceObjectDir) })
    if ($pins.Count -ne 1) { throw "missing held $name object directory" }
    $roots[$name] = $pins[0]
  }
  if ($owner.States.private.CandidateRepository.LfsObjects.Count) { throw 'private worktree objects cannot select a Git LFS media store' }
  $native = $owner.States.public.NativeModule
  $digest = & $native { Get-Command Get-CrgOwnedBinaryFileDigest -CommandType Function }
  $folders = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  $live = $null
  try {
    $public = $owner.States.public
    if ($public.CandidateRepository.LfsObjects.Count) {
      $live = & $git { param($Project, $Lock) Open-CrgOperationGitState -ProjectContext $Project -OperationLock $Lock -Domain public } $project $Operation.OperationLock
      & $git { param($State) Assert-CrgOperationGitNamespace -State $State } $live
      $common = @($live.Custody.DirectoryPins | Where-Object { $_.DeniesRename -and [StringComparer]::Ordinal.Equals($_.Path, $project.Domains.public.CommonDir) })
      $gitDir = @($live.Custody.DirectoryPins | Where-Object { $_.DeniesRename -and [StringComparer]::Ordinal.Equals($_.Path, $project.Domains.public.GitDir) })
      if ($common.Count -ne 1 -or $gitDir.Count -ne 1 -or $null -eq $public.LfsExecutable) { throw 'stock Git LFS payload lacks its held project namespace or clean executable' }
      Assert-CrgWorktreeLfsStorage $git $live $gitDir[0]
      $lfs = Open-CrgWorktreeFanout $common[0] 'lfs' $folders
      $mediaRoot = Open-CrgWorktreeFanout $lfs 'objects' $folders
      foreach ($entry in $public.CandidateRepository.LfsObjects) {
        $record = $public.CandidateRepository.OutputFiles[$entry.Path]
        if ($entry.Oid -cnotmatch '\A[0-9a-f]{64}\z' -or -not [StringComparer]::Ordinal.Equals($entry.Oid, $record.Sha256)) { throw 'media address differs from the captured payload digest' }
        $first = Open-CrgWorktreeFanout $mediaRoot $entry.Oid.Substring(0,2) $folders
        $second = Open-CrgWorktreeFanout $first $entry.Oid.Substring(2,2) $folders
        Publish-CrgWorktreeObjectFile $second $entry.Oid $record $digest -Media
      }
    }
    foreach ($name in @('public','private')) {
      $repo = $owner.States[$name].CandidateRepository
      if ($repo.LooseObjects.Count -eq 0) { continue }
      $parentTree = $project.Domains[$name].ParentTree
      $parentEntries = & $git {
        param($Project,$Domain,$Oid,$Bytes)
        $parser = Get-CrgOperationGitCommand -Runtime $Project.Runtime -Module paired-tree -Name Read-CrgGitTreeBytes
        Read-CrgOperationGitTreeEntries -Parser $parser -ObjectFormat $Project.Domains[$Domain].ObjectFormat -Oid $Oid -Bytes $Bytes
      } $project $name $parentTree $CapturedInput.PreparationSources.governing.($name+'TreeBytes')
      # Isolated Git writes can recreate parent trees and blobs. Only objects
      # authenticated by this domain's parent can skip destination custody.
      $inParent = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
      $null = $inParent.Add($parentTree)
      foreach ($parentEntry in $parentEntries) {
        if ($parentEntry.Mode -cne '160000') { $null = $inParent.Add($parentEntry.Oid) }
      }
      foreach ($entry in $repo.LooseObjects) {
        if ($inParent.Contains($entry.Oid)) { continue }
        $record = $repo.OutputFiles[$entry.Path]
        $parent = Open-CrgWorktreeFanout $roots[$name] $entry.Oid.Substring(0,2) $folders
        Publish-CrgWorktreeObjectFile $parent $entry.Oid.Substring(2) $record $digest
      }
    }
    if ($null -ne $live) { Assert-CrgWorktreeLfsStorage $git $live $gitDir[0] }
    & $commands[0] -Candidate $Candidate
  } finally {
    foreach ($directory in $folders.Values) { $directory.Handle.Dispose() }
    if ($null -ne $live) { & $git { param($State) Close-CrgOperationGitState -State $State } $live }
  }
}

Export-ModuleMember -Function Publish-CrgPairedWorktreeObjects
