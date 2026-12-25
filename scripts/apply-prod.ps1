#Requires -Version 7.1
<#
.SYNOPSIS
    Plan envs/prod, show the plan, and apply it after you type "yes".

.DESCRIPTION
    The script sets a different window title for each token prompt, so KeePass
    Auto-Type can pick the correct entry. Set this up one time in KeePass, on
    the "Auto-Type" tab of each entry (Add, then the window title and the
    custom sequence {PASSWORD}{ENTER}):

        Cloudflare entry   window title:  CodeChronicle - Cloudflare
        Neon entry         window title:  CodeChronicle - Neon

    Then push Ctrl+Alt+A at each prompt. A paste also works.

    asset_signing_key comes from the app_runtime_secrets bundle, because the
    Worker and the app must hold the same value.

.EXAMPLE
    pwsh -File scripts/apply-prod.ps1 -PlanOnly
#>
param([switch]$PlanOnly)

$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..' 'envs' 'prod' | Resolve-Path
$gcpProject = 'codechronicle-487104'
$names = 'TF_VAR_cloudflare_api_token', 'TF_VAR_neon_api_key', 'TF_VAR_asset_signing_key'
# A saved plan holds the secrets in cleartext, so it stays out of the repository
# and the finally block deletes it.
$planFile = Join-Path ([IO.Path]::GetTempPath()) "codechronicle-$([guid]::NewGuid()).tfplan"
$oldTitle = $Host.UI.RawUI.WindowTitle

function Read-Token([string]$Service, [string]$Title) {
    $Host.UI.RawUI.WindowTitle = $Title
    $value = (Read-Host "$Service token (Ctrl+Alt+A)" -MaskInput).Trim()
    if (-not $value) { throw "The $Service token is empty." }
    # The length shows which kind of credential arrived, and does not show the value.
    Write-Host "  received $($value.Length) characters"
    # A Tab means that KeePass typed its default sequence, with the user name first.
    if ($value -match "`t") { throw "The $Service value contains a Tab. Set the KeePass sequence to {PASSWORD}{ENTER}." }
    if ($value -notmatch '^[A-Za-z0-9_-]+$') { throw "The $Service value has characters that no API token has. It is probably a login password." }
    $value
}

try {
    Write-Host 'Reading asset_signing_key from Secret Manager...'
    $bundle = gcloud secrets versions access latest --secret=app_runtime_secrets --project=$gcpProject
    if ($LASTEXITCODE) { throw 'gcloud did not read the bundle. Run "gcloud auth login", then try again.' }
    $env:TF_VAR_asset_signing_key = ($bundle | Out-String | ConvertFrom-Json).ASSET_SIGNING_KEY
    # An empty or wrong key makes every page scan answer 403.
    if (-not $env:TF_VAR_asset_signing_key) { throw 'ASSET_SIGNING_KEY is not in the bundle.' }

    $env:TF_VAR_cloudflare_api_token = Read-Token 'Cloudflare' 'CodeChronicle - Cloudflare'
    $env:TF_VAR_neon_api_key = Read-Token 'Neon' 'CodeChronicle - Neon'
    $Host.UI.RawUI.WindowTitle = $oldTitle

    terraform "-chdir=$root" plan '-var-file=prod.tfvars' '-input=false' '-detailed-exitcode' "-out=$planFile"
    $planExit = $LASTEXITCODE
    if ($planExit -eq 0) { Write-Host 'No changes. There is nothing to apply.'; return }
    if ($planExit -ne 2) { throw 'The plan failed. Nothing changed.' }

    $planJson = terraform "-chdir=$root" show -json $planFile
    if ($LASTEXITCODE) { throw 'Terraform did not read the saved plan. Nothing changed.' }
    $changes = ($planJson | Out-String | ConvertFrom-Json -Depth 100).resource_changes |
        Where-Object { $_.change.actions -join ',' -notin 'no-op', 'read' }

    Write-Host "`nSummary:"
    foreach ($c in $changes) {
        $actions = $c.change.actions -join ','
        $risky = $actions -match 'delete' -or $c.type -match '^(neon|cloudflare)_'
        $mark, $colour = $risky ? ('CHECK', 'Red') : ('     ', 'Gray')
        Write-Host "  $mark  $actions  $($c.address)" -ForegroundColor $colour
    }

    if ($PlanOnly) { Write-Host "`nPlan only. Nothing changed."; return }
    if ((Read-Host "`nType yes to apply this plan") -cne 'yes') { Write-Host 'Stopped. Nothing changed.'; return }

    terraform "-chdir=$root" apply '-input=false' $planFile
    if ($LASTEXITCODE) { throw 'The apply failed. Some changes can be live. Run the plan again to see.' }
}
finally {
    foreach ($n in $names) { Remove-Item "Env:$n" -ErrorAction Ignore }
    Remove-Item $planFile -ErrorAction Ignore
    $Host.UI.RawUI.WindowTitle = $oldTitle
}
