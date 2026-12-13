@echo off
setlocal EnableExtensions DisableDelayedExpansion
title Update a.txt di GitHub
set "GITHUB_TXT_SELF=%~f0"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -STA -Command "$source = [IO.File]::ReadAllText($env:GITHUB_TXT_SELF); $parts = $source -split '(?m)^:POWERSHELL_PAYLOAD\r?$', 2; if ($parts.Count -ne 2) { throw 'Skrip tidak lengkap. Salin ulang file .cmd.' }; & ([scriptblock]::Create($parts[1]))"
if errorlevel 1 (
    echo.
    pause
    exit /b 1
)
exit /b 0

:POWERSHELL_PAYLOAD
#requires -Version 5.1

function Invoke-Git {
    param([string[]]$Arguments)

    # Windows PowerShell turns redirected stderr into ErrorRecords, even for Git progress.
    $ErrorActionPreference = 'Continue'
    $lines = @(& git.exe @Arguments 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw ("Git gagal (kode {0}).{1}{2}" -f $LASTEXITCODE, [Environment]::NewLine, ($lines -join [Environment]::NewLine))
    }
    foreach ($line in $lines) {
        if ($line -is [string]) { $line }
    }
}

function Connect-GitHubAccount {
    if (-not (Get-Command git.exe -ErrorAction SilentlyContinue)) {
        throw 'Git belum ditemukan. Pastikan Git for Windows tersedia di PATH.'
    }
    try { $null = Invoke-Git -Arguments @('credential-manager', '--version') }
    catch { throw 'Git Credential Manager belum tersedia. Aktifkan komponen Git Credential Manager di installer Git for Windows.' }

    $account = (Read-Host 'Username GitHub [ziob30], tekan Enter untuk memakai ziob30').Trim()
    if (-not $account) { $account = 'ziob30' }
    if ($account -notmatch '^[A-Za-z0-9][A-Za-z0-9_\-]*$') {
        throw 'Masukkan username GitHub saja, tanpa @, spasi, atau URL.'
    }

    Write-Host 'Jika browser terbuka, selesaikan login GitHub lalu kembali ke jendela ini.'
    $null = Invoke-Git -Arguments @('credential-manager', 'github', 'login', '--username', $account, '--browser')
    $accounts = @(Invoke-Git -Arguments @('credential-manager', 'github', 'list'))
    if ($accounts -notcontains $account) {
        throw "Akun yang dipilih di browser berbeda dengan '$account'. Jalankan lagi dan gunakan username yang sama."
    }
    return $account
}

function Open-TextRepository {
    param([string]$Remote, [string]$Directory)

    $null = Invoke-Git -Arguments @('init', '--bare', '--quiet', $Directory)
    $null = Invoke-Git -Arguments @('-C', $Directory, 'remote', 'add', 'origin', $Remote)
    Update-RemoteBranch -Directory $Directory
}

function Update-RemoteBranch {
    param([string]$Directory)

    $null = Invoke-Git -Arguments @('-C', $Directory, '-c', 'credential.helper=', '-c', 'credential.helper=manager',
        'fetch', '--quiet', '--no-tags', '--depth=1',
        'origin', '+refs/heads/main:refs/remotes/origin/main')
}

function Get-TargetEntry {
    param([string]$Directory)

    $entry = Invoke-Git -Arguments @('-C', $Directory, 'ls-tree', 'refs/remotes/origin/main', '--', 'a.txt')
    if (-not $entry) { throw 'File a.txt tidak ditemukan di folder utama branch main. Periksa tautan dan nama filenya.' }
    if ($entry -notmatch '^(?<mode>100644|100755) blob (?<oid>[0-9a-f]+)\ta\.txt$') {
        throw 'Entri main/a.txt harus berupa file biasa.'
    }
    return [pscustomobject]@{ Mode = $Matches['mode']; Blob = $Matches['oid'] }
}

