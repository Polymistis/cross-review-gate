# Release-local status and paired Git capture, never paired review authority.

# Windows PowerShell's Process.Start builds a redirected child's input writer
# from the cached [Console]::InputEncoding, and PowerShell decodes native
# output with the cached [Console]::OutputEncoding. The public setters also
# set the code page of the console window this process shares with the
# invoking shell, and a process killed before putting it back leaves that
# console changed, so the private cache field is set instead: the change stays
# in this process, and passing back the returned prior value (null when the
# cache was never filled) restores the earlier state exactly. For output, a
# redirected standard stream's writer that was not replaced through SetOut or
# SetError is flushed and dropped, as the setter drops it, so it is rebuilt
# with the new encoding for whoever reads the pipe. A stream attached to the
# console keeps a writer in the console's own code page, created now if it
# does not exist yet: that code page does not change, so a writer rebuilt in
# the new encoding would garble non-ASCII text there. These scripts read
# standard input only as a raw stream, never through Console.In, so the input
# reader is left alone. The fields are private (_name in .NET Framework,
# s_name in .NET Core), so a runtime with neither is refused rather than
# changing the console in their place. Several scripts carry an identical
# copy.
function Set-CrgProcessConsoleEncoding {
  param([switch]$ConsoleInput, [System.Text.Encoding]$Encoding)
  $flags = [System.Reflection.BindingFlags]'NonPublic, Static'
  $name = if ($ConsoleInput) { 'inputEncoding' } else { 'outputEncoding' }
  $prefix = @('_', 's_') | Where-Object { $null -ne [Console].GetField($_ + $name, $flags) } | Select-Object -First 1
  if ($null -eq $prefix) { throw "this .NET runtime has no private console $name cache to set" }
  $field = [Console].GetField($prefix + $name, $flags)
  $streams = @()
  if (-not $ConsoleInput) {
    foreach ($spec in @(@('out', 'isOutTextWriterRedirected', 'Out', [Console]::IsOutputRedirected), @('error', 'isErrorTextWriterRedirected', 'Error', [Console]::IsErrorRedirected))) {
      $writer = [Console].GetField($prefix + $spec[0], $flags)
      $replaced = [Console].GetField($prefix + $spec[1], $flags)
      if ($null -eq $writer -or $null -eq $replaced) { throw "this .NET runtime has no private console $($spec[0]) writer to rebuild" }
      $streams += [pscustomobject]@{ Writer = $writer; Replaced = $replaced; Property = $spec[2]; Redirected = [bool]$spec[3] }
    }
  }
  $prior = $field.GetValue($null)
  foreach ($stream in $streams) {
    if ($stream.Redirected) {
      $current = $stream.Writer.GetValue($null)
      if ($null -ne $current -and -not [bool]$stream.Replaced.GetValue($null)) {
        $current.Flush()
        $stream.Writer.SetValue($null, $null)
      }
    } else { $null = [Console]::($stream.Property) }
  }
  $field.SetValue($null, $Encoding)
  return $prior
}

# A write-only stream that keeps the first bytes up to its limit and discards
# the rest, so a Git child copying into it never blocks on a full pipe and
# never makes the capture buffer more than the limit. Exceeded means bytes
# were discarded: Invoke-CrgStatusGit stops a running child on it, and once
# the copy has finished every reader refuses an exceeded capture whatever the
# exit code, since a short or empty capture alone never shows that nothing was
# discarded. Several scripts carry their own copy under the same name and one
# process can load more than one, so whichever compiles first serves them all:
# a change to its members needs a new type name, and each copy refuses a
# loaded type that lacks a member it calls.
function Initialize-CrgBoundedSinkNative {
  if (-not ('CrgBoundedCapture.SinkV1' -as [type])) {
    Add-Type -ErrorAction Stop -TypeDefinition @'
namespace CrgBoundedCapture {
  using System;
  using System.IO;

  public sealed class SinkV1 : Stream {
    private readonly MemoryStream kept = new MemoryStream();
    private readonly long limit;
    private bool exceeded;

    public SinkV1(long limit) {
      if (limit < 0) { throw new ArgumentOutOfRangeException("limit"); }
      this.limit = limit;
    }

    public bool Exceeded { get { lock (kept) { return exceeded; } } }

    public byte[] ToArray() { lock (kept) { return kept.ToArray(); } }

    public override void Write(byte[] buffer, int offset, int count) {
      lock (kept) {
        if (exceeded) { return; }
        long room = limit - kept.Length;
        if (count > room) {
          kept.Write(buffer, offset, (int)room);
          exceeded = true;
          return;
        }
        kept.Write(buffer, offset, count);
      }
    }

    public override bool CanRead { get { return false; } }
    public override bool CanSeek { get { return false; } }
    public override bool CanWrite { get { return true; } }
    public override long Length { get { throw new NotSupportedException(); } }
    public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
    public override void Flush() { }
    public override int Read(byte[] buffer, int offset, int count) { throw new NotSupportedException(); }
    public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
    public override void SetLength(long value) { throw new NotSupportedException(); }
  }
}
'@
    if (-not ('CrgBoundedCapture.SinkV1' -as [type])) { throw 'the bounded capture stream could not be compiled' }
  }
  $sinkType = [CrgBoundedCapture.SinkV1]
  if ($null -eq $sinkType.GetConstructor([type[]]@([long])) -or $null -eq $sinkType.GetProperty('Exceeded') -or $null -eq $sinkType.GetMethod('ToArray')) {
    throw 'a loaded CrgBoundedCapture.SinkV1 lacks a member this copy calls; a changed copy needs a new type name'
  }
}

# Whether a started Git child has exited and every holder of its output pipes
# has closed them. The root's exit alone does not show that: Git for
# Windows' launcher can be stopped while its worker, which inherits the pipes
# and holds them until it exits, runs on. Stdout and stderr reach end of file
# only once every holder of their write ends has closed them; a process that
# holds neither pipe is outside what this shows. The stop is
# attempted first, whatever follows: the root is killed and its input closed,
# so a child waiting for more input can end. A stdout read the caller
# abandoned (PendingRead) must settle before stdout is drained, since a
# stream takes one read at a time; then a stream whose copy was never started
# is drained, and the root's exit and both copies' completion at end of file
# are awaited, each within the bound. A wait that runs out, a copy that ended
# in a read error, or a probe that throws returns $false; the caller then
# keeps what the child could be using and raises the failure as uncertain.
# The bound is long on purpose: a loaded machine can take many seconds to end
# a killed child, and an uncertain failure leaves the project's gate worker
# holding the project until the worker process is ended by hand.
# Every copy of this function must stay byte-identical.
function Test-CrgGitChildQuiescent {
  param([System.Diagnostics.Process]$Process, [object]$OutputCopy, [object]$ErrorCopy, [object]$PendingRead, [int]$Milliseconds = 60000)
  try {
    if (-not $Process.HasExited) { try { $Process.Kill() } catch { } }
    if ($Process.StartInfo.RedirectStandardInput) { try { $Process.StandardInput.Close() } catch { } }
    if ($null -ne $PendingRead) {
      try { if (-not $PendingRead.Wait($Milliseconds)) { return $false } } catch { }
    }
    if ($null -eq $OutputCopy) { $OutputCopy = $Process.StandardOutput.BaseStream.CopyToAsync([System.IO.Stream]::Null) }
    if ($null -eq $ErrorCopy) { $ErrorCopy = $Process.StandardError.BaseStream.CopyToAsync([System.IO.Stream]::Null) }
    if (-not $Process.WaitForExit($Milliseconds)) { return $false }
    $copies = [System.Threading.Tasks.Task[]]@($OutputCopy, $ErrorCopy)
    if (-not [System.Threading.Tasks.Task]::WaitAll($copies, $Milliseconds)) { return $false }
    foreach ($copy in $copies) { if ($copy.Status -ne [System.Threading.Tasks.TaskStatus]::RanToCompletion) { return $false } }
    return $true
  } catch { return $false }
}

