<#
.SYNOPSIS
    Deploy r.json ke Azure dan tampilkan seluruh ARM outputs sebagai JSON.
.DESCRIPTION
    Memerlukan Azure CLI (az). Jika belum login, skrip membuka login Azure.
    Resource group baru dibuat di westus3. Template juga menetapkan westus3
    untuk 10 akun Foundry S0 dan 10 proyek. Output berisi API key aktif
    yang juga tersimpan dalam riwayat deployment Azure.
.PARAMETER Name
    Awalan nama akun. Jika kosong, skrip membuat awalan yang konsisten
    untuk kombinasi subscription dan resource group yang sama.
.PARAMETER ResourceGroup
    Nama resource group tujuan. Default: rg-foundry.
.PARAMETER SubscriptionId
    ID subscription tujuan. Jika kosong, gunakan subscription aktif Azure CLI.
.EXAMPLE
    .\Deploy-Foundry.ps1
.EXAMPLE
    .\Deploy-Foundry.ps1 -ResourceGroup 'rg-ai-demo' -Name 'timdemo483'
#>
#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9-]{1,39}\z')]
    [string] $Name,

    [ValidatePattern('\A[\w().-]{1,90}(?<!\.)\z')]
    [string] $ResourceGroup = 'rg-foundry',

    [ValidatePattern('\A[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\z')]
    [string] $SubscriptionId
)

$ErrorActionPreference = 'Stop'
$templateUri = 'https://raw.githubusercontent.com/prendibs/y/main/r.json'
$az = Get-Command az -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $az) {
    throw 'Azure CLI (az) belum terpasang atau belum ada di PATH. Pasang lewat https://aka.ms/installazurecli atau jalankan skrip di PowerShell Azure Cloud Shell.'
}

function Invoke-AzureCli {
    param([string[]] $CliArguments)
    # Periksa exit code sendiri di Windows PowerShell dan PowerShell 7.
    $ErrorActionPreference = 'Continue'
    $PSNativeCommandUseErrorActionPreference = $false
    & $az @CliArguments
    if ($LASTEXITCODE -ne 0) {
        throw "Perintah 'az $($CliArguments[0]) $($CliArguments[1])' gagal (exit code $LASTEXITCODE). Lihat pesan Azure CLI di atas."
    }
}

function Get-ActiveSubscriptionId {
    $ErrorActionPreference = 'Continue'
    $PSNativeCommandUseErrorActionPreference = $false
    $id = & $az account show --query id --output tsv --only-show-errors 2>$null
    if ($LASTEXITCODE -eq 0) { return ([string]$id).Trim() }
}

$activeId = Get-ActiveSubscriptionId
if (-not $activeId) {
    Write-Host 'Silakan login ke Azure untuk melanjutkan deployment.'
    Invoke-AzureCli @('login', '--output', 'none') | Out-Host
    $activeId = Get-ActiveSubscriptionId
    if (-not $activeId) { throw 'Login selesai, tetapi Azure CLI belum memiliki subscription aktif.' }
}
if (-not $SubscriptionId) { $SubscriptionId = $activeId }

if (-not $Name) {
    # Nama subdomain harus unik. Awalan yang stabil juga bisa dipakai saat mengulang deployment.
    $scope = "$SubscriptionId/$ResourceGroup".ToLowerInvariant()
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($scope))
        $Name = 'foundry-' + [BitConverter]::ToString($hash, 0, 8).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

$target = @('--subscription', $SubscriptionId, '--only-show-errors')
Write-Host "Subscription $SubscriptionId | Resource group $ResourceGroup | Awalan $Name"
$exists = Invoke-AzureCli (@('group', 'exists', '--name', $ResourceGroup, '--output', 'tsv') + $target)
switch (([string]$exists).Trim()) {
    'true'  { break }
    'false' {
        Write-Host "Membuat resource group $ResourceGroup di westus3..."
        Invoke-AzureCli (@('group', 'create', '--name', $ResourceGroup, '--location', 'westus3', '--output', 'none') + $target) | Out-Host
    }
    default { throw "Azure CLI mengembalikan status resource group yang tidak dikenali: $exists" }
}

$deploymentName = 'foundry-' + [guid]::NewGuid().ToString('N')
Write-Host "Menunggu deployment $deploymentName selesai..."
$deployArgs = @(
    'deployment', 'group', 'create'
    '--resource-group', $ResourceGroup
    '--name', $deploymentName
    '--template-uri', $templateUri
    '--parameters', "name=$Name"
    '--mode', 'Incremental'
    '--query', 'properties'
    '--output', 'json'
)
$json = Invoke-AzureCli ($deployArgs + $target)
try {
    $deployment = ($json -join [Environment]::NewLine) | ConvertFrom-Json
} catch {
    throw "Respons untuk deployment $deploymentName tidak dapat dibaca sebagai JSON. Periksa riwayat deployment di Azure."
}
if ($deployment.provisioningState -ne 'Succeeded') {
    throw "Deployment $deploymentName belum berhasil. Status Azure: '$($deployment.provisioningState)'."
}
$foundries = $deployment.outputs.foundries.value
if ($foundries -isnot [array] -or $foundries.Count -eq 0) {
    throw "Deployment $deploymentName berhasil, tetapi Azure tidak mengembalikan daftar foundries."
}
foreach ($account in $foundries) {
    if ([string]::IsNullOrWhiteSpace($account.Name) -or [string]::IsNullOrWhiteSpace($account.api)) {
        throw "Deployment $deploymentName berhasil, tetapi output foundries tidak lengkap. Periksa riwayat deployment di Azure."
    }
}

Write-Host "Deployment $deploymentName berhasil. Output berikut memuat API key aktif."
ConvertTo-Json -InputObject $deployment.outputs -Depth 64
