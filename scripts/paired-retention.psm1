# Immutable closed-origin storage only. No branch, handoff or completed-pair activation.

$script:RetentionCommitMaximum = 2097152
$script:RetentionTreeMaximum = 16384
$script:RetentionReceiptMaximum = 65536
$script:RetentionReceiptLeaf = 'receipt.txt'
$script:DirectRefFormat = '--format=%(refname) %(objectname) %(symref) %(objecttype) %(flag)'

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
# were discarded: the reader stops a running child on it, and once the copy
# has finished refuses an exceeded capture whatever the exit code, since a
# short or empty capture alone never shows that nothing was discarded.
# Several scripts carry their own copy under the same name and one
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

function Get-CrgRetentionCommand {
  param([string]$Module, [string]$Name)
  $commands = @(Get-Command -Name $Name -Module $Module -CommandType Function -ListImported -ErrorAction SilentlyContinue)
  if ($commands.Count -ne 1) { throw "paired retention requires one retained '$Module/$Name' command" }
  return $commands[0]
}

function Get-CrgRetentionDigest {
  param([byte[]]$Bytes, [string]$ObjectFormat, [string]$Type)
  $hash = [Security.Cryptography.SHA256]::Create()
  # Ordinal: -ceq/-cne/-cin and switch compare by culture and ignore characters such as U+00AD.
  if ([string]::Equals($ObjectFormat, 'sha1', [StringComparison]::Ordinal)) { $hash.Dispose(); $hash = [Security.Cryptography.SHA1]::Create() }
  elseif (-not ([string]::IsNullOrEmpty($ObjectFormat) -or [string]::Equals($ObjectFormat, 'sha256', [StringComparison]::Ordinal))) { $hash.Dispose(); throw 'retention object format is invalid' }
  try {
    if (-not [string]::IsNullOrEmpty($Type)) {
      if (-not [System.Linq.Enumerable]::Contains([string[]]@('blob', 'tree', 'commit'), [string]$Type, [StringComparer]::Ordinal)) { throw 'retention object type is invalid' }
      $header = [Text.Encoding]::ASCII.GetBytes($Type + ' ' + $Bytes.Length.ToString([Globalization.CultureInfo]::InvariantCulture) + [char]0)
      $null = $hash.TransformBlock($header, 0, $header.Length, $null, 0)
    }
    $null = $hash.TransformFinalBlock($Bytes, 0, $Bytes.Length)
    return ([BitConverter]::ToString($hash.Hash)).Replace('-', '').ToLowerInvariant()
  } finally { $hash.Dispose() }
}

function Assert-CrgRetentionOid {
  param([string]$Oid, [string]$ObjectFormat)
  $width = if ([string]::Equals($ObjectFormat, 'sha1', [StringComparison]::Ordinal)) { 40 } elseif ([string]::Equals($ObjectFormat, 'sha256', [StringComparison]::Ordinal)) { 64 } else { throw 'retention object format is invalid' }
  if ($Oid -cnotmatch ('\A[0-9a-f]{' + $width + '}\z') -or $Oid -match '\A0+\z') { throw 'retention object identity is invalid' }
}

function Get-CrgRetentionOriginCommands {
  param([ValidatePattern('\A(?:paired-v1|first-attachment-v1)\z', Options = 'None')][string]$Origin)
  if ([string]::Equals($Origin, 'first-attachment-v1', [StringComparison]::Ordinal)) {
    return @{ Receipt = 'Read-CrgFirstAttachmentReceiptBytes'; Bundle = 'Read-CrgPreparedFirstAttachmentBundleBytes'
      Artifact = 'Read-CrgFirstAttachmentArtifactBytes'; SuccessfulArtifact = 'Read-CrgSuccessfulFirstAttachmentArtifactBytes'
      Exhaustion = 'Read-CrgFirstAttachmentExhaustionBytes' }
  }
  if (-not [string]::Equals($Origin, 'paired-v1', [StringComparison]::Ordinal)) { throw 'retention origin is unsupported' }
  return @{ Receipt = 'Read-CrgPairReceiptBytes'; Bundle = 'Read-CrgPreparedPairBundleBytes'
    Artifact = 'Read-CrgPairArtifactBytes'; SuccessfulArtifact = 'Read-CrgSuccessfulPairArtifactBytes'
    Exhaustion = 'Read-CrgPairExhaustionBytes' }
}