function Publish-Text {
    param([string]$Directory, [AllowEmptyString()][string]$Content, [string]$ExpectedBlob, [string]$Account)

    $draftPath = Join-Path $Directory 'draft.utf8'
    $contentLF = $Content.Replace("`r`n", "`n").Replace("`r", "`n")
    [IO.File]::WriteAllText($draftPath, $contentLF, [Text.UTF8Encoding]::new($false))
    $blob = Invoke-Git -Arguments @('-C', $Directory, 'hash-object', '-w', '--no-filters', '--', $draftPath)

    # Rebuild on the latest main if another push wins the race. Never force a push.
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        Update-RemoteBranch -Directory $Directory
        $parent = Invoke-Git -Arguments @('-C', $Directory, 'rev-parse', 'refs/remotes/origin/main')
        $entry = Get-TargetEntry -Directory $Directory
        if ($entry.Blob -eq $blob) {
            return [pscustomobject]@{ State = 'Unchanged'; Blob = $blob }
        }
        if ($entry.Blob -ne $ExpectedBlob) {
            return [pscustomobject]@{ State = 'Conflict'; Blob = $entry.Blob }
        }

        # Use Git's index in a dedicated bare repo. Only the a.txt entry changes.
        $null = Invoke-Git -Arguments @('-C', $Directory, 'read-tree', $parent)
        $null = Invoke-Git -Arguments @('-C', $Directory, 'update-index', '--cacheinfo', "$($entry.Mode),$blob,a.txt")
        $tree = Invoke-Git -Arguments @('-C', $Directory, 'write-tree')
        $commit = Invoke-Git -Arguments @('-C', $Directory, '-c', "user.name=$Account",
            '-c', "user.email=$Account@users.noreply.github.com", 'commit-tree', $tree, '-p', $parent, '-m', 'Update a.txt')
        try {
            $null = Invoke-Git -Arguments @('-C', $Directory, '-c', 'credential.helper=', '-c', 'credential.helper=manager',
                'push', '--quiet', 'origin', "${commit}:refs/heads/main")
            return [pscustomobject]@{ State = 'Updated'; Blob = $blob; Commit = $commit }
        }
        catch {
            $pushError = $_
            Update-RemoteBranch -Directory $Directory
            $latest = Invoke-Git -Arguments @('-C', $Directory, 'rev-parse', 'refs/remotes/origin/main')
            if ($latest -eq $parent) { throw $pushError }
            $current = Get-TargetEntry -Directory $Directory
            if ($current.Blob -eq $blob) {
                return [pscustomobject]@{ State = 'Unchanged'; Blob = $blob }
            }
            if ($current.Blob -ne $ExpectedBlob) {
                return [pscustomobject]@{ State = 'Conflict'; Blob = $current.Blob }
            }
            if ($attempt -eq 3) { throw $pushError }
        }
    }
}

function Read-TextDraft([string]$Content) {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $form = [System.Windows.Forms.Form]::new()
    try {
        $form.Text = 'Perbarui a.txt di GitHub'
        $form.StartPosition = 'CenterScreen'
        $form.ClientSize = [System.Drawing.Size]::new(720, 440)
        $form.MinimumSize = [System.Drawing.Size]::new(500, 320)
        $form.Font = [System.Drawing.SystemFonts]::MessageBoxFont

        $target = [System.Windows.Forms.Label]::new()
        $target.AutoSize = $true
        $target.Location = [System.Drawing.Point]::new(12, 12)
        $target.Text = 'ziob30/x  |  main  |  a.txt'

        $hint = [System.Windows.Forms.Label]::new()
        $hint.AutoSize = $true
        $hint.Location = [System.Drawing.Point]::new(12, 38)
        $hint.Text = 'Tempel isi baru a.txt di sini (Ctrl+V).'

        $editor = [System.Windows.Forms.TextBox]::new()
        $editor.Name = 'Draft'
        $editor.AccessibleName = 'Isi a.txt'
        $editor.Multiline = $true
        $editor.AcceptsReturn = $true
        $editor.AcceptsTab = $true
        $editor.MaxLength = [int]::MaxValue
        $editor.WordWrap = $false
        $editor.ScrollBars = 'Both'
        $editor.Location = [System.Drawing.Point]::new(12, 64)
        $editor.Size = [System.Drawing.Size]::new(696, 318)
        $editor.Anchor = 'Top, Bottom, Left, Right'
        $editor.TabIndex = 0
        $displayText = $Content -replace "\r\n|\r|\n", [Environment]::NewLine
        $editor.Text = $displayText
        $editor.Add_KeyDown({
            param($sender, $key)
            if ($key.Control -and $key.KeyCode -eq [System.Windows.Forms.Keys]::A) {
                $sender.SelectAll()
                $key.SuppressKeyPress = $true
            }
        })

        $cancel = [System.Windows.Forms.Button]::new()
        $cancel.Name = 'Cancel'
        $cancel.Text = 'Batal'
        $cancel.DialogResult = 'Cancel'
        $cancel.Location = [System.Drawing.Point]::new(462, 396)
        $cancel.Size = [System.Drawing.Size]::new(90, 32)
        $cancel.Anchor = 'Bottom, Right'
        $cancel.TabIndex = 2

        $send = [System.Windows.Forms.Button]::new()
        $send.Name = 'Send'
        $send.Text = 'Kirim ke GitHub'
        $send.Location = [System.Drawing.Point]::new(562, 396)
        $send.Size = [System.Drawing.Size]::new(146, 32)
        $send.Anchor = 'Bottom, Right'
        $send.TabIndex = 1
        $send.Add_Click({
            if ($editor.TextLength -eq 0) {
                $answer = [System.Windows.Forms.MessageBox]::Show(
                    $form, 'Kirim teks kosong dan hapus seluruh isi a.txt di GitHub?',
                    'Kosongkan a.txt?', 'YesNo', 'Question', 'Button2')
                if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
            }
            $form.DialogResult = [System.Windows.Forms.DialogResult]::OK
        })

        $form.Controls.AddRange(@($target, $hint, $editor, $cancel, $send))
        $form.CancelButton = $cancel
        $form.Add_Shown({
            $editor.Select()
            $editor.SelectAll()
        })
        if ($form.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            # Preserve the original line endings when the displayed text is unchanged.
            if ([string]::Equals($editor.Text, $displayText, [StringComparison]::Ordinal)) {
                return $Content
            }
            return $editor.Text
        }
    }
    finally {
        $form.Dispose()
    }
}

