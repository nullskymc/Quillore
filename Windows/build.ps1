$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot

Write-Host "==> 1/3 Building WebApp"
Push-Location (Join-Path $RepoRoot "WebApp")
npm ci
npm run build
Pop-Location

Write-Host "==> 2/3 Building Rust quillore.exe (release)"
cargo build --release --manifest-path (Join-Path $RepoRoot "Rust\Cargo.toml") --bin quillore

Write-Host "==> 3/3 Building Windows WinUI 3 + WebView2 shell"
dotnet build (Join-Path $PSScriptRoot "Quillore.Windows\Quillore.Windows.csproj") -c Release -p:Platform=x64

Write-Host "==> Build complete!"
