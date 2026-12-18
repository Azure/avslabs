param (
    [Parameter()]
    # Description: "Group number for the set of nested labs to deploy. Default is 1."
    [ValidateRange(1, 64)]
    [Alias("GroupId")]
    [Int] $GroupNumber = 1,

    [Parameter()]
    # Description: "Number of nested labs to be deployed. Default is 4."
    [ValidateRange(1, 32)]
    [Alias("Labs")]
    [Int] $NumberOfNestedLabs = 4,

    [Parameter()]
    # Description: "Is Azure Government Cloud? Default is false."
    [Alias("IsAzureGovernment")] 
    [switch] $isMAG = $false,

    [Parameter()]
    # Description: "Restart build sequence from this index. Default is 1."
    [Int] $ReStartIndex = 1
)

# constant variables
$TempPath = "C:\temp"
$Logfile = Join-Path $TempPath "bootstrap-nestedlabs.log"
$ConfigurationFile = Join-Path $TempPath "nestedlabs.yml"
$ExtractionPath = Join-Path $TempPath "avs-embedded-labs-auto"
$NestedLabScriptURL = "https://raw.githubusercontent.com/Azure/avslabs/main/scripts/labdeploy.ps1"
$UbuntuOvaURL = "https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.ova"
$UbuntuOvaChecksumURL = "https://cloud-images.ubuntu.com/jammy/current/SHA256SUMS"
$RouterUserDataURL = "https://raw.githubusercontent.com/Azure/avslabs/main/scripts/router-userdata.yaml"

# SHA-256 of the files downloaded from this repository (labdeploy.ps1 runs with the privileges of this task, so it is
# only used when it matches). scripts/Update-ScriptHashes.ps1 rewrites these two lines whenever a file changes.
$NestedLabScriptSha256 = "A68C7CBEA3F3406CE3082C630E21B6226DAC2F269357C8B9EE59F465F03A88B2"
$RouterUserDataSha256 = "6F1C9DA2627670F3D0A9EDE49B39954770E82C9C834497D533374CD846644B03"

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
}

function Protect-Path {
    # Restricts a file or folder to SYSTEM and the local Administrators group and stops it from inheriting the
    # permissions of its parent folder (C:\temp is not guaranteed to be locked down).
    param(
        [Parameter(Mandatory = $true)]
        [String] $Path
    )

    $inheritance = "None"
    if (Test-Path -LiteralPath $Path -PathType Container) {
        $inheritance = "ContainerInherit, ObjectInherit"
    }

    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($rule in @($acl.Access)) {
        [void] $acl.RemoveAccessRule($rule)
    }
    foreach ($sid in @("S-1-5-18", "S-1-5-32-544")) {
        $identity = [System.Security.Principal.SecurityIdentifier]::new($sid)
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($identity, "FullControl", $inheritance, "None", "Allow"))
    }
    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
}

