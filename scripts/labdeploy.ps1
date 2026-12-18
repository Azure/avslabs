# Credits to:
# William Lam
# Roberto Canton & Husam Hilal & Ludovic Rivallain
# Website: https://aka.ms/AVSLabs

param (
    # Description: "Group number for the set of nested labs to deploy."
    [Parameter(Mandatory)]
    [ValidateRange(1, 50)]
    [Alias("GroupNumber")]
    [Int] $group,
    
    # Description: "Number of nested labs to be deployed."
    [Parameter(Mandatory)]
    [ValidateRange(1, 50)]
    [Alias("LabNumber")]
    [Int] $lab,

    # Description: "Is deployment in fully automated mode. Default to $false."
    [Parameter()]
    [Alias("IsAutomated")] 
    [switch] $automated = $false,

    # Description: "AVS configuration hashtable."
    [Parameter()]
    [Alias("Credentials")] 
    [hashtable] $AVSInfo,

    # Description: "Password for the nested lab (VCSA SSO/root, nested ESXi root, NFS and router VMs) as a SecureString.
    #  A random password is generated and saved to a protected credentials file when omitted."
    [Parameter()]
    [securestring] $LabPassword
)
#Examples:
# labdeploy.ps1 -group 1 -lab 1
# labdeploy.ps1 -group 1 -lab 2 -automated
# labdeploy.ps1 -group 1 -lab 2 -automated -AVSInfo $AVSInfo
# labdeploy.ps1 -group 1 -lab 2 -LabPassword (Read-Host -AsSecureString "Lab password")

$ErrorActionPreference = "Stop"
$timeStamp = Get-Date -Format "MM-dd-yyyy_hh:mm:ss"
$timeStamp = $timeStamp.replace(':', '.')

# Local Directory Information: always the folder this script lives in (never a PATH or current-directory lookup),
# so templates, configuration and logs cannot be picked up from or written to an unrelated working directory.
$mypath = $PSScriptRoot
if ([string]::IsNullOrEmpty($mypath)) {
    $mypath = (Get-Location).ProviderPath
}
$verboseLogFile = Join-Path $mypath "nested-lab-${group}-${lab}-${timeStamp}.log"
function Write-Log {
    param(
        [Parameter(Mandatory = $true)]
        [String]$message
    )

    $timeStamp = Get-Date -Format "MM-dd-yyyy_hh:mm:ss"

    Write-Host -NoNewline -ForegroundColor White "[$timestamp]"
    Write-Host -ForegroundColor Green " $message"
    $logMessage = "[$timeStamp] $message"
    $logMessage | Out-File -Force -LiteralPath $verboseLogFile -Append
}

#region AvsLab.SecurityHelpers
# Self-contained on purpose: the script is downloaded and run on its own, so these helpers cannot live in a shared module.
# They validate the AVS endpoints read from the configuration, pin their TLS certificates and build the REST client.

function ConvertTo-PlainText {
    param(
        [Parameter(Mandatory)]
        [securestring] $SecureString
    )

    [System.Net.NetworkCredential]::new('', $SecureString).Password
}

function New-LabCredential {
    # nestedlabs.yml and the -AVSInfo hashtable deliver passwords as plain text by design. Wrap them in a PSCredential
    # straight away so the connection code only handles the protected form.
    param(
        [Parameter(Mandatory)]
        [string] $UserName,

        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyString()]
        [string] $Password,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ([string]::IsNullOrEmpty($Password)) {
        throw "$Name is missing."
    }
    [pscredential]::new($UserName, (ConvertTo-SecureString -String $Password -AsPlainText -Force))
}

function Assert-SafeHost {
    # Accepts only a dotted-quad IPv4 address or a fully qualified DNS name: no scheme, port, path, user info or
    # whitespace, and no loopback, link-local, multicast or reserved targets. A tampered configuration therefore cannot
    # point the credentials at an arbitrary URL or at the local machine.
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyString()]
        [string] $Value,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        throw "$Name is missing. Enter only a host name or IPv4 address (no https:// or slashes)."
    }

    $octet = '(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)'
    $label = '[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?'

    if ($Value -match "^$octet(?:\.$octet){3}\z") {
        $parts = $Value.Split('.')
        $first = [int]$parts[0]
        $second = [int]$parts[1]
        if ($first -eq 0 -or $first -eq 127 -or $first -ge 224 -or ($first -eq 169 -and $second -eq 254)) {
            throw "$Name '$Value' is not a usable management address."
        }
        return
    }

    $isDnsName = ($Value.Length -le 253) -and
    ($Value -match "^$label(?:\.$label)+\z") -and
    ($Value -match '\.(?:[A-Za-z]{2,63}|xn--[A-Za-z0-9-]{1,59})\z')
    if (-not $isDnsName -or $Value -match '(^|\.)localhost\z') {
        throw "$Name '$Value' must be an IPv4 address or a fully qualified host name (no https://, port, path or credentials)."
    }
}

function Assert-SafeUserName {
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyString()]
        [string] $Value,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($Value -notmatch '^[A-Za-z0-9._@\\-]{1,128}\z') {
        throw "$Name is missing or contains characters that are not allowed in a user name."
    }
}

function ConvertTo-CertificateThumbprint {
    # Accepts a SHA-1 (40 hex) or SHA-256 (64 hex) thumbprint, with or without ':' '-' or spaces.
    # An empty value means "no pin": the endpoint must then present a certificate this computer already trusts.
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyString()]
        [string] $Value,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return ''
    }

    $normalized = ($Value -replace '[\s:-]', '').ToUpperInvariant()
    if ($normalized -notmatch '^(?:[0-9A-F]{40}|[0-9A-F]{64})\z') {
        throw "$Name must be a SHA-1 (40 hex characters) or SHA-256 (64 hex characters) certificate thumbprint."
    }
    $normalized
}

function Get-AvsEndpoint {
    # Validates one section (AVSvCenter or AVSNSXT) of nestedlabs.yml / -AVSInfo.
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        $Section,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $address = [string]$Section.IP
    $userName = [string]$Section.Username
    Assert-SafeHost -Value $address -Name "$Name.IP"
    Assert-SafeUserName -Value $userName -Name "$Name.Username"

    [pscustomobject]@{
        Host       = $address
        UserName   = $userName
        Credential = New-LabCredential -UserName $userName -Password ([string]$Section.Password) -Name "$Name.Password"
        Thumbprint = ConvertTo-CertificateThumbprint -Value ([string]$Section.CertificateThumbprint) -Name "$Name.CertificateThumbprint"
    }
}

function Assert-NsxtObjectId {
    # NSX-T object IDs end up inside REST paths, so they must be plain identifiers.
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyString()]
        [string] $Value,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($Value -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*\z') {
        throw "Unexpected NSX-T $Name '$Value'."
    }
}

if (-not ('AvsLabCertPin' -as [type])) {
    # Compiled helper: TLS validation callbacks run on .NET thread-pool threads, which a PowerShell script block cannot
    # serve reliably. With a pin only the exact certificate is accepted; without one the normal chain validation applies.
    # There is deliberately no "accept any certificate" path.
    Add-Type -TypeDefinition @'
using System;
using System.Net.Http;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;

public static class AvsLabCertPin
{
    private static bool IsTrusted(X509Certificate certificate, SslPolicyErrors errors, string pin)
    {
        if (certificate == null)
        {
            return false;
        }
        if (string.IsNullOrEmpty(pin))
        {
            return errors == SslPolicyErrors.None;
        }
        return string.Equals(Thumbprint(certificate, pin.Length), pin, StringComparison.OrdinalIgnoreCase);
    }

    private static string Thumbprint(X509Certificate certificate, int hexLength)
    {
        if (hexLength == 64)
        {
            using (SHA256 sha = SHA256.Create())
            {
                return BitConverter.ToString(sha.ComputeHash(certificate.GetRawCertData())).Replace("-", string.Empty);
            }
        }
        return certificate.GetCertHashString();
    }

    public static HttpClient CreateClient(string pin, int timeoutSeconds)
    {
        HttpClientHandler handler = new HttpClientHandler();
        handler.AllowAutoRedirect = false;
        handler.ServerCertificateCustomValidationCallback = delegate (HttpRequestMessage request, X509Certificate2 certificate, X509Chain chain, SslPolicyErrors errors)
        {
            return IsTrusted(certificate, errors, pin);
        };
        HttpClient client = new HttpClient(handler);
        client.Timeout = TimeSpan.FromSeconds(timeoutSeconds);
        return client;
    }

    public static string Verify(string host, int port, string pin, int timeoutMilliseconds)
    {
        string presented = string.Empty;
        int hexLength = string.IsNullOrEmpty(pin) ? 40 : pin.Length;

        using (TcpClient tcp = new TcpClient())
        {
            tcp.ReceiveTimeout = timeoutMilliseconds;
            tcp.SendTimeout = timeoutMilliseconds;

            bool connected;
            try
            {
                connected = tcp.ConnectAsync(host, port).Wait(timeoutMilliseconds);
            }
            catch (AggregateException ex)
            {
                throw new InvalidOperationException("Unable to connect to " + host + ":" + port + " - " + ex.GetBaseException().Message);
            }
            if (!connected)
            {
                throw new TimeoutException("Timed out connecting to " + host + ":" + port + ".");
            }

            RemoteCertificateValidationCallback callback = delegate (object sender, X509Certificate certificate, X509Chain chain, SslPolicyErrors errors)
            {
                if (certificate != null)
                {
                    presented = Thumbprint(certificate, hexLength);
                }
                return IsTrusted(certificate, errors, pin);
            };

            using (SslStream ssl = new SslStream(tcp.GetStream(), false, callback))
            {
                try
                {
                    ssl.AuthenticateAsClient(host);
                }
                catch (AuthenticationException)
                {
                    if (string.IsNullOrEmpty(pin))
                    {
                        throw new InvalidOperationException("The TLS certificate presented by " + host + ":" + port + " (thumbprint " + presented + ") is not trusted by this computer and no CertificateThumbprint is configured.");
                    }
                    throw new InvalidOperationException("The TLS certificate presented by " + host + ":" + port + " has thumbprint " + presented + ", which does not match the configured thumbprint " + pin + ".");
                }
            }
        }
        return presented;
    }
}
'@
}

