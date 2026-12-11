<#
.SYNOPSIS
    Builds the ComStock OpenStudio Apptainer image following the steps in build/README.md,
    verifies it, and uploads it to Kestrel.

.DESCRIPTION
    1. Builds the 'apptainer' builder image (build/apptainer/Dockerfile).
    2. Pulls registry:2 and creates the 'registry' container, skipping whatever already exists,
       and starts the container if it exists but is not running.
    3. Builds the OpenStudio container (build/Dockerfile), tags it, and pushes it to the local registry.
    4. Runs build_apptainer.sh inside the builder container to produce build/docker-openstudio.sif.
    5. Renames the sif to OpenStudio-{Tag}.{commit}-Apptainer.sif, where {commit} is the first 12
       characters of the comstock-typical commit (see below).
    6. Runs `openstudio gem_list` inside the sif and checks that comstock-typical resolves to {commit}.
    7. Copies the sif to the Kestrel image directory over ssh, refusing to overwrite an existing image.
       The file is uploaded under a .partial name, size-checked, then moved into place.

    The active comstock-typical line in resources/Gemfile decides where the gem comes from:
    - git: ... ref: '<sha>'  The gem is fetched from GitHub at that ref, and {commit} is the ref.
    - path: '<dir>'          A local checkout. The files the gem ships (comstock-typical.gemspec,
                             LICENSE.md, lib/, data/) are staged in a temp folder and passed to the
                             Docker build as the 'typical-local' build context, and the Dockerfile
                             points the Gemfile at the copy. {commit} is the checkout's HEAD, and a
                             REVISION file recording it is written into the image for verification.
                             Uncommitted changes under those paths are refused unless -AllowDirty is
                             given, because the image name would then not identify its contents.

    With -Osm2Contam <checkout>, osm2contam (the CONTAM coupling the contam_* measures shell out to) is
    built into the image as well: its pyproject.toml, uv.lock, .python-version and osm2contam/ package
    are staged as the 'osm2contam-local' build context, and the Dockerfile installs exactly what
    uv.lock pins into its own Python 3.12 environment at /opt/osm2contam. The checkout's HEAD is
    written to /opt/osm2contam/REVISION and checked after the build. The same uncommitted-changes rule
    applies. The image name still records only the comstock-typical commit, so give a CONTAM image its
    own -Tag. Without -Osm2Contam the image has no osm2contam, as before.

    If the build succeeds but the upload fails (e.g. no connection), rerun with -UploadLatest to verify
    and upload the most recently built sif in build/ without rebuilding.

.PARAMETER Tag
    SIF version name, e.g. os_311_typ_010.

.PARAMETER Force
    Overwrite an existing local sif with the same final name. Never overwrites the image on Kestrel.

.PARAMETER NoUpload
    Build and verify only; skip the Kestrel upload.

.PARAMETER AllowDirty
    With a local comstock-typical checkout, build even if comstock-typical.gemspec, LICENSE.md, lib/
    or data/ have uncommitted changes, and with -Osm2Contam, even if its staged files do. The image is
    still named after HEAD, so give it a distinct -Tag.

.PARAMETER Osm2Contam
    Path to a local osm2contam checkout to build into the image (see above).

.PARAMETER UploadLatest
    Skip the build. Verify and upload the newest OpenStudio-*-Apptainer.sif in build/.

.PARAMETER SshHost
    ssh host (or ~/.ssh/config alias) for Kestrel. Must authenticate without a prompt.

.PARAMETER RemoteDir
    Destination directory on Kestrel.

.EXAMPLE
    .\build\build_apptainer_image.ps1 -Tag os_311_typ_010

.EXAMPLE
    .\build\build_apptainer_image.ps1 -Tag os_311_typ_contam -Osm2Contam C:\Users\me\osm2contam

.EXAMPLE
    .\build\build_apptainer_image.ps1 -UploadLatest
#>
[CmdletBinding(DefaultParameterSetName = 'Build')]
param(
    [Parameter(ParameterSetName = 'Build', Mandatory = $true, Position = 0)]
    [string]$Tag,

    [Parameter(ParameterSetName = 'Build')]
    [switch]$Force,

    [Parameter(ParameterSetName = 'Build')]
    [switch]$NoUpload,

    [Parameter(ParameterSetName = 'Build')]
    [switch]$AllowDirty,

    [Parameter(ParameterSetName = 'Build')]
    [string]$Osm2Contam,

    [Parameter(ParameterSetName = 'UploadLatest', Mandatory = $true)]
    [switch]$UploadLatest,

    [string]$SshHost = 'hpc',

    [string]$RemoteDir = '/kfs2/shared-projects/buildstock/apptainer_images'
)

