using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class WebViewAssetPolicyTests : IDisposable
{
    private readonly string _tempRoot;

    public WebViewAssetPolicyTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-asset-policy-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    [Theory]
    [InlineData("ABCD1234")]
    [InlineData("ann_1-2")]
    [InlineData("a")]
    [InlineData("Z9_-0")]
    [InlineData("fig-2026_01_01")]
    public void IsValidFigureKey_AllowsStrictAllowlistKeys(string key)
    {
        Assert.True(WebViewAssetPolicy.IsValidFigureKey(key));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData(".")]
    [InlineData("..")]
    [InlineData("../secret")]
    [InlineData(@"..\secret")]
    [InlineData("../../secret")]
    [InlineData("sub/key")]
    [InlineData(@"sub\key")]
    [InlineData(@"C:\Windows\win")]
    [InlineData("C:/Windows/win")]
    [InlineData(@"\\server\share\img")]
    [InlineData("key.png")]
    [InlineData("key with space")]
    [InlineData("key\n")]
    [InlineData("key\r\n")]
    [InlineData("key\0")]
    [InlineData("%2E%2E")]
    [InlineData("foo%2Fbar")]
    public void IsValidFigureKey_RejectsInvalidAndTraversalKeys(string? key)
    {
        Assert.False(WebViewAssetPolicy.IsValidFigureKey(key));
    }

    [Theory]
    [InlineData("ABCD1234")]
    [InlineData("ann_key-01")]
    public void ResolveSafeFigurePath_ConfinesValidKeysToFiguresDirectory(string key)
    {
        var resolved = WebViewAssetPolicy.ResolveSafeFigurePath(_tempRoot, key);
        var expected = Path.GetFullPath(Path.Combine(_tempRoot, ".quillore", "figures", $"{key}.png"));

        Assert.Equal(expected, resolved);
    }

    [Theory]
    [InlineData("../secret")]
    [InlineData("../../secret")]
    [InlineData(@"..\secret")]
    [InlineData(@"..\..\secret")]
    [InlineData("sub/nested")]
    [InlineData(@"sub\nested")]
    [InlineData(@"C:\Windows\System32\calc")]
    [InlineData("C:/Windows/System32/calc")]
    [InlineData(@"\\server\share\secret")]
    [InlineData("..")]
    [InlineData(".")]
    [InlineData("")]
    [InlineData(null)]
    public void ResolveSafeFigurePath_ThrowsUnauthorizedForTraversalAndInvalidKeys(string? key)
    {
        Assert.Throws<UnauthorizedAccessException>(() =>
            WebViewAssetPolicy.ResolveSafeFigurePath(_tempRoot, key));
    }

    [Theory]
    [InlineData("%2E%2E%2Fsecret")]
    [InlineData("%2E%2E%5Csecret")]
    [InlineData("%2e%2e%2f%2e%2e%2fsecret")]
    [InlineData("foo%2Fbar")]
    [InlineData("foo%5Cbar")]
    [InlineData("%2E%2E")]
    [InlineData("C%3A%5CWindows%5Cwin")]
    [InlineData("foo%252Fbar")]
    public void ResolveSafeFigurePath_RejectsPercentEncodedEscapesAfterUnescaping(string rawSegment)
    {
        var unescaped = Uri.UnescapeDataString(rawSegment);

        Assert.Throws<UnauthorizedAccessException>(() =>
            WebViewAssetPolicy.ResolveSafeFigurePath(_tempRoot, unescaped));
    }

    [Fact]
    public void VaultDatabase_ResolveSafeFigurePath_ConfinesToFiguresDirectory()
    {
        using var db = new VaultDatabase(_tempRoot);

        var valid = db.ResolveSafeFigurePath("FIG_123-abc");
        Assert.Equal(
            Path.GetFullPath(Path.Combine(db.VaultRoot, ".quillore", "figures", "FIG_123-abc.png")),
            valid);

        // Intra-vault traversal (would stay inside VaultRoot, but must NOT escape .quillore/figures)
        Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafeFigurePath("../../library"));
        Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafeFigurePath("../library"));
        Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafeFigurePath(@"C:\secret"));
    }

    [Theory]
    [InlineData("../outside.pdf")]
    [InlineData(@"..\outside.pdf")]
    [InlineData("library/../../outside.pdf")]
    [InlineData(@"library\..\..\outside.pdf")]
    [InlineData(@"C:\Windows\win.ini")]
    [InlineData("C:/Windows/win.ini")]
    [InlineData(@"\\server\share\file.pdf")]
    [InlineData("//server/share/file.pdf")]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData(".")]
    [InlineData(".quillore/config.json")]
    [InlineData(".quillore/library.sqlite")]
    [InlineData(@"library\..\.quillore\config.json")]
    [InlineData("library/../.quillore/config.json")]
    [InlineData("library")]
    [InlineData("library/")]
    [InlineData("library-other/paper.pdf")]
    public void VaultDatabase_ResolveSafePath_ThrowsUnauthorizedOnEscapeOrAbsolutePaths(string relPath)
    {
        using var db = new VaultDatabase(_tempRoot);

        Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafePath(relPath));
    }

    [Fact]
    public void VaultDatabase_ResolveSafePath_AllowsValidRelativePathsInsideVault()
    {
        using var db = new VaultDatabase(_tempRoot);

        var resolved = db.ResolveSafePath("library/ITEM1/paper.pdf");
        var expected = Path.GetFullPath(Path.Combine(db.VaultRoot, "library", "ITEM1", "paper.pdf"));

        Assert.Equal(expected, resolved);
    }

    [Fact]
    public void VaultDatabase_ResolveSafePath_RejectsFileSymlinkPointingOutsideVault()
    {
        var vaultRoot = Path.Combine(_tempRoot, "vault-file-symlink");
        var outsideDir = Path.Combine(_tempRoot, "outside-file-symlink");
        Directory.CreateDirectory(vaultRoot);
        Directory.CreateDirectory(outsideDir);

        var outsideFile = Path.Combine(outsideDir, "secret.pdf");
        File.WriteAllText(outsideFile, "TOP_SECRET_CANARY");

        using var db = new VaultDatabase(vaultRoot);
        var itemDir = Path.Combine(vaultRoot, "library", "ITEM0001");
        Directory.CreateDirectory(itemDir);

        var linkPath = Path.Combine(itemDir, "marker.pdf");
        File.CreateSymbolicLink(linkPath, outsideFile);

        Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafePath("library/ITEM0001/marker.pdf"));
    }

    [Fact]
    public void VaultDatabase_ResolveSafePath_RejectsIntermediateDirectorySymlinkPointingOutsideVault()
    {
        var vaultRoot = Path.Combine(_tempRoot, "vault-dir-symlink");
        var outsideDir = Path.Combine(_tempRoot, "outside-dir-symlink");
        Directory.CreateDirectory(vaultRoot);
        Directory.CreateDirectory(outsideDir);

        var outsideFile = Path.Combine(outsideDir, "secret.pdf");
        File.WriteAllText(outsideFile, "TOP_SECRET_CANARY");

        using var db = new VaultDatabase(vaultRoot);
        var libraryDir = Path.Combine(vaultRoot, "library");
        Directory.CreateDirectory(libraryDir);

        var linkDir = Path.Combine(libraryDir, "ITEM0002");
        Directory.CreateSymbolicLink(linkDir, outsideDir);

        // Existing target under symlinked directory
        Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafePath("library/ITEM0002/secret.pdf"));
        // Non-existent leaf under symlinked directory (e.g. import/download destination)
        Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafePath("library/ITEM0002/new-upload.pdf"));
    }

    [Fact]
    public void VaultDatabase_ResolveSafePath_RejectsDanglingSymlinkInsideLibrary()
    {
        var vaultRoot = Path.Combine(_tempRoot, "vault-dangling-symlink");
        Directory.CreateDirectory(vaultRoot);

        using var db = new VaultDatabase(vaultRoot);
        var itemDir = Path.Combine(vaultRoot, "library", "ITEM0003");
        Directory.CreateDirectory(itemDir);

        var missingTarget = Path.Combine(_tempRoot, "does-not-exist.pdf");
        var linkPath = Path.Combine(itemDir, "dangling.pdf");
        File.CreateSymbolicLink(linkPath, missingTarget);

        Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafePath("library/ITEM0003/dangling.pdf"));
    }

    [Fact]
    public void ResolveSafeFigurePath_RejectsSymlinkedFigureFileAndDirectory()
    {
        var vaultRoot = Path.Combine(_tempRoot, "vault-fig-symlink");
        var outsideDir = Path.Combine(_tempRoot, "outside-fig-symlink");
        Directory.CreateDirectory(vaultRoot);
        Directory.CreateDirectory(outsideDir);

        var outsidePng = Path.Combine(outsideDir, "secret.png");
        File.WriteAllBytes(outsidePng, [0x89, 0x50, 0x4E, 0x47]);

        var figuresDir = Path.Combine(vaultRoot, ".quillore", "figures");
        Directory.CreateDirectory(figuresDir);
        File.CreateSymbolicLink(Path.Combine(figuresDir, "FIG_LINK.png"), outsidePng);

        Assert.Throws<UnauthorizedAccessException>(() =>
            WebViewAssetPolicy.ResolveSafeFigurePath(vaultRoot, "FIG_LINK"));

        // Also verify symlinked .quillore/figures directory is rejected
        var vaultRoot2 = Path.Combine(_tempRoot, "vault-fig-dir-symlink");
        Directory.CreateDirectory(Path.Combine(vaultRoot2, ".quillore"));
        Directory.CreateSymbolicLink(Path.Combine(vaultRoot2, ".quillore", "figures"), outsideDir);

        Assert.Throws<UnauthorizedAccessException>(() =>
            WebViewAssetPolicy.ResolveSafeFigurePath(vaultRoot2, "secret"));
    }

    [Fact]
    public async Task AttachmentFileSync_DoesNotUploadSymlinkedLibraryFileOrInternalQuilloreConfig()
    {
        var vaultRoot = Path.Combine(_tempRoot, "vault-sync-proof");
        var outsideDir = Path.Combine(_tempRoot, "outside-sync-proof");
        Directory.CreateDirectory(vaultRoot);
        Directory.CreateDirectory(outsideDir);

        var canaryFile = Path.Combine(outsideDir, "canary.pdf");
        await File.WriteAllTextAsync(canaryFile, "%PDF-1.4\nOUTSIDE_CANARY\n%%EOF\n");

        using var db = new VaultDatabase(vaultRoot);
        var configPath = Path.Combine(vaultRoot, ".quillore", "config.json");
        await File.WriteAllTextAsync(configPath, "{\"secret\":\"vault-config-canary\"}");

        var itemDir = Path.Combine(vaultRoot, "library", "ITEM0001");
        Directory.CreateDirectory(itemDir);
        File.CreateSymbolicLink(Path.Combine(itemDir, "marker.pdf"), canaryFile);

        Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafePath("library/ITEM0001/marker.pdf"));
        Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafePath(".quillore/config.json"));

        var createResult = db.CreateItem(JsonDocument.Parse(JsonSerializer.Serialize(new { title = "Proof Item" })).RootElement);
        using var createDoc = JsonDocument.Parse(JsonSerializer.Serialize(createResult));
        var itemKey = createDoc.RootElement.GetProperty("itemKey").GetString()!;

        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = @"