function Assert-EndpointCertificate {
    # Fails unless the endpoint presents the pinned certificate (or, without a pin, a certificate this computer trusts).
    # PowerCLI cannot pin a certificate itself, so this check runs immediately before every PowerCLI connection.
    param(
        [Parameter(Mandatory)]
        [string] $Server,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Thumbprint,

        [Parameter(Mandatory)]
        [string] $Name
    )

    try {
        $presented = [AvsLabCertPin]::Verify($Server, 443, $Thumbprint, 15000)
    }
    catch {
        $reason = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
        throw ("Unable to verify the TLS certificate of $Name ($Server). $reason " +
            "Set CertificateThumbprint for this endpoint in nestedlabs.yml (or the -AVSInfo hashtable). " +
            "Get it with: az vmware private-cloud show -g <resource-group> -n <private-cloud> --query ""{vcenter:vcenterCertificateThumbprint, nsxt:nsxtCertificateThumbprint}""")
    }
    Write-Log "Verified the TLS certificate of $Name ($Server), thumbprint $presented"
}

function Invoke-NsxtRequest {
    # NSX-T Policy API call over a client that only accepts the pinned certificate.
    # Requires $script:NsxtHost, $script:NsxtCredential and $script:NsxtThumbprint to be set by the calling script.
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'PUT', 'PATCH', 'DELETE')]
        [string] $Method,

        [Parameter(Mandatory)]
        [string] $Path,

        [string] $Body,

        [switch] $AllowHttpError
    )

    if ($Path -notmatch '^/policy/api/v1/[A-Za-z0-9/_.-]+\z' -or $Path -match '(^|/)\.\.?(/|\z)') {
        throw "Refusing to call unexpected NSX-T path '$Path'."
    }

    $plainPassword = ConvertTo-PlainText $script:NsxtCredential.Password
    $token = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("$($script:NsxtCredential.UserName):$plainPassword"))
    $plainPassword = $null

    $client = [AvsLabCertPin]::CreateClient($script:NsxtThumbprint, 120)
    $request = $null
    try {
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), "https://$($script:NsxtHost)$Path")
        $request.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Basic', $token)
        if ($PSBoundParameters.ContainsKey('Body')) {
            $request.Content = [System.Net.Http.StringContent]::new($Body, [System.Text.Encoding]::UTF8, 'application/json')
        }

        try {
            $response = $client.SendAsync($request).GetAwaiter().GetResult()
            $content = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        }
        catch {
            throw "NSX-T request $Method $Path could not be completed: $($_.Exception.GetBaseException().Message) (check the NSX-T CertificateThumbprint and connectivity)."
        }

        $status = [int]$response.StatusCode
        if (-not $AllowHttpError -and ($status -lt 200 -or $status -ge 300)) {
            $excerpt = if ($content.Length -gt 300) { $content.Substring(0, 300) } else { $content }
            throw "NSX-T request $Method $Path failed with HTTP $status. $excerpt"
        }

        [pscustomobject]@{ StatusCode = $status; Content = $content }
    }
    finally {
        if ($request) { $request.Dispose() }
        $client.Dispose()
    }
}
#endregion AvsLab.SecurityHelpers

#region Secret handling (labdeploy.ps1 only)
function Protect-SecretFile {
    # Restricts a file to the current user (plus SYSTEM and Administrators on Windows).
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    if ($IsWindows) {
        $security = [System.Security.AccessControl.FileSecurity]::new()
        $security.SetAccessRuleProtection($true, $false)
        $owners = @(
            [System.Security.Principal.WindowsIdentity]::GetCurrent().User,
            [System.Security.Principal.SecurityIdentifier]::new('S-1-5-18'),
            [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
        )
        foreach ($sid in $owners) {
            $security.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'Allow'))
        }
        Set-Acl -LiteralPath $Path -AclObject $security
    }
    else {
        & chmod 600 -- $Path
        if ($LASTEXITCODE -ne 0) {
            throw "Unable to restrict the permissions of $Path."
        }
    }
}

function New-ProtectedFile {
    # Creates a new empty file (fails if the path already exists, e.g. a pre-planted file or link) and locks it down
    # before any secret is written to it.
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None).Dispose()
    Protect-SecretFile -Path $Path
}

function New-SecretTempFile {
    param(
        [Parameter(Mandatory)]
        [string] $Prefix,

        [Parameter(Mandatory)]
        [string] $Extension
    )

    $path = Join-Path ([System.IO.Path]::GetTempPath()) ('{0}-{1}{2}' -f $Prefix, [guid]::NewGuid().ToString('N'), $Extension)
    New-ProtectedFile -Path $path
    $path
}

function New-LabPassword {
    # 16 characters from a cryptographically secure generator, always containing upper case, lower case, a digit and '!'
    # (accepted by ESXi, Photon OS, the VCSA SSO policy and Ubuntu). Look-alike characters (0/O, 1/l/I) are left out.
    $alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'.ToCharArray()
    do {
        $candidate = -join (1..15 | ForEach-Object { $alphabet[[System.Security.Cryptography.RandomNumberGenerator]::GetInt32($alphabet.Length)] })
    } until ($candidate -cmatch '[A-Z]' -and $candidate -cmatch '[a-z]' -and $candidate -match '[0-9]')
    "$candidate!"
}

function Assert-LabPassword {
    # Same character set and length rules that the VCSA SSO, ESXi, Photon OS and cloud-init consumers can all handle.
    param(
        [Parameter(Mandatory)]
        [string] $Value
    )

    $isValid = ($Value -cmatch '^[A-Za-z0-9!@#%^*_+=.,?-]{8,20}\z') -and
    ($Value -cmatch '[A-Z]') -and ($Value -cmatch '[a-z]') -and ($Value -match '[0-9]') -and ($Value -match '[!@#%^*_+=.,?-]')
    if (-not $isValid) {
        throw "The lab password must be 8-20 characters long, use only letters, digits and ! @ # % ^ * _ + = . , ? - and contain an upper case letter, a lower case letter, a digit and a special character."
    }
}
#endregion Secret handling

Write-Log "Reading argurments, starting build process ........"
Write-Log " - Group Number is $group"
Write-Log " - Lab Number is $lab"
Write-Log " - Automation is $automated"

$groupNumber = $group
$labNumber = $lab

# Local Directory Information
Write-Log "Local path is $mypath"

# Reading credentials
if ( $AVSInfo.Count -eq 0) {
    # Reading from nestedlabs.yml, setting variables for easier identification
    Write-Log "Reading from nestedlabs.yml file"
    Import-Module powershell-yaml
    [string]$fileContent = Get-Content -Raw -LiteralPath (Join-Path $mypath 'nestedlabs.yml')
    $config = ConvertFrom-YAML $fileContent
}
else {
    Write-Log "Getting AVS SDDC Credentials through Parameter"
    $config = $AVSInfo
}

# The AVS endpoints, user names and certificate thumbprints are validated before anything connects to them, and the
# passwords are held as PSCredential objects from here on. $config is reused later for the VCSA template, so everything
# needed from the AVS configuration is extracted now.
$vcEndpoint = Get-AvsEndpoint -Section $config.AVSvCenter -Name 'AVSvCenter'
$nsxEndpoint = Get-AvsEndpoint -Section $config.AVSNSXT -Name 'AVSNSXT'

# vCenter Server Variables
$VIServer = $vcEndpoint.Host
$VIUsername = $vcEndpoint.UserName
$VICredential = $vcEndpoint.Credential
$VIThumbprint = $vcEndpoint.Thumbprint

Write-Log "vCenter Host: $VIServer"

# NSX Server Variables
$nsxtHost = $nsxEndpoint.Host
$nsxtUser = $nsxEndpoint.UserName
$NsxtCredential = $nsxEndpoint.Credential
$script:NsxtHost = $nsxtHost
$script:NsxtCredential = $NsxtCredential
$script:NsxtThumbprint = $nsxEndpoint.Thumbprint

Write-Log "NSX Host: $nsxtHost"

# AVS NSX Configurations
$VMNetwork = "Group-${groupNumber}-${labNumber}-NestedLab"
$VMNetworkCIDR = "10.${groupNumber}.${labNumber}.1/24"

