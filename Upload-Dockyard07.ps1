#Requires -Version 5.1
<#
  DOCKYARD 07 - add only the two known Windows ZIPs to the existing public release.
  .\Upload-Dockyard07.ps1 -CheckOnly   # reads only the two local files, no network
  .\Upload-Dockyard07.ps1              # verify locally, upload missing assets, verify GitHub
  No git push, release creation, deletion, force overwrite, or token input.
#>
[CmdletBinding()]
param(
    [string]$Folder = 'D:\Download Onsite\BUGpairoj_Dockyard07_Cloudflare',
    [switch]$CheckOnly
)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$Owner = 'aiiapairoj'
$Repo = 'aiiapairoj/dockyard-07'
$Tag = 'v1.0.0'
$ExpectedRelease = 481093785
$ReleaseUrl = "https://github.com/$Repo/releases/tag/$Tag"
$Files = @(
    [pscustomobject]@{
        Name = 'Dockyard07-1.0.0-Portable-x64.zip'
        Bytes = 118708796
        SHA256 = 'c06110ec139857af941a0b63cc24da8d15e61f9c5e8e6b86b72b02d69459f5f3'
    }
    [pscustomobject]@{
        Name = 'Dockyard07-1.0.0-Setup-x64.zip'
        Bytes = 118884124
        SHA256 = '6e71911a6da3fffe5870dc9ed5aa3ad703fcdf27cc026d9d79d7d4fe3f7a6631'
    }
)
$CliArchiveSha = 'c3614688f33174151507c695fecdcf6cb66455106a6c6bcd765d6b1ef71c2135'
$CliProgramSha = '76f889ffbbae5ea459b92e11208bcf1d88a60f915655b5c39100e4033d900cf3'
$CliUrl = 'https://github.com/cli/cli/releases/download/v2.107.0/gh_2.107.0_windows_amd64.zip'
$Work = Join-Path ([IO.Path]::GetTempPath()) ('Dockyard07-' + [Guid]::NewGuid().ToString('N'))
$OriginalLogin = $null
$RestoreAccount = $false
$Locks = @()
$LocalPaths = @{}
$OldHost = $env:GH_HOST
$OldNotify = $env:GH_NO_UPDATE_NOTIFIER
$Gh = $null
$ResultCode = 0

