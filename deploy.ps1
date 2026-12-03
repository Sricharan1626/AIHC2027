# ============================================================
# AIHC 2027 WEBSITE DEPLOYER
# Local Windows -> cPanel
#
# Uses:
#   cPanel UAPI Fileman::upload_files
#   cPanel API 2 Fileman::mkdir ONLY for missing directories
#
# Does NOT:
#   - use Git/GitHub
#   - use SSH/SFTP/FTP
#   - store the API token
#   - delete remote files
#
# ============================================================

[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$VerboseOutput,
    [switch]$Force,
    [switch]$Yes,
    [string]$ApiToken
)

$ErrorActionPreference = "Stop"

# ============================================================
# CONFIGURATION
# ============================================================

$CpanelHost     = "aihc.sithyd.edu.in"
$CpanelUser     = "aihcsith"

# Your local website is the folder containing this script.
$LocalRoot      = $PSScriptRoot

# Remote website root.
$RemoteRoot     = "public_html"

# cPanel account home directory.
$RemoteHome     = "/home/$CpanelUser"

# cPanel API URLs.
$UapiBase       = "https://$CpanelHost`:2083/execute"
$Api2Base       = "https://$CpanelHost`:2083/json-api/cpanel"

# Upload settings.
$BatchSize      = 10
$MaxRetries     = 5
$ConnectTimeout = 60
$RequestTimeout = 300

# Manifest file for incremental deployments.
$ManifestFile   = Join-Path $PSScriptRoot ".deploy-manifest.json"

# ============================================================
# SSL / TLS SETUP
# ============================================================
# cPanel port 2083 uses a self-signed or host-mismatched certificate.
# We must bypass certificate validation for all HTTP requests.

if (-not ([System.Management.Automation.PSTypeName]'TrustAllCertsPolicy').Type) {
    Add-Type @"
using System.Net;
using System.Security.Cryptography.X509Certificates;
public class TrustAllCertsPolicy : ICertificatePolicy {
    public bool CheckValidationResult(
        ServicePoint srvPoint,
        X509Certificate certificate,
        WebRequest request,
        int certificateProblem) {
        return true;
    }
}
"@
}

[System.Net.ServicePointManager]::CertificatePolicy = New-Object TrustAllCertsPolicy
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
[System.Net.ServicePointManager]::DefaultConnectionLimit = 20

# Load System.Net.Http for multipart file uploads.
Add-Type -AssemblyName System.Net.Http

# ============================================================
# WHITELIST: ONLY these file types will be deployed
# ============================================================
#
# Instead of trying to exclude dangerous files (blacklist),
# we ONLY allow known-safe web content types (whitelist).
# Anything not on this list is automatically blocked.

# Web content extensions that are safe to deploy.
$AllowedExtensions = @(
    # Markup & code
    ".html",
    ".htm",
    ".css",
    ".js",

    # Images
    ".jpg",
    ".jpeg",
    ".png",
    ".gif",
    ".webp",
    ".svg",
    ".ico",
    ".avif",
    ".jfif",
    ".bmp",

    # Fonts
    ".woff",
    ".woff2",
    ".ttf",
    ".otf",
    ".eot",

    # Documents (for download links on the site)
    ".pdf",

    # Data
    ".json",
    ".xml",
    ".txt",
    ".csv"
)

# Special root files that have no extension but must be deployed.
$AllowedRootFiles = @(
    ".htaccess"
)

# Directories that are always skipped regardless of content.
$ExcludedDirectories = @(
    ".git",
    ".github",
    ".vscode",
    ".idea",
    ".dist",
    ".agents",
    "key",
    "node_modules",
    "__pycache__",
    ".next",
    ".cache",
    "dist",
    "build"
)

# ============================================================
# COLORS / OUTPUT
# ============================================================

function Write-Info {
    param([string]$Message)

    Write-Host "[INFO] " -ForegroundColor Cyan -NoNewline
    Write-Host $Message
}

