# AVS LAB Automation

This repo has all necessary scripts and artifacts that you need to deploy AVS Lab with nested VMware-based environments.
> [!IMPORTANT]
> Nested virtualization is not supported by neither VMware nor Microsoft. It's used here for the sake of testing certain scenarios in Lab environment.

## Background

Deploying Azure VMware Solution (AVS) in Azure is feasible through multiple mechanisms (Portal/CLI/PowerShell). However, that alone is not enough to practice various exercises to become familiar with the service capabilities. There is a need for an on-premises VMware environment that has connectivity to the AVS private cloud. This, in fact, has been challenging to afford for the purpose of skilling as those resources typically cannot be provisioned on-demand for training or skilling purposes.

To address this issue, AVS Nested Labs has been introduced. It provides organizations and experts with a solution to overcome the challenge of not having an on-premises VMware-based environment. With AVS Nested Labs, you can set up a virtual environment that is similar to on-premises environment, without the need for physical hardware, and still be able to perform your tests and exercises in a safe and isolated environment.

Thus, the solution was to create automation package that will deploy AVS based on Enterprise Scale for Landing Zone templates and run PowerShell scripts that can provision **nested labs** within AVS Private Cloud to server the purpose of on-premises environment.

![highleveldiagram](images/Lab%20Diagram.png)

## Instructions

### Prerequisites

1. Azure CLI: You can download it from [here](https://aka.ms/azurecli).
2. AVS 3-Node Quota available in an Azure Subscription.
3. Permissions, one of the following:
   - Azure RBAC role: **Owner** at Azure Subscription level (scope).
   - Azure RBAC roles: **Contributor** and **User Access Administrator** at Azure Subscription level (scope).
   - Deploy AVS separately, highly recommended through [AVS Accelerator](https://aka.ms/avsenterprisescalerepo), then jump to this [section](#what-if-i-already-have-avs-deployed-can-i-just-provision-the-nested-labs).

### Before you deploy

  1. Decide if you want to deploy a [single](./bicep/ESLZDeploy.Single.LAB.deploy.bicep) AVS Private Cloud (SDDC) , or [multiple](./bicep/ESLZDeploy.LAB.deploy.bicep) AVS Private Clouds.
  2. Review the parameters file, that corresponds to your deployment, to make sure you have the right parameters for the deployment. In other words, this depends if you are just deploying a single AVS Private Cloud (SDDC) or multiple ones.
  3. Based on your choice, you can use the instructions in the section below to kick-off the deployment.

### Deployment

Here are the steps you need to take to deploy AVS Lab with nested VMware lab environments.

1. [Clone](https://docs.github.com/en/repositories/creating-and-managing-repositories/cloning-a-repository) this repository.

   ```powershell
   git clone https://github.com/Azure/avslabs.git
   ```

2. Change directory to 'bicep' directory.

   ```powershell
   cd .\bicep\
   ```

3. Update Parameters File

> [!NOTE]
> Make sure to update the the parameter file with the right values, such as: **NumberOfAVSInstances**, **NumberOfNestedLabsInAVS**, **Prefix**, **Location**, **AlertEmails**, etc...

4. Execute the Deployment

   **From Azure CLI run the deployment command as in the following examples.**

> [!NOTE]
> Make sure to provide the a unique **name** for the deployment, the right **location**, your deployment choice **bicep file** and the corresponding **parameter file**.

   ```azurecli
   az deployment sub create -n "<deployment-unique-name" -l "<location>" -f "<bicep-template-file-name>" -p "<corresponding-parameter-file>" --no-wait

   #An example for **single lab** deployment:
   az deployment sub create -n "AVS-LAB-2023-02-15" -l "brazilsouth" -f "ESLZDeploy.Single.LAB.deploy.bicep" -p "ESLZDeploy.Single.LAB.deploy.bicep.parameters.json" --no-wait

   #An example for **multiple lab** deployment:
   az deployment sub create -n "AVS-LAB-2023-02-15" -l "brazilsouth" -f "ESLZDeploy.LAB.deploy.bicep" -p "ESLZDeploy.LAB.deploy.bicep.parameters.json" --no-wait
   ```

For a reference to *az* deployment command, see [this](https://learn.microsoft.com/en-us/cli/azure/deployment/sub?view=azure-cli-latest#az-deployment-sub-create)

## What if I already have AVS deployed? Can I just provision the nested lab/s?

Yes, you can! 💡

### What you will need (requirements)?

> [!NOTE]
> You can use Azure Cloud Shell to run the script examples in step #2 and #3.

1) AVS Private Cloud deployed.

1) **Internet access** (outbound) from AVS Private Cloud (SDDC). It could be through managed SNAT, or though more complicated setup (e.g. using Firewalls and NVA).
   
   Follow the documented instructions on [how to enable SNAT Internet outbound access from the Azure Portal](https://learn.microsoft.com/azure/azure-vmware/enable-managed-snat-for-workloads). Your should see something similar to the following screenshot. ![avssnatinternetaccess](images/internet-access-snat.png)

1) A deployed Jumpbox VM that can reach out to AVS Private Cloud.

   ```powershell
   #Example
   $jumpboxVMName = "AVSJumpBox"
   $jumpboxVMResourceGroup = "Management-RG"
   az vm identity assign -g $jumpboxVMResourceGroup -n $jumpboxVMName
   # $spID=$(az vm identity assign -g $jumpboxVMResourceGroup -n $jumpboxVMName --query systemAssignedIdentity --out tsv)
   ```

1) System Assigned Managed Identity **enabled on the Jumpbox**.

> [!IMPORTANT]
> Your account need to have Owner role over AVS Private Cloud, or at least User Access Administrator role in order to assign the Jumpbox Managed Identity permission over AVS Private Cloud.

1) **Assign the Jumpbox Managed Identity a Contributor Role over AVS Private Cloud**.

   ```powershell
   #Example:
   
   $jumpboxVMName = "AVSJumpBox"
   $avsPrivateCloudName = "AVS-SDDC"
   
   $spID=$(az resource list -n $jumpboxVMName --query [*].identity.principalId --out tsv)
   $avsPrivateCloudId = $(az resource list -n $avsPrivateCloudName  --query [*].id --out tsv)
   
   if($spID -ne $null) { 
     az role assignment create --assignee $spID --role 'Contributor' --scope $avsPrivateCloudId
   } else {
     Write-Error -Message "The VM does not have System assigned managed identity. Please check previous step!"
   }
   ```

