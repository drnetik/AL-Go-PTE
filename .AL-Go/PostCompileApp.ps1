# Fails the build when a translation is missing or breaks a placeholder/option rule.
# Synced to every project by "Update AL-Go System Files"; change it in the template.
Param(
    [string] $appFilePath,
    [string] $appType,
    [hashtable] $compilationParams
)

$version = '1.11.0'
$appFolder = (Resolve-Path $compilationParams.appProjectFolder).Path

if (-not (Test-Path (Join-Path $appFolder 'Translations'))) {
    Write-Host "$appFolder has no Translations folder, skipping translation check."
    return
}

if (-not (Get-Module XliffSync)) {
    # Outside the workspace, so the build doesn't pick the module up as a folder.
    $tempFolder = Join-Path ([System.IO.Path]::GetTempPath()) ([Guid]::NewGuid().ToString())
    New-Item -ItemType Directory -Path $tempFolder | Out-Null
    $zip = Join-Path $tempFolder 'xliffsync.zip'
    Invoke-WebRequest -UseBasicParsing -OutFile $zip `
        -Uri "https://github.com/drnetik/ps-xliff-sync/archive/refs/tags/$version.zip"
    Expand-Archive -Path $zip -DestinationPath $tempFolder
    Import-Module (Join-Path $tempFolder "ps-xliff-sync-$version/XliffSync/XliffSync.psd1")
}

Test-BcAppXliffTranslations `
    -buildProjectFolder (Split-Path $appFolder -Parent) `
    -appFolders @(Split-Path $appFolder -Leaf) `
    -translationRules @('OptionMemberCount', 'OptionLeadingSpaces', 'Placeholders') `
    -ErrorSeverity 'error' `
    -printProblems `
    -printUnitsWithErrors
