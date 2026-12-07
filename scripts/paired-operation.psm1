# Project read custody only. No operation dispatch, mutation or review authority.
# Release/Close require the live caller to establish child quiescence first.
# No caller boolean, PID, lock-file text or stored record proves that condition.
$script:CrgOperationReadOwners = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
$script:CrgExecutableReadOwners = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)

function Get-CrgOperationReadCommand {
  param([string]$Name)
  $commands = @(Get-Command -Name $Name -Module paired-diff -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  if ($commands.Count -ne 1) { throw "operation reads require one retained paired-diff/$Name command" }
  return $commands[0]
}

function Assert-CrgOperationReadPath {
  param([string]$Path, [switch]$Root)
  # Ordinal: -cne/-in and string overloads compare by culture and ignore characters such as U+00AD.
  if ($Path -cnotmatch '\A[A-Za-z]:\\' -or $Path.Contains('/') -or $Path.Length -le 3 -or $Path.Length -gt 32767 -or
      $Path -match '[\x00-\x1f\x7f]' -or -not [string]::Equals([IO.Path]::GetFullPath($Path), $Path, [StringComparison]::Ordinal)) { throw 'operation read path must be canonical and local' }
  foreach ($part in ($Path.Substring(3) -split '\\', 0)) {
    if ($part.Length -eq 0 -or [string]::Equals($part, '.', [StringComparison]::Ordinal) -or [string]::Equals($part, '..', [StringComparison]::Ordinal) -or
        $part.EndsWith('.', [StringComparison]::Ordinal) -or -not [string]::Equals($part, $part.Trim(), [StringComparison]::Ordinal) -or
        $part -match '[<>:"|?*]' -or $part -match '\A(CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|COM[1-9\u00b9\u00b2\u00b3]|LPT[1-9\u00b9\u00b2\u00b3])(\.|\z)') { throw 'operation read path contains an unsupported component' }
  }
}

function Get-CrgOperationReadState {
  param([object]$Owner)
  if ($null -eq $Owner -or $Owner.Id -isnot [string] -or -not $script:CrgOperationReadOwners.ContainsKey($Owner.Id)) { throw 'operation read owner is absent, closed or not locally retained' }
  $state = $script:CrgOperationReadOwners[$Owner.Id]
  if (-not [object]::ReferenceEquals($state.Owner, $Owner)) { throw 'operation read owner differs from the retained instance' }
  return $state
}

function Get-CrgOperationReadDigest {
  param([byte[]]$Bytes)
  $hash = [Security.Cryptography.SHA256]::Create()
  try { return ([BitConverter]::ToString($hash.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
  finally { $hash.Dispose() }
}

function Get-CrgExecutableReadState {
  param([object]$Owner)
  if ($null -eq $Owner -or $Owner.Id -isnot [string] -or -not $script:CrgExecutableReadOwners.ContainsKey($Owner.Id)) { throw 'executable read owner is absent, closed or not locally retained' }
  $state = $script:CrgExecutableReadOwners[$Owner.Id]
  if (-not [object]::ReferenceEquals($state.Owner, $Owner) -or -not [object]::ReferenceEquals($state.Record, $Owner.Record)) { throw 'executable read owner differs from the retained instance' }
  return $state
}

function Assert-CrgExecutableReadState {
  param([object]$State)
  $record = $State.Record
  if ($record.Present -isnot [bool] -or -not $record.Present -or -not [string]::Equals($record.Path, $State.Path, [StringComparison]::Ordinal) -or
      $record.Bytes -isnot [byte[]] -or -not [object]::ReferenceEquals($record.Stream, $State.Stream) -or
      -not $State.Stream.CanRead -or $State.Stream.CanWrite -or $State.Stream.SafeFileHandle.IsClosed) { throw 'executable read record lost its retained Path/Bytes/Stream identity' }
  & $State.NativeModule {
    param($State)
    $custody = @{ DirectoryPins = $State.DirectoryPins.ToArray(); OwnedDirectories = @(); ControlFiles = @() }
    Assert-CrgAttributeNeutralContextStable -Context @{ Custody = $custody } -Boundary 'executable read directories'
    $probe = $null; $errorCode = 0
    try {
      # Executable hard links are read-only aliases. No executable mutation or
      # deletion uses the single-link project/payload cleanup primitives.
      $probe = [CrgAttributeNeutral.NativeV1]::OpenReadFileRelative($State.Parent.Handle, [IO.Path]::GetFileName($State.Path), [ref]$errorCode)
      if ($null -eq $probe -or $probe.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinaryFile($probe) -or
          -not [CrgAttributeNeutral.NativeV1]::IsOrdinaryFile($State.Stream.SafeFileHandle) -or
          -not [CrgAttributeNeutral.NativeV1]::SameIdentity($State.Stream.SafeFileHandle, $probe)) { throw "executable read lost its exact ordinary relative identity (Win32 error $errorCode)" }
      $actual = Get-CrgOwnedBinaryFileDigest -Record @{ Handle = $State.Stream.SafeFileHandle }
      if ($actual.Length -ne $State.ExpectedLength -or $actual.Sha256 -cne $State.ExpectedSha256) { throw 'executable file bytes changed under the retained read stream' }
      Assert-CrgAttributeNeutralContextStable -Context @{ Custody = $custody } -Boundary 'executable read directories'
    } finally { if ($null -ne $probe) { $probe.Dispose() } }
  } $State
  if ($record.Bytes.Length -ne $State.ExpectedLength -or (Get-CrgOperationReadDigest -Bytes $record.Bytes) -cne $State.ExpectedSha256) { throw 'executable read buffer differs from the retained file bytes' }
}

function Open-CrgPairedExecutableRead {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][string]$Path, [int]$Maximum = 16777216)
  Assert-CrgOperationReadPath -Path $Path
  if ($Maximum -lt 1 -or $Maximum -gt 67108864) { throw 'executable read bound must be between 1 and 67108864 bytes' }
  $native = (Get-CrgOperationReadCommand -Name Assert-CrgPairedOperationLock).Module
  $state = [pscustomobject]@{
    Owner = $null; Record = $null; Path = $Path; Stream = $null; Parent = $null; NativeModule = $native
    DirectoryPins = (New-Object 'System.Collections.Generic.List[object]')
    Directories = (New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase))
    ExpectedLength = 0; ExpectedSha256 = ''
  }
  $handle = $null; $complete = $false
  try {
    & $native { Initialize-CrgAttributeNeutralNative }
    $drive = [IO.Path]::GetPathRoot($Path)
    $driveRecord = & $native {
      param($Drive, $Pins)
      Enter-CrgAttributeNeutralDirectoryChain -Path $Drive -Pins $Pins -DenyLeafRename
    } $drive $state.DirectoryPins
    $state.Directories.Add($drive, $driveRecord)
    $state.Parent = Get-CrgOperationReadDirectory -State $state -Path ([IO.Path]::GetDirectoryName($Path))
    $errorCode = 0
    $handle = [CrgAttributeNeutral.NativeV1]::OpenReadFileRelative($state.Parent.Handle, [IO.Path]::GetFileName($Path), [ref]$errorCode)
    if ($null -eq $handle -or $handle.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinaryFile($handle)) { throw "executable read requires an ordinary no-follow file (Win32 error $errorCode)" }
    $state.Stream = [IO.FileStream]::new($handle, [IO.FileAccess]::Read); $handle = $null
    if ($state.Stream.Length -gt $Maximum) { throw 'executable read file exceeds the requested bound' }
    $bytes = New-Object byte[] ([int]$state.Stream.Length)
    $offset = 0
    while ($offset -lt $bytes.Length) {
      $count = $state.Stream.Read($bytes, $offset, $bytes.Length - $offset)
      if ($count -le 0) { throw 'executable file was truncated during retained read' }
      $offset += $count
    }
    $state.ExpectedLength = $bytes.Length; $state.ExpectedSha256 = Get-CrgOperationReadDigest -Bytes $bytes
    $state.Record = [pscustomobject]@{ Present = $true; Path = $Path; Bytes = $bytes; Stream = $state.Stream }
    Assert-CrgExecutableReadState -State $state
    $owner = [pscustomobject]@{ Id = [guid]::NewGuid().ToString('N'); Record = $state.Record }
    $state.Owner = $owner
    $script:CrgExecutableReadOwners.Add($owner.Id, $state)
    $complete = $true
    return $owner
  } finally {
    if ($null -ne $handle) { $handle.Dispose() }
    if (-not $complete) {
      if ($null -ne $state.Stream) { $state.Stream.Dispose() }
      for ($i = $state.DirectoryPins.Count - 1; $i -ge 0; $i--) { $state.DirectoryPins[$i].Handle.Dispose() }
    }
  }
}

function Assert-CrgPairedExecutableRead {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$Owner)
  Assert-CrgExecutableReadState -State (Get-CrgExecutableReadState -Owner $Owner)
}