1) At Jumpbox VM, download [bootstrap.ps1](https://raw.githubusercontent.com/Azure/avslabs/main/scripts/bootstrap.ps1) script and store it in **C:\Temp** directory.
   You can run the command below from Command Prompt to download **boostrap.ps1**:

   ```powershell
   powershell.exe -ExecutionPolicy Unrestricted -Command "New-Item -Path C:\ -Name Temp -ItemType Directory -ErrorAction Ignore; Invoke-WebRequest -Uri https://raw.githubusercontent.com/Azure/avslabs/main/scripts/bootstrap.ps1 -OutFile C:\Temp\bootstrap.ps1; Unblock-File -Path C:\Temp\bootstrap.ps1"
   ```

   `bootstrap.ps1` restricts **C:\Temp** to SYSTEM and the local Administrators group, because that folder holds scripts that run as SYSTEM and the lab credentials. Use an elevated (Run as administrator) session to run it, and to open files from that folder afterwards.

1) At Jumpbox VM, you may need to install [Microsoft Visual C++ Redistributable](https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist?view=msvc-170#latest-microsoft-visual-c-redistributable-version) if it is not installed already.


### How to execute? 🧑🏻‍💻

   1) From Jumpbox VM, open Command Prompt (cmd.exe).
   2) Change directory to C:\Temp by running:

      ```powershell
      cd c:\Temp
      ```

   3) Validate that **bootstrap.ps1** exits and the file extension is **.ps1** not .txt for example
   4) Run this command, but first make sure you setup the appropriate **GroupNumber** (keep it 1 if you are not sure), and required number of nested lab environments: **NumberOfNestedLabs**.

> [!NOTE]
> If you are using **Azure Government**, please add **-IsAzureGovernment** switch parameter to the command

> [!WARNING]
> When specifying **GroupNumber**, be aware that the number will be used to generate the IP address space for the nested lab. If it conficts with the IP CIDR block of AVS Private Cloud management or your vNET, then choose a different GroupNumber. For example, if your AVS SDDC IP CIDR block is 10.1.8.0/22 and your vNET IP CIDR block is 10.2.0.0/16, then avoid using GroupNumber 1 or 2, instead use 3 or any other number (<255).

