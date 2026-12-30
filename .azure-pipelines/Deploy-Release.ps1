<#
.SYNOPSIS
Installs the apps of a release in a Business Central online environment.

.DESCRIPTION
Uses the Business Central Admin Center API. Installs only what is missing or
older than the release, dependencies first, one app at a time, and stops at the
first failure. Can be run again: apps already installed are skipped.

The app registration needs AdminCenter.ReadWrite.All and must be authorized in
the customer's Business Central admin center.

Env variable BC_AUTHCONTEXT: the app registration in AL-Go's AuthContext format,
JSON with ClientID and ClientSecret. Its TenantID is ignored, -TenantId counts.

.PARAMETER ReleaseFolder
Folder with the release zips, <project>-main-Apps|Dependencies-<version>.zip.

.PARAMETER ExcludeAppIds
Apps of the release that are not installed.

.PARAMETER UpgradeDependencies
Also upgrades dependencies that are installed in an older version. Without it
only missing ones are installed.

.PARAMETER ForceSync
Applies destructive schema changes too. Data in removed fields is lost.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $ReleaseFolder,
    [Parameter(Mandatory)] [string] $TenantId,
    [Parameter(Mandatory)] [string] $Environment,
    [Parameter(Mandatory)] [string[]] $Projects,
    [string[]] $ExcludeAppIds = @(),
    [switch] $UpgradeDependencies,
    [switch] $ForceSync,
    [int] $TimeoutMinutes = 50,
    [int] $PollSeconds = 15
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0

$bcUrl = 'https://api.businesscentral.dynamics.com'
$envUrl = "$bcUrl/admin/v2.29/applications/BusinessCentral" +
    "/environments/$Environment"

function Write-Issue([string] $Message) {
    Write-Host "##vso[task.logissue type=warning]$Message"
}

# ADO passes an undefined variable on as the text $(name)
if (-not $env:BC_AUTHCONTEXT -or $env:BC_AUTHCONTEXT -like '$(*') {
    throw 'AuthContext is not set.'
}
# The parser's own error could quote the secret
try { $auth = $env:BC_AUTHCONTEXT | ConvertFrom-Json }
catch { throw 'AuthContext is not valid JSON.' }
$clientId = $auth.PSObject.Properties['ClientID']?.Value
$clientSecret = $auth.PSObject.Properties['ClientSecret']?.Value
if (-not $clientId -or -not $clientSecret) {
    throw 'AuthContext needs ClientID and ClientSecret.'
}
# ADO masks the JSON as a whole only
if ($env:TF_BUILD) {
    Write-Host "##vso[task.setsecret]$clientSecret"
}

$script:token = $null
function Get-AuthHeader {
    # A deployment can outlast a token
    if (-not $script:token -or $script:token.RenewAt -lt (Get-Date)) {
        $response = Invoke-RestMethod -Method Post `
            -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" `
            -Body @{
                grant_type    = 'client_credentials'
                client_id     = $clientId
                client_secret = $clientSecret
                scope         = "$bcUrl/.default"
            }
        $script:token = @{
            Value   = $response.access_token
            RenewAt = (Get-Date).AddSeconds($response.expires_in / 2)
        }
    }
    @{ Authorization = "Bearer $($script:token.Value)" }
}

