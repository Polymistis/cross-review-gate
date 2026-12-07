# Tree listing syntax and namespace ownership only; no Git or filesystem access.

function Assert-CrgTreeNamespace {
  param([object[]]$Entries, [switch]$IncludePrefixes)
  # Preserve the existing Windows tree model. Only actual tree entries are
  # shareable containers: gitlinks and symlink blobs still occupy leaf names.
  $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
  # Component legality depends only on exact spelling. Prefix ownership still depends on the full path.
  $validatedComponents = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $prefixes = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase)
  foreach ($entry in $Entries) {
    $path = $entry.Path
    # Ordinal: -ceq/-cne/-cin and string overloads compare by culture and ignore characters such as U+00AD.
    if ([string]::IsNullOrEmpty($path) -or $path.StartsWith('/', [StringComparison]::Ordinal) -or $path.EndsWith('/', [StringComparison]::Ordinal) -or
        $path.Contains('//') -or $path.Contains('\')) { throw 'tree contains a non-canonical Windows path' }
    if (-not $seen.Add($path)) { throw "tree path '$path' is duplicated" }
    $components = @($path -split '/', 0)
    foreach ($component in $components) {
      if (-not $validatedComponents.Add($component)) { continue }
      if ([string]::IsNullOrEmpty($component) -or [string]::Equals($component, '.', [StringComparison]::Ordinal) -or [string]::Equals($component, '..', [StringComparison]::Ordinal) -or
          $component.Length -gt 255 -or $component -match '[\x00-\x1f<>:"\\|?*]' -or
          $component.EndsWith('.', [StringComparison]::Ordinal) -or $component.EndsWith(' ', [StringComparison]::Ordinal) -or
          $component -match '\A(CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|COM[1-9\u00b9\u00b2\u00b3]|LPT[1-9\u00b9\u00b2\u00b3])(\.|\z)') {
        throw "tree path '$path' has a component that Windows cannot represent injectively"
      }
    }
    $prefixLength = -1
    for ($i = 0; $i -lt $components.Count; $i++) {
      $prefixLength += $components[$i].Length + 1
      $prefix = $path.Substring(0, $prefixLength)
      $kind = if ($i -lt $components.Count - 1 -or $entry.Mode -ceq '040000') { 'D' } else { 'F' }
      $existing = $null
      if ($prefixes.TryGetValue($prefix, [ref]$existing)) {
        if (-not [string]::Equals($existing.Path, $prefix, [StringComparison]::Ordinal)) { throw "tree path '$path' has a Windows case-folding prefix collision" }
        if ($existing.Kind -cne $kind) { throw "tree path '$path' has a file/directory-prefix collision" }
      } else { $prefixes.Add($prefix, [pscustomobject]@{ Path = $prefix; Kind = $kind }) }
    }
  }
  if ($IncludePrefixes) { return ,$prefixes }
}

function Read-CrgGitTreeBytes {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][byte[]]$Bytes,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:sha1|sha256)\z', Options = 'None')][string]$ObjectFormat)
  if ($null -eq $Bytes) { throw 'tree listing must be an explicit byte buffer, not null' }
  if ($Bytes.Length -gt 0 -and $Bytes[$Bytes.Length - 1] -ne 0) { throw 'tree listing is missing its final NUL' }
  $width = if ([string]::Equals($ObjectFormat, 'sha1', [StringComparison]::Ordinal)) { 40 } elseif ([string]::Equals($ObjectFormat, 'sha256', [StringComparison]::Ordinal)) { 64 } else { throw 'tree object format must be canonical sha1 or sha256' }
  $headerPattern = [regex]::new('\A(?<mode>[0-9]{6}) (?<type>blob|tree|commit) (?<oid>[0-9a-f]{' + $width + '})\z')
  $ascii = [Text.Encoding]::GetEncoding(20127, [Text.EncoderFallback]::ExceptionFallback, [Text.DecoderFallback]::ExceptionFallback)
  $utf8 = New-Object Text.UTF8Encoding($false, $true)
  $entries = New-Object 'System.Collections.Generic.List[object]'
  $start = 0
  while ($start -lt $Bytes.Length) {
    $end = [Array]::IndexOf($Bytes, [byte]0, $start)
    if ($end -lt 0) { throw 'tree listing is missing its final NUL' }
    if ($end -eq $start) { throw 'tree listing contains an empty NUL record' }
    $tab = [Array]::IndexOf($Bytes, [byte]9, $start, $end - $start)
    $headerEnd = if ($tab -lt 0) { $end } else { $tab }
    try { $header = $ascii.GetString($Bytes, $start, $headerEnd - $start) }
    catch [Text.DecoderFallbackException] { throw 'tree listing header is not ASCII' }
    if ($tab -lt 0) { throw 'tree listing record has no header/path tab separator' }
    $matchedHeader = $headerPattern.Match($header)
    if (-not $matchedHeader.Success) { throw 'tree listing header has invalid mode, type, or object ID grammar' }
    $mode = $matchedHeader.Groups['mode'].Value; $type = $matchedHeader.Groups['type'].Value; $oid = $matchedHeader.Groups['oid'].Value
    if (-not (($mode -cin @('100644', '100755', '120000') -and $type -ceq 'blob') -or
        ($mode -ceq '160000' -and $type -ceq 'commit') -or ($mode -ceq '040000' -and $type -ceq 'tree'))) {
      throw 'tree listing has an unsupported mode/type pair'
    }
    try { $path = $utf8.GetString($Bytes, $tab + 1, $end - $tab - 1) } catch { throw 'tree listing path is not strict UTF-8' }
    $entries.Add([pscustomobject]@{ Path = $path; Mode = $mode; Type = $type; Oid = $oid })
    $start = $end + 1
  }
  $result = $entries.ToArray()
  Assert-CrgTreeNamespace -Entries $result
  return ,$result
}