function Get-CrgRetentionGitArguments {
  param([object]$ProjectContext, [string]$Domain)
  if ($null -eq $ProjectContext -or $ProjectContext.Schema -ne 1 -or
      $ProjectContext.Domains -isnot [System.Collections.IDictionary] -or
      -not ([string]::Equals($Domain, 'public', [StringComparison]::Ordinal) -or [string]::Equals($Domain, 'private', [StringComparison]::Ordinal)) -or
      -not $ProjectContext.Domains.Contains($Domain)) { throw 'retention Git domain is invalid' }
  $selected = $ProjectContext.Domains[$Domain]
  $reader = Get-CrgRetentionCommand -Module central-context -Name Read-CrgCentralBlobBytes
  # Namespace commands do not consume a commit. Initial absence must not be
  # converted into a fabricated parent merely to obtain checked Git switches.
  & $reader.Module {
    param($Paths)
    foreach ($path in $Paths) { Assert-CrgContextAbsolutePath -Path $path }
  } @($ProjectContext.GitExe, $ProjectContext.Root, $selected.GitDir, $selected.CommonDir, $selected.ObjectDir)
  if (-not ([string]::Equals($selected.ObjectFormat, 'sha1', [StringComparison]::Ordinal) -or [string]::Equals($selected.ObjectFormat, 'sha256', [StringComparison]::Ordinal)) -or
      -not [string]::Equals($selected.ObjectDir, (Join-Path $selected.CommonDir 'objects'), [StringComparison]::OrdinalIgnoreCase)) { throw 'retention Git object namespace is invalid' }
  return ,([string[]]@("--git-dir=$($selected.GitDir)", "--work-tree=$($ProjectContext.Root)"))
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

function Invoke-CrgRetentionGit {
  param([object]$ProjectContext, [string]$Domain, [string[]]$Arguments,
    [int]$Maximum = 16384, [byte[]]$InputBytes, [int[]]$AllowedExitCodes = @(0), [int]$CompletionSeconds = 120)
  $prefix = Get-CrgRetentionGitArguments -ProjectContext $ProjectContext -Domain $Domain
  $quoted = foreach ($argument in (@('--no-pager') + $prefix + @('-c', 'core.fsmonitor=false', '-c', 'gc.auto=0', '-c', 'maintenance.auto=false') + $Arguments)) {
    if ($null -eq $argument -or $argument.Contains([char]0)) { throw 'retention Git argument is invalid' }
    $escaped = [regex]::Replace($argument, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    '"' + $escaped + '"'
  }
  $start = New-Object Diagnostics.ProcessStartInfo
  $start.FileName = $ProjectContext.GitExe; $start.Arguments = $quoted -join ' '
  $start.UseShellExecute = $false; $start.CreateNoWindow = $true
  $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
  $start.RedirectStandardInput = $null -ne $InputBytes
  foreach ($name in @($start.EnvironmentVariables.Keys)) {
    if ($name -imatch '^GIT_') { $start.EnvironmentVariables.Remove($name) }
  }
  foreach ($entry in @{ GIT_NO_REPLACE_OBJECTS = '1'; GIT_NO_LAZY_FETCH = '1'; GIT_CONFIG_NOSYSTEM = '1'; GIT_CONFIG_SYSTEM = 'NUL'; GIT_CONFIG_GLOBAL = 'NUL'; GIT_OPTIONAL_LOCKS = '0' }.GetEnumerator()) {
    $start.EnvironmentVariables[$entry.Key] = $entry.Value
  }
  Initialize-CrgBoundedSinkNative
  $process = New-Object Diagnostics.Process
  $process.StartInfo = $start; $started = $false
  $confirmed = $false; $copy = $null; $errorCopy = $null; $failure = $null
  $output = New-Object CrgBoundedCapture.SinkV1 ([long]$Maximum)
  $errors = New-Object CrgBoundedCapture.SinkV1 ([long]65536)
  try {
    # Match the existing capture transport's PS5 no-preamble binary stdin rule.
    $priorEncoding = $null; $switchedInput = $false
    if ($null -ne $InputBytes -and $null -eq $start.PSObject.Properties['StandardInputEncoding']) {
      $priorEncoding = Set-CrgProcessConsoleEncoding -ConsoleInput -Encoding ([Text.UTF8Encoding]::new($false)); $switchedInput = $true
    } elseif ($null -ne $InputBytes) { $start.StandardInputEncoding = [Text.UTF8Encoding]::new($false) }
    try { $started = $process.Start() } finally { if ($switchedInput) { $null = Set-CrgProcessConsoleEncoding -ConsoleInput -Encoding $priorEncoding } }
    if (-not $started) { throw 'retention Git launch failed' }
    $copy = $process.StandardOutput.BaseStream.CopyToAsync($output)
    $errorCopy = $process.StandardError.BaseStream.CopyToAsync($errors)
    if ($null -ne $InputBytes) {
      try { $process.StandardInput.BaseStream.Write($InputBytes, 0, $InputBytes.Length) }
      finally { $process.StandardInput.Close() }
    }
    $deadline = [DateTime]::UtcNow.AddSeconds($CompletionSeconds)
    while (-not $process.WaitForExit(50)) {
      if ($output.Exceeded -or $errors.Exceeded -or [DateTime]::UtcNow -ge $deadline) { break }
    }
    if (-not $process.HasExited) {
      if ($output.Exceeded) { throw 'retention Git output exceeds its bound' }
      if ($errors.Exceeded) { throw 'retention Git error output exceeds its bound' }
      throw 'retention Git command timed out'
    }
    # Bounded even after the root's exit: a worker that outlives the root can
    # hold a pipe open, and the cleanup check then decides.
    if (-not [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($copy, $errorCopy), 10000)) { throw 'retention Git output did not reach end of file after the root exited' }
    $null = $copy.GetAwaiter().GetResult(); $null = $errorCopy.GetAwaiter().GetResult()
    $confirmed = $true
    if ($process.ExitCode -notin $AllowedExitCodes) { throw "retention Git failed ($($process.ExitCode)): $([Text.UTF8Encoding]::new($false).GetString($errors.ToArray()))" }
    if ($output.Exceeded) { throw 'retention Git output exceeds its bound' }
    if ($errors.Exceeded) { throw 'retention Git error output exceeds its bound' }
    return [pscustomobject]@{ ExitCode = $process.ExitCode; Bytes = [byte[]]$output.ToArray() }
  } catch { $failure = $_.Exception; throw }
  finally {
    # The root has exited and both pipes reached end of file only where
    # $confirmed is set. Otherwise Test-CrgGitChildQuiescent decides within its
    # bound, so a child that survives its stop cannot hang retention. A child
    # it cannot confirm can still be using the pinned namespace, so it is
    # raised as uncertain with its process object undisposed and the original
    # failure inside (Save-CrgRetentionUncertainPins).
    if ($started -and -not $confirmed -and -not (Test-CrgGitChildQuiescent -Process $process -OutputCopy $copy -ErrorCopy $errorCopy)) {
      $uncertain = New-Object InvalidOperationException -ArgumentList 'retention Git child exit is unconfirmed; preserve prepared objects', $failure
      $uncertain.Data['CrgUncertainGitChild'] = $process
      throw $uncertain
    }
    $process.Dispose()
  }
}

function Get-CrgRetentionGitLine {
  param([object]$ProjectContext, [string]$Domain, [string[]]$Arguments, [byte[]]$InputBytes)
  $result = Invoke-CrgRetentionGit -ProjectContext $ProjectContext -Domain $Domain -Arguments $Arguments -InputBytes $InputBytes
  $text = [Text.UTF8Encoding]::new($false, $true).GetString($result.Bytes)
  if ($text -cnotmatch '\A[^\r\n]+\r?\n?\z') { throw 'retention Git did not return one complete line' }
  return $text.TrimEnd([char[]]@(13, 10))
}

# Release no namespace pin while a child that can still use the namespace is
# alive (docs/paired-retention-v1.md). A failure carrying an uncertain
# reference or an unconfirmed Git child exit takes the pins and the project
# context instead of their disposal, and the operation caller retains it.
# Nested custody (the writer's own reread) adds to the pins already carried.
# Returns whether the pins were handed over; the caller disposes them if not.
function Save-CrgRetentionUncertainPins {
  param([Exception]$Failure, [object]$Pins, [object]$ProjectContext)
  $marked = $Failure
  while ($null -ne $marked -and -not $marked.Data.Contains('CrgPairRetentionUncertainReference') -and -not $marked.Data.Contains('CrgUncertainGitChild')) { $marked = $marked.InnerException }
  if ($null -eq $marked) { return $false }
  $carried = New-Object 'System.Collections.Generic.List[object]'
  if ($null -ne $marked.Data['CrgPairRetentionNamespacePins']) { foreach ($pin in $marked.Data['CrgPairRetentionNamespacePins']) { $carried.Add($pin) } }
  foreach ($pin in $Pins) { $carried.Add($pin) }
  $marked.Data['CrgPairRetentionNamespacePins'] = $carried
  $marked.Data['CrgPairRetentionProjectContext'] = $ProjectContext
  return $true
}

function Open-CrgRetentionContext {
  param([object]$ProjectContext, [ValidatePattern('\A(?:paired-v1|first-attachment-v1)\z', Options = 'None')][string]$Origin = 'paired-v1')
  if ($null -eq $ProjectContext -or $ProjectContext.Schema -ne 1 -or
      $ProjectContext.Domains -isnot [System.Collections.IDictionary] -or $ProjectContext.Domains.Count -ne 2 -or
      $null -eq $ProjectContext.Runtime -or $ProjectContext.Runtime.ReadFile -isnot [scriptblock] -or
      $ProjectContext.Runtime.Id -cnotmatch '\A[0-9a-f]{64}\z' -or $ProjectContext.Runtime.Payloads -isnot [System.Collections.IDictionary]) { throw 'retention requires the retained two-domain runtime context' }
  $paths = New-Object 'System.Collections.Generic.List[string]'
  foreach ($domain in @('public', 'private')) {
    if (-not $ProjectContext.Domains.Contains($domain)) { throw 'retention domain is absent' }
    $selected = $ProjectContext.Domains[$domain]
    $null = Get-CrgRetentionGitArguments -ProjectContext $ProjectContext -Domain $domain
    if (-not [string]::Equals($Origin, 'first-attachment-v1', [StringComparison]::Ordinal) -or -not [string]::Equals($domain, 'private', [StringComparison]::Ordinal) -or -not [string]::Equals($selected.Parent, 'absent', [StringComparison]::Ordinal)) {
      Assert-CrgRetentionOid -Oid $selected.Parent -ObjectFormat $selected.ObjectFormat
    }
    if (-not [string]::Equals($selected.ObjectDir, (Join-Path $selected.CommonDir 'objects'), [StringComparison]::OrdinalIgnoreCase)) { throw 'retention object directory differs from its domain' }
    $paths.Add($selected.GitDir); $paths.Add($selected.CommonDir); $paths.Add($selected.ObjectDir)
  }
  if ([string]::Equals($ProjectContext.Domains.public.CommonDir, $ProjectContext.Domains.private.CommonDir, [StringComparison]::OrdinalIgnoreCase) -or
      -not [string]::Equals($ProjectContext.Domains.private.GitDir, $ProjectContext.Domains.private.CommonDir, [StringComparison]::OrdinalIgnoreCase)) { throw 'retention requires separate databases and a concrete private Git directory' }
  $owner = Get-CrgRetentionCommand -Module paired-diff -Name New-CrgPairedIndexCopy
  $pins = & $owner.Module {
    param([string[]]$Paths)
    Initialize-CrgAttributeNeutralNative
    $pins = New-Object 'System.Collections.Generic.List[object]'
    try {
      # A descendant chain cannot upgrade an already weak ancestor pin.
      foreach ($path in @($Paths | Sort-Object Length)) { $null = Enter-CrgAttributeNeutralDirectoryChain -Path $path -Pins $pins -DenyLeafRename }
      return ,$pins
    } catch { foreach ($pin in $pins) { $pin.Handle.Dispose() }; throw }
  } -Paths $paths.ToArray()
  try {
    foreach ($domain in @('public', 'private')) {
      $selected = $ProjectContext.Domains[$domain]
      $lineLimit = 16384
      $namespace = Invoke-CrgRetentionGit -ProjectContext $ProjectContext -Domain $domain -Maximum (3 * $lineLimit) -Arguments @(
        'rev-parse', '--path-format=absolute', '--git-common-dir', '--git-path', 'objects', '--show-object-format')
      $utf8 = [Text.UTF8Encoding]::new($false, $true)
      $response = [regex]::Match($utf8.GetString($namespace.Bytes), '\A([^\r\n]+\r?\n)([^\r\n]+\r?\n)([^\r\n]+(?:\r?\n)?)\z')
      if (-not $response.Success) { throw 'retention Git namespace did not return three complete values' }
      $lines = foreach ($record in $response.Groups[1..3]) {
        if ($utf8.GetByteCount($record.Value) -gt $lineLimit) { throw 'retention Git namespace line exceeds its byte bound' }
        $record.Value.TrimEnd([char[]]@(13, 10))
      }
      $common = $lines[0].Replace('/', '\')
      $objects = $lines[1].Replace('/', '\')
      $format = $lines[2]
      if (-not [string]::Equals($common, $selected.CommonDir, [StringComparison]::OrdinalIgnoreCase) -or
          -not [string]::Equals($objects, $selected.ObjectDir, [StringComparison]::OrdinalIgnoreCase) -or -not [string]::Equals($format, $selected.ObjectFormat, [StringComparison]::Ordinal)) { throw 'retention Git namespace changed under custody' }
      foreach ($leaf in @('alternates', 'http-alternates')) {
        $file = & $ProjectContext.Runtime.ReadFile -Path (Join-Path $selected.ObjectDir ('info/' + $leaf)) -Maximum 65536 -AllowAbsent
        if ($null -eq $file -or $file.Present -isnot [bool] -or $file.Present) { throw 'retention requires positively absent object alternates' }
      }
    }
    return ,$pins
  } catch {
    if (-not (Save-CrgRetentionUncertainPins -Failure $_.Exception -Pins $pins -ProjectContext $ProjectContext)) { foreach ($pin in $pins) { $pin.Handle.Dispose() } }
    throw
  }
}

function Read-CrgRetentionObjects {
  param([object]$ProjectContext, [string]$Domain, [object[]]$Requests, [long]$MaximumAggregate,
    [switch]$DiscardTreeBytes)
  $reader = Get-CrgRetentionCommand -Module central-context -Name Read-CrgCentralObjectBatch
  $aggregateArguments = @{}
  if ($PSBoundParameters.ContainsKey('MaximumAggregate')) { $aggregateArguments.MaximumAggregate = $MaximumAggregate }
  return & $reader -ProjectContext $ProjectContext -Domain $Domain -Requests $Requests -DiscardTreeBytes:$DiscardTreeBytes @aggregateArguments
}

function Read-CrgRetentionObject {
  param([object]$ProjectContext, [string]$Domain, [string]$Oid, [string]$Type, [int]$Maximum)
  $format = $ProjectContext.Domains[$Domain].ObjectFormat
  Assert-CrgRetentionOid -Oid $Oid -ObjectFormat $format
  $objects = Read-CrgRetentionObjects -ProjectContext $ProjectContext -Domain $Domain `
    -Requests @([pscustomobject]@{ Oid = $Oid; Type = $Type; Maximum = $Maximum }) -MaximumAggregate $Maximum
  $bytes = $objects[$Oid]
  if ($bytes -isnot [byte[]]) { throw 'retention object batch omitted the requested identity' }
  return ,$bytes
}

function Read-CrgRetentionCommitBytes {
  param([byte[]]$Bytes, [string]$ObjectFormat)
  $separator = -1
  for ($i = 0; $i -lt $Bytes.Length - 1; $i++) { if ($Bytes[$i] -eq 10 -and $Bytes[$i + 1] -eq 10) { $separator = $i; break } }
  if ($separator -lt 0) { throw 'retained commit has no header/message boundary' }
  # Legacy author headers need not be UTF-8. Only ASCII tree/parent records
  # determine ancestry; preserve every message byte without decoding/normalizing.
  $lines = [Text.Encoding]::GetEncoding(28591).GetString($Bytes, 0, $separator) -split "`n", 0
  if ($lines[0] -cnotmatch '\Atree ([0-9a-f]+)\z') { throw 'retained commit lacks its leading tree record' }
  $tree = [string]$Matches[1]; Assert-CrgRetentionOid -Oid $tree -ObjectFormat $ObjectFormat
  $parents = New-Object 'System.Collections.Generic.List[string]'
  for ($i = 1; $i -lt $lines.Count; $i++) {
    if ($lines[$i].StartsWith('tree ', [StringComparison]::Ordinal)) { throw 'retained commit repeats its tree record' }
    if ($lines[$i].StartsWith('parent ', [StringComparison]::Ordinal)) {
      $parent = $lines[$i].Substring(7); Assert-CrgRetentionOid -Oid $parent -ObjectFormat $ObjectFormat; $parents.Add($parent)
    }
  }
  $message = New-Object byte[] ($Bytes.Length - $separator - 2)
  [Array]::Copy($Bytes, $separator + 2, $message, 0, $message.Length)
  return [pscustomobject]@{ TreeOid = $tree; Parents = $parents.ToArray(); MessageBytes = $message }
}

function Read-CrgRetentionCommit {
  param([object]$ProjectContext, [string]$Domain, [string]$Oid)
  $bytes = Read-CrgRetentionObject -ProjectContext $ProjectContext -Domain $Domain -Oid $Oid -Type commit -Maximum $script:RetentionCommitMaximum
  return Read-CrgRetentionCommitBytes -Bytes $bytes -ObjectFormat $ProjectContext.Domains[$Domain].ObjectFormat
}

function Get-CrgDirectLooseRefProbe {
  param([object]$ProjectContext, [string]$Domain, [string]$Ref)
  # The path hint keeps ordinary packed or absent refs on the existing lookup
  # sequence. A packed row can be shadowed by a differently cased loose ref
  # on Windows, so only an exact Git row with an empty flag can qualify.
  if ($Ref -cmatch '\Arefs/(?:heads|crg-pairs|crg-results)/[A-Za-z0-9_-]+(?:[./][A-Za-z0-9_-]+)*\z' -and
      $Ref -inotmatch '/(?:CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:[./]|\z)') {
    $null = Get-CrgRetentionGitArguments -ProjectContext $ProjectContext -Domain $Domain
    $selected = $ProjectContext.Domains[$Domain]
    # Table-backed refs also report an empty flag for direct records.
    if ([IO.File]::Exists([IO.Path]::Combine($selected.CommonDir, $Ref)) -and
        -not [IO.Directory]::Exists([IO.Path]::Combine($selected.CommonDir, 'reftable'))) {
      return [pscustomobject]@{
        Arguments = @('for-each-ref', '--count=2', $script:DirectRefFormat, '--', $Ref)
        RowPattern = '\A' + [regex]::Escape($Ref) + ' ([0-9a-f]+)  (?:commit|tree|blob|tag) '
      }
    }
  }
}

function Get-CrgAdmissionPublicLooseRefs {
  param([object]$ProjectContext, [string]$BranchRef, [string]$ResultRef)
  if (-not $BranchRef.StartsWith('refs/heads/', [StringComparison]::Ordinal) -or
      -not $ResultRef.StartsWith('refs/crg-results/', [StringComparison]::Ordinal)) { return }
  $branch = Get-CrgDirectLooseRefProbe -ProjectContext $ProjectContext -Domain public -Ref $BranchRef
  if ($null -eq $branch) { return }
  $result = Get-CrgDirectLooseRefProbe -ProjectContext $ProjectContext -Domain public -Ref $ResultRef
  if ($null -eq $result) { return }

  # Disjoint namespaces fix the order under bytewise refname sorting. The extra
  # row exposes prefix matches so only the exact pair can skip individual reads.
  $git = Invoke-CrgRetentionGit -ProjectContext $ProjectContext -Domain public -Maximum 32768 -Arguments @(
    'for-each-ref', '--count=3', '--sort=refname', $script:DirectRefFormat, '--', $ResultRef, $BranchRef)
  $rows = [Text.Encoding]::ASCII.GetString($git.Bytes).Split([char]10)
  if ($rows.Length -ne 3 -or $rows[2].Length -ne 0 -or $rows[0].Length -ge 16384 -or $rows[1].Length -ge 16384) { return }
  if ($rows[0] -cnotmatch ($result.RowPattern + '\r?\z')) { return }
  $resultOid = [string]$Matches[1]
  if ($rows[1] -cnotmatch ($branch.RowPattern + '\r?\z')) { return }
  $branchOid = [string]$Matches[1]
  Assert-CrgRetentionOid -Oid $branchOid -ObjectFormat $ProjectContext.Domains.public.ObjectFormat
  Assert-CrgRetentionOid -Oid $resultOid -ObjectFormat $ProjectContext.Domains.public.ObjectFormat
  return [pscustomobject]@{ Branch = $branchOid; Result = $resultOid }
}

function Get-CrgRetentionRef {
  param([object]$ProjectContext, [string]$Domain, [string]$Ref)
  $probe = Get-CrgDirectLooseRefProbe -ProjectContext $ProjectContext -Domain $Domain -Ref $Ref
  if ($null -ne $probe) {
    $result = Invoke-CrgRetentionGit -ProjectContext $ProjectContext -Domain $Domain -Arguments $probe.Arguments
    $text = [Text.Encoding]::ASCII.GetString($result.Bytes)
    if ($text -cmatch ($probe.RowPattern + '\r?\n\z')) {
      $oid = [string]$Matches[1]
      Assert-CrgRetentionOid -Oid $oid -ObjectFormat $ProjectContext.Domains[$Domain].ObjectFormat
      return $oid
    }
  }
  $symbolic = Invoke-CrgRetentionGit -ProjectContext $ProjectContext -Domain $Domain -Arguments @('symbolic-ref', '--quiet', '--no-recurse', $Ref) -AllowedExitCodes @(0, 1)
  if ($symbolic.ExitCode -eq 0) { throw 'retention ref must be direct, including when its symbolic target is absent' }
  $exists = Invoke-CrgRetentionGit -ProjectContext $ProjectContext -Domain $Domain -Arguments @('show-ref', '--verify', '--quiet', $Ref) -AllowedExitCodes @(0, 1)
  if ($exists.ExitCode -eq 1) { return $null }
  $line = Get-CrgRetentionGitLine -ProjectContext $ProjectContext -Domain $Domain -Arguments @('for-each-ref', '--count=2', '--format=%(refname) %(objectname) %(symref)', $Ref)
  if ($line -cnotmatch ('\A' + [regex]::Escape($Ref) + ' ([0-9a-f]+) \z')) { throw 'retention ref changed or is not one exact direct reference' }
  $oid = [string]$Matches[1]; Assert-CrgRetentionOid -Oid $oid -ObjectFormat $ProjectContext.Domains[$Domain].ObjectFormat
  return $oid
}

function New-CrgRetentionRef {
  param([object]$ProjectContext, [object]$OperationLock, [string]$Domain, [string]$Ref, [string]$Oid)
  Assert-CrgRetentionOid -Oid $Oid -ObjectFormat $ProjectContext.Domains[$Domain].ObjectFormat
  $bindHooks = Get-CrgRetentionCommand -Module central-guards -Name Get-CrgCentralGuardBinding
  $hooksPath = & $bindHooks -ProjectContext $ProjectContext -OperationLock $OperationLock -Domain $Domain
  $hookPattern = '\A' + [regex]::Escape((Join-Path $ProjectContext.Domains.private.GitDir '.crg-hooks-')) + '[0-9a-f]{32}\\' + $Domain + '\z'
  if ($hooksPath -isnot [string] -or $hooksPath -cnotmatch $hookPattern) { throw 'retention reference requires the admitted private hook projection for this domain' }
  # update-ref can invoke existing reference-transaction hooks. Preserve those
  # hooks through command-scoped binding despite mutable configuration, and
  # own the entire child lifetime, not only the Git root process.
  $commands = @{}
  foreach ($name in @('Start-CrgPairedReviewProcess', 'Wait-CrgPairedReviewProcess', 'Complete-CrgPairedReviewProcess', 'Stop-CrgPairedReviewProcess', 'Close-CrgPairedReviewProcess')) {
    $commands[$name] = Get-CrgRetentionCommand -Module paired-process -Name $name
  }
  $prefix = Get-CrgRetentionGitArguments -ProjectContext $ProjectContext -Domain $Domain
  $environmentBuilder = Get-CrgRetentionCommand -Module paired-review-session -Name Invoke-CrgPairedReviewSession
  # The native launcher requires one canonical Path entry. Share raw environment
  # normalization with review dispatch, then retain this transport's Git policy.
  $normalizedEnvironment = & $environmentBuilder.Module { return ,(Get-CrgPairedSessionEnvironment) }
  $environment = New-Object 'System.Collections.Generic.List[string]'
  foreach ($entry in $normalizedEnvironment) {
    if ($entry -inotmatch '\AGIT_') { $environment.Add($entry) }
  }
  foreach ($entry in @{ GIT_NO_REPLACE_OBJECTS = '1'; GIT_NO_LAZY_FETCH = '1'; GIT_CONFIG_NOSYSTEM = '1'; GIT_CONFIG_SYSTEM = 'NUL'; GIT_CONFIG_GLOBAL = 'NUL'; GIT_OPTIONAL_LOCKS = '0' }.GetEnumerator()) {
    $environment.Add($entry.Key + '=' + $entry.Value)
  }
  $zero = '0' * $Oid.Length
  $arguments = @('--no-pager') + $prefix + @('-c', 'core.fsmonitor=false', '-c', 'gc.auto=0', '-c', 'maintenance.auto=false', '-c', "core.hooksPath=$hooksPath", 'update-ref', '--no-deref', $Ref, $Oid, $zero)
  $session = $null; $closed = $false
  try {
    try {
      $session = & $commands['Start-CrgPairedReviewProcess'] -ApplicationName $ProjectContext.GitExe -Arguments $arguments -WorkingDirectory $ProjectContext.Root -EnvironmentEntries $environment.ToArray()
    } catch {
      $failure = $_.Exception
      while ($null -ne $failure -and -not $failure.Data.Contains('CrgPairedProcessSession')) { $failure = $failure.InnerException }
      if ($null -ne $failure) { $session = $failure.Data['CrgPairedProcessSession'] }
      throw
    }
    $observations = @(& $commands['Wait-CrgPairedReviewProcess'] -Session $session -TimeoutMilliseconds 60000)
    if ($observations.Count -ne 1 -or -not $observations[0].Quiescent -or $null -ne $observations[0].Error) { throw 'retention reference child did not finish within the owned lifetime bound' }
    $observations = @(& $commands['Complete-CrgPairedReviewProcess'] -Session $session -TimeoutMilliseconds 0)
    if ($observations.Count -ne 1) { throw 'retention reference completion returned an invalid observation count' }
    $observation = $observations[0]
    $closed = $observation.Closed -and $observation.Quiescent
    if (-not $observation.ProcessCreated -or -not $observation.ExitObserved -or $observation.ActiveProcesses -ne 0 -or
        -not $closed -or $null -ne $observation.Error -or $observation.ExitCode -ne 0) { throw 'retention reference transaction failed or did not establish complete child exit' }
  } finally {
    if ($null -ne $session -and -not $closed) {
      try {
        $stopped = @(& $commands['Stop-CrgPairedReviewProcess'] -Session $session -TimeoutMilliseconds 60000)
        if ($stopped.Count -ne 1 -or -not $stopped[0].Quiescent) { throw 'retention reference child cleanup is unconfirmed' }
        $completion = @(& $commands['Close-CrgPairedReviewProcess'] -Session $session)
        if ($completion.Count -ne 1 -or -not $completion[0].Closed -or -not $completion[0].Quiescent) { throw 'retention reference ownership release is unconfirmed' }
      } catch {
        $uncertain = [InvalidOperationException]::new('retention reference descendant cleanup is unconfirmed; native session and namespace ownership must remain retained', $_.Exception)
        $uncertain.Data['CrgPairedProcessSession'] = $session
        $uncertain.Data['CrgPairRetentionUncertainReference'] = $Ref
        throw $uncertain
      }
    }
  }
  if ((Get-CrgRetentionRef -ProjectContext $ProjectContext -Domain $Domain -Ref $Ref) -cne $Oid) { throw 'new retention reference failed exact reread' }
}

function Get-CrgRetentionLeafBounds {
  param([object]$Receipt)
  $bounds = [ordered]@{ ($script:RetentionReceiptLeaf) = $script:RetentionReceiptMaximum; 'prepared-pair.txt' = 16384; 'public.tree' = 16777216; 'private.tree' = 16777216 }
  foreach ($name in @('review-unit.txt', 'governing.preparation', 'candidate.preparation', 'public.patch', 'private.patch',
      'PLAN-CONSISTENCY-REPORT.md', 'COMMIT-MESSAGE.txt', 'context-inventory.txt', 'DIFF.patch', 'SCOPE.md', 'PROMPT.md',
      'PROJECT-MODE.txt', 'public.stat', 'private.stat', 'public.name-status', 'private.name-status', 'COMMIT-LOG.txt')) {
    $bounds.Add($name, 16777216)
  }
  $bounds['governing.preparation'] = 20971520; $bounds['candidate.preparation'] = 20971520
  $getHistoryBounds = Get-CrgRetentionCommand -Module paired-review-input -Name Get-CrgPreparedHistoryBounds
  $bounds['COMMIT-LOG.txt'] = (& $getHistoryBounds).RenderedBytes
  foreach ($attempt in $Receipt.ReviewAttempts) {
    $stem = 'leg-' + $attempt.Leg + '-attempt-' + $attempt.Attempt
    $bounds.Add($stem + '.transcript', 67108864)
    if ($attempt.VerdictSha256 -cne '-') { $bounds.Add($stem + '.verdict', 16777216) }
    if ($attempt.ExhaustionSha256 -cne '-') { $bounds.Add($stem + '.exhaustion', 16777216) }
  }
  return ,$bounds
}

function Read-CrgRetentionTree {
  param([object]$ProjectContext, [string]$TreeOid,
    [Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$VerifiedBytes, [switch]$DeferGitListing)
  $format = $ProjectContext.Domains.private.ObjectFormat
  Assert-CrgRetentionOid -Oid $TreeOid -ObjectFormat $format
  if ($VerifiedBytes.Length -gt $script:RetentionTreeMaximum -or
      -not [string]::Equals((Get-CrgRetentionDigest -Bytes $VerifiedBytes -ObjectFormat $format -Type tree), $TreeOid, [StringComparison]::Ordinal)) {
    throw 'retention tree bytes exceed the bound or differ from the requested tree identity'
  }
  $null = Get-CrgRetentionGitArguments -ProjectContext $ProjectContext -Domain private
  # Only the literal regular-file mode and fixed ASCII names have this exact
  # ls-tree rendering. Leave Git's normalization of other encodings to Git.
  $oidBytes = [int]($TreeOid.Length / 2)
  $listing = [Text.StringBuilder]::new()
  $offset = 0
  while ($offset -lt $VerifiedBytes.Length) {
    $end = [Array]::IndexOf($VerifiedBytes, [byte]0, $offset)
    if ($end -lt 0 -or $end + 1 + $oidBytes -gt $VerifiedBytes.Length) { break }
    $header = [Text.Encoding]::ASCII.GetString($VerifiedBytes, $offset, $end - $offset)
    if ($header -cnotmatch '\A100644 ([A-Za-z0-9][A-Za-z0-9.-]*)\z') { break }
    $oid = [BitConverter]::ToString($VerifiedBytes, $end + 1, $oidBytes).Replace('-', '').ToLowerInvariant()
    $null = $listing.Append("100644 blob $oid`t").Append($Matches[1]).Append([char]0)
    if ($listing.Length -gt $script:RetentionTreeMaximum) { throw 'retention tree listing exceeds its byte bound' }
    $offset = $end + 1 + $oidBytes
  }
  if ($offset -eq $VerifiedBytes.Length) { $text = $listing.ToString() }
  # A fallback child must have sole custody of the outstanding Git read.
  elseif ($DeferGitListing) { return $null }
  else {
    # Without --full-tree, ls-tree lists only the part of the tree under the
    # child's directory inside the work tree. This child inherits the Windows
    # process directory (not the PowerShell location), so a gate started from a
    # project subfolder read every flat retention tree as empty (2026-10-02).
    $result = Invoke-CrgRetentionGit -ProjectContext $ProjectContext -Domain private -Arguments @('ls-tree', '--full-tree', '-z', $TreeOid) -Maximum $script:RetentionTreeMaximum
    $text = [Text.UTF8Encoding]::new($false, $true).GetString($result.Bytes)
  }
  if ($text.Length -eq 0 -or $text[$text.Length - 1] -ne [char]0) { throw 'retention metadata tree is empty or truncated' }
  $entries = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)
  foreach ($line in ($text.Substring(0, $text.Length - 1) -split [char]0, 0)) {
    if ($line -cnotmatch '\A100644 blob ([0-9a-f]+)\t([A-Za-z0-9][A-Za-z0-9.-]*)\z') { throw 'retention tree contains a non-fixed regular leaf' }
    $oid = [string]$Matches[1]; $name = [string]$Matches[2]
    Assert-CrgRetentionOid -Oid $oid -ObjectFormat $format
    if ($entries.ContainsKey($name)) { throw 'retention tree contains duplicate leaf names' }
    $entries.Add($name, $oid)
  }
  return ,$entries
}

function Get-CrgRetentionReceiptRequest {
  param([System.Collections.Generic.Dictionary[string,string]]$Entries)
  if (-not $Entries.ContainsKey($script:RetentionReceiptLeaf)) { throw 'retention tree lacks the immutable receipt' }
  return [pscustomobject]@{ Oid = $Entries[$script:RetentionReceiptLeaf]; Type = 'blob'; Maximum = $script:RetentionReceiptMaximum }
}

function Read-CrgRetentionRecord {
  param([object]$ProjectContext, [string]$ReceiptSha256, [string]$ExpectedOrigin)
  if ($ReceiptSha256 -cnotmatch '\A[0-9a-f]{64}\z') { throw 'retention receipt key is not canonical SHA256' }
  $ref = 'refs/crg-pairs/' + $ReceiptSha256
  $oid = Get-CrgRetentionRef -ProjectContext $ProjectContext -Domain private -Ref $ref
  if ($null -eq $oid) { throw 'required private pair retention reference is absent' }
  $reader = Get-CrgRetentionCommand -Module central-context -Name Read-CrgCentralObjectBatch
  if (-not [StringComparer]::Ordinal.Equals($reader.Module.Path, (Join-Path $PSScriptRoot 'central-context.psm1'))) { throw 'retention record requires the object reader from the same release' }
  $metadata = [pscustomobject]@{ Project = $ProjectContext; Commit = $null; Entries = $null; ReceiptBytes = $null; FallbackTreeBytes = $null }
  $commitRequest = [pscustomobject]@{ Oid = $oid; Type = 'commit'; Maximum = $script:RetentionCommitMaximum }
  $nextRequest = $ExecutionContext.SessionState.Module.NewBoundScriptBlock({
    param($Record, $Request, $Bytes)
    if ([string]::Equals($Request.Type, 'commit', [StringComparison]::Ordinal)) {
      $Record.Commit = Read-CrgRetentionCommitBytes -Bytes $Bytes -ObjectFormat $Record.Project.Domains.private.ObjectFormat
      return [pscustomobject]@{ Oid = $Record.Commit.TreeOid; Type = 'tree'; Maximum = $script:RetentionTreeMaximum }
    }
    if ([string]::Equals($Request.Type, 'tree', [StringComparison]::Ordinal)) {
      $Record.Entries = Read-CrgRetentionTree -ProjectContext $Record.Project -TreeOid $Request.Oid -VerifiedBytes $Bytes -DeferGitListing
      if ($null -eq $Record.Entries) { $Record.FallbackTreeBytes = $Bytes; return }
      return Get-CrgRetentionReceiptRequest -Entries $Record.Entries
    }
    $Record.ReceiptBytes = $Bytes
  })
  $null = & $reader.Module {
    param($Project, $Request, $NextRequest, $Metadata)
    $prefix = Get-CrgContextObjectArguments -ProjectContext $Project -Domain private -Oid $Request.Oid
    $ordered = New-Object 'System.Collections.Generic.List[object]'
    $ordered.Add($Request)
    Read-CrgCentralGitObjectBatch -GitExe $Project.GitExe -Prefix $prefix -OidWidth $Request.Oid.Length -Ordered $ordered `
      -NextRequest $NextRequest -RequestContext $Metadata
  } $ProjectContext $commitRequest $nextRequest $metadata
  $commit = $metadata.Commit; $entries = $metadata.Entries; $bytes = $metadata.ReceiptBytes
  if ($null -ne $metadata.FallbackTreeBytes) {
    $entries = Read-CrgRetentionTree -ProjectContext $ProjectContext -TreeOid $commit.TreeOid -VerifiedBytes $metadata.FallbackTreeBytes
    $request = Get-CrgRetentionReceiptRequest -Entries $entries
    $bytes = Read-CrgRetentionObject -ProjectContext $ProjectContext -Domain private -Oid $request.Oid -Type $request.Type -Maximum $request.Maximum
  }
  $separator = [Array]::IndexOf($bytes, [byte]10)
  if ($separator -lt 0 -or $separator -gt 64) { throw 'retained receipt lacks a bounded closed-origin header' }
  $header = [Text.Encoding]::ASCII.GetString($bytes, 0, $separator)
  $origin = if ([string]::Equals($header, 'crg-pair-receipt v1', [StringComparison]::Ordinal)) { 'paired-v1' }
    elseif ([string]::Equals($header, 'crg-first-attachment-receipt v1', [StringComparison]::Ordinal)) { 'first-attachment-v1' }
    else { throw 'retained receipt has an unsupported origin' }
  if (-not [string]::IsNullOrEmpty($ExpectedOrigin) -and -not [string]::Equals($ExpectedOrigin, $origin, [StringComparison]::Ordinal)) { throw 'retained receipt differs from the explicitly selected origin' }
  # This in-memory dispatch key is not a stored completion pointer or approval.
  # The fixed private ref and exact raw receipt supply the predecessor identity.
  $newPointer = Get-CrgRetentionCommand -Module paired-governance -Name New-CrgCompletedPairPointerBytes
  $pointerBytes = & $newPointer -Origin $origin -ReceiptSha256 $ReceiptSha256
  $readReceipt = Get-CrgRetentionCommand -Module paired-governance -Name Read-CrgCompletedPairReceiptBytes
  $receipt = & $readReceipt -Bytes $bytes -PointerBytes $pointerBytes -PublicObjectFormat $ProjectContext.Domains.public.ObjectFormat -PrivateObjectFormat $ProjectContext.Domains.private.ObjectFormat
  $message = [Text.Encoding]::ASCII.GetBytes("crg-pair-retention v1`nreceipt-sha256 $ReceiptSha256`n")
  if ($receipt.ReceiptSha256 -cne $ReceiptSha256 -or $commit.Parents.Count -ne 1 -or $commit.Parents[0] -cne $receipt.Fields['private-result'] -or
      (Get-CrgRetentionDigest -Bytes $commit.MessageBytes) -cne (Get-CrgRetentionDigest -Bytes $message)) { throw 'private retention commit differs from its receipt identity or ancestry' }
  $bounds = Get-CrgRetentionLeafBounds -Receipt $receipt
  if ($entries.Count -ne $bounds.Count) { throw 'retention tree does not contain the exact receipt evidence leaves' }
  foreach ($name in $entries.Keys) { if ($name -cnotin @($bounds.Keys)) { throw 'retention tree contains undeclared evidence' } }
  return [pscustomobject]@{ Origin = $origin; Ref = $ref; CommitOid = $oid; TreeOid = $commit.TreeOid; Entries = $entries; Bounds = $bounds; Receipt = $receipt; ReceiptBytes = $bytes }
}

# A change whose branch moved during its review is retained as it landed. The
# descriptor and review unit its reviewers were given then follow the landed
# descriptor in the same leaf, because the installed gate host admits no other
# leaf and no other receipt field. The verdicts are checked against those two.
# Both units must name one change; only the branch positions and what the gate
# compiles from them may differ.
function Read-CrgRetentionDescriptorLeaf {
  param([byte[]]$Bytes, [object]$Receipt, [object]$ProjectContext)
  $utf8 = [Text.UTF8Encoding]::new($false, $true)
  $parts = [regex]::Split($utf8.GetString($Bytes), '(?<=\n)(?=crg-prepared-pair v1\n|crg-pair-receipt v1\n)')
  $leaf = [pscustomobject]@{ DescriptorBytes = $Bytes; ReviewedPins = @{} }
  if ($parts.Count -eq 1) { return $leaf }
  if ($parts.Count -ne 3) { throw 'retained descriptor carries an incomplete reviewed input' }
  $leaf.DescriptorBytes = $utf8.GetBytes($parts[0]); $descriptorBytes = $utf8.GetBytes($parts[1]); $unitBytes = $utf8.GetBytes($parts[2])
  $readDescriptor = Get-CrgRetentionCommand -Module paired-review-input -Name Read-CrgPreparedPairDescriptorBytes
  $descriptor = & $readDescriptor.Module { param($Bytes, $Digest) Read-CrgPreparedDescriptorFields -Bytes $Bytes -ExpectedSha256 $Digest } $descriptorBytes (Get-CrgRetentionDigest -Bytes $descriptorBytes)
  $readUnit = Get-CrgRetentionCommand -Module paired-governance -Name Read-CrgReviewUnitBytes
  $unit = & $readUnit -Bytes $unitBytes -PublicObjectFormat $ProjectContext.Domains.public.ObjectFormat -PrivateObjectFormat $ProjectContext.Domains.private.ObjectFormat
  if (-not [string]::Equals($descriptor.Fields['review-unit-sha256'], $unit.ReviewUnitSha256, [StringComparison]::Ordinal)) { throw 'retained reviewed descriptor and review unit differ' }
  $positions = [string[]]@('public-parent', 'private-parent', 'public-tree', 'private-tree', 'previous-pair',
    'governing-preparation-sha256', 'candidate-preparation-sha256', 'consistency-envelope-sha256')
  foreach ($name in $unit.Fields.Keys) {
    if (-not [System.Linq.Enumerable]::Contains($positions, [string]$name, [StringComparer]::Ordinal) -and
        -not [string]::Equals($unit.Fields[$name], $Receipt.Fields[$name], [StringComparison]::Ordinal)) { throw "the landed change differs from the reviewed one at '$name'" }
  }
  $leaf.ReviewedPins = @{ ReviewUnitBytes = $unitBytes; DescriptorSha256 = $descriptor.DescriptorSha256; DisplayDiffSha256 = $descriptor.Fields['display-diff-sha256'] }
  return $leaf
}

# Validates a retained record's stored evidence by canonical identity: the
# descriptor, the prepared buffers and each review attempt's artifacts match
# the digests the receipt records, and every successful attempt holds a
# passing verdict. Nothing is rerun and no retained release is loaded.
# Returns the model and effort of each successful Grok attempt, for the
# caller's own check.
function Read-CrgRetentionRecordEvidence {
  param([object]$Project, [object]$Record)
  $fields = $Record.Receipt.Fields
  $leaf = Read-CrgRetentionDescriptorLeaf -ProjectContext $Project -Receipt $record.Receipt -Bytes (
    Read-CrgRetentionObject -ProjectContext $Project -Domain private -Oid $record.Entries['prepared-pair.txt'] -Type blob -Maximum $record.Bounds['prepared-pair.txt'])
  $descriptorBytes = $leaf.DescriptorBytes
  $prepared = Get-CrgRetentionCommand -Module paired-review-input -Name Read-CrgPreparedPairDescriptorBytes
  $descriptor = & $prepared.Module {
    param($Bytes, $Digest, $Origin)
    Read-CrgPreparedDescriptorFields -Bytes $Bytes -ExpectedSha256 $Digest -Origin $Origin
  } $descriptorBytes (Get-CrgRetentionDigest -Bytes $descriptorBytes) $record.Origin
  if (-not [string]::Equals($descriptor.Fields['review-unit-sha256'], $fields['review-unit-sha256'], [StringComparison]::Ordinal) -or
      -not [string]::Equals($descriptor.Fields['public-object-format'], $Project.Domains.public.ObjectFormat, [StringComparison]::Ordinal) -or
      -not [string]::Equals($descriptor.Fields['private-object-format'], $Project.Domains.private.ObjectFormat, [StringComparison]::Ordinal)) { throw 'historical descriptor differs from the receipt unit or object formats' }
  $bindings = & $prepared.Module { Get-CrgPreparedBufferBindings }
  # Keep requests per leaf: identical Git objects can have separate bounds
  # and digest bindings.
  [object[]]$requests = foreach ($name in $bindings.Keys) {
    $binding = $bindings[$name] -split ':', 2
    $expectedDigest = if ($binding[0] -ceq 'unit') { $fields[$binding[1]] } else { $descriptor.Fields[$binding[1]] }
    [pscustomobject]@{ Name = $name; Oid = $record.Entries[$name]; Type = 'blob'; Maximum = $record.Bounds[$name]; ExpectedDigest = $expectedDigest
      SaveAs = if ($name -ceq 'review-unit.txt') { $name } }
  }
  # The receipt holds no digest of the two tree listings. The reader compares
  # each object's bytes with the object ID, which shows both as intact.
  foreach ($name in @('public.tree', 'private.tree')) {
    $requests += [pscustomobject]@{ Name = $name; Oid = $record.Entries[$name]; Type = 'blob'; Maximum = $record.Bounds[$name]; ExpectedDigest = $null; SaveAs = $null }
  }
  $buffers = @{}
  $verifyLeaf = $ExecutionContext.SessionState.Module.NewBoundScriptBlock({
    param($Buffers, $Request, $Bytes)
    if ($null -eq $Request.ExpectedDigest) { return }
    $digest = Get-CrgRetentionDigest -Bytes $Bytes
    if (-not [string]::Equals($digest, $Request.ExpectedDigest, [StringComparison]::Ordinal)) { throw "historical evidence '$($Request.Name)' differs from its recorded digest" }
    if ($null -ne $Request.SaveAs) { $Buffers[$Request.SaveAs] = $Bytes }
  })
  $reader = Get-CrgRetentionCommand -Module central-context -Name Read-CrgCentralObjectBatch
  $readLeaves = $reader.Module.NewBoundScriptBlock({
    param($Project, $Requests, $VerifyLeaf, $Buffers)
    $prefix = Get-CrgContextObjectArguments -ProjectContext $Project -Domain private -Oid $Requests[0].Oid
    Read-CrgCentralGitObjectBatch -GitExe $Project.GitExe -Prefix $prefix -OidWidth $Requests[0].Oid.Length -Ordered $Requests `
      -NextRequest $VerifyLeaf -RequestContext $Buffers
  })
  $null = & $readLeaves $Project $requests $verifyLeaf $buffers
  $originCommands = Get-CrgRetentionOriginCommands -Origin $record.Origin
  $pins = @{ ReviewUnitBytes = $buffers['review-unit.txt']; DescriptorSha256 = $descriptor.DescriptorSha256
    DisplayDiffSha256 = $descriptor.Fields['display-diff-sha256']; PublicObjectFormat = $Project.Domains.public.ObjectFormat; PrivateObjectFormat = $Project.Domains.private.ObjectFormat }
  foreach ($name in $leaf.ReviewedPins.Keys) { $pins[$name] = $leaf.ReviewedPins[$name] }
  $grokModels = New-Object 'System.Collections.Generic.List[string]'
  foreach ($attempt in $record.Receipt.ReviewAttempts) {
    $stem = 'leg-' + $attempt.Leg + '-attempt-' + $attempt.Attempt
    $artifacts = @{}
    [object[]]$requests = foreach ($binding in @(@('TranscriptSha256', '.transcript'), @('VerdictSha256', '.verdict'), @('ExhaustionSha256', '.exhaustion'))) {
      $digest = $attempt.($binding[0])
      if ([string]::Equals($digest, '-', [StringComparison]::Ordinal)) { continue }
      $name = $stem + $binding[1]
      [pscustomobject]@{ Name = $name; Oid = $record.Entries[$name]; Type = 'blob'; Maximum = $record.Bounds[$name]; ExpectedDigest = $digest
        SaveAs = if ($binding[1] -cne '.transcript') { $binding[1] } }
    }
    $null = & $readLeaves $Project $requests $verifyLeaf $artifacts
    if ($attempt.ObservedExit -eq 0) {
      $reader = Get-CrgRetentionCommand -Module paired-governance -Name $originCommands.SuccessfulArtifact
      $successful = & $reader -Bytes $artifacts['.verdict'] @pins -ExpectedBackend $attempt.ActualProvider -ScheduledPassCount $attempt.ScheduledPassCount
      if ([string]::Equals($attempt.ActualProvider, 'grok', [StringComparison]::Ordinal)) { $grokModels.Add([string]$successful.RequestedModel + '|' + [string]$successful.Effort) }
    } else {
      if ([string]::Equals($attempt.ActualProvider, 'codex', [StringComparison]::Ordinal) -and -not $artifacts.ContainsKey('.verdict')) { throw 'historical Codex exhaustion lacks forensic verdict evidence' }
      if ($artifacts.ContainsKey('.verdict')) {
        $reader = Get-CrgRetentionCommand -Module paired-governance -Name $originCommands.Artifact
        $null = & $reader -Bytes $artifacts['.verdict'] @pins -ExpectedBackend $attempt.ActualProvider
      }
      $reader = Get-CrgRetentionCommand -Module paired-governance -Name $originCommands.Exhaustion
      $null = & $reader -Bytes $artifacts['.exhaustion'] @pins -ExpectedBackend $attempt.ActualProvider -ScheduledPassCount $attempt.ScheduledPassCount
    }
  }
  return [pscustomobject]@{ GrokModels = $grokModels }
}

# Whether another attachment's review covers a private commit: a retained pair
# record in the same private database names the commit as its private result
# and the commit's tree as its private tree, and the record's stored evidence
# is intact with passing verdicts. A record with a successful Grok attempt
# gives no credit, since the governing enablement of that attempt is not
# checked here. Two more kinds of record give none. A record
# of the asking project gives none, so the record an interrupted attachment
# left behind cannot certify a correction of that attachment. A
# first-attachment record that itself reviewed from an adopted baseline gives
# none either, so credit rests on a record whose own review did not depend on
# credit. The earlier records behind the deciding record are not walked
# (operator decision 2026-12-10, ruled out as too costly for each
# attachment): the gate verified each record against its predecessor when
# writing it. The ref listing only selects candidates;
# Read-CrgRetentionRecord authenticates the record that decides. Callers
# hold the private namespace: no custody is opened here.
function Test-CrgReviewedPrivateCommit {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext, [Parameter(Mandatory = $true)][string]$CommitOid,
    [Parameter(Mandatory = $true)][string]$TreeOid, [Parameter(Mandatory = $true)][string]$ProjectId)
  $format = $ProjectContext.Domains.private.ObjectFormat
  Assert-CrgRetentionOid -Oid $CommitOid -ObjectFormat $format
  Assert-CrgRetentionOid -Oid $TreeOid -ObjectFormat $format
  if ($ProjectId -cnotmatch '\A[0-9a-f]{32}\z') { throw 'review credit requires the asking project identity' }
  $emptyTree = Get-CrgRetentionDigest -Bytes ([byte[]]@()) -ObjectFormat $format -Type tree
  $git = Invoke-CrgRetentionGit -ProjectContext $ProjectContext -Domain private -Maximum 16777216 -Arguments @(
    'for-each-ref', '--format=%(refname) %(parent)', '--', 'refs/crg-pairs/')
  foreach ($row in [Text.Encoding]::ASCII.GetString($git.Bytes).Split([char]10)) {
    if ($row.TrimEnd([char]13) -cnotmatch '\Arefs/crg-pairs/([0-9a-f]{64}) ([0-9a-f]+)\z') { continue }
    $receiptSha256 = [string]$Matches[1]
    if (-not [string]::Equals([string]$Matches[2], $CommitOid, [StringComparison]::Ordinal)) { continue }
    # A candidate record that cannot be read gives no credit: a record of
    # another repository can use another public object format, and a damaged
    # record shows nothing. No credit is the stricter outcome, the complete
    # candidate is reviewed, so that failure is not raised. A failure that
    # carries a Git child whose exit is unconfirmed is raised, because the
    # operation owner must receive that child (the same two markers as
    # Save-CrgRetentionUncertainPins).
    try {
      $record = Read-CrgRetentionRecord -ProjectContext $ProjectContext -ReceiptSha256 $receiptSha256
      $fields = $record.Receipt.Fields
      if (-not [string]::Equals($fields['private-result'], $CommitOid, [StringComparison]::Ordinal) -or
          -not [string]::Equals($fields['private-tree'], $TreeOid, [StringComparison]::Ordinal) -or
          [string]::Equals($fields['project-id'], $ProjectId, [StringComparison]::Ordinal) -or
          ([string]::Equals($record.Origin, 'first-attachment-v1', [StringComparison]::Ordinal) -and
            -not [string]::Equals($fields['private-baseline-tree'], $emptyTree, [StringComparison]::Ordinal))) { continue }
      $evidence = Read-CrgRetentionRecordEvidence -Project $ProjectContext -Record $record
      if ($evidence.GrokModels.Count -gt 0) { continue }
    } catch {
      $marked = $_.Exception
      while ($null -ne $marked -and -not $marked.Data.Contains('CrgPairRetentionUncertainReference') -and -not $marked.Data.Contains('CrgUncertainGitChild')) { $marked = $marked.InnerException }
      if ($null -ne $marked) { throw }
      continue
    }
    return $true
  }
  return $false
}

# The private review baseline a first-attachment record may name: the empty
# tree or the tree of the adopted parent. Whether the adopted parent earns
# that baseline is decided once, when the attachment captures its review
# input (Test-CrgReviewedPrivateCommit). The readers of the stored record do
# not repeat that lookup (operator decision 2026-12-10: once per attachment,
# not on each later read). Retention and the
# attachment correction anchor call this, so no record they accept names any
# other tree. $PrivateParent is the parsed parent commit, null for new
# private history.
function Assert-CrgFirstAttachmentBaseline {
  param([object]$ProjectContext, [System.Collections.IDictionary]$Fields, [object]$PrivateParent)
  $emptyTree = Get-CrgRetentionDigest -Bytes ([byte[]]@()) -ObjectFormat $ProjectContext.Domains.private.ObjectFormat -Type tree
  $baseline = $Fields['private-baseline-tree']
  if ([string]::Equals($baseline, $emptyTree, [StringComparison]::Ordinal)) { return }
  if ($null -eq $PrivateParent -or -not [string]::Equals($baseline, $PrivateParent.TreeOid, [StringComparison]::Ordinal)) {
    throw 'first-attachment record requires the empty tree or the tree of its adopted parent'
  }
}

function Get-CrgRetentionFiles {
  param([object]$Receipt, [byte[]]$ReceiptBytes, [byte[]]$DescriptorBytes,
    [System.Collections.IDictionary]$Buffers, [System.Collections.IDictionary]$TreeBytes, [object[]]$ReviewAttempts)
  $files = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
  $files.Add($script:RetentionReceiptLeaf, $ReceiptBytes); $files.Add('prepared-pair.txt', $DescriptorBytes)
  $files.Add('public.tree', $TreeBytes.public); $files.Add('private.tree', $TreeBytes.private)
  foreach ($name in $Buffers.Keys) {
    if ($name -isnot [string]) { throw 'retention buffer names must be exact strings' }
    $files.Add($name, $Buffers[$name])
  }
  for ($i = 0; $i -lt $Receipt.ReviewAttempts.Count; $i++) {
    $record = $Receipt.ReviewAttempts[$i]; $attempt = $ReviewAttempts[$i]
    $stem = 'leg-' + $record.Leg + '-attempt-' + $record.Attempt
    foreach ($binding in @(@('TranscriptBytes', 'TranscriptSha256', '.transcript'), @('VerdictBytes', 'VerdictSha256', '.verdict'), @('ExhaustionBytes', 'ExhaustionSha256', '.exhaustion'))) {
      $bytes = $attempt.($binding[0])
      if ($record.($binding[1]) -ceq '-') {
        if ($null -ne $bytes) { throw 'retention received bytes for a positively absent artifact' }
      } else { $files.Add($stem + $binding[2], $bytes) }
    }
  }
  $bounds = Get-CrgRetentionLeafBounds -Receipt $Receipt
  if ($files.Count -ne $bounds.Count) { throw 'retention payload differs from the exact fixed leaf set' }
  foreach ($name in $files.Keys) {
    if (-not [System.Linq.Enumerable]::Contains([string[]]@($bounds.Keys), [string]$name, [StringComparer]::Ordinal) -or $files[$name] -isnot [byte[]] -or $files[$name].Length -gt $bounds[$name]) { throw 'retention leaf exceeds its fixed byte boundary' }
  }
  return ,$files
}

function Assert-CrgRetentionAttachment {
  param([object]$ProjectContext, [System.Collections.IDictionary]$Fields, [string]$Origin, [byte[]]$AttachmentBytes)
  if ([string]::Equals($Origin, 'paired-v1', [StringComparison]::Ordinal) -and $null -ne $AttachmentBytes) { throw 'ordinary retention requires the actual attachment, not a proposed association' }
  $runtime = $ProjectContext.Runtime
  $attachment = & $runtime.ReadFile -Path (Join-Path $ProjectContext.Domains.public.GitDir 'crg-attachment') -Maximum 16384 -AllowAbsent:([string]::Equals($Origin, 'first-attachment-v1', [StringComparison]::Ordinal))
  if ($null -eq $attachment -or $attachment.Present -isnot [bool]) { throw 'retention attachment presence is unconfirmed' }
  if ($attachment.Present) {
    if ($attachment.Bytes -isnot [byte[]] -or ($null -ne $AttachmentBytes -and
        (Get-CrgRetentionDigest -Bytes $AttachmentBytes) -cne (Get-CrgRetentionDigest -Bytes $attachment.Bytes))) { throw 'proposed attachment conflicts with the actual association' }
    $AttachmentBytes = $attachment.Bytes
  }
  if ($null -eq $AttachmentBytes -or (Get-CrgRetentionDigest -Bytes $AttachmentBytes) -cne $Fields['attachment-sha256']) { throw 'retained receipt attachment bytes differ or are absent' }
  $parseAttachment = Get-CrgRetentionCommand -Module private-governance -Name Read-CrgAttachmentBytes
  $parsed = & $parseAttachment -Bytes $AttachmentBytes
  if (-not [string]::Equals($parsed.ProjectId, $ProjectContext.Status.ProjectId, [StringComparison]::Ordinal) -or -not [string]::Equals($parsed.RuntimeStore, $runtime.Store, [StringComparison]::Ordinal) -or
      -not [string]::Equals($parsed.PrivateGitDir, $ProjectContext.Domains.private.GitDir, [StringComparison]::Ordinal) -or -not [string]::Equals($parsed.PublicRef, $ProjectContext.Domains.public.Ref, [StringComparison]::Ordinal) -or
      -not [string]::Equals($parsed.PrivateRef, $ProjectContext.Domains.private.Ref, [StringComparison]::Ordinal)) { throw 'retention attachment differs from the exact captured association or runtime store' }
}

function Read-CrgRetentionDomainResult {
  param([object]$ProjectContext, [string]$Domain, [System.Collections.IDictionary]$Fields, [string]$Origin, [switch]$VerifyPrivateMessage)
  if ($VerifyPrivateMessage -and -not [string]::Equals($Domain, 'private', [StringComparison]::Ordinal)) { throw 'private message verification requires the private domain' }
  $parentOid = $Fields[$Domain + '-parent']; $resultOid = $Fields[$Domain + '-result']
  $absent = [string]::Equals($parentOid, 'absent', [StringComparison]::Ordinal)
  $requests = @([pscustomobject]@{ Oid = $resultOid; Type = 'commit'; Maximum = $script:RetentionCommitMaximum })
  if ($absent) {
    if (-not [string]::Equals($Origin, 'first-attachment-v1', [StringComparison]::Ordinal) -or -not [string]::Equals($Domain, 'private', [StringComparison]::Ordinal)) { throw 'only initial private ancestry admits absent parent' }
  } elseif ($parentOid -cne $resultOid) {
    $requests += [pscustomobject]@{ Oid = $parentOid; Type = 'commit'; Maximum = $script:RetentionCommitMaximum }
  }
  if ($VerifyPrivateMessage) {
    $messageOid = $Fields['message-private-blob']
    $requests += [pscustomobject]@{ Oid = $messageOid; Type = 'blob'; Maximum = 1048576 }
  }
  # ls-tree accepts tree-ish objects. Authenticate the receipt's literal root
  # here before listing the tree named by the verified result commit.
  $requests += [pscustomobject]@{ Oid = $Fields[$Domain + '-tree']; Type = 'tree'; Maximum = [int]16777216 }
  $objects = Read-CrgRetentionObjects -ProjectContext $ProjectContext -Domain $Domain -Requests $requests -DiscardTreeBytes
  $format = $ProjectContext.Domains[$Domain].ObjectFormat
  $result = Read-CrgRetentionCommitBytes -Bytes $objects[$resultOid] -ObjectFormat $format
  $parent = $null
  if ($absent) {
    if ($result.Parents.Count -ne 0 -or (Get-CrgRetentionDigest -Bytes $result.MessageBytes) -cne $Fields['message-sha256']) { throw 'new private result must be an actual root commit with the exact agreed message' }
  } elseif ($parentOid -cne $resultOid) {
    $parent = Read-CrgRetentionCommitBytes -Bytes $objects[$parentOid] -ObjectFormat $format
    if ($result.Parents.Count -ne 1 -or $result.Parents[0] -cne $parentOid -or
        (Get-CrgRetentionDigest -Bytes $result.MessageBytes) -cne $Fields['message-sha256']) { throw 'changed result differs from the sole parent or exact agreed message' }
    if ($result.TreeOid -ceq $parent.TreeOid) { throw 'an unchanged domain cannot introduce an empty companion commit' }
  } else {
    $parent = $result
  }
  if ($result.TreeOid -cne $Fields[$Domain + '-tree']) { throw 'retained result tree differs from the reviewed candidate' }
  if ($VerifyPrivateMessage -and ($objects[$messageOid] -isnot [byte[]] -or
      (Get-CrgRetentionDigest -Bytes $objects[$messageOid]) -cne $Fields['message-sha256'])) { throw 'retained private message differs from the receipt digest' }
  return [pscustomobject]@{ Parent = $parent; Result = $result }
}

function Get-CrgRetentionPayload {
  param([object]$ProjectContext, [byte[]]$ReceiptBytes, [byte[]]$DescriptorBytes,
    [System.Collections.IDictionary]$Buffers, [System.Collections.IDictionary]$TreeBytes, [object[]]$ReviewAttempts,
    [ValidatePattern('\A(?:paired-v1|first-attachment-v1)\z', Options = 'None')][string]$Origin = 'paired-v1', [byte[]]$AttachmentBytes)
  $formats = @{ PublicObjectFormat = $ProjectContext.Domains.public.ObjectFormat; PrivateObjectFormat = $ProjectContext.Domains.private.ObjectFormat }
  $originCommands = Get-CrgRetentionOriginCommands -Origin $Origin
  $readReceipt = Get-CrgRetentionCommand -Module paired-governance -Name $originCommands.Receipt
  $receipt = & $readReceipt -Bytes $ReceiptBytes @formats
  $fields = $receipt.Fields; $runtime = $ProjectContext.Runtime
  $templateName = 'scripts/codex/review-prompt-template.md'
  if (-not [string]::Equals($runtime.Id, $fields['runtime-manifest-sha256'], [StringComparison]::Ordinal) -or $runtime.Payloads[$templateName].Bytes -isnot [byte[]]) { throw 'retention requires the exact recorded retained runtime and template' }
  # The receipt reader also accepts the Grok third attempt that a preceding
  # receipt of an earlier runtime can hold. Retention runs only under the recording runtime, which
  # schedules no Grok and at most two attempts per leg.
  if (@($receipt.ReviewAttempts | Where-Object { [string]::Equals($_.ActualProvider, 'grok', [StringComparison]::Ordinal) -or $_.Attempt -gt 2 }).Count -gt 0) { throw 'retained pair names a Grok or third attempt, which the recording runtime cannot schedule' }
  $expected = @{ 'public-git-dir' = $ProjectContext.Domains.public.GitDir
    'public-common-dir' = $ProjectContext.Domains.public.CommonDir; 'private-git-dir' = $ProjectContext.Domains.private.GitDir
    'public-ref' = $ProjectContext.Domains.public.Ref; 'private-ref' = $ProjectContext.Domains.private.Ref; 'project-id' = $ProjectContext.Status.ProjectId }
  # Folder binding: see Open-CrgPairedProjectOperation.
  if (-not [string]::Equals($ProjectContext.FolderBinding, 'git-back-link', [StringComparison]::Ordinal)) { $expected['public-worktree'] = $ProjectContext.Root }
  foreach ($name in $expected.Keys) { if (-not [string]::Equals($fields[$name], $expected[$name], [StringComparison]::Ordinal)) { throw "retained receipt association differs at '$name' (recorded '$($fields[$name])', current '$($expected[$name])')" } }
  Assert-CrgRetentionAttachment -ProjectContext $ProjectContext -Fields $fields -Origin $Origin -AttachmentBytes $AttachmentBytes
  if ($null -eq $Buffers -or $null -eq $TreeBytes -or $TreeBytes.Count -ne 2 -or
      $TreeBytes['public'] -isnot [byte[]] -or $TreeBytes['private'] -isnot [byte[]] -or
      $null -eq $ReviewAttempts -or $ReviewAttempts.Count -ne $receipt.ReviewAttempts.Count) { throw 'retention payload has incomplete input or attempt buffers' }
  $files = Get-CrgRetentionFiles -Receipt $receipt -ReceiptBytes $ReceiptBytes -DescriptorBytes $DescriptorBytes -Buffers $Buffers -TreeBytes $TreeBytes -ReviewAttempts $ReviewAttempts
  $leaf = Read-CrgRetentionDescriptorLeaf -ProjectContext $ProjectContext -Receipt $receipt -Bytes $DescriptorBytes
  $DescriptorBytes = $leaf.DescriptorBytes
  $results = [ordered]@{}; $contextBlobs = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
  $contextModule = (Get-CrgRetentionCommand -Module central-context -Name Read-CrgCentralPreparationSource).Module
  $readListing = $contextModule.NewBoundScriptBlock({
    param($ProjectContext, $Domain, $TreeOid)
    return ,(Read-CrgCentralTreeListingBytes -ProjectContext $ProjectContext -Domain $Domain -TreeOid $TreeOid -AuthenticatedRoot)
  })
  $readTree = Get-CrgRetentionCommand -Module paired-tree -Name Read-CrgGitTreeBytes
  $resultCaptures = @{}
  $resultBlobs = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
  [long]$contextTotal = 0
  foreach ($domain in @('public', 'private')) {
    $commits = Read-CrgRetentionDomainResult -ProjectContext $ProjectContext -Domain $domain -Fields $fields -Origin $Origin -VerifyPrivateMessage:($domain -ceq 'private')
    $parent = $commits.Parent; $result = $commits.Result
    $treeOids = @($result.TreeOid)
    if ($null -ne $parent) { $treeOids += $parent.TreeOid }
    $listing = & $readListing $ProjectContext $domain $result.TreeOid
    if ((Get-CrgRetentionDigest -Bytes $listing) -cne (Get-CrgRetentionDigest -Bytes $TreeBytes[$domain])) { throw 'retention tree listing differs from the actual result tree' }
    $entries = & $readTree -Bytes $listing -ObjectFormat $ProjectContext.Domains[$domain].ObjectFormat
    $resultCaptures[$domain] = [pscustomobject]@{ Bytes = $listing; Entries = $entries }
    $regular = New-Object 'System.Collections.Generic.List[object]'
    $requests = New-Object 'System.Collections.Generic.List[object]'
    foreach ($treeOid in $treeOids) {
      $requests.Add([pscustomobject]@{ Oid = $treeOid; Type = 'tree'; Maximum = [int]16777216 })
    }
    foreach ($entry in $entries) {
      if ($entry.Mode -ceq '040000') {
        $requests.Add([pscustomobject]@{ Oid = $entry.Oid; Type = 'tree'; Maximum = [int]16777216 })
        continue
      }
      if ($entry.Mode -cnotin @('100644', '100755')) { throw 'retention requires the supported regular-file review context' }
      $regular.Add($entry)
    }
    foreach ($entry in $regular) {
      $requests.Add([pscustomobject]@{ Oid = $entry.Oid; Type = 'blob'; Maximum = [int]33554432 })
    }
    # The per-tree bounds imply the sum of those bounds, leaving the full
    # blob context free of a separate aggregate quota.
    $batch = Read-CrgRetentionObjects -ProjectContext $ProjectContext -Domain $domain -Requests $requests.ToArray() -DiscardTreeBytes
    if ($batch -isnot [System.Collections.IDictionary]) { throw 'retention requires a verified result blob batch for each domain' }
    $resultBlobs.Add($domain, $batch)
    foreach ($entry in $regular) {
      $blob = $batch[$entry.Oid]
      if ($blob -isnot [byte[]]) { throw 'retention batch omitted a regular context blob' }
      $contextTotal += $blob.Length
      if ($contextBlobs.ContainsKey($entry.Path)) { throw 'retained context overlaps domains' }
      $contextBlobs.Add($entry.Path, $blob)
    }
    $results.Add($domain, [pscustomobject]@{ Parent = $parent; Result = $result })
  }
  $initial = [string]::Equals($Origin, 'first-attachment-v1', [StringComparison]::Ordinal)
  if ($initial) { $newPreparation = Get-CrgRetentionCommand -Module project-preparation -Name New-CrgProjectPreparationBytes }
  $sources = [ordered]@{}
  foreach ($kind in @('governing', 'candidate')) {
    if ($initial -and [string]::Equals($kind, 'governing', [StringComparison]::Ordinal)) {
      $newBootstrap = Get-CrgRetentionCommand -Module project-preparation -Name New-CrgBootstrapProjectPreparationBytes
      $readBootstrap = Get-CrgRetentionCommand -Module project-preparation -Name Read-CrgBootstrapProjectPreparationBytes
      $compiled = & $newBootstrap -RuntimeSha256 $runtime.Id -TemplateBytes $runtime.Payloads[$templateName].Bytes
      $source = & $readBootstrap -Bytes $compiled -ExpectedRuntimeSha256 $runtime.Id -TemplateBytes $runtime.Payloads[$templateName].Bytes
    } else {
      $source = & $contextModule {
        param($ProjectContext, $Results, $Captures, $PrivateBlobs, [bool]$UseParents, [scriptblock]$ReadListing, $ReadTree)
        $oids = @{}; $trees = @{}; $entries = @{}
        foreach ($domain in @('public', 'private')) {
          $resultOid = $Results[$domain].Result.TreeOid
          $treeOid = if ($UseParents) { $Results[$domain].Parent.TreeOid } else { $resultOid }
          $capture = $Captures[$domain]
          # Reuse stays inside this validation pass and follows the actual domain tree.
          if (-not [string]::Equals($treeOid, $resultOid, [StringComparison]::Ordinal)) {
            # The completed result batch also authenticated this literal parent root.
            $listing = & $ReadListing $ProjectContext $domain $treeOid
            $capture = [pscustomobject]@{ Bytes = $listing; Entries = (& $ReadTree -Bytes $listing -ObjectFormat $ProjectContext.Domains[$domain].ObjectFormat) }
            if ([string]::Equals($domain, 'private', [StringComparison]::Ordinal)) { $PrivateBlobs = $null }
          }
          $oids[$domain] = $treeOid; $trees[$domain] = $capture.Bytes; $entries[$domain] = $capture.Entries
        }
        New-CrgCentralPreparationSource -ProjectContext $ProjectContext -PublicTreeOid $oids.public -PrivateTreeOid $oids.private -Trees $trees -Entries $entries -VerifiedPrivateBlobs $PrivateBlobs
      } $ProjectContext $results $resultCaptures $resultBlobs['private'] ($kind -ceq 'governing') $readListing $readTree
      if ($initial) {
        $compiled = & $newPreparation -Kind $kind -RuntimeSha256 $runtime.Id -ConfigBytes $source.ConfigBytes -ValuesBytes $source.ValuesBytes -ModePresent $source.ModePresent -ModeBytes $source.ModeBytes -TemplateBytes $runtime.Payloads[$templateName].Bytes
      }
    }
    if ($initial -and (Get-CrgRetentionDigest -Bytes $compiled) -cne $fields[$kind + '-preparation-sha256']) { throw 'retained preparation differs from exact recorded-domain source compilation' }
    $sources.Add($kind, $source)
  }
  if ([string]::Equals($Origin, 'first-attachment-v1', [StringComparison]::Ordinal)) {
    $emptyTree = Get-CrgRetentionDigest -Bytes ([byte[]]@()) -ObjectFormat $formats.PrivateObjectFormat -Type tree
    Assert-CrgFirstAttachmentBaseline -ProjectContext $ProjectContext -Fields $fields -PrivateParent $results.private.Parent
    $privateBaseline = $fields['private-baseline-tree']
    if ([string]::Equals($privateBaseline, $emptyTree, [StringComparison]::Ordinal)) {
      $null = Read-CrgRetentionObject -ProjectContext $ProjectContext -Domain private -Oid $emptyTree -Type tree -Maximum 0
    }
    $readDiff = Get-CrgRetentionCommand -Module paired-diff -Name Get-CrgPairedGitDiffEvidence
    foreach ($domain in @('public', 'private')) {
      $baseline = if ($domain -ceq 'private') { $privateBaseline } else { $results.public.Parent.TreeOid }
      $diff = & $readDiff -ProjectContext $ProjectContext -Domain $domain -ParentTree $baseline -CandidateTree $results[$domain].Result.TreeOid -TempParent $ProjectContext.Domains.private.GitDir
      if ($null -eq $diff -or -not $diff.Ok) {
        # The recapture's own failure stays the inner exception, so an
        # unconfirmed Git child it reports still reaches
        # Save-CrgRetentionUncertainPins.
        $inner = if ($null -ne $diff -and $diff.Failure -is [Exception]) { $diff.Failure } else { $null }
        throw [InvalidOperationException]::new("initial retained diff recapture failed: $($diff.Reason)", $inner)
      }
      foreach ($binding in @(@('PatchBytes', '.patch'), @('StatBytes', '.stat'), @('NameStatusBytes', '.name-status'))) {
        if ($diff.($binding[0]) -isnot [byte[]] -or
            (Get-CrgRetentionDigest -Bytes $diff.($binding[0])) -cne (Get-CrgRetentionDigest -Bytes $Buffers[$domain + $binding[1]])) { throw 'initial retained evidence differs from the exact raw baseline-to-candidate diff' }
      }
    }
  }
  $readBundle = Get-CrgRetentionCommand -Module paired-review-input -Name $originCommands.Bundle
  $descriptorSha = Get-CrgRetentionDigest -Bytes $DescriptorBytes
  $bundleArguments = @{ DescriptorBytes = $DescriptorBytes; ExpectedDescriptorSha256 = $descriptorSha; Buffers = $Buffers
    GoverningConfigBytes = $sources.governing.ConfigBytes; CandidateConfigBytes = $sources.candidate.ConfigBytes
    PublicTreeBytes = $TreeBytes.public; PrivateTreeBytes = $TreeBytes.private; RuntimeTemplateBytes = $runtime.Payloads[$templateName].Bytes
    ContextBlobBuffers = $contextBlobs; Origin = $Origin; VerifiedResultBlobs = $resultBlobs }
  $metadata = & $readBundle.Module { param($BundleArguments) Read-CrgPreparedBundleCore @BundleArguments } $bundleArguments
  if ($metadata.ReviewUnit.ReviewUnitSha256 -cne $fields['review-unit-sha256'] -or
      -not [string]::Equals($metadata.Descriptor.Fields['public-object-format'], $formats.PublicObjectFormat, [StringComparison]::Ordinal) -or
      -not [string]::Equals($metadata.Descriptor.Fields['private-object-format'], $formats.PrivateObjectFormat, [StringComparison]::Ordinal)) { throw 'retention bundle differs from the receipt unit or domain formats' }
  if (-not $initial) {
    # The bundle reader already verified canonical recompilation. Bind those inputs to the
    # actual parent and result trees before the writer can create any retention objects.
    foreach ($kind in @('governing', 'candidate')) {
      $source = $sources[$kind]; $preparation = $metadata.Preparations[$kind]
      if (-not [string]::Equals($preparation.Kind, $kind, [StringComparison]::Ordinal) -or
          -not [string]::Equals($preparation.RuntimeSha256, $runtime.Id, [StringComparison]::Ordinal) -or
          -not [string]::Equals($metadata.BufferDigests[$kind + '.preparation'], $fields[$kind + '-preparation-sha256'], [StringComparison]::Ordinal) -or
          $source.ModePresent -isnot [bool] -or $preparation.ModePresent -isnot [bool] -or $source.ModePresent -ne $preparation.ModePresent) {
        throw "retained $kind preparation differs from the recorded identity or mode presence"
      }
      foreach ($name in @('ConfigBytes', 'ValuesBytes', 'ModeBytes')) {
        if ($source.$name -isnot [byte[]] -or $preparation.$name -isnot [byte[]] -or
            -not [Linq.Enumerable]::SequenceEqual([byte[]]$source.$name, [byte[]]$preparation.$name)) {
          throw "retained $kind preparation differs from the recorded domain source at '$name'"
        }
      }
    }
  }
  if ([string]::Equals($Origin, 'first-attachment-v1', [StringComparison]::Ordinal) -and $metadata.ReviewUnit.RequiresReview -ne $true) { throw 'initial retention cannot omit mandatory review for unchanged adoption' }
  $pins = @{ ReviewUnitBytes = $Buffers['review-unit.txt']; DescriptorSha256 = $descriptorSha
    DisplayDiffSha256 = $metadata.Descriptor.Fields['display-diff-sha256']; PublicObjectFormat = $formats.PublicObjectFormat; PrivateObjectFormat = $formats.PrivateObjectFormat }
  foreach ($name in $leaf.ReviewedPins.Keys) { $pins[$name] = $leaf.ReviewedPins[$name] }
  foreach ($name in @($originCommands.SuccessfulArtifact, $originCommands.Artifact, $originCommands.Exhaustion)) { $null = Get-CrgRetentionCommand -Module paired-governance -Name $name }
  for ($i = 0; $i -lt $receipt.ReviewAttempts.Count; $i++) {
    $record = $receipt.ReviewAttempts[$i]; $attempt = $ReviewAttempts[$i]
    $stem = 'leg-' + $record.Leg + '-attempt-' + $record.Attempt
    foreach ($binding in @(@('TranscriptBytes', 'TranscriptSha256', '.transcript'), @('VerdictBytes', 'VerdictSha256', '.verdict'), @('ExhaustionBytes', 'ExhaustionSha256', '.exhaustion'))) {
      $bytes = $attempt.($binding[0]); $digest = $record.($binding[1])
      if ($digest -ceq '-') { if ($null -ne $bytes) { throw 'retention received bytes for a positively absent artifact' }; continue }
      if ($bytes -isnot [byte[]] -or (Get-CrgRetentionDigest -Bytes $bytes) -cne $digest) { throw 'retained attempt bytes differ from the receipt' }
    }
    if ($record.ObservedExit -eq 0) {
      $readArtifact = Get-CrgRetentionCommand -Module paired-governance -Name $originCommands.SuccessfulArtifact
      $null = & $readArtifact -Bytes $attempt.VerdictBytes @pins -ExpectedBackend $record.ActualProvider -ScheduledPassCount $record.ScheduledPassCount
    } else {
      if ($record.ActualProvider -ceq 'codex' -and $null -eq $attempt.VerdictBytes) { throw 'retained Codex exhaustion requires its forensic verdict' }
      if ($null -ne $attempt.VerdictBytes) {
        $readArtifact = Get-CrgRetentionCommand -Module paired-governance -Name $originCommands.Artifact
        $null = & $readArtifact -Bytes $attempt.VerdictBytes @pins -ExpectedBackend $record.ActualProvider
      }
      $readExhaustion = Get-CrgRetentionCommand -Module paired-governance -Name $originCommands.Exhaustion
      $null = & $readExhaustion -Bytes $attempt.ExhaustionBytes @pins -ExpectedBackend $record.ActualProvider -ScheduledPassCount $record.ScheduledPassCount
    }
  }
  if ([string]::Equals($Origin, 'paired-v1', [StringComparison]::Ordinal)) {
    $previous = Read-CrgRetentionRecord -ProjectContext $ProjectContext -ReceiptSha256 $fields['previous-pair']
    $names = @('project-id', 'attachment-sha256', 'public-ref', 'private-ref', 'public-git-dir', 'public-common-dir', 'private-git-dir')
    # Folder binding: see Open-CrgPairedProjectOperation.
    if (-not [string]::Equals($ProjectContext.FolderBinding, 'git-back-link', [StringComparison]::Ordinal)) { $names += 'public-worktree' }
    foreach ($name in $names) {
      if (-not [string]::Equals($previous.Receipt.Fields[$name], $fields[$name], [StringComparison]::Ordinal)) { throw 'preceding retention belongs to a different association' }
    }
    # The public parent is the branch tip the pair was based on and is compared
    # with the predecessor only where it is the predecessor's public result
    # (operator decision 2026-11-23); a parent with a different commit identity
    # has no predecessor link to match. Only the gate writes the private
    # database, so the private link stays exact. A changed public result keeps
    # such a parent reachable through its own retained result ref; an unchanged
    # one is retained under its own result ref.
    $publicLinked = [string]::Equals($previous.Receipt.Fields['public-result'], $fields['public-parent'], [StringComparison]::Ordinal)
    foreach ($domain in @('public', 'private')) {
      if ([string]::Equals($domain, 'public', [StringComparison]::Ordinal) -and -not $publicLinked) { continue }
      if ($previous.Receipt.Fields[$domain + '-result'] -cne $fields[$domain + '-parent'] -or
          $previous.Receipt.Fields[$domain + '-tree'] -cne $results[$domain].Parent.TreeOid) { throw 'preceding retained results differ from the recorded ordinary parents or trees' }
    }
    # The predecessor's own result ref is required whatever the public parent:
    # the ref keeps that commit reachable after a public reset or rewrite.
    if ((Get-CrgRetentionRef -ProjectContext $ProjectContext -Domain public -Ref ('refs/crg-results/' + $previous.Receipt.Fields['public-result'])) -cne $previous.Receipt.Fields['public-result']) { throw 'preceding public result retention is absent or conflicting' }
  }
  return [pscustomobject]@{ Receipt = $receipt; Files = $files; DescriptorBytes = $DescriptorBytes; Metadata = $metadata; ContextBlobBuffers = $contextBlobs; Sources = $sources; ContextBytes = $contextTotal }
}

function Read-CrgRetentionCore {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][string]$ReceiptSha256,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:paired-v1|first-attachment-v1)\z', Options = 'None')][string]$Origin,
    [byte[]]$AttachmentBytes, [System.Collections.Generic.Dictionary[string,object]]$ExpectedFiles,
    [object]$CreatePublicRefLock)
  if ($null -ne $CreatePublicRefLock -and $null -eq $ExpectedFiles) { throw 'public retention creation requires exact requested evidence' }
  $custody = Open-CrgRetentionContext -ProjectContext $ProjectContext -Origin $Origin
  $preserveCustody = $false
  try {
    $record = Read-CrgRetentionRecord -ProjectContext $ProjectContext -ReceiptSha256 $ReceiptSha256 -ExpectedOrigin $Origin
    if ($null -ne $ExpectedFiles -and $record.Entries.Count -ne $ExpectedFiles.Count) { throw 'private retention differs from the requested evidence leaf set' }
    $files = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    $requests = @(foreach ($name in $record.Entries.Keys) {
      [pscustomobject]@{ Oid = $record.Entries[$name]; Type = 'blob'; Maximum = [int]$record.Bounds[$name] }
    })
    $batch = Read-CrgRetentionObjects -ProjectContext $ProjectContext -Domain private -Requests $requests
    foreach ($name in $record.Entries.Keys) {
      $bytes = $batch[$record.Entries[$name]]
      if ($bytes -isnot [byte[]]) { throw 'retention evidence batch omitted a declared leaf' }
      if ($null -ne $ExpectedFiles) {
        $requested = $ExpectedFiles[$name]
        if ($requested -isnot [byte[]]) { throw 'requested evidence lacks a declared retention leaf' }
        # LINQ SequenceEqual on a retained transcript was slower than hashing both buffers
        # under Windows PowerShell (2026-12-05). Keep digest comparison for large leaves.
        if ((Get-CrgRetentionDigest -Bytes $bytes) -cne (Get-CrgRetentionDigest -Bytes $requested)) { throw 'private retention differs from the exact requested evidence' }
      }
      $files.Add($name, $bytes)
    }
    $buffers = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    foreach ($name in $files.Keys) {
      if ($name -cnotin @($script:RetentionReceiptLeaf, 'prepared-pair.txt', 'public.tree', 'private.tree') -and -not $name.StartsWith('leg-', [StringComparison]::Ordinal)) { $buffers.Add($name, $files[$name]) }
    }
    $attempts = foreach ($attempt in $record.Receipt.ReviewAttempts) {
      $stem = 'leg-' + $attempt.Leg + '-attempt-' + $attempt.Attempt
      [pscustomobject]@{ TranscriptBytes = $files[$stem + '.transcript']; VerdictBytes = $files[$stem + '.verdict']; ExhaustionBytes = $files[$stem + '.exhaustion'] }
    }
    $payload = Get-CrgRetentionPayload -ProjectContext $ProjectContext -ReceiptBytes $record.ReceiptBytes -DescriptorBytes $files['prepared-pair.txt'] -Buffers $buffers -TreeBytes @{ public = $files['public.tree']; private = $files['private.tree'] } -ReviewAttempts @($attempts) -Origin $Origin -AttachmentBytes $AttachmentBytes
    $publicRef = 'refs/crg-results/' + $record.Receipt.Fields['public-result']
    # A writer retry may complete a missing result ref only after the durable
    # private record satisfies the requested evidence and full payload checks.
    if ($null -ne $CreatePublicRefLock) {
      New-CrgRetentionRef -ProjectContext $ProjectContext -OperationLock $CreatePublicRefLock -Domain public -Ref $publicRef -Oid $record.Receipt.Fields['public-result']
    }
    if ((Get-CrgRetentionRef -ProjectContext $ProjectContext -Domain public -Ref $publicRef) -cne $record.Receipt.Fields['public-result'] -or
        (Get-CrgRetentionRef -ProjectContext $ProjectContext -Domain private -Ref $record.Ref) -cne $record.CommitOid) { throw 'pair retention references failed exact final reread' }
    $validation = if ([string]::Equals($Origin, 'paired-v1', [StringComparison]::Ordinal)) { 'retained-ordinary-pair-identity' } else { 'retained-first-attachment-identity' }
    $result = [pscustomobject]@{ Origin = $Origin; ReceiptSha256 = $ReceiptSha256; ReceiptBytes = $record.ReceiptBytes; Receipt = $record.Receipt
      PrivateRef = $record.Ref; PrivateCommitOid = $record.CommitOid; PrivateTreeOid = $record.TreeOid; PublicRef = $publicRef
      Files = $files; DescriptorBytes = $payload.DescriptorBytes; Metadata = $payload.Metadata; ContextBlobBuffers = $payload.ContextBlobBuffers
      ValidationState = $validation; ReadyForPublication = $false }
  } catch {
    $preserveCustody = Save-CrgRetentionUncertainPins -Failure $_.Exception -Pins $custody -ProjectContext $ProjectContext
    throw
  } finally {
    if (-not $preserveCustody) { foreach ($pin in $custody) { $pin.Handle.Dispose() } }
  }
  return $result
}

