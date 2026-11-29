# Runtime-owned PreToolUse guard for Gemini adversarial review.
# Fails closed on every tool outside the runtime-owned read-only MCP
# inspection allowlist; snapshot confinement and SHA-256 identity are enforced
# at handle-open time inside search-mcp.ps1.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

function Write-CrgHookDecision {
  param([string]$Decision, [string]$Reason)
  $obj = if ([string]::IsNullOrEmpty($Reason)) { @{ decision = $Decision } } else { @{ decision = $Decision; reason = $Reason } }
  [Console]::Out.Write((ConvertTo-Json -InputObject $obj -Compress))
  [Console]::Out.Flush()
}

function Read-CrgHookStrictJsonObject {
  param([string]$Text)
  # Strict RFC 8259 recursive-descent parser without ConvertFrom-Json:
  # validates complete JSON syntax, leading-zero numbers, non-object roots, and
  # duplicate or case-aliased object keys while preserving object members and
  # exact string values so the hook can inspect toolCall.name safely.
  if ([string]::IsNullOrEmpty($Text)) { throw 'empty JSON input' }
  $state = [pscustomobject]@{ Text = $Text; Len = $Text.Length; Pos = 0 }

  function Skip-Ws {
    param([object]$S)
    while ([int]$S.Pos -lt [int]$S.Len) {
      [int]$code = [int][char]$S.Text[$S.Pos]
      if ($code -eq 32 -or $code -eq 9 -or $code -eq 13 -or $code -eq 10) { $S.Pos++ } else { break }
    }
  }
  function Read-Str {
    param([object]$S)
    if ([int]$S.Pos -ge [int]$S.Len -or [int][char]$S.Text[$S.Pos] -ne 34) { throw 'expected JSON string' }
    $S.Pos++
    $sb = [Text.StringBuilder]::new()
    while ([int]$S.Pos -lt [int]$S.Len) {
      [char]$c = [char]$S.Text[$S.Pos++]
      [int]$code = [int]$c
      if ($code -eq 34) { return $sb.ToString() }
      if ($code -lt 32) { throw 'unescaped control character in JSON string' }
      if ($code -eq 92) {
        if ([int]$S.Pos -ge [int]$S.Len) { throw 'unterminated JSON escape' }
        [int]$esc = [int][char]$S.Text[$S.Pos++]
        switch ($esc) {
          34  { [void]$sb.Append('"') }
          92  { [void]$sb.Append('\') }
          47  { [void]$sb.Append('/') }
          98  { [void]$sb.Append([char]8) }
          102 { [void]$sb.Append([char]12) }
          110 { [void]$sb.Append("`n") }
          114 { [void]$sb.Append("`r") }
          116 { [void]$sb.Append("`t") }
          117 {
            if (([int]$S.Pos + 4) -gt [int]$S.Len) { throw 'incomplete JSON unicode escape' }
            $hex = $S.Text.Substring($S.Pos, 4)
            if ($hex -cnotmatch '\A[0-9a-fA-F]{4}\z') { throw 'invalid JSON unicode escape' }
            $S.Pos += 4
            [void]$sb.Append([char][Convert]::ToInt32($hex, 16))
          }
          default { throw 'invalid JSON escape sequence' }
        }
      } else {
        [void]$sb.Append($c)
      }
    }
    throw 'unterminated JSON string'
  }
  function Read-Num {
    param([object]$S)
    if ([int]$S.Pos -lt [int]$S.Len -and [int][char]$S.Text[$S.Pos] -eq 45) { $S.Pos++ }
    if ([int]$S.Pos -ge [int]$S.Len) { throw 'invalid JSON number' }
    [int]$code = [int][char]$S.Text[$S.Pos]
    if ($code -eq 48) { $S.Pos++ }
    elseif ($code -ge 49 -and $code -le 57) {
      while ([int]$S.Pos -lt [int]$S.Len) {
        [int]$d = [int][char]$S.Text[$S.Pos]
        if ($d -ge 48 -and $d -le 57) { $S.Pos++ } else { break }
      }
    } else { throw 'invalid JSON number' }
    if ([int]$S.Pos -lt [int]$S.Len -and [int][char]$S.Text[$S.Pos] -eq 46) {
      $S.Pos++
      if ([int]$S.Pos -ge [int]$S.Len) { throw 'invalid JSON fraction' }
      [int]$f0 = [int][char]$S.Text[$S.Pos]
      if ($f0 -lt 48 -or $f0 -gt 57) { throw 'invalid JSON fraction' }
      while ([int]$S.Pos -lt [int]$S.Len) {
        [int]$d = [int][char]$S.Text[$S.Pos]
        if ($d -ge 48 -and $d -le 57) { $S.Pos++ } else { break }
      }
    }
    if ([int]$S.Pos -lt [int]$S.Len) {
      [int]$ec = [int][char]$S.Text[$S.Pos]
      if ($ec -eq 101 -or $ec -eq 69) {
        $S.Pos++
        if ([int]$S.Pos -lt [int]$S.Len) {
          [int]$sc = [int][char]$S.Text[$S.Pos]
          if ($sc -eq 43 -or $sc -eq 45) { $S.Pos++ }
        }
        if ([int]$S.Pos -ge [int]$S.Len) { throw 'invalid JSON exponent' }
        [int]$e0 = [int][char]$S.Text[$S.Pos]
        if ($e0 -lt 48 -or $e0 -gt 57) { throw 'invalid JSON exponent' }
        while ([int]$S.Pos -lt [int]$S.Len) {
          [int]$d = [int][char]$S.Text[$S.Pos]
          if ($d -ge 48 -and $d -le 57) { $S.Pos++ } else { break }
        }
      }
    }
    return [pscustomobject]@{ Kind = 'number'; Value = $null }
  }
  function Read-Lit {
    param([object]$S, [string]$Lit, [string]$Kind)
    if (([int]$S.Pos + $Lit.Length) -gt [int]$S.Len -or [string]::CompareOrdinal($S.Text, $S.Pos, $Lit, 0, $Lit.Length) -ne 0) {
      throw 'invalid JSON literal'
    }
    $S.Pos += $Lit.Length
    return [pscustomobject]@{ Kind = $Kind; Value = $null }
  }
  function Read-Val {
    param([object]$S, [int]$Depth)
    if ($Depth -gt 64) { throw 'JSON exceeds nesting bound' }
    Skip-Ws $S
    if ([int]$S.Pos -ge [int]$S.Len) { throw 'unexpected end of JSON value' }
    [int]$code = [int][char]$S.Text[$S.Pos]
    if ($code -eq 123) { return (Read-Obj $S ($Depth + 1)) }
    if ($code -eq 91) { return (Read-Arr $S ($Depth + 1)) }
    if ($code -eq 34) { return [pscustomobject]@{ Kind = 'string'; Value = (Read-Str $S) } }
    if ($code -eq 116) { return (Read-Lit $S 'true' 'bool') }
    if ($code -eq 102) { return (Read-Lit $S 'false' 'bool') }
    if ($code -eq 110) { return (Read-Lit $S 'null' 'null') }
    if ($code -eq 45 -or ($code -ge 48 -and $code -le 57)) { return (Read-Num $S) }
    throw 'unexpected JSON token'
  }
  function Read-Obj {
    param([object]$S, [int]$Depth)
    if ($Depth -gt 64) { throw 'JSON exceeds nesting bound' }
    $S.Pos++
    Skip-Ws $S
    $members = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    if ([int]$S.Pos -lt [int]$S.Len -and [int][char]$S.Text[$S.Pos] -eq 125) {
      $S.Pos++
      return [pscustomobject]@{ Kind = 'object'; Members = $members }
    }
    $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    while ($true) {
      Skip-Ws $S
      $key = Read-Str $S
      if (-not $names.Add($key)) { throw 'duplicate or case-aliased JSON member' }
      Skip-Ws $S
      if ([int]$S.Pos -ge [int]$S.Len -or [int][char]$S.Text[$S.Pos] -ne 58) { throw 'expected colon after JSON member name' }
      $S.Pos++
      $val = Read-Val $S ($Depth + 1)
      $members.Add($key, $val)
      Skip-Ws $S
      if ([int]$S.Pos -ge [int]$S.Len) { throw 'unterminated JSON object' }
      [int]$ch = [int][char]$S.Text[$S.Pos]
      if ($ch -eq 125) {
        $S.Pos++
        return [pscustomobject]@{ Kind = 'object'; Members = $members }
      }
      if ($ch -ne 44) { throw 'expected comma or closing brace in JSON object' }
      $S.Pos++
    }
  }
  function Read-Arr {
    param([object]$S, [int]$Depth)
    if ($Depth -gt 64) { throw 'JSON exceeds nesting bound' }
    $S.Pos++
    Skip-Ws $S
    if ([int]$S.Pos -lt [int]$S.Len -and [int][char]$S.Text[$S.Pos] -eq 93) {
      $S.Pos++
      return [pscustomobject]@{ Kind = 'array'; Value = $null }
    }
    while ($true) {
      $null = Read-Val $S ($Depth + 1)
      Skip-Ws $S
      if ([int]$S.Pos -ge [int]$S.Len) { throw 'unterminated JSON array' }
      [int]$ch = [int][char]$S.Text[$S.Pos]
      if ($ch -eq 93) {
        $S.Pos++
        return [pscustomobject]@{ Kind = 'array'; Value = $null }
      }
      if ($ch -ne 44) { throw 'expected comma or closing bracket in JSON array' }
      $S.Pos++
    }
  }

  Skip-Ws $state
  if ([int]$state.Pos -ge [int]$state.Len -or [int][char]$state.Text[$state.Pos] -ne 123) { throw 'JSON root must be an object' }
  $root = Read-Obj $state 0
  Skip-Ws $state
  if ([int]$state.Pos -ne [int]$state.Len) { throw 'trailing content after JSON root object' }
  return $root
}

try {
  $stdin = [Console]::OpenStandardInput()
  $ms = [IO.MemoryStream]::new()
  try {
    $buf = New-Object byte[] 8192
    while (($n = $stdin.Read($buf, 0, $buf.Length)) -gt 0) {
      if (($ms.Length + $n) -gt 1048576) {
        Write-CrgHookDecision -Decision 'deny' -Reason 'Hook payload exceeds size bound.'
        exit 0
      }
      $ms.Write($buf, 0, $n)
    }
    $raw = [Text.UTF8Encoding]::new($false, $true).GetString($ms.ToArray())
  } finally {
    $ms.Dispose()
  }

  $payload = Read-CrgHookStrictJsonObject -Text $raw
  $toolCallNode = $null
  if (-not $payload.Members.TryGetValue('toolCall', [ref]$toolCallNode) -or
      -not [string]::Equals($toolCallNode.Kind, 'object', [StringComparison]::Ordinal)) {
    Write-CrgHookDecision -Decision 'deny' -Reason 'Missing toolCall object.'
    exit 0
  }
  $toolNameNode = $null
  if (-not $toolCallNode.Members.TryGetValue('name', [ref]$toolNameNode) -or
      -not [string]::Equals($toolNameNode.Kind, 'string', [StringComparison]::Ordinal) -or
      [string]::IsNullOrWhiteSpace($toolNameNode.Value)) {
    Write-CrgHookDecision -Decision 'deny' -Reason 'Missing toolCall name.'
    exit 0
  }
  $toolName = [string]$toolNameNode.Value

  if ([string]::Equals($toolName, 'mcp_crg_search_read_file', [StringComparison]::Ordinal) -or
      [string]::Equals($toolName, 'mcp_crg_search_grep_files', [StringComparison]::Ordinal) -or
      [string]::Equals($toolName, 'mcp_crg_search_list_files', [StringComparison]::Ordinal)) {
    Write-CrgHookDecision -Decision 'allow' -Reason ''
    exit 0
  }

  Write-CrgHookDecision -Decision 'deny' -Reason 'Tool blocked by cross-review-gate read-only reviewer policy.'
  exit 0
} catch {
  Write-CrgHookDecision -Decision 'deny' -Reason 'Hook evaluation failed closed.'
  exit 0
}
