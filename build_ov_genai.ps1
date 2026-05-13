# Build OpenVINO GenAI
# Run this script in PowerShell. All steps execute in the same session
# so that OpenVINO environment variables remain active throughout.
#
# Usage:
#   .\build_ov_genai.ps1                          # fully interactive
#   .\build_ov_genai.ps1 -BuildType official
#   .\build_ov_genai.ps1 -BuildType nightly
#   .\build_ov_genai.ps1 -RepoUrl https://github.com/org/repo.git -Branch main
#   .\build_ov_genai.ps1 -BuildType official -RepoUrl https://github.com/org/repo.git -Branch my-feature
#   .\build_ov_genai.ps1 -RepoUrl https://github.com/org/repo.git -CloneDir C:\myrepos\genai

param(
    [ValidateSet('official', 'nightly')]
    [string]$BuildType = '',

    # Git repository URL to clone (leave empty to skip cloning and build in-place)
    [string]$RepoUrl = '',

    # Optional folder to clone into (defaults to a name derived from the repo URL)
    [string]$CloneDir = '',

    # Branch to checkout / create after cloning (leave empty to prompt)
    [string]$Branch = ''
)

# -----------------------------------------------------------------------
# Helper: read OpenVINO package filetree from storage
# -----------------------------------------------------------------------
function Get-OvPackageTree {
    Invoke-RestMethod -Uri 'https://storage.openvinotoolkit.org/filetree.json'
}

function Get-OvPackagesNode {
    param($Tree)
    $repo = ($Tree.children | Where-Object { $_.name -eq 'repositories' }).children
    $ov   = ($repo | Where-Object { $_.name -eq 'openvino' }).children
    ($ov  | Where-Object { $_.name -eq 'packages' }).children
}

# -----------------------------------------------------------------------
# 1. Select build type
# -----------------------------------------------------------------------
if (-not $BuildType) {
    $BuildType = 'nightly'
    Write-Host "`nUsing nightly build type as default"
}

$baseUrl    = 'https://storage.openvinotoolkit.org/repositories/openvino/packages'
$downloadDir = Join-Path $PSScriptRoot 'ov_downloads'
if (-not (Test-Path $downloadDir)) { New-Item -ItemType Directory -Path $downloadDir | Out-Null }

# -----------------------------------------------------------------------
# 2. Resolve the Windows package URL
# -----------------------------------------------------------------------
if ($BuildType -eq 'nightly') {
    # latest.txt has one line per platform: "windows_x86_64:<url>"
    $latestTxt = Invoke-RestMethod -Uri ($baseUrl + '/nightly/latest.txt')
    $packageUrl = ($latestTxt -split "`n" | Where-Object { $_ -match '^windows_x86_64:' }) -replace '^windows_x86_64:', ''
    $packageUrl = $packageUrl.Trim()
    if (-not $packageUrl) { Write-Error 'Could not find a Windows nightly package.'; exit 1 }
    Write-Host "`nNightly Windows package: $packageUrl"
}
else {
    $ft   = Get-OvPackageTree
    $pkgs = Get-OvPackagesNode -Tree $ft

    # Keep only version-like folders (e.g. 2026.1.3)
    $latestVersion = $pkgs |
        Where-Object { $_.name -match '^\d{4}\.\d' } |
        Sort-Object { $p = ($_.name -split '\.') + @('0','0','0'); [long]$p[0]*1000000+[long]$p[1]*1000+[long]$p[2] } |
        Select-Object -Last 1 -ExpandProperty name

    Write-Host "Latest official version: $latestVersion"

    $winFiles = ($pkgs | Where-Object { $_.name -eq $latestVersion }).children |
                Where-Object { $_.name -eq 'windows' } |
                Select-Object -ExpandProperty children |
                Where-Object { $_.name -match 'openvino_toolkit_windows.*_x86_64\.zip$' -and $_.name -notmatch '^pdb_' }

    $winFile = $winFiles | Select-Object -First 1 -ExpandProperty name
    if (-not $winFile) { Write-Error "Could not find Windows package for $latestVersion."; exit 1 }
    $packageUrl = $baseUrl + '/repositories/openvino/packages/' + $latestVersion + '/windows/' + $winFile
    Write-Host "Package URL: $packageUrl"
}

# -----------------------------------------------------------------------
# 3. Download the package
# -----------------------------------------------------------------------
$fileName    = [System.IO.Path]::GetFileName($packageUrl)
$downloadPath = Join-Path $downloadDir $fileName

if (Test-Path $downloadPath) {
    Write-Host "Already downloaded: $downloadPath  (skipping download)"
} else {
    Write-Host "`nDownloading $fileName ..."
    Invoke-WebRequest -Uri $packageUrl -OutFile $downloadPath
    Write-Host "Download complete: $downloadPath"
}

