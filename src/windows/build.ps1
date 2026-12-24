param(
  [ValidateSet("Debug", "Release")]
  [string]$Configuration = "Release",
  [ValidateSet("x64", "ARM64")]
  [string]$Platform = "x64",
  [switch]$SkipWebBuild
)

$ErrorActionPreference = "Stop"
$RepoRoot = Resolve-Path (Join-Path $PSScriptRoot "..\..")
$WebDir = Join-Path $RepoRoot "src\web"
$OutDir = Join-Path $PSScriptRoot "dist\win-$($Platform.ToLower())"

if (-not $SkipWebBuild) {
  Write-Host "1. Building shared WebApp..."
  Push-Location $WebDir
  try {
    npm ci --no-audit --no-fund
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    npm run build
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
  } finally {
    Pop-Location
  }
} else {
  Write-Host "1. Skipping WebApp build (-SkipWebBuild); using pre-built src/web/dist..."
  $PrebuiltIndex = Join-Path $WebDir "dist\index.html"
  if (-not (Test-Path $PrebuiltIndex)) {
    throw "Missing pre-built WebApp output at $PrebuiltIndex. Run without -SkipWebBuild or build src/web first."
  }
}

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
  Write-Host "2c. Auditing Quillore.Cli dependencies against desktop output..."
  $RelOutFull = (Resolve-Path $RelOut).Path
  $CliStageFull = (Resolve-Path $CliStage).Path
  $AlwaysCopy = [System.Collections.Generic.HashSet[string]]::new(
    [string[]]@("quillore-cli.exe", "quillore-cli.dll", "quillore-cli.deps.json", "quillore-cli.runtimeconfig.json"),
    [System.StringComparer]::OrdinalIgnoreCase
  )

  $copiedCliOnly = [System.Collections.Generic.List[string]]::new()
  foreach ($file in Get-ChildItem -Path $CliStageFull -Recurse -File) {
    $relPath = [System.IO.Path]::GetRelativePath($CliStageFull, $file.FullName)
    $destPath = Join-Path $RelOutFull $relPath

    if ($AlwaysCopy.Contains($relPath)) {
      Copy-Item -Force $file.FullName $destPath
      continue
    }

    if ($file.Extension -ieq ".pdb") {
      continue
    }

    if (-not (Test-Path $destPath)) {
      $destDir = Split-Path -Parent $destPath
      if (-not (Test-Path $destDir)) {
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
      }
      Copy-Item -Force $file.FullName $destPath
      $copiedCliOnly.Add($relPath)
    }
  }

  if ($copiedCliOnly.Count -gt 0) {
    Write-Host "  Copied $($copiedCliOnly.Count) CLI-only file(s) absent from desktop output:"
    foreach ($item in $copiedCliOnly) {
      Write-Host "    + $item"
    }
  } else {
    Write-Host "  All CLI runtime dependencies are already satisfied by desktop output."
  }

  Remove-Item -Recurse -Force $CliStage

  Write-Host "2d. Building thin CLI launcher (cli\quillore.exe)..."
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
if (-not (Test-Path (Join-Path $OutDir "Quillore.exe"))) { throw "Missing Quillore.exe" }
if (-not (Test-Path (Join-Path $OutDir "quillore-cli.exe"))) { throw "Missing quillore-cli.exe" }
if (-not (Test-Path (Join-Path $OutDir "cli\quillore.exe"))) { throw "Missing cli\quillore.exe" }

Write-Host "2e. Verifying shared runtime deduplication..."
foreach ($dll in @("coreclr.dll", "hostfxr.dll", "onnxruntime.dll")) {
  $matches = @(Get-ChildItem -Path $OutDir -Recurse -Filter $dll)
  if ($matches.Count -ne 1) {
    throw "Expected exactly 1 copy of $dll in $OutDir, found $($matches.Count): $($matches.FullName -join ', ')"
  }
}

Write-Host "3. Bundling WebApp/dist..."
$WebDest = Join-Path $OutDir "WebDist"
if (Test-Path $WebDest) { Remove-Item -Recurse -Force $WebDest }
Copy-Item -Recurse (Join-Path $WebDir "dist") $WebDest
if (-not (Test-Path (Join-Path $WebDest "index.html"))) { throw "Missing WebDist\index.html" }

Write-Host "Done -> $OutDir"