function Write-CrgRetentionBlobBatch {
  param([object]$ProjectContext, [System.Collections.IDictionary]$Files, [string[]]$Names, [int]$MaximumBytes)
  $scratch = @{
    DirectoryPins = [Collections.Generic.List[object]]::new()
    OwnedDirectories = [Collections.Generic.List[object]]::new()
    ControlFiles = [Collections.Generic.List[object]]::new()
  }
  $owner = Get-CrgRetentionCommand -Module paired-diff -Name New-CrgPairedIndexCopy
  $failure = $null; $preserveScratch = $false
  try {
    $digests = @($Names | ForEach-Object { Get-CrgRetentionDigest -Bytes $Files[$_] })
    $paths = & $owner.Module {
      param($Scratch, $ParentPath, $Files, $Names, $Digests)
      $parent = Enter-CrgAttributeNeutralDirectoryChain -Path $ParentPath -Pins $Scratch.DirectoryPins -DenyLeafRename
      $leaf = 'crg-retention-blobs-' + [guid]::NewGuid().ToString('N')
      $path = Join-Path $parent.Path $leaf
      $root = New-CrgAttributeNeutralOwnedDirectory -Custody $Scratch -Parent $parent -Leaf $leaf -Path $path -Label "owned retention blob directory '$path'"
      for ($i = 0; $i -lt $Names.Count; $i++) {
        $file = New-CrgOwnedBinaryFile -Custody $Scratch -Parent $root -Leaf ('blob-' + $i + '.bin') -Bytes $Files[$Names[$i]] -ExpectedSha256 $Digests[$i] -CachedFlush
        $file.Path.Replace('\', '/')
      }
      Assert-CrgAttributeNeutralContextStable -Context @{ Custody = $Scratch } -Boundary 'retention blob batch'
    } $scratch $ProjectContext.Domains.private.GitDir $Files $Names $digests
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $inputPaths = $utf8.GetBytes(($paths -join [char]10) + [char]10)
    $format = $ProjectContext.Domains.private.ObjectFormat
    $width = if ([string]::Equals($format, 'sha1', [StringComparison]::Ordinal)) { 40 } elseif ([string]::Equals($format, 'sha256', [StringComparison]::Ordinal)) { 64 } else { throw 'retention object format is invalid' }
    # A file above Git's effective threshold can use pack storage. The stdin
    # path always wrote loose objects, so cover every admitted batch input.
    $threshold = 'core.bigFileThreshold=' + $MaximumBytes.ToString([Globalization.CultureInfo]::InvariantCulture)
    $result = Invoke-CrgRetentionGit -ProjectContext $ProjectContext -Domain private -Maximum ($Names.Count * ($width + 2)) -InputBytes $inputPaths -CompletionSeconds ([Math]::Max(120, 10 * $Names.Count)) -Arguments @(
      '-c', $threshold, 'hash-object', '-w', '-t', 'blob', '--no-filters', '--stdin-paths')
    $text = $utf8.GetString($result.Bytes)
    $lines = [regex]::Matches($text, ('\G([0-9a-f]{' + $width + '})\r?\n'))
    if ($lines.Count -ne $Names.Count -or $lines[$lines.Count - 1].Index + $lines[$lines.Count - 1].Length -ne $text.Length) { throw 'private retention blob batch did not return one complete object ID per input' }
    foreach ($line in $lines) { $line.Groups[1].Value }
  } catch {
    $failure = $_.Exception
    for ($marked = $failure; $null -ne $marked; $marked = $marked.InnerException) {
      if (-not $marked.Data.Contains('CrgUncertainGitChild')) { continue }
      # A surviving Git worker can open a later input after the launcher exits.
      $marked.Data['CrgRetentionBlobScratch'] = $scratch
      $preserveScratch = $true
      break
    }
    throw
  } finally {
    if (-not $preserveScratch) {
      $cleanup = & $owner.Module { param($Scratch) Close-CrgAttributeNeutralContext -Custody $Scratch } $scratch
      if (-not $cleanup.Ok) {
        $reason = "retention blob scratch cleanup was not confirmed: $($cleanup.Reason)"
        if ($null -eq $failure) { throw $reason }
        throw [InvalidOperationException]::new("$($failure.Message). $reason", $failure)
      }
    }
  }
}

function Write-CrgRetentionCore {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][byte[]]$ReceiptBytes,
    [Parameter(Mandatory = $true)][object]$CapturedInput,
    [Parameter(Mandatory = $true)][object[]]$ReviewAttempts,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:paired-v1|first-attachment-v1)\z', Options = 'None')][string]$Origin,
    [byte[]]$AttachmentBytes, [Diagnostics.Stopwatch]$PhaseTimer, [object]$ReviewedInput)
  $writePhaseTiming = if ($null -ne $PhaseTimer) {
    $timingCommand = Get-CrgRetentionCommand -Module central-context -Name Write-CrgPhaseTiming
    $payloads = $ProjectContext.Runtime.Payloads
    if ($payloads -isnot [System.Collections.IDictionary] -or
        -not [string]::Equals($timingCommand.Module.Path, $payloads['scripts/central-context.psm1'].Path, [StringComparison]::Ordinal)) {
      throw 'retention timing requires the selected runtime central-context module'
    }
    $timingCommand
  }
  $custody = Open-CrgRetentionContext -ProjectContext $ProjectContext -Origin $Origin
  $preserveCustody = $false
  try {
    if ($null -eq $CapturedInput -or $null -eq $CapturedInput.Bundle -or $CapturedInput.Bundle.DescriptorBytes -isnot [byte[]] -or
        $CapturedInput.Bundle.Buffers -isnot [System.Collections.IDictionary] -or $CapturedInput.Indexes -isnot [System.Collections.IDictionary]) { throw 'retention requires the captured fixed bundle and domain listings' }
    $descriptorBytes = $CapturedInput.Bundle.DescriptorBytes
    if ($null -ne $ReviewedInput) { $descriptorBytes = [byte[]]($descriptorBytes + $ReviewedInput.Bundle.DescriptorBytes + $ReviewedInput.Bundle.Buffers['review-unit.txt']) }
    $payload = Get-CrgRetentionPayload -ProjectContext $ProjectContext -ReceiptBytes $ReceiptBytes -DescriptorBytes $descriptorBytes -Buffers $CapturedInput.Bundle.Buffers -TreeBytes @{ public = $CapturedInput.Indexes.public.TreeBytes; private = $CapturedInput.Indexes.private.TreeBytes } -ReviewAttempts $ReviewAttempts -Origin $Origin -AttachmentBytes $AttachmentBytes
    if ([string]::Equals($Origin, 'first-attachment-v1', [StringComparison]::Ordinal)) {
      foreach ($domain in @('public', 'private')) {
        $parent = $payload.Receipt.Fields[$domain + '-parent']
        if (-not [string]::Equals($parent, $ProjectContext.Domains[$domain].Parent, [StringComparison]::Ordinal)) { throw 'initial receipt parent differs from the actual captured ancestry' }
        $actual = Get-CrgRetentionRef -ProjectContext $ProjectContext -Domain $domain -Ref $ProjectContext.Domains[$domain].Ref
        if (([string]::Equals($parent, 'absent', [StringComparison]::Ordinal) -and $null -ne $actual) -or
            (-not [string]::Equals($parent, 'absent', [StringComparison]::Ordinal) -and -not [string]::Equals($actual, $parent, [StringComparison]::Ordinal))) { throw 'initial retention requires the exact actual branch parent or positively absent private branch' }
      }
    }
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.retention-validation' }
    $receipt = $payload.Receipt; $ref = 'refs/crg-pairs/' + $receipt.ReceiptSha256
    $existing = Get-CrgRetentionRef -ProjectContext $ProjectContext -Domain private -Ref $ref
    $publicRef = 'refs/crg-results/' + $receipt.Fields['public-result']
    $existingPublic = Get-CrgRetentionRef -ProjectContext $ProjectContext -Domain public -Ref $publicRef
    if ($null -ne $existingPublic -and $existingPublic -cne $receipt.Fields['public-result']) { throw 'public result retention ref conflicts with the exact result' }
    if ($null -eq $existing) {
      $lines = New-Object Text.StringBuilder
      [string[]]$names = @($payload.Files.Keys); [Array]::Sort($names, [StringComparer]::Ordinal)
      [long]$totalBytes = 0
      foreach ($name in $names) { $totalBytes += $payload.Files[$name].Length }
      # Keep large evidence on the streaming path so batching does not require
      # a second disk copy of large histories or provider transcripts.
      $batchLimit = 16MB
      $batchOids = if ($totalBytes -le $batchLimit) {
        @(Write-CrgRetentionBlobBatch -ProjectContext $ProjectContext -Files $payload.Files -Names $names -MaximumBytes $batchLimit)
      }
      for ($i = 0; $i -lt $names.Count; $i++) {
        $name = $names[$i]; $bytes = $payload.Files[$name]
        $oid = if ($null -ne $batchOids) { $batchOids[$i] }
          else { Get-CrgRetentionGitLine -ProjectContext $ProjectContext -Domain private -Arguments @('hash-object', '-w', '-t', 'blob', '--no-filters', '--stdin') -InputBytes $bytes }
        if (-not [string]::Equals($oid, (Get-CrgRetentionDigest -Bytes $bytes -ObjectFormat $ProjectContext.Domains.private.ObjectFormat -Type blob), [StringComparison]::Ordinal)) { throw 'private retention blob write differs from its exact bytes' }
        [void]$lines.Append('100644 blob ' + $oid + "`t" + $name + [char]0)
      }
      $tree = Get-CrgRetentionGitLine -ProjectContext $ProjectContext -Domain private -Arguments @('mktree', '-z') -InputBytes ([Text.Encoding]::ASCII.GetBytes($lines.ToString()))
      Assert-CrgRetentionOid -Oid $tree -ObjectFormat $ProjectContext.Domains.private.ObjectFormat
      $message = [Text.Encoding]::ASCII.GetBytes("crg-pair-retention v1`nreceipt-sha256 $($receipt.ReceiptSha256)`n")
      $commit = Get-CrgRetentionGitLine -ProjectContext $ProjectContext -Domain private -Arguments @('-c', 'commit.gpgsign=false', '-c', 'user.name=Cross Review Gate', '-c', 'user.email=crg-retention@localhost', 'commit-tree', $tree, '-p', $receipt.Fields['private-result'], '--no-gpg-sign', '-F', '-') -InputBytes $message
      Assert-CrgRetentionOid -Oid $commit -ObjectFormat $ProjectContext.Domains.private.ObjectFormat
      $created = Read-CrgRetentionCommit -ProjectContext $ProjectContext -Domain private -Oid $commit
      if ($created.TreeOid -cne $tree -or $created.Parents.Count -ne 1 -or $created.Parents[0] -cne $receipt.Fields['private-result'] -or
          (Get-CrgRetentionDigest -Bytes $created.MessageBytes) -cne (Get-CrgRetentionDigest -Bytes $message)) { throw 'created retention commit differs from its exact metadata inputs' }
      New-CrgRetentionRef -ProjectContext $ProjectContext -OperationLock $OperationLock -Domain private -Ref $ref -Oid $commit
    }
    if ($null -ne $writePhaseTiming) { & $writePhaseTiming -Timer $PhaseTimer -Phase 'commit.retention-storage' }
    $createPublicRefLock = if ($null -eq $existingPublic) { $OperationLock }
    $result = Read-CrgRetentionCore -ProjectContext $ProjectContext -ReceiptSha256 $receipt.ReceiptSha256 -Origin $Origin -AttachmentBytes $AttachmentBytes -ExpectedFiles $payload.Files -CreatePublicRefLock $createPublicRefLock
  } catch {
    $preserveCustody = Save-CrgRetentionUncertainPins -Failure $_.Exception -Pins $custody -ProjectContext $ProjectContext
    throw
  } finally {
    if (-not $preserveCustody) { foreach ($pin in $custody) { $pin.Handle.Dispose() } }
  }
  return $result
}

