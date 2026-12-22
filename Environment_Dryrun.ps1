<#
.SYNOPSIS
    Dry-run preview of Environment tag-key normalization across all enabled subscriptions.

.DESCRIPTION
    Reads resource-group and resource tags in every enabled subscription visible to
    the signed-in Azure account. It identifies Environment tag-key variants and
    previews normalization to the canonical key "Environment". Existing tag values
    are preserved; conflicting values are reported for manual review.

    This script is intentionally read-only with respect to Azure. It contains no
    Azure resource or tag write operations. It writes the report CSV files locally.

.REQUIREMENTS
    - PowerShell 5.1 or later
    - Az.Accounts and Az.Resources modules
    - Read access to the subscriptions, resource groups, and resources to scan

.USAGE
    Connect-AzAccount
    .\Normalize_Environment_Tag_DryRun.ps1

    Optional output directory:
    .\Normalize_Environment_Tag_DryRun.ps1 -OutputDirectory "C:\Reports\Environment"

.OUTPUT
    Creates a timestamped detail CSV and, if scan errors occur, an errors CSV
    beneath the output directory. Status values are:
      AlreadyCanonical - only the exact "Environment" key is present
      WouldNormalize  - variant key(s) can be renamed without changing the value
      Conflict        - differing values exist; no preferred value is assumed
      Missing         - neither the canonical key nor a recognized variant exists
#>

#Requires -Modules Az.Accounts, Az.Resources

[CmdletBinding()]
param(
    [Parameter()]
    [string]$OutputDirectory = (Join-Path -Path $HOME -ChildPath 'EnvironmentTagNormalization')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$canonicalTagKey = 'Environment'
$environmentKeyVariants = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
)
foreach ($key in @(
    'env',
    'environment',
    'environmentid',
    'enviornment',
    'environemnt',
    'x_environment'
)) {
    [void]$environmentKeyVariants.Add($key)
}

function Get-EnvironmentTagReview {
    param(
        [Parameter()]
        [AllowNull()]
        [object]$Tags
    )

    $matchedEntries = [System.Collections.Generic.List[object]]::new()
    $hasExactCanonicalKey = $false

    if ($null -ne $Tags -and $Tags -is [System.Collections.IDictionary]) {
        foreach ($key in $Tags.Keys) {
            $keyName = [string]$key
            if ([string]::Equals(
                $keyName,
                $canonicalTagKey,
                [System.StringComparison]::Ordinal
            )) {
                $hasExactCanonicalKey = $true
                $matchedEntries.Add([pscustomobject]@{
                    Key   = $keyName
                    Value = [string]$Tags[$key]
                })
            }
            elseif ($environmentKeyVariants.Contains($keyName)) {
                $matchedEntries.Add([pscustomobject]@{
                    Key   = $keyName
                    Value = [string]$Tags[$key]
                })
            }
        }
    }

    if ($matchedEntries.Count -eq 0) {
        return [pscustomobject]@{
            Status            = 'Missing'
            OriginalTagKeys   = ''
            ExistingTagValues = ''
            ProposedTagKey    = ''
            ProposedTagValue  = ''
            ProposedAction    = 'No Environment tag found'
        }
    }

    $distinctValues = [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::Ordinal
    )
    $uniqueValues = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $matchedEntries) {
        $value = [string]$entry.Value
        if ($distinctValues.Add($value)) {
            $uniqueValues.Add($value)
        }
    }

    $keys = @($matchedEntries | ForEach-Object { $_.Key } | Sort-Object -Unique)
    $values = @($uniqueValues.ToArray() | Sort-Object)
    $variantCount = @(
        $matchedEntries | Where-Object {
            -not [string]::Equals(
                $_.Key,
                $canonicalTagKey,
                [System.StringComparison]::Ordinal
            )
        }
    ).Count

    if ($distinctValues.Count -gt 1) {
        return [pscustomobject]@{
            Status            = 'Conflict'
            OriginalTagKeys   = $keys -join '; '
            ExistingTagValues = $values -join '; '
            ProposedTagKey    = ''
            ProposedTagValue  = ''
            ProposedAction    = 'Review differing values manually; no value selected'
        }
    }

    $existingValue = [string]$matchedEntries[0].Value
    if ($hasExactCanonicalKey -and $variantCount -eq 0) {
        return [pscustomobject]@{
            Status            = 'AlreadyCanonical'
            OriginalTagKeys   = $keys -join '; '
            ExistingTagValues = $existingValue
            ProposedTagKey    = $canonicalTagKey
            ProposedTagValue  = $existingValue
            ProposedAction    = 'No change needed'
        }
    }

    return [pscustomobject]@{
        Status            = 'WouldNormalize'
        OriginalTagKeys   = $keys -join '; '
        ExistingTagValues = $existingValue
        ProposedTagKey    = $canonicalTagKey
        ProposedTagValue  = $existingValue
        ProposedAction    = "Rename variant key(s) to '$canonicalTagKey'; preserve the existing value"
    }
}

if (-not (Get-Command Get-AzSubscription -ErrorAction SilentlyContinue)) {
    throw 'Az PowerShell cmdlets were not found. Install Az.Accounts and Az.Resources, then run this script in PowerShell.'
}

if (-not (Test-Path -LiteralPath $OutputDirectory)) {
    New-Item -Path $OutputDirectory -ItemType Directory -Force | Out-Null
}

