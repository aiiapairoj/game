#Requires -Version 5.1
<#
  DOCKYARD 07 Windows x64. Verify two original ZIPs, complete the existing
  v1.0.0 release and add either Git LFS files or two download pages to main.
  -Mode LFS uses GitHub LFS storage and bandwidth. -Mode Links adds two .md files.
  -CheckOnly reads local ZIPs without network access.
#>
[CmdletBinding()]
param(
    [string]$Folder = 'D:\Download Onsite\BUGpairoj_Dockyard07_Cloudflare',
    [ValidateSet('LFS','Links')][string]$Mode = 'LFS',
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

# Use a private staging clone. No operations take place in the user's working tree.
$MainUrl = "https://github.com/$Repo"
$GitRemote = "$MainUrl.git"
$TempRepo = Join-Path $Work 'repository'
$GitExe = $null
$GitEnv = @{}
$MainPaths = @('index.html','Dockyard07-1.0.0-ElectronBuilder.zip')
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$GitToolHash = 'e9a9cad9be796c049d2bf709aadb728d85615011675b8e0c67548bda66f30d28'
$LFSToolHash = '5bb771c12b3dacc535e912d0270a010c209d4da2e63819c5918e3547c2defed9'
$GitToolUrl = 'https://github.com/git-for-windows/git/releases/download/v2.56.1.windows.2/MinGit-2.56.1.2-64-bit.zip'
$LFSToolUrl = 'https://github.com/git-lfs/git-lfs/releases/download/v3.8.1/git-lfs-windows-amd64-v3.8.1.zip'

function Get-PortablePackage([string]$BaseName,[string]$SourceUrl,[string]$FileHash) {
    $Archive = Join-Path $PSScriptRoot ("bin/" + $BaseName + ".zip")
    $DestDir = Join-Path $Work $BaseName
    if (-not (Test-Path -LiteralPath $Archive -PathType Leaf)) {
        $Archive = Join-Path $Work ($BaseName + ".zip")
        $ProgressPreference = 'SilentlyContinue'
        $Tls = [Net.ServicePointManager]::SecurityProtocol
        try {
            [Net.ServicePointManager]::SecurityProtocol = $Tls -bor [Net.SecurityProtocolType]::Tls12
            Write-Host "[TOOLS] Downloading $BaseName for this session from GitHub..."
            Invoke-WebRequest -Uri $SourceUrl -UseBasicParsing -OutFile $Archive -TimeoutSec 300
        } finally { [Net.ServicePointManager]::SecurityProtocol = $Tls }
    }
    Assert-FileDigest $Archive $FileHash
    Write-Host "[TOOLS] SHA-256 verified for $BaseName."
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($Archive,$DestDir)
    return $DestDir
}

function Initialize-PortableTools {
    $MinGit = Get-PortablePackage 'MinGit' $GitToolUrl $GitToolHash
    $GitFolder = Join-Path $MinGit 'cmd'
    $script:GitExe = Join-Path $GitFolder 'git.exe'
    if (-not (Test-Path -LiteralPath $GitExe -PathType Leaf)) { throw 'MinGit executable missing.' }
    $Bins = @((Split-Path -Parent $Gh),$GitFolder)
    if ($Mode -eq 'LFS') {
        $LFSRoot = Get-PortablePackage 'GitLFS' $LFSToolUrl $LFSToolHash
        $LFSBin = Join-Path $LFSRoot 'git-lfs-3.8.1'
        if (-not (Test-Path -LiteralPath (Join-Path $LFSBin 'git-lfs.exe') -PathType Leaf)) { throw 'Git LFS missing.' }
        $Bins += $LFSBin
    }
    $env:PATH = ($Bins -join [IO.Path]::PathSeparator) + [IO.Path]::PathSeparator + $env:PATH
}

function Set-TemporaryGitEnvironment {
    foreach ($Name in @('PATH','GIT_CONFIG_GLOBAL','GIT_CONFIG_NOSYSTEM','GIT_CONFIG_COUNT','GIT_TERMINAL_PROMPT','GIT_LFS_SKIP_SMUDGE','GIT_DIR','GIT_WORK_TREE','GIT_INDEX_FILE','GIT_OBJECT_DIRECTORY','GIT_EXEC_PATH','GIT_COMMON_DIR','GIT_CONFIG','GIT_CONFIG_PARAMETERS','GIT_ASKPASS','GIT_AUTHOR_NAME','GIT_AUTHOR_EMAIL','GIT_COMMITTER_NAME','GIT_COMMITTER_EMAIL')) {
        $GitEnv[$Name] = [Environment]::GetEnvironmentVariable($Name,'Process')
        if ($Name -ne 'PATH') { [Environment]::SetEnvironmentVariable($Name,$null,'Process') }
    }
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $env:GIT_CONFIG_GLOBAL = Join-Path $Work 'empty-config'
    [IO.File]::WriteAllText($env:GIT_CONFIG_GLOBAL,'',$Utf8)
    $env:GIT_TERMINAL_PROMPT = '0'
    $env:GIT_LFS_SKIP_SMUDGE = '1'
}

function Invoke-StageGit {
    $Parameters = @($args)
    $Output = & $GitExe -C $TempRepo @Parameters
    if ($LASTEXITCODE -ne 0) {
        throw ("Git failed at " + $Parameters[0] + ". The main branch was not force-updated. Inspect the messages above.")
    }
    return $Output
}

function Get-DownloadDocument($Item) {
    $Flavor = if ($Item.Name -match 'Portable') { 'Portable' } else { 'Setup' }
    $Hint = if ($Flavor -eq 'Portable') { 'แตก ZIP แล้วเปิดไฟล์ EXE เพื่อเล่นโดยไม่ต้องติดตั้ง' } else { 'แตก ZIP แล้วเปิดไฟล์ EXE เพื่อติดตั้งสำหรับผู้ใช้ Windows ปัจจุบัน' }
    $Link = "https://github.com/$Repo/releases/download/$Tag/$($Item.Name)"
    $Size = ($Item.Bytes / 1MB).ToString('0.0',[Globalization.CultureInfo]::InvariantCulture)
    return (@(
        "# DOCKYARD 07 | $Flavor | Windows x64"
        ''
        "**[ดาวน์โหลด $($Item.Name) · $Size MiB]($Link)**"
        ''
        $Hint
        ''
        'เล่นออฟไลน์รอบละ 30 วินาที กด F11 เพื่อเล่นเต็มจอ และ P เพื่อพักเกม'
        ''
        'ไฟล์ EXE รุ่นนี้ยังไม่ได้ลงลายเซ็นดิจิทัล'
        ''
        ('SHA-256 ของ ZIP ตามต้นฉบับ')
        ''
        ('    ' + $Item.SHA256)
        ''
        "[ดูไฟล์ทั้งหมดใน Release $Tag]($ReleaseUrl)"
        ''
    ) -join [char]10)
}

function Assert-Pointer([string]$Spec,$Item) {
    $Size = [int](Invoke-StageGit cat-file -s $Spec)
    if ($Size -gt 190) { throw "Unexpected file at $Spec. No overwrite." }
    $Blob = (Invoke-StageGit cat-file blob $Spec) -join [char]10
    $Expected = "version https://git-lfs.github.com/spec/v1{0}oid sha256:{1}{0}size {2}" -f [char]10,$Item.SHA256,$Item.Bytes
    if ($Blob -cne $Expected) { throw "Unexpected Git LFS object for $($Item.Name). No overwrite." }
}

function Prepare-Main {
    Set-TemporaryGitEnvironment
    Initialize-PortableTools
    [void][IO.Directory]::CreateDirectory($TempRepo)
    Invoke-StageGit init --quiet --initial-branch=main | Out-Null
    Invoke-StageGit config --local core.autocrlf false | Out-Null
    Invoke-StageGit config --local core.symlinks false | Out-Null
    if ($env:OS -eq 'Windows_NT') { Invoke-StageGit config --local http.sslBackend schannel | Out-Null }
    Invoke-StageGit config --local user.name $Owner | Out-Null
    Invoke-StageGit config --local user.email '200976546+aiiapairoj@users.noreply.github.com' | Out-Null
    Invoke-StageGit config --local credential.https://github.com.helper '!gh auth git-credential' | Out-Null
    Invoke-StageGit remote add origin $GitRemote | Out-Null
    Invoke-StageGit fetch --quiet --no-tags origin 'refs/heads/main:refs/remotes/origin/main' | Out-Null
    $Found = @(Invoke-StageGit ls-tree --name-only refs/remotes/origin/main)
    foreach ($Path in $MainPaths) {
        if ($Found -cnotcontains $Path) { throw "Expected original file missing on main: $Path. No push." }
    }
    foreach ($Item in $Files) {
        $OtherName = if ($Mode -eq 'Links') { $Item.Name } else { [IO.Path]::ChangeExtension($Item.Name, 'md') }
        if ($Found -contains $OtherName) { throw "Main already contains $OtherName. Stopped to avoid adding duplicate entries. Choose the original mode." }
    }
    if ($Found -contains '.lfsconfig') { throw 'Unexpected LFS configuration. Inspect main before retrying.' }
    if ($Mode -eq 'LFS') {
        Invoke-StageGit lfs install --local | Out-Null
    }
    Invoke-StageGit switch --quiet --create release-work refs/remotes/origin/main | Out-Null
    $Allowed = @()
    if ($Mode -eq 'LFS') { $Allowed += '.gitattributes' }
    foreach ($Item in $Files) {
        $PathName = $Item.Name
        if ($Mode -eq 'Links') { $PathName = [IO.Path]::ChangeExtension($PathName, 'md') }
        $Allowed += $PathName
        if ($Found -contains $PathName -and $Found -cnotcontains $PathName) { throw "Case conflict: $PathName" }
        $Destination = Join-Path $TempRepo $PathName
        if ($Mode -eq 'LFS') {
            if ($Found -ccontains $PathName) { Assert-Pointer "HEAD:$PathName" $Item }
            Invoke-StageGit lfs track --filename $PathName | Out-Null
            if ($Found -cnotcontains $PathName) {
                [IO.File]::Copy($LocalPaths[$Item.Name],$Destination,$false)
                Invoke-StageGit add -- $PathName | Out-Null
            }
            Assert-Pointer (':' + $PathName) $Item
        } else {
            $Doc = Get-DownloadDocument $Item
            if ($Found -ccontains $PathName) {
                if ([IO.File]::ReadAllText($Destination) -cne $Doc) { throw "Different file already present: $PathName" }
            } else {
                [IO.File]::WriteAllText($Destination,$Doc,$Utf8)
                Invoke-StageGit add -- $PathName | Out-Null
            }
        }
    }
    if ($Mode -eq 'LFS') {
        Invoke-StageGit add -- .gitattributes | Out-Null
        foreach ($Item in $Files) {
            $Filter = Invoke-StageGit check-attr --cached filter -- $Item.Name
            if ($Filter -cne ($Item.Name + ': filter: lfs')) { throw "LFS is not active on $($Item.Name)" }
        }
    }
    $Changed = @(Invoke-StageGit diff --cached --name-only)
    foreach ($Path in $Changed) {
        if ($Allowed -cnotcontains $Path) { throw "Unexpected change: $Path" }
    }
    if ($Changed.Count -eq 0) { Write-Host '[SKIP] Requested files already exist on main.' }
    else {
        $Message = if ($Mode -eq 'LFS') { 'Track DOCKYARD 07 v1.0.0 Windows ZIPs with Git LFS' } else { 'Add Windows Portable and Setup download pages for v1.0.0' }
        Write-Host ('[STAGED] ' + ($Changed -join ', '))
        Invoke-StageGit commit --quiet -m $Message | Out-Null
    }
    foreach ($Path in $MainPaths) {
        if ((Invoke-StageGit rev-parse "HEAD:$Path") -ne (Invoke-StageGit rev-parse "origin/main:$Path")) { throw "Unexpected change to $Path" }
    }
}

function Publish-Main {
    $NewHead = Invoke-StageGit rev-parse HEAD
    $OldHead = Invoke-StageGit rev-parse refs/remotes/origin/main
    if ($NewHead -ne $OldHead) {
        if ((Get-GitHubLogin) -ine $Owner) { throw 'GitHub account changed. Stopping before push.' }
        if ($Mode -eq 'LFS') {
            Write-Host '[LFS] Uploading large files before updating main...'
            Invoke-StageGit lfs push origin HEAD | Out-Host
        }
        Invoke-StageGit push origin 'HEAD:refs/heads/main' | Out-Host
    }
    $RemoteRef = Invoke-StageGit ls-remote --heads origin refs/heads/main
    if (($RemoteRef -split '\s+')[0] -cne $NewHead) { throw "Remote main has changed. Check $MainUrl before retrying." }
    Write-Host "[VERIFIED] main $NewHead" -ForegroundColor Green
    Write-Host "$MainUrl/tree/main"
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
    Write-Host "Mode: $Mode. Target: $MainUrl/tree/main"
    if ($Mode -eq 'LFS') { Write-Host 'This uses Git LFS storage and bandwidth. GitHub account quotas apply.' -ForegroundColor Yellow }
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
    Prepare-Main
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
    Write-Host '[VERIFIED] Both release assets match SHA-256.' -ForegroundColor Green
    Publish-Main
    Write-Host '[SUCCESS] Release and main verified.' -ForegroundColor Green
    Write-Host $ReleaseUrl
    foreach ($Item in $Files) { Write-Host "https://github.com/$Repo/releases/download/$Tag/$($Item.Name)" }
} catch {
    $ResultCode = 1
    Write-Host ("[STOP] " + $_.Exception.Message) -ForegroundColor Red
} finally {
    foreach ($Name in $GitEnv.Keys) { [Environment]::SetEnvironmentVariable($Name,$GitEnv[$Name],'Process') }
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