function Read-CrgPairRetention {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][string]$ReceiptSha256)
  return Read-CrgRetentionCore @PSBoundParameters -Origin 'paired-v1'
}

function Write-CrgPairRetention {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][byte[]]$ReceiptBytes,
    [Parameter(Mandatory = $true)][object]$CapturedInput,
    [Parameter(Mandatory = $true)][object[]]$ReviewAttempts,
    [Diagnostics.Stopwatch]$PhaseTimer, [object]$ReviewedInput)
  return Write-CrgRetentionCore @PSBoundParameters -Origin 'paired-v1'
}

function Read-CrgFirstAttachmentRetention {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][string]$ReceiptSha256,
    [AllowNull()][AllowEmptyCollection()][byte[]]$AttachmentBytes)
  return Read-CrgRetentionCore @PSBoundParameters -Origin 'first-attachment-v1'
}

function Write-CrgFirstAttachmentRetention {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][object]$OperationLock,
    [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][byte[]]$ReceiptBytes,
    [Parameter(Mandatory = $true)][object]$CapturedInput,
    [Parameter(Mandatory = $true)][object[]]$ReviewAttempts,
    [AllowNull()][AllowEmptyCollection()][byte[]]$AttachmentBytes)
  return Write-CrgRetentionCore @PSBoundParameters -Origin 'first-attachment-v1'
}

