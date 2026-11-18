# ============================================================
# Compare SAP Profile Parameters
#
# Source Profile : DEFAULT_source.txt
# Target Profile : DEFAULT_target.txt
#
# Logic:
# - If parameter exists in target profile:
#       Compare source vs target value.
#
# - If parameter does not exist in target profile:
#       Run:
#       sappfpar pf=<targetprofile> check <parameter>
#
#       Use returned value as effective SAP value.
#
# Report:
# - Target Smaller
# - Inherited Smaller
# - Inherited OK
# - Missing Completely
#
# Output:
#       ProfileComparison.csv
#
# ============================================================

$SourceFile    = "DEFAULT_source.txt"
$TargetFile    = "DEFAULT_target.txt"
$TargetProfile = "DEFAULT.PFL"

$OutputCsv = "ProfileComparison.csv"

# ============================================================
# Load Profile File
# ============================================================

function Load-Profile {

    param([string]$File)

    $Params = @{}

    Get-Content $File | ForEach-Object {

        $Line = $_.Trim()

        if ([string]::IsNullOrWhiteSpace($Line)) { return }
        if ($Line.StartsWith("#")) { return }
        if ($Line.StartsWith("*")) { return }

        if ($Line -match '^(.+?)\s*=\s*(.+)$') {

            $Name  = $matches[1].Trim().ToLower()
            $Value = $matches[2].Trim()

            $Params[$Name] = $Value
        }
    }

    return $Params
}

# ============================================================
# Convert numeric SAP values
# ============================================================

function Convert-SapNumber {

    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $null
    }

    $Value = $Value.Trim()

    if ($Value -match '^(\d+)$') {
        return [Int64]$matches[1]
    }

    if ($Value -match '^(\d+)([KMGT])$') {

        $Num = [Int64]$matches[1]

        switch ($matches[2].ToUpper()) {

            "K" { return $Num * 1KB }
            "M" { return $Num * 1MB }
            "G" { return $Num * 1GB }
            "T" { return $Num * 1TB }
        }
    }

    return $null
}

# ============================================================
# Get Effective Value Using sappfpar
# ============================================================

function Get-EffectiveValue {

    param(
        [string]$Profile,
        [string]$Parameter
    )

    try {

        $Output = & sappfpar "pf=$Profile" check $Parameter 2>&1

        foreach ($Line in $Output) {

            $Line = [string]$Line
            $Line = $Line.Trim()

            if ([string]::IsNullOrWhiteSpace($Line)) {
                continue
            }

            #
            # Example:
            # 3 PHYS_MEMSIZE User: 90% SAP: 32766
            #
            if ($Line -match 'SAP:\s*(.+)$') {
                return $matches[1].Trim()
            }

            #
            # Example:
            # 2000000000
            #
            if ($Line -match '^\d+$') {
                return $Line
            }

            #
            # Example:
            # true / false / on / off
            #
            if ($Line -match '^(true|false|yes|no|on|off)$') {
                return $Line
            }

            #
            # Example:
            # String values
            #
            if (
                $Line -notmatch '^warning' -and
                $Line -notmatch '^error'
            ) {
                return $Line
            }
        }
    }
    catch {
        Write-Warning "Error checking parameter $Parameter : $_"
    }

    return $null
}


Write-Host "Testing sappfpar..."
$test = Get-EffectiveValue `
            -Profile $TargetProfile `
            -Parameter "abap/heap_area_dia"

Write-Host "abap/heap_area_dia = [$test]"

# ============================================================
# Main
# ============================================================

Write-Host ""
Write-Host "Loading profiles..."
Write-Host ""

$Source = Load-Profile $SourceFile
$Target = Load-Profile $TargetFile

Write-Host "Source parameters : $($Source.Count)"
Write-Host "Target parameters : $($Target.Count)"
Write-Host ""

$Report = @()
$Counter = 0

foreach ($Param in ($Source.Keys | Sort-Object)) {

    $Counter++

    if (($Counter % 25) -eq 0) {
        Write-Host "Processed $Counter parameters..."
    }

    $SourceValue = $Source[$Param]

    # --------------------------------------------------------
    # Parameter exists in target profile
    # --------------------------------------------------------

    if ($Target.ContainsKey($Param)) {

        $TargetValue = $Target[$Param]

        $SourceNum = Convert-SapNumber $SourceValue
        $TargetNum = Convert-SapNumber $TargetValue

        if (($SourceNum -ne $null) -and ($TargetNum -ne $null)) {

            if ($TargetNum -lt $SourceNum) {

                $Report += [PSCustomObject]@{
                    Parameter   = $Param
                    SourceValue = $SourceValue
                    TargetValue = $TargetValue
                    Status      = "Target Smaller"
                }
            }
        }

        continue
    }

    # --------------------------------------------------------
    # Missing in target profile
    # --------------------------------------------------------

    Write-Host "Checking with sappfpar: $Param"

    $EffectiveValue = Get-EffectiveValue `
                        -Profile $TargetProfile `
                        -Parameter $Param

    if ($null -eq $EffectiveValue) {

        $Report += [PSCustomObject]@{
            Parameter   = $Param
            SourceValue = $SourceValue
            TargetValue = ""
            Status      = "Missing Completely"
        }

        continue
    }

    $SourceNum    = Convert-SapNumber $SourceValue
    $EffectiveNum = Convert-SapNumber $EffectiveValue

    $Status = "Inherited"

    if (($SourceNum -ne $null) -and ($EffectiveNum -ne $null)) {

        if ($EffectiveNum -lt $SourceNum) {
            $Status = "Inherited Smaller"
        }
        else {
            $Status = "Inherited OK"
        }
    }

    $Report += [PSCustomObject]@{
        Parameter   = $Param
        SourceValue = $SourceValue
        TargetValue = $EffectiveValue
        Status      = $Status
    }
}

# ============================================================
# Export
# ============================================================

$Report |
    Sort-Object Parameter |
    Export-Csv $OutputCsv -NoTypeInformation

Write-Host ""
Write-Host "========================================"
Write-Host "Report Completed"
Write-Host "========================================"
Write-Host "Entries : $($Report.Count)"
Write-Host "CSV     : $OutputCsv"
Write-Host "========================================"
Write-Host ""

$Report | Format-Table -AutoSize