INSERT INTO attachments (
    zotero_key, parent_item_key, filename, content_type, rel_path,
    local_state, zotero_link_mode, version, sync_state, updated_at
) VALUES
    ('ATTSYM01', $pk, 'marker.pdf', 'application/pdf', 'library/ITEM0001/marker.pdf', 'dirty', 'imported_file', 0, 'synced', $t),
    ('ATTCFG01', $pk, 'config.json', 'application/json', '.quillore/config.json', 'dirty', 'imported_file', 0, 'synced', $t)";
            cmd.Parameters.AddWithValue("$pk", itemKey);
            cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
            cmd.ExecuteNonQuery();
        }

        var blobStore = new RecordingBlobStore();
        var report = await AttachmentFileSync.RunAsync(db, blobStore, cachePolicy: "on_demand");

        Assert.Equal(0, report.Uploaded);
        Assert.Empty(blobStore.UploadedKeys);
    }

    private sealed class RecordingBlobStore : IBlobStore
    {
        public string BackendKind => "s3";
        public ConcurrentBag<string> UploadedKeys { get; } = new();

        public Task<BlobDescriptor?> StatAsync(string objectKey, string? providerId, CancellationToken ct = default) =>
            Task.FromResult<BlobDescriptor?>(null);

        public async Task<BlobDescriptor> PutAsync(
            string localPath,
            string objectKey,
            string contentType,
            string sha256,
            CancellationToken ct = default)
        {
            UploadedKeys.Add(objectKey);
            var bytes = await File.ReadAllBytesAsync(localPath, ct);
            return new BlobDescriptor(
                objectKey,
                bytes.LongLength,
                null,
                Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant(),
                $"id:{objectKey}",
                DateTimeOffset.UtcNow);
        }

        public Task<BlobDescriptor> GetToFileAsync(
            string objectKey,
            string? providerId,
            string destinationPath,
            string? expectedSha256 = null,
            CancellationToken ct = default) =>
            throw new NotSupportedException();

        public Task<BlobDescriptor> MoveAsync(
            string oldObjectKey,
            string? oldProviderId,
            string newObjectKey,
            CancellationToken ct = default) =>
            throw new NotSupportedException();

        public Task DeleteAsync(string objectKey, string? providerId, CancellationToken ct = default) =>
            Task.CompletedTask;
    }

    [Fact]
    public void AssetRangeResponse_Forbidden_Returns403WithOriginHeaderAndNoStream()
    {
        var origin = "Access-Control-Allow-Origin: https://quillore.local\r\n";

        using var response = AssetRangeResponse.Forbidden(origin);

        Assert.Equal(403, response.StatusCode);
        Assert.Equal("Forbidden", response.ReasonPhrase);
        Assert.Equal(origin, response.Headers);
        Assert.Null(response.Stream);
        Assert.Equal(0, response.ContentLength);
    }

    [Fact]
    public void TryFindWebDist_ReturnsNullWhenNeitherWebDistNorSrcWebDistExists()
    {
        var isolatedBase = Path.Combine(_tempRoot, "isolated", "bin");
        Directory.CreateDirectory(isolatedBase);

        var found = WebViewAssetPolicy.TryFindWebDist(isolatedBase);

        Assert.Null(found);
    }

    [Fact]
    public void TryFindWebDist_FindsBundledWebDistFirst()
    {
        var repoRoot = Path.Combine(_tempRoot, "repo");
        var devDist = Path.Combine(repoRoot, "src", "web", "dist");
        var binDir = Path.Combine(repoRoot, "bin");
        var bundled = Path.Combine(binDir, "WebDist");
        Directory.CreateDirectory(devDist);
        Directory.CreateDirectory(bundled);

        var found = WebViewAssetPolicy.TryFindWebDist(binDir);

        Assert.Equal(Path.GetFullPath(bundled), Path.GetFullPath(found!));
    }

    [Fact]
    public void TryFindWebDist_WalksAncestorsForSrcWebDist()
    {
        var repoRoot = Path.Combine(_tempRoot, "repo-walk");
        var devDist = Path.Combine(repoRoot, "src", "web", "dist");
        var binDir = Path.Combine(repoRoot, "src", "windows", "Quillore.Windows", "bin", "Debug");
        Directory.CreateDirectory(devDist);
        Directory.CreateDirectory(binDir);

        var found = WebViewAssetPolicy.TryFindWebDist(binDir);

        Assert.Equal(Path.GetFullPath(devDist), Path.GetFullPath(found!));
    }
}