function New-CrgStatusGitStartInfo {
  param([string[]]$Arguments, [string]$GitExe, [string]$IndexPath, [string]$HistoryControlPath,
    [AllowNull()][AllowEmptyCollection()][byte[]]$InputBytes)
  $git = $GitExe
  if ([string]::IsNullOrEmpty($git)) { $git = Get-CrgCentralGitExecutable }
  $quoted = foreach ($argument in $Arguments) {
    if ($null -eq $argument -or $argument.Contains([char]0)) { throw 'status Git argument is invalid' }
    $escaped = [regex]::Replace($argument, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    '"' + $escaped + '"'
  }
  $start = New-Object Diagnostics.ProcessStartInfo
  $start.FileName = $git; $start.Arguments = (@('--no-pager') + @($quoted)) -join ' '
  $start.UseShellExecute = $false; $start.CreateNoWindow = $true
  $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
  $start.RedirectStandardInput = $null -ne $InputBytes
  foreach ($name in @($start.EnvironmentVariables.Keys)) {
    if ($name -imatch '^GIT_') { $start.EnvironmentVariables.Remove($name) }
  }
  $start.EnvironmentVariables['GIT_NO_REPLACE_OBJECTS'] = '1'
  $start.EnvironmentVariables['GIT_NO_LAZY_FETCH'] = '1'
  $start.EnvironmentVariables['GIT_CONFIG_NOSYSTEM'] = '1'
  $start.EnvironmentVariables['GIT_CONFIG_SYSTEM'] = 'NUL'
  $start.EnvironmentVariables['GIT_CONFIG_GLOBAL'] = 'NUL'
  $start.EnvironmentVariables['GIT_OPTIONAL_LOCKS'] = '0'
  if (-not [string]::IsNullOrEmpty($IndexPath)) {
    Assert-CrgContextAbsolutePath -Path $IndexPath
    $start.EnvironmentVariables['GIT_INDEX_FILE'] = $IndexPath
  }
  if (-not [string]::IsNullOrEmpty($HistoryControlPath)) {
    Assert-CrgContextAbsolutePath -Path $HistoryControlPath
    $start.EnvironmentVariables['GIT_GRAFT_FILE'] = $HistoryControlPath
    $start.EnvironmentVariables['GIT_SHALLOW_FILE'] = $HistoryControlPath
  }
  return $start
}

function Invoke-CrgStatusGit {
  param([string[]]$Arguments, [int]$Maximum = 65536, [string]$GitExe, [string]$IndexPath, [string]$HistoryControlPath,
    [AllowNull()][AllowEmptyCollection()][byte[]]$InputBytes, [string[]]$PeerArguments)
  $startArgs = @{ GitExe = $GitExe; IndexPath = $IndexPath; HistoryControlPath = $HistoryControlPath; InputBytes = $InputBytes }
  $starts = @(New-CrgStatusGitStartInfo -Arguments $Arguments @startArgs)
  if ($PSBoundParameters.ContainsKey('PeerArguments')) {
    if ($null -ne $InputBytes -or $IndexPath -or $HistoryControlPath -or -not $PeerArguments.Count) { throw 'paired status reads require independent read-only arguments' }
    $starts += New-CrgStatusGitStartInfo -Arguments $PeerArguments @startArgs
  }
  Initialize-CrgBoundedSinkNative
  $children = @()
  $failure = $null
  try {
    foreach ($start in $starts) {
      $process = New-Object Diagnostics.Process
      $child = @{
        Process = $process; Started = $false; Confirmed = $false; Copy = $null; ErrorCopy = $null
        Output = New-Object CrgBoundedCapture.SinkV1 ([long]$Maximum)
        Errors = New-Object CrgBoundedCapture.SinkV1 ([long]65536)
        Deadline = $null; PipeDeadline = $null
      }
      $children += $child
      $process.StartInfo = $start
      # Framework constructs an auto-flushing stdin writer before BaseStream is
      # available. Reuse bootstrap's no-preamble construction and restore rule.
      $priorInputEncoding = $null; $switchedInput = $false
      if ($null -ne $InputBytes -and $null -eq $start.PSObject.Properties['StandardInputEncoding']) {
        $priorInputEncoding = Set-CrgProcessConsoleEncoding -ConsoleInput -Encoding ([Text.UTF8Encoding]::new($false)); $switchedInput = $true
      } elseif ($null -ne $InputBytes) { $start.StandardInputEncoding = [Text.UTF8Encoding]::new($false) }
      try { $child.Started = $process.Start() }
      finally { if ($switchedInput) { $null = Set-CrgProcessConsoleEncoding -ConsoleInput -Encoding $priorInputEncoding } }
      if (-not $child.Started) { throw 'status Git launch failed' }
      $child.Copy = $process.StandardOutput.BaseStream.CopyToAsync($child.Output)
      $child.ErrorCopy = $process.StandardError.BaseStream.CopyToAsync($child.Errors)
      if ($null -ne $InputBytes) {
        try { $process.StandardInput.BaseStream.Write($InputBytes, 0, $InputBytes.Length) }
        finally { $process.StandardInput.Close() }
      }
      # Far above a healthy command, also on a loaded machine: an expiry kills
      # the child, and a killed Git can leave a lock file behind.
      $child.Deadline = [DateTime]::UtcNow.AddSeconds(120)
    }
    $pending = $children.Count
    while ($pending -gt 0) {
      foreach ($child in $children) {
        if ($child.Confirmed) { continue }
        if (-not $child.Process.WaitForExit(50) -and -not $child.Process.HasExited) {
          if ($child.Output.Exceeded) { throw 'status Git output exceeds the requested bound' }
          if ($child.Errors.Exceeded) { throw 'status Git error output exceeds its bound' }
          if ([DateTime]::UtcNow -ge $child.Deadline) { throw 'status Git command timed out' }
          continue
        }
        # An exited root can leave a worker holding either pipe.
        if ($null -eq $child.PipeDeadline) { $child.PipeDeadline = [DateTime]::UtcNow.AddSeconds(10) }
        if (-not [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($child.Copy, $child.ErrorCopy), 50)) {
          if ([DateTime]::UtcNow -ge $child.PipeDeadline) { throw 'status Git output did not reach end of file after the root exited' }
          continue
        }
        $child.Confirmed = $true
        if ($child.Process.ExitCode -ne 0) { throw "status Git failed ($($child.Process.ExitCode)): $([Text.UTF8Encoding]::new($false).GetString($child.Errors.ToArray()))" }
        if ($child.Output.Exceeded) { throw 'status Git output exceeds the requested bound' }
        if ($child.Errors.Exceeded) { throw 'status Git error output exceeds its bound' }
        $pending--
      }
    }
    if ($children.Count -eq 1) { return ,([byte[]]$children[0].Output.ToArray()) }
    return ,@($children[0].Output.ToArray(), $children[1].Output.ToArray())
  } catch { $failure = $_.Exception; throw }
  finally {
    # Keep every unconfirmed process reachable through the exception chain
    # walked by Save-CrgUncertainCentralOperation, including a started peer
    # whose pipe setup failed before either copy task was recorded.
    $cleanupFailure = $null
    foreach ($child in $children) {
      if ($child.Started -and -not $child.Confirmed -and -not (Test-CrgGitChildQuiescent -Process $child.Process -OutputCopy $child.Copy -ErrorCopy $child.ErrorCopy)) {
        $cleanupFailure = [InvalidOperationException]::new('status Git cleanup could not confirm that the child exited and every holder of its output pipes closed them', $failure)
        $cleanupFailure.Data['CrgUncertainGitChild'] = $child.Process
        $failure = $cleanupFailure
      } else {
        try { $child.Process.Dispose() }
        catch {
          $cleanupFailure = [InvalidOperationException]::new('status Git process disposal failed', $failure)
          $cleanupFailure.Data['CrgGitDisposeFailure'] = $_.Exception
          $failure = $cleanupFailure
        }
      }
    }
    if ($null -ne $cleanupFailure) { throw $cleanupFailure }
  }
}

# True when the failure, or an inner exception of it, carries one of the
# markers Save-CrgUncertainCentralOperation retains an operation for: a cleanup
# that sees one keeps what a possibly live child uses instead of releasing it.
function Test-CrgContextUncertainFailure {
  param([Exception]$Failure)
  for ($cause = $Failure; $null -ne $cause; $cause = $cause.InnerException) {
    foreach ($key in $cause.Data.Keys) {
      if ([System.Linq.Enumerable]::Contains([string[]]@('CrgPairedProcessSession', 'CrgPairRetentionUncertainReference', 'CrgUncertainGitChild', 'CrgPairedStageReadOwner'), [string]$key, [System.StringComparer]::Ordinal)) { return $true }
    }
  }
  return $false
}

function Get-CrgStatusGitLine {
  param([string[]]$Arguments, [string]$GitExe, [string]$IndexPath)
  $bytes = Invoke-CrgStatusGit -Arguments $Arguments -Maximum 16384 -GitExe $GitExe -IndexPath $IndexPath
  return ConvertFrom-CrgStatusGitLine -Bytes $bytes
}

function ConvertFrom-CrgStatusGitLine {
  param([byte[]]$Bytes)
  $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
  if ($text -cnotmatch '\A[^\r\n]+\r?\n?\z') { throw 'status Git returned other than one complete line' }
  return $text.TrimEnd([char[]]@(13, 10))
}

function Get-CrgStatusGitWorktreePaths {
  param([string]$Root, [string]$GitExe, [switch]$IncludeCommonDir)
  $arguments = @('-C', $Root, 'rev-parse', '--show-toplevel', '--absolute-git-dir')
  $pathCount = 2
  if ($IncludeCommonDir) {
    # --path-format applies only to subsequent flags. Keep the standalone
    # path semantics of the worktree root and Git directory queries.
    $arguments += @('--path-format=absolute', '--git-common-dir')
    $pathCount++
  }
  foreach ($line in (Get-CrgStatusGitLines -Arguments $arguments -Count $pathCount -GitExe $GitExe)) {
    $line.Replace('/', '\')
  }
}

$script:CrgGroupedStatusGitLineMaximum = 16384

function Get-CrgStatusGitLines {
  param([string[]]$Arguments, [int]$Count, [string]$GitExe)
  $bytes = Invoke-CrgStatusGit -Arguments $Arguments -Maximum ($Count * $script:CrgGroupedStatusGitLineMaximum) -GitExe $GitExe
  return ConvertFrom-CrgStatusGitLines -Bytes $bytes -Count $Count
}

function ConvertFrom-CrgStatusGitLines {
  param([byte[]]$Bytes, [int]$Count)
  $utf8 = [Text.UTF8Encoding]::new($false, $true)
  $text = $utf8.GetString($Bytes)
  $records = [regex]::Matches($text, '\G[^\r\n]+\r?(?:\n|\z)')
  if ($records.Count -ne $Count -or ($records[$Count - 1].Index + $records[$Count - 1].Length) -ne $text.Length) { throw 'status Git returned malformed grouped output lines' }
  foreach ($record in $records) {
    if ($utf8.GetByteCount($record.Value) -gt $script:CrgGroupedStatusGitLineMaximum) { throw 'status Git output exceeds the requested bound' }
    $record.Value.TrimEnd([char[]]@(13, 10))
  }
}

function Get-CrgStatusBlobRequest {
  param([string[]]$Git, [string]$Commit, [string]$Path, [int]$Maximum, [string]$GitExe)
  $row = Get-CrgStatusGitLine -Arguments (@($Git) + @('ls-tree', '--full-tree', $Commit, '--', $Path)) -GitExe $GitExe
  if ($row -cnotmatch ('\A(100644|100755) blob (?<o>[0-9a-f]{40}|[0-9a-f]{64})\t' + [regex]::Escape($Path) + '\z')) { throw "status document '$Path' is not a regular Git blob" }
  $oid = $Matches['o']
  if ($oid -match '\A0+\z') { throw "status document '$Path' has an invalid Git object identity" }
  return [pscustomobject]@{ Oid = $oid; Type = 'blob'; Maximum = $Maximum }
}

function Get-CrgStatusBlob {
  param([string[]]$Git, [string]$Commit, [string]$Path, [int]$Maximum, [string]$GitExe)
  $request = Get-CrgStatusBlobRequest @PSBoundParameters
  $objects = Read-CrgCentralGitObjectBatch -GitExe $GitExe -Prefix $Git -OidWidth $request.Oid.Length -Ordered @($request)
  return ,([byte[]]$objects[$request.Oid])
}

function Read-CrgStatusConfiguration {
  param([string[]]$Git, [string]$Commit, [string]$GitExe)
  $bytes = Get-CrgStatusBlob -Git $Git -Commit $Commit -Path '.crg-project/project.conf' -Maximum 65536 -GitExe $GitExe
  return Read-CrgProjectConfigBytes -Bytes $bytes
}

function Get-CrgCentralProjectStatus {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][string]$TargetRepo, [Parameter(Mandatory = $true)][object]$Context,
    [string]$GitExe, [switch]$ForOperation)
  if ($null -eq $Context -or $Context.ReadFile -isnot [scriptblock] -or $Context.Id -cnotmatch '\A[0-9a-f]{64}\z') { throw 'status requires the live launcher context' }
  if ($TargetRepo -cnotmatch '\A[A-Za-z]:\\' -or $TargetRepo.Contains('/')) { throw 'TargetRepo must be a canonical absolute local worktree root' }
  $root = [IO.Path]::GetFullPath($TargetRepo)
  $publicGit = @('-C', $root)
  $actualRoot, $gitDir, $commonDir = Get-CrgStatusGitWorktreePaths -Root $root -GitExe $GitExe -IncludeCommonDir
  if (-not [string]::Equals($actualRoot, $root, [StringComparison]::OrdinalIgnoreCase)) { throw 'TargetRepo is not the actual public worktree root' }
  $attachmentFile = & $Context.ReadFile -Path (Join-Path $gitDir 'crg-attachment') -Maximum 16384 -AllowAbsent
  $result = [ordered]@{
    RuntimeStore = $Context.Store; RuntimeRelease = $Context.Id; RuntimeVersion = $Context.Manifest.Version
    PublicRoot = $root; PublicGitDir = $gitDir; PublicCommonDir = $commonDir
    Attachment = 'absent'; Enforcement = 'unattached; no central governance admission'
  }
  if (-not $attachmentFile.Present) { return [pscustomobject]$result }
  $attachment = Read-CrgAttachmentBytes -Bytes $attachmentFile.Bytes
  Assert-CrgPrivateStorageLocation -PublicRoot $root -PublicGitDir $gitDir -PublicCommonDir $commonDir -PrivateGitDir $attachment.PrivateGitDir
  if (-not [string]::Equals($attachment.RuntimeStore, $Context.Store, [StringComparison]::OrdinalIgnoreCase)) { throw 'attachment selects another central store' }
  if ($ForOperation) {
    $publicRef = $attachment.PublicRef
    Assert-CrgCentralPublicHead -Context $Context -PublicGitDir $gitDir -PublicRef $publicRef
  } else {
    $publicRef = Get-CrgStatusGitLine -Arguments ($publicGit + @('symbolic-ref', '-q', 'HEAD')) -GitExe $GitExe
    # Ordinal: -ceq/-cne compare by culture and ignore characters such as U+00AD.
    if (-not [string]::Equals($publicRef, $attachment.PublicRef, [StringComparison]::Ordinal)) { throw 'public branch differs from the recorded private association' }
  }
  $privateGit = @('-C', $root, "--git-dir=$($attachment.PrivateGitDir)", "--work-tree=$root")
  $privateCommon = (Get-CrgStatusGitLine -Arguments ($privateGit + @('rev-parse', '--path-format=absolute', '--git-common-dir')) -GitExe $GitExe).Replace('/', '\')
  if (-not [string]::Equals($privateCommon, $attachment.PrivateGitDir, [StringComparison]::OrdinalIgnoreCase) -or
      [string]::Equals($privateCommon, $commonDir, [StringComparison]::OrdinalIgnoreCase)) { throw 'attachment must select a distinct private Git database root' }
  foreach ($database in @($commonDir, $privateCommon)) {
    $alternates = & $Context.ReadFile -Path (Join-Path $database 'objects\info\alternates') -Maximum 16384 -AllowAbsent
    if ($alternates.Present -and $alternates.Bytes.Length -gt 0) { throw 'public/private object alternates are unsupported' }
  }
  $commits = Invoke-CrgStatusGit -Arguments ($publicGit + @('rev-parse', '--verify', "$publicRef^{commit}")) `
    -PeerArguments ($privateGit + @('rev-parse', '--verify', "$($attachment.PrivateRef)^{commit}")) -Maximum 16384 -GitExe $GitExe
  $publicCommit = ConvertFrom-CrgStatusGitLine -Bytes $commits[0]
  $privateCommit = ConvertFrom-CrgStatusGitLine -Bytes $commits[1]
  if ($publicCommit -cnotmatch '\A([0-9a-f]{40}|[0-9a-f]{64})\z' -or $privateCommit -cnotmatch '\A([0-9a-f]{40}|[0-9a-f]{64})\z') { throw 'status commit identity is malformed' }
  if (-not $ForOperation) { $config = Read-CrgStatusConfiguration -Git $privateGit -Commit $privateCommit -GitExe $GitExe }
  $pending = & $Context.ReadFile -Path (Join-Path $gitDir 'crg-handoff') -Maximum 65536 -AllowAbsent
  $pair = & $Context.ReadFile -Path (Join-Path $gitDir 'crg-pair') -Maximum 65536 -AllowAbsent
  $discovery = foreach ($path in @('AGENTS.md', 'CLAUDE.md')) {
    $file = & $Context.ReadFile -Path (Join-Path $root $path) -Maximum 16777216 -AllowAbsent
    [pscustomobject]@{ Path = $path; Present = $file.Present }
  }
  $result.Attachment = 'validated association; inspection only'
  $result.ProjectId = $attachment.ProjectId
  $result.PublicRef = $publicRef; $result.PublicCommit = $publicCommit
  $result.PrivateGitDir = $privateCommon; $result.PrivateRef = $attachment.PrivateRef; $result.PrivateCommit = $privateCommit
  if (-not $ForOperation) {
    $result.Configuration = $config; $result.ConfigurationSource = ('{0}:.crg-project/project.conf' -f $privateCommit)
  }
  $result.GoverningState = 'not established by status; private HEAD is not approval'
  $result.PendingHandoff = $pending.Present; $result.CompletedPairRecord = $pair.Present
  $result.Enforcement = if ($pending.Present) { 'pending publication; Resume required' } else { 'metadata inspected; Open validates completed-pair admission' }
  $result.DiscoveryFiles = @($discovery)
  return [pscustomobject]$result
}

# A failure raised for a Git child or native session whose exit was not
# confirmed can come from status or admission, before any operation owner
# calls RetainFailure, so it is called here. An installed launcher's bytes are
# fixed at first installation and routine activation keeps them, so a
# launcher that predates its own uncertain-failure guard keeps the runtime
# leases only through this release-local call.
function Invoke-CrgCentralOperation {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][string]$TargetRepo,
    [Parameter(Mandatory = $true)][object]$Operation,
    [Parameter(Mandatory = $true)][object]$Context)
  try { return Invoke-CrgCentralOperationRequest -TargetRepo $TargetRepo -Operation $Operation -Context $Context }
  catch {
    if ((Test-CrgContextUncertainFailure -Failure $_.Exception) -and -not $_.Exception.Data.Contains('CrgCentralRuntimeOwners') -and $Context.RetainFailure -is [scriptblock]) {
      $_.Exception.Data['CrgCentralRuntimeOwners'] = & $Context.RetainFailure
    }
    throw
  }
}

function Write-CrgPhaseTiming {
  param([Diagnostics.Stopwatch]$Timer, [string]$Phase)
  if ($null -eq $Timer) { return }
  $Timer.Stop()
  # Progress and its fallback diagnostic are best effort during publication.
  try { Write-Host "[crg-timing] phase=$Phase elapsed-ms=$($Timer.ElapsedMilliseconds)" -ErrorAction Stop }
  catch { try { [Console]::Error.WriteLine("[crg-timing] WARN: timing output for phase '$Phase' failed ($($_.Exception.Message))") } catch { } }
  $Timer.Restart()
}

function Invoke-CrgCentralOperationRequest {
  param([string]$TargetRepo, [object]$Operation, [object]$Context)
  if ($null -eq $Operation -or -not [System.Linq.Enumerable]::Contains([string[]]@('Open', 'Status', 'Stage', 'Commit', 'Review', 'ReviewAndCommit', 'Resume', 'Attach', 'PushCheck'), [string]$Operation.Name, [System.StringComparer]::Ordinal)) { throw 'central operation is invalid' }
  $hostAdmission = if ($null -ne $Context.PSObject.Properties['HostAdmission']) { $Context.HostAdmission } else { $null }
  $phaseTimer = if ($null -ne $hostAdmission -and $Operation.Name -cin @('Open', 'Stage', 'Commit', 'Review', 'ReviewAndCommit')) { [Diagnostics.Stopwatch]::StartNew() }
  if ($Operation.Name -ceq 'Status' -and $null -eq $hostAdmission) { return Get-CrgCentralProjectStatus -TargetRepo $TargetRepo -Context $Context }
  if ($Operation.Name -ceq 'Resume' -and $null -eq $Context.PSObject.Properties['ResumeHandoffSha256']) {
    # Only the release that recorded a handoff resumes it. Releases are not
    # upgraded from one to the next (operator decision 2026-11-28), so an
    # operation left pending under another release is lost; do not restore a
    # dispatch into the recorded release here.
    $prefix = @('-C', $TargetRepo)
    $actualRoot = (Get-CrgStatusGitLine -Arguments ($prefix + @('rev-parse', '--show-toplevel'))).Replace('/', '\')
    if (-not [string]::Equals($actualRoot, $TargetRepo, [StringComparison]::OrdinalIgnoreCase)) { throw 'Resume target is not the actual public worktree root' }
    $gitDir = (Get-CrgStatusGitLine -Arguments ($prefix + @('rev-parse', '--absolute-git-dir'))).Replace('/', '\')
    Assert-CrgContextAbsolutePath -Path $gitDir
    $pending = & $Context.ReadFile -Path (Join-Path $gitDir 'crg-handoff') -Maximum 16384
    try {
      $text = [Text.UTF8Encoding]::new($false, $true).GetString($pending.Bytes)
      $identities = [regex]::Matches($text, '(?m)^runtime-manifest-sha256 ([0-9a-f]{64})$')
      if ($text -cnotmatch '\A(?:crg-handoff v1|crg-first-attachment-handoff v1)\n' -or $identities.Count -ne 1) { throw 'Resume requires a bounded recorded runtime identity' }
      $id = $identities[0].Groups[1].Value
      $sha = [Security.Cryptography.SHA256]::Create()
      try { $handoffDigest = ([BitConverter]::ToString($sha.ComputeHash($pending.Bytes))).Replace('-', '').ToLowerInvariant() }
      finally { $sha.Dispose() }
    } finally { $pending.Stream.Dispose() }
    if (-not [string]::Equals($id, $Context.Id, [StringComparison]::Ordinal)) { throw 'Resume refuses a pending operation that a release other than the active one recorded' }
    $Context | Add-Member -NotePropertyName ResumeHandoffSha256 -NotePropertyValue $handoffDigest
  }
  Import-CrgCentralOperationModules -Context $Context -OperationName $Operation.Name
  if ($null -ne $hostAdmission) { Install-CrgHostOperationReadGuard -Context $Context }
  if ($Operation.Name -ceq 'Status') {
    $binding = $hostAdmission.Binding
    $roots = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in @($binding.Root, $binding.GitDir, $binding.CommonDir)) { $null = $roots.Add($path) }
    if ([IO.Directory]::Exists($binding.PrivateGitDir)) { $null = $roots.Add($binding.PrivateGitDir) }
    $statusLock = $null; $statusReads = $null; $statusRetained = $false
    try {
      $statusLock = Open-CrgPairedOperationLock -PublicGitDirectory $binding.GitDir
      $statusReads = Open-CrgPairedOperationReads -Runtime $Context -OperationLock $statusLock -ProjectRoots ([string[]]@($roots))
      return Get-CrgCentralProjectStatus -TargetRepo $TargetRepo -Context $statusReads.Runtime
    } catch {
      $statusRetained = Test-CrgContextUncertainFailure -Failure $_.Exception
      throw
    } finally {
      if (-not $statusRetained) {
        try { if ($null -ne $statusReads) { Close-CrgPairedOperationReads -Owner $statusReads } }
        finally { if ($null -ne $statusLock) { Close-CrgPairedOperationLock -Lock $statusLock } }
      }
    }
  }
  $ordinaryStageAdmission = $false
  if ($Operation.Name -ceq 'Stage' -and $null -ne $hostAdmission) {
    $selectors = $hostAdmission.Binding.Selectors
    $active = @($selectors | Where-Object { [string]::Equals($_.Name, 'attachment', [StringComparison]::Ordinal) })
    $pending = @($selectors | Where-Object { [string]::Equals($_.Name, 'pending', [StringComparison]::Ordinal) })
    $ordinaryStageAdmission = $active.Count -eq 1 -and $pending.Count -eq 1 -and
      $active[0].Present -is [bool] -and $active[0].Present -and $pending[0].Present -is [bool] -and -not $pending[0].Present
  }
  # The ordinary opener rechecks the admitted selectors under its project lock.
  # A present proposal still needs the preliminary launcher's lifetime read lease.
  if ($Operation.Name -ceq 'Stage' -and -not $ordinaryStageAdmission) {
    $actualRoot, $gitDir = Get-CrgStatusGitWorktreePaths -Root $TargetRepo
    if (-not [string]::Equals($actualRoot, $TargetRepo, [StringComparison]::OrdinalIgnoreCase)) { throw 'Stage target is not the actual public worktree root' }
    $attachment = & $Context.ReadFile -Path (Join-Path $gitDir 'crg-attachment') -Maximum 16384 -AllowAbsent
    $proposal = & $Context.ReadFile -Path (Join-Path $gitDir 'crg-attachment-pending') -Maximum 16384 -AllowAbsent
    if ($attachment.Present -and $proposal.Present -and -not [Linq.Enumerable]::SequenceEqual([byte[]]$attachment.Bytes, [byte[]]$proposal.Bytes)) { throw 'Stage refuses conflicting active and pending attachment records' }
    if (-not $attachment.Present -and $proposal.Present) {
      if ($Operation.All) { throw 'pending attachment staging requires explicit paths; All is unsupported' }
      return Invoke-CrgCentralPendingAttachmentStage -TargetRepo $TargetRepo -Context $Context -Paths $Operation.Paths -PhaseTimer $phaseTimer
    }
  }
  if ($Operation.Name -cin @('Review', 'ReviewAndCommit')) {
    return Invoke-CrgCentralWorktreeReview -TargetRepo $TargetRepo -Context $Context -Request $Operation -PhaseTimer $phaseTimer
  }
  switch -CaseSensitive ($Operation.Name) {
    'Commit' { return Invoke-CrgCentralCommit -TargetRepo $TargetRepo -Context $Context -MessageFile $Operation.MessageFile -AuthoringAgent $Operation.AuthoringAgent -PhaseTimer $phaseTimer }
    'Attach' { return Invoke-CrgCentralAttach -TargetRepo $TargetRepo -Context $Context -MessageFile $Operation.MessageFile -AuthoringAgent $Operation.AuthoringAgent -PrivateGitDir $Operation.PrivateGitDir }
    'Resume' { return Invoke-CrgCentralResume -TargetRepo $TargetRepo -Context $Context }
  }
  $owned = $null; $hookEnvironment = $null
  $retained = $false
  try {
    if ($Operation.Name -ceq 'PushCheck') {
      $hookEnvironment = Enter-CrgCentralPushEnvironment -TargetRepo $TargetRepo -Context $Context
      $TargetRepo = $hookEnvironment.Root
    }
    $owned = Open-CrgPairedProjectOperation -TargetRepo $TargetRepo -Runtime $Context -MeasureAdmission:($null -ne $phaseTimer)
    switch -CaseSensitive ($Operation.Name) {
      'Stage' {
        if ($null -ne $phaseTimer) { Write-CrgPhaseTiming -Timer $phaseTimer -Phase 'stage.admission' }
        if ($Operation.All) { Invoke-CrgPairedStage -Operation $owned -All -PhaseTimer $phaseTimer }
        else { Invoke-CrgPairedStage -Operation $owned -Paths $Operation.Paths -PhaseTimer $phaseTimer }
        break
      }
      'PushCheck' {
        Assert-CrgCentralCapturedPrivateConfiguration -ProjectContext $owned.ProjectContext
        return Invoke-CrgCentralPushCheck -ProjectContext $owned.ProjectContext -OperationLock $owned.OperationLock -InputBytes $Operation.PushInput -RemoteName $Operation.PushRemoteName -RemoteLocation $Operation.PushRemoteLocation
      }
      'Open' {
        Write-CrgPhaseTiming -Timer $phaseTimer -Phase 'open.admission'
        return Get-CrgCentralOpenState -Operation $owned -PhaseTimer $phaseTimer
      }
    }
  } catch {
    $publication = @(Get-Command Invoke-CrgCentralCommit -Module central-publication -CommandType Function -ListImported)[0]
    $retained = & $publication.Module { param($Owner, $Failure) Save-CrgUncertainCentralOperation -Operation $Owner -Failure $Failure } $owned $_.Exception
    throw
  } finally {
    try { if (-not $retained -and $null -ne $owned) { Close-CrgPairedProjectOperation -Operation $owned } }
    finally {
      if ($null -ne $hookEnvironment) {
        foreach ($name in $hookEnvironment.Saved.Keys) { [Environment]::SetEnvironmentVariable($name, $hookEnvironment.Saved[$name], [EnvironmentVariableTarget]::Process) }
      }
    }
  }
  if ($Operation.Name -ceq 'Stage' -and $null -ne $phaseTimer) { Write-CrgPhaseTiming -Timer $phaseTimer -Phase 'stage.finalization' }
}

function Enter-CrgCentralPushEnvironment {
  param([string]$TargetRepo, [object]$Context)
  # Git exports repository selectors when invoking native hooks. Only exact
  # redundant selectors for this explicit public root are normalized here;
  # caller config/object/attribute overrides still reach the ordinary refusal.
  # Git-for-Windows pwd -W supplies drive-qualified forward-slash spelling.
  # Normalize that representation only, then corroborate the actual root.
  if ([string]::IsNullOrWhiteSpace($TargetRepo)) { throw 'pre-push requires an explicit public root' }
  $TargetRepo = $TargetRepo.Replace('/', '\')
  Assert-CrgContextAbsolutePath -Path $TargetRepo
  $gitExe = Get-CrgCentralGitExecutable
  $prefix = @('-C', $TargetRepo)
  $root = (Get-CrgStatusGitLine -Arguments ($prefix + @('rev-parse', '--show-toplevel')) -GitExe $gitExe).Replace('/', '\')
  if (-not [string]::Equals($root, $TargetRepo, [StringComparison]::OrdinalIgnoreCase)) { throw 'pre-push selector normalization requires the actual explicit public root' }
  $expected = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
  $expected['GIT_DIR'] = (Get-CrgStatusGitLine -Arguments ($prefix + @('rev-parse', '--absolute-git-dir')) -GitExe $gitExe).Replace('/', '\')
  $expected['GIT_COMMON_DIR'] = (Get-CrgStatusGitLine -Arguments ($prefix + @('rev-parse', '--path-format=absolute', '--git-common-dir')) -GitExe $gitExe).Replace('/', '\')
  $expected['GIT_WORK_TREE'] = $root
  $expected['GIT_EXEC_PATH'] = (Get-CrgStatusGitLine -Arguments @('--exec-path') -GitExe $gitExe).Replace('/', '\')
  $expected['GIT_INDEX_FILE'] = Join-Path $expected['GIT_DIR'] 'index'
  $session = @(Get-Command Invoke-CrgPairedReviewSession -Module paired-review-session -CommandType Function -ListImported -ErrorAction Stop)
  if ($session.Count -ne 1 -or -not [string]::Equals($session[0].Module.Path, $Context.Payloads['scripts/paired-review-session.psm1'].Path, [StringComparison]::Ordinal)) { throw 'pre-push requires the retained raw environment reader' }
  $raw = & $session[0].Module { $null = Get-CrgPairedSessionEnvironment; return ,([CrgPairedSession.EnvironmentV1]::Capture()) }
  $saved = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
  foreach ($entry in $raw) {
    if ([string]::IsNullOrEmpty($entry)) { throw 'pre-push environment entry is empty' }
    $separator = if ($entry.StartsWith('=', [StringComparison]::Ordinal)) { $entry.IndexOf([char]'=', 1) } else { $entry.IndexOf([char]'=') }
    if ($separator -le 0) { throw 'pre-push environment entry has invalid grammar' }
    $name = $entry.Substring(0, $separator); $value = $entry.Substring($separator + 1)
    if (-not $expected.ContainsKey($name) -and -not [string]::Equals($name, 'GIT_PREFIX', [StringComparison]::OrdinalIgnoreCase)) { continue }
    if ($saved.ContainsKey($name)) { throw 'pre-push environment has duplicate repository selectors' }
    if ([string]::Equals($name, 'GIT_PREFIX', [StringComparison]::OrdinalIgnoreCase)) {
      if ($value.Length -ne 0) { throw 'pre-push Git prefix is not the public root' }
    } else {
      if ([string]::IsNullOrWhiteSpace($value) -or $value -match '[\x00-\x1f\x7f]') { throw "pre-push selector '$name' is invalid" }
      $path = $value.Replace('/', '\')
      if (-not [IO.Path]::IsPathRooted($path)) { $path = Join-Path $root $path }
      $path = [IO.Path]::GetFullPath($path)
      Assert-CrgContextAbsolutePath -Path $path
      if (-not [string]::Equals($path, $expected[$name], [StringComparison]::OrdinalIgnoreCase)) { throw "pre-push selector '$name' disagrees with the captured public namespace" }
    }
    $saved.Add($name, $value)
  }
  try {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $null, [EnvironmentVariableTarget]::Process) }
  } catch {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name], [EnvironmentVariableTarget]::Process) }
    throw
  }
  return [pscustomobject]@{ Root = $root; Saved = $saved }
}

function Import-CrgCentralOperationModules {
  param([object]$Context, [string]$OperationName)
  $modules = @('private-governance', 'paired-governance', 'paired-tree', 'review-preparation',
      'project-preparation', 'paired-review-input', 'paired-diff', 'paired-process', 'paired-operation',
      'paired-preparation', 'paired-review-session', 'paired-retention', 'paired-project-operation',
      'paired-git-operation', 'paired-stage', 'paired-state', 'paired-resume-state',
      'first-attachment-context', 'first-attachment-preparation', 'central-guards',
      'central-attachment', 'central-instructions', 'central-publication', 'central-recovery')
  if ($OperationName -ceq 'ReviewAndCommit') { $modules += 'paired-worktree-objects' }
  if ($OperationName -cin @('Commit', 'ReviewAndCommit', 'Resume')) { $modules += 'paired-worktree-publication' }
  foreach ($name in $modules) {
    $relative = 'scripts/' + $name + '.psm1'
    if ($Context.Payloads -isnot [Collections.IDictionary] -or -not [System.Linq.Enumerable]::Contains([string[]]@($Context.Payloads.Keys), [string]$relative, [System.StringComparer]::Ordinal)) { throw "central operation requires release payload '$relative'" }
    $payload = $Context.Payloads[$relative]
    if ($payload.Bytes -isnot [byte[]] -or -not [string]::Equals($payload.Path, (Join-Path $Context.Root $relative.Replace('/', '\')), [StringComparison]::Ordinal)) { throw 'central module path differs from the retained release' }
    Import-Module -Name $payload.Path -Force -Global -ErrorAction Stop
  }
}

function Install-CrgHostOperationReadGuard {
  param([object]$Context)
  $commands = @(Get-Command Open-CrgPairedOperationReads -Module paired-operation -CommandType Function -ListImported)
  if ($commands.Count -ne 1 -or -not [string]::Equals($commands[0].Module.Path, $Context.Payloads['scripts/paired-operation.psm1'].Path, [StringComparison]::Ordinal) -or $Context.HostAdmission.Validate -isnot [scriptblock] -or $Context.HostAdmission.Protect -isnot [scriptblock]) { throw 'host admission requires the selected operation-read implementation' }
  $expected = [string[]]@('Runtime', 'OperationLock', 'ProjectRoots', 'RetainedFiles', 'ExecutableReads')
  $common = [string[]]@('Verbose', 'Debug', 'ErrorAction', 'WarningAction', 'InformationAction', 'ErrorVariable', 'WarningVariable', 'InformationVariable', 'OutVariable', 'OutBuffer', 'PipelineVariable')
  foreach ($name in $expected) { if (-not $commands[0].Parameters.ContainsKey($name)) { throw 'retained operation-read signature lacks a required field' } }
  foreach ($name in $commands[0].Parameters.Keys) {
    if (-not [Linq.Enumerable]::Contains($expected, $name, [StringComparer]::Ordinal) -and -not [Linq.Enumerable]::Contains($common, $name, [StringComparer]::Ordinal)) { throw 'retained operation-read signature has an unsupported field' }
  }
  # The extra boundary runs after the original runtime acquired its lock, and
  # before that runtime captures metadata. Preserve the complete original call
  # and implementation, including its recovery and read ownership.
  $wrapper = & $commands[0].Module {
    param($Admission)
    $script:CrgHostOriginalReads = (Get-Command Open-CrgPairedOperationReads -CommandType Function).ScriptBlock
    $script:CrgHostReadAdmission = $Admission
    $guard = {
      [CmdletBinding()]
      param([Parameter(Mandatory = $true)][object]$Runtime,
        [Parameter(Mandatory = $true)][object]$OperationLock,
        [Parameter(Mandatory = $true)][string[]]$ProjectRoots,
        [object[]]$RetainedFiles = @(), [object[]]$ExecutableReads = @())
      # The host admits a namespace. The pointer and the handoff only say how far
      # the project has come, and another landing can move them before this lock
      # is held. The admission follows them; the opener checks both records, and
      # Status only reports their presence.
      foreach ($selector in $script:CrgHostReadAdmission.Binding.Selectors) {
        if (-not [Linq.Enumerable]::Contains([string[]]@('pair', 'handoff'), [string]$selector.Name, [StringComparer]::Ordinal)) { continue }
        $file = & $Runtime.ReadFile -Path (Join-Path $OperationLock.PublicGitDirectory ('crg-' + $selector.Name)) -Maximum 65536 -AllowAbsent
        # The launcher keeps a file it read open, and the landing replaces both.
        # The reader of an open operation returns no stream and releases by path.
        if ($file.Present -and $null -ne $file.PSObject.Properties['Stream']) { $file.Stream.Dispose() }
        $selector.Present = $file.Present
        $selector.Sha256 = if ($file.Present) { Get-CrgOperationReadDigest -Bytes $file.Bytes } else { '-' }
      }
      & $script:CrgHostReadAdmission.Validate -OperationLock $OperationLock -ProjectRoots $ProjectRoots
      $owner = & $script:CrgHostOriginalReads @PSBoundParameters
      try { & $script:CrgHostReadAdmission.Protect -Owner $owner; return $owner }
      catch {
        # A wrapping failure owns the newly created facade, not its caller's
        # lock. Close that facade before the original caller unwinds its lock.
        try { Close-CrgPairedOperationReads -Owner $owner }
        catch { throw [InvalidOperationException]::new('host facade cleanup failed after guard installation failure', $_.Exception) }
        throw
      }
    }
    $guard = $ExecutionContext.SessionState.Module.NewBoundScriptBlock($guard)
    Set-Item -Path Function:script:Open-CrgPairedOperationReads -Value $guard
    Set-Item -Path Function:global:Open-CrgPairedOperationReads -Value $guard
    return $guard
  } $Context.HostAdmission
  $installed = @(Get-Command Open-CrgPairedOperationReads -Module paired-operation -CommandType Function -ListImported)
  if ($installed.Count -ne 1 -or -not [string]::Equals($installed[0].Module.Path, $commands[0].Module.Path, [StringComparison]::Ordinal) -or -not [string]::Equals($installed[0].ScriptBlock.ToString(), $wrapper.ToString(), [StringComparison]::Ordinal)) { throw 'host admission guard is not the selected exported operation-read command' }
}

function Get-CrgCentralOpenState {
  param([object]$Operation, [Diagnostics.Stopwatch]$PhaseTimer)
  $project = $Operation.ProjectContext; $runtime = $Operation.Runtime
  $source = Get-CrgCentralPreparationSource -ProjectContext $project -PublicTreeOid $project.Domains.public.ParentTree -PrivateTreeOid $project.Domains.private.ParentTree -IncludeInstructions -IncludePrivateEntries
  $template = $runtime.Payloads['scripts/codex/review-prompt-template.md'].Bytes
  $compiler = @(Get-Command New-CrgProjectPreparationBytes -Module project-preparation -CommandType Function -ListImported -ErrorAction Stop)
  if ($compiler.Count -ne 1 -or -not [string]::Equals($compiler[0].Module.Path, $runtime.Payloads['scripts/project-preparation.psm1'].Path, [StringComparison]::Ordinal)) { throw 'Open requires the retained governing compiler' }
  $prepared = & $compiler[0].Module {
    param($RuntimeId, $Source, [byte[]]$Template)
    Get-CrgProjectPreparation -Kind governing -RuntimeSha256 $RuntimeId -ConfigBytes $Source.ConfigBytes -ValuesBytes $Source.ValuesBytes -ModePresent $Source.ModePresent -ModeBytes $Source.ModeBytes -TemplateBytes $Template
  } $runtime.Id $source $template
  $mode = if ([string]::Equals($prepared.ModeState, 'valid', [StringComparison]::Ordinal)) { $prepared.Mode.Mode } else { 'shipped' }
  Write-CrgPhaseTiming -Timer $PhaseTimer -Phase 'open.governing-preparation'
  $sync = @(Get-Command Sync-CrgCentralInstructions -Module central-instructions -CommandType Function -ListImported -ErrorAction Stop)
  if ($sync.Count -ne 1 -or -not [string]::Equals($sync[0].Module.Path, $runtime.Payloads['scripts/central-instructions.psm1'].Path, [StringComparison]::Ordinal)) { throw 'Open requires retained instruction materialization' }
  $discovery = & $sync[0].Module {
    param($Operation, $OpenSource)
    Invoke-CrgCentralInstructionSync -Operation $Operation -OpenSource $OpenSource
  } $Operation $source
  Assert-CrgPairedOperationReads -Owner $Operation.ReadOwner
  Write-CrgPhaseTiming -Timer $PhaseTimer -Phase 'open.instruction-sync'
  return [pscustomobject]@{ Status = 'open'; Root = $project.Root; Runtime = $runtime.Id
    ProjectMode = $mode; ModeState = $prepared.ModeState; Instructions = @($discovery)
    WorktreeReview = 'Use -Review with -All or -Paths. Add -Land to publish after approval.'
    PublicCommit = $project.Domains.public.Parent; PrivateCommit = $project.Domains.private.Parent
    CompletedPair = $Operation.PreviousReceipt.ReceiptSha256; Governance = 'preceding-completed-private-state' }
}

function Assert-CrgContextAbsolutePath {
  param([string]$Path)
  if ($Path -cnotmatch '\A[A-Za-z]:\\' -or $Path.Contains('/') -or $Path -match '[\x00-\x1f\x7f]' -or
      -not [string]::Equals([IO.Path]::GetFullPath($Path), $Path, [StringComparison]::OrdinalIgnoreCase)) { throw 'captured Git path must be canonical and local' }
}

# Git for Windows puts its exec directory first on PATH, in forward-slash form,
# for every program it starts, hooks included; a PATH lookup there returns
# '<Git installation>/mingw64/libexec/git-core\git.exe'. Only that spelling
# is converted; the strict canonical check still decides.
function Get-CrgCentralGitExecutable {
  $path = @(Get-Command git.exe -CommandType Application -ErrorAction Stop)[0].Source.Replace('/', '\')
  Assert-CrgContextAbsolutePath -Path $path
  return $path
}

function Assert-CrgContextIndirection {
  param([object]$Context, [string]$Path, [string]$Base, [string]$Expected, [switch]$GitFile, [switch]$AllowAbsent, [string]$Mismatch)
  $file = & $Context.ReadFile -Path $Path -Maximum 16384 -AllowAbsent:$AllowAbsent
  if (-not $file.Present) {
    if (-not $AllowAbsent -or -not [string]::Equals($Base, $Expected, [StringComparison]::OrdinalIgnoreCase)) { throw 'captured Git namespace requires a missing indirection file' }
    return
  }
  $text = [Text.UTF8Encoding]::new($false, $true).GetString($file.Bytes)
  $pattern = if ($GitFile) { '\Agitdir: ([^\r\n]+)\r?\n?\z' } else { '\A([^\r\n]+)\r?\n?\z' }
  if ($text -cnotmatch $pattern) { throw 'captured Git indirection has invalid grammar' }
  $target = $Matches[1].Replace('/', '\')
  if (-not [IO.Path]::IsPathRooted($target)) { $target = Join-Path $Base $target }
  $actual = [IO.Path]::GetFullPath($target).TrimEnd('\')
  if (-not [string]::Equals($actual, $Expected.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
    if ($Mismatch) { throw "$Mismatch (Git records '$actual')" }
    throw 'retained Git indirection differs from the captured namespace'
  }
}

function Assert-CrgCentralPublicHead {
  param([object]$Context, [string]$PublicGitDir, [string]$PublicRef)
  if ($null -eq $Context -or $Context.ReadFile -isnot [scriptblock] -or [string]::IsNullOrEmpty($PublicRef)) { throw 'central Git state requires a retained context and captured public ref' }
  Assert-CrgContextAbsolutePath -Path $PublicGitDir
  $head = & $Context.ReadFile -Path (Join-Path $PublicGitDir 'HEAD') -Maximum 4096
  if ($null -eq $head -or $head.Present -isnot [bool] -or -not $head.Present -or $head.Bytes -isnot [byte[]]) { throw 'central Git state requires the retained public HEAD' }
  $headText = [Text.UTF8Encoding]::new($false, $true).GetString($head.Bytes)
  if ($headText -cnotmatch '\Aref: ([^\r\n]+)\r?\n?\z') { throw 'central public HEAD must be an exact symbolic ref' }
  if (-not [string]::Equals($Matches[1], $PublicRef, [StringComparison]::Ordinal)) { throw "the checkout is at $($Matches[1]), but its gate attachment belongs to $PublicRef; switch back to that branch" }
}

function Assert-CrgCentralGitState {
  param([object]$Context, [string]$PublicGitDir, [string]$PrivateGitDir, [string]$PublicRef)
  Assert-CrgContextAbsolutePath -Path $PrivateGitDir
  Assert-CrgCentralPublicHead -Context $Context -PublicGitDir $PublicGitDir -PublicRef $PublicRef
  foreach ($directory in @($PublicGitDir, $PrivateGitDir)) {
    foreach ($leaf in @('MERGE_HEAD', 'REBASE_HEAD', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'rebase-merge', 'rebase-apply', 'sequencer')) {
      $record = & $Context.ReadFile -Path (Join-Path $directory $leaf) -Maximum 65536 -AllowAbsent
      if ($null -eq $record -or $record.Present -isnot [bool] -or $record.Present) { throw 'central Git state requires explicit resolution of every in-progress operation' }
    }
  }
}

function Get-CrgCentralProjectContext {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][string]$TargetRepo, [Parameter(Mandatory = $true)][object]$Context)
  if ($null -eq $Context -or $Context.ReadFile -isnot [scriptblock]) { throw 'Git capture requires the live retained launcher context' }
  $gitExe = Get-CrgCentralGitExecutable
  $null = & $Context.ReadFile -Path $gitExe -Maximum 16777216
  $status = Get-CrgCentralProjectStatus -TargetRepo $TargetRepo -Context $Context -GitExe $gitExe -ForOperation
  if ($status.Attachment -ceq 'absent') { throw 'paired Git capture requires an existing validated attachment' }
  $dotGit = Join-Path $status.PublicRoot '.git'
  if (-not [string]::Equals($dotGit, $status.PublicGitDir, [StringComparison]::OrdinalIgnoreCase)) {
    Assert-CrgContextIndirection -Context $Context -Path $dotGit -Base $status.PublicRoot -Expected $status.PublicGitDir -GitFile
  }
  # A linked worktree (Git directory distinct from the common directory) has a
  # back-link naming the worktree folder, so receipt checks match the Git
  # directory, which a move leaves in place, rather than the recorded folder,
  # and a copied folder or a manual move without `git worktree repair` is
  # refused here. Main checkouts, --separate-git-dir repositories and absorbed
  # submodules have no back-link and keep matching the recorded folder.
  $folderBinding = 'recorded-folder'
  if (-not [string]::Equals($status.PublicGitDir, $status.PublicCommonDir, [StringComparison]::OrdinalIgnoreCase)) {
    Assert-CrgContextIndirection -Context $Context -Path (Join-Path $status.PublicGitDir 'gitdir') -Base $status.PublicGitDir -Expected $dotGit `
      -Mismatch "Git's worktree record does not name '$($status.PublicRoot)'; run 'git worktree repair' in that folder"
    $folderBinding = 'git-back-link'
  }
  Assert-CrgContextIndirection -Context $Context -Path (Join-Path $status.PublicGitDir 'commondir') -Base $status.PublicGitDir -Expected $status.PublicCommonDir -AllowAbsent
  Assert-CrgContextIndirection -Context $Context -Path (Join-Path $status.PrivateGitDir 'commondir') -Base $status.PrivateGitDir -Expected $status.PrivateGitDir -AllowAbsent
  Assert-CrgCentralGitState -Context $Context -PublicGitDir $status.PublicGitDir -PrivateGitDir $status.PrivateGitDir -PublicRef $status.PublicRef
  $captures = [ordered]@{}
  foreach ($name in @('public', 'private')) {
    $directory = $status.PublicGitDir; $common = $status.PublicCommonDir
    $branch = $status.PublicRef; $parent = $status.PublicCommit
    $index = Join-Path $directory 'index'
    if ($name -ceq 'private') {
      $directory = $status.PrivateGitDir; $common = $directory
      $branch = $status.PrivateRef; $parent = $status.PrivateCommit
      $index = Join-Path $status.PublicGitDir 'crg-private-index'
    }
    foreach ($path in @($directory, $common, $index)) { Assert-CrgContextAbsolutePath -Path $path }
    $prefix = @("--git-dir=$directory", "--work-tree=$($status.PublicRoot)")
    # The trailing -- requires both arguments to resolve as revisions even
    # when a worktree path has the same spelling. Resolve the tree by the
    # captured parent, independently of the live branch value.
    $captures[$name] = @{
      GitDir = $directory; CommonDir = $common; IndexPath = $index; Ref = $branch; Parent = $parent
      Arguments = $prefix + @('rev-parse', '--path-format=absolute', '--git-common-dir', '--git-path', 'objects', '--show-object-format',
        '--revs-only', '--no-flags', '--end-of-options', "$branch^{commit}", "$parent^{tree}", '--')
    }
  }
  $recordCount = 5
  $results = Invoke-CrgStatusGit -Arguments $captures.public.Arguments -PeerArguments $captures.private.Arguments `
    -Maximum ($recordCount * $script:CrgGroupedStatusGitLineMaximum) -GitExe $gitExe
  $outputs = @{ public = $results[0]; private = $results[1] }
  $domains = [ordered]@{}
  foreach ($name in $captures.Keys) {
    $capture = $captures[$name]
    $actualCommon, $objects, $format, $actualParent, $tree = ConvertFrom-CrgStatusGitLines -Bytes $outputs[$name] -Count $recordCount
    if (-not ([string]::Equals($format, 'sha1', [StringComparison]::Ordinal) -or [string]::Equals($format, 'sha256', [StringComparison]::Ordinal))) { throw 'captured Git object format is unsupported' }
    $width = if ([string]::Equals($format, 'sha1', [StringComparison]::Ordinal)) { 40 } else { 64 }
    if ($capture.Parent -cnotmatch ('\A[0-9a-f]{' + $width + '}\z') -or $capture.Parent -match '\A0+\z') { throw 'captured parent has the wrong domain object format' }
    $actualCommon = $actualCommon.Replace('/', '\')
    $objects = $objects.Replace('/', '\')
    if (-not [string]::Equals($actualCommon, $capture.CommonDir, [StringComparison]::OrdinalIgnoreCase) -or
        -not [string]::Equals($objects, (Join-Path $capture.CommonDir 'objects'), [StringComparison]::OrdinalIgnoreCase)) { throw 'captured common/object directory differs from the explicit domain' }
    if (-not [string]::Equals($actualParent, $capture.Parent, [StringComparison]::Ordinal)) { throw 'paired branch changed during read-only context capture' }
    if ($tree -cnotmatch ('\A[0-9a-f]{' + $width + '}\z') -or $tree -match '\A0+\z') { throw 'captured parent tree identity is invalid' }
    $domains[$name] = [pscustomobject]@{ GitDir = $capture.GitDir; CommonDir = $capture.CommonDir; ObjectDir = $objects; IndexPath = $capture.IndexPath; Ref = $capture.Ref; Parent = $capture.Parent; ParentTree = $tree; ObjectFormat = $format }
  }
  return [pscustomobject]@{ Schema = 1; Runtime = $Context; Root = $status.PublicRoot; FolderBinding = $folderBinding; GitExe = $gitExe; Status = $status; Domains = $domains; ValidationState = 'read-only-captured-context' }
}

function Assert-CrgCentralCapturedPrivateConfiguration {
  param([object]$ProjectContext)
  # Open, Stage and changed Commit already validate this configuration during
  # governing preparation. Other operations that capture a paired context must
  # still verify the configuration from the exact admitted private parent.
  $commit = $ProjectContext.Domains.private.Parent
  $prefix = Get-CrgContextObjectArguments -ProjectContext $ProjectContext -Domain private -Oid $commit
  $null = Read-CrgStatusConfiguration -Git $prefix -Commit $commit -GitExe $ProjectContext.GitExe
}

function Get-CrgContextObjectArguments {
  param([object]$ProjectContext, [string]$Domain, [string]$Oid)
  if ($null -eq $ProjectContext -or $ProjectContext.Schema -ne 1 -or $ProjectContext.Domains -isnot [System.Collections.IDictionary] -or
      -not ([string]::Equals($Domain, 'public', [StringComparison]::Ordinal) -or [string]::Equals($Domain, 'private', [StringComparison]::Ordinal)) -or
      -not $ProjectContext.Domains.Contains($Domain)) { throw 'captured Git domain is invalid' }
  $selected = $ProjectContext.Domains[$Domain]
  foreach ($path in @($ProjectContext.GitExe, $ProjectContext.Root, $selected.GitDir)) { Assert-CrgContextAbsolutePath -Path $path }
  if (-not ([string]::Equals($selected.ObjectFormat, 'sha1', [StringComparison]::Ordinal) -or [string]::Equals($selected.ObjectFormat, 'sha256', [StringComparison]::Ordinal))) { throw 'captured object format is invalid' }
  $width = if ([string]::Equals($selected.ObjectFormat, 'sha1', [StringComparison]::Ordinal)) { 40 } else { 64 }
  if ($Oid -cnotmatch ('\A[0-9a-f]{' + $width + '}\z') -or $Oid -match '\A0+\z') { throw 'requested object identity is not canonical for the selected domain' }
  # Reconstruct switches from checked fields, never execute a supplied argv list.
  return ,([string[]]@("--git-dir=$($selected.GitDir)", "--work-tree=$($ProjectContext.Root)"))
}

function Read-CrgCentralBatchStreamFill {
  param([object]$State, [DateTime]$Deadline)
  if ($State.Offset -lt $State.Count) { return }
  $remaining = $Deadline - [DateTime]::UtcNow
  if ($remaining.TotalMilliseconds -le 0) { throw 'batch object read timed out' }
  $wait = [int][Math]::Min(2147483647, [Math]::Max(1, [Math]::Ceiling($remaining.TotalMilliseconds)))
  # A read the deadline abandons stays in Pending: the stream allows one read
  # at a time, so cleanup waits for it before draining the rest.
  $task = $State.Stream.ReadAsync($State.Buffer, 0, $State.Buffer.Length)
  $State.Pending = $task
  if (-not $task.Wait($wait)) { throw 'batch object read timed out' }
  $State.Pending = $null
  $State.Offset = 0
  $State.Count = $task.GetAwaiter().GetResult()
}

function Read-CrgCentralBatchStreamByte {
  param([object]$State, [DateTime]$Deadline)
  Read-CrgCentralBatchStreamFill -State $State -Deadline $Deadline
  if ($State.Count -eq 0) { throw 'batch object output ended before a complete record' }
  $value = $State.Buffer[$State.Offset]
  $State.Offset++
  return $value
}

function Initialize-CrgBatchObjectNative {
  if ('CrgBatchObject.NativeV1' -as [type]) { return }
  Add-Type -ErrorAction Stop -TypeDefinition @'
namespace CrgBatchObject {
  using System.IO;
  using System.Threading.Tasks;

  public static class NativeV1 {
    public static async Task<bool> ReadBodyAsync(Stream stream, byte[] bytes, int offset) {
      while (offset < bytes.Length) {
        int count = await stream.ReadAsync(bytes, offset, bytes.Length - offset).ConfigureAwait(false);
        if (count == 0) return false;
        offset += count;
      }
      return true;
    }
  }
}
'@
}

function Read-CrgCentralBatchStreamBytes {
  param([object]$State, [byte[]]$Destination, [DateTime]$Deadline)
  $take = [Math]::Min($State.Count - $State.Offset, $Destination.Length)
  if ($take -gt 0) {
    [Array]::Copy($State.Buffer, $State.Offset, $Destination, 0, $take)
    $State.Offset += $take
  }
  if ($take -eq $Destination.Length) { return }
  if ($Deadline -le [DateTime]::UtcNow) { throw 'batch object read timed out' }
  # Bodies can span many pipe buffers. Keep the same deadline and custody of
  # the in-flight read while filling the remainder directly into the body.
  $task = [CrgBatchObject.NativeV1]::ReadBodyAsync($State.Stream, $Destination, $take)
  $State.Pending = $task
  $complete = Wait-CrgCentralBatchTask -Task $task -Deadline $Deadline -Failure 'batch object read timed out'
  $State.Pending = $null
  if (-not $complete) { throw 'batch object output ended inside object contents' }
}

function Wait-CrgCentralBatchTask {
  param([object]$Task, [DateTime]$Deadline, [string]$Failure)
  $remaining = $Deadline - [DateTime]::UtcNow
  if ($remaining.TotalMilliseconds -le 0) { throw $Failure }
  $wait = [int][Math]::Min(2147483647, [Math]::Max(1, [Math]::Ceiling($remaining.TotalMilliseconds)))
  if (-not $Task.Wait($wait)) { throw $Failure }
  $Task.GetAwaiter().GetResult()
}

function Read-CrgCentralObjectBatch {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:public|private)\z', Options = 'None')][string]$Domain,
    [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Requests,
    [long]$MaximumAggregate,
    [switch]$ValidationOnly, [switch]$DiscardTreeBytes)
  if ($null -eq $Requests) { throw 'batch object requests are absent' }
  $aggregateBounded = $PSBoundParameters.ContainsKey('MaximumAggregate')
  if ($aggregateBounded -and $MaximumAggregate -lt 0) { throw 'batch object aggregate bound is invalid' }
  $specifications = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
  $ordered = New-Object 'System.Collections.Generic.List[object]'
  $gitExe = $null; $prefix = $null; $width = 0
  foreach ($request in $Requests) {
    if ($null -eq $request -or $null -eq $request.PSObject.Properties['Oid'] -or
        $null -eq $request.PSObject.Properties['Type'] -or $null -eq $request.PSObject.Properties['Maximum']) {
      throw 'batch object request is incomplete'
    }
    $oid = $request.Oid; $type = $request.Type; $maximum = $request.Maximum
    if ($oid -isnot [string] -or $type -isnot [string] -or $maximum -isnot [int] -or
        -not ([string]::Equals($type, 'blob', [StringComparison]::Ordinal) -or [string]::Equals($type, 'tree', [StringComparison]::Ordinal) -or [string]::Equals($type, 'commit', [StringComparison]::Ordinal)) -or
        $maximum -lt 0) { throw 'batch object request has an invalid type or bound' }
    if ($null -eq $prefix) {
      $prefix = Get-CrgContextObjectArguments -ProjectContext $ProjectContext -Domain $Domain -Oid $oid
      $gitExe = $ProjectContext.GitExe
      $width = $oid.Length
      $oidPattern = '\A[0-9a-f]{' + $width + '}\z'
    } elseif ($oid -cnotmatch $oidPattern -or $oid -match '\A0+\z') {
      throw 'requested object identity is not canonical for the selected domain'
    }
    if ($specifications.ContainsKey($oid)) {
      $prior = $specifications[$oid]
      if (-not [string]::Equals($prior.Type, $type, [StringComparison]::Ordinal)) { throw 'batch object identity has conflicting expected types' }
      if ($maximum -lt $prior.Maximum) { $prior.Maximum = $maximum }
      continue
    }
    $specification = [pscustomobject]@{ Oid = $oid; Type = $type; Maximum = $maximum }
    $specifications.Add($oid, $specification)
    $ordered.Add($specification)
  }
  return ,(Read-CrgCentralGitObjectBatch -GitExe $gitExe -Prefix $prefix -OidWidth $width -Ordered $ordered `
    -AggregateBounded:$aggregateBounded -MaximumAggregate $MaximumAggregate -ValidationOnly:$ValidationOnly -DiscardTreeBytes:$DiscardTreeBytes)
}