function Close-CrgPairedExecutableRead {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$Owner)
  $state = Get-CrgExecutableReadState -Owner $Owner
  # The live caller establishes complete child quiescence before releasing
  # executable custody. The operation facade borrows, never closes this owner.
  try {
    Assert-CrgExecutableReadState -State $state
    $state.Stream.Dispose()
    for ($i = $state.DirectoryPins.Count - 1; $i -ge 0; $i--) { $state.DirectoryPins[$i].Handle.Dispose() }
    $null = $script:CrgExecutableReadOwners.Remove($Owner.Id)
  } catch { $_.Exception.Data['CrgPairedExecutableReadOwner'] = $Owner; throw }
}

function Assert-CrgOperationReadRecord {
  param([object]$State, [object]$Record)
  if ($Record.Stream -isnot [IO.FileStream] -or -not $Record.Stream.CanRead -or $Record.Stream.SafeFileHandle.IsClosed) { throw 'operation read record lost its retained file stream' }
  $native = $State.NativeModule
  & $native {
    param($Record)
    Assert-CrgAttributeNeutralContextStable -Context @{ Custody = @{ DirectoryPins = @(); OwnedDirectories = @(); ControlFiles = @($Record) } } -Boundary 'operation read file'
    $actual = Get-CrgOwnedBinaryFileDigest -Record $Record
    if ($actual.Length -ne $Record.ExpectedLength -or $actual.Sha256 -cne $Record.ExpectedSha256) { throw 'operation file bytes changed under the retained stream' }
  } $Record
  if ($Record.Bytes.Length -ne $Record.ExpectedLength -or (Get-CrgOperationReadDigest -Bytes $Record.Bytes) -cne $Record.ExpectedSha256) { throw 'operation read buffer differs from the retained file bytes' }
}