$originalContext = Get-AzContext -ErrorAction SilentlyContinue
if ($null -eq $originalContext) {
    Connect-AzAccount -ErrorAction Stop | Out-Null
    $originalContext = Get-AzContext -ErrorAction Stop
}

$inventory = [System.Collections.Generic.List[object]]::new()
$errors = [System.Collections.Generic.List[object]]::new()

try {
    $subscriptions = @(
        Get-AzSubscription -ErrorAction Stop |
            Where-Object { $_.State -eq 'Enabled' }
    )

    if ($subscriptions.Count -eq 0) {
        throw 'No enabled subscriptions were found for the signed-in account.'
    }

    foreach ($subscription in $subscriptions) {
        Write-Host "Scanning subscription: $($subscription.Name) ($($subscription.Id))"

        try {
            Set-AzContext -SubscriptionId $subscription.Id -ErrorAction Stop | Out-Null
        }
        catch {
            $errors.Add([pscustomobject]@{
                SubscriptionName = $subscription.Name
                SubscriptionId   = $subscription.Id
                ScopeType        = 'Subscription'
                ScopeName        = $subscription.Name
                Error            = $_.Exception.Message
            })
            Write-Warning "Could not set context to subscription '$($subscription.Name)': $($_.Exception.Message)"
            continue
        }

        try {
            $resourceGroups = @(Get-AzResourceGroup -ErrorAction Stop)
            foreach ($resourceGroup in $resourceGroups) {
                $review = Get-EnvironmentTagReview -Tags $resourceGroup.Tags
                $inventory.Add([pscustomobject]@{
                    SubscriptionName = $subscription.Name
                    SubscriptionId   = $subscription.Id
                    ScopeType         = 'ResourceGroup'
                    ResourceGroupName = $resourceGroup.ResourceGroupName
                    ResourceName      = $resourceGroup.ResourceGroupName
                    ResourceType      = 'Microsoft.Resources/resourceGroups'
                    ResourceId        = $resourceGroup.ResourceId
                    Status            = $review.Status
                    OriginalTagKeys   = $review.OriginalTagKeys
                    ExistingTagValues = $review.ExistingTagValues
                    ProposedTagKey    = $review.ProposedTagKey
                    ProposedTagValue  = $review.ProposedTagValue
                    ProposedAction    = $review.ProposedAction
                })
            }
        }
        catch {
            $errors.Add([pscustomobject]@{
                SubscriptionName = $subscription.Name
                SubscriptionId   = $subscription.Id
                ScopeType        = 'ResourceGroup'
                ScopeName        = '*'
                Error            = $_.Exception.Message
            })
            Write-Warning "Could not fully scan resource groups in '$($subscription.Name)': $($_.Exception.Message)"
        }

        try {
            $resources = @(Get-AzResource -ErrorAction Stop)
            foreach ($resource in $resources) {
                $review = Get-EnvironmentTagReview -Tags $resource.Tags
                $inventory.Add([pscustomobject]@{
                    SubscriptionName = $subscription.Name
                    SubscriptionId   = $subscription.Id
                    ScopeType         = 'Resource'
                    ResourceGroupName = $resource.ResourceGroupName
                    ResourceName      = $resource.Name
                    ResourceType      = $resource.ResourceType
                    ResourceId        = $resource.ResourceId
                    Status            = $review.Status
                    OriginalTagKeys   = $review.OriginalTagKeys
                    ExistingTagValues = $review.ExistingTagValues
                    ProposedTagKey    = $review.ProposedTagKey
                    ProposedTagValue  = $review.ProposedTagValue
                    ProposedAction    = $review.ProposedAction
                })
            }
        }
        catch {
            $errors.Add([pscustomobject]@{
                SubscriptionName = $subscription.Name
                SubscriptionId   = $subscription.Id
                ScopeType        = 'Resource'
                ScopeName        = '*'
                Error            = $_.Exception.Message
            })
            Write-Warning "Could not fully scan resources in '$($subscription.Name)': $($_.Exception.Message)"
        }
    }
}
finally {
    if ($null -ne $originalContext) {
        try {
            Set-AzContext -Context $originalContext -ErrorAction Stop | Out-Null
        }
        catch {
            Write-Warning "Could not restore the original Azure context: $($_.Exception.Message)"
        }
    }
}

$timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$detailPath = Join-Path -Path $OutputDirectory -ChildPath "EnvironmentTagNormalization_DryRun_$timestamp.csv"
$errorPath = Join-Path -Path $OutputDirectory -ChildPath "EnvironmentTagNormalization_Errors_$timestamp.csv"

if ($inventory.Count -gt 0) {
    $inventory |
        Export-Csv -LiteralPath $detailPath -NoTypeInformation -Encoding utf8
}
else {
    Write-Warning 'No resource groups or resources were collected; the detail CSV was not created.'
}

if ($errors.Count -gt 0) {
    $errors | Export-Csv -LiteralPath $errorPath -NoTypeInformation -Encoding utf8
    Write-Warning "Some scopes could not be scanned. See: $errorPath"
}

Write-Host ''
Write-Host "Resources and resource groups reviewed: $($inventory.Count)"
if ($inventory.Count -gt 0) {
    Write-Host "Dry-run report: $detailPath"
    $inventory |
        Group-Object -Property Status |
        Sort-Object Name |
        ForEach-Object { Write-Host ("  {0}: {1}" -f $_.Name, $_.Count) }
}
if ($errors.Count -eq 0) {
    Write-Host 'Scan errors: none'
}
else {
    Write-Host "Scan errors: $($errors.Count) (see $errorPath)"
}
