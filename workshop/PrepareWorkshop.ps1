###################################################################################################################################################

# Password requirements and password generation for the Group Accounts
#region Passwords

function Get-SecureRandomNumber {
    # Random number from 0 up to $Maximum - 1. Get-Random is not a cryptographically secure generator, so it is not used for passwords.
    param (
        [Parameter(Mandatory = $true)]
        [ValidateRange(1, 256)]
        [Int]$Maximum
    )

    # Bytes above the last complete multiple of $Maximum are discarded, so no number is more likely than another
    $limit = 256 - (256 % $Maximum)

    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $byte = New-Object byte[] 1
        do {
            $rng.GetBytes($byte)
        } while ($byte[0] -ge $limit)
        return ($byte[0] % $Maximum)
    }
    finally {
        $rng.Dispose()
    }
}

function New-RandomPassword {
    param (
        [Parameter()]
        [ValidateRange(14, 128)]
        [Int]$Length = 20
    )

    # Characters that are easy to mix up (0/O, 1/l/I) and characters that cmd.exe treats specially (the Azure CLI is a .cmd file) are left out
    $lower = "abcdefghijkmnpqrstuvwxyz"
    $upper = "ABCDEFGHJKLMNPQRSTUVWXYZ"
    $digits = "23456789"
    $symbols = "-_.+@#"
    $lettersAndDigits = $lower + $upper + $digits
    $all = $lettersAndDigits + $symbols

    # The Azure CLI reads a value that starts with '-' as an option (--password -abc fails), so the password starts with a letter or a digit
    $first = $lettersAndDigits[(Get-SecureRandomNumber -Maximum $lettersAndDigits.Length)]

    # One character of every kind, so every password has all four character classes, then the rest from all of them
    $rest = New-Object System.Collections.Generic.List[char]
    foreach ($set in @($lower, $upper, $digits, $symbols)) {
        $rest.Add($set[(Get-SecureRandomNumber -Maximum $set.Length)])
    }
    while ($rest.Count -lt ($Length - 1)) {
        $rest.Add($all[(Get-SecureRandomNumber -Maximum $all.Length)])
    }

    # Fisher-Yates shuffle, so the guaranteed characters are not always the first ones
    for ($i = $rest.Count - 1; $i -gt 0; $i--) {
        $j = Get-SecureRandomNumber -Maximum ($i + 1)
        $swap = $rest[$i]
        $rest[$i] = $rest[$j]
        $rest[$j] = $swap
    }

    return ("$first" + (-join $rest))
}

function Assert-StrongPassword {
    # Azure AD only asks for 8 characters. The Group Accounts are Contributors over the workshop resource groups, so more is required here.
    param (
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [String]$Password,

        [Parameter()]
        [String]$Description = "The password"
    )

    $minimumLength = 14
    $minimumCharacterClasses = 3

    $characterClasses = 0
    # -cmatch: -match ignores case, so '[a-z]' would also match upper case letters
    foreach ($pattern in @('[a-z]', '[A-Z]', '[0-9]', '[^a-zA-Z0-9\s]')) {
        if ($Password -cmatch $pattern) {
            $characterClasses++
        }
    }

    if (($Password.Length -lt $minimumLength) -or ($characterClasses -lt $minimumCharacterClasses)) {
        throw "$Description does not meet the password requirements: at least $minimumLength characters, with at least $minimumCharacterClasses of: lower case letters, upper case letters, digits and symbols."
    }
}

#endregion

###################################################################################################################################################

# Create or Delete Group Accounts in Azure AD
#region Create/Delete Group Accounts in Azure AD
function Initialize-GroupAccounts {

    param (
        [Parameter()]
        [string]$AccountPrefix = "GPSUS-Group", #Account Prefix, default: GPSUS-Group

        [Parameter(Mandatory)]
        [ValidateRange(1, 50)]
        [Int] $NumberOfGroups, #How many Groups?

        [Parameter()]
        [string]$Operation #Create, Delete, Disable
    )

    for ($i = 1; $i -le $numberOfGroups; $i++) {
        $username = $AccountPrefix + $i
        $password = New-RandomPassword
        $upn = $username + "@vmwaresales101outlook.onmicrosoft.com"
    
        if ($Operation -eq "Create" ) {
            az ad user create --display-name $username --password $password --user-principal-name $upn
            Write-Host User $upn created with password $password -ForegroundColor Green
        }
        elseif ($Operation -eq "Delete" ) {
            az ad user delete --id $upn
            Write-Host User $upn deleted successfully -ForegroundColor Green
        }
        else {
            #This code will not be executed. But left for future enhancement
            az ad user update --id $upn --account-enabled $false
            Write-Host User $upn disabled successfully -ForegroundColor Green
        }
    }

}

###################################################################################################################################################
# Execution Examples:
###################################################################################################################################################

#GPSUS-Group
<#
Initialize-GroupAccounts -AccountPrefix "GPSUS-Group" -NumberOfGroups 10 -Operation "Create"
Initialize-GroupAccounts -AccountPrefix "GPSUS-Group" -NumberOfGroups 10 -Operation "Delete"
#>

