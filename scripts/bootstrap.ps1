param (
    [Parameter()]
    [ValidateRange(1, 64)]
    [Alias("GroupId")]
    [Int] $GroupNumber = 1,

    [Parameter()]
    [ValidateRange(1, 32)]
    [Alias("Labs")]
    [Int] $NumberOfNestedLabs = 6,

    [Parameter()]
    [Alias("IsAzureGovernment")] 
    [switch] $isMAG = $false,

    [Parameter()]
    [Alias("IsAutomated")] 
    [switch] $automated = $false
)

# constant variables
$TempPath = "C:\temp"
$Logfile = Join-Path $TempPath "bootstrap.log"
$BootstrapScriptURL = "https://raw.githubusercontent.com/Azure/avslabs/main/scripts/bootstrap-nestedlabs.ps1"
$PackageURL = "https://avslabspremium.blob.core.windows.net/vmware-nested-lab/avs-embedded-labs-auto.zip"
$ChocolateyInstallerURL = "https://community.chocolatey.org/install.ps1"
#$NumberOfNestedLabs = 6

# SHA-256 of bootstrap-nestedlabs.ps1, which runs as SYSTEM: it is only used when it matches. bootstrap-nestedlabs.ps1 in turn
# only runs a labdeploy.ps1 that matches the SHA-256 it records. scripts/Update-ScriptHashes.ps1 rewrites this line whenever
# one of those files changes.
$BootstrapScriptSha256 = "22F078F76A79876C67ECAC6023EE480821FD387812BCF5FBC3740FB67DE47DC6"

# Optional pins for downloads that are not versioned in this repository. When a value is set, the download is only used when
# its SHA-256 matches. When it is empty, the download is accepted over HTTPS only and its SHA-256 is written to the log, so it
# can be reviewed and then pinned here.
$PackageSha256 = ""
$ChocolateyInstallerSha256 = ""

# initializing

# clear log file
<#
if (Test-Path $LogFile) {
    Clear-Content $LogFile
}
#>

# auxiliary functions
function Write-Log {
    param(
        [Parameter(Mandatory = $true)]
        [String]$message
    )
    $timeStamp = (Get-Date).toString("yyyy/MM/dd HH:mm:ss")
    $logMessage = "[$timeStamp] $message"
    Add-content $LogFile -value $LogMessage
    if (-not($IsAuto)) {
        Write-Host $logMessage
    }
}

function Initialize-TempDirectory {
    # The temp folder holds scripts that later run as SYSTEM and the lab credentials. A folder created directly under C:\
    # inherits "Authenticated Users: Modify", so any local user could replace those scripts. Only SYSTEM and the local
    # Administrators group may use it, whether the folder is new or already existed.

    if (Test-Path -LiteralPath $TempPath) {
        $item = Get-Item -LiteralPath $TempPath -Force
        if (-not $item.PSIsContainer) {
            throw "$TempPath exists but is not a folder."
        }
        if ($item.Attributes.HasFlag([System.IO.FileAttributes]::ReparsePoint)) {
            throw "$TempPath is a link to another location and cannot be used safely."
        }
    } else {
        [void] (New-Item -Path $TempPath -ItemType Directory -Force)
    }

    $administrators = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-544")
    $system = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-18")

    $acl = Get-Acl -LiteralPath $TempPath
    $acl.SetOwner($administrators)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($rule in @($acl.Access)) {
        [void] $acl.RemoveAccessRule($rule)
    }
    foreach ($sid in @($system, $administrators)) {
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, "FullControl", "ContainerInherit, ObjectInherit", "None", "Allow")))
    }
    Set-Acl -LiteralPath $TempPath -AclObject $acl
}

