<#
.SYNOPSIS
Updates the SHA-256 values that the bootstrap scripts use to verify the files they download from this repository.

.DESCRIPTION
The scripts of this repository download each other and run with high privileges, so every download is checked against a SHA-256 that
is recorded in the script that downloads it:

  bootstrap.ps1             records the SHA-256 of bootstrap-nestedlabs.ps1
  bootstrap-nestedlabs.ps1  records the SHA-256 of labdeploy.ps1 and of router-userdata.yaml

When one of these files changes, the value recorded for it is out of date, and the bootstrap stops (on purpose) instead of running a file
it does not know. Run this script after every change to labdeploy.ps1, router-userdata.yaml or bootstrap-nestedlabs.ps1, and commit the
result together with that change.

.PARAMETER Check
Nothing is written. The script fails when a recorded SHA-256 is out of date.

.EXAMPLE
./scripts/Update-ScriptHashes.ps1

.EXAMPLE
./scripts/Update-ScriptHashes.ps1 -Check
#>
[CmdletBinding()]
param (
    [Parameter()]
    [switch] $Check
)

$ErrorActionPreference = "Stop"

$labDeployScript = Join-Path $PSScriptRoot "labdeploy.ps1"
$routerUserData = Join-Path $PSScriptRoot "router-userdata.yaml"
$nestedLabsBootstrapScript = Join-Path $PSScriptRoot "bootstrap-nestedlabs.ps1"
$bootstrapScript = Join-Path $PSScriptRoot "bootstrap.ps1"

$script:outOfDate = $false

function Set-RecordedSha256 {
    param (
        [Parameter(Mandatory = $true)]
        [String] $File,

        [Parameter(Mandatory = $true)]
        [String] $Variable,

        [Parameter(Mandatory = $true)]
        [String] $Sha256
    )

    $text = [System.IO.File]::ReadAllText($File)

    # Only the 64 hex characters between the quotes are replaced, so the rest of the file stays exactly as it was
    $regex = New-Object System.Text.RegularExpressions.Regex(('(?m)^\$' + $Variable + '\s*=\s*"([0-9A-Fa-f]{64})"'))
    $found = $regex.Matches($text)
    if ($found.Count -ne 1) {
        throw "Expected one line that sets `$$Variable in $File but found $($found.Count)."
    }

    $recorded = $found[0].Groups[1]
    $fileName = Split-Path -Leaf $File

    if ($recorded.Value -ceq $Sha256) {
        Write-Host "Up to date: $Variable in $fileName"
        return
    }

    if ($Check) {
        Write-Host "OUT OF DATE: $Variable in $fileName records $($recorded.Value) but the file has $Sha256"
        $script:outOfDate = $true
        return
    }

    $updated = $text.Substring(0, $recorded.Index) + $Sha256 + $text.Substring($recorded.Index + $recorded.Length)
    [System.IO.File]::WriteAllText($File, $updated, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "Updated: $Variable in $fileName"
}

foreach ($file in @($labDeployScript, $routerUserData, $nestedLabsBootstrapScript, $bootstrapScript)) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        throw "'$file' was not found."
    }
}

# The order matters: bootstrap-nestedlabs.ps1 has to be final before its own SHA-256 is recorded in bootstrap.ps1
Set-RecordedSha256 -File $nestedLabsBootstrapScript -Variable "NestedLabScriptSha256" -Sha256 (Get-FileHash -LiteralPath $labDeployScript -Algorithm SHA256).Hash
Set-RecordedSha256 -File $nestedLabsBootstrapScript -Variable "RouterUserDataSha256" -Sha256 (Get-FileHash -LiteralPath $routerUserData -Algorithm SHA256).Hash
Set-RecordedSha256 -File $bootstrapScript -Variable "BootstrapScriptSha256" -Sha256 (Get-FileHash -LiteralPath $nestedLabsBootstrapScript -Algorithm SHA256).Hash

if ($Check -and $script:outOfDate) {
    throw "The recorded SHA-256 values are out of date. Run scripts/Update-ScriptHashes.ps1 and commit the result."
}