function Write-Success {
    param([string]$Message)

    Write-Host "[ OK ] " -ForegroundColor Green -NoNewline
    Write-Host $Message
}

function Write-WarningMessage {
    param([string]$Message)

    Write-Host "[WARN] " -ForegroundColor Yellow -NoNewline
    Write-Host $Message
}

function Write-Failure {
    param([string]$Message)

    Write-Host "[FAIL] " -ForegroundColor Red -NoNewline
    Write-Host $Message
}

function Write-Section {
    param([string]$Title)

    Write-Host ""
    Write-Host "============================================================" -ForegroundColor DarkCyan
    Write-Host " $Title" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor DarkCyan
}

# ============================================================
# TOKEN HANDLING
# ============================================================

function Get-ApiToken {

    # ---- Check command-line parameter first ----
    if (-not [string]::IsNullOrWhiteSpace($ApiToken)) {
        return $ApiToken.Trim()
    }

    # ---- Try loading from .env file first ----
    $envFile = Join-Path $LocalRoot ".env"

    if (Test-Path -LiteralPath $envFile) {

        $envContent = Get-Content -LiteralPath $envFile -Raw

        # Match API_KEY value (with or without quotes, with or without spaces).
        if ($envContent -match '(?m)^\s*["'']?API_KEY["'']?\s*=\s*["'']?([^"''\r\n]+)["'']?') {

            $token = $Matches[1].Trim()

            if (-not [string]::IsNullOrWhiteSpace($token)) {

                Write-Host ""
                Write-Host "API token loaded from .env file." -ForegroundColor Green
                Write-Host "Token: $($token.Substring(0, 4))****" -ForegroundColor DarkGray
                Write-Host ""

                return $token
            }
        }
    }

    # ---- Fallback: prompt the user (paste-friendly) ----
    Write-Host ""
    Write-Host "cPanel API token is required." -ForegroundColor Yellow
    Write-Host "You can paste or type the token below." -ForegroundColor DarkGray
    Write-Host "The token will NOT be saved by this script." -ForegroundColor DarkGray
    Write-Host ""

    $plainToken = Read-Host "Enter cPanel API token"

    if ([string]::IsNullOrWhiteSpace($plainToken)) {
        throw "No API token was supplied."
    }

    return $plainToken.Trim()
}

# ============================================================
# API CALL (PowerShell native HTTP — enables connection reuse)
# ============================================================

function Invoke-CpanelApi {

    param(
        [Parameter(Mandatory)]
        [string]$Url,

        [Parameter(Mandatory)]
        [string]$Token,

        [int]$Retries = $MaxRetries
    )

    $lastError = ""

    for ($attempt = 1; $attempt -le $Retries; $attempt++) {

        if ($VerboseOutput) {
            Write-Info "API attempt $attempt/$Retries"
        }

        try {

            $response = Invoke-WebRequest `
                -Uri $Url `
                -Headers @{ "Authorization" = "cpanel ${CpanelUser}:$Token" } `
                -TimeoutSec $RequestTimeout `
                -UseBasicParsing

            try {
                return ($response.Content | ConvertFrom-Json)
            }
            catch {
                if ($attempt -lt $Retries) {
                    Write-WarningMessage "Invalid JSON response. Retrying in 5s..."
                    Start-Sleep -Seconds 5
                    continue
                }

                throw "cPanel returned invalid JSON:`n$($response.Content)"
            }
        }
        catch {

            $lastError = $_.Exception.Message

            if ($attempt -lt $Retries) {
                $backoff = $attempt * 5
                Write-WarningMessage "Request failed (attempt $attempt/$Retries): $lastError"
                Write-WarningMessage "Retrying in ${backoff}s..."
                Start-Sleep -Seconds $backoff
            }
        }
    }

    throw "cPanel API request failed after $Retries attempts.`n$lastError"
}

# ============================================================
# TEST CPANEL CONNECTION
# ============================================================

