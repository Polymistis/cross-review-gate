# A reviewed commit comes entirely from the captured trees. Git's live index
# retains independent staging, including unresolved stages outside the change.
$script:CrgProjectionOwners = [Runtime.CompilerServices.ConditionalWeakTable[object,object]]::new()
$script:CrgIndexLockLeftover = "'{0}' blocks every change to the index. The file is left over from an interrupted command and can be deleted when no Git command is running in this checkout; then repeat the request"

function Get-CrgProjectionCommands {
  param($Operation)
  $runtime = $Operation.ProjectContext.Runtime
  $git = @(Get-Command Get-CrgPairedGitIdentity -Module paired-git-operation -CommandType Function -ListImported -ErrorAction Stop)
  $path = Join-Path $PSScriptRoot 'paired-git-operation.psm1'
  if ($git.Count -ne 1 -or -not [StringComparer]::Ordinal.Equals($git[0].Module.Path, $path) -or
      -not [StringComparer]::Ordinal.Equals($runtime.Payloads['scripts/paired-git-operation.psm1'].Path, $path)) { throw 'index projection requires retained Git plumbing' }
  return & $git[0].Module {
    param($Runtime)
    $commands = @{}
    foreach ($name in @('Open-CrgOperationGitState','Close-CrgOperationGitState','Invoke-CrgOperationGitChild',
        'Read-CrgOperationGitCommit','Read-CrgOperationGitTreeEntries','Assert-CrgOperationGitNamespace','Get-CrgOperationGitDigest','New-CrgCandidateControl')) {
      $commands[$name] = Get-Command $name -CommandType Function
    }
    foreach ($binding in @(@('paired-tree','Read-CrgGitTreeBytes'), @('central-context','Read-CrgCentralTreeBytes'),
        @('paired-operation','Release-CrgPairedOperationReadFiles'), @('paired-operation','Assert-CrgPairedOperationReads'))) {
      $commands[$binding[1]] = Get-CrgOperationGitCommand -Runtime $Runtime -Module $binding[0] -Name $binding[1]
    }
    return $commands
  } $runtime
}

function Read-CrgProjectionTree {
  param($Commands, $State, [string]$Oid, [byte[]]$ReviewedListing)
  $project = $State.ProjectContext
  $domain = $State.Domain
  $bytes = & $Commands['Read-CrgCentralTreeBytes'].Module {
    param($Project,$Domain,$Oid)
    Read-CrgCentralTreeListingBytes -ProjectContext $Project -Domain $Domain -TreeOid $Oid
  } $project $domain $Oid
  if ($PSBoundParameters.ContainsKey('ReviewedListing') -and ($null -eq $ReviewedListing -or
      -not [Linq.Enumerable]::SequenceEqual([byte[]]$bytes, [byte[]]$ReviewedListing))) { throw "live $domain tree listing differs from reviewed bytes" }
  $entries = & $Commands['Read-CrgOperationGitTreeEntries'] -Parser $Commands['Read-CrgGitTreeBytes'] -ObjectFormat $project.Domains[$domain].ObjectFormat -Oid $Oid -Bytes $bytes
  $leaves = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
  foreach ($entry in $entries) {
    if ($entry.Mode -cne '040000') { $leaves.Add($entry.Path, ($entry.Mode + ' ' + $entry.Oid)) }
  }
  return ,$leaves
}

