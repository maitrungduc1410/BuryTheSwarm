param([Parameter(Mandatory)] [string] $PackagePath)

$ErrorActionPreference = 'Stop'

foreach ($name in 'MSSTORE_TENANT_ID', 'MSSTORE_CLIENT_ID', 'MSSTORE_CLIENT_SECRET', 'MSSTORE_SELLER_ID', 'MSSTORE_PRODUCT_ID') {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
        throw "Set $name in the public repository's GitHub Actions settings."
    }
}
$package = (Get-Item -LiteralPath $PackagePath).FullName

# CLI output can include signed upload URLs and API responses. Keep it out of public logs.
& msstore reconfigure --tenantId $env:MSSTORE_TENANT_ID --clientId $env:MSSTORE_CLIENT_ID `
    --clientSecret $env:MSSTORE_CLIENT_SECRET --sellerId $env:MSSTORE_SELLER_ID *> $null
if ($LASTEXITCODE -ne 0) { throw 'Store CLI configuration failed. Check the Partner Center credentials and Manager role.' }

$appJson = & msstore apps get $env:MSSTORE_PRODUCT_ID --output-stream stderr 2>$null
if ($LASTEXITCODE -ne 0) { throw 'Could not query the Store app. Check the Store ID and Partner Center permissions.' }
try {
    $app = ConvertFrom-Json -InputObject ($appJson -join "`n")
} catch {
    throw 'The Store CLI did not return app metadata as JSON.'
}
if (!$app -or $app.id -ne $env:MSSTORE_PRODUCT_ID) { throw 'Store app metadata did not match the requested Store ID.' }
if (!$app.lastPublishedApplicationSubmission.id) {
    throw 'Complete the first Store submission in Partner Center before enabling automated uploads.'
}
# On later submissions, publish would delete a pending draft even with --noCommit.
if ($app.pendingApplicationSubmission.id) {
    throw 'Partner Center already has a pending submission. Review it before uploading another package.'
}

& msstore publish $package --appId $env:MSSTORE_PRODUCT_ID --noCommit --replacePackages *> $null
if ($LASTEXITCODE -ne 0) { throw 'Store upload failed. Check Partner Center for an incomplete draft before retrying.' }
Write-Output 'MSIX uploaded as a draft. Open Partner Center to review and submit it.'