# Initial requests use the selected Git namespace. A continuation consumes each
# verified object and can return one further request subject to the same bounds.
function Read-CrgCentralGitObjectBatch {
  param([string]$GitExe, [string[]]$Prefix, [int]$OidWidth, [System.Collections.IList]$Ordered,
    [switch]$AggregateBounded, [long]$MaximumAggregate, [switch]$ValidationOnly, [switch]$DiscardTreeBytes,
    [scriptblock]$NextRequest, [object]$RequestContext)
  # Objects occupy separate arrays. Only each array's length uses Int32;
  # a batch has no corresponding aggregate allocation or project-size quota.
  $objects = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
  if ($Ordered.Count -eq 0) { return ,$objects }
  Initialize-CrgBatchObjectNative
  if ($null -ne $NextRequest) { $oidPattern = '\A[0-9a-f]{' + $OidWidth + '}\z' }
  if ([string]::IsNullOrEmpty($GitExe)) { $GitExe = Get-CrgCentralGitExecutable }
  $quoted = foreach ($argument in (@('--no-pager') + $Prefix + @('-c', 'core.fsmonitor=false', '-c', 'gc.auto=0', '-c', 'maintenance.auto=false', 'cat-file', '--batch-command', '--buffer'))) {
    if ($null -eq $argument -or $argument.Contains([char]0)) { throw 'batch object Git argument is invalid' }
    $escaped = [regex]::Replace($argument, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    '"' + $escaped + '"'
  }
  $start = New-Object Diagnostics.ProcessStartInfo
  $start.FileName = $GitExe; $start.Arguments = $quoted -join ' '
  $start.UseShellExecute = $false; $start.CreateNoWindow = $true
  $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true; $start.RedirectStandardInput = $true
  foreach ($name in @($start.EnvironmentVariables.Keys)) {
    if ($name -imatch '^GIT_') { $start.EnvironmentVariables.Remove($name) }
  }
  foreach ($entry in @{ GIT_NO_REPLACE_OBJECTS = '1'; GIT_NO_LAZY_FETCH = '1'; GIT_CONFIG_NOSYSTEM = '1'; GIT_CONFIG_SYSTEM = 'NUL'; GIT_CONFIG_GLOBAL = 'NUL'; GIT_OPTIONAL_LOCKS = '0' }.GetEnumerator()) {
    $start.EnvironmentVariables[$entry.Key] = $entry.Value
  }
  Initialize-CrgBoundedSinkNative
  $process = New-Object Diagnostics.Process
  $process.StartInfo = $start; $started = $false
  $confirmed = $false; $errorCopy = $null; $state = $null; $failure = $null
  $errors = New-Object CrgBoundedCapture.SinkV1 ([long]65536)
  try {
    $priorEncoding = $null; $switchedInput = $false
    if ($null -eq $start.PSObject.Properties['StandardInputEncoding']) {
      $priorEncoding = Set-CrgProcessConsoleEncoding -ConsoleInput -Encoding ([Text.UTF8Encoding]::new($false)); $switchedInput = $true
    } else { $start.StandardInputEncoding = [Text.UTF8Encoding]::new($false) }
    try { $started = $process.Start() }
    finally { if ($switchedInput) { $null = Set-CrgProcessConsoleEncoding -ConsoleInput -Encoding $priorEncoding } }
    if (-not $started) { throw 'batch object Git launch failed' }
    $errorCopy = $process.StandardError.BaseStream.CopyToAsync($errors)
    $state = [pscustomobject]@{ Stream = $process.StandardOutput.BaseStream; Buffer = (New-Object byte[] 65536); Offset = 0; Count = 0; Pending = $null }
    # Latin-1 preserves every byte value for the printable ASCII check.
    $headerEncoding = [Text.Encoding]::GetEncoding(28591)
    [long]$aggregate = 0
    $groupEnd = 0
    for ($index = 0; $index -lt $Ordered.Count; $index++) {
      $specification = $Ordered[$index]
      if ($null -ne $NextRequest -and ($null -eq $specification -or
          $null -eq $specification.PSObject.Properties['Oid'] -or $specification.Oid -isnot [string] -or
          $specification.Oid -cnotmatch $oidPattern -or $specification.Oid -match '\A0+\z' -or
          $null -eq $specification.PSObject.Properties['Type'] -or $specification.Type -isnot [string] -or
          $specification.Type -cnotmatch '\A(?:blob|tree|commit)\z' -or
          $null -eq $specification.PSObject.Properties['Maximum'] -or $specification.Maximum -isnot [int] -or
          $specification.Maximum -lt 0)) { throw 'dependent batch object request has an invalid identity, type or bound' }
      $deadline = [DateTime]::UtcNow.AddSeconds(120)
      if ($index -eq $groupEnd) {
        # Git waits for flush before executing any queued command. Complete the
        # bounded input group before reading so neither pipe blocks the other.
        $groupEnd = if ($null -eq $NextRequest) { [Math]::Min($Ordered.Count, $index + 32) } else { $index + 1 }
        $commands = [Text.StringBuilder]::new()
        for ($requestIndex = $index; $requestIndex -lt $groupEnd; $requestIndex++) {
          [void]$commands.Append('contents ').Append($Ordered[$requestIndex].Oid).Append([char]10)
        }
        [void]$commands.Append("flush`n")
        $query = [Text.Encoding]::ASCII.GetBytes($commands.ToString())
        $write = $process.StandardInput.BaseStream.WriteAsync($query, 0, $query.Length)
        $null = Wait-CrgCentralBatchTask -Task $write -Deadline $deadline -Failure 'batch object query write timed out'
        $flush = $process.StandardInput.BaseStream.FlushAsync()
        $null = Wait-CrgCentralBatchTask -Task $flush -Deadline $deadline -Failure 'batch object query flush timed out'
      }
      $header = ''
      while ($true) {
        Read-CrgCentralBatchStreamFill -State $state -Deadline $deadline
        if ($state.Count -eq 0) { throw 'batch object output ended before a complete record' }
        $end = [Array]::IndexOf($state.Buffer, [byte]10, $state.Offset, ($state.Count - $state.Offset))
        if ($end -lt 0) { $end = $state.Count }
        $length = $end - $state.Offset
        if ($header.Length + $length -gt 255) { throw 'batch object header is unbounded or non-ASCII' }
        $header += $headerEncoding.GetString($state.Buffer, $state.Offset, $length)
        if ($header -cmatch '[^\x20-\x7e]') { throw 'batch object header is unbounded or non-ASCII' }
        $state.Offset = $end
        if ($end -lt $state.Count) { $state.Offset++; break }
      }
      if ($header -cnotmatch ('\A([0-9a-f]{' + $OidWidth + '}) (blob|tree|commit) (0|[1-9][0-9]{0,9})\z')) {
        throw 'batch object header reports a missing or malformed object'
      }
      $actualOid = [string]$Matches[1]; $actualType = [string]$Matches[2]; $size = [long]$Matches[3]
      if (-not [string]::Equals($actualOid, $specification.Oid, [StringComparison]::Ordinal) -or
          -not [string]::Equals($actualType, $specification.Type, [StringComparison]::Ordinal)) { throw 'batch object header differs from the requested identity or type' }
      if ($size -gt $specification.Maximum) { throw 'batch object exceeds its per-object byte bound' }
      $aggregate += $size
      if ($AggregateBounded -and $aggregate -gt $MaximumAggregate) { throw 'batch object contents exceed the aggregate byte bound' }
      $bytes = New-Object byte[] ([int]$size)
      Read-CrgCentralBatchStreamBytes -State $state -Destination $bytes -Deadline $deadline
      if ((Read-CrgCentralBatchStreamByte -State $state -Deadline $deadline) -ne 10) { throw 'batch object contents lack the required record terminator' }
      $hash = if ($OidWidth -eq 40) { [Security.Cryptography.SHA1]::Create() } else { [Security.Cryptography.SHA256]::Create() }
      try {
        $objectHeader = [Text.Encoding]::ASCII.GetBytes($actualType + ' ' + $size.ToString([Globalization.CultureInfo]::InvariantCulture) + [char]0)
        $null = $hash.TransformBlock($objectHeader, 0, $objectHeader.Length, $null, 0)
        $null = $hash.TransformBlock($bytes, 0, $bytes.Length, $null, 0)
        $null = $hash.TransformFinalBlock([byte[]]@(), 0, 0)
        if (-not [string]::Equals(([BitConverter]::ToString($hash.Hash)).Replace('-', '').ToLowerInvariant(), $actualOid, [StringComparison]::Ordinal)) { throw 'batch object failed independent raw identity verification' }
      } finally { $hash.Dispose() }
      if ($null -ne $NextRequest) {
        $next = & $NextRequest $RequestContext $specification $bytes
        if ($null -ne $next) { $null = $Ordered.Add($next) }
      } elseif ($ValidationOnly -or ($DiscardTreeBytes -and [StringComparer]::Ordinal.Equals($actualType, 'tree'))) { $bytes = $null }
      else { $objects.Add($actualOid, $bytes) }
    }
    $process.StandardInput.Close()
    $deadline = [DateTime]::UtcNow.AddSeconds(120)
    Read-CrgCentralBatchStreamFill -State $state -Deadline $deadline
    if ($state.Offset -lt $state.Count) { throw 'batch object output contains undeclared trailing bytes' }
    $remaining = $deadline - [DateTime]::UtcNow
    $wait = [int][Math]::Min(2147483647, [Math]::Max(1, [Math]::Ceiling($remaining.TotalMilliseconds)))
    if (-not $process.WaitForExit($wait)) { throw 'batch object Git command timed out during exit' }
    if (-not $errorCopy.Wait(10000)) { throw 'batch object Git error output did not reach end of file after the root exited' }
    $null = $errorCopy.GetAwaiter().GetResult()
    # The final fill above returned end of file (Count 0), or it threw.
    $confirmed = $true
    if ($process.ExitCode -ne 0) { throw "batch object Git failed ($($process.ExitCode)): $([Text.UTF8Encoding]::new($false).GetString($errors.ToArray()))" }
    if ($errors.Exceeded) { throw 'batch object Git error output exceeds its bound' }
    return ,$objects
  } catch { $failure = $_.Exception; throw }
  finally {
    # As in Invoke-CrgStatusGit. A read the deadline abandoned is handed to
    # the check, which stops the child before waiting for it.
    $pendingRead = if ($null -ne $state) { $state.Pending } else { $null }
    if ($started -and -not $confirmed -and -not (Test-CrgGitChildQuiescent -Process $process -OutputCopy $null -ErrorCopy $errorCopy -PendingRead $pendingRead)) {
      $uncertain = New-Object InvalidOperationException -ArgumentList 'batch object Git cleanup could not confirm that the child exited and every holder of its output pipes closed them', $failure
      $uncertain.Data['CrgUncertainGitChild'] = $process
      throw $uncertain
    }
    $process.Dispose()
  }
}

function Read-CrgCentralTreeListingBytes {
  param([object]$ProjectContext, [string]$Domain, [string]$TreeOid, [switch]$AuthenticatedRoot)
  $prefix = Get-CrgContextObjectArguments -ProjectContext $ProjectContext -Domain $Domain -Oid $TreeOid
  # Git also lists commits and tags. A caller completing the type check
  # separately must verify the exact literal OID in the same domain.
  if (-not $AuthenticatedRoot -and
      -not [string]::Equals((Get-CrgStatusGitLine -Arguments ($prefix + @('cat-file', '-t', $TreeOid)) -GitExe $ProjectContext.GitExe), 'tree', [StringComparison]::Ordinal)) { throw 'requested tree identity is not a Git tree' }
  $bytes = Invoke-CrgStatusGit -Arguments ($prefix + @('ls-tree', '--full-tree', '-r', '-t', '-z', $TreeOid)) -Maximum 16777216 -GitExe $ProjectContext.GitExe
  return ,$bytes
}

function Read-CrgCentralPairedTreeListings {
  param([object]$ProjectContext, [string]$PublicTree, [string]$PrivateTree)
  $public = Get-CrgContextObjectArguments -ProjectContext $ProjectContext -Domain public -Oid $PublicTree
  $private = Get-CrgContextObjectArguments -ProjectContext $ProjectContext -Domain private -Oid $PrivateTree
  $types = Invoke-CrgStatusGit -Arguments ($public + @('cat-file', '-t', $PublicTree)) -PeerArguments ($private + @('cat-file', '-t', $PrivateTree)) -Maximum 16384 -GitExe $ProjectContext.GitExe
  foreach ($type in $types) {
    if (-not [StringComparer]::Ordinal.Equals((ConvertFrom-CrgStatusGitLine -Bytes $type), 'tree')) { throw 'requested tree identity is not a Git tree' }
  }
  $list = @('ls-tree', '--full-tree', '-r', '-t', '-z')
  $bytes = Invoke-CrgStatusGit -Arguments ($public + $list + $PublicTree) -PeerArguments ($private + $list + $PrivateTree) -Maximum 16777216 -GitExe $ProjectContext.GitExe
  return @{ public = $bytes[0]; private = $bytes[1] }
}

function Get-CrgCentralTreeReader {
  $commands = @(Get-Command -Name Read-CrgGitTreeBytes -Module paired-tree -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  if ($commands.Count -ne 1) { throw 'tree capture requires the already imported retained paired-tree reader' }
  return $commands[0]
}

function Read-CrgCentralTreeCapture {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:public|private)\z', Options = 'None')][string]$Domain,
    [Parameter(Mandatory = $true)][string]$TreeOid, [switch]$AuthenticatedRoot)
  $readTree = Get-CrgCentralTreeReader
  $bytes = Read-CrgCentralTreeListingBytes @PSBoundParameters
  $entries = & $readTree -Bytes $bytes -ObjectFormat $ProjectContext.Domains[$Domain].ObjectFormat
  return [pscustomobject]@{ Domain = $Domain; TreeOid = $TreeOid; Bytes = [byte[]]$bytes; Entries = $entries }
}

