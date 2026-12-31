$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

function Read-AccountPassword([string]$Label) {
  while ($true) {
    $secure = Read-Host "$Label password (minimal 14 karakter)" -AsSecureString
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
      $value = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    }
    finally {
      [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
    }
    if ($value.Length -ge 14) { return $value }
    Write-Host 'Password minimal 14 karakter.' -ForegroundColor Yellow
  }
}

Write-Host 'Menyiapkan tampilan web terbaru...' -ForegroundColor Cyan
flutter build web --no-web-resources-cdn
if ($LASTEXITCODE -ne 0) { throw 'Build web gagal.' }

$ownerPassword = Read-AccountPassword 'Owner'
$cashierPassword = Read-AccountPassword 'Loket'
$gatePassword = Read-AccountPassword 'Validasi'
$uniquePasswordCount = (@($ownerPassword, $cashierPassword, $gatePassword) | Sort-Object -Unique).Count
if ($uniquePasswordCount -ne 3) {
  throw 'Password Owner, Loket, dan Validasi harus berbeda.'
}

$env:WISATA_OWNER_PASSWORD = $ownerPassword
$env:WISATA_LOKET_PASSWORD = $cashierPassword
$env:WISATA_PINTU_PASSWORD = $gatePassword

Write-Host 'Server lokal aktif di http://127.0.0.1:8787' -ForegroundColor Green
Write-Host 'Login: owner, loket, atau pintu. Tekan Ctrl+C untuk berhenti.'
dart run server/main.dart