function Read-CrgCompletedPairRetention {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][object]$ProjectContext,
    [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][byte[]]$PointerBytes,
    [AllowNull()][AllowEmptyCollection()][byte[]]$AttachmentBytes)
  $readPointer = Get-CrgRetentionCommand -Module paired-governance -Name Read-CrgCompletedPairPointerBytes
  $pointer = & $readPointer -Bytes $PointerBytes
  if ([string]::Equals($pointer.Origin, 'paired-v1', [StringComparison]::Ordinal) -and $null -ne $AttachmentBytes) { throw 'ordinary completed retention cannot use proposed attachment bytes' }
  $result = Read-CrgRetentionCore -ProjectContext $ProjectContext -ReceiptSha256 $pointer.ReceiptSha256 -Origin $pointer.Origin -AttachmentBytes $AttachmentBytes
  $readReceipt = Get-CrgRetentionCommand -Module paired-governance -Name Read-CrgCompletedPairReceiptBytes
  $null = & $readReceipt -Bytes $result.ReceiptBytes -PointerBytes $PointerBytes -PublicObjectFormat $ProjectContext.Domains.public.ObjectFormat -PrivateObjectFormat $ProjectContext.Domains.private.ObjectFormat
  return $result
}

Export-ModuleMember -Function Write-CrgPairRetention, Read-CrgPairRetention, Write-CrgFirstAttachmentRetention, Read-CrgFirstAttachmentRetention, Read-CrgCompletedPairRetention, Test-CrgReviewedPrivateCommit