# Full Path to both the Nested ESXi VA and Extracted VCSA ISO
$templatesPath = Join-Path $mypath 'Templates'
$NestedESXiApplianceOVA = Join-Path $templatesPath 'Nested_ESXi7.0u3p_Appliance_Template_v1.ova'
$VCSAInstallerPath = Join-Path $templatesPath 'VCSA7-Install'
$PhotonNFSOVA = Join-Path $templatesPath 'PhotonOS_NFS_Appliance_0.1.0.ova'
$PhotonOSOVA = Join-Path $templatesPath 'app-a-standalone.ova'
$RouterOVA = Join-Path $templatesPath 'jammy-server-cloudimg-amd64.ova'
$RouterUserDataPath = Join-Path $mypath 'router-userdata.yaml'

# Nested ESXi VMs to deploy
$NestedESXiHostnameToIPs = @{
    "esxi-${groupNumber}-${labNumber}" = "10.${groupNumber}.${labNumber}.3"
    #"esxi-${groupNumber}-${labNumber}" = "10.${groupNumber}.${labNumber}.4"
    #"esxi-${groupNumber}-${labNumber}" = "10.${groupNumber}.${labNumber}.5"
}

# Nested ESXi VM Resources
$NestedESXivCPU = "16" #Cores
$NestedESXivMEM = "48" #GB

# Defaults
$defaultDomain = "avs.lab"

# The lab password is never hard-coded. Use -LabPassword, or let the script generate a random one (saved to a
# credentials file that only the current account can read).
$labCredentialFile = $null
if ($LabPassword) {
    $defaultPassword = ConvertTo-PlainText $LabPassword
}
else {
    $defaultPassword = New-LabPassword
    $labCredentialFile = Join-Path $mypath "nested-lab-${groupNumber}-${labNumber}-credentials.txt"
}
Assert-LabPassword -Value $defaultPassword

# Nested NFS Information
$NFSVMDisplayName = "nfs-${groupNumber}-${labNumber}"
$NFSVMHostname = "nfs-${groupNumber}-${labNumber}.${defaultDomain}"
$NFSVMIPAddress = "10.${groupNumber}.${labNumber}.7"
$NFSVMPrefix = "24"
$NFSVMVolumeLabel = "nfs"
$NFSVMCapacity = "500" #GB
$NFSVMRootPassword = $defaultPassword

# If Routing for VM segment is needed
$RouterVMDisplayName = "router-${groupNumber}-${labNumber}"
$RouterVMHostname = "router-${groupNumber}-${labNumber}.avs.lab"
$RouterVMIPAddress = "10.${groupNumber}.${labNumber}.8"
$RouterVMPrefix = "24"
$RouterVMPassword = $defaultPassword

# VCSA Deployment Configuration
$VCSADeploymentSize = "small"
$VCSADisplayName = "vcsa-${groupNumber}-${labNumber}"
$VCSAIPAddress = "10.${groupNumber}.${LabNumber}.2"
$VCSAHostname = "10.${groupNumber}.${LabNumber}.2" #Change to IP if you don't have valid DNS
$VCSAPrefix = "24"
$VCSASSODomainName = $defaultDomain
$VCSASSOPassword = $defaultPassword
$VCSARootPassword = $defaultPassword
$VCSASSHEnable = $true

# General Deployment Configuration for Nested ESXi, VCSA & NSX VMs
$VMDatacenter = "SDDC-Datacenter"
$VMCluster = "Cluster-1"
$VMResourcePool = "NestedLabs"
$VMFolder = "NestedLabs"
$VMDatastore = "vsanDatastore"

$VMNetmask = "255.255.255.0"
$VMGateway = "10.${groupNumber}.${labNumber}.1"
$VMDNS = "1.1.1.1"
$VMNTP = "pool.ntp.org"
$VMPassword = $defaultPassword
$VMDomain = $defaultDomain
#$VMSyslog = "192.168.1.10"

# Applicable to Nested ESXi only
$ESXiVMSSH = $true

# Name of new vSphere Datacenter/Cluster when VCSA is deployed
$NewVCDatacenterName = "OnPrem-SDDC-Datacenter-${groupNumber}-${labNumber}"
$NewVCVSANClusterName = "OnPrem-SDDC-Cluster-${groupNumber}-${labNumber}"
$NewVCVDSName = "OnPrem-SDDC-VDS-${groupNumber}-${labNumber}"
$NewVCMgmtDVPGName = "OnPrem-management-${groupNumber}-${labNumber}"
$NewVCvMotionDVPGName = "OnPrem-vmotion-${groupNumber}-${labNumber}"
$NewVCUplinkDVPGName = "OnPrem-uplink-${groupNumber}-${labNumber}"
$NewVCReplicationDVPGName = "OnPrem-replication-${groupNumber}-${labNumber}"
$NewVCWorkloadDVPGName = "OnPrem-workload-${groupNumber}-${labNumber}"
$NewVCWorkloadVMFormat = "Workload-${groupNumber}-${labNumber}-" # workload-01,02,03,etc
$NewVcWorkloadVMCount = 2
$NewVcVAppName = "Nested-SDDC-Lab-${groupNumber}-${labNumber}"

# Advanced Configurations
# Set to $true only if you have DNS (forward/reverse) for ESXi hostnames
$addHostByDnsName = $false

#### DO NOT EDIT BEYOND HERE ####
$preCheck = $true
$confirmDeployment = $true
$deployNFSVM = $true
$deployNestedESXiVMs = $true
$deployVCSA = $true
$setupNewVC = $true
$addESXiHostsToVC = $true
$configureESXiStorage = $true
$configureVDS = $true
$moveVMsIntovApp = $true
$deployWorkload = $true
$deployRouting = $true

$vcsaSize2MemoryStorageMap = @{
    "tiny"   = @{"cpu" = "2"; "mem" = "12"; "disk" = "415" };
    "small"  = @{"cpu" = "4"; "mem" = "19"; "disk" = "480" };
    "medium" = @{"cpu" = "8"; "mem" = "28"; "disk" = "700" };
    "large"  = @{"cpu" = "16"; "mem" = "37"; "disk" = "1065" };
    "xlarge" = @{"cpu" = "24"; "mem" = "56"; "disk" = "1805" }
}

$esxiTotalCPU = 12
$vcsaTotalCPU = 0
$esxiTotalMemory = 48
$vcsaTotalMemory = 0
$esxiTotalStorage = 0

$StartTime = Get-Date

if ($preCheck) {
    if (!(Test-Path $NestedESXiApplianceOVA)) {
        Write-Host -ForegroundColor Red "`nUnable to find $NestedESXiApplianceOVA ...`n"
        exit
    }

    if (!(Test-Path $VCSAInstallerPath)) {
        Write-Host -ForegroundColor Red "`nUnable to find $VCSAInstallerPath ...`n"
        exit
    }

    if (!(Test-Path $PhotonNFSOVA)) {
        Write-Host -ForegroundColor Red "`nUnable to find $PhotonNFSOVA ...`n"
        exit
    }

    if ($deployWorkload) {
        if (!(Test-Path $PhotonOSOVA)) {
            Write-Host -ForegroundColor Red "`nUnable to find $PhotonOSOVA ...`n"
            exit
        }
    }

    if ($deployRouting) {
        if (!(Test-Path $RouterOVA)) {
            Write-Host -ForegroundColor Red "`nUnable to find $RouterOVA ...`n"
            exit
        }

        if (!(Test-Path -LiteralPath $RouterUserDataPath)) {
            Write-Host -ForegroundColor Red "`nUnable to find $RouterUserDataPath ...`n"
            exit
        }

        # An outdated router-userdata.yaml would deploy the router with a fixed, publicly known password.
        if (-not (Select-String -LiteralPath $RouterUserDataPath -SimpleMatch '__ROUTER_PASSWORD__' -Quiet)) {
            Write-Host -ForegroundColor Red "`n$RouterUserDataPath does not contain the __ROUTER_PASSWORD__ placeholder. Download the current router-userdata.yaml before continuing ...`n"
            exit
        }
    }

    if ($PSVersionTable.PSEdition -ne "Core") {
        Write-Host -ForegroundColor Red "`tPowerShell Core was not detected, please install that before continuing ... `n"
        exit
    }
}

