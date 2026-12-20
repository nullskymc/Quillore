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
# WinUI/MSIX targets import AppxPackage MSBuild tasks from Visual Studio. A standalone .NET SDK
# does not ship them, so locate VS 2022 (or Build Tools) and pass AppxMSBuildToolsPath explicitly.
$ExtraProps = @()
if (-not $env:AppxMSBuildToolsPath) {
    $Candidates = @()
    $VsWhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path $VsWhere) {
        $VsPath = & $VsWhere -latest -products * -requires Microsoft.Component.MSBuild -property installationPath
        if ($VsPath) { $Candidates += (Join-Path $VsPath "MSBuild\Microsoft\VisualStudio\v17.0\AppxPackage") }
    }
    foreach ($Edition in @("BuildTools", "Community", "Professional", "Enterprise")) {
        $Candidates += (Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\2022\$Edition\MSBuild\Microsoft\VisualStudio\v17.0\AppxPackage")
        $Candidates += (Join-Path $env:ProgramFiles "Microsoft Visual Studio\2022\$Edition\MSBuild\Microsoft\VisualStudio\v17.0\AppxPackage")
    }
    $AppxDir = $Candidates | Where-Object { $_ -and (Test-Path $_ -PathType Container) } | Select-Object -First 1
    if ($AppxDir) {
        # Trailing forward slash is required by the AppxPackage targets.
        $AppxPath = ($AppxDir -replace '\\', '/').TrimEnd('/') + '/'
        Write-Host "    Using AppxMSBuildToolsPath=$AppxPath"
        $ExtraProps += "-p:AppxMSBuildToolsPath=$AppxPath"
    } else {
        Write-Host "    AppxPackage MSBuild tools not found; building without AppxMSBuildToolsPath"
    }
}

dotnet build (Join-Path $PSScriptRoot "Quillore.Windows\Quillore.Windows.csproj") -c Release -p:Platform=x64 @ExtraProps

Write-Host "==> Build complete!"