function Read-CrgProjectionIndex {
  param($Commands, $State)
  $result = & $Commands['Invoke-CrgOperationGitChild'] -State $State -Arguments @('ls-files','--full-name','--stage','-v','--debug','-z') -Maximum 67108864 -TimeoutMilliseconds 120000
  if ($result.ExitCode -ne 0) { throw 'cannot read working index stages and flags' }
  $width = if ($State.ProjectContext.Domains[$State.Domain].ObjectFormat -ceq 'sha1') { 40 } else { 64 }
  $pattern = '\G([HSMhsm]) (100644|100755|120000|160000) ([0-9a-f]{' + $width + '}) ([0-3])\t([^\0]+)\0' +
    '  ctime: [0-9]+:[0-9]+\n  mtime: [0-9]+:[0-9]+\n  dev: [0-9]+\tino: [0-9]+\n  uid: [0-9]+\tgid: [0-9]+\n  size: [0-9]+\tflags: ([0-9a-fA-F]{1,8})\n'
  $text = [Text.UTF8Encoding]::new($false,$true).GetString($result.Bytes)
  $records = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
  $offset = 0
  foreach ($row in [regex]::Matches($text, $pattern)) {
    $g = $row.Groups
    # Git's split-index bookkeeping and stat cache are transient. The stage,
    # object, mode, skip-worktree, assume-unchanged and intent-to-add are not.
    $flags = [Convert]::ToUInt32($g[6].Value,16) -band 0x60008000
    $value = $g[1].Value + ' ' + $g[2].Value + ' ' + $g[3].Value + ' ' + $g[4].Value + ' ' + $flags
    $path = $g[5].Value
    if ($records.ContainsKey($path)) { $records[$path] += [char]0 + $value } else { $records.Add($path,$value) }
    $offset += $row.Length
  }
  if ($offset -ne $text.Length) { throw 'unsupported working index stage or flag record' }
  return ,$records
}

function Get-CrgProjectionOwner {
  param($Commands,$Operation,$CapturedInput)
  $bundle = $CapturedInput.Bundle
  $unit = $bundle.Metadata.ReviewUnit
  if ($unit.Fields -isnot [Collections.IDictionary] -or $bundle.DescriptorBytes -isnot [byte[]] -or
      $bundle.Buffers['review-unit.txt'] -isnot [byte[]]) { throw 'index projection lacks reviewed identity bytes' }
  $digest = $Commands['Get-CrgOperationGitDigest']
  $descriptorSha = & $digest -Bytes $bundle.DescriptorBytes
  $unitSha = & $digest -Bytes $bundle.Buffers['review-unit.txt']
  if (-not [StringComparer]::Ordinal.Equals($descriptorSha,$bundle.DescriptorSha256) -or
      -not [StringComparer]::Ordinal.Equals($unitSha,$unit.ReviewUnitSha256)) { throw 'index projection differs from the reviewed descriptor or unit' }
  $binding = @($descriptorSha,$unitSha)
  foreach ($name in @('public','private')) {
    $captured = $CapturedInput.Indexes[$name]
    if ($captured.TreeBytes -isnot [byte[]] -or -not [StringComparer]::Ordinal.Equals($captured.TreeOid,$unit.Fields[$name + '-tree'])) { throw "missing reviewed $name tree binding" }
    $binding += @($unit.Fields[$name + '-parent'], $captured.TreeOid, (& $digest -Bytes $captured.TreeBytes))
  }
  $identity = $binding -join [char]0
  $owner = $null
  if ($script:CrgProjectionOwners.TryGetValue($Operation,[ref]$owner)) {
    if (-not [object]::ReferenceEquals($owner.Input,$CapturedInput) -or -not [object]::ReferenceEquals($owner.Project,$Operation.ProjectContext) -or
        -not [object]::ReferenceEquals($owner.Lock,$Operation.OperationLock) -or -not [StringComparer]::Ordinal.Equals($owner.Identity,$identity)) {
      throw 'reviewed index projection inputs changed during publication'
    }
  } else {
    # A fresh Resume operation derives a fresh delta from retained evidence.
    # A weak operation key bounds the lifetime without a separate release API.
    $owner = @{ Input=$CapturedInput; Project=$Operation.ProjectContext; Lock=$Operation.OperationLock; Identity=$identity; Deltas=@{} }
    $script:CrgProjectionOwners.Add($Operation,$owner)
  }
  return $owner
}