$ErrorActionPreference = 'Stop'

$buildDir = $PSScriptRoot
$repoRoot = Split-Path -Parent $buildDir
$gemfile = Join-Path $repoRoot 'resources\Gemfile'
$registryName = 'registry'
$registryImage = 'registry:2'
$localImage = '127.0.0.1:5000/docker-openstudio:latest'
$sshOptions = @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=20', '-o', 'LogLevel=ERROR')

function Invoke-Docker {
    # Runs docker with the given arguments and stops the script on a non-zero exit code.
    & docker @args
    if ($LASTEXITCODE -ne 0) {
        throw "docker $($args -join ' ') failed with exit code $LASTEXITCODE"
    }
}

function Invoke-Probe {
    # Runs a native command, returning its stdout and leaving the exit code in $LASTEXITCODE.
    # stderr is discarded; ErrorActionPreference is relaxed so Windows PowerShell 5.1 does not
    # turn native stderr output into a terminating error. Uses $args rather than a param block so
    # flags such as -f and -o pass through to the native command instead of binding here.
    # $rest must stay an array: splatting a lone string passes it one character at a time.
    $exe = $args[0]
    $rest = @($args | Select-Object -Skip 1)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $exe @rest 2> $null
    } finally {
        $ErrorActionPreference = $previous
    }
}

function Assert-DockerRunning {
    Invoke-Probe docker info | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw 'Docker daemon is not reachable. Start Docker Desktop and try again.'
    }
}

function Test-RemoteImage {
    # Returns 'absent' if the image can be uploaded, 'exists' if it is already on Kestrel,
    # or 'unreachable' if ssh failed. Throws if the remote directory is missing or not writable.
    param([string]$Name)
    $remoteCmd = "test -d '{0}' && test -w '{0}' || exit 3; test -e '{0}/{1}' && exit 4; exit 0" -f $RemoteDir, $Name
    Invoke-Probe ssh @sshOptions $SshHost $remoteCmd | Out-Null
    switch ($LASTEXITCODE) {
        0 { return 'absent' }
        4 { return 'exists' }
        3 { throw "Remote directory $RemoteDir does not exist or is not writable on $SshHost." }
        default { return 'unreachable' }
    }
}

function Test-ImageCommit {
    # Runs `openstudio gem_list` inside the sif (via the apptainer builder container) and checks
    # that the comstock-typical gem was installed from the expected commit. A gem installed from git
    # carries the commit in its path; a local checkout (path gem at /var/oscli/comstock-typical)
    # carries it in the REVISION file the build staged next to it.
    param([string]$Name, [string]$ExpectedCommit)
    Write-Host "`n=== Verifying comstock-typical commit in $Name ===" -ForegroundColor Cyan
    $inner = "apptainer exec '$Name' openstudio --bundle /var/oscli/Gemfile --bundle_path /var/oscli/gems --bundle_without test gem_list 2>&1"
    $output = Invoke-Probe docker run --rm --privileged -v "${buildDir}:/root/build" apptainer sh -c $inner
    $exitCode = $LASTEXITCODE
    $gemLine = $output | Where-Object { $_ -match '^\s*comstock-typical\s' } | Select-Object -First 1
    if ($exitCode -ne 0 -or -not $gemLine) {
        $output | Write-Host
        throw "Could not list gems in $Name (exit code $exitCode)."
    }
    Write-Host $gemLine.Trim()
    if ($gemLine -match 'ComStock-Typical-([0-9a-fA-F]+)') {
        $found = $Matches[1]
    } elseif ($gemLine -match "'/var/oscli/comstock-typical/?'") {
        $inner = "apptainer exec '$Name' cat /var/oscli/comstock-typical/REVISION"
        $revision = Invoke-Probe docker run --rm --privileged -v "${buildDir}:/root/build" apptainer sh -c $inner
        if ($LASTEXITCODE -ne 0) {
            throw 'comstock-typical is a local checkout in the image, but its REVISION file could not be read.'
        }
        $revision | ForEach-Object { Write-Host "  $_" }
        $commitLine = $revision | Where-Object { $_ -match '^commit=([0-9a-fA-F]+)' } | Select-Object -First 1
        if (-not $commitLine -or $commitLine -notmatch '^commit=([0-9a-fA-F]+)') {
            throw 'Could not read the commit from the REVISION file.'
        }
        $found = $Matches[1]
        if ($revision -contains 'dirty=true') {
            Write-Warning 'This image was built from a checkout with uncommitted changes; its name records HEAD only.'
        }
    } else {
        throw 'Could not read the comstock-typical commit from the gem path.'
    }
    if (-not ($found.StartsWith($ExpectedCommit) -or $ExpectedCommit.StartsWith($found))) {
        throw "comstock-typical commit in image is $found, expected $ExpectedCommit. Not uploading."
    }
    Write-Host "comstock-typical commit $found matches." -ForegroundColor Green
}