function Test-CpanelConnection {

    param([string]$Token)

    Write-Section "Testing cPanel connection"

    $response = Invoke-CpanelApi `
        -Url "$UapiBase/Email/list_pops" `
        -Token $Token

    if ($response.status -ne 1) {
        throw "cPanel authentication failed.`n$($response | ConvertTo-Json -Depth 10)"
    }

    Write-Success "Connected to cPanel successfully."
}

# ============================================================
# PATH HELPERS
# ============================================================

function Get-RemoteDirectory {

    param(
        [string]$RelativeDirectory
    )

    if ([string]::IsNullOrWhiteSpace($RelativeDirectory) -or
        $RelativeDirectory -eq ".") {

        return $RemoteRoot
    }

    $normalized = $RelativeDirectory.Replace("\", "/").Trim("/")

    return "$RemoteRoot/$normalized"
}

function Get-RemoteAbsoluteDirectory {

    param(
        [string]$RemoteDirectory
    )

    $normalized = $RemoteDirectory.Replace("/", "\").Trim("\")
    $parts = $normalized -split "\\"

    $path = $RemoteHome

    foreach ($part in $parts) {
        if ($part) {
            $path += "/$part"
        }
    }

    return $path
}

# ============================================================
# CREATE REMOTE DIRECTORY
# ============================================================

function New-RemoteDirectory {

    param(
        [string]$RelativeDirectory,
        [string]$Token
    )

    if ([string]::IsNullOrWhiteSpace($RelativeDirectory) -or
        $RelativeDirectory -eq ".") {

        return
    }

    $parts = $RelativeDirectory.Replace("\", "/").Trim("/") -split "/"

    $currentRemoteRelative = ""

    foreach ($part in $parts) {

        if ([string]::IsNullOrWhiteSpace($part)) {
            continue
        }

        if ($currentRemoteRelative) {
            $currentRemoteRelative = "$currentRemoteRelative/$part"
        }
        else {
            $currentRemoteRelative = $part
        }

        $parentRelative = Split-Path $currentRemoteRelative -Parent

        if ($parentRelative -eq "." -or
            [string]::IsNullOrWhiteSpace($parentRelative)) {

            $parentRelative = $RemoteRoot
        }
        else {
            $parentRelative = "$RemoteRoot/" +
                ($parentRelative.Replace("\", "/"))
        }

        $parentAbsolute = Get-RemoteAbsoluteDirectory $parentRelative

        $query = @(
            "cpanel_jsonapi_user=$CpanelUser",
            "cpanel_jsonapi_apiversion=2",
            "cpanel_jsonapi_module=Fileman",
            "cpanel_jsonapi_func=mkdir",
            "path=$([Uri]::EscapeDataString($parentAbsolute))",
            "name=$([Uri]::EscapeDataString($part))",
            "permissions=0755"
        ) -join "&"

        $url = "$Api2Base`?$query"

        # Small delay between mkdir calls to be gentle on the server.
        Start-Sleep -Seconds 2

        try {

            $response = Invoke-CpanelApi -Url $url -Token $Token

            $result = $response.cpanelresult

            if ($null -eq $result) {
                throw "Unexpected mkdir response."
            }

            # Directory may already exist.
            # In that case API2 can report failure even though
            # deployment can continue safely.
            if ($result.event.result -eq 1) {

                if ($VerboseOutput) {
                    Write-Success "Directory ready: $RemoteRoot/$currentRemoteRelative"
                }

            }
            else {

                $reason = $null

                if ($result.data.reason) {
                    $reason = $result.data.reason
                }

                # Ignore "already exists" style responses.
                if ($reason -and
                    $reason -match "exist|already") {

                    if ($VerboseOutput) {
                        Write-Info "Directory already exists: $RemoteRoot/$currentRemoteRelative"
                    }

                }
                else {
                    throw "Could not create directory '$currentRemoteRelative'. $reason"
                }
            }
        }
        catch {
            throw $_
        }
    }
}

# ============================================================
# SHOULD FILE BE SKIPPED? (Whitelist approach)
# ============================================================

function Should-SkipFile {

    param(
        [System.IO.FileInfo]$File
    )

    # Never deploy deployment scripts, manifest, env files or git metadata.
    if ($File.Name -eq ".deploy-manifest.json" -or
        $File.Name -like ".env*" -or
        $File.Name -eq "deploy.ps1" -or
        $File.Name -eq "deploy.bat" -or
        $File.Name -eq ".gitignore") {
        return $true
    }

    # Allow specific root files like .htaccess.
    if ($AllowedRootFiles -contains $File.Name) {
        return $false
    }

    # Only allow files with whitelisted extensions.
    $ext = $File.Extension.ToLower()

    if ([string]::IsNullOrEmpty($ext)) {
        # Files with no extension are never deployed.
        return $true
    }

    if ($AllowedExtensions -contains $ext) {
        return $false
    }

    # Everything else is blocked.
    return $true
}

# ============================================================
# GET WEBSITE FILES
# ============================================================

function Get-WebsiteFiles {

    Write-Section "Scanning website"

    $files = Get-ChildItem `
        -LiteralPath $LocalRoot `
        -File `
        -Recurse `
        -Force `
        -ErrorAction Stop

    $selected = New-Object System.Collections.Generic.List[object]
    $skipped = 0

    foreach ($file in $files) {

        # Determine relative path.
        $relative = $file.FullName.Substring(
            $LocalRoot.Length
        ).TrimStart("\", "/")

        # Check path components for excluded directories.
        $components = $relative.Replace("\", "/") -split "/"

        $skipDirectory = $false

        foreach ($component in $components) {

            if ($ExcludedDirectories -contains $component) {
                $skipDirectory = $true
                break
            }
        }

        if ($skipDirectory) {
            $skipped++
            continue
        }

        if (Should-SkipFile $file) {
            $skipped++
            continue
        }

        $selected.Add(
            [PSCustomObject]@{
                LocalFile    = $file
                RelativePath = $relative.Replace("\", "/")
                RelativeDir  = Split-Path $relative -Parent
            }
        )
    }

    $totalBytes = ($selected | ForEach-Object {
        [int64]$_.LocalFile.Length
    } | Measure-Object -Sum).Sum

    if ($null -eq $totalBytes) {
        $totalBytes = 0
    }

    Write-Success "Website scan complete."
    Write-Host ""
    Write-Host "  Total files     : $($selected.Count)"
    Write-Host "  Files skipped   : $skipped"
    Write-Host "  Total size      : $([math]::Round($totalBytes / 1MB, 2)) MB"

    return $selected
}

# ============================================================
# INCREMENTAL DEPLOY — MANIFEST FUNCTIONS
# ============================================================

function Get-DeployManifest {

    if (-not (Test-Path -LiteralPath $ManifestFile)) {
        return @{}
    }

    try {
        $json = Get-Content -LiteralPath $ManifestFile -Raw |
            ConvertFrom-Json

        $manifest = @{}

        $json.PSObject.Properties | ForEach-Object {
            $manifest[$_.Name] = $_.Value
        }

        return $manifest
    }
    catch {
        Write-WarningMessage "Could not read manifest. Deploying all files."
        return @{}
    }
}

function Save-DeployManifest {

    param(
        [array]$DeployedFiles,
        [hashtable]$PreviousManifest
    )

    # Start with previous manifest and update/add deployed files.
    $manifest = @{}

    foreach ($key in $PreviousManifest.Keys) {
        $manifest[$key] = $PreviousManifest[$key]
    }

    foreach ($item in $DeployedFiles) {

        $hash = (Get-FileHash `
            -LiteralPath $item.LocalFile.FullName `
            -Algorithm SHA256
        ).Hash

        $manifest[$item.RelativePath] = $hash
    }

    $manifest | ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath $ManifestFile -Encoding UTF8
}

function Get-ChangedFiles {

    param(
        [array]$AllFiles
    )

    if ($Force) {
        Write-Info "Force mode: deploying ALL files."
        return $AllFiles
    }

    $manifest = Get-DeployManifest

    if ($manifest.Count -eq 0) {
        Write-Info "No previous deployment manifest found. Deploying all files."
        return $AllFiles
    }

    Write-Info "Comparing files against last deployment..."

    $changed = [System.Collections.ArrayList]::new()
    $unchanged = 0

    foreach ($item in $AllFiles) {

        $currentHash = (Get-FileHash `
            -LiteralPath $item.LocalFile.FullName `
            -Algorithm SHA256
        ).Hash

        $previousHash = $manifest[$item.RelativePath]

        if ($currentHash -ne $previousHash) {
            [void]$changed.Add($item)
        }
        else {
            $unchanged++
        }
    }

    Write-Host ""
    Write-Host "  Changed files   : $($changed.Count)" -ForegroundColor Yellow
    Write-Host "  Unchanged files : $unchanged" -ForegroundColor DarkGray

    if ($changed.Count -eq 0) {
        return @()
    }

    return @($changed.ToArray())
}

# ============================================================
# GET REQUIRED DIRECTORIES
# ============================================================

function Get-RequiredDirectories {

    param(
        [array]$Files
    )

    $directories = @{}

    foreach ($item in $Files) {

        $relativeDir = $item.RelativeDir

        if ([string]::IsNullOrWhiteSpace($relativeDir) -or
            $relativeDir -eq ".") {

            continue
        }

        $parts = $relativeDir.Replace("\", "/") -split "/"

        $current = ""

        foreach ($part in $parts) {

            if ([string]::IsNullOrWhiteSpace($part)) {
                continue
            }

            if ($current) {
                $current = "$current/$part"
            }
            else {
                $current = $part
            }

            $directories[$current] = $true
        }
    }

    return @(
        $directories.Keys |
        Sort-Object {
            ($_ -split "/").Count
        }
    )
}

# ============================================================
# UPLOAD BATCH (uses curl for multipart file upload)
# ============================================================

function Upload-Batch {

    param(
        [array]$Batch,
        [string]$RemoteDirectory,
        [string]$Token
    )

    $lastError = ""

    for ($uploadAttempt = 1; $uploadAttempt -le $MaxRetries; $uploadAttempt++) {

        try {

            $curlArgs = New-Object System.Collections.Generic.List[string]
            $curlArgs.Add("-k")
            $curlArgs.Add("-s")
            $curlArgs.Add("--connect-timeout")
            $curlArgs.Add("$ConnectTimeout")
            $curlArgs.Add("--max-time")
            $curlArgs.Add("$RequestTimeout")
            $curlArgs.Add("-H")
            $curlArgs.Add("Authorization: cpanel ${CpanelUser}:$Token")
            $curlArgs.Add("-F")
            $curlArgs.Add("dir=$RemoteDirectory")
            $curlArgs.Add("-F")
            $curlArgs.Add("overwrite=1")

            $index = 0
            foreach ($item in $Batch) {
                $curlArgs.Add("-F")
                $curlArgs.Add("file-$index=@$($item.LocalFile.FullName)")
                $index++
            }

            $curlArgs.Add("$UapiBase/Fileman/upload_files")

            $rawResponse = & curl.exe @curlArgs

            if ([string]::IsNullOrWhiteSpace($rawResponse)) {
                throw "cPanel returned empty response for '$RemoteDirectory'."
            }

            $response = $rawResponse | ConvertFrom-Json

            # ---- Process response ----

            if ($response.status -ne 1) {

                $message = ""

                if ($response.errors) {
                    $message = ($response.errors -join "; ")
                }

                throw "Upload request failed for '$RemoteDirectory'. $message"
            }

            if ($null -eq $response.data) {
                throw "Upload returned no data for '$RemoteDirectory'."
            }

            $succeeded = 0
            $failed = 0

            if ($response.data.succeeded) {
                $succeeded = [int]$response.data.succeeded
            }

            if ($response.data.failed) {
                $failed = [int]$response.data.failed
            }

            if ($failed -gt 0) {

                $details = ""

                if ($response.data.uploads) {

                    $failedUploads = @(
                        $response.data.uploads |
                        Where-Object { $_.status -ne 1 }
                    )

                    foreach ($failure in $failedUploads) {
                        $details += "`n    $($failure.file): $($failure.reason)"
                    }
                }

                throw "One or more files failed in '$RemoteDirectory'.$details"
            }

            return $succeeded
        }
        catch {

            $lastError = $_.Exception.Message

            if ($uploadAttempt -lt $MaxRetries) {
                $backoff = $uploadAttempt * 3
                Write-WarningMessage "Upload failed (attempt $uploadAttempt/$MaxRetries): $lastError"
                Write-WarningMessage "Retrying in ${backoff}s..."
                Start-Sleep -Seconds $backoff
            }
        }
    }

    throw "Upload failed after $MaxRetries attempts for '$RemoteDirectory'.`n$lastError"
}