function Get-CrgProjectionDelta {
  param($Commands,$State,$Owner)
  $domain = $State.Domain
  if ($Owner.Deltas.ContainsKey($domain)) { return $Owner.Deltas[$domain] }
  $captured = $Owner.Input.Indexes[$domain]
  $parent = & $Commands['Read-CrgOperationGitCommit'] -State $State -Oid $Owner.Input.Bundle.Metadata.ReviewUnit.Fields[$domain + '-parent']
  $next = Read-CrgProjectionTree $Commands $State $captured.TreeOid -ReviewedListing $captured.TreeBytes
  $prior = if ([StringComparer]::Ordinal.Equals($parent.TreeOid, $captured.TreeOid)) { $next } else { Read-CrgProjectionTree $Commands $State $parent.TreeOid }
  $changes = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  foreach ($path in $prior.get_Keys()) {
    if (-not [StringComparer]::Ordinal.Equals($prior[$path], $next[$path])) { $changes.Add($path,@{ Before=$prior[$path]; After=$next[$path] }) }
  }
  foreach ($path in $next.get_Keys()) { if (-not $prior.ContainsKey($path)) { $changes.Add($path,@{ Before=$null; After=$next[$path] }) } }
  $namespaces = [Collections.Generic.List[object]]::new()
  foreach ($side in @('Before','After')) {
    $shapes = [Collections.Generic.List[object]]::new()
    foreach ($path in $changes.get_Keys()) {
      if ($null -ne $changes[$path][$side]) { $shapes.Add([pscustomobject]@{ Path=$path; Mode='100644' }) }
    }
    if ($shapes.Count) {
      $prefixes = & $Commands['Read-CrgGitTreeBytes'].Module { param($Entries) Assert-CrgTreeNamespace -Entries $Entries -IncludePrefixes } $shapes.ToArray()
      $namespaces.Add($prefixes)
    }
  }
  $delta = @{ Changes=$changes; Namespaces=$namespaces; Zero=('0' * $captured.TreeOid.Length)
    Newer=[Collections.Hashtable]::new([StringComparer]::Ordinal) }
  $Owner.Deltas.Add($domain,$delta)
  return $delta
}

function Get-CrgProjectionPlan {
  param($Commands, $State, $Delta, [switch]$RequireProjected, [switch]$KeepNewer)
  $domain = $State.Domain
  if ($Delta.Changes.get_Count() -eq 0) { return [pscustomobject]@{ Expected=$null; Update=[byte[]]@() } }
  $index = Read-CrgProjectionIndex $Commands $State
  $expected = if (-not $RequireProjected) { [Collections.Generic.Dictionary[string,string]]::new($index, [StringComparer]::Ordinal) }
  $remove = [Text.StringBuilder]::new(); $add = [Text.StringBuilder]::new()
  foreach ($path in $Delta.Changes.get_Keys()) {
    $entry = $Delta.Changes[$path]
    $old = if ($null -ne $entry.Before) { 'H ' + $entry.Before + ' 0 0' }
    $new = if ($null -ne $entry.After) { 'H ' + $entry.After + ' 0 0' }
    $actual = $index[$path]
    if ([StringComparer]::Ordinal.Equals($actual,$new)) { continue }
    if ($Delta.Newer.ContainsKey($path) -and [StringComparer]::Ordinal.Equals($actual,$Delta.Newer[$path])) { continue }
    if ($KeepNewer -and -not [StringComparer]::Ordinal.Equals($actual,$old)) {
      # The index agreed with the reviewed path when the review began, so this
      # entry was staged since. It stays staged on top of the landed content.
      $Delta.Newer[$path] = $actual
      continue
    }
    if ($RequireProjected) { throw "working $domain index conflicts with reviewed path '$path'" }
    if (-not [StringComparer]::Ordinal.Equals($actual,$old)) {
      throw "'$path' is staged in the $domain index in a version that differs from the file on disk. Stage the file again with -Stage, then repeat the request"
    }
    if ($null -eq $new) {
      $null = $remove.Append('0 ').Append($Delta.Zero).Append([char]9).Append($path).Append([char]0)
      $null = $expected.Remove($path)
    } else {
      $null = $add.Append($entry.After).Append([char]9).Append($path).Append([char]0)
      $expected[$path] = $new
    }
  }
  # An unrelated staged ancestor or descendant must survive even when the
  # reviewed path is already absent. Check both sides of shape transitions.
  foreach ($prefixes in $Delta.Namespaces) {
    foreach ($path in $index.get_Keys()) {
      if ($Delta.Changes.ContainsKey($path)) { continue }
      $prefix = $path
      while ($true) {
        $shape = $null
        if ($prefixes.TryGetValue($prefix,[ref]$shape) -and
            (-not [StringComparer]::Ordinal.Equals($shape.Path,$prefix) -or $shape.Kind -ceq 'F' -or $prefix.Length -eq $path.Length)) {
          # A reviewed path that the index will not hold cannot collide: the
          # change removes it, or a newer entry of the author stays in its place.
          $entry = $Delta.Changes[$shape.Path]
          if ($null -eq $entry -or ($null -ne $entry.After -and -not $Delta.Newer.ContainsKey($shape.Path))) {
            throw "working $domain index path '$path' overlaps the reviewed namespace"
          }
        }
        $separator = $prefix.LastIndexOf([char]'/')
        if ($separator -lt 0) { break }
        $prefix = $prefix.Substring(0,$separator)
      }
    }
  }
  return [pscustomobject]@{ Expected=$expected; Update=[Text.UTF8Encoding]::new($false,$true).GetBytes($remove.ToString() + $add.ToString()) }
}