if ($confirmDeployment) {
    Write-Host -ForegroundColor Magenta "`nPlease confirm the following configuration will be deployed:`n"

    Write-Host -ForegroundColor Yellow "---- Nested SDDC Automated Lab Deployment Configuration ---- "
    Write-Host -NoNewline -ForegroundColor Green "SDDC Provider: "
    Write-Host -ForegroundColor White "Microsoft"
    Write-Host -NoNewline -ForegroundColor Green "VMware Cloud Service: "
    Write-Host -ForegroundColor White "Azure VMware Solution (AVS)"

    Write-Host -NoNewline -ForegroundColor Green "`nNested ESXi Image Path: "
    Write-Host -ForegroundColor White $NestedESXiApplianceOVA
    Write-Host -NoNewline -ForegroundColor Green "VCSA Image Path: "
    Write-Host -ForegroundColor White $VCSAInstallerPath

    Write-Host -NoNewline -ForegroundColor Green "NFS Image Path: "
    Write-Host -ForegroundColor White $PhotonNFSOVA

    if ($deployWorkload) {
        Write-Host -NoNewline -ForegroundColor Green "PhotonOS Image Path: "
        Write-Host -ForegroundColor White $PhotonOSOVA
    }

    Write-Host -ForegroundColor Yellow "`n---- vCenter Server Deployment Target Configuration ----"
    Write-Host -NoNewline -ForegroundColor Green "vCenter Server Address: "
    Write-Host -ForegroundColor White $VIServer
    Write-Host -NoNewline -ForegroundColor Green "VM Network: "
    Write-Host -ForegroundColor White $VMNetwork

    Write-Host -NoNewline -ForegroundColor Green "VM Cluster: "
    Write-Host -ForegroundColor White $VMCluster
    Write-Host -NoNewline -ForegroundColor Green "VM Resource Pool: "
    Write-Host -ForegroundColor White $VMResourcePool
    Write-Host -NoNewline -ForegroundColor Green "VM Storage: "
    Write-Host -ForegroundColor White $VMDatastore
    Write-Host -NoNewline -ForegroundColor Green "VM vApp: "
    Write-Host -ForegroundColor White $NewVcVAppName

    Write-Host -ForegroundColor Yellow "`n---- vESXi Configuration ----"
    Write-Host -NoNewline -ForegroundColor Green "# of Nested ESXi VMs: "
    Write-Host -ForegroundColor White $NestedESXiHostnameToIPs.count
    Write-Host -NoNewline -ForegroundColor Green "vCPU: "
    Write-Host -ForegroundColor White $NestedESXivCPU
    Write-Host -NoNewline -ForegroundColor Green "vMEM: "
    Write-Host -ForegroundColor White "$NestedESXivMEM GB"
    Write-Host -NoNewline -ForegroundColor Green "NFS Storage: "
    Write-Host -ForegroundColor White "$NFSVMCapacity GB"
    Write-Host -NoNewline -ForegroundColor Green "IP Address(s): "
    Write-Host -ForegroundColor White $NestedESXiHostnameToIPs.Values
    Write-Host -NoNewline -ForegroundColor Green "Netmask "
    Write-Host -ForegroundColor White $VMNetmask
    Write-Host -NoNewline -ForegroundColor Green "Gateway: "
    Write-Host -ForegroundColor White $VMGateway
    Write-Host -NoNewline -ForegroundColor Green "DNS: "
    Write-Host -ForegroundColor White $VMDNS
    Write-Host -NoNewline -ForegroundColor Green "NTP: "
    Write-Host -ForegroundColor White $VMNTP
    Write-Host -NoNewline -ForegroundColor Green "Syslog: "
    Write-Host -ForegroundColor White $VMSyslog
    Write-Host -NoNewline -ForegroundColor Green "Enable SSH: "
    Write-Host -ForegroundColor White $ESXiVMSSH

    Write-Host -ForegroundColor Yellow "`n---- VCSA Configuration ----"
    Write-Host -NoNewline -ForegroundColor Green "Deployment Size: "
    Write-Host -ForegroundColor White $VCSADeploymentSize
    Write-Host -NoNewline -ForegroundColor Green "SSO Domain: "
    Write-Host -ForegroundColor White $VCSASSODomainName
    Write-Host -NoNewline -ForegroundColor Green "Enable SSH: "
    Write-Host -ForegroundColor White $VCSASSHEnable
    Write-Host -NoNewline -ForegroundColor Green "Hostname: "
    Write-Host -ForegroundColor White $VCSAHostname
    Write-Host -NoNewline -ForegroundColor Green "IP Address: "
    Write-Host -ForegroundColor White $VCSAIPAddress
    Write-Host -NoNewline -ForegroundColor Green "Netmask "
    Write-Host -ForegroundColor White $VMNetmask
    Write-Host -NoNewline -ForegroundColor Green "Gateway: "
    Write-Host -ForegroundColor White $VMGateway

    $esxiTotalCPU = $NestedESXiHostnameToIPs.count * [int]$NestedESXivCPU
    $esxiTotalMemory = $NestedESXiHostnameToIPs.count * [int]$NestedESXivMEM

    $esxiTotalStorage = [int]$NFSCapacity

    $vcsaTotalCPU = $vcsaSize2MemoryStorageMap.$VCSADeploymentSize.cpu
    $vcsaTotalMemory = $vcsaSize2MemoryStorageMap.$VCSADeploymentSize.mem
    $vcsaTotalStorage = $vcsaSize2MemoryStorageMap.$VCSADeploymentSize.disk

    Write-Host -ForegroundColor Yellow "`n---- Resource Requirements ----"
    Write-Host -NoNewline -ForegroundColor Green "ESXi     VM CPU: "
    Write-Host -NoNewline -ForegroundColor White $esxiTotalCPU
    Write-Host -NoNewline -ForegroundColor Green " ESXi     VM Memory: "
    Write-Host -NoNewline -ForegroundColor White $esxiTotalMemory "GB "
    Write-Host -NoNewline -ForegroundColor Green "ESXi     VM Storage: "
    Write-Host -ForegroundColor White $esxiTotalStorage "GB"
    Write-Host -NoNewline -ForegroundColor Green "VCSA     VM CPU: "
    Write-Host -NoNewline -ForegroundColor White $vcsaTotalCPU
    Write-Host -NoNewline -ForegroundColor Green " VCSA     VM Memory: "
    Write-Host -NoNewline -ForegroundColor White $vcsaTotalMemory "GB "
    Write-Host -NoNewline -ForegroundColor Green "VCSA     VM Storage: "
    Write-Host -ForegroundColor White $vcsaTotalStorage "GB"

    $nfsCPU = 2
    $nfsMemory = 4
    $nfsStorage = $NFSCapacity

    Write-Host -NoNewline -ForegroundColor Green "NFS      VM CPU: "
    Write-Host -NoNewline -ForegroundColor White $nfsCPU
    Write-Host -NoNewline -ForegroundColor Green " NFS      VM Memory: "
    Write-Host -NoNewline -ForegroundColor White $nfsMemory " GB "
    Write-Host -NoNewline -ForegroundColor Green "NFS      VM Storage: "
    Write-Host -ForegroundColor White $NFSVMCapacity " GB"
    
    $routerCPU = 2
    $routerMemory = 1
    $routerStorage = 10
    Write-Host -NoNewline -ForegroundColor Green "Router   VM CPU: "
    Write-Host -NoNewline -ForegroundColor White $routerCPU
    Write-Host -NoNewline -ForegroundColor Green " Router   VM Memory: "
    Write-Host -NoNewline -ForegroundColor White $routerMemory " GB "
    Write-Host -NoNewline -ForegroundColor Green "Router   VM Storage: "
    Write-Host -ForegroundColor White $routerStorage " GB"

    Write-Host -ForegroundColor White "---------------------------------------------"
    Write-Host -NoNewline -ForegroundColor Green "Total CPU: "
    Write-Host -ForegroundColor White ($esxiTotalCPU + $vcsaTotalCPU + $nsxManagerTotalCPU + $nsxEdgeTotalCPU + $nfsCPU + $routerCPU)
    Write-Host -NoNewline -ForegroundColor Green "Total Memory: "
    Write-Host -ForegroundColor White ($esxiTotalMemory + $vcsaTotalMemory + $nsxManagerTotalMemory + $nsxEdgeTotalMemory + $nfsMemory + $routerMemory) "GB"
    Write-Host -NoNewline -ForegroundColor Green "Total Storage: "
    Write-Host -ForegroundColor White ($esxiTotalStorage + $vcsaTotalStorage + $nsxManagerTotalStorage + $nsxEdgeTotalStorage + $nfsStorage + $routerStorage) "GB"
    Write-Host -ForegroundColor White "---------------------------------------------"
    Write-Host -ForegroundColor Magenta "`nWould you like to proceed with this deployment?`n"
    if (-Not $automated) {
        $answer = Read-Host -Prompt "Do you accept (Y or N)"
        if ($answer -ne "Y" -or $answer -ne "y") {
            exit
        }
    }
    else {
        Write-Host -ForegroundColor Green "`nAutomated Deployment!`n"
    }

    Write-Host -ForegroundColor Green "`n=========  =============  =========`n"
    #Clear-Host // commenting this cmdlet to make script eligible to be invoked using ForEach-Object -Parallel
}

# Save the generated lab password where only the current account can read it (it is never written to the log)
if ($labCredentialFile) {
    if (Test-Path -LiteralPath $labCredentialFile) {
        Remove-Item -LiteralPath $labCredentialFile -Force
    }
    New-ProtectedFile -Path $labCredentialFile
    @(
        "Nested lab credentials - group ${groupNumber}, lab ${labNumber}",
        "vCenter URL : https://${VCSAIPAddress}/",
        "vCenter user: administrator@${VCSASSODomainName}",
        "Password    : ${defaultPassword}",
        "The same password is set for the VCSA root account, the nested ESXi root account, the NFS VM root account and the router VM (root and ubuntu)."
    ) | Set-Content -LiteralPath $labCredentialFile
    Write-Log "A random lab password was generated and saved to $labCredentialFile"
}

# Import the PowerCLI module
Write-Log "Importing PowerCLI PowerShell Module"
Import-Module VCF.PowerCLI
Write-Log "Imported PowerCLI PowerShell Module Successfully"