function Test-ImageOsm2Contam {
    # If the sif carries osm2contam (/opt/osm2contam/REVISION), checks that its CLI runs and that
    # contamxpy's compiled library loads under the measures' interpreter, and, given an expected
    # commit, that the REVISION matches it. With an expected commit, a missing osm2contam is an error.
    param([string]$Name, [string]$ExpectedCommit)
    $run = { param($inner) Invoke-Probe docker run --rm --privileged -v "${buildDir}:/root/build" apptainer sh -c $inner }
    $revision = & $run "apptainer exec '$Name' cat /opt/osm2contam/REVISION"
    if ($LASTEXITCODE -ne 0) {
        if ($ExpectedCommit) {
            throw "osm2contam was staged, but $Name has no /opt/osm2contam/REVISION."
        }
        return
    }
    Write-Host "`n=== Verifying osm2contam in $Name ===" -ForegroundColor Cyan
    $revision | ForEach-Object { Write-Host "  $_" }
    # The measures start whatever OSM2CONTAM_PYTHON names, so check the variable as well as the
    # interpreter. No double quotes below: Windows PowerShell 5.1 mangles them in native arguments.
    $python = '/opt/osm2contam/bin/python'
    $configured = "$(& $run "apptainer exec '$Name' printenv OSM2CONTAM_PYTHON")".Trim()
    if ($configured -ne $python) {
        throw "OSM2CONTAM_PYTHON in $Name is '$configured', expected $python."
    }
    & $run "apptainer exec '$Name' $python -m osm2contam --help" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "The osm2contam CLI does not run in $Name."
    }
    $probe = 'import contamxpy, openstudio, osm2contam; print(osm2contam.__version__, openstudio.openStudioVersion())'
    $output = & $run "apptainer exec '$Name' $python -c '$probe'"
    if ($LASTEXITCODE -ne 0) {
        throw "contamxpy, openstudio or osm2contam does not import in $Name."
    }
    Write-Host "  osm2contam, openstudio: $output"
    if ($ExpectedCommit) {
        $commitLine = $revision | Where-Object { $_ -match '^commit=([0-9a-fA-F]+)' } | Select-Object -First 1
        if (-not $commitLine -or $commitLine -notmatch '^commit=([0-9a-fA-F]+)') {
            throw 'Could not read the commit from /opt/osm2contam/REVISION.'
        }
        if (-not $Matches[1].StartsWith($ExpectedCommit)) {
            throw "osm2contam commit in image is $($Matches[1]), expected $ExpectedCommit. Not uploading."
        }
        Write-Host "osm2contam commit $ExpectedCommit matches." -ForegroundColor Green
    }
    if ($revision -contains 'dirty=true') {
        Write-Warning 'osm2contam in this image was built from a checkout with uncommitted changes.'
    }
}