function Get-CrgOperationReadDirectoryChain {
  param([object]$State, [string]$Path)
  $chain = [Collections.Generic.Stack[object]]::new()
  for ($directory = $Path; $null -ne $directory; $directory = [IO.Path]::GetDirectoryName($directory)) {
    $pin = $null
    if (-not $State.Directories.TryGetValue($directory, [ref]$pin) -or $null -eq $pin) { throw 'staging read lacks a retained directory pin' }
    $chain.Push($pin)
  }
  return ,$chain
}

function Assert-CrgOperationReadState {
  param([object]$State, [string]$ReadPath)
  & $State.AssertLock -Lock $State.OperationLock
  $pins = $State.DirectoryPins
  if ($null -ne $State.StageCapturePath -and [string]::Equals($ReadPath, $State.StageCapturePath, [StringComparison]::Ordinal)) {
    $pins = Get-CrgOperationReadDirectoryChain -State $State -Path ([IO.Path]::GetDirectoryName($ReadPath))
  }
  & $State.NativeModule {
    param($Pins)
    Assert-CrgAttributeNeutralContextStable -Context @{ Custody = @{ DirectoryPins = $Pins.ToArray(); OwnedDirectories = @(); ControlFiles = @() } } -Boundary 'operation read directories'
  } $pins
}

function Get-CrgOperationReadDirectory {
  param([object]$State, [string]$Path, [switch]$AllowAbsent)
  if ($State.Directories.ContainsKey($Path)) { return $State.Directories[$Path] }
  $parent = Get-CrgOperationReadDirectory -State $State -Path ([IO.Path]::GetDirectoryName($Path)) -AllowAbsent:$AllowAbsent
  if ($null -eq $parent) { return $null }
  $errorCode = 0; $probe = $null; $pin = $null
  try {
    $probe = [CrgAttributeNeutral.NativeV1]::OpenReadDirectoryRelative($parent.Handle, [IO.Path]::GetFileName($Path), [ref]$errorCode)
    if ($null -eq $probe -or $probe.IsInvalid) {
      if ($AllowAbsent -and $errorCode -in @(2, 3)) { return $null }
      throw "operation read directory is unavailable (Win32 error $errorCode)"
    }
    if (-not [CrgAttributeNeutral.NativeV1]::IsOrdinaryDirectory($probe)) { throw 'operation read directory is not ordinary' }
    # The relative no-follow probe pins identity; the second handle denies
    # rename until the operation closes, including between file-read phases.
    $pin = [CrgAttributeNeutral.NativeV1]::OpenPinnedDirectoryNoFollowDenyRename($Path, [ref]$errorCode)
    if ($null -eq $pin -or $pin.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::SameIdentity($probe, $pin)) { throw "operation read directory pin differs from the relative probe (Win32 error $errorCode)" }
    $record = [pscustomobject]@{ Path = $Path; Handle = $pin; Label = 'operation read directory'; DeniesRename = $true }
    $State.DirectoryPins.Add($record); $pin = $null
    $State.Directories.Add($Path, $record)
    return $record
  } finally {
    if ($null -ne $probe) { $probe.Dispose() }
    if ($null -ne $pin) { $pin.Dispose() }
  }
}

function Open-CrgOperationReadLeaf {
  param([object]$State, [string]$Path, [switch]$AllowAbsent)
  $parent = Get-CrgOperationReadDirectory -State $State -Path ([IO.Path]::GetDirectoryName($Path)) -AllowAbsent:$AllowAbsent
  if ($null -eq $parent) { return $null }
  $errorCode = 0
  $handle = [CrgAttributeNeutral.NativeV1]::OpenReadFileRelative($parent.Handle, [IO.Path]::GetFileName($Path), [ref]$errorCode)
  if ($null -eq $handle -or $handle.IsInvalid) {
    if ($null -ne $handle) { $handle.Dispose() }
    if ($AllowAbsent -and $errorCode -in @(2, 3)) { return $null }
    throw "operation read file is unavailable (Win32 error $errorCode)"
  }
  if (-not [CrgAttributeNeutral.NativeV1]::IsOrdinarySingleLinkFile($handle)) { $handle.Dispose(); throw 'operation read file must be ordinary and single-link' }
  return $handle
}