if ( $deployNFSVM -or $deployNestedESXiVMs -or $deployVCSA) {

    # Connecting to vCenter Server
    # PowerCLI applies its own certificate policy (see Get-PowerCLIConfiguration); Assert-EndpointCertificate additionally
    # requires the pinned thumbprint (or a certificate this computer trusts) right before each connection.
    try {
        Write-Log "Connecting to Management vCenter Server $VIServer ..."
        Assert-EndpointCertificate -Server $VIServer -Thumbprint $VIThumbprint -Name 'AVS vCenter'
        $viConnection = Connect-VIServer -Server $VIServer -Credential $VICredential -WarningAction SilentlyContinue -ErrorAction Stop
        Write-Log "Connected to vCenter Server"
    }catch {
        Write-Log "Failed to connect to $VIServer. Error: $_"
        exit
    }

    # Connecting to NSX Manager
    try {
        Write-Log "Connecting to NSX Server $nsxtHost ..."
        Assert-EndpointCertificate -Server $nsxtHost -Thumbprint $script:NsxtThumbprint -Name 'AVS NSX-T Manager'
        $nsxtConnection = Connect-NsxtServer -Server $nsxtHost -Credential $NsxtCredential -ErrorAction Stop
        Write-Log "Connected to NSX Server"
    }catch {
        Write-Log "Failed to connect to $nsxtHost. Error: $_"
        exit 1
    }

    # Create Resource Pool
    Write-Log "Creating $VMResourcePool if it does not exist ......"

    if (-Not (Get-ResourcePool -Name $VMResourcePool -Server $viConnection -ErrorAction Ignore)) {
        $newrp = New-ResourcePool -Server $viConnection -Location 'Cluster-1' -Name $VMResourcePool
        Write-Log "Creation of $VMResourcePool completed."
    }

    # Get Transport Zone ID: Transport Zone Overlay = $tzoneOverlay, Transport Zone Overlay ID = $tzoneOverlayID, tzPath
    Write-Log "Getting Transport Zone Overlay ID from NSX"

    $tzSvc = Get-NsxtService -Name com.vmware.nsx.transport_zones
    $tzones = $tzSvc.list()
    $tzoneOverlay = $tzones.results | Where-Object { $_.display_name -like 'TNT**-OVERLAY-TZ' }
    #TODO: Test if commenting the following line will cause any problem
    #$tzoneOverlayID = $tzoneOverlay.id
    $tzoneOverlay = $tzoneOverlay.display_name

    #TODO: Get-NsxtPolicyService is depricated, need to find alternative

    #Solution is as below but need to test switching from Connect-NsxtServer to Connect-NsxServer 
    <#
    #References: https://blogs.vmware.com/networkvirtualization/2022/05/navigating-nsx-module-in-powercli-12-6.html/
    #            https://github.com/vmware-samples/nsx-t/tree/master/powercli
    # The NSX module's Connect-NsxServer only accepts a plain text -Password, so it is not used here. Prefer Invoke-NsxtRequest, which pins the NSX-T certificate.
    $tzs = Invoke-ListTransportZonesForEnforcementPoint -EnforcementpointId "default" -SiteId "default"
    $tzPath = ($tzs.Results | Where-Object { $_.DisplayName -match 'TNT\d{2}-OVERLAY-TZ' }).Path | Select-Object -First 1
    #>

    #TODO: Test if commenting the following line will cause any problem
    #$transportZonePolicyService = Get-NsxtPolicyService -Name "com.vmware.nsx_policy.infra.sites.enforcement_points.transport_zones"
    #$tzPath = ($transportZonePolicyService.list("default", "default").results | where { $_.display_name -like "TNT**-OVERLAY-TZ" }).path

    # Get Default T1 Gateway
    Write-Log "Getting NSX Default T1 Gateway"

    $t1svc = Get-NsxtService -Name com.vmware.nsx.logical_routers
    $t1list = $t1Svc.list()
    $t1result = $t1list.results | Where-Object { $_.display_name -like 'TNT**-T1' }
    #TODO: Test if commenting the following line will cause any problem
    #$t1ID = $t1result.id
    $t1Name = [string]($t1result | Select-Object -First 1).display_name
    Assert-NsxtObjectId -Value $t1Name -Name 'Tier-1 gateway name'

    # Create Segment Profiles

    $getswitchprof = Get-NsxtService -Name com.vmware.nsx.switching_profiles
    $getswitchproflist = $getswitchprof.list()
    $getswitchprofresult = $getswitchproflist.results | Where-Object { $_.display_name -like 'Group${groupNumber}*' }
    $switchprofName = $getswitchprofresult.display_name
    
    # Create IP Discovery Segment Profile
    
    $IPProfileName = "Group${groupNumber}-IPDiscoveryProfile"

    if ($switchprofName -contains "$IPProfileName") {
        Write-Log "$IPProfileName already exists, will use it."
    }
    else {
        Write-Log "Creating $IPProfileName......"

        $uri = "/policy/api/v1/infra/ip-discovery-profiles/$IPProfileName"

        $Body = @"
        {
        "resource_type": "IPDiscoveryProfile",
        "display_name": "$IPProfileName",
        "description": "",
        "ip_v4_discovery_options": {
            "arp_snooping_config": {
            "arp_snooping_enabled": true,
            "arp_binding_limit": 100
            },
            "dhcp_snooping_enabled": true,
            "vmtools_enabled": true
        },
        "ip_v6_discovery_options": {
            "nd_snooping_config": {
            "nd_snooping_enabled": false,
            "nd_snooping_limit": 3
            },
            "dhcp_snooping_v6_enabled": false,
            "vmtools_v6_enabled": false
        },
        "tofu_enabled": true,
        "arp_nd_binding_timeout": 10,
        "duplicate_ip_detection": {
            "duplicate_ip_detection_enabled": false
        }
        }
"@

        $ipprofile = Invoke-NsxtRequest -Method PATCH -Path $uri -Body $Body
    }

    ### Create MAC Discovery Segment Profile

    $MACProfileName = "Group${groupNumber}-MACDiscoveryProfile"

    if ($switchprofName -contains "$MACProfileName") {
        Write-Log "$MACProfileName already exists, will use it."
    }
    else {
        Write-Log "Creating $MACProfileName......"

        $uri = "/policy/api/v1/infra/mac-discovery-profiles/$MACProfileName"

        $Body = @"
        {
            "resource_type":"MacDiscoveryProfile",
            "display_name": "${MacProfileName}",
            "description": "",
            "mac_change_enabled": true,
            "mac_learning_enabled": true,
            "unknown_unicast_flooding_enabled": true,
            "mac_limit_policy": "ALLOW",
            "mac_limit": 4096
        }
"@

        $macprofile = Invoke-NsxtRequest -Method PATCH -Path $uri -Body $Body
    }

    # Create Segment Security Segment Profile

    $SegSecProfileName = "Group${groupNumber}-SegmentSecurityProfile"

    if ($switchprofName -contains "$SegSecProfileName") {
        Write-Log "$SegSecProfileName already exists, will use it."
    }
    else {
        Write-Log "Creating $SegSecProfileName......"

        $uri = "/policy/api/v1/infra/segment-security-profiles/$SegSecProfileName"

        $Body = @"
        {
        "resource_type": "SegmentSecurityProfile",
        "id": "${SegSecProfileName}",
        "display_name": "${SegSecProfileName}",
        "description": "",
        "bpdu_filter_enable": false,
        "dhcp_server_block_enabled": false,
        "dhcp_client_block_enabled": false,
        "non_ip_traffic_block_enabled": false,
        "dhcp_server_block_v6_enabled": false,
        "dhcp_client_block_v6_enabled": false,
        "ra_guard_enabled": true
        }
"@

        $secprofile = Invoke-NsxtRequest -Method PATCH -Path $uri -Body $Body
    }

    ## Create Network Segment for Nested Lab
    Write-Log "Creating Network in AVS NSX for Nested Lab ${labNumber}"

    $segmentName = $VMNetwork
    $gatewayaddress = $VMNetworkCIDR
    Write-Log "Creating $segmentName....."

    $Body = @"
    {
        "display_name":"$segmentName",
        "subnets": [
            {
                "gateway_address":"$gatewayaddress"
            }
        ],
        "connectivity_path": "/infra/tier-1s/$t1Name"
    }
"@
 
    $segmentURL = "/policy/api/v1/infra/tier-1s/$t1Name/segments/" + $segmentName
    $existingSegment = Invoke-NsxtRequest -Method GET -Path $segmentURL -AllowHttpError
    if ($existingSegment.StatusCode -eq 200) {
        Write-Log "A segment $segmentName already exists, will reuse it"
    } else {
        $segmentCreation = Invoke-NsxtRequest -Method PATCH -Path $segmentURL -Body $Body
        Write-Log "Segment $segmentName created....."
        sleep 15
    }
    
    ## Adding Security Segment Profile
    Write-Log "Adding Security Segment Profile to $segmentName ....."

    $bindingName = "Lab${groupNumber}-segment_security_binding_map"

    $uri = "/policy/api/v1/infra/tier-1s/$t1Name/segments/${segmentName}/segment-security-profile-binding-maps/${bindingName}"

    $Body = @"
    {
        "resource_type": "SegmentSecurityProfileBindingMap",
        "id": "${bindingName}",
        "display_name": "${bindingName}",
        "path": "/infra/segments/${segmentName}/segment-security-profile-binding-maps/${bindingName}",
        "parent_path": "/infra/tier-1s/$t1Name/segments/${segmentName}",
        "relative_path": "${bindingName}",
        "marked_for_delete": false,
        "segment_security_profile_path": "/infra/segment-security-profiles/Group${groupNumber}-SegmentSecurityProfile"
    }
"@

    $secProfAdd = Invoke-NsxtRequest -Method PUT -Path $uri -Body $Body

    ## Adding Discovery Segment Profiles
    Write-Log "Adding Discovery Segment Profile to $segmentName ....."

    $bindingName = "Lab${groupNumber}-segment_discovery_binding_map"

    $uri = "/policy/api/v1/infra/tier-1s/$t1Name/segments/${segmentName}/segment-discovery-profile-binding-maps/${bindingName}"

    $Body = @"
    {
        "resource_type":" SegmentDiscoveryProfileBindingMap",
        "display_name": "${bindingName}",
        "description":"",
        "mac_discovery_profile_path":"/infra/mac-discovery-profiles/Group${groupNumber}-MACDiscoveryProfile",
        "ip_discovery_profile_path":"/infra/ip-discovery-profiles/Group${groupNumber}-IPDiscoveryProfile"
    }
"@

    $discProfAdd = Invoke-NsxtRequest -Method PATCH -Path $uri -Body $Body

    # Get Logical Switch Information
    Write-Log "Getting Logical Switch Information for $segmentName"

    #TODO: Test if commenting the following line will cause any problem
    #$lssvc = Get-NsxtService -Name com.vmware.nsx.logical_switches
    #$lslist = $lsSvc.list()
    #$lsresult = $lslist.results | Where-Object { $_.display_name -eq "$network" }
    #$lsID = $lsresult.id
    #$lsName = $lsresult.display_name

    # Gather AVS vCenter Information
    $datastore = Get-Datastore -Server $viConnection -Name $VMDatastore | Select -First 1
    $resourcepool = Get-ResourcePool -Server $viConnection -Name $VMResourcePool
    $cluster = Get-Cluster -Server $viConnection -Name $VMCluster
    $datacenter = $cluster | Get-Datacenter
    $vmhost = $cluster | Get-VMHost | Select -First 1
}