function Publish-Image {
    # Copies the sif to Kestrel. Returns $true on success, $false if the connection failed.
    param([string]$Name)
    Write-Host "`n=== Uploading $Name to ${SshHost}:$RemoteDir ===" -ForegroundColor Cyan
    $localPath = Join-Path $buildDir $Name
    $size = (Get-Item $localPath).Length

    $state = Test-RemoteImage $Name
    if ($state -eq 'exists') {
        throw "$Name already exists in $RemoteDir on $SshHost. Not overwriting it; build with a different -Tag."
    }
    if ($state -eq 'unreachable') {
        return $false
    }

    # Upload under a temporary name so an interrupted copy never looks like a finished image.
    # scp runs from the build directory so the Windows drive letter is not parsed as a host.
    Push-Location $buildDir
    try {
        & scp @sshOptions $Name "${SshHost}:$RemoteDir/$Name.partial"
        $scpExit = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    if ($scpExit -ne 0) {
        Write-Warning "scp failed with exit code $scpExit."
        return $false
    }

    $finalize = ("cd '{0}' || exit 3; " +
        "test `$(stat -c %s '{1}.partial') -eq {2} || {{ echo 'size mismatch after upload'; exit 5; }}; " +
        "test -e '{1}' && {{ echo 'image appeared during upload'; exit 4; }}; " +
        "mv '{1}.partial' '{1}' && chmod 664 '{1}' && ls -l '{1}'") -f $RemoteDir, $Name, $size
    & ssh @sshOptions $SshHost $finalize | Write-Host
    switch ($LASTEXITCODE) {
        0 { }
        5 { throw "Uploaded size does not match the local $size bytes; $RemoteDir/$Name.partial left in place." }
        4 { throw "$Name appeared in $RemoteDir during the upload; $RemoteDir/$Name.partial left in place." }
        255 { Write-Warning 'Lost the connection while finalizing the upload.'; return $false }
        default { throw "Finalizing the upload failed with exit code $LASTEXITCODE." }
    }
    Write-Host "Uploaded $RemoteDir/$Name" -ForegroundColor Green
    return $true
}

function Complete-Upload {
    param([string]$Name)
    if (-not (Publish-Image $Name)) {
        Write-Warning ("Could not reach $SshHost. The image is built and verified at $(Join-Path $buildDir $Name). " +
            "Rerun with -UploadLatest once the connection is available.")
        exit 1
    }
}

# ---------------------------------------------------------------------------------------------
# Upload-only mode
# ---------------------------------------------------------------------------------------------
if ($UploadLatest) {
    $latest = Get-ChildItem -Path $buildDir -Filter 'OpenStudio-*-Apptainer.sif' |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $latest) {
        throw "No OpenStudio-*-Apptainer.sif found in $buildDir."
    }
    if ($latest.Name -notmatch '^OpenStudio-.+\.([0-9a-fA-F]{12})-Apptainer\.sif$') {
        throw "Cannot read a 12-character commit from $($latest.Name)."
    }
    $commit = $Matches[1]
    Write-Host "Latest image: $($latest.Name) (built $($latest.LastWriteTime))"

    Assert-DockerRunning
    Test-ImageCommit $latest.Name $commit
    Test-ImageOsm2Contam $latest.Name
    Complete-Upload $latest.Name
    exit 0
}

# ---------------------------------------------------------------------------------------------
# Build mode
# ---------------------------------------------------------------------------------------------

# Resolve the comstock-typical source from the Gemfile (the uncommented gem line): a git ref, or a
# local checkout given by path:
$gemLine = @(Get-Content $gemfile | Where-Object { $_ -match "^\s*gem\s+'comstock-typical'" })
if ($gemLine.Count -ne 1) {
    throw "Expected exactly one active comstock-typical gem line in $gemfile, found $($gemLine.Count)."
}
$gemLine = $gemLine[0]
$typicalPath = $null
if ($gemLine -match "ref:\s*['""]([0-9a-fA-F]{12,})['""]") {
    $commit = $Matches[1].Substring(0, 12)
    Write-Host "comstock-typical: git ref $commit"
} elseif ($gemLine -match "path:\s*['""]([^'""]+)['""]") {
    # Bundler resolves a relative path against the Gemfile's directory
    $typicalPath = $Matches[1]
    if (-not [IO.Path]::IsPathRooted($typicalPath)) {
        $typicalPath = Join-Path (Split-Path -Parent $gemfile) $typicalPath
    }
    if (-not (Test-Path (Join-Path $typicalPath 'comstock-typical.gemspec'))) {
        throw "No comstock-typical.gemspec in the local checkout $typicalPath."
    }
    $typicalPath = (Resolve-Path $typicalPath).Path

    $head = Invoke-Probe git -C $typicalPath rev-parse HEAD
    if ($LASTEXITCODE -ne 0 -or -not $head) {
        throw "Could not read the HEAD commit of $typicalPath (is it a git checkout?)."
    }
    $head = "$head".Trim()
    $commit = $head.Substring(0, 12)

    # Only the files the gem ships end up in the image, so only they decide whether HEAD names it
    $shipped = @('comstock-typical.gemspec', 'LICENSE.md', 'lib', 'data')
    $changes = @(Invoke-Probe git -C $typicalPath status --porcelain '--' @shipped)
    if ($LASTEXITCODE -ne 0) {
        throw "git status failed in $typicalPath."
    }
    $dirty = [bool](($changes | Where-Object { $_ }) -join '')
    Write-Host "comstock-typical: local checkout $typicalPath at $commit$(if ($dirty) { ' (uncommitted changes)' })"
    if ($dirty) {
        $changes | Select-Object -First 20 | ForEach-Object { Write-Host "  $_" }
        if (-not $AllowDirty) {
            throw ("The local comstock-typical checkout has uncommitted changes in the files the gem ships, " +
                "so an image named after $commit would not match that commit. Commit them, or rerun with " +
                "-AllowDirty and a distinct -Tag.")
        }
        Write-Warning "Building with uncommitted changes; the image name records HEAD $commit only."
    }
} else {
    throw "The active comstock-typical gem line has neither a git ref nor a path:`n$gemLine"
}