function Assert-FileDigest([string]$Path, [string]$Expected) {
    $Value = (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash
    if ($Value -ine $Expected) { throw "SHA-256 mismatch. Do not use this file: $Path" }
}

function Resolve-VerifiedCli {
    $Program = Join-Path $PSScriptRoot 'bin/gh.exe'
    if (-not (Test-Path -LiteralPath $Program -PathType Leaf)) {
        # Standalone PS1 mode. No system installation, registry edits, or PATH changes.
        Write-Host 'Downloading the official portable GitHub CLI 2.107.0 (Windows x64) ...'
        $Zip = Join-Path $Work 'gh.zip'
        $Unpack = Join-Path $Work 'cli'
        $PreviousTls = [Net.ServicePointManager]::SecurityProtocol
        $ProgressPreference = 'SilentlyContinue'
        try {
            [Net.ServicePointManager]::SecurityProtocol = $PreviousTls -bor [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -UseBasicParsing -Uri $CliUrl -OutFile $Zip -TimeoutSec 180
        } finally {
            [Net.ServicePointManager]::SecurityProtocol = $PreviousTls
        }
        Assert-FileDigest $Zip $CliArchiveSha
        Expand-Archive -LiteralPath $Zip -DestinationPath $Unpack
        $Program = Join-Path $Unpack 'bin/gh.exe'
    }
    Assert-FileDigest $Program $CliProgramSha
    return $Program
}

function Get-GitHubLogin {
    $ErrorActionPreference = 'Continue'
    $Value = & $Gh api --hostname github.com user --jq .login 2>$null
    if ($LASTEXITCODE -eq 0 -and $Value) { return ([string]$Value).Trim() }
    return $null
}

function Select-SavedLogin([string]$Login) {
    $ErrorActionPreference = 'Continue'
    & $Gh auth switch --hostname github.com --user $Login 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Read-GitHubJson([string]$Endpoint) {
    $Response = & $Gh api --hostname github.com --method GET $Endpoint
    if ($LASTEXITCODE -ne 0) { throw "GitHub request failed: $Endpoint" }
    return (($Response -join [Environment]::NewLine) | ConvertFrom-Json)
}

function Get-TargetRelease {
    $Info = Read-GitHubJson "repos/$Repo/releases/tags/$Tag"
    if ($Info.id -ne $ExpectedRelease -or $Info.tag_name -cne $Tag -or $Info.draft -or $Info.html_url -cne $ReleaseUrl) {
        throw "The original published release could not be verified. Inspect $ReleaseUrl"
    }
    return $Info
}

function Test-RemoteAsset($Release, $Item) {
    $Found = @($Release.assets | Where-Object { $_.name -ieq $Item.Name })
    if ($Found.Count -eq 0) { return $false }
    $Asset = $Found[0]
    if ($Found.Count -ne 1 -or $Asset.name -cne $Item.Name -or $Asset.state -ne 'uploaded' -or [long]$Asset.size -ne $Item.Bytes) {
        throw "Name, state or size conflict on GitHub. No replacement attempted: $($Item.Name)"
    }
    if ($Asset.PSObject.Properties['digest'] -and $Asset.digest) {
        if ($Asset.digest -ine ('sha256:' + $Item.SHA256)) {
            throw "Different SHA-256 on GitHub. No replacement attempted: $($Item.Name)"
        }
    } else {
        # An older API response may lack a digest. Verify an independent download.
        $Dest = Join-Path $Work ([Guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($Dest)
        & $Gh release download $Tag --repo "github.com/$Repo" --pattern $Item.Name --dir $Dest | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "Could not verify the download: $($Item.Name)" }
        Assert-FileDigest (Join-Path $Dest $Item.Name) $Item.SHA256
    }
    return $true
}

try {
    Write-Host "DOCKYARD 07  |  $Repo  |  $Tag" -ForegroundColor Cyan
    Write-Host "Folder: $Folder"
    foreach ($Item in $Files) {
        $Path = Join-Path $Folder $Item.Name
        $File = Get-Item -LiteralPath $Path -ErrorAction Stop
        if ($File.PSIsContainer -or $File.Length -ne $Item.Bytes) { throw "Unexpected file size: $Path" }
        # Hold each file read-only while the CLI reads it, so it cannot change after hashing.
        $Handle = [IO.File]::Open($File.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        $Locks += $Handle
        $Hash = (Get-FileHash -Algorithm SHA256 -InputStream $Handle).Hash
        if ($Hash -ine $Item.SHA256) { throw "Local SHA-256 mismatch: $Path" }
        $LocalPaths[$Item.Name] = $File.FullName
        Write-Host "[LOCAL OK] $($Item.Name)" -ForegroundColor Green
    }
    if ($CheckOnly) {
        Write-Host 'Both ZIPs match the release. Local check only. Nothing uploaded.'
        return
    }

    [void][IO.Directory]::CreateDirectory($Work)
    $Gh = Resolve-VerifiedCli
    $env:GH_HOST = 'github.com'
    $env:GH_NO_UPDATE_NOTIFIER = '1'
    $OriginalLogin = Get-GitHubLogin
    if ($OriginalLogin -ine $Owner) {
        if ($env:GH_TOKEN -or $env:GITHUB_TOKEN) {
            throw 'A GitHub environment credential is active but does not identify aiiapairoj. Open a clean PowerShell window for that account.'
        }
        if ($OriginalLogin) {
            $RestoreAccount = $true
            Write-Host "Current GitHub CLI user: $OriginalLogin. Trying saved account $Owner."
            [void](Select-SavedLogin $Owner)
        }
        if ((Get-GitHubLogin) -ine $Owner) {
            Write-Host "Sign in as $Owner in the GitHub browser window. You do not need to set up Git." -ForegroundColor Yellow
            & $Gh auth login --hostname github.com --git-protocol https --web --skip-ssh-key
            if ($LASTEXITCODE -ne 0) { throw 'GitHub login did not finish.' }
        }
    }
    if ((Get-GitHubLogin) -ine $Owner) { throw 'Wrong GitHub account. Sign in as aiiapairoj and try again.' }
    $RepoInfo = Read-GitHubJson "repos/$Repo"
    if ($RepoInfo.full_name -cne $Repo -or $RepoInfo.id -ne 1495785456 -or -not $RepoInfo.permissions.push) {
        throw "Cannot verify write access to $Repo"
    }
    $Release = Get-TargetRelease
    Write-Host "[TARGET OK] $ReleaseUrl"
    # Check both remote names before changing anything. Never overwrite an asset.
    $Missing = @()
    foreach ($Item in $Files) {
        if (Test-RemoteAsset $Release $Item) {
            Write-Host "[SKIP] Verified existing $($Item.Name)"
        } else { $Missing += $Item }
    }
    if ($Missing.Count -gt 0 -and $Release.PSObject.Properties['immutable'] -and $Release.immutable) {
        throw 'This release is immutable. No upload attempted.'
    }
    foreach ($Item in $Missing) {
        Write-Host "[UPLOAD] $($Item.Name) to $Repo $Tag" -ForegroundColor Cyan
        $FullPath = $LocalPaths[$Item.Name]
        & $Gh release upload $Tag $FullPath --repo "github.com/$Repo"
        if ($LASTEXITCODE -ne 0) {
            throw "Upload did not confirm success. Inspect the release and rerun to resume: $($Item.Name)"
        }
    }
    for ($Attempt = 1; $Attempt -le 5; $Attempt++) {
        $Release = Get-TargetRelease
        $Pending = @($Files | Where-Object { -not (Test-RemoteAsset $Release $_) })
        if ($Pending.Count -eq 0) { break }
        if ($Attempt -lt 5) { Start-Sleep -Seconds 3 }
    }
    if ($Pending.Count -ne 0) { throw "Remote verification incomplete. Check $ReleaseUrl and run again." }
    Write-Host '[SUCCESS] Both files are on GitHub. SHA-256 verified.' -ForegroundColor Green
    Write-Host $ReleaseUrl
    foreach ($Item in $Files) { Write-Host "https://github.com/$Repo/releases/download/$Tag/$($Item.Name)" }
} catch {
    $ResultCode = 1
    Write-Host ("[STOP] " + $_.Exception.Message) -ForegroundColor Red
} finally {
    foreach ($FileLock in $Locks) { $FileLock.Dispose() }
    if ($RestoreAccount -and $OriginalLogin) {
        if (-not (Select-SavedLogin $OriginalLogin)) { Write-Warning "Restore the previous GitHub CLI account manually: gh auth switch --hostname github.com --user $OriginalLogin" }
    }
    $env:GH_HOST = $OldHost
    $env:GH_NO_UPDATE_NOTIFIER = $OldNotify
    if (Test-Path -LiteralPath $Work -PathType Container) {
        Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
if ($ResultCode -ne 0) { exit $ResultCode }