if ($deployNestedESXiVMs) {
    $NestedESXiHostnameToIPs.GetEnumerator() | Sort-Object -Property Value | Foreach-Object {
        $VMName = $_.Key
        $VMIPAddress = $_.Value

        $ovfconfig = Get-OvfConfiguration $NestedESXiApplianceOVA
        $ovfNetworkLabel = ($ovfconfig.NetworkMapping | Get-Member -MemberType Properties).Name
        $ovfconfig.NetworkMapping.$ovfNetworkLabel.value = $VMNetwork
        Start-Sleep 15

        $ovfconfig.common.guestinfo.hostname.value = $VMName
        $ovfconfig.common.guestinfo.ipaddress.value = $VMIPAddress
        $ovfconfig.common.guestinfo.netmask.value = $VMNetmask
        $ovfconfig.common.guestinfo.gateway.value = $VMGateway
        $ovfconfig.common.guestinfo.dns.value = $VMDNS
        $ovfconfig.common.guestinfo.domain.value = $VMDomain
        $ovfconfig.common.guestinfo.ntp.value = $VMNTP
        $ovfconfig.common.guestinfo.password.value = $VMPassword
        $ovfconfig.common.guestinfo.ssh.value = $ESXiVMSSH
    
        Write-Log "Deploying Nested ESXi VM $VMName ..."
        $vm = Import-VApp -Source $NestedESXiApplianceOVA -OvfConfiguration $ovfconfig -Name $VMName -Location $resourcepool -VMHost $vmhost -Datastore $datastore -DiskStorageFormat thin -Force

        Write-Log "Adding vmnic2/vmnic3 to $VMNetwork ..."

        #TODO: Specifying a distributed port group name as network name is no longer supported. Use the -Portgroup parameter.
        #https://developer.broadcom.com/powercli/latest/vmware.vimautomation.core/commands/new-networkadapter/

        New-NetworkAdapter -VM $vm -Type Vmxnet3 -Portgroup $VMNetwork -StartConnected -confirm:$false | Out-File -Append -LiteralPath $verboseLogFile
        New-NetworkAdapter -VM $vm -Type Vmxnet3 -Portgroup $VMNetwork -StartConnected -confirm:$false | Out-File -Append -LiteralPath $verboseLogFile

        Write-Log "Updating vCPU Count to $NestedESXivCPU & vMEM to $NestedESXivMEM GB ..."
        Set-VM -Server $viConnection -VM $vm -NumCpu $NestedESXivCPU -MemoryGB $NestedESXivMEM -Confirm:$false | Out-File -Append -LiteralPath $verboseLogFile

        Write-Log "Powering On $vmname ..."
        $vm | Start-Vm -RunAsync | Out-Null
    }
}

if ($deployNFSVM) {
    $ovfconfig = Get-OvfConfiguration $PhotonNFSOVA
    $ovfNetworkLabel = ($ovfconfig.NetworkMapping | Get-Member -MemberType Properties).Name
    $ovfconfig.NetworkMapping.$ovfNetworkLabel.value = $VMNetwork

    $ovfconfig.common.guestinfo.hostname.value = $NFSVMHostname
    $ovfconfig.common.guestinfo.ipaddress.value = $NFSVMIPAddress
    $ovfconfig.common.guestinfo.netmask.value = $NFSVMPrefix
    $ovfconfig.common.guestinfo.gateway.value = $VMGateway
    $ovfconfig.common.guestinfo.dns.value = $VMDNS
    $ovfconfig.common.guestinfo.domain.value = $VMDomain
    $ovfconfig.common.guestinfo.root_password.value = $NFSVMRootPassword
    $ovfconfig.common.guestinfo.nfs_volume_name.value = $NFSVMVolumeLabel
    $ovfconfig.Common.disk2size.value = $NFSVMCapacity

    Write-Log "Deploying PhotonOS NFS VM $NFSVMDisplayName ..."
    $vm = Import-VApp -Source $PhotonNFSOVA -OvfConfiguration $ovfconfig -Name $NFSVMDisplayName -Location $resourcepool -VMHost $vmhost -Datastore $datastore -DiskStorageFormat thin -Force

    Write-Log "Powering On $NFSVMDisplayName ..."
    $vm | Start-Vm -RunAsync | Out-Null
}



if ($deployVCSA) {

    Write-Log "Preparing VCSA Deployment ..."
    
    if ($IsWindows) {

        Write-Log "Detected Windows OS, proceeding with Windows specific steps ..."

        # Ensure Microsoft Visual C++ Redistributable (required by ovftool) is installed. Path: avs-embedded-labs-auto\Templates\VCSA7-Install\vcsa\ovftool\win32\vcredist
        $vcredistExe = Join-Path $VCSAInstallerPath 'vcsa\ovftool\win32\vcredist\vc_redist.x86.exe'

        if (Test-Path -LiteralPath $vcredistExe) {
            # The installer is part of the downloaded VCSA package and runs elevated, so it only runs while it still carries a valid Microsoft signature.
            $vcredistSignature = Get-AuthenticodeSignature -LiteralPath $vcredistExe
            $vcredistIsMicrosoftSigned = ($vcredistSignature.Status -eq 'Valid') -and
            ($null -ne $vcredistSignature.SignerCertificate) -and
            ($vcredistSignature.SignerCertificate.Subject -match '(^|,\s*)O=Microsoft Corporation(,|\z)')

            if (-not $vcredistIsMicrosoftSigned) {
                Write-Log "Skipping the Visual C++ Redistributable installation: $vcredistExe is not validly signed by Microsoft Corporation (signature status: $($vcredistSignature.Status)). Continuing without install."
            }
            else {
                Write-Log "Installing (or validating) Microsoft Visual C++ Redistributable ..."
                try {
                    $proc = Start-Process -FilePath $vcredistExe -ArgumentList '/install','/quiet','/norestart' -Wait -PassThru -ErrorAction Stop
                    $exitCode = $proc.ExitCode
                    # Common acceptable exit codes:
                    # 0 = Success, 1638 = Another version already installed, 3010 = Success (reboot required)
                    if ($exitCode -in 0,1638,3010) {
                        switch ($exitCode) {
                            0 { Write-Log "Visual C++ Redistributable installed successfully." }
                            1638 { Write-Log "Visual C++ Redistributable already installed (exit code 1638)." }
                            3010 { Write-Log "Visual C++ Redistributable installed (reboot flagged but continuing - exit code 3010)." }
                        }
                    }
                    else {
                        Write-Log "Visual C++ Redistributable installer returned exit code $exitCode (continuing anyway)."
                    }
                }
                catch {
                    Write-Log "Visual C++ Redistributable installation failed but will continue. Error: $_"
                }
            }
        }
        else {
            Write-Log "vc_redist.x86.exe not found at $vcredistExe (continuing without install)."
        }
    }

    $vcsaTemplatePath = Join-Path $VCSAInstallerPath 'vcsa-cli-installer' 'templates' 'install' 'embedded_vCSA_on_VC.json'
    $config = (Get-Content -Raw -LiteralPath $vcsaTemplatePath) | ConvertFrom-Json

    $config.'new_vcsa'.vc.hostname = $VIServer
    $config.'new_vcsa'.vc.username = $VIUsername
    $config.'new_vcsa'.vc.password = ConvertTo-PlainText $VICredential.Password
    $config.'new_vcsa'.vc.deployment_network = $VMNetwork
    $config.'new_vcsa'.vc.datastore = $datastore
    $config.'new_vcsa'.vc.datacenter = $datacenter.name
    $config.'new_vcsa'.appliance.thin_disk_mode = $true
    $config.'new_vcsa'.appliance.deployment_option = $VCSADeploymentSize
    $config.'new_vcsa'.appliance.name = $VCSADisplayName
    $config.'new_vcsa'.network.ip_family = "ipv4"
    $config.'new_vcsa'.network.mode = "static"
    $config.'new_vcsa'.network.ip = $VCSAIPAddress
    $config.'new_vcsa'.network.dns_servers[0] = $VMDNS
    $config.'new_vcsa'.network.prefix = $VCSAPrefix
    $config.'new_vcsa'.network.gateway = $VMGateway
    $config.'new_vcsa'.os.ntp_servers = $VMNTP
    
    #TODO: 
    #add: $config.'new_vcsa'.os.time_tools_sync = $true 
    #remove: ntp_servers entry

    $config.'new_vcsa'.network.system_name = $VCSAHostname
    $config.'new_vcsa'.os.password = $VCSARootPassword
    $config.'new_vcsa'.os.ssh_enable = $VCSASSHEnable
    $config.'new_vcsa'.sso.password = $VCSASSOPassword
    $config.'new_vcsa'.sso.domain_name = $VCSASSODomainName

    # Hack due to JSON depth issue
    $config.'new_vcsa'.vc.psobject.Properties.Remove("target")
    $config.'new_vcsa'.vc | Add-Member NoteProperty -Name target -Value "REPLACE-ME"

    # vcsa-deploy is started by its absolute path with an argument list (no command line is assembled and evaluated)
    if ($IsWindows) {
        $vcsaDeploy = Join-Path $VCSAInstallerPath 'vcsa-cli-installer' 'win32' 'vcsa-deploy.exe'
    }
    elseif ($IsMacOS) {
        $vcsaDeploy = Join-Path $VCSAInstallerPath 'vcsa-cli-installer' 'mac' 'vcsa-deploy'
    }
    elseif ($IsLinux) {
        $vcsaDeploy = Join-Path $VCSAInstallerPath 'vcsa-cli-installer' 'lin64' 'vcsa-deploy'
    }
    else {
        throw "vcsa-deploy is not available for this operating system."
    }

    Write-Log "Creating VCSA JSON Configuration file for deployment ..."
    # The template holds the AVS vCenter, SSO and root passwords: it lives in a uniquely named file that only the
    # current account can read, and is deleted as soon as vcsa-deploy finishes.
    $vcsaJsonPath = New-SecretTempFile -Prefix 'vcsa-deploy' -Extension '.json'
    try {
        $target = "[`"$VMCluster`",`"Resources`",`"$VMResourcePool`"]"
        ($config | ConvertTo-Json -WarningAction SilentlyContinue) -replace '"REPLACE-ME"', $target | Set-Content -LiteralPath $vcsaJsonPath

        Write-Log "Deploying the VCSA. This may take about 20 minutes. Please be patient ..."
        # --no-ssl-certificate-verification: the certificate of the appliance being deployed cannot be verified yet.
        # The AVS vCenter certificate was verified against its pinned thumbprint right before this step.
        & $vcsaDeploy install --no-ssl-certificate-verification --accept-eula --acknowledge-ceip $vcsaJsonPath | Out-File -Append -LiteralPath $verboseLogFile
        if ($LASTEXITCODE -ne 0) {
            Write-Log "vcsa-deploy returned exit code $LASTEXITCODE (continuing anyway, see $verboseLogFile)."
        }
    }
    finally {
        Remove-Item -LiteralPath $vcsaJsonPath -Force -ErrorAction SilentlyContinue
    }
}