function Save-VerifiedFile {
    # Downloads a file over HTTPS next to its final location and only moves it into place after its SHA-256 was checked.
    # Without an expected SHA-256 the download is accepted (HTTPS only) and the SHA-256 that was received is written to the log.
    param(
        [Parameter(Mandatory = $true)]
        [String] $Uri,

        [Parameter(Mandatory = $true)]
        [String] $Destination,

        [Parameter()]
        [String] $ExpectedSha256 = "",

        # BITS for large files; Invoke-WebRequest for everything else
        [Parameter()]
        [switch] $UseBits
    )

    if ($Uri -notmatch '^https://') {
        throw "Refusing to download '$Uri': only HTTPS sources are allowed."
    }
    if ($ExpectedSha256 -and ($ExpectedSha256 -notmatch '^[0-9A-Fa-f]{64}\z')) {
        throw "The SHA-256 configured for '$Uri' is not a valid SHA-256 value."
    }

    if (Test-Path -LiteralPath $Destination -PathType Leaf) {
        if (-not $ExpectedSha256) {
            return
        }
        if ((Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash -eq $ExpectedSha256) {
            return
        }
        Write-Log "|--Save-VerifiedFile - '$Destination' does not match the expected SHA-256 and will be downloaded again"
        Remove-Item -LiteralPath $Destination -Force
    }

    $partial = "$Destination.partial"
    if (Test-Path -LiteralPath $partial) {
        Remove-Item -LiteralPath $partial -Force
    }

    if ($UseBits) {
        Start-BitsTransfer -Source $Uri -Destination $partial -Priority High -ErrorAction Stop
    } else {
        $ProgressPreference = "SilentlyContinue"
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072
        Invoke-WebRequest -Uri $Uri -OutFile $partial -UseBasicParsing -ErrorAction Stop
    }

    $actual = (Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash
    if ($ExpectedSha256) {
        if ($actual -ne $ExpectedSha256) {
            Remove-Item -LiteralPath $partial -Force
            throw "SHA-256 mismatch for '$Uri': expected $ExpectedSha256 but received $actual. The download was discarded."
        }
    } else {
        Write-Log "|--Save-VerifiedFile - No SHA-256 is pinned for '$Uri' (HTTPS is the only protection). SHA-256 received: $actual"
    }

    Move-Item -LiteralPath $partial -Destination $Destination -Force
}

function Get-ChocolateyPath {
    $chocolateyRoot = $env:ChocolateyInstall
    if (-not $chocolateyRoot) {
        $chocolateyRoot = Join-Path $env:ProgramData "chocolatey"
    }
    return (Join-Path $chocolateyRoot "bin\choco.exe")
}

function Get-PowerShellCorePath {
    # The scheduled task runs as SYSTEM, so it must start PowerShell 7 from its installation folder instead of whichever
    # PWSH.exe is found first in PATH.
    $programFiles = $env:ProgramW6432
    if (-not $programFiles) {
        $programFiles = $env:ProgramFiles
    }

    $pwshPath = Join-Path $programFiles "PowerShell\7\pwsh.exe"
    if (-not (Test-Path -LiteralPath $pwshPath -PathType Leaf)) {
        throw "PowerShell 7 was not found at '$pwshPath'. Install it (choco install powershell-core -y) and run bootstrap.ps1 again."
    }
    return $pwshPath
}

#-------------------------------------------------------------------------------------------------------#

function Disable-IEESC {

    $AdminKey = "HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\{A509B1A7-37EF-4b3f-8CFC-4F3A74704073}"
    $UserKey = "HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\{A509B1A8-37EF-4b3f-8CFC-4F3A74704073}"
    Set-ItemProperty -Path $AdminKey -Name "IsInstalled" -Value 0
    Set-ItemProperty -Path $UserKey -Name "IsInstalled" -Value 0
    Stop-Process -Name Explorer
    #Write-Host "IE Enhanced Security Configuration (ESC) has been disabled." -ForegroundColor Green
}

function Install-Applications {

    $choco = Get-ChocolateyPath

    if (-not (Test-Path -LiteralPath $choco -PathType Leaf)) {
        # The installer is saved to the (locked-down) temp folder and run from there, instead of being run straight from
        # memory with Invoke-Expression: it is checked against the pinned SHA-256 when there is one, and the exact file that
        # ran stays available for review.
        $installerPath = Join-Path $TempPath "chocolatey-install.ps1"
        if (Test-Path -LiteralPath $installerPath) {
            Remove-Item -LiteralPath $installerPath -Force
        }
        Save-VerifiedFile -Uri $ChocolateyInstallerURL -Destination $installerPath -ExpectedSha256 $ChocolateyInstallerSha256

        Set-ExecutionPolicy Bypass -Scope Process -Force
        & $installerPath

        $choco = Get-ChocolateyPath
        if (-not (Test-Path -LiteralPath $choco -PathType Leaf)) {
            throw "Chocolatey was not installed: '$choco' does not exist."
        }
    }

    foreach ($package in @("powershell-core", "azcopy10", "azure-cli", "7zip")) {
        & $choco install $package -y
        if ($LASTEXITCODE -notin @(0, 1641, 3010)) {
            Write-Log "|--Install-Applications - 'choco install $package' finished with exit code $LASTEXITCODE"
        }
    }
    #choco install VMRC -y

    # Optional
    #choco install vscode -y
    #choco install microsoftazurestorageexplorer -y
    #choco install microsoft-windows-terminal -y

    # Future Use
    #choco upgrade all -y

    #refreshenv

    Write-Log "|--Install-Applications - Used Choco to install: PowerShell-Core, AzCopy, AzCli, 7zip and VMRC"
}

function Get-BootstrapScript {

    $MainBootstrapPackagePath = Join-Path $TempPath "bootstrap.ps1"
    
    # bootstrap.ps1 is the script that is running right now: keep a copy of it (to run the bootstrap again by hand) instead of
    # downloading it from the Internet a second time.
    if (-not $PSCommandPath) {
        Write-Log "|--Get-BootstrapScript - bootstrap.ps1 was not started from a file, so no copy of it is kept in $TempPath"
    } elseif ($PSCommandPath -eq $MainBootstrapPackagePath) {
        Write-Log "|--Get-BootstrapScript - Nested labs bootstrap script 'bootstrap.ps1' already exists"
    } else {
        Write-Log "|--Get-BootstrapScript - Keeping a copy of the running 'bootstrap.ps1' in $TempPath"
        try {
            Copy-Item -LiteralPath $PSCommandPath -Destination $MainBootstrapPackagePath -Force -ErrorAction Stop
        } catch {
            Write-Log "|--Get-BootstrapScript - Could not keep a copy of 'bootstrap.ps1' in ${TempPath}: $($_.Exception.Message)"
        }
    }

    #----------------------------------------------------------------------------------------------------------------------#

    # bootstrap-nestedlabs.ps1 runs as SYSTEM: it is only used when it is exactly the file whose SHA-256 is recorded above
    if ($BootstrapScriptSha256 -notmatch '^[0-9A-Fa-f]{64}\z') {
        throw "No valid SHA-256 is recorded for bootstrap-nestedlabs.ps1, so it will not be downloaded."
    }

    $BootstrapPackagePath = Join-Path $TempPath $BootstrapScriptURL.Split('/')[-1]

    Write-Log "|--Get-BootstrapScript - Downloading nested labs bootstrap script 'bootstrap-nestedlabs.ps1'"
    Save-VerifiedFile -Uri $BootstrapScriptURL -Destination $BootstrapPackagePath -ExpectedSha256 $BootstrapScriptSha256
}

function Set-BootstrapScheduledTask {

    $filePath = Join-Path $TempPath "bootstrap-nestedlabs.ps1"
    
    $scriptParams = "-GroupId " + $GroupNumber + " -Labs " + $NumberOfNestedLabs

    if($isMAG){
        $scriptParams+= " -isMAG"
    }

    $workingDirectory = $TempPath

    $taskName = "Build Nested Labs"

    $taskDescription = "Task for building nested labs inside AVS SDDC"

    $action = New-ScheduledTaskAction -Execute (Get-PowerShellCorePath) -WorkingDirectory $workingDirectory -Argument "-ExecutionPolicy Unrestricted -NonInteractive -NoProfile -WindowStyle Hidden -WorkingDirectory `"$workingDirectory`" -File `"$filePath`" $scriptParams"

    $trigger = New-ScheduledTaskTrigger -AtStartup
    #$trigger = New-ScheduledTaskTrigger -Once -At (get-date).AddMinutes(10) -RandomDelay (New-TimeSpan -Minutes 5)

    $principal = New-ScheduledTaskPrincipal -UserId "S-1-5-18" -RunLevel Highest

    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -DontStopIfGoingOnBatteries -AllowStartIfOnBatteries -Priority 7 -ExecutionTimeLimit $(New-TimeSpan -Hours 24)

    Register-ScheduledTask -Action $action -Trigger $trigger -TaskName $taskName -Description $taskDescription -Principal $principal -Settings $settings -Force
    
    Write-Log "|--Set-BootstrapScheduledTask - bootstrap-nestedlabs.ps1 will be deploying $NumberOfNestedLabs nested labs for group $GroupNumber"

}

function Get-NestedLabPackage {
 
    $ZipPackagePath = Join-Path $TempPath $PackageURL.Split('/')[-1]

    if ((Test-Path -LiteralPath $ZipPackagePath -PathType Leaf) -and -not $PackageSha256) {
        Write-Log "|--Get-NestedLabPackage - Nested labs zip package already exists"
        return $true
    }
    else { 

        try {
            Save-VerifiedFile -Uri $PackageURL -Destination $ZipPackagePath -ExpectedSha256 $PackageSha256 -UseBits
        } catch {
            Write-Log "|--Get-NestedLabPackage - $($_.Exception.Message)"
        }

        if (Test-Path -LiteralPath $ZipPackagePath -PathType Leaf) {
            Write-Log "|--Get-NestedLabPackage - Nested labs zip package downloaded successfully"
            return $true
        }
        else {
            Write-Log "|--Get-NestedLabPackage - Failed to download nested labs zip package. Please run bootstrap.ps1 again to make sure package is downloaded properly before you proceed"
            return $false
        }
    }
}

function Set-Jumpbox {
    Restart-Computer
}


#-------------------------------------------------------------------------------------------------------#

# Execution:

# The temp folder has to exist, and be restricted, before anything (including the log) is written to it
Initialize-TempDirectory

Write-Log " "
Write-Log "#---===---===---===---===---===---===---===---===---===---===---===---===---===---#"
Write-Log "Starting Execution"

try {
    Write-Log "Disabling Internet Explorer Enhanced Security Configuration"
    Disable-IEESC

    Write-Log "Installing essential Apps and Tools (i.e.: PowerShell Core, 7zip, AzCopy, AzCLI, VMRC)"
    Install-Applications

    Write-Log "Downloading bootstrap-nestedlabs.ps1 script"
    Get-BootstrapScript

    # if automated
    if ($automated) {
        Write-Log "Creating a Windows Scheduled Task to register bootstrap-nestedlabs.ps1 script, and trigger it on Jumpbox VM startup"
        Set-BootstrapScheduledTask
    }

    Write-Log "Downloading nested labs Zip package"
    $nestedLabPackageResult = Get-NestedLabPackage
    if ($automated -and $nestedLabPackageResult) {
        Write-Log "Rebooting Jumpbox VM"
        Set-Jumpbox
    } else {
        Write-Host "Lab preparation is not in full automated mode. Next step:"
        Write-Host "  powershell.exe -ExecutionPolicy Unrestricted -File c:\temp\bootstrap-nestedlabs.ps1 -GroupId X -Labs Y"
    }
} catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    throw
}

Write-Log "Concluding Execution"
Write-Log " "
