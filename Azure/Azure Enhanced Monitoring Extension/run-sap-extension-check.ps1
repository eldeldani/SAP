param(
    [string]$OutputFile = (Join-Path $PSScriptRoot "sap-extension-results.csv")
)

$checkScript = Join-Path $PSScriptRoot "check-sap-extension.ps1"

if (-not (Test-Path -LiteralPath $checkScript -PathType Leaf)) {
    Write-Error "Check script not found: $checkScript"
    exit 2
}

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    Write-Error "Azure CLI was not found in PATH."
    exit 2
}

# Subscription, resource group, landscape and VM configuration.
$landscapes = @(
    [PSCustomObject]@{
        Landscape     = "S4HANA - PPR"
        Subscription  = "EU05-KHE-SAP-NONPROD"
        ResourceGroup = "d500rgew004"
        VMNames       = @(
            "d500vmew017", "d500vmew018", "d500vmew019",
            "d500vmew020", "d500vmew021", "d500vmew022",
            "d500vmew023", "d500vmew024", "d500vmew026",
            "d500vmew027"
        )
    },
    [PSCustomObject]@{
        Landscape     = "SAP SNC - SNQ"
        Subscription  = "EU05-KHE-SAP-NONPROD"
        ResourceGroup = "d500rgew004"
        VMNames       = @("d500vmew025", "d500vmew028")
    },
    [PSCustomObject]@{
        Landscape     = "SAP SNC - SND"
        Subscription  = "EU05-KHE-SAP-NONPROD"
        ResourceGroup = "d500rgew004"
        VMNames       = @("d500vmew016")
    },
    [PSCustomObject]@{
        Landscape     = "SAP Content Server - KCD"
        Subscription  = "EU05-KHE-SAP-NONPROD"
        ResourceGroup = "d500rgew004"
        VMNames       = @("d500vmew006")
    },
    [PSCustomObject]@{
        Landscape     = "S4HANA - PRD"
        Subscription  = "EU06-KHE-SAP-PROD"
        ResourceGroup = "p500rgew007"
        VMNames       = @(
            "p500vmew012", "p500vmew013", "p500vmew014",
            "p500vmew015", "p500vmew016", "p500vmew017",
            "p500vmew018", "p500vmew019", "p500vmew020",
            "p500vmew021"
        )
    },
    [PSCustomObject]@{
        Landscape     = "SAP PO - POP"
        Subscription  = "EU06-KHE-SAP-PROD"
        ResourceGroup = "p500rgew007"
        VMNames       = @("p500vmew022", "p500vmew023")
    },
    [PSCustomObject]@{
        Landscape     = "SAP SNC - SNP"
        Subscription  = "EU06-KHE-SAP-PROD"
        ResourceGroup = "p500rgew007"
        VMNames       = @("p500vmew024", "p500vmew025")
    },
    [PSCustomObject]@{
        Landscape     = "SAP Content Server - KCP"
        Subscription  = "EU06-KHE-SAP-PROD"
        ResourceGroup = "p500rgew007"
        VMNames       = @("p500vmew026")
    },
    [PSCustomObject]@{
        Landscape     = "SAP HANA Cockpit - H4C"
        Subscription  = "EU06-KHE-SAP-PROD"
        ResourceGroup = "p500rgew007"
        VMNames       = @("p500vmew028")
    }
)

$results = [System.Collections.Generic.List[object]]::new()
$exitCode = 0
$selectedSubscription = $null

foreach ($landscape in $landscapes) {
    Write-Host "Checking $($landscape.Landscape)..."

    # Select the subscription only when it changes.
    if ($selectedSubscription -ne $landscape.Subscription) {
        az account set `
            --subscription $landscape.Subscription `
            --only-show-errors

        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Could not select subscription $($landscape.Subscription)."
            $selectedSubscription = $null
            $exitCode = 2

            foreach ($vm in $landscape.VMNames) {
                $results.Add([PSCustomObject]@{
                    Landscape         = $landscape.Landscape
                    Subscription      = $landscape.Subscription
                    ResourceGroup     = $landscape.ResourceGroup
                    VM                = $vm
                    Result            = "ERROR"
                    ExtensionName     = "-"
                    HandlerType       = "-"
                    ProvisioningState = "-"
                })
            }

            continue
        }

        $selectedSubscription = $landscape.Subscription
    }

    foreach ($vm in $landscape.VMNames) {
        try {
            $vmResults = @(
                & $checkScript `
                    -ResourceGroup $landscape.ResourceGroup `
                    -VMNames @($vm)
            )
            $checkExitCode = $LASTEXITCODE

            if ($vmResults.Count -eq 0) {
                throw "The check script returned no results."
            }
			
			foreach ($row in $vmResults) {
				$required = @(
					"VM",
					"Result",
					"ExtensionName",
					"HandlerType",
					"ProvisioningState"
				)

				foreach ($property in $required) {
					if ($row.PSObject.Properties.Name -notcontains $property) {
						throw "Check script returned an unexpected object without '$property'. Remove Format-Table from the check script's output."
					}
				}

				if ([string]::IsNullOrWhiteSpace([string]$row.VM) -or
					$row.Result -notin @("PRESENT", "ABSENT", "ERROR")) {
					throw "Check script returned an invalid VM or result for $vm."
				}
			}

            foreach ($row in $vmResults) {
                $results.Add([PSCustomObject]@{
                    Landscape         = $landscape.Landscape
                    Subscription      = $landscape.Subscription
                    ResourceGroup     = $landscape.ResourceGroup
                    VM                = $row.VM
                    Result            = $row.Result
                    ExtensionName     = $row.ExtensionName
                    HandlerType       = $row.HandlerType
                    ProvisioningState = $row.ProvisioningState
                })
            }

            if ($checkExitCode -eq 2) {
                $exitCode = 2
            }
            elseif ($checkExitCode -eq 1 -and $exitCode -eq 0) {
                $exitCode = 1
            }
            elseif ($checkExitCode -notin @(0, 1, 2)) {
                Write-Warning "Unexpected exit code for ${vm}: $checkExitCode"
                $exitCode = 2
            }
        }
        catch {
            Write-Warning "Check failed for ${vm}: $_"

            $results.Add([PSCustomObject]@{
                Landscape         = $landscape.Landscape
                Subscription      = $landscape.Subscription
                ResourceGroup     = $landscape.ResourceGroup
                VM                = $vm
                Result            = "ERROR"
                ExtensionName     = "-"
                HandlerType       = "-"
                ProvisioningState = "-"
            })

            $exitCode = 2
        }
    }
}

if ($results.Count -eq 0) {
    Write-Error "No results were collected; no CSV file was written."
    exit 2
}

try {
    $results |
        Export-Csv -LiteralPath $OutputFile -NoTypeInformation `
            -Encoding UTF8 -ErrorAction Stop

    $results | Format-Table -AutoSize
    Write-Host "Results saved to: $OutputFile"
}
catch {
    Write-Error "Could not write the CSV file: $_"
    exit 2
}

exit $exitCode