function Read-CrgOperationFile {
  param([object]$Owner, [string]$Path, [int]$Maximum, [switch]$AllowAbsent)
  $state = Get-CrgOperationReadState -Owner $Owner
  if ($state.Releasing -or $Maximum -lt 0) { throw 'operation file reads are unavailable or have an invalid bound' }
  Assert-CrgOperationReadPath -Path $Path
  Assert-CrgOperationReadState -State $state -ReadPath $Path
  if ($state.ExecutableReads.ContainsKey($Path)) {
    $executable = Get-CrgExecutableReadState -Owner $state.ExecutableReads[$Path]
    Assert-CrgExecutableReadState -State $executable
    if ($executable.Record.Bytes.Length -gt $Maximum) { throw 'retained executable read exceeds the requested bound' }
    return [pscustomobject]@{ Present = $true; Path = $Path; Bytes = [byte[]]$executable.Record.Bytes.Clone(); Stream = $executable.Stream }
  }
  if ($state.Borrowed.ContainsKey($Path)) {
    $record = $state.Borrowed[$Path]
    Assert-CrgOperationReadRecord -State $state -Record $record
    if ($record.Bytes.Length -gt $Maximum) { throw 'retained runtime/executable read exceeds the requested bound' }
    return [pscustomobject]@{ Present = $true; Path = $Path; Bytes = [byte[]]$record.Bytes.Clone() }
  }
  $within = $false
  foreach ($root in $state.ProjectRoots) { if ($Path.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { $within = $true; break } }
  if (-not $within) { throw 'operation file lies outside every explicitly retained project root' }
  if ($state.Files.ContainsKey($Path)) {
    $record = $state.Files[$Path]
    Assert-CrgOperationReadRecord -State $state -Record $record
    if ($record.Bytes.Length -gt $Maximum) { throw 'operation read file exceeds the requested bound' }
    return [pscustomobject]@{ Present = $true; Path = $Path; Bytes = [byte[]]$record.Bytes.Clone() }
  }
  $handle = $null; $stream = $null
  try {
    $handle = Open-CrgOperationReadLeaf -State $state -Path $Path -AllowAbsent:$AllowAbsent
    if ($null -eq $handle) {
      $null = $state.AbsentPaths.Add($Path)
      return [pscustomobject]@{ Present = $false; Path = $Path; Bytes = [byte[]]@() }
    }
    if ($state.AbsentPaths.Contains($Path)) { throw 'operation file appeared after a retained absence observation; release and recapture the read phase' }
    $stream = [IO.FileStream]::new($handle, [IO.FileAccess]::Read); $handle = $null
    if ($stream.Length -gt $Maximum) { throw 'operation read file exceeds the requested bound' }
    $bytes = New-Object byte[] ([int]$stream.Length)
    $position = 0
    while ($position -lt $bytes.Length) {
      $count = $stream.Read($bytes, $position, $bytes.Length - $position)
      if ($count -le 0) { throw 'operation file was truncated during retained read' }
      $position += $count
    }
    $record = [pscustomobject]@{ Path = $Path; Stream = $stream; Handle = $stream.SafeFileHandle; Bytes = $bytes
      Label = 'operation project read file'; ExpectedLength = $bytes.Length; ExpectedSha256 = (Get-CrgOperationReadDigest -Bytes $bytes) }
    Assert-CrgOperationReadRecord -State $state -Record $record
    $state.Files.Add($Path, $record); $stream = $null
    Assert-CrgOperationReadState -State $state -ReadPath $Path
    return [pscustomobject]@{ Present = $true; Path = $Path; Bytes = [byte[]]$bytes.Clone() }
  } finally {
    if ($null -ne $stream) { $stream.Dispose() }
    if ($null -ne $handle) { $handle.Dispose() }
  }
}

function Open-CrgPairedOperationReads {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$Runtime,
    [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][string[]]$ProjectRoots,
    [object[]]$RetainedFiles = @(), [object[]]$ExecutableReads = @())
  if ($null -eq $Runtime -or $Runtime.Id -cnotmatch '\A[0-9a-f]{64}\z' -or $Runtime.ReadFile -isnot [scriptblock] -or
      $Runtime.Payloads -isnot [System.Collections.IDictionary] -or $null -eq $Runtime.Manifest -or $ProjectRoots.Count -lt 1 -or $ProjectRoots.Count -gt 16) { throw 'operation reads require a retained runtime and bounded explicit project roots' }
  Assert-CrgOperationReadPath -Path $Runtime.Root -Root
  Assert-CrgOperationReadPath -Path $Runtime.Store -Root
  $assertLock = Get-CrgOperationReadCommand -Name Assert-CrgPairedOperationLock
  & $assertLock -Lock $OperationLock
  $roots = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  $lockWithin = $false
  foreach ($root in $ProjectRoots) {
    Assert-CrgOperationReadPath -Path $root -Root
    if (-not $roots.Add($root)) { throw 'operation project roots contain duplicates or case aliases' }
    if ($root.Equals($Runtime.Store, [StringComparison]::OrdinalIgnoreCase) -or $root.StartsWith($Runtime.Store + '\', [StringComparison]::OrdinalIgnoreCase) -or
        $Runtime.Store.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'operation project roots must not overlap the retained runtime store' }
    if ($OperationLock.PublicGitDirectory.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or
        $OperationLock.PublicGitDirectory.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { $lockWithin = $true }
  }
  if (-not $lockWithin) { throw 'operation roots do not include the held public Git directory' }
  $state = [pscustomobject]@{
    Owner = $null; OriginalRuntime = $Runtime; OperationLock = $OperationLock; AssertLock = $assertLock; NativeModule = $assertLock.Module
    ProjectRoots = [string[]]@($ProjectRoots); Releasing = $false; StageCapturePath = $null
    DirectoryPins = (New-Object 'System.Collections.Generic.List[object]')
    FolderPins = (New-Object 'System.Collections.Generic.List[object]')
    Directories = (New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase))
    Files = (New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase))
    Borrowed = (New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase))
    ExecutableReads = (New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal))
    AbsentPaths = (New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase))
  }
  $complete = $false
  try {
    & $state.NativeModule { Initialize-CrgAttributeNeutralNative }
    foreach ($root in $ProjectRoots) {
      $drive = [IO.Path]::GetPathRoot($root)
      if (-not $state.Directories.ContainsKey($drive)) {
        $record = & $state.NativeModule {
          param($Drive, $Pins)
          Enter-CrgAttributeNeutralDirectoryChain -Path $Drive -Pins $Pins -DenyLeafRename
        } $drive $state.DirectoryPins
        $state.Directories.Add($drive, $record)
      }
      $null = Get-CrgOperationReadDirectory -State $state -Path $root
    }
    $borrowed = New-Object 'System.Collections.Generic.List[object]'
    foreach ($name in $Runtime.Payloads.Keys) {
      if ($name -isnot [string] -or $name -cnotmatch '\A[A-Za-z0-9._/-]+\z') { throw 'retained runtime payload name is invalid' }
      $record = $Runtime.Payloads[$name]
      $expectedPath = Join-Path $Runtime.Root $name.Replace('/', '\')
      if (-not [string]::Equals($record.Path, $expectedPath, [StringComparison]::Ordinal)) { throw 'retained runtime payload path differs from the selected release' }
      $borrowed.Add($record)
    }
    foreach ($record in $RetainedFiles) { $borrowed.Add($record) }
    foreach ($record in $borrowed) {
      if ($null -eq $record -or $record.Path -isnot [string] -or $record.Bytes -isnot [byte[]] -or
          $record.Stream -isnot [IO.FileStream] -or -not $record.Stream.CanRead) { throw 'borrowed operation read requires an exact retained Path/Bytes/Stream record' }
      Assert-CrgOperationReadPath -Path $record.Path
      if ($state.Borrowed.ContainsKey($record.Path)) { throw 'borrowed operation files contain duplicate exact paths' }
      $held = [pscustomobject]@{ Path = $record.Path; Bytes = [byte[]]$record.Bytes.Clone(); Stream = $record.Stream; Handle = $record.Stream.SafeFileHandle
        OriginalRecord = $record; Label = 'borrowed runtime/executable read'; ExpectedLength = $record.Bytes.Length; ExpectedSha256 = (Get-CrgOperationReadDigest -Bytes $record.Bytes) }
      Assert-CrgOperationReadRecord -State $state -Record $held
      $state.Borrowed.Add($held.Path, $held)
    }
    if ($ExecutableReads.Count -gt 16) { throw 'operation executable read owner count exceeds its bound' }
    foreach ($executableOwner in $ExecutableReads) {
      $executable = Get-CrgExecutableReadState -Owner $executableOwner
      Assert-CrgExecutableReadState -State $executable
      $path = $executable.Path
      if ($state.Borrowed.ContainsKey($path) -or $path.Equals($Runtime.Store, [StringComparison]::OrdinalIgnoreCase) -or
          $path.StartsWith($Runtime.Store + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'operation executable path overlaps a retained runtime file or store' }
      foreach ($root in $ProjectRoots) {
        if ($path.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or $path.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'operation executable path overlaps mutable project roots' }
      }
      foreach ($existing in $state.ExecutableReads.Keys) {
        if ($path.Equals($existing, [StringComparison]::OrdinalIgnoreCase)) { throw 'operation executable owners contain duplicate paths or case aliases' }
      }
      $state.ExecutableReads.Add($path, $executableOwner)
    }
    $facade = [pscustomobject]@{ Id = $Runtime.Id; Root = $Runtime.Root; Store = $Runtime.Store; Manifest = $Runtime.Manifest
      Payloads = $Runtime.Payloads; OriginalRuntime = $Runtime; ReadFile = $null }
    $owner = [pscustomobject]@{ Id = [guid]::NewGuid().ToString('N'); Runtime = $facade }
    $state.Owner = $owner
    $read = Get-Command Read-CrgOperationFile -CommandType Function -ErrorAction Stop
    $facade.ReadFile = { param([string]$Path, [int]$Maximum, [switch]$AllowAbsent) & $read -Owner $owner -Path $Path -Maximum $Maximum -AllowAbsent:$AllowAbsent }.GetNewClosure()
    Assert-CrgOperationReadState -State $state
    $script:CrgOperationReadOwners.Add($owner.Id, $state)
    $complete = $true
    return $owner
  } finally {
    if (-not $complete) {
      foreach ($record in $state.Files.Values) { $record.Stream.Dispose() }
      for ($i = $state.DirectoryPins.Count - 1; $i -ge 0; $i--) { $state.DirectoryPins[$i].Handle.Dispose() }
    }
  }
}

# Git's untracked listings return a nested repository or linked work folder
# as one folder record in place of its files (see Read-CrgOperationGitInventory
# in paired-git-operation.psm1). The record adds no path to a candidate, so
# private content behind it would go uncaptured without notice; a record is
# left out only once it is shown not to overlap a private path:
# - a private directory reserves everything below it, so the folder may not be
#   that directory, lie inside it, or contain it;
# - a private file is one exact name, and a folder at that name may hold
#   public files, so the folder may only not be a proper ancestor of the name.
# Overlap is decided by the identity of held directories, because letter case
# and Windows short names alias names; a comparison of names was withdrawn in
# review (2026-11-29) for missing a short-name alias.
# Listings without a folder record are returned as read. Otherwise the order
# of the steps is part of the contract:
# - The folders of the folder records are held first, each opened under its
#   held parent and held against rename. Resolving the private paths first
#   was withdrawn in review (2026-11-29): a private path could find a
#   component absent while its folder was moved aside, and miss the overlap
#   once the folder returned.
# - The private paths are resolved next, the same way. A private path ends at
#   an absent component or an ordinary file. That endpoint is not held, so
#   other programs keep their access to the file;
#   Assert-CrgPairedOperationFolderCustody refuses a folder or reparse point
#   that appears there afterwards.
# - Untracked and ignored listings are read again under custody. The folder
#   names must agree between reads, and the returned untracked and ignored
#   leaves come from the second pair. Tracked entries come from the first read.
# Folder custody is separate from directory custody and lasts until the owner closes.
# Get-CrgOperationReadDirectory does not open these components because it
# derives each parent through [IO.Path], which refuses a path longer than
# MAX_PATH in Windows PowerShell 5.1. The relative open refuses some names a
# folder can carry (a trailing period or space, a device name); such a
# component is opened by extended path under its held parents.
function Read-CrgPairedOperationUntrackedListings {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$Owner, [Parameter(Mandatory = $true)][Management.Automation.FunctionInfo]$Inventory,
    [Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][object]$OperationLock,
    [AllowEmptyCollection()][string[]]$UntrackedPaths = @(), [Parameter(Mandatory = $true)][string[]]$IgnoredPaths,
    [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$PrivateDirectories, [AllowEmptyCollection()][string[]]$PrivateFiles = @(), [switch]$IncludeTracked)
  if ((-not [string]::Equals($Inventory.Name, 'Get-CrgPairedGitStageInventory', [StringComparison]::Ordinal) -and
       -not [string]::Equals($Inventory.Name, 'Get-CrgPairedGitWorktreeInventory', [StringComparison]::Ordinal)) -or
      -not [string]::Equals($Inventory.ModuleName, 'paired-git-operation', [StringComparison]::Ordinal)) { throw 'untracked listings require the retained paired-git-operation inventory command' }
  $listed = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
  foreach ($path in $IgnoredPaths) { $null = $listed.Add($path) }
  foreach ($path in @($PrivateDirectories) + @($PrivateFiles)) { if (-not $listed.Contains($path)) { throw "private path '$path' is missing from the private-path listing" } }
  $state = Get-CrgOperationReadState -Owner $Owner
  if ($state.Releasing) { throw 'operation read release is incomplete' }
  $list = {
    param([switch]$AcquireTracked)
    $common = @{ ProjectContext = $ProjectContext; OperationLock = $OperationLock; Domain = 'public' }
    $tracked = @()
    if ($AcquireTracked) {
      $public = (& $Inventory @common -Kind PublicInventory -Paths $UntrackedPaths).Value
      $tracked = $public.Tracked; $untracked = $public.Untracked
    } else { $untracked = @((& $Inventory @common -Kind Untracked -Paths $UntrackedPaths).Value) }
    $result = [pscustomobject]@{ Tracked = $tracked; Untracked = $untracked; Ignored = @((& $Inventory @common -Kind Ignored -Paths $IgnoredPaths).Value)
      Folders = (New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)) }
    $kinds = New-Object 'System.Collections.Generic.Dictionary[string,bool]' ([StringComparer]::Ordinal)
    foreach ($entry in @($result.Untracked) + @($result.Ignored)) {
      if ($null -eq $entry -or $entry.Path -isnot [string] -or $entry.FolderRecord -isnot [bool]) { throw 'untracked listing is malformed' }
      if (-not $kinds.ContainsKey($entry.Path)) { $kinds.Add($entry.Path, $entry.FolderRecord) }
      elseif ($kinds[$entry.Path] -ne $entry.FolderRecord) { throw "Git lists '$($entry.Path)' as a file in one untracked listing and as a folder record in the other; repeat the operation" }
      if ($entry.FolderRecord) { $null = $result.Folders.Add($entry.Path) }
    }
    return $result
  }
  $first = & $list -AcquireTracked:$IncludeTracked
  if ($first.Folders.Count -eq 0) { return [pscustomobject]@{ Tracked = $first.Tracked; Untracked = $first.Untracked; Ignored = $first.Ignored; Folders = [string[]]@(); Endpoints = @() } }
  Assert-CrgOperationReadState -State $state
  $root = Get-CrgOperationReadDirectory -State $state -Path $ProjectContext.Root
  $entered = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
  $endpoints = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
  # One component under a held parent: the held directory with its identity,
  # 'absent' or 'file'.
  $enter = {
    param([object]$Parent, [string]$Leaf, [string]$Subject)
    $path = $Parent.Path + '\' + $Leaf
    if ($entered.ContainsKey($path)) { return $entered[$path] }
    $errorCode = 0; $probe = $null; $pin = $null
    try {
      $probe = [CrgAttributeNeutral.NativeV1]::OpenReadDirectoryRelative($Parent.Handle, $Leaf, [ref]$errorCode)
      if (($null -eq $probe -or $probe.IsInvalid) -and $errorCode -in @(87, 267)) {
        # 87 is a name the relative open refuses, 267 a component that is no
        # directory. The metadata-only no-follow open names a file as well as
        # a directory, and it neither waits on nor restricts the sharing of
        # another program that holds the file.
        if ($null -ne $probe) { $probe.Dispose() }
        $probe = [CrgAttributeNeutral.NativeV1]::OpenPinnedDirectoryNoFollow($path, [ref]$errorCode)
      }
      if ($null -eq $probe -or $probe.IsInvalid) {
        if ($errorCode -notin @(2, 3)) { throw "${Subject}: '$path' cannot be classified (Win32 error $errorCode)" }
        $result = 'absent'
      } elseif ([CrgAttributeNeutral.NativeV1]::IsOrdinaryDirectory($probe)) {
        $pin = [CrgAttributeNeutral.NativeV1]::OpenPinnedDirectoryNoFollowDenyRename($path, [ref]$errorCode)
        if ($null -eq $pin -or $pin.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinaryDirectory($pin) -or -not [CrgAttributeNeutral.NativeV1]::SameIdentity($probe, $pin)) {
          throw "${Subject}: '$path' cannot be held against rename as the ordinary directory just opened (Win32 error $errorCode); repeat the operation"
        }
        $identity = [CrgAttributeNeutral.NativeV1]::IdentityOf($pin)
        if ($null -eq $identity) { throw "${Subject}: '$path' cannot be identified" }
        $record = [pscustomobject]@{ Path = $path; Handle = $pin; Label = "directory '$path' on $Subject"; DeniesRename = $true }
        $state.FolderPins.Add($record); $pin = $null
        $result = [pscustomobject]@{ Directory = $record; Identity = $identity }
      } elseif ([CrgAttributeNeutral.NativeV1]::IsOrdinaryFile($probe)) { $result = 'file' }
      else { throw "${Subject}: '$path' is a symbolic link or other reparse point" }
      $entered.Add($path, $result)
      return $result
    } finally {
      if ($null -ne $probe) { $probe.Dispose() }
      if ($null -ne $pin) { $pin.Dispose() }
    }
  }
  $chains = New-Object 'System.Collections.Generic.List[object]'
  foreach ($folder in $first.Folders) {
    $parent = $root; $chain = New-Object 'System.Collections.Generic.List[string]'; $subject = "folder record '$folder'"
    foreach ($leaf in $folder.Split([char]'/')) {
      $result = & $enter $parent $leaf $subject
      if ($result -is [string]) { throw "the folder '$folder', which Git listed as one record in place of its files, is not a folder now; repeat the operation" }
      $parent = $result.Directory; $chain.Add($result.Identity)
    }
    $chains.Add([pscustomobject]@{ Folder = $folder; Chain = $chain })
  }
  $reserved = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)
  $privateFolders = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)
  foreach ($isDirectory in @($true, $false)) {
    foreach ($selector in $(if ($isDirectory) { $PrivateDirectories } else { $PrivateFiles })) {
      $parent = $root; $parts = $selector.Split([char]'/'); $subject = "private path '$selector'"
      for ($i = 0; $i -lt $parts.Length; $i++) {
        $result = & $enter $parent $parts[$i] $subject
        if ($result -is [string]) {
          $path = $parent.Path + '\' + $parts[$i]
          if (-not $endpoints.ContainsKey($path)) { $endpoints.Add($path, [pscustomobject]@{ Path = $path; Subject = $subject }) }
          break
        }
        $parent = $result.Directory
        # The last component of a private file is the file's own name, and a
        # folder there reserves nothing.
        if (($isDirectory -or $i -lt $parts.Length - 1) -and -not $reserved.ContainsKey($result.Identity)) { $reserved.Add($result.Identity, $selector) }
        if ($isDirectory -and $i -eq $parts.Length - 1 -and -not $privateFolders.ContainsKey($result.Identity)) { $privateFolders.Add($result.Identity, $selector) }
      }
    }
  }
  $second = & $list
  foreach ($folder in @($first.Folders) + @($second.Folders)) {
    if (-not ($first.Folders.Contains($folder) -and $second.Folders.Contains($folder))) { throw "the folders Git lists as one record in place of their files changed at '$folder' while the gate held them; repeat the operation" }
  }
  foreach ($item in $chains) {
    $selector = $null; $last = $item.Chain[$item.Chain.Count - 1]
    if ($reserved.ContainsKey($last)) { $selector = $reserved[$last] }
    else { foreach ($identity in $item.Chain) { if ($privateFolders.ContainsKey($identity)) { $selector = $privateFolders[$identity]; break } } }
    if ($null -ne $selector) { throw "Git lists the folder '$($item.Folder)' as one record in place of its files (a nested repository or linked work folder), and that folder overlaps the private path '$selector': one of the two is, or lies inside, the other, so the gate cannot capture private content there. Move the folder outside every private path of the project configuration" }
  }
  $ends = @($endpoints.get_Values())
  Assert-CrgPairedOperationFolderCustody -Owner $Owner -Endpoints $ends
  return [pscustomobject]@{ Tracked = $first.Tracked; Untracked = @($second.Untracked | Where-Object { -not $_.FolderRecord }); Ignored = @($second.Ignored | Where-Object { -not $_.FolderRecord })
    Folders = [string[]]@($first.Folders); Endpoints = $ends }
}

