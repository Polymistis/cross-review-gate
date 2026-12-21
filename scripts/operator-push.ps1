# Reading the live review folder here on 2026-12-21 would block
# cleanup during a concurrent review. Keep this command independent of the reviewer's temporary files.
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$TargetRepo,
  [string]$PushFrom = $TargetRepo,
  [switch]$Publish
)

$ErrorActionPreference = 'Stop'
if ($Publish -and (-not [Environment]::UserInteractive -or [Console]::IsInputRedirected -or [Console]::IsOutputRedirected)) {
  throw 'Publication requires an interactive operator console.'
}
if (@(Get-ChildItem Env: | Where-Object { $_.Name -match '^GIT_' -and $_.Name -notmatch '\AGIT_PAGER\z' }).Count) {
  throw 'Start a clean PowerShell session outside Git.'
}
$context = Import-Module (Join-Path $PSScriptRoot 'central-context.psm1') -PassThru
Import-Module (Join-Path $PSScriptRoot 'private-governance.psm1')
$git = & $context { Get-CrgCentralGitExecutable }
$main = 'refs/heads/main'
$ordinal = [StringComparer]::Ordinal

function Get-OperatorGitLine {
  param([string[]]$Arguments, [string]$Repo = $TargetRepo)
  $global:LASTEXITCODE = $null
  $lines = @(& $git --no-pager --no-replace-objects -C $Repo @Arguments)
  if ($global:LASTEXITCODE -ne 0 -or $lines.Count -ne 1 -or [string]::IsNullOrWhiteSpace($lines[0])) {
    throw "Expected one result from git $($Arguments[0])."
  }
  return $lines[0]
}

function Get-OperatorCheckout {
  param([string]$Path)
  $root, $dir, $common = & $context { param($Path,$Git) Get-CrgStatusGitWorktreePaths -Root $Path -GitExe $Git -IncludeCommonDir } $Path $git
  if (-not [StringComparer]::OrdinalIgnoreCase.Equals($root,$Path)) { throw 'Supply the absolute worktree root.' }
  $bytes = [IO.File]::ReadAllBytes((Join-Path $dir 'crg-attachment'))
  $record = Read-CrgAttachmentBytes -Bytes $bytes
  Assert-CrgPrivateStorageLocation -PublicRoot $root -PublicGitDir $dir -PublicCommonDir $common -PrivateGitDir $record.PrivateGitDir
  return @{ Dir=$dir; Common=$common; Record=$record }
}

function Get-OperatorOrigin {
  param([string]$Repo)
  $url = Get-OperatorGitLine @('remote','get-url','--push','--all','origin') $Repo
  if ($url -cnotmatch '\A(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)[a-zA-Z0-9_-]+/[a-zA-Z0-9_.-]+\z') {
    throw 'Expected one credential-free GitHub push URL on origin.'
  }
  if (-not $ordinal.Equals((Get-OperatorGitLine @('remote','get-url','--all','origin') $Repo),$url)) {
    throw 'Origin must fetch and push at the same GitHub URL.'
  }
  return $url
}

function Get-OperatorRemoteMain {
  if (-not $ordinal.Equals((Get-OperatorOrigin $PushFrom),$url)) { throw 'Push origin changed.' }
  $line = Get-OperatorGitLine @('ls-remote','--exit-code','--refs','origin',$main) $PushFrom
  if ($line -cnotmatch '\A([0-9a-f]{40}|[0-9a-f]{64})\trefs/heads/main\z') { throw 'Cannot identify GitHub main.' }
  return $Matches[1]
}

function Assert-OperatorBase {
  if (-not $ordinal.Equals((Get-OperatorGitLine @('symbolic-ref','HEAD')),$main) -or
      -not $ordinal.Equals((Get-OperatorGitLine @('rev-parse','--verify',$main)),$tip) -or
      -not $ordinal.Equals((Get-OperatorOrigin $TargetRepo),$url)) { throw 'Local main or origin changed. Check both worktrees.' }
  if (Test-Path -LiteralPath (Join-Path $source.Dir 'crg-handoff')) { throw 'Resolve the pending local gate handoff first.' }
  $hook = (Get-OperatorGitLine @('rev-parse','--path-format=absolute','--git-path','hooks/pre-push') $PushFrom).Replace('/','\')
  if (-not $ordinal.Equals($hook,(Join-Path $sender.Common 'hooks\pre-push'))) { throw 'Unexpected pre-push hook path.' }
  $digest = (Get-FileHash -LiteralPath $hook -Algorithm SHA256).Hash.ToLowerInvariant()
  if (-not $ordinal.Equals([IO.File]::ReadAllText($hook + '.crg-sha256'),('crg-central-hook-digest v1' + [char]10 + $digest + [char]10))) {
    throw 'Pre-push hook differs from the installed digest.'
  }
  if (Test-Path -LiteralPath (Join-Path $source.Common 'info\grafts')) { throw 'Cannot verify ancestry with a graft file.' }
  $global:LASTEXITCODE = $null
  & $git --no-replace-objects -C $TargetRepo merge-base --is-ancestor $remote $tip
  if ($global:LASTEXITCODE -ne 0) { throw 'Cannot prove local main contains GitHub main. Fetch and integrate the latest main first.' }
}

$source = Get-OperatorCheckout $TargetRepo
$sender = Get-OperatorCheckout $PushFrom
if (-not $ordinal.Equals($source.Record.PublicRef,$main) -or -not $ordinal.Equals($sender.Common,$source.Common)) {
  throw 'Select the attached main checkout and a push worktree sharing the same Git repository.'
}
$tip = Get-OperatorGitLine @('rev-parse','--verify',$main)
if ($tip -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') { throw 'Cannot identify local main.' }
$tree = Get-OperatorGitLine @('rev-parse','--verify',"$tip^{tree}")
$url = Get-OperatorOrigin $TargetRepo
$remote = Get-OperatorRemoteMain
Assert-OperatorBase
Write-Host "GitHub $url   main $remote"
Write-Host "Local main $tip   selected public tree $tree"
Write-Host "Push worktree $PushFrom"
if ($ordinal.Equals($remote,$tip)) { Write-Host 'Committed main is already published.'; return }
if (-not $Publish) { Write-Host 'Preview only. No push requested.'; return }

$global:LASTEXITCODE = $null
& $git --no-pager --no-replace-objects -C $TargetRepo diff --no-ext-diff --no-textconv --stat $remote $tip --
if ($global:LASTEXITCODE -ne 0) { throw 'Cannot display the outgoing change.' }
Write-Host "Publish $tip to $url main without waiting for review. Local branches stay unchanged."
$answer = Read-Host "Type PUSH $($tip.Substring(0,12)) to proceed"
if (-not $ordinal.Equals($answer,"PUSH $($tip.Substring(0,12))")) { throw 'Cancelled before push.' }
Assert-OperatorBase
if (-not $ordinal.Equals((Get-OperatorRemoteMain),$remote)) { throw 'GitHub main changed. Check the new tip first.' }
$global:LASTEXITCODE = $null
& $git --no-replace-objects -C $PushFrom push --no-follow-tags --recurse-submodules=check origin ("${tip}:" + $main)
if ($global:LASTEXITCODE -ne 0) { throw "Push failed or result uncertain. Check GitHub main before retrying $tip." }
if (-not $ordinal.Equals((Get-OperatorRemoteMain),$tip)) { throw "Cannot confirm GitHub main at $tip after push." }
Write-Host "Verified GitHub main at $tip."