function Save-VerifiedDownload {
    # Downloads a file over HTTPS next to its final location and only moves it into place when its SHA-256 matches the
    # expected value. A file that is already in place is kept only when it matches as well.
    param(
        [Parameter(Mandatory = $true)]
        [String] $Uri,

        [Parameter(Mandatory = $true)]
        [String] $Destination,

        [Parameter(Mandatory = $true)]
        [String] $ExpectedSha256
    )

    if ($Uri -notmatch '^https://') {
        throw "Refusing to download '$Uri': only HTTPS sources are allowed."
    }

    if (Test-Path -LiteralPath $Destination -PathType Leaf) {
        if ((Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash -eq $ExpectedSha256) {
            Write-Log "|--Save-VerifiedDownload - '$Destination' is already in place and matches the expected SHA-256"
            return
        }
        Write-Log "|--Save-VerifiedDownload - '$Destination' does not match the expected SHA-256 and will be downloaded again"
        Remove-Item -LiteralPath $Destination -Force
    }

    $partial = "$Destination.partial"
    if (Test-Path -LiteralPath $partial) {
        Remove-Item -LiteralPath $partial -Force
    }

    Start-BitsTransfer -Source $Uri -Destination $partial -Priority High -ErrorAction Stop

    $actual = (Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash
    if ($actual -ne $ExpectedSha256) {
        Remove-Item -LiteralPath $partial -Force
        throw "SHA-256 mismatch for '$Uri': expected $ExpectedSha256 but received $actual. The download was discarded."
    }

    Move-Item -LiteralPath $partial -Destination $Destination -Force
    Write-Log "|--Save-VerifiedDownload - '$Uri' downloaded and verified"
}

function Get-UbuntuOvaSha256 {
    # Canonical publishes the SHA-256 of every cloud image in SHA256SUMS. It is read over HTTPS from the same site, so it
    # detects corrupted or substituted downloads but it does not replace checking Canonical's GPG signature of that file.
    param(
        [Parameter(Mandatory = $true)]
        [String] $FileName
    )

    $content = (Invoke-WebRequest -Uri $UbuntuOvaChecksumURL -UseBasicParsing -ErrorAction Stop).Content
    if ($content -is [byte[]]) {
        $content = [System.Text.Encoding]::UTF8.GetString($content)
    }

    foreach ($line in ($content -split "\r?\n")) {
        if ($line -match '^([0-9a-fA-F]{64})\s+\*?(.+?)\s*$' -and $Matches[2] -eq $FileName) {
            return $Matches[1].ToUpperInvariant()
        }
    }

    throw "No SHA-256 for '$FileName' was found in $UbuntuOvaChecksumURL."
}

function Get-SevenZipPath {
    # 7-Zip is installed by bootstrap.ps1. Always use the copy in Program Files instead of whatever comes first in PATH.
    foreach ($programFiles in @($env:ProgramW6432, $env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ($programFiles) {
            $candidate = Join-Path $programFiles "7-Zip\7z.exe"
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                return $candidate
            }
        }
    }

    throw "7-Zip was not found in the Program Files folders. Install it (choco install 7zip -y) and run this script again."
}

function Set-PowerCLI {
    #[void] (Set-PowerCLIConfiguration -Scope AllUsers -ParticipateInCEIP $false -Confirm:$false) 
    #[void] (Set-PowerCLIConfiguration -Scope AllUsers -InvalidCertificateAction Ignore -Confirm:$false)
    #[void] (Set-PowerCLIConfiguration -Scope AllUsers -DefaultVIServerMode Single -Confirm:$false)

    [void] (Set-PowerCLIConfiguration -Scope AllUsers -ParticipateInCEIP $false -InvalidCertificateAction Ignore -DefaultVIServerMode Single -Confirm:$false) 
}

#-------------------------------------------------------------------------------------------------------#

function Test-AuthenticationToAVS {

    $output = az login --identity | ConvertFrom-Json

    $statusFeedback = $false

    if ($output) {
        $statusFeedback = $true
    }

    $timeToWait = 5
    $totalTimeWaited = 0
    $maxWaitTime = 360

    while (!$output) {

        Write-Log "|--Test-AuthenticationToAVS - So far AVS Jumpbox VM managed identity does not have contributor permission over AVS"
        Write-Log "|--Test-AuthenticationToAVS - The script will wait for $timeToWait minutes before attempting again (total waited time: $totalTimeWaited minutes)"

        Start-Sleep -Duration (New-TimeSpan -Minutes $timeToWait)
    
        $totalTimeWaited += $timeToWait
    
        $output = az login --identity | ConvertFrom-Json

        if ($output) {
            $statusFeedback = $true
        }

        if ($totalTimeWaited -gt $maxWaitTime) {            
            $statusFeedback = $false
            Write-Log "|--Test-AuthenticationToAVS - Jumpbox VM managed identity could not be assigned on AVS with in $maxWaitTime minutes. Most probably that portion has failed. Please verify manually!"
            Write-Log "|--Test-AuthenticationToAVS - Waited more than $maxWaitTime minutes, but Azure CLI is not able to authenticate to AVS via Jumpbox VM managed identity. Make sure Jumpbox VM has MI and assigned on AVS resource with contributor permission."
            break
        }

    }
    
    if ($statusFeedback) {
        Write-Log "|--Test-AuthenticationToAVS - Waited about $totalTimeWaited minutes until Azure CLI is able to authenticate to AVS via Jumpbox VM MI"
    }

    return $statusFeedback
}

function Test-AvailableDiskSpace {

    $drive = Get-PSDrive C
    $requiredSpace = 15
    $freeSpaceGB = [math]::Round(($drive.Free / 1GB), 2)

    if ($freeSpaceGB -lt $requiredSpace) {
        Write-Log "|--Test-AvailableDiskSpace - C drive has LESS than $requiredSpace GB of free space. Current free space: $freeSpaceGB GB"
        return $false
    }
    else {
        Write-Log "|--Test-AvailableDiskSpace - C drive has MORE than $requiredSpace GB of free space. Current free space: $freeSpaceGB GB"
        return $true
    }
}

function Test-AVSReadiness {
    [void] (az login --identity)
    [void] (az config set extension.use_dynamic_install=yes_without_prompt)

    $resourceGroup = az vmware private-cloud list --query [0].resourceGroup
    $avsPrivateCloud = az vmware private-cloud list --query [0].name

    $statusFeedback = $false

    $avsStatus = az vmware private-cloud show -n $avsPrivateCloud  -g $resourceGroup --query "provisioningState" -o tsv

    if ($avsStatus -match "Succeeded") {
        $statusFeedback = $true 
    }

    $timeToWait = 5
    $totalTimeWaited = 0
    $maxWaitTime = 360

    while ($avsStatus -notmatch "Succeeded") {

        Write-Log "|--Test-AVSReadiness - So far AVS Private Cloud is not in Ready state (i.e. provisioningState != Succeeded)"
        Write-Log "|--Test-AVSReadiness - The script will wait for $timeToWait minutes before attempting again (total waited time: $totalTimeWaited minutes)"

        Start-Sleep -Duration (New-TimeSpan -Minutes $timeToWait)
    
        $totalTimeWaited += $timeToWait
    
        $avsStatus = az vmware private-cloud show -n $avsPrivateCloud  -g $resourceGroup --query "provisioningState"

        if ($avsStatus -match "Succeeded") {
            $statusFeedback = $true 
        }

        if ($totalTimeWaited -gt $maxWaitTime) {            
            $statusFeedback = $false
            Write-Log "|--Test-AVSReadiness - AVS could not reach ready state with in $maxWaitTime minutes. Most probably the deployment has failed. Please verify manually!"
            Write-Log "|--Test-AVSReadiness - Waited more than $maxWaitTime minutes, but AVS Private Cloud is still not in Ready state (i.e. provisioningState != Succeeded). Make sure AVS has been deployed successfully"
            break
        }
    }

    if ($statusFeedback) {
        Write-Log "|--Test-AVSReadiness - Waited about $totalTimeWaited minutes until AVS is in Ready state (i.e. provisioningState = Succeeded)"
    }

    return $statusFeedback
}

function Set-NestedLabRequirement {
    #This script is to needed to run from PowerShell core before running nested lab deployment script

    # Change PowerShell ExecutionPolicy (for this process only, so the machine-wide policy is not weakened)
    Set-ExecutionPolicy -ExecutionPolicy Unrestricted -Scope Process -Force
    
    # Install VCF PowerCLI
    $result = (Get-Module -ListAvailable -Name VCF.PowerCLI) ? $true : (Install-Module VCF.PowerCLI -Repository PSGallery -Scope AllUsers -Force -AllowClobber -ErrorAction Ignore)
    
    # Configure PowerCLI
    Set-PowerCLI
    
    # Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force

    # Start-Sleep -Seconds 30

    # Install YAML PowerShell Module
    $result = (Get-Module -ListAvailable -Name powershell-yaml) ? $true : (Install-Module powershell-yaml -Repository PSGallery -Scope AllUsers -Force -AllowClobber -ErrorAction Ignore)

    # Extra Verification 
    $result = (Get-Module -ListAvailable -Name VCF.PowerCLI) ? $true : $false

    return $result
}

function Set-NestedLabPackage {

    #Setting up Paths
    $ZipPath = Join-Path $TempPath "avs-embedded-labs-auto.zip"
    
    if (Test-Path -LiteralPath $ExtractionPath -PathType Container) {
        Write-Log "|--Set-NestedLabPackage - Directory already exists"
    } else {
        if (Test-Path -LiteralPath $ZipPath -PathType Leaf) {
        
            #Checking if there is enough diskspace before extracting the file
            if (Test-AvailableDiskSpace) {
                #Extracting Lab Package (zip) using 7zip from its installation folder (never from PATH or the current directory)
                Write-Log "|--Set-NestedLabPackage - Extracting '$ZipPath'"
                $null = & (Get-SevenZipPath) x $ZipPath "-o$ExtractionPath"
                if ($LASTEXITCODE -gt 1) {
                    Write-Log "|--Set-NestedLabPackage - 7-Zip failed to extract '$ZipPath' (exit code $LASTEXITCODE)"
                    return $false
                }
            } else {
                Write-Log "|--Set-NestedLabPackage - Unable to extract; no enough disk space"
            }
        }
        else {
            return $false
        }
    }

    if (-not (Test-Path -LiteralPath $ExtractionPath -PathType Container)) {
        return $false
    }

    # Everything in this folder is run with the privileges of this script, so only SYSTEM and administrators may change it
    Protect-Path -Path $ExtractionPath

    #Downloading latest version of labdeploy.ps1 (it is only used when it matches the SHA-256 recorded in this script)
    $NestedLabScriptPath = Join-Path $ExtractionPath $NestedLabScriptURL.Split('/')[-1]
    Save-VerifiedDownload -Uri $NestedLabScriptURL -Destination $NestedLabScriptPath -ExpectedSha256 $NestedLabScriptSha256

    #Downloading Router OVA and Userdata file
    $UbuntuOvaFileName = $UbuntuOvaURL.Split('/')[-1]
    $UbuntuOvaPath = Join-Path $ExtractionPath "Templates" $UbuntuOvaFileName
    [void] (New-Item -ItemType Directory -Path (Split-Path -Parent $UbuntuOvaPath) -Force)
    Save-VerifiedDownload -Uri $UbuntuOvaURL -Destination $UbuntuOvaPath -ExpectedSha256 (Get-UbuntuOvaSha256 -FileName $UbuntuOvaFileName)

    $RouterUserDataPath = Join-Path $ExtractionPath $RouterUserDataURL.Split('/')[-1]
    Save-VerifiedDownload -Uri $RouterUserDataURL -Destination $RouterUserDataPath -ExpectedSha256 $RouterUserDataSha256
    
    return (Test-Path -LiteralPath $ExtractionPath)
}


function Get-NestedLabConfigurationsFromManagedIdentity {
    # This script block grabs AVS credentials and store them in a variable that is required to run the nested lab deployment script.
    # It uses a Managed Identity of the Jumpbox VM that has Contributor access over AVS Private Cloud

    [void] (az config set auto-upgrade.prompt=no)
    [void] (az config set extension.use_dynamic_install=yes_without_prompt)
    [void] (az login --identity)

    $resourceGroup = az vmware private-cloud list --query [0].resourceGroup
    $avsPrivateCloud = az vmware private-cloud list --query [0].name

    $creds = az vmware private-cloud list-admin-credentials -c $avsPrivateCloud  -g $resourceGroup

    $credsString = [system.String]::Join(" ", $creds)
    $credsJson = ConvertFrom-Json $credsString

    $endpoints = az vmware private-cloud show -n $avsPrivateCloud  -g $resourceGroup --query "endpoints"

    $endpointsString = [system.String]::Join(" ", $endpoints)
    $endpointsJson = ConvertFrom-Json $endpointsString

    # labdeploy.ps1 only connects to vCenter and NSX-T when the certificate they present matches these thumbprints
    $thumbprints = az vmware private-cloud show -n $avsPrivateCloud  -g $resourceGroup --query "{vcenter:vcenterCertificateThumbprint, nsxt:nsxtCertificateThumbprint}"

    $thumbprintsString = [system.String]::Join(" ", $thumbprints)
    $thumbprintsJson = ConvertFrom-Json $thumbprintsString

    if ([string]::IsNullOrWhiteSpace($thumbprintsJson.vcenter) -or [string]::IsNullOrWhiteSpace($thumbprintsJson.nsxt)) {
        Write-Log "|--Get-NestedLabConfigurationsFromManagedIdentity - AVS did not report the vCenter and/or NSX-T certificate thumbprint. labdeploy.ps1 will refuse to connect to an endpoint whose certificate this VM does not trust."
    }

    $nsxtURL = $endpointsJson.nsxtManager
    $vcsaURL = $endpointsJson.vcsa

    $vcsaIP = $vcsaURL.Substring(8)
    $vcsaIP = $vcsaIP.Substring(0, $vcsaIP.Length - 1)

    $nsxtIP = $nsxtURL.Substring(8)
    $nsxtIP = $nsxtIP.Substring(0, $nsxtIP.Length - 1)

    $configs = @{"AVSvCenter" = @{"IP" = $vcsaIP; "Username" = $credsJson.vcenterUsername; "Password" = $credsJson.vcenterPassword; "CertificateThumbprint" = $thumbprintsJson.vcenter }; "AVSNSXT" = @{"IP" = $nsxtIP; "Username" = $credsJson.nsxtUsername; "Password" = $credsJson.nsxtPassword; "CertificateThumbprint" = $thumbprintsJson.nsxt } }
    
    Write-Log "|--Get-NestedLabConfigurationsFromManagedIdentity - Grabbed AVS Credentials"
    
    #$configs | ConvertTo-Json

    #Set-Location $ExtractionPath
    #$configs = @{"AVSvCenter" = @{"URL" = $vcsaIP; "Username" = $credsJson.vcenterUsername; "Password" = $credsJson.vcenterPassword }; "AVSNSXT" = @{"Host" = $nsxtIP; "Username" = $credsJson.nsxtUsername; "Password" = $credsJson.nsxtPassword } }
    #ConvertTo-Yaml $configs -OutFile $ExtractionPath\nestedlabs.yml -Force
    ##$configs | Out-File -FilePath .\nestedlabs.yml

    #return (Test-Path $ExtractionPath\nestedlabs.yml)
    return $configs
}

function Set-NestedLabConfigurationsFromYaml {
    # Set a copy of nestedlabs.yml file to the extraction path. If the file does not exist, the function will return false
    #  and script proceed to use the VM managed identity to authenticate to AVS and get AVS credentials.
    if (Test-Path -LiteralPath $ConfigurationFile -PathType Leaf) {
        Write-Log "Building labs without using the System Assigned Managed Identity"

        # The file holds the AVS administrator credentials: create the copy first, restrict it to SYSTEM and administrators
        # and only then write the credentials into it (a plain Copy-Item would inherit the permissions of the folder).
        $destination = Join-Path $ExtractionPath "nestedlabs.yml"
        if (Test-Path -LiteralPath $destination) {
            Remove-Item -LiteralPath $destination -Force
        }
        [System.IO.File]::Open($destination, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None).Dispose()
        Protect-Path -Path $destination
        [System.IO.File]::WriteAllBytes($destination, [System.IO.File]::ReadAllBytes($ConfigurationFile))
    } else {
        Write-Log "No file $ConfigurationFile found. Building labs using the System Assigned Managed Identity."
        return $false
    }
    return $true
}

function Enable-AVSPrivateCloudInternetViaSNAT {
    
    [void] (az login --identity)
    [void] (az config set extension.use_dynamic_install=yes_without_prompt)

    $resourceGroup = az vmware private-cloud list --query [0].resourceGroup
    $avsPrivateCloud = az vmware private-cloud list --query [0].name

    #Get Internet status
    $avsPrivateCloudInternetStatus = az vmware private-cloud show --name $avsPrivateCloud --resource-group $resourceGroup --query internet -o tsv

    $status = $false

    if ( $avsPrivateCloudInternetStatus -match "Enabled" ) {
        Write-Log "|--Enable-AVSPrivateCloudInternetViaSNAT - Internet is enabled on AVS Private Cloud instance: $avsPrivateCloud"
        $status = $true
    }
    elseif ( $avsPrivateCloudInternetStatus -match "Disabled" ) {
        Write-Log "|--Enable-AVSPrivateCloudInternetViaSNAT - Internet is disabled on AVS Private Cloud instance: $avsPrivateCloud"
        Write-Log "|--Enable-AVSPrivateCloudInternetViaSNAT - Enabling Internet on AVS Private Cloud instance: $avsPrivateCloud"
        [void] (az vmware private-cloud update --name $avsPrivateCloud --resource-group $resourceGroup --internet "Enabled")
        $status = $true
    }
    else {
        $status = $false
    }

    return $status
}

<#
function Get-GroupNumber {

    [void] (az login --identity)
    [void] (az config set extension.use_dynamic_install=yes_without_prompt)

    $resourceGroup = az vmware private-cloud list --query [0].resourceGroup

    $middlePartOfRGName = $resourceGroup.Split("-")[1]

    $groupNumber = $middlePartOfRGName -Replace "[^0-9]", ''

    Write-Log "|--Get-GroupNumber - Group Number is $groupNumber"

    return $groupNumber
}
#>

function Build-NestedLab {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [ValidateRange(1, 50)]
        [Alias("GroupId")]
        [Int] $GroupNumber,

        [Parameter(Mandatory)]
        [ValidateRange(1, 32)]
        [Int]
        $NumberOfNestedLabs,
        
        [Parameter()]
        [hashtable]
        $AVSInfo
    )

    # Run labdeploy.ps1 by its absolute path (no Set-Location, nothing resolved from the current directory or PATH) and only
    # when it is exactly the file that was verified after it was downloaded.
    $labDeployScript = Join-Path $ExtractionPath "labdeploy.ps1"
    if ((Get-FileHash -LiteralPath $labDeployScript -Algorithm SHA256).Hash -ne $NestedLabScriptSha256) {
        throw "'$labDeployScript' does not match the expected SHA-256 and will not be run."
    }

    #$groupNumber = Get-GroupNumber

    Set-PowerCLI

    Write-Log "|--Build-NestedLab - Started deploying $NumberOfNestedLabs nested labs for GroupID $GroupNumber"

    for ($i = $ReStartIndex; $i -le $NumberOfNestedLabs; $i++) {
        Write-Log "|--Build-NestedLab - Started building Nested Lab #$i "
        & $labDeployScript -group $GroupNumber -lab $i -automated -AVSInfo $AVSInfo
        Write-Log "|--Build-NestedLab - Done building Nested Lab #$i "
    }
    
    Write-Log "|--Build-NestedLab - Done deploying $NumberOfNestedLabs nested labs for GroupID $GroupNumber"
}

function Complete-NestedLabDeployment {
    $task = Get-ScheduledTask -TaskName "Build Nested Labs" -ErrorAction SilentlyContinue
    if ($null -eq $task) {
        Write-Log "|--Complete-NestedLabDeployment - No Windows Scheduled Task to disable"
        return
    }
    if ($task.State -eq "Ready") {
        Write-Log "|--Complete-NestedLabDeployment - Disabling Windows Scheduled Task"
        Disable-ScheduledTask -TaskName "Build Nested Labs"
    }
}

#-------------------------------------------------------------------------------------------------------#

# Execution:

Write-Log " "
Write-Log "#---===---===---===---===---===---===---===---===---===---===---===---===---===---#"
Write-Log "Starting Execution"

if ($isMAG){
    Write-Log "Setting Cloud to Azure Government Cloud"
    az cloud set --name AzureUsGovernment
}

try {
    Write-Log "Setting basic requirements for labdeploy.ps1 script (i.e.: installing PowerShell modules: VCF.PowerCLI)"
    if (Set-NestedLabRequirement) {
        Write-Log "Extracting nested labs Zip package"
        if (Set-NestedLabPackage) {
            if (Set-NestedLabConfigurationsFromYaml) {
                Build-NestedLab -GroupNumber $GroupNumber -NumberOfNestedLabs $NumberOfNestedLabs
            } else {
                # If there is no YAML configuration file: try to use VM managed identity to authenticate to AVS and get AVS credentials
                Write-Log "Validation authentication to AVS from Jumpbox VM (i.e.: making sure Jumpbox VM managed identity has contributor permission over AVS Private Cloud resource)"
                if (Test-AuthenticationToAVS) {
                    Write-Log "Getting AVS credentials information that is required by labdeploy.ps1 script"
                    $AVSInfo = Get-NestedLabConfigurationsFromManagedIdentity
                    if ($AVSInfo.Count -eq 2) {
                        Write-Log "Checking if AVS provisioning state is 'Succeeded' (i.e. making sure AVS is ready for next steps)"
                        if (Test-AVSReadiness) {
                            Write-Log "Enabling outbound Internet access from AVS which is required by labdeploy.ps1 script"
                            if (Enable-AVSPrivateCloudInternetViaSNAT) {
                                Write-Log "Executing labdeploy.ps1 script for building $NumberOfNestedLabs nested VMware vSphere labs inside AVS Private Cloud"
                                Build-NestedLab -GroupNumber $GroupNumber -NumberOfNestedLabs $NumberOfNestedLabs -AVSInfo $AVSInfo
                            }
                        }
                    }
                }
            }
        }
    }
}
catch {
    # A failed integrity check (or any other terminating error) must end up in the log; the scheduled task stays enabled
    Write-Log "ERROR: $($_.Exception.Message)"
    throw
}

Write-Log "Finalizing execution by disabling Windows Scheduled Task"
Complete-NestedLabDeployment

Write-Log "Concluding Execution"
Write-Log " "
