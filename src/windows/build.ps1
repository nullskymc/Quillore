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
$Arch = $Platform.ToLower()
$RelOut = "dist\win-$Arch"
$CliStage = "dist\cli-stage-$Arch"
if (Test-Path $CliStage) { Remove-Item -Recurse -Force $CliStage }

dotnet publish "Quillore.Windows\Quillore.Windows.csproj" `
  -c $Configuration `
  -p:Platform=$Platform `
  -r "win-$Arch" `
  --self-contained true `
  -o $RelOut
$publishExit = $LASTEXITCODE
if ($publishExit -eq 0) {
  Write-Host "2b. Publishing Quillore.Cli (sharing desktop .NET 8 and ONNX Runtime)..."
  dotnet publish "Quillore.Cli\Quillore.Cli.csproj" `
    -c $Configuration `
    -p:Platform=$Platform `
    -r "win-$Arch" `
    --self-contained true `
    -o $CliStage
  $publishExit = $LASTEXITCODE
}
if ($publishExit -eq 0) {
  foreach ($f in @("quillore-cli.exe", "quillore-cli.dll", "quillore-cli.deps.json", "quillore-cli.runtimeconfig.json")) {
    Copy-Item -Force (Join-Path $CliStage $f) (Join-Path $RelOut $f)
  }
  Remove-Item -Recurse -Force $CliStage

  Write-Host "2c. Building thin CLI launcher (cli\quillore.exe)..."
  $CliOut = Join-Path $RelOut "cli"
  if (Test-Path $CliOut) { Remove-Item -Recurse -Force $CliOut }
  dotnet build "Quillore.Cli.Launcher\Quillore.Cli.Launcher.csproj" `
    -c $Configuration `
    -p:Platform=$Platform `
    -o $CliOut
  $publishExit = $LASTEXITCODE
}
Pop-Location
if ($publishExit -ne 0) { exit $publishExit }
if (-not (Test-Path (Join-Path $OutDir "quillore-cli.exe"))) { throw "Missing quillore-cli.exe" }
if (-not (Test-Path (Join-Path $OutDir "cli\quillore.exe"))) { throw "Missing cli\quillore.exe" }

Write-Host "3. Bundling WebApp/dist..."
$WebDest = Join-Path $OutDir "WebDist"
if (Test-Path $WebDest) { Remove-Item -Recurse -Force $WebDest }
Copy-Item -Recurse (Join-Path $WebDir "dist") $WebDest

Write-Host "Done -> $OutDir"