# -----------------------------------------------------------------------
# 4. Unzip the package
# -----------------------------------------------------------------------
$baseName   = [System.IO.Path]::GetFileNameWithoutExtension($fileName)
$extractDir = Join-Path $downloadDir $baseName

if (Test-Path $extractDir) {
    Write-Host "Already extracted: $extractDir  (skipping extraction)"
} else {
    Write-Host "`nExtracting $fileName ..."
    Expand-Archive -Path $downloadPath -DestinationPath $downloadDir
    Write-Host "Extracted to $extractDir"
}

# -----------------------------------------------------------------------
# 5. Set up OpenVINO environment
# -----------------------------------------------------------------------
$setupVars = Get-ChildItem -Path $extractDir -Recurse -Filter 'setupvars.ps1' -ErrorAction SilentlyContinue |
    Select-Object -First 1
if (-not $setupVars) {
    Write-Error "setupvars.ps1 not found inside $extractDir"
    exit 1
}

Write-Host "`nSetting up OpenVINO environment: $($setupVars.FullName)"
& $setupVars.FullName

# -----------------------------------------------------------------------
# 6. Clone repository
# -----------------------------------------------------------------------
if (-not $RepoUrl) {
    $RepoUrl = 'https://github.com/openvinotoolkit/openvino.genai.git'
    Write-Host "`nUsing default repository: $RepoUrl"
}

# Resolve clone destination: use -CloneDir if provided, otherwise derive from the URL
if ($CloneDir) {
    $repoDir = $CloneDir
} else {
    $repoName = [System.IO.Path]::GetFileNameWithoutExtension(($RepoUrl.TrimEnd('/') -split '/')[-1])
    $repoDir  = Join-Path $PSScriptRoot $repoName
}

if (Test-Path $repoDir) {
    Write-Host "Repository folder already exists: $repoDir  (skipping clone)"
} else {
    Write-Host "`nCloning $RepoUrl into $repoDir ..."
    git clone $RepoUrl $repoDir
    if ($LASTEXITCODE -ne 0) { Write-Error "git clone failed."; exit 1 }
    Write-Host "Clone complete."
}

Write-Host "Entering repository: $repoDir"
Set-Location $repoDir

# -----------------------------------------------------------------------
# 7. Checkout / create branch
# -----------------------------------------------------------------------
# If no branch supplied via -Branch, default to the current branch
if (-not $Branch) {
    $Branch = git branch --show-current
    Write-Host "No branch specified - using current branch: $Branch"
}

# Check whether the branch already exists (locally or as a remote tracking branch)
$localExists  = git branch --list $Branch
$remoteExists = git branch -r --list "*/$Branch"

if ($localExists) {
    Write-Host "Checking out existing local branch: $Branch"
    git checkout $Branch
} elseif ($remoteExists) {
    Write-Host "Checking out remote branch as local: $Branch"
    git checkout -b $Branch --track ($remoteExists.Trim())
} else {
    Write-Host "Branch '$Branch' not found - creating new branch."
    git checkout -b $Branch
}
if ($LASTEXITCODE -ne 0) { Write-Error "git checkout failed."; exit 1 }

# -----------------------------------------------------------------------
# 8. Get submodules
# -----------------------------------------------------------------------
git submodule update --init --recursive

# -----------------------------------------------------------------------
# 9. Build source
# -----------------------------------------------------------------------
# Create and enter the build folder.
$buildDir = 'build_' + $Branch
if (-not (Test-Path $buildDir)) { mkdir $buildDir | Out-Null }
Set-Location $buildDir

# Run cmake configure
cmake -D ENABLE_PYTHON=ON ..

# Run the build
cmake --build . --config Release -j 8

# -----------------------------------------------------------------------
# 10. Prepare package
# -----------------------------------------------------------------------
# Run cmake install
Set-Location ..
$pkgName = '..\ov_genai_pkg_' + $Branch
$installDir = Join-Path (Get-Location) $pkgName
cmake --install $buildDir --prefix $installDir

# -----------------------------------------------------------------------
# 11. Copy setupvars into the installed package
# -----------------------------------------------------------------------
foreach ($setupFile in @('setupvars.ps1', 'setupvars.bat')) {
    $src = Get-ChildItem -Path $extractDir -Recurse -Filter $setupFile -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($src) {
        $dest = Join-Path $installDir $setupFile
        Copy-Item -Path $src.FullName -Destination $dest -Force
        Write-Host "Copied $setupFile -> $dest"
    } else {
        Write-Host "Warning: $setupFile not found in $extractDir"
    }
}