# The held folders must still be ordinary directories of unchanged identity at
# their paths. An endpoint must still be absent or an ordinary file: a folder
# or reparse point there means the private path now reaches a folder that was
# not compared with the folder records.
function Assert-CrgPairedOperationFolderCustody {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$Owner, [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Endpoints)
  $state = Get-CrgOperationReadState -Owner $Owner
  if ($state.Releasing) { throw 'operation read release is incomplete' }
  Assert-CrgOperationReadState -State $state
  & $state.NativeModule {
    param($Pins)
    Assert-CrgAttributeNeutralContextStable -Context @{ Custody = @{ DirectoryPins = $Pins.ToArray(); OwnedDirectories = @(); ControlFiles = @() } } -Boundary 'folder record custody'
  } $state.FolderPins
  foreach ($endpoint in $Endpoints) {
    if ($null -eq $endpoint -or $endpoint.Path -isnot [string] -or $endpoint.Subject -isnot [string]) { throw 'private path endpoint is malformed' }
    $errorCode = 0; $probe = $null
    try {
      $probe = [CrgAttributeNeutral.NativeV1]::OpenPinnedDirectoryNoFollow($endpoint.Path, [ref]$errorCode)
      if ($null -eq $probe -or $probe.IsInvalid) {
        if ($errorCode -notin @(2, 3)) { throw "$($endpoint.Subject): '$($endpoint.Path)' cannot be classified (Win32 error $errorCode)" }
      } elseif ([CrgAttributeNeutral.NativeV1]::IsOrdinaryDirectory($probe)) {
        throw "$($endpoint.Subject): '$($endpoint.Path)' became a folder during the operation; repeat the operation"
      } elseif (-not [CrgAttributeNeutral.NativeV1]::IsOrdinaryFile($probe)) {
        throw "$($endpoint.Subject): '$($endpoint.Path)' became a symbolic link or other reparse point during the operation; repeat the operation"
      }
    } finally { if ($null -ne $probe) { $probe.Dispose() } }
  }
}