function Read-CrgPairedTreeBytes {
  [CmdletBinding()]
  param([Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][byte[]]$PublicTreeBytes,
    [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][byte[]]$PrivateTreeBytes,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:sha1|sha256)\z', Options = 'None')][string]$PublicObjectFormat,
    [Parameter(Mandatory = $true)][ValidatePattern('\A(?:sha1|sha256)\z', Options = 'None')][string]$PrivateObjectFormat,
    [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][byte[]]$GoverningConfigBytes,
    [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][byte[]]$CandidateConfigBytes)
  $public = Read-CrgGitTreeBytes -Bytes $PublicTreeBytes -ObjectFormat $PublicObjectFormat
  $private = Read-CrgGitTreeBytes -Bytes $PrivateTreeBytes -ObjectFormat $PrivateObjectFormat
  $combined = New-Object 'System.Collections.Generic.List[object]'
  $byPath = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase)
  foreach ($entry in @($public) + @($private)) {
    $existing = $null
    if ($byPath.TryGetValue($entry.Path, [ref]$existing)) {
      if (-not [string]::Equals($existing.Path, $entry.Path, [StringComparison]::Ordinal)) { throw "paired tree path '$($entry.Path)' has a Windows case alias" }
      if ($existing.Mode -cne '040000' -or $entry.Mode -cne '040000') { throw "paired trees collide at occupied leaf '$($entry.Path)'" }
      # Sharing a container does not equate or replace separate database OIDs.
    } else { $byPath.Add($entry.Path, $entry); $combined.Add($entry) }
  }
  $prefixes = Assert-CrgTreeNamespace -Entries $combined.ToArray() -IncludePrefixes
  [string[]]$paths = @($combined | ForEach-Object { $_.Path })
  # The retained-runtime caller imports dependencies; never resolve a module
  # through ambient search paths or treat this data parser as runtime authority.
  $classifier = @(Get-Command -Name Get-CrgPathOwnership -Module private-governance -CommandType Function -ListImported -ErrorAction Stop)
  if ($classifier.Count -ne 1) { throw 'paired tree parsing requires one already imported private-governance classifier' }
  $ownership = & $classifier[0] -GoverningConfigBytes $GoverningConfigBytes -CandidateConfigBytes $CandidateConfigBytes -Paths $paths
  $configReader = @(Get-Command -Name Read-CrgProjectConfigBytes -Module private-governance -CommandType Function -ListImported -ErrorAction Stop)
  if ($configReader.Count -ne 1) { throw 'paired tree parsing requires one already imported private-governance configuration reader' }
  $candidate = & $configReader[0] -Bytes $CandidateConfigBytes
  $declaredFiles = @($candidate.PrivateFiles) + @('AGENTS.md', 'CLAUDE.md', 'CROSS-REVIEW-VALUES.md', 'PROJECT-MODE.md', 'PLAN.md', 'History.md') + @($candidate.Roles | ForEach-Object { $_.Path })
  if ($null -ne $candidate.ConsistencyDocument) { $declaredFiles += $candidate.ConsistencyDocument.Path }
  # Only the candidate declares candidate shapes. The preceding inventory still
  # reserves private ownership, without preventing an explicit shape transition.
  # Explicit directory entries use Windows case identity. Implicit directory
  # prefixes match the exact spelling of the file declaration.
  foreach ($path in $declaredFiles) {
    $prefix = $null
    if (($byPath.ContainsKey($path) -and $byPath[$path].Mode -ceq '040000') -or
        ($prefixes.TryGetValue($path, [ref]$prefix) -and $prefix.Kind -ceq 'D' -and
          [string]::Equals($prefix.Path, $path, [StringComparison]::Ordinal))) { throw "candidate file declaration '$path' conflicts with a tree directory" }
  }
  foreach ($path in @($candidate.PrivateDirectories) + $declaredFiles) {
    if ([System.Linq.Enumerable]::Contains([string[]]@($candidate.PrivateDirectories), [string]$path, [StringComparer]::Ordinal) -and $byPath.ContainsKey($path) -and -not [string]::Equals($byPath[$path].Mode, '040000', [StringComparison]::Ordinal)) { throw "candidate directory declaration '$path' conflicts with a tree leaf" }
    $parent = $path
    while ($parent.Contains('/')) {
      $parent = $parent.Substring(0, $parent.LastIndexOf([char]'/'))
      if ($byPath.ContainsKey($parent) -and $byPath[$parent].Mode -cne '040000') { throw "candidate declaration '$path' has an occupied file parent" }
    }
  }
  $owners = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)
  foreach ($item in $ownership) { $owners.Add($item.Path, $item.Ownership) }
  foreach ($domain in @([pscustomobject]@{ Name = 'public'; Entries = $public }, [pscustomobject]@{ Name = 'private'; Entries = $private })) {
    foreach ($entry in $domain.Entries) {
      if ($entry.Mode -cne '040000' -and $owners[$entry.Path] -cne $domain.Name) {
        throw "$($domain.Name) tree leaf '$($entry.Path)' disagrees with preceding/candidate private ownership"
      }
    }
  }
  return [pscustomobject]@{ PublicEntries = $public; PrivateEntries = $private; Ownership = $ownership }
}

Export-ModuleMember -Function Read-CrgGitTreeBytes, Read-CrgPairedTreeBytes
