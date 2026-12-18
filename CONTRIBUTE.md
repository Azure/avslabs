## Contributing

This project welcomes contributions and suggestions.  Most contributions require you to agree to a
Contributor License Agreement (CLA) declaring that you have the right to, and actually do, grant us
the rights to use your contribution. For details, visit https://cla.opensource.microsoft.com.

When you submit a pull request, a CLA bot will automatically determine whether you need to provide
a CLA and decorate the PR appropriately (e.g., status check, comment). Simply follow the instructions
provided by the bot. You will only need to do this once across all repos using our CLA.

This project has adopted the [Microsoft Open Source Code of Conduct](https://opensource.microsoft.com/codeofconduct/).
For more information see the [Code of Conduct FAQ](https://opensource.microsoft.com/codeofconduct/faq/) or
contact [opencode@microsoft.com](mailto:opencode@microsoft.com) with any additional questions or comments.

## Updating the scripts

The scripts of this repository download each other and run with high privileges, so every download is checked against a SHA-256 that is recorded in the script that downloads it (`bootstrap.ps1` records the one of `bootstrap-nestedlabs.ps1`, and `bootstrap-nestedlabs.ps1` records the ones of `labdeploy.ps1` and `router-userdata.yaml`).
After you change `labdeploy.ps1`, `router-userdata.yaml` or `bootstrap-nestedlabs.ps1`, run the following command and commit its result together with your change; otherwise the bootstrap stops on purpose, because the downloaded file no longer matches:

```powershell
./scripts/Update-ScriptHashes.ps1
```

`./scripts/Update-ScriptHashes.ps1 -Check` only reports recorded values that are out of date. Files are downloaded from the `main` branch through raw.githubusercontent.com, which can serve a cached copy for a few minutes after a merge, so a deployment that starts right after a merge may fail the check once. Run `bootstrap.ps1` again a few minutes later.