> [!CAUTION]
> Make sure AVS Private Cloud has Internet outbound access (e.g. through managed SNAT)

   ```powershell
   powershell.exe -ExecutionPolicy Unrestricted -File bootstrap.ps1 -GroupNumber 1 -NumberOfNestedLabs 1 -automated
   ```

   5) **You can track progress** by keeping an eye on `bootstrap.log` and `bootstrap-nestedlabs.log` which will be created in **C:\Temp** directory.

      <img src="images/bootstrap.png" alt="bootstrap-log" width="500" />

      <img src="images/bootstrap-nestedlabs.png" alt="bootstrap-nestedlabs-log" width="500" />

   6) Note that the Jumpbox VM will be **rebooted** after `bootstrap.ps1` is done executing. A task will be created at Windows Task Scheduler. The task will be triggered at Windows startup, and it will execute `bootstrap-nestedlabs.ps1`. At the end of the execution that Task will be **disabled**. If you want to avoid using the scheduled task method, see [Deploy out of a ScheduledTask context](#deploy-out-of-a-scheduledtask-context) section.

      <img src="images/scheduled-task-before-execution.png" alt="scheduled-task-before-execution" width="400" />
      
      <img src="images/scheduled-task-after-execution.png" alt="scheduled-task-after-execution" width="400" />


### What is the final result? 🤔

   The final result should be similar to what you see in the screenshot below. Notice the logs path. Also, notice the the nested lab vCenter IP address (i.e., 10.1.1.2), because GroupNumber was set to 1 and NumberOfNestedLabs was set to 1. ![screenshot](images/final-screenshot.png)

## How to execute without the need for System Assigned Managed Identity?

In case you cannot deploy a System Assigned Managed Identity on the Jumpbox VM used to deploy resources, see the following process:

First, prerequisites:
   1) Make sure you enable Internet (outbound) access on your AVS private cloud. [Steps are here](https://learn.microsoft.com/azure/azure-vmware/enable-managed-snat-for-workloads#set-up-outbound-internet-access-by-using-the-managed-snat-service)

Then, here are the steps you need to perform:

   1) At the Jumpbox VM, create file `C:\Temp\nestedlabs.yml` with the following content and replace the values with the ones matching your environment:

      ```yaml
      AVSvCenter:
         IP: "X.Y.Z.2" # Please enter the IP for AVS vCenter, do not include https:// or any slashes
         Username: "cloudadmin@vsphere.local" # AVS vCenter Username, should be consistent
         Password: "passwordvalue" #Enter the password for the cloudadmin@vsphere.local
         CertificateThumbprint: "" # Keep the quotes. Thumbprint of the AVS vCenter certificate, see below
      AVSNSXT:
         IP: "X.Y.Z.3" # Please enter the IP for AVS NSX Manager, do not include https:// or any slashes
         Username: "cloudadmin" # NSX Username from the Azure portal
         Password: "passwordvalue" # #Enter the password for the cloudadmin
         CertificateThumbprint: "" # Keep the quotes. Thumbprint of the AVS NSX Manager certificate, see below
      ```

      The deployment only connects to AVS vCenter and NSX Manager when they present the certificate with the **CertificateThumbprint** you provide. Get both thumbprints from the AVS Private Cloud (keep the quotes around the values in the file):

      ```powershell
      az vmware private-cloud show --resource-group <resource-group> --name <private-cloud> --query "{vcenter:vcenterCertificateThumbprint, nsxt:nsxtCertificateThumbprint}"
      ```

      If you leave a thumbprint empty, the certificate of that endpoint has to be trusted by the Jumpbox VM, otherwise the deployment stops.

   2) Open Command Prompt (cmd.exe).
   3) Change directory to C:\Temp by running:

      ```powershell
      cd c:\Temp\
      ```

   4) Validate that **bootstrap.ps1** exits and the file extension is **.ps1** not .txt for example.

      ```powershell
      dir
      ```

   5) Run the following command, but first make sure you setup the appropriate **GroupNumber** (keep it 1 if you are not sure), and required number of nested lab environments: **NumberOfNestedLabs**.

> [!NOTE]
> If you are using **Azure Government**, please add **-IsAzureGovernment** switch parameter to the command

> [!CAUTION]
> Make sure AVS Private Cloud has Internet outbound access (e.g. through managed SNAT)

   ```powershell
   powershell.exe -ExecutionPolicy Unrestricted -File bootstrap.ps1 -GroupNumber 1 -NumberOfNestedLabs 1 -automated
   ```

## Troubleshoot

### Known causes of issues
1) Make sure you don't have overlapping IP addresses between nested lab environment 10.X.Y.0/16 and the following:
   1) AVS Private Cloud **management IP CIDR block**
   1) NSX **network segments IP CIDR blocks** for workloads running on AVS Private Cloud
   1) Azure Virtual Network (or vWAN Hub) **IP CIDR block**
1) AVS Private Cloud has Internet (outbound) access enabled. Usually through Managed SNAT if this is only for testing purposes.
1) Make sure you are using the right credentials to access nested lab vCenter. Should be:
   - Address: https://10.X.Y.2 , where X represent your team (group) number and Y is the instance number. For example, team/group 1, instance 2, will be: https://10.1.2.2
   - Username: **administrator@avs.lab**
   - Password: a random password is generated for every nested lab, and saved to `C:\Temp\avs-embedded-labs-auto\nested-lab-X-Y-credentials.txt` (X is the group number and Y the lab number). Open the file from an elevated session; the password is not written to the logs. If you run `labdeploy.ps1` yourself, you can choose the password with `-LabPassword (Read-Host -AsSecureString "Lab password")`.