function Start-TextUpdater {
    $ErrorActionPreference = 'Stop'
    Write-Host 'Update a.txt  |  ziob30/x  |  main'
    $account = Connect-GitHubAccount
    $remote = "https://${account}@github.com/ziob30/x.git"
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $folderName = 'github-a-txt-' + [guid]::NewGuid().ToString('N')
    $directory = Join-Path $tempRoot $folderName
    try {
        Write-Host 'Membuka a.txt di GitHub...'
        try {
            Open-TextRepository -Remote $remote -Directory $directory
        }
        catch {
            throw ("Gagal membuka ziob30/x pada branch main. Periksa koneksi dan akses akun '$account' ke repo itu." +
                [Environment]::NewLine + $_.Exception.Message)
        }
        $base = (Get-TargetEntry -Directory $directory).Blob
        $draft = ''
        while ($true) {
            $draft = Read-TextDraft -Content $draft
            if ($null -eq $draft) { return }
            Write-Host 'Mengirim a.txt ke GitHub...'
            try {
                $result = Publish-Text -Directory $directory -Content $draft -ExpectedBlob $base -Account $account
            }
            catch {
                $detail = $_.Exception.Message
                if ($detail -match '(?i)403|permission|denied|protected branch|GH006|GH013') {
                    $detail = "Periksa apakah akun '$account' boleh push langsung ke branch main.`n`n$detail"
                }
                [void][Windows.Forms.MessageBox]::Show(
                    "Pengiriman belum terkonfirmasi. Teks tempelanmu masih tersedia di editor.`n`n$detail",
                    'Periksa pengiriman a.txt', 'OK', 'Warning')
                continue
            }
            if ($result.State -eq 'Conflict') {
                $link = 'https://github.com/ziob30/x/blob/main/a.txt'
                $choice = [Windows.Forms.MessageBox]::Show(
                    "Isi a.txt di GitHub berubah sejak kamu membuka editor. Tempelanmu belum dikirim.`n`n" +
                    "Periksa versi terbaru di $link`n`nIzinkan tempelanmu mengganti versi itu saat kamu mengirim lagi?",
                    'a.txt telah berubah', 'YesNo', 'Warning', 'Button2')
                if ($choice -eq [Windows.Forms.DialogResult]::Yes) { $base = $result.Blob }
                continue
            }
            $message = if ($result.State -eq 'Updated') {
                "a.txt berhasil diperbarui di ziob30/x (main).`nCommit $($result.Commit.Substring(0, 8))"
            } else {
                'Isi a.txt di GitHub sudah sama dengan teks yang kamu kirim.'
            }
            [void][Windows.Forms.MessageBox]::Show($message, 'Update a.txt', 'OK', 'Information')
            return
        }
    }
    finally {
        if (Test-Path -LiteralPath $directory -PathType Container) {
            $resolved = (Resolve-Path -LiteralPath $directory).ProviderPath
            if ($resolved -eq [IO.Path]::GetFullPath((Join-Path $tempRoot $folderName))) {
                Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    try { Start-TextUpdater }
    catch {
        [Console]::Error.WriteLine($_.Exception.Message)
        exit 1
    }
}