if ($viConnection) {
    Write-Log "Disconnecting from $VIServer ..."
    Disconnect-VIServer -Server $viConnection -Confirm:$false
}
Write-Log "Reconnecting $VIServer"
Assert-EndpointCertificate -Server $VIServer -Thumbprint $VIThumbprint -Name 'AVS vCenter'
$viConnection = Connect-VIServer -Server $VIServer -Credential $VICredential -WarningAction SilentlyContinue

if ($moveVMsIntovApp) {
    Write-Log "Creating vApp $NewVcVAppName ..."
    $VApp = New-VApp -Name $NewVcVAppName -Server $viConnection -Location $resourcepool

    if (-Not (Get-Folder $VMFolder -ErrorAction Ignore)) {
        Write-Log "Creating VM Folder $VMFolder ..."
        $folder = New-Folder -Name $VMFolder -Server $viConnection -Location (Get-Datacenter $VMDatacenter | Get-Folder vm)
    }

    if ($deployNFSVM) {
        $vcsaVM = Get-VM -Name $NFSVMDisplayName -Server $viConnection
        Write-Log "Moving $NFSVMDisplayName into $NewVcVAppName vApp ..."
        Move-VM -VM $vcsaVM -Server $viConnection -Destination $VApp -Confirm:$false | Out-File -Append -LiteralPath $verboseLogFile
    }

    if ($deployNestedESXiVMs) {
        Write-Log "Moving Nested ESXi VMs into $NewVcVAppName vApp ..."
        $NestedESXiHostnameToIPs.GetEnumerator() | Sort-Object -Property Value | Foreach-Object {
            $vm = Get-VM -Name $_.Key -Server $viConnection
            Move-VM -VM $vm -Server $viConnection -Destination $VApp -Confirm:$false | Out-File -Append -LiteralPath $verboseLogFile
        }
    }

    if ($deployVCSA) {
        $vcsaVM = Get-VM -Name $VCSADisplayName -Server $viConnection
        Write-Log "Moving $VCSADisplayName into $NewVcVAppName vApp ..."
        Move-VM -VM $vcsaVM -Server $viConnection -Destination $VApp -Confirm:$false | Out-File -Append -LiteralPath $verboseLogFile
    }

    Write-Log "Moving $NewVcVAppName to VM Folder $VMFolder ..."
    Move-VApp -Server $viConnection $NewVcVAppName -Destination (Get-Folder -Server $viConnection $VMFolder) | Out-File -Append -LiteralPath $verboseLogFile
}

if ( $deployNFSVM -or $deployNestedESXiVMs -or $deployVCSA) {
    Write-Log "Disconnecting from $VIServer ..."
    Disconnect-VIServer -Server $viConnection -Confirm:$false
}