#GPS-Group
<#
Initialize-GroupAccounts -AccountPrefix "GPS-Group" -NumberOfGroups 10 -Operation "Create"
Initialize-GroupAccounts -AccountPrefix "GPS-Group" -NumberOfGroups 10 -Operation "Delete"
#>

#endregion

###################################################################################################################################################
###################################################################################################################################################

# Create Group Accounts, Assign Roles Permissions for Group user accounts on Azure Resource Groups for Workshop, and Delete Group Accounts
#region Create Group Accounts, Assign Roles Permissions for Group user accounts on Azure Resource Groups for Workshop, and Delete Group Accounts

function Get-SubscriptionId {

    <#
    $subsList = az account subscription list
    $subsListString = [system.String]::Join(" ", $subsList)
    $subsListJson = ConvertFrom-Json $subsListString
    #$subsListJson[0].id
    return $subsListJson[0].id
    #>
    
    return $(az account subscription list --query "[0].id" --output tsv)
}

function Set-GroupAccountsPermissionsAndPasswords {
    param (
        [Parameter()]
        [String]$Prefix,

        [Parameter(Mandatory = $true)]
        [String]$AccountPrefix,

        # The password of Group <n> is <PasswordPrefix><n>-AVS!, which has to be at least 14 characters long with 3 of the 4 character classes
        # (use a random prefix of 8 or more characters; it is the only part of the password that is not public)
        [Parameter()]
        [String]$PasswordPrefix,

        [Parameter(Mandatory = $true)]
        [ValidateSet(2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30, 32, 34, 36, 38, 40)]
        [Int]$NumberOfLabs,
   
        [Parameter()]
        [switch] $CreateAccounts = $false,

        [Parameter()]
        [switch] $ResetPasswords = $false,

        [Parameter()]
        [switch] $DeleteAccounts = $false
    )

    # Check the passwords before any account is created or changed
    if (-not $DeleteAccounts -and ($CreateAccounts -or $ResetPasswords)) {
        foreach ($x in 1..$NumberOfLabs) {
            Assert-StrongPassword -Password "$PasswordPrefix$x-AVS!" -Description "The password of Group $x (-PasswordPrefix, the group number and '-AVS!')"
        }
    }

    Write-Host "Script Started"

    #Create $AccountPrefix<x> accounts
    if ($CreateAccounts) {
        Initialize-GroupAccounts -AccountPrefix $AccountPrefix -NumberOfGroups $NumberOfLabs -Operation "Create"
    }

    #Delete $AccountPrefix<x> accounts
    if ($DeleteAccounts) {
        Initialize-GroupAccounts -AccountPrefix $AccountPrefix -NumberOfGroups $NumberOfLabs -Operation "Delete"
    }
    else {

        $ResourceGroupSuffix = "PrivateCloud", "Operational", "Network", "Jumpbox"
    
        #Check if number of labs is even. If it's odd, the logic will not proceed.
        if ($NumberOfLabs % 2 -eq 0) {

            $numbers = 1..$NumberOfLabs

            $subId = Get-SubscriptionId

            $pairs = @()
            for ($i = 0; $i -lt $numbers.Count; $i += 2) {
                if ($i + 1 -lt $numbers.Count) {
                    $pairs += , @($numbers[$i], $numbers[$i + 1])
                }
            }

            Write-Host "Number of Group Pairs:" $pairs.Count

            foreach ( $pair in $pairs ) {
                foreach ($x in $pair) {
                    Write-Host
                    Write-Host Group $x
                    $accountId = $AccountPrefix + $x + "@vmwaresales101outlook.onmicrosoft.com"
                    $accountPassword = "$PasswordPrefix$x-AVS!"
                    Write-Host $accountId
            
                    if ($CreateAccounts -or $ResetPasswords) {
                        #Resetting Group Accounts Passwords
                        Write-Host "Resetting account password with provided password prefix."
                        az ad user update --id $accountId --password $accountPassword --force-change-password-next-sign-in false
                    }

                    #Assiging permessions for the Group Accounts over Azure Resource Groups for each AVS Lab Environment
                    foreach ($y in $pair) {
                        #Write-Host $x $y
                        Write-Host "Assigning Contributor Role for account $accountId on Group$y's Azure Resources"
                    
                        #Start-Job -ScriptBlock {
                        foreach ($rgsfx in $ResourceGroupSuffix) {
                            $scope = $subId + "/resourceGroups/" + $Prefix + $y + "-" + $rgsfx
                            #Write-Host $scope
                            [void] (az role assignment create --assignee $accountId --role "Contributor" --scope $scope)
                        }
                        #}
                    }
            
                }

            }
        }
        else {
            Write-Host "Number of Labs is odd ( " + $pairs.Count + " ). Unable to create lab pairs!"
        }
    }
    Write-Host "Script Ended"
}

###################################################################################################################################################
# Execution Examples:
###################################################################################################################################################

