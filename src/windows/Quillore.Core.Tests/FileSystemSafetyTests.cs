using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class FileSystemSafetyTests : IDisposable
{
    private readonly string _tempRoot;

    public FileSystemSafetyTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-fs-safety-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private static bool PathEquals(string a, string b) =>
        string.Equals(
            Path.GetFullPath(a).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar),
            Path.GetFullPath(b).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar),
            OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal);

    private static IDisposable SimulateReparseTag(
        string targetPath,
        FileSystemSafety.ReparseTagLookupResult tagResult,
        bool isDirectory = false)
    {
        var attrs = isDirectory
            ? FileAttributes.Directory | FileAttributes.ReparsePoint
            : FileAttributes.Normal | FileAttributes.ReparsePoint;

        return FileSystemSafety.UseTestProbe(
            getAttributes: p => PathEquals(p, targetPath) ? attrs : null,
            readReparseTag: p => PathEquals(p, targetPath) ? tagResult : null);
    }

    [Fact]
    public void IsLinkReparseTag_ClassifiesSymlinkAndMountPointAsLinks_AndCloudAsNonLink()
    {
        Assert.True(FileSystemSafety.IsLinkReparseTag(FileSystemSafety.IoReparseTagSymlink));
        Assert.True(FileSystemSafety.IsLinkReparseTag(FileSystemSafety.IoReparseTagMountPoint));
        Assert.False(FileSystemSafety.IsLinkReparseTag(FileSystemSafety.IoReparseTagCloud));
    }

    [Fact]
    public void IsLinkReparsePoint_ReturnsFalseForRegularAndMissingPaths_AndTrueForRealSymlinks()
    {
        var regularDir = Path.Combine(_tempRoot, "regular-dir");
        Directory.CreateDirectory(regularDir);
        var regularFile = Path.Combine(regularDir, "paper.pdf");
        File.WriteAllText(regularFile, "content");
        var missingPath = Path.Combine(_tempRoot, "does-not-exist.pdf");

        Assert.False(FileSystemSafety.IsLinkReparsePoint(regularDir));
        Assert.False(FileSystemSafety.IsLinkReparsePoint(regularFile));
        Assert.False(FileSystemSafety.IsLinkReparsePoint(missingPath));
        Assert.False(FileSystemSafety.IsLinkReparsePoint(string.Empty));

        var fileSymlink = Path.Combine(_tempRoot, "file-link.pdf");
        File.CreateSymbolicLink(fileSymlink, regularFile);
        Assert.True(FileSystemSafety.IsLinkReparsePoint(fileSymlink));

        var dirSymlink = Path.Combine(_tempRoot, "dir-link");
        Directory.CreateSymbolicLink(dirSymlink, regularDir);
        Assert.True(FileSystemSafety.IsLinkReparsePoint(dirSymlink));

        var danglingSymlink = Path.Combine(_tempRoot, "dangling-link.pdf");
        File.CreateSymbolicLink(danglingSymlink, missingPath);
        Assert.True(FileSystemSafety.IsLinkReparsePoint(danglingSymlink));
    }

    [Fact]
    public void IsLinkReparsePoint_AllowsCloudTag_AndBlocksSymlinkMountPointAndReadErrors()
    {
        var sampleFile = Path.Combine(_tempRoot, "placeholder.pdf");
        File.WriteAllText(sampleFile, "placeholder");

        using (SimulateReparseTag(sampleFile, FileSystemSafety.ReparseTagLookupResult.FromTag(FileSystemSafety.IoReparseTagCloud)))
        {
            Assert.False(FileSystemSafety.IsLinkReparsePoint(sampleFile));
        }

        using (SimulateReparseTag(sampleFile, FileSystemSafety.ReparseTagLookupResult.FromTag(FileSystemSafety.IoReparseTagSymlink)))
        {
            Assert.True(FileSystemSafety.IsLinkReparsePoint(sampleFile));
        }

        using (SimulateReparseTag(sampleFile, FileSystemSafety.ReparseTagLookupResult.FromTag(FileSystemSafety.IoReparseTagMountPoint), isDirectory: true))
        {
            Assert.True(FileSystemSafety.IsLinkReparsePoint(sampleFile));
        }

        using (SimulateReparseTag(sampleFile, FileSystemSafety.ReparseTagLookupResult.Failed))
        {
            Assert.True(FileSystemSafety.IsLinkReparsePoint(sampleFile));
        }

        using (SimulateReparseTag(sampleFile, FileSystemSafety.ReparseTagLookupResult.FromTag(0)))
        {
            Assert.True(FileSystemSafety.IsLinkReparsePoint(sampleFile));
        }
    }

    [Fact]
    public void WebViewAssetPolicy_AllowsCloudPlaceholderPaths_InVaultAndFigures()
    {
        var cloudRoot = Path.Combine(_tempRoot, "OneDrive", "Documents", "Vault");
        Directory.CreateDirectory(cloudRoot);
        using var db = new VaultDatabase(cloudRoot);

        var itemDir = Path.Combine(cloudRoot, "library", "ITEM0001");
        Directory.CreateDirectory(itemDir);
        var pdfPath = Path.Combine(itemDir, "paper.pdf");
        File.WriteAllText(pdfPath, "%PDF-1.4\n%%EOF\n");

        var figuresDir = Path.Combine(cloudRoot, ".quillore", "figures");
        Directory.CreateDirectory(figuresDir);
        var figPath = Path.Combine(figuresDir, "FIG_001.png");
        File.WriteAllBytes(figPath, [0x89, 0x50, 0x4E, 0x47]);

        var cloudPaths = new[]
        {
            Path.Combine(_tempRoot, "OneDrive"),
            cloudRoot,
            Path.Combine(cloudRoot, "library"),
            itemDir,
            pdfPath,
            figuresDir,
            figPath,
        };

        using var _ = FileSystemSafety.UseTestProbe(
            getAttributes: p => cloudPaths.Any(c => PathEquals(p, c))
                ? (Directory.Exists(p) ? FileAttributes.Directory : FileAttributes.Normal) | FileAttributes.ReparsePoint
                : null,
            readReparseTag: p => cloudPaths.Any(c => PathEquals(p, c))
                ? FileSystemSafety.ReparseTagLookupResult.FromTag(FileSystemSafety.IoReparseTagCloud)
                : null);

        Assert.Equal(Path.GetFullPath(cloudRoot), WebViewAssetPolicy.ResolveCanonicalPath(cloudRoot));
        Assert.Equal(Path.GetFullPath(pdfPath), db.ResolveSafePath("library/ITEM0001/paper.pdf"));
        Assert.Equal(Path.GetFullPath(figPath), WebViewAssetPolicy.ResolveSafeFigurePath(cloudRoot, "FIG_001"));
    }

    [Theory]
    [InlineData(FileSystemSafety.IoReparseTagSymlink, true)]
    [InlineData(FileSystemSafety.IoReparseTagMountPoint, true)]
    [InlineData(0u, false)] // Simulated FindFirstFileW failure (fail closed)
    public void WebViewAssetPolicy_RejectsSymlinkMountPointAndTagLookupErrors(uint tag, bool lookupSucceeded)
    {
        var vaultRoot = Path.Combine(_tempRoot, $"vault-reject-{tag}-{lookupSucceeded}");
        Directory.CreateDirectory(vaultRoot);
        using var db = new VaultDatabase(vaultRoot);

        var itemDir = Path.Combine(vaultRoot, "library", "ITEM0002");
        Directory.CreateDirectory(itemDir);
        var pdfPath = Path.Combine(itemDir, "paper.pdf");
        File.WriteAllText(pdfPath, "%PDF-1.4\n%%EOF\n");

        var figuresDir = Path.Combine(vaultRoot, ".quillore", "figures");
        Directory.CreateDirectory(figuresDir);
        var figPath = Path.Combine(figuresDir, "FIG_002.png");
        File.WriteAllBytes(figPath, [0x89, 0x50, 0x4E, 0x47]);

        var lookupResult = lookupSucceeded
            ? FileSystemSafety.ReparseTagLookupResult.FromTag(tag)
            : FileSystemSafety.ReparseTagLookupResult.Failed;

        using (SimulateReparseTag(itemDir, lookupResult, isDirectory: true))
        {
            Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafePath("library/ITEM0002/paper.pdf"));
        }

        using (SimulateReparseTag(figPath, lookupResult, isDirectory: false))
        {
            Assert.Throws<UnauthorizedAccessException>(() => WebViewAssetPolicy.ResolveSafeFigurePath(vaultRoot, "FIG_002"));
        }
    }

    [Fact]
    public void S3BlobClient_ValidateLocalRoot_AllowsCloudAncestor_AndRejectsSymlinkMountPointAndReadErrors()
    {
        var oneDriveAncestor = Path.Combine(_tempRoot, "OneDrive");
        var localBlobRoot = Path.Combine(oneDriveAncestor, "Quillore", "blobs");
        Directory.CreateDirectory(localBlobRoot);

        using (SimulateReparseTag(oneDriveAncestor, FileSystemSafety.ReparseTagLookupResult.FromTag(FileSystemSafety.IoReparseTagCloud), isDirectory: true))
        {
            var validated = S3BlobClient.ValidateLocalRoot(localBlobRoot);
            Assert.Equal(Path.GetFullPath(localBlobRoot), validated);
        }

        using (SimulateReparseTag(oneDriveAncestor, FileSystemSafety.ReparseTagLookupResult.FromTag(FileSystemSafety.IoReparseTagSymlink), isDirectory: true))
        {
            Assert.Throws<ArgumentException>(() => S3BlobClient.ValidateLocalRoot(localBlobRoot));
        }

        using (SimulateReparseTag(oneDriveAncestor, FileSystemSafety.ReparseTagLookupResult.FromTag(FileSystemSafety.IoReparseTagMountPoint), isDirectory: true))
        {
            Assert.Throws<ArgumentException>(() => S3BlobClient.ValidateLocalRoot(localBlobRoot));
        }

        using (SimulateReparseTag(oneDriveAncestor, FileSystemSafety.ReparseTagLookupResult.Failed, isDirectory: true))
        {
            Assert.Throws<ArgumentException>(() => S3BlobClient.ValidateLocalRoot(localBlobRoot));
        }
    }

    [Fact]
    public void AutoExportBibStore_TryValidateOutputPath_AllowsCloudBibFile_AndRejectsSymlinkMountPointAndReadErrors()
    {
        var bibDir = Path.Combine(_tempRoot, "OneDrive", "Exports");
        Directory.CreateDirectory(bibDir);
        var bibPath = Path.Combine(bibDir, "references.bib");
        File.WriteAllText(bibPath, "@article{test2026, title={Test}}");

        using (SimulateReparseTag(bibPath, FileSystemSafety.ReparseTagLookupResult.FromTag(FileSystemSafety.IoReparseTagCloud)))
        {
            Assert.True(AutoExportBibStore.TryValidateOutputPath(bibPath, out var normalized, out var error));
            Assert.Equal(Path.GetFullPath(bibPath), normalized);
            Assert.Equal(string.Empty, error);
            Assert.Equal(Path.GetFullPath(bibPath), AutoExportBibStore.ValidateOutputPath(bibPath));
        }

        using (SimulateReparseTag(bibPath, FileSystemSafety.ReparseTagLookupResult.FromTag(FileSystemSafety.IoReparseTagSymlink)))
        {
            Assert.False(AutoExportBibStore.TryValidateOutputPath(bibPath, out _, out var error));
            Assert.NotEmpty(error);
            var ex = Assert.Throws<RpcException>(() => AutoExportBibStore.ValidateOutputPath(bibPath));
            Assert.Equal("invalidFormat", ex.Category);
        }

        using (SimulateReparseTag(bibPath, FileSystemSafety.ReparseTagLookupResult.FromTag(FileSystemSafety.IoReparseTagMountPoint), isDirectory: true))
        {
            Assert.False(AutoExportBibStore.TryValidateOutputPath(bibPath, out _, out var error));
            Assert.NotEmpty(error);
            var ex = Assert.Throws<RpcException>(() => AutoExportBibStore.ValidateOutputPath(bibPath));
            Assert.Equal("invalidFormat", ex.Category);
        }

        using (SimulateReparseTag(bibPath, FileSystemSafety.ReparseTagLookupResult.Failed))
        {
            Assert.False(AutoExportBibStore.TryValidateOutputPath(bibPath, out _, out var error));
            Assert.NotEmpty(error);
            var ex = Assert.Throws<RpcException>(() => AutoExportBibStore.ValidateOutputPath(bibPath));
            Assert.Equal("invalidFormat", ex.Category);
        }
    }
}