# ============================================================
# DEPLOY FILES
# ============================================================

function Deploy-Website {

    param(
        [array]$Files,
        [string]$Token
    )

    Write-Section "Preparing deployment"

    if ($DryRun) {

        Write-WarningMessage "DRY RUN enabled."
        Write-Host "No files will be uploaded."
        Write-Host ""

        foreach ($item in $Files) {
            Write-Host "  $($item.RelativePath)"
        }

        return
    }

    # --------------------------------------------------------
    # Create required directories
    # --------------------------------------------------------

    $directories = Get-RequiredDirectories -Files $Files

    Write-Info "Required remote directories: $($directories.Count)"

    foreach ($directory in $directories) {

        Write-Host "  Checking: $RemoteRoot/$directory"

        New-RemoteDirectory `
            -RelativeDirectory $directory `
            -Token $Token
    }

    # --------------------------------------------------------
    # Group files by remote directory
    # --------------------------------------------------------

    $groups = $Files | Group-Object RelativeDir

    $totalFiles = $Files.Count
    $completed = 0
    $failedFiles = 0

    $startTime = Get-Date

    Write-Section "Uploading website"

    foreach ($group in $groups) {

        $relativeDir = $group.Name

        if ([string]::IsNullOrWhiteSpace($relativeDir) -or
            $relativeDir -eq ".") {

            $remoteDirectory = $RemoteRoot
        }
        else {

            $remoteDirectory = Get-RemoteDirectory $relativeDir
        }

        $groupFiles = @($group.Group)

        # Split into batches.
        for ($offset = 0;
             $offset -lt $groupFiles.Count;
             $offset += $BatchSize) {

            $end = [Math]::Min(
                $offset + $BatchSize - 1,
                $groupFiles.Count - 1
            )

            $batch = @(
                $groupFiles[$offset..$end]
            )

            $batchStart = $completed + 1
            $batchEnd = $completed + $batch.Count

            # Delay between batches to avoid overwhelming the server.
            if ($completed -gt 0) {
                Start-Sleep -Seconds 2
            }

            Write-Host ""
            Write-Host "[$batchStart-$batchEnd / $totalFiles] " `
                -ForegroundColor Cyan -NoNewline

            Write-Host "$remoteDirectory"

            try {

                $uploaded = Upload-Batch `
                    -Batch $batch `
                    -RemoteDirectory $remoteDirectory `
                    -Token $Token

                $completed += $uploaded

                $percent = [Math]::Round(
                    ($completed / $totalFiles) * 100
                )

                $elapsed = (Get-Date) - $startTime

                Write-Progress `
                    -Activity "Deploying website" `
                    -Status "$completed / $totalFiles files" `
                    -PercentComplete $percent

                Write-Success `
                    "$uploaded file(s) uploaded | $percent% complete"
            }
            catch {

                $failedFiles += $batch.Count

                Write-Failure $_.Exception.Message

                Write-WarningMessage "Retrying this batch individually..."

                foreach ($item in $batch) {

                    try {

                        $singleUploaded = Upload-Batch `
                            -Batch @($item) `
                            -RemoteDirectory $remoteDirectory `
                            -Token $Token

                        $completed += $singleUploaded

                        Write-Success `
                            "$($item.RelativePath)"
                    }
                    catch {

                        Write-Failure `
                            "$($item.RelativePath) -> $($_.Exception.Message)"
                    }
                }
            }
        }
    }

    Write-Progress `
        -Activity "Deploying website" `
        -Completed
}

# ============================================================
# MAIN
# ============================================================

$Token = $null

try {

    Write-Host ""
    Write-Host "============================================================"
    Write-Host "               AIHC 2027 WEBSITE DEPLOYER"
    Write-Host "============================================================"
    Write-Host ""
    Write-Host "Local : $LocalRoot"
    Write-Host "Remote: $RemoteRoot"
    Write-Host "Host  : $CpanelHost"
    Write-Host ""

    # Make sure website folder exists.
    if (-not (Test-Path -LiteralPath $LocalRoot)) {
        throw "Local website directory does not exist: $LocalRoot"
    }

    $Token = Get-ApiToken

    if ([string]::IsNullOrWhiteSpace($Token)) {
        throw "API token cannot be empty."
    }

    Test-CpanelConnection -Token $Token

    $allFiles = @(Get-WebsiteFiles)

    if ($allFiles.Count -eq 0) {
        throw "No website files were found to deploy."
    }

    # Filter to only changed files (incremental deploy).
    $files = @(Get-ChangedFiles -AllFiles $allFiles)

    if ($files.Count -eq 0) {
        Write-Host ""
        Write-Success "Nothing to deploy -- all files are up to date!"
        Write-Host "Use -Force to redeploy everything." -ForegroundColor DarkGray
        Write-Host ""
        exit 0
    }

    $deployBytes = ($files | ForEach-Object {
        [int64]$_.LocalFile.Length
    } | Measure-Object -Sum).Sum

    if ($null -eq $deployBytes) { $deployBytes = 0 }

    if ($DryRun) {
        Deploy-Website -Files $files -Token $Token
    }
    else {

        Write-Section "Deployment confirmation"

        Write-Host "You are about to deploy:"
        Write-Host ""
        $sizeLabel = "$([math]::Round($deployBytes / 1MB, 2)) MB"
        Write-Host "  $($files.Count) file(s) ($sizeLabel)"
        Write-Host "  to: https://$CpanelHost/"

        if (-not $Force -and $files.Count -lt $allFiles.Count) {
            Write-Host ""
            Write-Host "  (incremental -- only changed files)" -ForegroundColor DarkGray
        }

        Write-Host ""

        if (-not $Yes) {
            $confirmation = Read-Host "Type DEPLOY to continue"

            if ($confirmation -cne "DEPLOY") {
                Write-WarningMessage "Deployment cancelled."
                exit 0
            }
        } else {
            Write-Info "Automatic confirmation (-Yes) passed. Proceeding with deployment..."
        }

        Deploy-Website `
            -Files $files `
            -Token $Token
    }

    # Save manifest after successful deployment.
    if (-not $DryRun) {
        $previousManifest = Get-DeployManifest
        Save-DeployManifest -DeployedFiles $allFiles -PreviousManifest $previousManifest
        Write-Info "Deployment manifest saved."
    }

    Write-Section "Deployment finished"

    Write-Success "Deployment process completed successfully!"
    Write-Host ""
    Write-Host "Live Website:"
    Write-Host "https://$CpanelHost/" -ForegroundColor Cyan
    Write-Host ""

}
catch {

    Write-Host ""
    Write-Section "DEPLOYMENT FAILED"

    Write-Failure $_.Exception.Message
    if ($_.ScriptStackTrace) {
        Write-Host $_.ScriptStackTrace -ForegroundColor DarkRed
    }

    Write-Host ""
    Write-WarningMessage "No automatic remote deletion was performed."
    Write-Host ""

    exit 1
}
finally {

    # Remove the token from the PowerShell variable.
    $Token = $null

    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
}
