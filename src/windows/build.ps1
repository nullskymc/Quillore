param(
  [ValidateSet("Debug", "Release")]
  [string]$Configuration = "Release",
  [ValidateSet("x64", "ARM64")]
  [string]$Platform = "x64"
)

$ErrorActionPreference = "Stop"
$RepoRoot = Resolve-Path (Join-Path $PSScriptRoot "..\..")
$WebDir = Join-Path $RepoRoot "src\web"
$OutDir = Join-Path $PSScriptRoot "dist\win-$($Platform.ToLower())"

Write-Host "1. Building shared WebApp..."
Push-Location $WebDir
npm ci --no-audit --no-fund
npm run build
Pop-Location

Write-Host "2. Publishing Quillore.Windows (in-process C# Core, no Rust)..."
Push-Location $PSScriptRoot
dotnet publish "Quillore.Windows\Quillore.Windows.csproj" `
  -c $Configuration `
  -p:Platform=$Platform `
  -r "win-$($Platform.ToLower())" `
  --self-contained true `
  -o "dist\win-$($Platform.ToLower())"
$publishExit = $LASTEXITCODE
if ($publishExit -eq 0) {
  Write-Host "2b. Publishing Quillore.Cli (quillore.exe)..."
  dotnet publish "Quillore.Cli\Quillore.Cli.csproj" `
    -c $Configuration `
    -p:Platform=$Platform `
    -r "win-$($Platform.ToLower())" `
    --self-contained true `
    -o "dist\win-$($Platform.ToLower())\cli"
  $publishExit = $LASTEXITCODE
}
Pop-Location
if ($publishExit -ne 0) { exit $publishExit }
if (-not (Test-Path (Join-Path $OutDir "cli\quillore.exe"))) { throw "Missing cli\quillore.exe" }

Write-Host "3. Bundling WebApp/dist..."
$WebDest = Join-Path $OutDir "WebDist"
if (Test-Path $WebDest) { Remove-Item -Recurse -Force $WebDest }
Copy-Item -Recurse (Join-Path $WebDir "dist") $WebDest

Write-Host "Done -> $OutDir"