1) Worst case, try redeploying with different X, Y values. Before you proceed with further troubleshooting.

### How to delete nested labs?

You may want to clean nested labs as they could have already consumed and you would like to start from scratch without redeploying AVS Private Cloud, or deploying the nested labs could have failed while you are deploying them, so you need to clean failed labs and start over. Here are the steps to do so:

1) Go to **vCenter** Portal -> **Inventory** view, then find the 'NestedLabs' **Resource Pool**.
2) Right click on the desired nested lab **vApp**. And **Power Off** all VMs that resides inside the **vApp**.

   ![screenshot](images/cleanup-nestedlabs.png)

3) Delete the nested lab vApp; right-click and choose **Delete from Disk**.

   ![screenshot](images/cleanup-nestedlabs-vapp.png)

4) Delete the Resource Pool 'NestedLabs'.

   ![screenshot](images/cleanup-nestedlabs-rp.png)

5) Go to NSX Management Console -> Go to Segments.
6) Delete any segments created for the NestedLabs (i.e.: Group-1-1-**NestedLab**).

### Deploy out of a ScheduledTask context

> [!CAUTION]
> Make sure AVS Private Cloud has Internet outbound access (e.g. through managed SNAT)

You can run `bootstrap.ps1` without parameter `-automated` to initiate a deployment that will not use a ScheduleTask nor reboot the Jumpbox.

   ```powershell
   powershell.exe -ExecutionPolicy Unrestricted -File bootstrap.ps1
   ```

You can then Open a PowerShell 7 session to run the deployment script:

   ```powershell
   pwsh.exe -ExecutionPolicy Unrestricted -WorkingDirectory "c:\temp" -File "c:\temp\bootstrap-nestedlabs.ps1" -GroupId X -Labs Y
   ```

### Restart a deployment from a specific lab index

In case of failure during the labs deployment, you can restart the deployment process from a specific lab index by using `bootstrap-nestedlabs.ps1` and parameter `-ReStartIndex X`.

> [!NOTE]
> You will need to use the clean up process from above to remove existing data from the labs you want to retry the creation if some resources where already deployed.

```powershell
# if you need to (re)deploy lab 5 to 6 only:
c:\temp\bootstrap-nestedlabs.ps1 -GroupId X -Labs 6 -ReStartIndex 5
```

## Security

- **Downloads are verified.** `bootstrap.ps1` only runs the `bootstrap-nestedlabs.ps1` whose SHA-256 it has recorded, and `bootstrap-nestedlabs.ps1` only runs the `labdeploy.ps1` (and only uses the `router-userdata.yaml`) whose SHA-256 it has recorded. The Ubuntu OVA is checked against the SHA-256 list that is published next to it. When a check fails, the file is discarded and the deployment stops. The SHA-256 of the lab zip package and of the Chocolatey installer are written to `bootstrap.log`; set `$PackageSha256` or `$ChocolateyInstallerSha256` in `bootstrap.ps1` to only accept a specific one.
- **Files are protected.** `C:\Temp` and `C:\Temp\avs-embedded-labs-auto` (which holds the nested lab credentials files and the copy of `nestedlabs.yml` used by the deployment) are only accessible to SYSTEM and the local Administrators group. Nested lab passwords are generated randomly, are never hard-coded, and are not written to the logs.
- **Tools are not looked up in the `PATH`.** PowerShell 7 and 7-Zip are started from their installation folders, and the deployment does not depend on the current directory.
- **AVS endpoints are validated.** The AVS vCenter and NSX Manager addresses have to be an IP address or a fully qualified host name, and the deployment only connects to them when they present the certificate with the configured thumbprint.

If you change a script of this repository, see [CONTRIBUTE.md](CONTRIBUTE.md) to keep the recorded SHA-256 values up to date.

## Disclaimer

This is not official Microsoft documentation or software.
This is not an endorsement or a sign-off of an architecture or a design.
This code-sample is provided "AS IT IS" without warranty of any kind, either expressed or implied, including but not limited to the implied warranties of merchantability and/or fitness for a particular purpose.
This sample is not supported under any Microsoft standard support program or service.
Microsoft further disclaims all implied warranties, including, without limitation, any implied warranties of merchantability or fitness for a particular purpose.
The entire risk arising out of the use or performance of the sample and documentation remains with you.
In no event shall Microsoft, its authors, or anyone else involved in the creation, production, or delivery of the script be liable for any damages whatsoever (including, without limitation, damages for loss of business profits, business interruption, loss of business information, or other pecuniary loss) arising out of the use of or inability to use the sample or documentation, even if Microsoft has been advised of the possibility of such damages