function Get-Admin([string] $Path) {
    Invoke-RestMethod -Uri "$envUrl$Path" -Headers (Get-AuthHeader) `
        -MaximumRetryCount 4 -RetryIntervalSec 10
}

# Not retried: a request that timed out may have started the installation
function Send-Admin([string] $Path, [hashtable] $Json, [hashtable] $Form) {
    $request = @{
        Method = 'Post'; Uri = "$envUrl$Path"; Headers = Get-AuthHeader
    }
    if ($Form) { $request.Form = $Form }
    else {
        $request.Body = $Json | ConvertTo-Json
        $request.ContentType = 'application/json'
    }
    Invoke-RestMethod @request
}

# Manifest of an .app file: a 40 byte header followed by a zip. $null for
# encrypted AppSource apps.
function Read-Manifest([IO.FileInfo] $File) {
    $bytes = [IO.File]::ReadAllBytes($File.FullName)
    $start = [BitConverter]::ToInt32($bytes, 4)
    try {
        $stream = [IO.MemoryStream]::new($bytes, $start, $bytes.Length - $start)
        $zip = [IO.Compression.ZipArchive]::new($stream)
    }
    catch [IO.InvalidDataException] { return $null }
    $reader = [IO.StreamReader]::new($zip.GetEntry('NavxManifest.xml').Open())
    try { [xml] $reader.ReadToEnd() } finally { $reader.Dispose() }
}

function Read-ReleaseApps {
    $temp = Join-Path ([IO.Path]::GetTempPath()) "release-$([guid]::NewGuid())"
    $zips = @(Get-ChildItem $ReleaseFolder -Filter *.zip)
    $apps = @{}
    $encrypted = @()
    foreach ($type in 'Apps', 'Dependencies') {
        foreach ($project in $Projects) {
            $zip = @($zips | Where-Object Name -Like "$project-main-$type-*.zip")
            if ($zip.Count -ne 1) {
                throw "Expected one $type zip of '$project', found $($zip.Count)."
            }
            $folder = Join-Path $temp $zip[0].BaseName
            Expand-Archive $zip[0].FullName $folder -WhatIf:$false
            foreach ($file in Get-ChildItem $folder -Filter *.app -Recurse) {
                $manifest = Read-Manifest $file
                if (-not $manifest) { $encrypted += $file; continue }
                $app = $manifest.Package.App
                $known = $apps[$app.Id]
                # A project's app is a dependency of the next project
                if ($known -and $known.Version -ge [version] $app.Version) {
                    continue
                }
                $apps[$app.Id] = [pscustomobject]@{
                    Id           = $app.Id
                    Name         = $app.Name
                    Version      = [version] $app.Version
                    File         = $file
                    IsDependency = $known ? $known.IsDependency :
                        ($type -eq 'Dependencies')
                    IsAppSource  = $false
                    Dependencies = @($manifest.SelectNodes(
                            "//*[local-name()='Dependency']"))
                }
            }
        }
    }

    # An encrypted app only tells publisher, name and version, in its file
    # name; the ID comes from the apps that depend on it.
    $references = @($apps.Values.Dependencies)
    foreach ($file in $encrypted) {
        $reference = $references | Where-Object {
            $file.BaseName -like "$($_.Publisher)_$($_.Name)_*"
        } | Select-Object -First 1
        if (-not $reference) { throw "No app depends on $($file.Name)." }
        $version = [version] ($file.BaseName -split '_')[-1]
        $known = $apps[$reference.Id]
        if ($known -and $known.Version -ge $version) { continue }
        $apps[$reference.Id] = [pscustomobject]@{
            Id = $reference.Id; Name = $reference.Name; Version = $version
            File = $null; IsDependency = $true; IsAppSource = $true
            Dependencies = @()
        }
    }

    foreach ($id in $ExcludeAppIds) {
        if ($apps.ContainsKey($id)) {
            Write-Host "Excluded: $($apps[$id].Name)"
            $apps.Remove($id)
        }
        else { Write-Issue "Excluded app $id is not in the release." }
    }
    $apps
}

function Get-InstallOrder([hashtable] $Apps) {
    $done = [Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase)
    $remaining = @($Apps.Values | Sort-Object Name)
    while ($remaining) {
        $ready = @($remaining | Where-Object {
                -not ($_.Dependencies | Where-Object {
                        $Apps.ContainsKey($_.Id) -and -not $done.Contains($_.Id)
                    })
            })
        if (-not $ready) {
            throw "Circular dependency: $($remaining.Name -join ', ')"
        }
        $ready
        $ready | ForEach-Object { [void] $done.Add($_.Id) }
        $remaining = @($remaining | Where-Object { -not $done.Contains($_.Id) })
    }
}

function Wait-Operation($App, $Operation) {
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $final = 'succeeded', 'failed', 'canceled', 'skipped'
    while ($Operation.status -notin $final) {
        if ((Get-Date) -gt $deadline) {
            throw "$($App.Name): still $($Operation.status) after " +
                "$TimeoutMinutes minutes. Business Central continues on its own."
        }
        Start-Sleep -Seconds $PollSeconds
        $response = Get-Admin "/apps/$($App.Id)/operations/$($Operation.id)"
        $Operation = $response.PSObject.Properties['value'] ?
            $response.value[0] : $response
    }
    if ($Operation.status -ne 'succeeded') {
        throw "$($App.Name) $($App.Version): $($Operation.status). " +
            $Operation.PSObject.Properties['errorMessage']?.Value
    }
}

function Install-App($App, [bool] $IsInstalled) {
    if ($App.IsAppSource) {
        # An exact version, so that production gets what was accepted
        $body = @{
            targetVersion                    = "$($App.Version)"
            installOrUpdateNeededDependencies = $true
        }
        if (-not $IsInstalled) { $body.acceptIsvEula = $true }
        $action = $IsInstalled ? 'update' : 'install'
        $operation = Send-Admin "/apps/$($App.Id)/$action" -Json $body
    }
    else {
        $operation = Send-Admin '/apps/pteInstall' -Form @{
            extensionFile      = $App.File
            deploymentSchedule = 'Immediate'
            syncMode           = $ForceSync ? 'ForceSync' : 'Add'
            acceptIsvEula      = 'true'
        }
    }
    Wait-Operation $App $operation
}

$apps = @(Get-InstallOrder (Read-ReleaseApps))

$status = (Get-Admin '').status
if ($status -ne 'Active') { throw "Environment $Environment is '$status'." }
$installed = @{}
# The API returns id, its documentation says appId
foreach ($app in (Get-Admin '/apps').value) {
    $installed[$app.id] = [version] $app.version
}

foreach ($app in $apps) {
    $current = $installed[$app.Id]
    $label = "$($app.Name) $($app.Version)"
    if ($current -eq $app.Version) { Write-Host "Up to date: $label"; continue }
    if ($current -gt $app.Version) {
        $message = "$($app.Name): $current is installed, newer than $($app.Version)."
        # AppSource apps are updated by Microsoft and the customer, too
        if ($app.IsDependency) { Write-Host $message } else { Write-Issue $message }
        continue
    }
    if ($current -and $app.IsDependency -and -not $UpgradeDependencies) {
        Write-Issue "$($app.Name): dependency stays at $current, not $($app.Version)."
        continue
    }
    if ($PSCmdlet.ShouldProcess("$Environment ($TenantId)", "Install $label")) {
        Write-Host "Installing: $label (installed: $($current ?? 'none'))"
        Install-App $app ($null -ne $current)
        Write-Host "Installed: $label"
    }
}