function Assert-CrgCentralDiffTreeRoots {
  param([object]$ProjectContext, [string]$Domain, [string]$ParentTree, [string]$CandidateTree)
  $prefix = Get-CrgContextObjectArguments -ProjectContext $ProjectContext -Domain $Domain -Oid $ParentTree
  $null = Get-CrgContextObjectArguments -ProjectContext $ProjectContext -Domain $Domain -Oid $CandidateTree
  $arguments = $prefix + @('rev-parse', '--revs-only', '--no-flags', '--end-of-options',
    "$ParentTree^{tree}", "$CandidateTree^{tree}", '--')
  $parent, $candidate = Get-CrgStatusGitLines -Arguments $arguments -Count 2 -GitExe $ProjectContext.GitExe
  # Git can peel commits and tags to trees. Each result must retain the
  # literal identity supplied by the caller.
  if (-not [string]::Equals($parent, $ParentTree, [StringComparison]::Ordinal) -or
      -not [string]::Equals($candidate, $CandidateTree, [StringComparison]::Ordinal)) { throw 'requested tree identity is not a Git tree' }
}

function Read-CrgCentralTreeBytes {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:public|private)\z', Options = 'None')][string]$Domain,
    [Parameter(Mandatory = $true)][string]$TreeOid)
  $capture = Read-CrgCentralTreeCapture @PSBoundParameters
  return ,$capture.Bytes
}