# Resolve the osm2contam checkout, if one is to be built in
$o2cPath = $null
$o2cShipped = @('pyproject.toml', 'uv.lock', '.python-version', 'osm2contam')
if ($Osm2Contam) {
    if (-not (Test-Path (Join-Path $Osm2Contam 'pyproject.toml'))) {
        throw "No pyproject.toml in the osm2contam checkout $Osm2Contam."
    }
    $o2cPath = (Resolve-Path $Osm2Contam).Path
    if (-not (Select-String -Path (Join-Path $o2cPath 'pyproject.toml') -Pattern '^name\s*=\s*"osm2contam"' -Quiet)) {
        throw "$o2cPath is not an osm2contam checkout (pyproject.toml does not name it)."
    }
    foreach ($item in $o2cShipped) {
        if (-not (Test-Path (Join-Path $o2cPath $item))) {
            throw "$item not found in the osm2contam checkout $o2cPath."
        }
    }
    $o2cHead = "$(Invoke-Probe git -C $o2cPath rev-parse HEAD)".Trim()
    if ($LASTEXITCODE -ne 0 -or -not $o2cHead) {
        throw "Could not read the HEAD commit of $o2cPath (is it a git checkout?)."
    }
    $o2cChanges = @(Invoke-Probe git -C $o2cPath status --porcelain '--' @o2cShipped)
    if ($LASTEXITCODE -ne 0) {
        throw "git status failed in $o2cPath."
    }
    $o2cDirty = [bool](($o2cChanges | Where-Object { $_ }) -join '')
    $o2cCommit = $o2cHead.Substring(0, 12)
    Write-Host "osm2contam: local checkout $o2cPath at $o2cCommit$(if ($o2cDirty) { ' (uncommitted changes)' })"
    if ($o2cDirty) {
        $o2cChanges | Select-Object -First 20 | ForEach-Object { Write-Host "  $_" }
        if (-not $AllowDirty) {
            throw ("The osm2contam checkout has uncommitted changes in the files the image takes, so " +
                "REVISION $o2cCommit would not describe them. Commit them, or rerun with -AllowDirty.")
        }
        Write-Warning "Building osm2contam with uncommitted changes; its REVISION records HEAD $o2cCommit only."
    }
}
$sifName = "OpenStudio-$Tag.$commit-Apptainer.sif"
$sifPath = Join-Path $buildDir $sifName
Write-Host "Output image: $sifPath"

if ((Test-Path $sifPath) -and -not $Force) {
    throw "$sifName already exists. Use -Force to overwrite it."
}

# Fail before a long build if the image name is already taken on Kestrel
if (-not $NoUpload) {
    $remoteState = Test-RemoteImage $sifName
    if ($remoteState -eq 'exists') {
        throw "$sifName already exists in $RemoteDir on $SshHost. Use a different -Tag, or -NoUpload."
    }
    if ($remoteState -eq 'unreachable') {
        Write-Warning "Could not reach $SshHost now; building anyway and retrying the upload at the end."
    }
}

Assert-DockerRunning