function Assert-CrgPairedOperationReads {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$Owner)
  $state = Get-CrgOperationReadState -Owner $Owner
  if ($state.Releasing) { throw 'operation read release is incomplete' }
  Assert-CrgOperationReadState -State $state
  foreach ($record in @($state.Files.Values) + @($state.Borrowed.Values)) { Assert-CrgOperationReadRecord -State $state -Record $record }
  foreach ($executableOwner in $state.ExecutableReads.Values) { Assert-CrgPairedExecutableRead -Owner $executableOwner }
  foreach ($path in $state.AbsentPaths) {
    $handle = Open-CrgOperationReadLeaf -State $state -Path $path -AllowAbsent
    if ($null -ne $handle) { $handle.Dispose(); throw 'operation file appeared after a retained absence observation' }
  }
  Assert-CrgOperationReadState -State $state
}

function Release-CrgPairedOperationReadFiles {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$Owner, [AllowEmptyCollection()][string[]]$Paths)
  $state = Get-CrgOperationReadState -Owner $Owner
  Assert-CrgOperationReadState -State $state
  $releasePaths = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  if ($PSBoundParameters.ContainsKey('Paths')) {
    if ($null -eq $Paths) { throw 'selective operation read release requires explicit paths' }
    foreach ($path in $Paths) {
      Assert-CrgOperationReadPath -Path $path
      $within = $false
      foreach ($root in $state.ProjectRoots) { if ($path.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { $within = $true; break } }
      if (-not $within -or -not $releasePaths.Add($path)) { throw 'selective operation read release requires unique paths within the held project roots' }
    }
  } else {
    foreach ($path in @($state.Files.Keys) + @($state.AbsentPaths)) { $null = $releasePaths.Add($path) }
  }
  # Native child completion is a live-caller prerequisite, not a boolean API
  # grant. Selective metadata replacement must leave captured index/backing
  # leases intact; the exclusive operation lock and directory pins stay held.
  $state.Releasing = $true
  try {
    foreach ($path in $releasePaths) {
      if ($state.Files.ContainsKey($path)) { $state.Files[$path].Stream.Dispose(); $null = $state.Files.Remove($path) }
      $null = $state.AbsentPaths.Remove($path)
    }
    Assert-CrgOperationReadState -State $state
    $state.Releasing = $false
  } catch { $_.Exception.Data['CrgPairedOperationReadOwner'] = $Owner; throw }
}

function Close-CrgPairedOperationReads {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$Owner)
  $state = Get-CrgOperationReadState -Owner $Owner
  Release-CrgPairedOperationReadFiles -Owner $Owner
  $state.Releasing = $true
  try {
    for ($i = $state.FolderPins.Count - 1; $i -ge 0; $i--) { $state.FolderPins[$i].Handle.Dispose() }
    for ($i = $state.DirectoryPins.Count - 1; $i -ge 0; $i--) { $state.DirectoryPins[$i].Handle.Dispose() }
    $null = $script:CrgOperationReadOwners.Remove($Owner.Id)
  } catch { $_.Exception.Data['CrgPairedOperationReadOwner'] = $Owner; throw }
  # The borrowed operation lock, runtime, RetainedFiles and executable owners are never closed.
}

Export-ModuleMember -Function Open-CrgPairedOperationReads, Read-CrgPairedOperationUntrackedListings, Assert-CrgPairedOperationFolderCustody, Assert-CrgPairedOperationReads, Release-CrgPairedOperationReadFiles, Close-CrgPairedOperationReads, Open-CrgPairedExecutableRead, Assert-CrgPairedExecutableRead, Close-CrgPairedExecutableRead
