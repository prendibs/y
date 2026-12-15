<#
.SYNOPSIS
    Deploy r.json ke Azure lalu perbarui main/a.txt di repo privat ziob30/x.
.DESCRIPTION
    Memerlukan Azure CLI (az). Jika belum login, skrip membuka login Azure.
    Skrip memilih subscription berawalan 1080-CSR dan resource group yang
    sudah ada berawalan RG1. Jika ada beberapa pilihan, pilih nomornya.
    Template menetapkan westus3 untuk 10 akun Foundry S0 dan 10 proyek.
    Setelah berhasil, skrip menampilkan array foundries.value di terminal
    dan mengunggah baris JSON yang sama ke GitHub. Memerlukan Git Credential
    Manager. Saat login pertama, setujui kode perangkat sebagai ziob30.
    File a.txt dan riwayat commit-nya memuat API key aktif.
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
if (-not $az) { throw 'Azure CLI (az) belum terpasang atau belum ada di PATH. Pasang lewat https://aka.ms/installazurecli.' }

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

function Get-GitHubAccessToken {
    param([switch] $Renew)
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $git) { throw 'Pasang Git dengan Git Credential Manager untuk login ke GitHub.' }
    $PSNativeCommandUseErrorActionPreference = $false
    $accounts = @(& $git credential-manager github list)
    if ($LASTEXITCODE -ne 0) { throw 'Git Credential Manager gagal membaca daftar akun GitHub.' }
    if ($Renew -or $accounts -notcontains 'ziob30') {
        Write-Host 'Login GitHub: setujui kode perangkat sebagai ziob30.'
        $loginArgs = @('credential-manager', 'github', 'login', '--username', 'ziob30', '--device', '--no-ui')
        if ($Renew) { $loginArgs += '--force' }
        & $git @loginArgs | Out-Host
        if ($LASTEXITCODE -ne 0) { throw 'Login GitHub untuk ziob30 gagal.' }
    }

    # GCM mengambil token akun ini dari penyimpanan kredensial sistem.
    $request = @('protocol=https', 'host=github.com', 'username=ziob30', '')
    $credential = @($request | & $git -c credential.interactive=false credential-manager get 2>$null)
    if ($LASTEXITCODE -ne 0) { throw 'Git Credential Manager tidak memperoleh sesi untuk ziob30.' }
    foreach ($line in $credential) {
        if ($line.StartsWith('password=') -and $line.Length -gt 9) { return $line.Substring(9) }
    }
    throw 'Git Credential Manager mengembalikan sesi tanpa token GitHub.'
}

function Publish-FoundryOutput {
    param([string] $Content)

    $api = 'https://api.github.com'
    $repoUri = "$api/repos/ziob30/x"
    $fileUri = "$repoUri/contents/a.txt"
    $headers = @{
        Authorization = 'Bearer ' + (Get-GitHubAccessToken)
        Accept = 'application/vnd.github+json'
        'X-GitHub-Api-Version' = '2022-11-28'
    }
    $http = @{
        Headers = $headers
        UserAgent = 'Foundry-Deployment'
        MaximumRedirection = 0
        TimeoutSec = 45
        ErrorAction = 'Stop'
        Verbose = $false
        Debug = $false
    }
    try {
        $user = Invoke-RestMethod @http -Uri "$api/user"
    } catch {
        if ([int]$_.Exception.Response.StatusCode -ne 401) { throw }
        $headers.Authorization = 'Bearer ' + (Get-GitHubAccessToken -Renew)
        $user = Invoke-RestMethod @http -Uri "$api/user"
    }
    if ($user.login -ne 'ziob30') { throw 'Sesi GitHub harus milik ziob30.' }

    $repo = Invoke-RestMethod @http -Uri $repoUri
    if ($repo.full_name -ne 'ziob30/x' -or $repo.private -isnot [bool] -or -not $repo.private) {
        throw 'GitHub belum mengonfirmasi bahwa ziob30/x adalah repo privat.'
    }
    $readUri = $fileUri + '?ref=main'
    $file = Invoke-RestMethod @http -Uri $readUri
    if ($file.type -ne 'file' -or $file.path -cne 'a.txt' -or $file.sha -notmatch '^[0-9a-f]{40}$') {
        throw 'GitHub tidak menemukan file a.txt yang bisa diperbarui di branch main.'
    }

    # Git menghitung blob ID dari header, byte NUL, lalu isi file persis.
    $bytes = [Text.Encoding]::UTF8.GetBytes($Content)
    $blobHeader = [Text.Encoding]::ASCII.GetBytes("blob $($bytes.Length)" + [char]0)
    $sha1 = [Security.Cryptography.SHA1]::Create()
    try {
        $digest = $sha1.ComputeHash([byte[]]($blobHeader + $bytes))
        $expectedSha = [BitConverter]::ToString($digest).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha1.Dispose()
    }
    if ($file.sha -eq $expectedSha) {
        Write-Host 'GitHub: main/a.txt sudah berisi hasil deployment ini.'
        return
    }
    $body = @{
        branch = 'main'
        message = 'Update a.txt'
        sha = $file.sha
        content = [Convert]::ToBase64String($bytes)
    } | ConvertTo-Json -Compress
    try {
        $updated = Invoke-RestMethod @http -Method Put -Uri $fileUri -Body $body -ContentType 'application/json; charset=utf-8'
    } catch {
        $status = [int]$_.Exception.Response.StatusCode
        # Bila respons terputus atau ada penulis lain, periksa hasil sebelum melaporkan kegagalan.
        $current = Invoke-RestMethod @http -Uri $readUri
        if ($current.sha -eq $expectedSha) {
            Write-Host 'GitHub: isi main/a.txt sudah terverifikasi.'
            return
        }
        if ($current.sha -ne $file.sha -or $status -eq 409) {
            throw 'Terjadi konflik saat memperbarui main/a.txt. Periksa revisi terbaru di GitHub.'
        }
        throw "GitHub gagal memperbarui main/a.txt (HTTP $status). Periksa koneksi dan izin menulis ke main."
    }
    if ($updated.content.path -cne 'a.txt' -or $updated.content.sha -ne $expectedSha -or -not $updated.commit.sha) {
        throw 'GitHub belum mengonfirmasi isi commit main/a.txt.'
    }
    Write-Host "GitHub: ziob30/x/main/a.txt diperbarui (commit $($updated.commit.sha))."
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

$compactJson = ConvertTo-Json -InputObject $foundries -Depth 64 -Compress
Write-Host "Deployment $deploymentName berhasil. Output berikut memuat API key aktif."
$compactJson
try {
    Publish-FoundryOutput -Content $compactJson
} catch {
    $httpStatus = [int]$_.Exception.Response.StatusCode
    if ($httpStatus) { throw "Deployment Azure berhasil. Unggahan main/a.txt belum terverifikasi (GitHub HTTP $httpStatus)." }
    throw "Deployment Azure berhasil. Unggahan main/a.txt belum terverifikasi. $($_.Exception.Message)"
}