$staging = $null
$o2cStaging = $null
Push-Location $repoRoot
try {
    # Build the apptainer builder image
    Write-Host "`n=== Building apptainer builder image ===" -ForegroundColor Cyan
    Invoke-Docker build -t apptainer -f build/apptainer/Dockerfile ./build

    # Registry image: pull only if missing
    Write-Host "`n=== Checking local registry ===" -ForegroundColor Cyan
    Invoke-Probe docker image inspect $registryImage | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Pulling $registryImage"
        Invoke-Docker pull $registryImage
    } else {
        Write-Host "$registryImage already present, skipping pull"
    }

    # Registry container: create if missing, start if stopped
    $state = Invoke-Probe docker container inspect -f '{{.State.Running}}' $registryName
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Creating and starting '$registryName' container"
        Invoke-Docker run -d -p 5000:5000 --name $registryName $registryImage
    } elseif ($state -ne 'true') {
        Write-Host "Starting existing '$registryName' container"
        Invoke-Docker start $registryName
    } else {
        Write-Host "'$registryName' container already running"
    }

    # Stage the local comstock-typical checkout as the 'typical-local' build context. Only the files
    # the gem ships are copied: the checkout's .git and test/ are several GB.
    $buildArgs = @('build', '-t', 'docker-openstudio', '-f', 'build/Dockerfile', '--progress', 'plain')
    if ($typicalPath) {
        $staging = Join-Path ([IO.Path]::GetTempPath()) ("comstock-typical-local-" + [guid]::NewGuid().ToString('N'))
        Write-Host "`n=== Staging local comstock-typical checkout in $staging ===" -ForegroundColor Cyan
        New-Item -ItemType Directory -Path $staging | Out-Null
        foreach ($item in $shipped) {
            $source = Join-Path $typicalPath $item
            if (Test-Path $source) {
                Copy-Item -Path $source -Destination $staging -Recurse
            } elseif ($item -ne 'LICENSE.md') {
                throw "$source not found in the local checkout."
            }
        }
        $revision = "commit=$head`ndirty=$($dirty.ToString().ToLower())`nsource=local checkout`n"
        [IO.File]::WriteAllText((Join-Path $staging 'REVISION'), $revision)
        $buildArgs += @('--build-context', "typical-local=$staging")
    }

    # Stage the osm2contam checkout as the 'osm2contam-local' build context: the project files uv
    # needs and the package, without bytecode caches. Its tests, runs/ and reference/ stay behind.
    if ($o2cPath) {
        $o2cStaging = Join-Path ([IO.Path]::GetTempPath()) ("osm2contam-local-" + [guid]::NewGuid().ToString('N'))
        Write-Host "`n=== Staging osm2contam checkout in $o2cStaging ===" -ForegroundColor Cyan
        New-Item -ItemType Directory -Path $o2cStaging | Out-Null
        foreach ($item in $o2cShipped) {
            Copy-Item -Path (Join-Path $o2cPath $item) -Destination $o2cStaging -Recurse
        }
        Get-ChildItem -Path $o2cStaging -Recurse -Directory -Filter '__pycache__' | Remove-Item -Recurse -Force
        $o2cRevision = "commit=$o2cHead`ndirty=$($o2cDirty.ToString().ToLower())`nsource=local checkout`n"
        [IO.File]::WriteAllText((Join-Path $o2cStaging 'REVISION'), $o2cRevision)
        $buildArgs += @('--build-context', "osm2contam-local=$o2cStaging")
    }
    $buildArgs += '.'

    # Build OpenStudio container and push to the local registry
    Write-Host "`n=== Building OpenStudio container ===" -ForegroundColor Cyan
    Invoke-Docker @buildArgs
    Invoke-Docker tag docker-openstudio:latest $localImage
    Invoke-Docker push $localImage
} finally {
    Pop-Location
    foreach ($dir in @($staging, $o2cStaging)) {
        if ($dir -and (Test-Path $dir)) {
            Remove-Item -Path $dir -Recurse -Force
        }
    }
}

# Build the sif inside the builder container; build_apptainer.sh writes build/docker-openstudio.sif
Write-Host "`n=== Building Apptainer image ===" -ForegroundColor Cyan
$defaultSif = Join-Path $buildDir 'docker-openstudio.sif'
if (Test-Path $defaultSif) {
    Remove-Item $defaultSif
}
Push-Location $buildDir
try {
    Invoke-Docker run --rm --privileged `
        -v "${buildDir}:/root/build" `
        -v /var/run/docker.sock:/var/run/docker.sock `
        --network "container:$registryName" `
        apptainer /root/build/apptainer/build_apptainer.sh
} finally {
    Pop-Location
}

if (-not (Test-Path $defaultSif)) {
    throw "Apptainer build finished but $defaultSif was not created."
}

Move-Item -Path $defaultSif -Destination $sifPath -Force
Write-Host "`nBuilt: $sifPath" -ForegroundColor Green

Test-ImageCommit $sifName $commit
Test-ImageOsm2Contam $sifName $(if ($o2cPath) { $o2cCommit } else { $null })

if ($NoUpload) {
    Write-Host 'Skipping upload (-NoUpload).'
    exit 0
}
Complete-Upload $sifName