function Get-CrgProjectionIndexPin {
  param($Commands,$State,[string]$Path)
  $domain = $State.ProjectContext.Domains[$State.Domain]
  $read = $State.ProjectContext.Runtime.ReadFile
  $index = & $read -Path $Path -Maximum 67108864
  if (-not $index.Present -or $index.Bytes -isnot [byte[]]) { throw 'working index is absent' }
  $result = & $Commands['Invoke-CrgOperationGitChild'] -State $State -Arguments @('rev-parse','--path-format=absolute','--shared-index-path') -Maximum 16384
  $shared = [Text.UTF8Encoding]::new($false,$true).GetString($result.Bytes)
  if ($result.ExitCode -ne 0) { throw 'working split-index backing is indeterminate' }
  if ($shared.Length -gt 0) {
    if ($shared -cnotmatch '\A([^\r\n\x00]+)\n\z') { throw 'working split-index path is malformed' }
    $shared = $Matches[1].Replace('/','\')
    $width = if ($domain.ObjectFormat -ceq 'sha1') { 40 } else { 64 }
    if ([IO.Path]::GetFileName($shared) -cnotmatch ('\Asharedindex\.[0-9a-f]{' + $width + '}\z') -or
        (-not [StringComparer]::OrdinalIgnoreCase.Equals([IO.Path]::GetDirectoryName($shared),$domain.GitDir) -and
         -not [StringComparer]::OrdinalIgnoreCase.Equals([IO.Path]::GetDirectoryName($shared),$domain.CommonDir))) { throw 'working split-index backing is outside the domain' }
    $backing = & $read -Path $shared -Maximum 67108864
    if (-not $backing.Present -or $backing.Bytes -isnot [byte[]]) { throw 'working split-index backing is absent' }
  }
  return [pscustomobject]@{ Bytes=$index.Bytes; SharedPath=$shared }
}

function Assert-CrgProjectionEntries {
  param($Commands,$State,$Expected)
  $actual = Read-CrgProjectionIndex $Commands $State
  if ($Expected.get_Count() -ne $actual.get_Count()) { throw 'working index changed outside the approved projection' }
  foreach ($path in $Expected.get_Keys()) {
    if (-not [StringComparer]::Ordinal.Equals($Expected[$path],$actual[$path])) { throw "working index projection differs at '$path'" }
  }
}

function Initialize-CrgIndexRename {
  if ('CrgWorktreeIndex.PublicationV1' -as [type]) { return }
  # Git's lockfile must replace the index atomically, including across a
  # host crash. The source is a validated held handle; both target names are
  # fixed by the project association and relative to the retained Git dir.
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
namespace CrgWorktreeIndex {
  public static class PublicationV1 {
    [StructLayout(LayoutKind.Sequential)] struct Status { public IntPtr Code, Information; }
    [DllImport("ntdll.dll")] static extern int NtSetInformationFile(SafeFileHandle source,
      out Status status, IntPtr buffer, uint length, int infoClass);
    public static void Install(SafeFileHandle source, SafeFileHandle directory, bool privateIndex) {
      byte[] name = Encoding.Unicode.GetBytes(privateIndex ? "crg-private-index" : "index");
      int root = IntPtr.Size, length = 2 * IntPtr.Size, start = length + 4;
      byte[] info = new byte[start + name.Length + 2];
      info[0] = 1;
      Buffer.BlockCopy(BitConverter.GetBytes(name.Length), 0, info, length, 4);
      Buffer.BlockCopy(name, 0, info, start, name.Length);
      IntPtr buffer = Marshal.AllocHGlobal(info.Length);
      bool added = false;
      try {
        directory.DangerousAddRef(ref added);
        Marshal.Copy(info, 0, buffer, info.Length);
        Marshal.WriteIntPtr(buffer, root, directory.DangerousGetHandle());
        Status status;
        int result = NtSetInformationFile(source, out status, buffer, (uint)info.Length, 10);
        if (result < 0) throw new System.IO.IOException("Atomic working index rename failed (NTSTATUS " + result.ToString("X8") + ")");
      } finally {
        Marshal.FreeHGlobal(buffer);
        if (added) directory.DangerousRelease();
      }
    }
  }
}
'@
}

function Set-CrgProjectionDomain {
  param($Commands,$Operation,$State,$Pin,$Plan)
  $project = $State.ProjectContext
  $domain = $project.Domains[$State.Domain]
  $leaf = [IO.Path]::GetFileName($domain.IndexPath)
  $lockLeaf = $leaf + '.lock'
  $lockPath = $domain.IndexPath + '.lock'
  $parent = & $State.NativeModule {
    param($State,$Path)
    Enter-CrgAttributeNeutralDirectoryChain -Path $Path -Pins $State.Custody.DirectoryPins -DenyLeafRename
  } $State ([IO.Path]::GetDirectoryName($domain.IndexPath))
  Initialize-CrgIndexRename
  $inputFile = & $Commands['New-CrgCandidateControl'] $State $State.Directory 'projection.stdin' $Plan.Update
  $errno = 0; $waited = [Diagnostics.Stopwatch]::StartNew()
  while ($true) {
    $lock = [CrgAttributeNeutral.NativeV1]::CreatePublicationFileRelative($parent.Handle,$lockLeaf,[ref]$errno)
    # The author's own Git commands hold this lock for moments at a time.
    if (($null -ne $lock -and -not $lock.IsInvalid) -or $errno -notin @(80,183) -or $waited.Elapsed.TotalSeconds -ge 30) { break }
    if ($null -ne $lock) { $lock.Dispose() }
    Start-Sleep -Milliseconds 200
  }
  if ($null -eq $lock -or $lock.IsInvalid) {
    if ($null -ne $lock) { $lock.Dispose() }
    if ($errno -in @(80,183)) { throw ($script:CrgIndexLockLeftover -f $lockPath) }
    throw "working index lock could not be acquired at '$lockPath' (Win32 $errno)"
  }
  $environment = $State.EnvironmentEntries
  $published = $false
  $ownsLock = $true
  $seedIdentity = $null
  try {
    if (-not [CrgAttributeNeutral.NativeV1]::IsOrdinarySingleLinkFile($lock)) { throw 'working index lock has invalid shape' }
    # The Git lockfile excludes concurrent Git writers while Git transforms
    # the exact preceding bytes under GIT_INDEX_FILE=index.lock. Git's own
    # lock for that operation is index.lock.lock. The real index stays pinned.
    $borrow = [Microsoft.Win32.SafeHandles.SafeFileHandle]::new($lock.DangerousGetHandle(),$false)
    try {
      $stream = [IO.FileStream]::new($borrow,[IO.FileAccess]::Write)
      try { $stream.Write($Pin.Bytes,0,$Pin.Bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
    } finally { $borrow.Dispose() }
    $seedIdentity = [CrgAttributeNeutral.NativeV1]::OpenFeedbackFileRelative($parent.Handle,$lockLeaf,0,[ref]$errno)
    if ($null -eq $seedIdentity -or $seedIdentity.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::SameIdentity($lock,$seedIdentity)) { throw 'working index lock lost identity before the Git transaction' }
    $lock.Dispose(); $lock = $null; $ownsLock = $false
    $State.EnvironmentEntries = [string[]]@(
      foreach ($entry in $environment) { if (-not $entry.StartsWith('GIT_INDEX_FILE=',[StringComparison]::Ordinal)) { $entry } }
      'GIT_INDEX_FILE=' + $lockPath
    )
    $result = & $Commands['Invoke-CrgOperationGitChild'] -State $State -Arguments @('update-index','-z','--index-info') -InputRecord $inputFile -TimeoutMilliseconds 600000
    if ($result.ExitCode -ne 0 -or $result.Bytes.Length -ne 0) { throw "Git could not prepare the approved index; inspect '$lockPath'" }
    $replacement = Get-CrgProjectionIndexPin $Commands $State $lockPath
    Assert-CrgProjectionEntries $Commands $State $Plan.Expected
    $State.EnvironmentEntries = $environment
    & $Commands['Assert-CrgPairedOperationReads'] -Owner $Operation.ReadOwner
    # Reopen the exact verified replacement for rename. The live index stays
    # pinned until the new bytes and the standard Git writer lock are held.
    & $Commands['Release-CrgPairedOperationReadFiles'] -Owner $Operation.ReadOwner -Paths @($lockPath)
    $lock = [CrgAttributeNeutral.NativeV1]::OpenPublicationFileRelative($parent.Handle,$lockLeaf,[ref]$errno)
    if ($null -eq $lock -or $lock.IsInvalid -or -not [CrgAttributeNeutral.NativeV1]::IsOrdinarySingleLinkFile($lock)) { throw 'verified index lock could not be retained for publication' }
    $observed = & $State.NativeModule { param($Handle) Get-CrgOwnedBinaryFileDigest -Record @{Handle=$Handle} } $lock
    if ($observed.Length -ne $replacement.Bytes.Length -or
        -not [StringComparer]::Ordinal.Equals($observed.Sha256,(& $Commands['Get-CrgOperationGitDigest'] -Bytes $replacement.Bytes))) { throw 'index lock changed before publication' }
    $ownsLock = $true
    & $Commands['Release-CrgPairedOperationReadFiles'] -Owner $Operation.ReadOwner -Paths @($domain.IndexPath)
    [CrgWorktreeIndex.PublicationV1]::Install($lock,$parent.Handle,($State.Domain -ceq 'private'))
    $published = $true
    $lock.Dispose(); $lock = $null
    $live = Get-CrgProjectionIndexPin $Commands $State $domain.IndexPath
    if (-not [Linq.Enumerable]::SequenceEqual([byte[]]$live.Bytes,[byte[]]$replacement.Bytes) -or
        -not [StringComparer]::Ordinal.Equals($live.SharedPath,$replacement.SharedPath)) { throw 'published index differs from verified bytes or backing identity' }
    Assert-CrgProjectionEntries $Commands $State $Plan.Expected
  } catch {
    if ($null -eq $lock -and -not $published -and $null -eq $State.Session -and $null -ne $seedIdentity) {
      # A rejected Git transaction normally leaves the original create-new
      # lock untouched. Reclaim only that exact file after confirmed exit.
      $lock = [CrgAttributeNeutral.NativeV1]::OpenPublicationFileRelative($parent.Handle,$lockLeaf,[ref]$errno)
      if ($null -ne $lock -and -not $lock.IsInvalid) { $ownsLock = [CrgAttributeNeutral.NativeV1]::SameIdentity($lock,$seedIdentity) }
    }
    if (-not $ownsLock -and -not $published) {
      # An unsuccessful or unconfirmed Git child can leave either generation
      # here. Preserve the unproven file rather than unlinking by basename.
      $_.Exception.Data['CrgWorkingIndexLockPath'] = $lockPath
      Write-Warning "Working index publication did not complete; inspect '$lockPath' before retrying."
    }
    throw
  } finally {
    $State.EnvironmentEntries = $environment
    if ($null -ne $seedIdentity) { $seedIdentity.Dispose() }
    if ($null -ne $lock) {
      try {
        if ($ownsLock -and -not $published -and -not $lock.IsInvalid -and -not [CrgAttributeNeutral.NativeV1]::DeleteHeldExact($lock,$false,[ref]$errno)) { throw "working index lock remains at '$lockPath' (Win32 $errno)" }
      } finally { $lock.Dispose() }
    }
  }
}

function Invoke-CrgWorktreeIndexProjection {
  param($Operation,$CapturedInput,[switch]$Apply,[switch]$BeforeReview)
  $commands = Get-CrgProjectionCommands $Operation
  $project = $Operation.ProjectContext
  $owner = Get-CrgProjectionOwner $commands $Operation $CapturedInput
  $states = [Collections.Generic.List[object]]::new()
  $plans = @{}; $pins = @{}
  try {
    # Validate both domains before the first mutation. A failure after one
    # successful installation can be retried because reviewed entries also
    # satisfy the precondition; no working index supplies any commit tree.
    foreach ($name in @('public','private')) {
      if ($owner.Deltas.ContainsKey($name) -and $owner.Deltas[$name].Changes.get_Count() -eq 0) { continue }
      $domain = $project.Domains[$name]
      $state = & $commands['Open-CrgOperationGitState'] -ProjectContext $project -OperationLock $Operation.OperationLock -Domain $name -IndexPath $domain.IndexPath
      $states.Add($state)
      & $commands['Assert-CrgOperationGitNamespace'] -State $state
      $pins[$name] = Get-CrgProjectionIndexPin $commands $state $domain.IndexPath
      $delta = Get-CrgProjectionDelta $commands $state $owner
      $plans[$name] = Get-CrgProjectionPlan $commands $state $delta -RequireProjected:(-not ($Apply -or $BeforeReview)) -KeepNewer:$Apply
    }
    & $commands['Assert-CrgPairedOperationReads'] -Owner $Operation.ReadOwner
    if ($BeforeReview) {
      # The landing would meet the same file only after a complete review.
      $waited = [Diagnostics.Stopwatch]::StartNew()
      foreach ($state in $states) {
        $lockPath = $project.Domains[$state.Domain].IndexPath + '.lock'
        while ($plans[$state.Domain].Update.Length -gt 0 -and [IO.File]::Exists($lockPath)) {
          if ($waited.Elapsed.TotalSeconds -ge 5) { throw ($script:CrgIndexLockLeftover -f $lockPath) }
          Start-Sleep -Milliseconds 200
        }
      }
    }
    if ($Apply) {
      foreach ($state in $states) {
        if ($plans[$state.Domain].Update.Length -gt 0) { Set-CrgProjectionDomain $commands $Operation $state $pins[$state.Domain] $plans[$state.Domain] }
      }
      & $commands['Assert-CrgPairedOperationReads'] -Owner $Operation.ReadOwner
    }
  } finally {
    $failure = $null
    foreach ($state in $states) {
      try { & $commands['Close-CrgOperationGitState'] -State $state }
      catch { if ($null -eq $failure -or $null -ne $state.Session) { $failure = $_.Exception } }
    }
    if ($null -ne $failure) { throw $failure }
  }
}

function Set-CrgPairedWorktreeIndexProjection {
  [CmdletBinding()]
  param([Parameter(Mandatory=$true)]$Operation,[Parameter(Mandatory=$true)]$CapturedInput)
  Invoke-CrgWorktreeIndexProjection @PSBoundParameters -Apply
}

function Assert-CrgPairedWorktreeIndexProjection {
  [CmdletBinding()]
  param([Parameter(Mandatory=$true)]$Operation,[Parameter(Mandatory=$true)]$CapturedInput,[switch]$BeforeReview)
  Invoke-CrgWorktreeIndexProjection @PSBoundParameters
}

Export-ModuleMember -Function Set-CrgPairedWorktreeIndexProjection, Assert-CrgPairedWorktreeIndexProjection
