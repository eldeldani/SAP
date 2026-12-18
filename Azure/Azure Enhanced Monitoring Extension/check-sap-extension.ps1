param(
    [Parameter(Mandatory = $true)]
    [string]$ResourceGroup,

    [Parameter(Mandatory = $true)]
    [string[]]$VMNames
)

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    Write-Error "Azure CLI was not found. Install it and ensure 'az' is in your PATH."
    exit 2
}

$results = @()
$exitCode = 0

foreach ($vm in $VMNames) {
    # Check that the VM exists and is accessible before listing extensions.
    az vm show `
        --resource-group $ResourceGroup `
        --name $vm `
        --output none `
        --only-show-errors

    if ($LASTEXITCODE -ne 0) {
        $results += [PSCustomObject]@{
            VM                = $vm
            Result            = "ERROR"
            ExtensionName     = "-"
            HandlerType       = "-"
            ProvisioningState = "-"
        }
        $exitCode = 2
        continue
    }

    $json = az vm extension list `
        --resource-group $ResourceGroup `
        --vm-name $vm `
        --output json `
        --only-show-errors

    if ($LASTEXITCODE -ne 0) {
        $results += [PSCustomObject]@{
            VM                = $vm
            Result            = "ERROR"
            ExtensionName     = "-"
            HandlerType       = "-"
            ProvisioningState = "-"
        }
        $exitCode = 2
        continue
    }

    try {
        $extensions = ConvertFrom-Json -InputObject ($json -join "`n") -ErrorAction Stop
        $matches = @(
            $extensions | Where-Object {
                (
                    $_.publisher -eq "Microsoft.OSTCExtensions" -and
                    $_.typePropertiesType -eq "AzureEnhancedMonitorForLinux"
                ) -or (
                    $_.publisher -eq "Microsoft.AzureCAT.AzureEnhancedMonitoring" -and
                    $_.typePropertiesType -in @(
                        "AzureCATExtensionHandler",
                        "MonitorX64Linux",
                        "MonitorX64Windows"
                    )
                )
            }
        )
    }
    catch {
        Write-Warning "Could not parse extension data for VM '$vm': $_"
        $results += [PSCustomObject]@{
            VM                = $vm
            Result            = "ERROR"
            ExtensionName     = "-"
            HandlerType       = "-"
            ProvisioningState = "-"
        }
        $exitCode = 2
        continue
    }

    if ($matches.Count -eq 0) {
        $results += [PSCustomObject]@{
            VM                = $vm
            Result            = "ABSENT"
            ExtensionName     = "-"
            HandlerType       = "-"
            ProvisioningState = "-"
        }
        if ($exitCode -eq 0) {
            $exitCode = 1
        }
    }
    else {
        foreach ($extension in $matches) {
            $results += [PSCustomObject]@{
                VM                = $vm
                Result            = "PRESENT"
                ExtensionName     = $extension.name
                HandlerType       = $extension.typePropertiesType
                ProvisioningState = $extension.provisioningState
            }
        }
    }
}

$results
exit $exitCode