#Run when workshop starts
#Set-GroupAccountsPermissionsAndPasswords -Prefix "GPSUS-TEST-" -AccountPrefix "GPSUS-Group" -PasswordPrefix "<random-prefix-of-8-or-more-characters>" -NumberOfLabs 4 -CreateAccounts
#or
#Set-GroupAccountsPermissionsAndPasswords -Prefix "GPSUS-TEST-" -AccountPrefix "GPS-Group" -PasswordPrefix "<random-prefix-of-8-or-more-characters>" -NumberOfLabs 4 -CreateAccounts

#Run after workshop ends
#Set-GroupAccountsPermissionsAndPasswords -AccountPrefix "GPSUS-Group" -NumberOfLabs 4 -DeleteAccounts
#or
#Set-GroupAccountsPermissionsAndPasswords -AccountPrefix "GPS-Group" -NumberOfLabs 4 -DeleteAccounts
#endregion

###################################################################################################################################################
###################################################################################################################################################

# Recycle one Group Account, Assign Roles for that Group user account on Azure Resource Groups for GPSUS Workshop
#region Recycle Group Account

# This helps in case a user setup MFA for the account
function Reset-GroupAccountPermissionsAndPassword {
    param (
        [Parameter(Mandatory = $true)]
        [String]$Prefix,
     
        [Parameter(Mandatory = $true)]
        [String]$AccountPrefix,

        [Parameter(Mandatory = $true)]
        [int]$AccountNumber,

        [Parameter(Mandatory = $true)]
        [String]$Password,

        [Parameter(Mandatory = $true)]
        [Int]$FirstLab,

        [Parameter(Mandatory = $true)]
        [Int]$SecondLab
    )

    # The existing user is deleted below, so check the new password first
    Assert-StrongPassword -Password $Password -Description "The value of -Password"

    Write-Host "Script Started"

    $username = $AccountPrefix + $AccountNumber
    $upn = $username + "@vmwaresales101outlook.onmicrosoft.com"

    #deleting existing user
    az ad user delete --id $upn

    #creating new user with same upn
    az ad user create --display-name $username --password $Password --user-principal-name $upn --force-change-password-next-sign-in false

    Write-Host User $upn recycled with password $password -ForegroundColor Green

    $subId = Get-SubscriptionId

    $ResourceGroupSuffix = "PrivateCloud", "Operational", "Network", "Jumpbox"
    
    $pair = @($FirstLab, $SecondLab)

    foreach ($y in $pair) {

        #Assiging permessions for the Group Accounts over Azure Resource Groups for each AVS Lab Environment

        Write-Host "Assigning Contributor Role for Account $upn on Group$y Azure Resource"
        
        foreach ($rgsfx in $ResourceGroupSuffix) {
            $scope = $subId + "/resourceGroups/" + $Prefix + $y + "-" + $rgsfx
            #Write-Host $scope
            [void] (az role assignment create --assignee $accountId --role "Contributor" --scope $scope)
        }
    }

    Write-Host "Script Ended"
}

###################################################################################################################################################
# Execution Examples:
###################################################################################################################################################

# Reset-GroupAccountPermissionsAndPassword -Prefix "<Resources-Prefix>" -AccountPrefix "<Group-Account-Number>" -AccountNumber <Group-Number> -Password "<Password-Value>" -FirstLab <lab1> -SecondLab <lab2>

# Reset-GroupAccountPermissionsAndPassword -Prefix "GPSUS-XYZ-" -AccountPrefix "GPSUS-Group" -AccountNumber 3 -Password "<at-least-14-characters-with-3-of-lower-upper-digits-symbols>" -FirstLab 3 -SecondLab 4

#endregion

###################################################################################################################################################
###################################################################################################################################################

# Delete Azure Resource Groups and their Resources
#region Delete Azure Resource Groups and their Resources

function Remove-WorkshopLabAzureResources {
    param (
        [Parameter()]
        [String]$Prefix,

        [Parameter()]
        [ValidateRange(1,[int]::MaxValue)]
        [Int]$FirstLabNumber = 1,

        [Parameter(Mandatory = $true)]
        [ValidateRange(1,[int]::MaxValue)]
        [Int]$NumberOfLabs
    )
    
    for ($i = $FirstLabNumber; $i -le $NumberOfLabs; $i++) {
        az group delete --no-wait --yes --name $Prefix$i-PrivateCloud
        az group delete --no-wait --yes --name $Prefix$i-Operational
        az group delete --no-wait --yes --name $Prefix$i-Network
        az group delete --no-wait --yes --name $Prefix$i-Jumpbox --force-deletion-types Microsoft.Compute/virtualMachines

        Write-Host "Resources for $Prefix$i deleted successfully"  -ForegroundColor Green
    }
}


###################################################################################################################################################
# Execution Examples:
###################################################################################################################################################

#Remove-WorkshopLabAzureResources -Prefix "GPSUS-XYZ-" -FirstLabNumber 1 -NumberOfLabs 6

###################################################################################################################################################

#endregion

###################################################################################################################################################
###################################################################################################################################################