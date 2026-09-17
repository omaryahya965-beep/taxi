$flutter = Join-Path $env:USERPROFILE "flutter\bin\flutter.bat"
if (-not (Test-Path $flutter)) {
  Write-Error "Flutter not found at $flutter"
  exit 1
}
$env:PATH = "$(Split-Path $flutter);$env:PATH"
& $flutter @args
