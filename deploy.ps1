<#
.SYNOPSIS
    Deploy r.json ke Azure dan tampilkan seluruh ARM outputs sebagai JSON satu baris.
.DESCRIPTION
    Memerlukan Azure CLI (az). Jika belum login, skrip membuka login Azure.
    Skrip memilih subscription berawalan 1080-CSR dan resource group yang
    sudah ada berawalan RG1. Jika ada beberapa pilihan, pilih nomornya.
    Template menetapkan westus3 untuk 10 akun Foundry S0 dan 10 proyek.
    Setelah berhasil, skrip menampilkan output di terminal sebagai satu baris
    JSON ringkas. Output ini berisi API key aktif.
.PARAMETER Name
    Awalan lima huruf A-Z, ditulis dalam huruf kecil pada nama akun.
    Jika kosong, skrip menghasilkan lima huruf yang sama setiap kali
    subscription dan resource group yang sama digunakan.
.PARAMETER ResourceGroup
    Nama lengkap resource group yang sudah ada. Isi jika akun tidak dapat
    melihat daftar grup. Jika kosong, skrip mencari nama berawalan RG1.
.PARAMETER SubscriptionId
    ID subscription tujuan. Jika kosong, utamakan nama berawalan 1080-CSR.
    Jika awalannya berbeda, pilih subscription dari daftar akun.
.EXAMPLE
    .\deploy.ps1
.EXAMPLE
    .\deploy.ps1 -ResourceGroup 'RG1lod68300815'
.EXAMPLE
    .\deploy.ps1 -Name 'dswgb'
#>
#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidatePattern('\A(?-i:[a-zA-Z]{5})\z')]
    [string] $Name,

    [ValidatePattern('\A[\w().-]{1,90}(?<!\.)\z')]
    [string] $ResourceGroup,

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

function Get-EnabledSubscriptions {
    $json = Invoke-AzureCli @('account', 'list', '--output', 'json', '--only-show-errors')
    $accounts = ($json -join [Environment]::NewLine) | ConvertFrom-Json
    $accounts | Where-Object { $_.state -eq 'Enabled' -and $_.id }
}

function Select-AzureTarget {
    param([object[]] $Options, [string] $Label, [switch] $RequireChoice)
    if ($Options.Count -eq 1 -and -not $RequireChoice) { return $Options[0] }

    $sorted = @($Options | Sort-Object -Property name, id)
    for ($i = 0; $i -lt $sorted.Count; $i++) {
        $item = $sorted[$i]
        $displayName = $item.name
        if ($Label -eq 'subscription') { $displayName += " ($($item.id))" }
        Write-Host ("  [{0}] {1}" -f ($i + 1), $displayName)
    }
    $answer = Read-Host "Pilih nomor $Label (Enter untuk batal)"
    $number = 0
    if (-not [int]::TryParse($answer, [ref]$number) -or $number -lt 1 -or $number -gt $sorted.Count) {
        throw "Pilihan $Label dibatalkan atau tidak valid. Deployment belum dimulai."
    }
    return $sorted[$number - 1]
}

try {
    $subscriptions = @(Get-EnabledSubscriptions)
} catch {
    Write-Host "Daftar subscription belum bisa dibaca. $($_.Exception.Message)"
    $subscriptions = @()
}
if ($subscriptions.Count -eq 0) {
    Write-Host 'Silakan login ke Azure untuk melanjutkan deployment.'
    Invoke-AzureCli @('login', '--output', 'none') | Out-Host
    $subscriptions = @(Get-EnabledSubscriptions)
    if ($subscriptions.Count -eq 0) { throw 'Akun yang login tidak memiliki subscription berstatus Enabled.' }
}
if ($SubscriptionId) {
    $subscription = $subscriptions | Where-Object { $_.id -eq $SubscriptionId } | Select-Object -First 1
    if (-not $subscription) { throw "Subscription $SubscriptionId tidak ditemukan di daftar subscription aktif akun ini." }
} else {
    $preferred = @($subscriptions | Where-Object { $_.name -like '1080-CSR*' })
    if ($preferred.Count -gt 0) {
        $subscription = Select-AzureTarget -Options $preferred -Label 'subscription'
    } else {
        Write-Host 'Awalan 1080-CSR tidak ditemukan. Pilih subscription untuk deployment ini.'
        $subscription = Select-AzureTarget -Options $subscriptions -Label 'subscription' -RequireChoice
    }
}
$SubscriptionId = $subscription.id
$target = @('--subscription', $SubscriptionId, '--only-show-errors')
Write-Host "Subscription: $($subscription.name) ($SubscriptionId)"

if (-not $ResourceGroup) {
    try {
        $groupJson = Invoke-AzureCli (@('group', 'list', '--output', 'json') + $target)
    } catch {
        throw "Gagal membaca daftar resource group di '$($subscription.name)'. Jalankan lagi dengan -ResourceGroup diikuti nama lengkap RG1 dari portal atau lab. $($_.Exception.Message)"
    }
    $groups = ($groupJson -join [Environment]::NewLine) | ConvertFrom-Json
    $matchingGroups = @($groups | Where-Object { $_.name -like 'RG1*' })
    if ($matchingGroups.Count -eq 0) {
        throw "Tidak ada resource group RG1* yang terlihat di '$($subscription.name)'. Periksa subscription atau berikan nama lengkap dari lab lewat -ResourceGroup."
    }
    $ResourceGroup = (Select-AzureTarget -Options $matchingGroups -Label 'resource group').name
}

if ($Name) {
    $Name = $Name.ToLowerInvariant()
} else {
    # Awalan tetap sama saat deployment diulang di target yang sama.
    $scope = "$SubscriptionId/$ResourceGroup".ToLowerInvariant()
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($scope))
        $alphabet = 'abcdefghijklmnopqrstuvwxyz'
        $letters = foreach ($byte in $hash[0..4]) { $alphabet[$byte % 26] }
        $Name = $letters -join ''
    } finally {
        $sha.Dispose()
    }
}

Write-Host "Resource group: $ResourceGroup | Awalan nama akun: $Name"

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

$compactJson = ConvertTo-Json -InputObject $deployment.outputs -Depth 64 -Compress
Write-Host "Deployment $deploymentName berhasil. Output berikut memuat API key aktif."
$compactJson