function Read-CrgCentralBlobBytes {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:public|private)\z', Options = 'None')][string]$Domain,
    [Parameter(Mandatory = $true)][string]$BlobOid,
    [Parameter(Mandatory = $true)][ValidateRange(0, 2147483647)][int]$Maximum)
  $objects = Read-CrgCentralObjectBatch -ProjectContext $ProjectContext -Domain $Domain `
    -Requests @([pscustomobject]@{ Oid = $BlobOid; Type = 'blob'; Maximum = $Maximum }) -MaximumAggregate $Maximum
  $bytes = $objects[$BlobOid]
  if ($bytes -isnot [byte[]]) { throw 'batch blob capture omitted the requested identity' }
  return ,$bytes
}

function Read-CrgCentralPreparationSource {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][string]$PublicTreeOid,
    [Parameter(Mandatory = $true)][string]$PrivateTreeOid,
    [switch]$IncludePrivateEntries, [switch]$IncludePublicEntries)
  return Get-CrgCentralPreparationSource @PSBoundParameters
}

function Get-CrgCentralPreparationSource {
  param([object]$ProjectContext, [string]$PublicTreeOid, [string]$PrivateTreeOid,
    [switch]$IncludePrivateEntries, [switch]$IncludeInstructions, [switch]$IncludePublicEntries)
  $readTree = Get-CrgCentralTreeReader
  $trees = Read-CrgCentralPairedTreeListings -ProjectContext $ProjectContext -PublicTree $PublicTreeOid -PrivateTree $PrivateTreeOid
  $entries = @{}
  foreach ($domain in @('public', 'private')) {
    $entries[$domain] = & $readTree -Bytes $trees[$domain] -ObjectFormat $ProjectContext.Domains[$domain].ObjectFormat
  }
  $source = New-CrgCentralPreparationSource -ProjectContext $ProjectContext -PublicTreeOid $PublicTreeOid -PrivateTreeOid $PrivateTreeOid -Trees $trees -Entries $entries -IncludeInstructions:$IncludeInstructions
  if ($IncludePrivateEntries) { Add-Member -InputObject $source -NotePropertyName PrivateEntries -NotePropertyValue $entries.private }
  if ($IncludePublicEntries) { Add-Member -InputObject $source -NotePropertyName PublicEntries -NotePropertyValue $entries.public }
  return $source
}

function Read-CrgCentralIndexedPreparationSource {
  param([object]$ProjectContext, [System.Collections.IDictionary]$Indexes,
    [System.Collections.IDictionary]$TreeCaptures, [System.Collections.IDictionary]$VerifiedPrivateBlobs,
    [switch]$WorktreeCandidate)
  if ($null -eq $Indexes -or $Indexes.Count -ne 2) { throw 'candidate preparation requires both captured index trees' }
  $validatedState = if ($WorktreeCandidate) { 'worktree-index-tree' } else { 'copied-index-tree' }
  $trees = @{}
  $entries = if ($null -ne $TreeCaptures) { @{} }
  foreach ($domain in @('public', 'private')) {
    $index = $Indexes[$domain]
    if ($null -eq $index -or -not [string]::Equals($index.Domain, $domain, [StringComparison]::Ordinal) -or
        -not [string]::Equals($index.ValidationState, $validatedState, [StringComparison]::Ordinal) -or
        -not [string]::Equals($index.IndexPath, $ProjectContext.Domains[$domain].IndexPath, [StringComparison]::Ordinal) -or
        $index.TreeBytes -isnot [byte[]] -or $index.TreeBytes.Length -gt 16777216) { throw "candidate preparation has no valid captured $domain index tree" }
    $null = Get-CrgContextObjectArguments -ProjectContext $ProjectContext -Domain $domain -Oid $index.TreeOid
    if ($null -ne $entries) {
      $capture = $TreeCaptures[$domain]
      if ($null -eq $capture -or -not [StringComparer]::Ordinal.Equals($capture.Domain, $domain) -or
          -not [StringComparer]::Ordinal.Equals($capture.TreeOid, $index.TreeOid) -or
          $capture.Entries -isnot [object[]] -or $capture.Bytes -isnot [byte[]] -or
          (-not [object]::ReferenceEquals($capture.Bytes, $index.TreeBytes) -and
           -not [Linq.Enumerable]::SequenceEqual([byte[]]$capture.Bytes, [byte[]]$index.TreeBytes))) {
        throw "candidate preparation capture differs from the held $domain index listing"
      }
      $entries[$domain] = $capture.Entries
    }
    # Keep preparation independent of the listing retained for the copied index.
    $trees[$domain] = [byte[]]$index.TreeBytes.Clone()
  }
  return New-CrgCentralPreparationSource -ProjectContext $ProjectContext -PublicTreeOid $Indexes.public.TreeOid -PrivateTreeOid $Indexes.private.TreeOid -Trees $trees -Entries $entries -VerifiedPrivateBlobs $VerifiedPrivateBlobs
}

function New-CrgCentralPreparationSource {
  param([object]$ProjectContext, [string]$PublicTreeOid, [string]$PrivateTreeOid,
    [System.Collections.IDictionary]$Trees, [System.Collections.IDictionary]$Entries,
    [System.Collections.IDictionary]$VerifiedPrivateBlobs, [switch]$IncludeInstructions)
  if ($null -eq $Trees -or $Trees.public -isnot [byte[]] -or $Trees.private -isnot [byte[]]) {
    throw 'preparation source requires both verified tree listings'
  }
  if ($null -eq $Entries) {
    $parseTree = @(Get-Command -Name Read-CrgGitTreeBytes -Module paired-tree -CommandType Function -ListImported -ErrorAction SilentlyContinue)
    if ($parseTree.Count -ne 1) { throw 'preparation source requires the retained tree parser' }
    $Entries = @{}
    foreach ($domain in @('public', 'private')) {
      $Entries[$domain] = & $parseTree[0] -Bytes $Trees[$domain] -ObjectFormat $ProjectContext.Domains[$domain].ObjectFormat
    }
  } elseif (-not $Entries.Contains('public') -or -not $Entries.Contains('private')) {
    throw 'preparation source requires parsed entries for both trees'
  }
  $parseConfig = @(Get-Command -Name Read-CrgProjectConfigBytes -Module private-governance -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  if ($parseConfig.Count -ne 1) { throw 'preparation source requires the retained project configuration parser' }
  $sources = @{}
  $items = @(
    @{ Name = 'Config'; Path = '.crg-project/project.conf'; Maximum = 65536; Optional = $false },
    @{ Name = 'Values'; Path = 'CROSS-REVIEW-VALUES.md'; Maximum = 262144; Optional = $false },
    @{ Name = 'Mode'; Path = 'PROJECT-MODE.md'; Maximum = 16777216; Optional = $true }
  )
  if ($IncludeInstructions) {
    foreach ($name in @('AGENTS.md', 'CLAUDE.md')) {
      $items += @{ Name = $name; Path = $name; Maximum = 16777216; Optional = $false }
    }
  }
  $requests = @(
    foreach ($item in $items) {
      $matches = @($entries.private | Where-Object { [string]::Equals($_.Path, $item.Path, [StringComparison]::Ordinal) })
      if ($matches.Count -eq 0 -and $item.Optional) {
        $sources[$item.Name] = [pscustomobject]@{ Present = $false; Bytes = [byte[]]@(); Entry = $null }
        continue
      }
      if ($matches.Count -ne 1 -or -not ([string]::Equals($matches[0].Mode, '100644', [StringComparison]::Ordinal) -or [string]::Equals($matches[0].Mode, '100755', [StringComparison]::Ordinal)) -or
          -not [string]::Equals($matches[0].Type, 'blob', [StringComparison]::Ordinal)) { throw "private preparation source '$($item.Path)' must be a regular blob" }
      $sources[$item.Name] = [pscustomobject]@{ Present = $true; Bytes = $null; Entry = $matches[0] }
      [pscustomobject]@{ Name = $item.Name; Oid = $matches[0].Oid; Type = 'blob'; Maximum = $item.Maximum }
    }
  )
  # The caller can reuse private blobs authenticated for this exact tree.
  # Enforce the narrower preparation-source bounds even for verified blobs.
  $blobs = $VerifiedPrivateBlobs
  if ($null -eq $blobs) { $blobs = Read-CrgCentralObjectBatch -ProjectContext $ProjectContext -Domain private -Requests $requests }
  $assigned = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
  foreach ($request in $requests) {
    $bytes = $blobs[$request.Oid]
    if ($bytes -isnot [byte[]] -or $bytes.Length -gt $request.Maximum) { throw "preparation source '$($request.Name)' is absent or exceeds its byte bound" }
    # Keep each source independent of equal-OID sources and of the retained context.
    if ($null -ne $VerifiedPrivateBlobs -or -not $assigned.Add($request.Oid)) { $bytes = [byte[]]$bytes.Clone() }
    $sources[$request.Name].Bytes = $bytes
  }
  $config = & $parseConfig[0] -Bytes $sources.Config.Bytes
  $roleEntries = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  foreach ($role in $config.Roles) { $roleEntries.Add($role.Path, [Collections.Generic.List[object]]::new()) }
  if ($roleEntries.Count -gt 0) {
    foreach ($domain in @('public', 'private')) {
      foreach ($entry in $entries[$domain]) {
        $candidates = $null
        if ($roleEntries.TryGetValue($entry.Path, [ref]$candidates)) { $candidates.Add([pscustomobject]@{ Domain = $domain; Entry = $entry }) }
      }
    }
  }
  $roles = New-Object 'System.Collections.Generic.List[object]'
  foreach ($role in $config.Roles) {
    $bindings = @()
    foreach ($match in $roleEntries[$role.Path]) {
      $entry = $match.Entry; $domain = $match.Domain
      if (-not ([string]::Equals($entry.Mode, '100644', [StringComparison]::Ordinal) -or [string]::Equals($entry.Mode, '100755', [StringComparison]::Ordinal)) -or
          -not [string]::Equals($entry.Type, 'blob', [StringComparison]::Ordinal)) { throw "document role '$($role.Path)' is not a regular blob in the $domain tree" }
      $bindings += [pscustomobject]@{ Domain = $domain; Path = $entry.Path; Mode = $entry.Mode; Oid = $entry.Oid }
    }
    # A tree holds a path once, so two bindings are one leaf in each domain. Only
    # the gate writes the private database, so the private leaf is the reviewed
    # document for the role. Refusing here would be premature: the next gate
    # candidate must already drop the public leaf, and Open and Stage read this
    # source before that candidate exists.
    if ($bindings.Count -eq 2) { $bindings = @($bindings | Where-Object { [string]::Equals($_.Domain, 'private', [StringComparison]::Ordinal) }) }
    if ($bindings.Count -ne 1) { throw "document role '$($role.Path)' must resolve to exactly one domain leaf (found in none)" }
    $roles.Add($bindings[0])
  }
  # Per-tree capture has no independent preceding config. Binding this config
  # into both union slots erased preceding reservations (2026-09-06 review).
  # Keep ownership validation with the caller's independently selected versions.
  return [pscustomobject]@{
    PublicTreeOid = $PublicTreeOid; PrivateTreeOid = $PrivateTreeOid
    PublicTreeBytes = $Trees.public; PrivateTreeBytes = $Trees.private
    Config = $config; ConfigBytes = $sources.Config.Bytes; ValuesBytes = $sources.Values.Bytes
    ModePresent = $sources.Mode.Present; ModeBytes = $sources.Mode.Bytes
    Sources = $sources; RoleBindings = $roles.ToArray(); ValidationState = 'captured-preparation-source'; ReadyForReview = $false
  }
}

function Get-CrgCentralIndexTree {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:public|private)\z', Options = 'None')][string]$Domain)
  $index = Get-CrgCentralCopiedIndexIdentity @PSBoundParameters
  Complete-CrgCentralIndexTreeCapture -Index $index -Capture (Read-CrgCentralTreeCapture -ProjectContext $ProjectContext -Domain $Domain -TreeOid $index.TreeOid)
  return $index
}

function Complete-CrgCentralIndexTreeCapture {
  param([object]$Index, [object]$Capture, [switch]$CopyBytes, [switch]$WorktreeCandidate)
  $identityState = if ($WorktreeCandidate) { 'worktree-index-identity' } else { 'copied-index-identity' }
  if ($null -eq $Index -or $null -eq $Capture -or
      -not [StringComparer]::Ordinal.Equals($Index.ValidationState, $identityState) -or
      -not [StringComparer]::Ordinal.Equals($Index.Domain, $Capture.Domain) -or
      -not [StringComparer]::Ordinal.Equals($Index.TreeOid, $Capture.TreeOid) -or
      $Capture.Bytes -isnot [byte[]] -or $Capture.Bytes.Length -gt 16777216) {
    throw 'candidate index tree does not match its captured listing'
  }
  # Equal parent and candidate trees can share the capture, while the index
  # record and governing source must own independent copies.
  $Index.TreeBytes = if ($CopyBytes) { ,([byte[]]$Capture.Bytes.Clone()) } else { ,$Capture.Bytes }
  $Index.ValidationState = if ($WorktreeCandidate) { 'worktree-index-tree' } else { 'copied-index-tree' }
}

function Get-CrgCentralCopiedIndexIdentity {
  param([object]$ProjectContext, [string]$Domain)
  $prefix = Get-CrgContextObjectArguments -ProjectContext $ProjectContext -Domain $Domain -Oid $ProjectContext.Domains[$Domain].ParentTree
  if ($ProjectContext.Runtime.ReadFile -isnot [scriptblock]) { throw 'index capture requires the live retained launcher callback' }
  $selected = $ProjectContext.Domains[$Domain]
  $indexName = if ([string]::Equals($Domain, 'public', [StringComparison]::Ordinal)) { 'index' } else { 'crg-private-index' }
  $expectedIndex = Join-Path $ProjectContext.Domains.public.GitDir $indexName
  Assert-CrgContextAbsolutePath -Path $expectedIndex
  if (-not [string]::Equals($selected.IndexPath, $expectedIndex, [StringComparison]::OrdinalIgnoreCase)) { throw 'index path differs from the captured public-worktree association' }
  $index = & $ProjectContext.Runtime.ReadFile -Path $expectedIndex -Maximum 67108864
  if (-not $index.Present -or $index.Bytes -isnot [byte[]]) { throw 'selected index did not provide a retained byte buffer' }
  $arguments = $prefix + @('-c', 'core.fsmonitor=false')
  # Keep the native probe even for bytes without a link extension. Git can
  # report an all-zero backing path when effective core.splitIndex is enabled
  # on a plain index (observed 2026-12-06). A byte scan alone would skip the
  # original backing-file check in that case.
  $sharedBytes = Invoke-CrgStatusGit -Arguments ($arguments + @('rev-parse', '--path-format=absolute', '--shared-index-path')) -Maximum 16384 -GitExe $ProjectContext.GitExe -IndexPath $expectedIndex
  $sharedText = [Text.UTF8Encoding]::new($false, $true).GetString($sharedBytes)
  $shared = $null; $sharedPath = ''
  if ($sharedText.Length -gt 0 -and -not ([string]::Equals($sharedText, "`n", [StringComparison]::Ordinal) -or [string]::Equals($sharedText, "`r`n", [StringComparison]::Ordinal))) {
    if ($sharedText -cnotmatch '\A[^\r\n]+\r?\n?\z') { throw 'split-index path capture did not return one complete line' }
    $sharedPath = $sharedText.TrimEnd([char[]]@(13, 10)).Replace('/', '\')
    Assert-CrgContextAbsolutePath -Path $sharedPath
    $sharedParent = [IO.Path]::GetDirectoryName($sharedPath)
    $width = if ([string]::Equals($selected.ObjectFormat, 'sha1', [StringComparison]::Ordinal)) { 40 } else { 64 }
    if ([IO.Path]::GetFileName($sharedPath) -cnotmatch ('\Asharedindex\.[0-9a-f]{' + $width + '}\z') -or
        (-not [string]::Equals($sharedParent, $selected.GitDir, [StringComparison]::OrdinalIgnoreCase) -and
         -not [string]::Equals($sharedParent, $selected.CommonDir, [StringComparison]::OrdinalIgnoreCase))) { throw 'split-index backing path is outside the captured domain namespace' }
    $shared = & $ProjectContext.Runtime.ReadFile -Path $sharedPath -Maximum 67108864
    if (-not $shared.Present -or $shared.Bytes -isnot [byte[]]) { throw 'split-index backing file did not provide a retained byte buffer' }
  }
  $newCopy = @(Get-Command -Name New-CrgPairedIndexCopy -Module paired-diff -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  $closeCopy = @(Get-Command -Name Close-CrgPairedIndexCopy -Module paired-diff -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  if ($newCopy.Count -ne 1 -or $closeCopy.Count -ne 1) { throw 'index capture requires the retained paired-diff copy owner' }
  $copy = & $newCopy[0] -Bytes $index.Bytes -TempParent $ProjectContext.Domains.private.GitDir
  $keepCopy = $false; $failure = $null
  try {
    # write-tree takes an unconditional index lock and may run post-index-change;
    # GIT_OPTIONAL_LOCKS does not prevent either (2026-09-06 review finding).
    # Only the private owned copy receives those index operations. The explicit
    # hookless file sentinel applies solely to this capture child, never commits.
    # A copied split index still uses real GIT_DIR for shared-index writes.
    # The threshold suppresses creation and expiry driven by split-index size.
    $copyArguments = $arguments + @('-c', "core.hooksPath=$($copy.HooksPath)", '-c', 'splitIndex.maxPercentChange=100')
    # Every on-disk split index contains the literal 'link' extension signature.
    # A match elsewhere (for example in a filename) keeps the native path check.
    $checkCopyPath = $sharedPath.Length -gt 0
    $latin1 = [Text.Encoding]::GetEncoding(28591)
    $chunkSize = 32768
    for ($offset = 0; -not $checkCopyPath -and $offset -lt $index.Bytes.Length; $offset += $chunkSize) {
      # Include the next three bytes for signatures crossing a chunk boundary.
      $count = [Math]::Min($chunkSize + 3, $index.Bytes.Length - $offset)
      $checkCopyPath = $latin1.GetString($index.Bytes, $offset, $count).IndexOf('link', [StringComparison]::Ordinal) -ge 0
    }
    if ($checkCopyPath) {
      $copySharedBytes = Invoke-CrgStatusGit -Arguments ($copyArguments + @('rev-parse', '--path-format=absolute', '--shared-index-path')) -Maximum 16384 -GitExe $ProjectContext.GitExe -IndexPath $copy.IndexPath
      $copySharedText = [Text.UTF8Encoding]::new($false, $true).GetString($copySharedBytes).TrimEnd([char[]]@(13, 10)).Replace('/', '\')
      if (-not [string]::Equals($copySharedText, $sharedPath, [StringComparison]::Ordinal)) { throw 'copied index resolves a different split-index backing path' }
    } else {
      # Repository configuration can enable split indexes after the source probe.
      # Keep write-tree from creating a shared backing file for this plain copy.
      $copyArguments += @('-c', 'core.splitIndex=false')
    }
    $tree = Get-CrgStatusGitLine -Arguments ($copyArguments + @('write-tree')) -GitExe $ProjectContext.GitExe -IndexPath $copy.IndexPath
  } catch {
    $failure = $_.Exception
    # A Git child whose exit could not be confirmed can still hold the copied
    # index, so the copy stays open on the failure (CrgCentralIndexCopy)
    # instead of being removed under it.
    if (Test-CrgContextUncertainFailure -Failure $_.Exception) { $keepCopy = $true; $_.Exception.Data['CrgCentralIndexCopy'] = $copy }
    throw
  } finally {
    if (-not $keepCopy) {
      $closed = & $closeCopy[0] -Copy $copy
      # This throw replaces a capture failure in flight, so it carries that
      # failure's reason as well.
      if (-not $closed.Ok) {
        $cause = if ($null -ne $failure) { "; capture had failed: $($failure.Message)" } else { '' }
        throw "index-copy cleanup is unconfirmed for '$($closed.Root)': $($closed.Reason)$cause"
      }
    }
  }
  $null = Get-CrgContextObjectArguments -ProjectContext $ProjectContext -Domain $Domain -Oid $tree
  $sha = [Security.Cryptography.SHA256]::Create()
  try {
    $indexSha = ([BitConverter]::ToString($sha.ComputeHash($index.Bytes))).Replace('-', '').ToLowerInvariant()
    $sharedSha = if ($null -eq $shared) { '-' } else { ([BitConverter]::ToString($sha.ComputeHash($shared.Bytes))).Replace('-', '').ToLowerInvariant() }
  } finally { $sha.Dispose() }
  return [pscustomobject]@{
    Domain = $Domain; IndexPath = $expectedIndex; IndexSha256 = $indexSha
    SharedIndexPath = $sharedPath; SharedIndexSha256 = $sharedSha
    TreeOid = $tree; TreeBytes = $null; ValidationState = 'copied-index-identity'; ReadyForReview = $false
  }
}

function Read-CrgCentralCommitLogBytes {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:public|private)\z', Options = 'None')][string]$Domain)
  $getHistoryBounds = @(Get-Command -Name Get-CrgPreparedHistoryBounds -Module paired-review-input -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  if ($getHistoryBounds.Count -ne 1) { throw 'history capture requires the retained prepared-input history bounds' }
  $bounds = & $getHistoryBounds[0]
  $parent = $ProjectContext.Domains[$Domain].Parent
  $prefix = Get-CrgContextObjectArguments -ProjectContext $ProjectContext -Domain $Domain -Oid $parent
  # Message bytes cannot delimit history records. Capture object identities
  # separately, then length-frame raw objects without pretty-format recoding.
  $newControl = @(Get-Command -Name New-CrgPairedIndexCopy -Module paired-diff -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  $closeControl = @(Get-Command -Name Close-CrgPairedIndexCopy -Module paired-diff -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  if ($newControl.Count -ne 1 -or $closeControl.Count -ne 1) { throw 'history capture requires the retained paired-diff file owner' }
  # Replacement suppression did not exclude graft/shallow ancestry overlays
  # (2026-09-06 merge review). Retain one empty file for both explicit overrides;
  # absence probes race creation. Reuse byte-copy custody, never an index input.
  $control = & $newControl[0] -Bytes ([byte[]]@()) -TempParent $ProjectContext.Domains.private.GitDir
  $output = New-Object IO.MemoryStream
  $keepControl = $false; $failure = $null
  try {
    $ids = Invoke-CrgStatusGit -Arguments ($prefix + @('rev-list', ('--max-count=' + $bounds.DomainCommitCount), $parent, '--')) -Maximum 1024 -GitExe $ProjectContext.GitExe -HistoryControlPath $control.IndexPath
    $width = if ([string]::Equals($ProjectContext.Domains[$Domain].ObjectFormat, 'sha1', [StringComparison]::Ordinal)) { 40 } else { 64 }
    $text = [Text.Encoding]::ASCII.GetString($ids)
    if ($text -cnotmatch ('\A(?:[0-9a-f]{' + $width + '}\n){1,' + $bounds.DomainCommitCount + '}\z')) { throw 'history capture did not return a bounded canonical commit list' }
    $shas = @($text.Substring(0, $text.Length - 1) -split "`n", 0)
    # rev-list can peel tags. Require the exact parent here, then authenticate
    # the parent and ancestors as commits in the raw object batch.
    if ($shas[0] -cne $parent) { throw 'history capture does not begin at the captured parent' }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $requests = @(foreach ($sha in $shas) {
      if (-not $seen.Add($sha)) { throw 'history capture returned a duplicate commit identity' }
      [pscustomobject]@{ Oid = $sha; Type = 'commit'; Maximum = [int]$bounds.CommitBytes }
    })
    # Keep the captured ancestry order and raw framing while sharing object
    # transport; batching must not trim history or pretty-format message bytes.
    $objects = Read-CrgCentralObjectBatch -ProjectContext $ProjectContext -Domain $Domain `
      -Requests $requests -MaximumAggregate ([long]$bounds.DomainCommitCount * $bounds.CommitBytes)
    $header = [Text.Encoding]::ASCII.GetBytes("crg-commit-history v1`n")
    $output.Write($header, 0, $header.Length)
    foreach ($sha in $shas) {
      $bytes = $objects[$sha]
      if ($bytes -isnot [byte[]] -or $bytes.Length -eq 0 -or $bytes.Length -gt $bounds.CommitBytes) { throw 'history capture omitted a nonempty bounded commit object' }
      $size = $bytes.Length.ToString([Globalization.CultureInfo]::InvariantCulture)
      $header = [Text.Encoding]::ASCII.GetBytes("commit $sha $size`n")
      if ($output.Length + $header.Length + $bytes.Length + 1 -gt $bounds.FramedDomainBytes) { throw 'commit-log capture overflow: framed domain history exceeds its byte cap' }
      $output.Write($header, 0, $header.Length)
      $output.Write($bytes, 0, $bytes.Length)
      $output.WriteByte(10)
    }
    # Returned after the finally confirms cleanup: a return here would emit
    # the history to the pipeline before that confirmation.
    $history = $output.ToArray()
  } catch {
    $failure = $_.Exception
    # As for the index copy: an unconfirmed Git child can still read the
    # graft/shallow control file, which stays open on the failure
    # (CrgCentralHistoryControl).
    if (Test-CrgContextUncertainFailure -Failure $_.Exception) { $keepControl = $true; $_.Exception.Data['CrgCentralHistoryControl'] = $control }
    throw
  } finally {
    $output.Dispose()
    if (-not $keepControl) {
      $closed = & $closeControl[0] -Copy $control
      if (-not $closed.Ok) {
        $cause = if ($null -ne $failure) { "; capture had failed: $($failure.Message)" } else { '' }
        throw "history-control cleanup is unconfirmed for '$($closed.Root)': $($closed.Reason)$cause"
      }
    }
  }
  return ,$history
}

function Write-CrgCentralPrivateMessageBlob {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][byte[]]$Bytes)
  if ($null -eq $Bytes -or $Bytes.Length -eq 0 -or $Bytes.Length -gt 1048576) { throw 'private message must contain 1 through 1048576 raw bytes' }
  # This selects the validated object namespace, not commit ancestry. A first
  # attachment has an actual empty parent tree even when no private parent exists.
  $prefix = Get-CrgContextObjectArguments -ProjectContext $ProjectContext -Domain private -Oid $ProjectContext.Domains.private.ParentTree
  $output = Invoke-CrgStatusGit -Arguments ($prefix + @('hash-object', '-t', 'blob', '-w', '--no-filters', '--stdin')) -Maximum 16384 -GitExe $ProjectContext.GitExe -InputBytes $Bytes
  $text = [Text.UTF8Encoding]::new($false, $true).GetString($output)
  if ($text -cnotmatch '\A[^\r\n]+\r?\n?\z') { throw 'private message write did not return one complete object ID' }
  $oid = $text.TrimEnd([char[]]@(13, 10))
  $readback = Read-CrgCentralBlobBytes -ProjectContext $ProjectContext -Domain private -BlobOid $oid -Maximum 1048576
  if (-not [Linq.Enumerable]::SequenceEqual([byte[]]$Bytes, [byte[]]$readback)) { throw 'private message readback differs from the captured input bytes' }
  # Object creation is not retention or review authority. The coordinator owns
  # the message-file lease and the private receipt/retention-ref publication.
  return $oid
}

Export-ModuleMember -Function Invoke-CrgCentralOperation, Write-CrgPhaseTiming, Get-CrgCentralProjectContext, Read-CrgCentralObjectBatch, Read-CrgCentralTreeBytes, Read-CrgCentralBlobBytes, Read-CrgCentralPreparationSource, Get-CrgCentralIndexTree, Read-CrgCentralCommitLogBytes, Write-CrgCentralPrivateMessageBlob