if ($setupNewVC) {
    Write-Log "Connecting to the new VCSA ..."
    # The appliance was deployed moments ago on the isolated lab segment with a self-signed certificate that cannot be
    # pinned in advance, so -Force accepts it (trust on first use).
    $nestedVcCredential = New-LabCredential -UserName "administrator@$VCSASSODomainName" -Password $VCSASSOPassword -Name 'The nested VCSA SSO password'
    $vc = Connect-VIServer -Server $VCSAIPAddress -Credential $nestedVcCredential -WarningAction SilentlyContinue -Force

    $d = Get-Datacenter -Server $vc $NewVCDatacenterName -ErrorAction Ignore
    if ( -Not $d) {
        Write-Log "Creating Datacenter $NewVCDatacenterName ..."
        New-Datacenter -Server $vc -Name $NewVCDatacenterName -Location (Get-Folder -Type Datacenter -Server $vc) | Out-File -Append -LiteralPath $verboseLogFile
    }

    $c = Get-Cluster -Server $vc $NewVCVSANClusterName -ErrorAction Ignore
    if ( -Not $c) {
        Write-Log "Creating vSphere Cluster $NewVCVSANClusterName ..."
        New-Cluster -Server $vc -Name $NewVCVSANClusterName -Location (Get-Datacenter -Name $NewVCDatacenterName -Server $vc) -DrsEnabled | Out-File -Append -LiteralPath $verboseLogFile
    }

    if ($addESXiHostsToVC) {
        $NestedESXiHostnameToIPs.GetEnumerator() | Sort-Object -Property Value | Foreach-Object {
            $VMName = $_.Key
            $VMIPAddress = $_.Value

            $targetVMHost = $VMIPAddress
            if ($addHostByDnsName) {
                $targetVMHost = $VMName
            }
            Write-Log "Adding ESXi host $targetVMHost to Cluster ..."
            # -Force accepts the self-signed certificate of the nested ESXi host deployed moments ago (trust on first use)
            Add-VMHost -Server $vc -Location (Get-Cluster -Name $NewVCVSANClusterName) -User "root" -Password $VMPassword -Name $targetVMHost -Force | Out-File -Append -LiteralPath $verboseLogFile
        }
    }

    if ($configureESXiStorage) {
        $labDatastore = "LabDatastore"
        Write-Log "Adding NFS Storage ..."
        foreach ($vmhost in Get-Cluster -Server $vc | Get-VMHost) {
            $vmhost | New-Datastore -Nfs -Name $labDatastore -Path /mnt/${NFSVMVolumeLabel} -NfsHost $NFSVMIPAddress | Out-File -Append -LiteralPath $verboseLogFile
        }
    }

    if ($configureVDS) {
        $vds = New-VDSwitch -Server $vc  -Name $NewVCVDSName -Location (Get-Datacenter -Name $NewVCDatacenterName) -Mtu 1600
        $workloadVLANid = "${labNumber}00"
        New-VDPortgroup -Server $vc -Name $NewVCMgmtDVPGName -Vds $vds | Out-File -Append -LiteralPath $verboseLogFile
        New-VDPortgroup -Server $vc -Name $NewVCvMotionDVPGName -Vds $vds | Out-File -Append -LiteralPath $verboseLogFile
        New-VDPortgroup -Server $vc -Name $NewVCUplinkDVPGName -Vds $vds | Out-File -Append -LiteralPath $verboseLogFile
        New-VDPortgroup -Server $vc -Name $NewVCReplicationDVPGName -Vds $vds | Out-File -Append -LiteralPath $verboseLogFile
        New-VDPortgroup -Server $vc -Name $NewVCWorkloadDVPGName -VLanId $workloadVLANid -Vds $vds | Out-File -Append -LiteralPath $verboseLogFile

        foreach ($vmhost in Get-Cluster -Server $vc | Get-VMHost) {
            Write-Log "Adding $vmhost to $NewVCVDSName"
            $vds | Add-VDSwitchVMHost -VMHost $vmhost | Out-Null

            $vmhostNetworkAdapter = Get-VMHost $vmhost | Get-VMHostNetworkAdapter -Physical -Name vmnic1
            $vds | Add-VDSwitchPhysicalNetworkAdapter -VMHostNetworkAdapter $vmhostNetworkAdapter -Confirm:$false
        }
    }

    # Final configure and then exit maintanence mode in case patching was done earlier
    foreach ($vmhost in Get-Cluster -Server $vc | Get-VMHost) {
        # Disable Core Dump Warning
        Get-AdvancedSetting -Entity $vmhost -Name UserVars.SuppressCoredumpWarning | Set-AdvancedSetting -Value 1 -Confirm:$false | Out-File -Append -LiteralPath $verboseLogFile

        # Enable vMotion traffic
        $vmhost | Get-VMHostNetworkAdapter -VMKernel | Set-VMHostNetworkAdapter -VMotionEnabled $true -Confirm:$false | Out-File -Append -LiteralPath $verboseLogFile

        if ($vmhost.ConnectionState -eq "Maintenance") {
            Set-VMHost -VMhost $vmhost -State Connected -RunAsync -Confirm:$false | Out-File -Append -LiteralPath $verboseLogFile
        }
    }

    if ($deployWorkload) {
        Write-Log "Deploying Workload VMs ..."
        $vmhost = Get-Cluster -Server $vc | Get-VMHost | Select-Object -First 1
        $vcdatastore = Get-Datastore -Server $vc
        $appVMdns = "1.1.1.1"
        $appVMGateway = "10.${groupNumber}.1${labNumber}.129"
        $appVMIP = "10.${groupNumber}.1${labNumber}.128"

        $ovfconfig = Get-OvfConfiguration $PhotonOSOVA
        $ovfNetworkLabel = ($ovfconfig.NetworkMapping | Get-Member -MemberType Properties).Name
        $ovfconfig.NetworkMapping.$ovfNetworkLabel.value = $NewVCWorkloadDVPGName

        foreach ($i in 1..$NewVcWorkloadVMCount) {
            $VMName = "$NewVCWorkloadVMFormat$i"
            $a, $b, $c, $d = $appVMIP.Split(".")
            $d = [int]$d + $i+1
            $newappVMIP = "${a}.${b}.${c}.${d}"
            $ovfconfig.Common.guestinfo.dns.value = "$appVMdns"
            $ovfconfig.Common.guestinfo.gateway.value = "$appVMgateway"
            $ovfconfig.Common.guestinfo.ipaddress.value = "$newappVMip"
            $ovfconfig.Common.guestinfo.netmask.value = "27"
            
            Write-Log "Deploying $VMName with IP $newappVMIP ..."
            $vm = Import-VApp -Server $vc -Source $PhotonOSOVA -OvfConfiguration $ovfconfig -Name $VMName -VMHost $vmhost -Datastore $vcdatastore -DiskStorageFormat thin -Force    
            $vm | Start-VM -Server $vc -Confirm:$false | Out-Null
            Write-Log "$VMName deployed successfully and was powered on ..."
        }
    }

    if ($deployRouting) {
        $vmhost = Get-Cluster -Server $vc | Get-VMHost | Select-Object -First 1
        $vcdatastore = Get-Datastore -Server $vc
        
        $ovfconfig = Get-OvfConfiguration $RouterOVA

        # Primary network mapping
        $ovfNetworkLabel = ($ovfconfig.NetworkMapping | Get-Member -MemberType Properties).Name
        $ovfconfig.NetworkMapping.$ovfNetworkLabel.value = $NewVCMgmtDVPGName
   
        # Cloud Init
        $routerUserData = Get-Content -LiteralPath $RouterUserDataPath | Out-String
        $routerUserData = $routerUserData.Replace("__PRIMARY_IPADDRESS__", $RouterVMIPAddress)
        $routerUserData = $routerUserData.Replace("__PRIMARY_NETMASK__", $RouterVMPrefix)
        $routerUserData = $routerUserData.Replace("__PRIMARY_GATEWAY__", $VMGateway)
        $routerUserData = $routerUserData.Replace("__SECONDIP_ADDRESS__", "10.${groupNumber}.1${labNumber}.129")
        $routerUserData = $routerUserData.Replace("__SECONDARY_NETMASK__", "27")
        $routerUserData = $routerUserData.Replace("__ROUTER_PASSWORD__", $RouterVMPassword)

        # Prepare string for b64 encoding
        $routerUserDataBytes = [System.Text.Encoding]::UTF8.GetBytes($routerUserData)

        # OVF properties
        $ovfconfig.Common.hostname.value = $RouterVMHostname
        $ovfconfig.Common.instance_id.value = New-Guid
        $ovfconfig.Common.password.value = $RouterVMPassword
        $ovfconfig.Common.user_data.value = [Convert]::ToBase64String($routerUserDataBytes)

        Write-Log "Deploying Routing VM $RouterVMDisplayName ..."
        $vm = Import-VApp -Server $vc -Source $RouterOVA -OvfConfiguration $ovfconfig -Name $RouterVMHostname -VMHost $VMhost -Datastore $vcdatastore -DiskStorageFormat thin -Force

        Write-Log "Attaching Routing VM $RouterVMDisplayName to workload segment..."
        New-NetworkAdapter -VM $vm -Portgroup $NewVCWorkloadDVPGName -StartConnected | Out-File -Append -LiteralPath $verboseLogFile

        Write-Log "Powering On $RouterVMDisplayName ..."
        $vm | Start-Vm | Out-Null # wait for tools

        # Create static route on NSX segment to reach VM segment
        # Every NSX request below only succeeds against the pinned NSX Manager certificate (see Invoke-NsxtRequest)
        # Get Default T1 Gateway
        Write-Log "Getting NSX Default T1 Gateway from $nsxtHost ..."
        $t1Response = Invoke-NsxtRequest -Method GET -Path '/policy/api/v1/infra/tier-1s'
        $t1result = (ConvertFrom-Json $t1Response.Content).results | Where-Object { $_.display_name -like 'TNT**-T1' }
        $t1Name = [string]($t1result | Select-Object -First 1).display_name
        Assert-NsxtObjectId -Value $t1Name -Name 'Tier-1 gateway name'

        # Remove existing route with same name
        $routesResponse = Invoke-NsxtRequest -Method GET -Path "/policy/api/v1/infra/tier-1s/$t1Name/static-routes"
        $existingRoute = (ConvertFrom-Json $routesResponse.Content).results | Where-Object {
            $_.network -eq "10.${groupNumber}.1${labNumber}.128/27"
        } | Select-Object -First 1
        if ($existingRoute) {
            Write-Log "Removing an exisitng route with same network target"
            $existingRouteId = [string]$existingRoute.id
            Assert-NsxtObjectId -Value $existingRouteId -Name 'static route ID'
            Invoke-NsxtRequest -Method DELETE -Path "/policy/api/v1/infra/tier-1s/$t1Name/static-routes/$existingRouteId" | Out-Null
            Start-Sleep 15
        }
        
        $Body = @"
        {
            "display_name": "$NewVcVAppName",
            "network": "10.${groupNumber}.1${labNumber}.128/27",
            "next_hops":[
                {
                    "admin_distance":1,
                    "ip_address": "$RouterVMIPAddress"
                }
            ],
            "id":"$NewVcVAppName"
        }
"@
        $sRouteURL = "/policy/api/v1/infra/tier-1s/$t1Name/static-routes/$NewVcVAppName"
        $sRoute = Invoke-NsxtRequest -Method PUT -Path $sRouteURL -Body $Body
        Start-Sleep 15
        Write-Log "Static route $NewVcVAppName created....."
    }

    Write-Log "Disconnecting from new VCSA ..."
    Disconnect-VIServer $vc -Confirm:$false
}

$EndTime = Get-Date
$duration = [math]::Round((New-TimeSpan -Start $StartTime -End $EndTime).TotalMinutes, 2)

Write-Log " "
Write-Log " "
Write-Log "Nested SDDC Lab Deployment Complete!"
Write-Log " "
Write-Log "Nested Lab Info:"
Write-Log " - Group Number is $group"
Write-Log " - Lab Number is $lab"
Write-Log " - vCenter IP: $VCSAIPAddress"
Write-Log " - vCenter Admin: administrator@$VCSASSODomainName"
if ($labCredentialFile) {
    Write-Log " - vCenter Password: saved to $labCredentialFile (not shown here)"
}
else {
    Write-Log " - vCenter Password: the one supplied with -LabPassword"
}
Write-Log " "
Write-Log "Execution Summary"
Write-Log "-StartTime: $StartTime"
Write-Log "-EndTime: $EndTime"
Write-Log "-Duration: $duration minutes"