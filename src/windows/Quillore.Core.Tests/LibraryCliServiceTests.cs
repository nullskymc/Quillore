using System.Net;
using System.Text;
using System.Text.Json;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class LibraryCliServiceTests : IDisposable
{
    private readonly string _vaultRoot;

    public LibraryCliServiceTests()
    {
        _vaultRoot = Path.Combine(Path.GetTempPath(), $"quillore-core-tests-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_vaultRoot);
    }

    public void Dispose()
    {
        try
        {
            if (Directory.Exists(_vaultRoot))
            {
                Directory.Delete(_vaultRoot, recursive: true);
            }
        }
        catch
        {
        }
    }

    [Theory]
    [InlineData("1706.03762", "1706.03762")]
    [InlineData("arXiv:1706.03762v7", "1706.03762")]
    [InlineData("arxiv: 2301.12345v1", "2301.12345")]
    [InlineData("https://arxiv.org/abs/2301.12345v2", "2301.12345")]
    [InlineData("https://arxiv.org/pdf/2301.12345v2.pdf", "2301.12345")]
    [InlineData("https://arxiv.org/html/2301.12345v1", "2301.12345")]
    [InlineData("arxiv.org/abs/2301.12345", "2301.12345")]
    [InlineData("arxiv.org/pdf/2301.12345v2.pdf", "2301.12345")]
    [InlineData("https://arxiv.org/pdf/hep-th/9901001v2.pdf", "hep-th/9901001")]
    [InlineData("hep-th/9901001", "hep-th/9901001")]
    [InlineData("arXiv:hep-th/9901001v2", "hep-th/9901001")]
    [InlineData("cs.LG/0102003", "cs.LG/0102003")]
    [InlineData("10.48550/arXiv.2301.12345", "2301.12345")]
    [InlineData("10.48550/arXiv.2301.12345v2", "2301.12345")]
    [InlineData("https://doi.org/10.48550/arXiv.2301.12345", "2301.12345")]
    [InlineData("doi:10.48550/arXiv.hep-th/9901001", "hep-th/9901001")]
    [InlineData("10.1145/3544548.3580919", null)]
    [InlineData("10.1109/TPAMI.2023.3245678", null)]
    [InlineData("https://doi.org/10.1145/3544548.3580919", null)]
    [InlineData("https://doi.org/10.1109/TPAMI.2023.3245678", null)]
    [InlineData("doi:10.1145/3544548.3580919", null)]
    [InlineData(@"C:\papers\2023.12345\paper", null)]
    [InlineData("/tmp/papers/2023.12345/draft", null)]
    [InlineData("2301.12345.pdf", null)]
    [InlineData("not-an-arxiv-id", null)]
    [InlineData("", null)]
    public void NormalizeArxivId_HandlesModernAndLegacyFormats(string raw, string? expected)
    {
        Assert.Equal(expected, LibraryCliService.NormalizeArxivId(raw));
    }

    [Theory]
    [InlineData("10.1145/3292500.3330701", "10.1145/3292500.3330701")]
    [InlineData("https://doi.org/10.1038/NATURE14539.", "10.1038/nature14539")]
    [InlineData("invalid", null)]
    public void NormalizeDoi_NormalizesValidDois(string raw, string? expected)
    {
        Assert.Equal(expected, LibraryCliService.NormalizeDoi(raw));
    }

    [Fact]
    public void MakeDeepLink_EncodesParameters()
    {
        var link = LibraryCliService.MakeDeepLink("ABC12345", page: 12, tab: "notes", noteKey: "NOTE1", annotationKey: "ANN1");
        Assert.Equal("quillore://open?item=ABC12345&page=12&tab=notes&note=NOTE1&annotation=ANN1", link);
    }

    [Fact]
    public void ResolveItemKey_SupportsKeyCiteKeyAndLegacyArxivId()
    {
        using var db = new VaultDatabase(_vaultRoot);
        var created = LibraryCliService.CreateItemFull(
            db,
            title: "String Theory Notes",
            itemType: "preprint",
            authors: new List<string> { "Edward Witten" },
            year: 1999,
            venue: "arXiv",
            doi: null,
            arxiv: "hep-th/9901001",
            url: null,
            abs: null,
            citeKey: "Witten1999String",
            cols: new List<string>(),
            tags: new List<string>());

        Assert.Equal(created.item_key, LibraryCliService.ResolveItemKey(db, created.item_key));
        Assert.Equal(created.item_key, LibraryCliService.ResolveItemKey(db, created.item_key.ToLowerInvariant()));
        Assert.Equal(created.item_key, LibraryCliService.ResolveItemKey(db, "Witten1999String"));
        Assert.Equal(created.item_key, LibraryCliService.ResolveItemKey(db, "hep-th/9901001"));
        Assert.Equal(created.item_key, LibraryCliService.ResolveItemKey(db, "arxiv:hep-th/9901001v3"));

        // Cite keys are case-sensitive per SKILL.md contract
        var wrongCase = Assert.Throws<CliErrorException>(() => LibraryCliService.ResolveItemKey(db, "witten1999string"));
        Assert.Equal(4, wrongCase.ExitCode);
    }

    [Fact]
    public void ReadItem_ResolvesLegacyArxivIdContainingSlash_WhenNoLocalFileExists()
    {
        using var db = new VaultDatabase(_vaultRoot);
        var created = LibraryCliService.CreateItemFull(
            db,
            title: "Legacy ArXiv Paper",
            itemType: "preprint",
            authors: new List<string> { "Ada Lovelace" },
            year: 1999,
            venue: "arXiv",
            doi: null,
            arxiv: "hep-th/9901001",
            url: null,
            abs: null,
            citeKey: "Lovelace1999Legacy",
            cols: new List<string>(),
            tags: new List<string>());

        LibraryCliService.SaveNoteForCli(db, created.item_key, noteKey: null, "# Summary\nKey finding");

        var result = LibraryCliService.ReadItem(
            db,
            idOrPath: "hep-th/9901001",
            pagesSpec: null,
            includeOutline: false,
            includeNotes: true,
            includeAnnotations: false,
            maxChars: 12000);

        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(result));
        Assert.Equal($"quillore://open?item={created.item_key}", doc.RootElement.GetProperty("deep_link").GetString());
        var notes = doc.RootElement.GetProperty("notes");
        Assert.Equal(1, notes.GetArrayLength());
        Assert.Contains("Key finding", notes[0].GetProperty("markdown").GetString());
    }

    [Fact]
    public void ReadItem_ResolvesSlashContainingCiteKey_WhenNoLocalFileExists()
    {
        using var db = new VaultDatabase(_vaultRoot);
        var created = LibraryCliService.CreateItemFull(
            db,
            title: "Slash Cite Key Paper",
            itemType: "journalArticle",
            authors: new List<string> { "Grace Hopper" },
            year: 2024,
            venue: "Journal",
            doi: null,
            arxiv: null,
            url: null,
            abs: null,
            citeKey: "team/paper2024",
            cols: new List<string>(),
            tags: new List<string>());

        LibraryCliService.SaveNoteForCli(db, created.item_key, noteKey: null, "Note body");

        var result = LibraryCliService.ReadItem(
            db,
            idOrPath: "team/paper2024",
            pagesSpec: null,
            includeOutline: false,
            includeNotes: true,
            includeAnnotations: false,
            maxChars: 12000);

        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(result));
        Assert.Equal($"quillore://open?item={created.item_key}", doc.RootElement.GetProperty("deep_link").GetString());
    }

    [Fact]
    public void ReadItem_MissingPdfPath_ThrowsExitCode4WithPdfNotFound()
    {
        using var db = new VaultDatabase(_vaultRoot);
        var ex = Assert.Throws<CliErrorException>(() =>
            LibraryCliService.ReadItem(db, "/nonexistent/dir/paper.pdf", null, false, false, false, 12000));
        Assert.Equal(4, ex.ExitCode);
        Assert.Contains("PDF not found", ex.Message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void ReadItem_UnknownLegacyArxivId_ThrowsExitCode4WithItemNotFound()
    {
        using var db = new VaultDatabase(_vaultRoot);
        var ex = Assert.Throws<CliErrorException>(() =>
            LibraryCliService.ReadItem(db, "hep-th/9999999", null, false, true, false, 12000));
        Assert.Equal(4, ex.ExitCode);
        Assert.Contains("Item not found", ex.Message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void VaultQueries_CreateListOrganizeAndExportBibTeX()
    {
        using var db = new VaultDatabase(_vaultRoot);
        var (parentCol, _, _) = db.CreateCollectionTuple("Machine Learning", parentKey: null);
        var (childCol, _, _) = db.CreateCollectionTuple("Transformers", parentKey: parentCol);

        Assert.Equal(childCol, LibraryCliService.ResolveCollectionKey(db, "Machine Learning/Transformers"));
        Assert.Equal(childCol, LibraryCliService.ResolveCollectionKey(db, "Transformers"));

        var item = LibraryCliService.CreateItemFull(
            db,
            title: "Attention Is All You Need",
            itemType: "conferencePaper",
            authors: new List<string> { "Ashish Vaswani" },
            year: 2017,
            venue: "NeurIPS",
            doi: "10.48550/arXiv.1706.03762",
            arxiv: "1706.03762",
            url: "https://arxiv.org/abs/1706.03762",
            abs: "Self-attention architecture.",
            citeKey: "vaswani2017attention",
            cols: new List<string> { "Machine Learning/Transformers" },
            tags: new List<string> { "nlp", "transformer" });

        var shown = LibraryCliService.ShowItem(db, "1706.03762");
        Assert.Equal(item.item_key, shown.item_key);
        Assert.Equal("vaswani2017attention", shown.cite_key);
        Assert.Contains("nlp", shown.tags);

        using var treeDoc = JsonDocument.Parse(JsonSerializer.Serialize(LibraryCliService.ListTree(db)));
        Assert.Equal(0, treeDoc.RootElement.GetProperty("unfiled").GetInt32());

        using var listDoc = JsonDocument.Parse(JsonSerializer.Serialize(
            LibraryCliService.ListItems(db, col: "Machine Learning", unfiled: false, tag: "nlp", recent: 10)));
        Assert.Equal(1, listDoc.RootElement.GetProperty("count").GetInt32());

        var bib = LibraryCliService.ExportBibTeX(db, col: null, keysCsv: "vaswani2017attention");
        Assert.Single(bib);
        Assert.Contains("Attention Is All You Need", bib[0].Bibtex);
        Assert.Contains("vaswani2017attention", bib[0].Bibtex);
    }

    [Fact]
    public void Doctor_HealthyVaultReturnsOkTrue()
    {
        using var db = new VaultDatabase(_vaultRoot);
        using var search = new OnnxSearchService();

        var report = LibraryCliService.Doctor(db, search);

        Assert.True(report.ok);
        Assert.Equal("ok", report.sqlite_integrity);
        Assert.Empty(report.issues);
        Assert.Equal(db.VaultRoot, report.vault_root);
        Assert.Equal(db.DbPath, report.db_path);
    }

    [Fact]
    public void SafeResolve_ResolvesPathsInsideVaultAndRejectsTraversalOrAbsolutePaths()
    {
        using var db = new VaultDatabase(_vaultRoot);

        var resolved = LibraryCliService.SafeResolve(db, "library/ITEM1/paper.pdf");
        Assert.NotNull(resolved);
        Assert.StartsWith(Path.GetFullPath(db.VaultRoot), resolved!, StringComparison.OrdinalIgnoreCase);
        Assert.EndsWith(Path.Combine("library", "ITEM1", "paper.pdf"), resolved!, StringComparison.OrdinalIgnoreCase);

        var backslashResolved = LibraryCliService.SafeResolve(db, @"library\ITEM1\notes.md");
        Assert.NotNull(backslashResolved);
        Assert.StartsWith(Path.GetFullPath(db.VaultRoot), backslashResolved!, StringComparison.OrdinalIgnoreCase);

        // Path traversal, absolute paths, UNC paths, and blank values must be rejected (null)
        Assert.Null(LibraryCliService.SafeResolve(db, ""));
        Assert.Null(LibraryCliService.SafeResolve(db, "   "));
        Assert.Null(LibraryCliService.SafeResolve(db, "../outside.pdf"));
        Assert.Null(LibraryCliService.SafeResolve(db, "library/../../outside.pdf"));
        Assert.Null(LibraryCliService.SafeResolve(db, @"C:\Windows\System32\cmd.exe"));
        Assert.Null(LibraryCliService.SafeResolve(db, @"\\server\share\secret.pdf"));
        Assert.Null(LibraryCliService.SafeResolve(db, "//server/share/secret.pdf"));
    }

    [Fact]
    public void ReadItem_IgnoresAttachmentWithTraversalRelPath()
    {
        using var db = new VaultDatabase(_vaultRoot);
        var outsidePdf = Path.Combine(Path.GetDirectoryName(_vaultRoot)!, $"outside-{Guid.NewGuid():N}.pdf");
        TestPdfBuilder.CreatePdf(outsidePdf, new[] { "Top secret outside vault content." });

        try
        {
            var created = LibraryCliService.CreateItemFull(
                db,
                title: "Traversal Guard Test",
                itemType: "journalArticle",
                authors: new List<string> { "Grace Hopper" },
                year: 2025,
                venue: null,
                doi: null,
                arxiv: null,
                url: null,
                abs: null,
                citeKey: "Hopper2025",
                cols: new List<string>(),
                tags: new List<string>());

            var traversalRel = Path.Combine("..", Path.GetFileName(outsidePdf));
            lock (db.SyncRoot)
            {
                using var cmd = db.Connection.CreateCommand();
                cmd.CommandText = @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, local_state, zotero_link_mode, title, version, sync_state, updated_at)
VALUES ('TRAV0001', $pk, 'outside.pdf', 'application/pdf', $rp, 'present', 'imported_file', 'outside.pdf', 0, 'dirty', 1)";
                cmd.Parameters.AddWithValue("$pk", created.item_key);
                cmd.Parameters.AddWithValue("$rp", traversalRel);
                cmd.ExecuteNonQuery();
            }

            var ex = Assert.Throws<CliErrorException>(() => LibraryCliService.ReadItem(
                db,
                idOrPath: created.item_key,
                pagesSpec: null,
                includeOutline: false,
                includeNotes: false,
                includeAnnotations: false,
                maxChars: 4000));
            // Fail-closed policy (#39): traversal attachment paths throw exit code 1 instead of being silently ignored.
            Assert.Equal(1, ex.ExitCode);
        }
        finally
        {
            try { File.Delete(outsidePdf); } catch { }
        }
    }

    [Theory]
    [InlineData("../outside-secret.pdf")]
    [InlineData(@"..\outside-secret.pdf")]
    [InlineData(@"C:\Windows\win.ini")]
    [InlineData(@"\\server\share\outside-secret.pdf")]
    public void ReadItem_EscapedAttachmentPath_FailsClosedAndNeverReadsOutsideVault(string escapedRelPath)
    {
        var outsideFile = Path.Combine(Path.GetDirectoryName(_vaultRoot)!, "outside-secret.pdf");
        File.WriteAllText(outsideFile, "outside secret");
        try
        {
            using var db = new VaultDatabase(_vaultRoot);
            var created = LibraryCliService.CreateItemFull(
                db,
                title: "Escaped Attachment Paper",
                itemType: "preprint",
                authors: new List<string> { "Eve Mallory" },
                year: 2025,
                venue: "arXiv",
                doi: null,
                arxiv: null,
                url: null,
                abs: null,
                citeKey: null,
                cols: new List<string>(),
                tags: new List<string>());

            var attKey = "ATTESCAP";
            lock (db.SyncRoot)
            {
                using (var cmd = db.Connection.CreateCommand())
                {
                    cmd.CommandText = @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, local_state, zotero_link_mode, version, sync_state, updated_at)
VALUES ($ak, $ik, 'outside-secret.pdf', 'application/pdf', $rel, 'present', 'imported_file', 1, 'clean', 1)";
                    cmd.Parameters.AddWithValue("$ak", attKey);
                    cmd.Parameters.AddWithValue("$ik", created.item_key);
                    cmd.Parameters.AddWithValue("$rel", escapedRelPath);
                    cmd.ExecuteNonQuery();
                }

                using (var cmd = db.Connection.CreateCommand())
                {
                    cmd.CommandText = "UPDATE items SET primary_attachment_key = $ak WHERE zotero_key = $ik";
                    cmd.Parameters.AddWithValue("$ak", attKey);
                    cmd.Parameters.AddWithValue("$ik", created.item_key);
                    cmd.ExecuteNonQuery();
                }
            }

            var ex = Assert.Throws<CliErrorException>(() =>
                LibraryCliService.ReadItem(db, created.item_key, null, false, false, false, 12000));
            Assert.Equal(1, ex.ExitCode);
            Assert.Contains("escapes vault root", ex.Message, StringComparison.OrdinalIgnoreCase);
        }
        finally
        {
            try { if (File.Exists(outsideFile)) File.Delete(outsideFile); } catch { }
        }
    }

    [Theory]
    [InlineData("../outside-folder")]
    [InlineData(@"..\outside-folder")]
    [InlineData(@"C:\Windows\System32")]
    [InlineData(@"\\server\share\folder")]
    public void ShowItem_EscapedFolderRelAndAttachmentPath_DoNotResolveOutsideVault(string escapedRelPath)
    {
        using var db = new VaultDatabase(_vaultRoot);
        var created = LibraryCliService.CreateItemFull(
            db,
            title: "Escaped Folder Paper",
            itemType: "preprint",
            authors: new List<string> { "Ada Lovelace" },
            year: 2025,
            venue: "arXiv",
            doi: null,
            arxiv: null,
            url: null,
            abs: null,
            citeKey: null,
            cols: new List<string>(),
            tags: new List<string>());

        lock (db.SyncRoot)
        {
            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = "UPDATE items SET folder_rel_path = $rel WHERE zotero_key = $ik";
                cmd.Parameters.AddWithValue("$rel", escapedRelPath);
                cmd.Parameters.AddWithValue("$ik", created.item_key);
                cmd.ExecuteNonQuery();
            }

            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, local_state, zotero_link_mode, version, sync_state, updated_at)
VALUES ('ATTESC02', $ik, 'secret.pdf', 'application/pdf', $rel, 'present', 'imported_file', 1, 'clean', 1)";
                cmd.Parameters.AddWithValue("$ik", created.item_key);
                cmd.Parameters.AddWithValue("$rel", escapedRelPath);
                cmd.ExecuteNonQuery();
            }
        }

        var detail = LibraryCliService.ShowItem(db, created.item_key);
        Assert.Equal(db.VaultRoot, detail.folder_path);
        Assert.Null(detail.pdf_path);
    }

    [Fact]
    public async Task IngestAsync_ArxivPdfDownloadFails_AttachesWarningAndLeavesNoTempFile()
    {
        using var db = new VaultDatabase(_vaultRoot);
        const string atomXml = """
<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <title>Test Paper For Ingest Warning</title>
    <summary>Abstract text.</summary>
    <published>2024-05-01T00:00:00Z</published>
    <author><name>Jane Researcher</name></author>
  </entry>
</feed>
""";

        using var handler = new StubHttpMessageHandler(req =>
        {
            if (req.RequestUri!.AbsoluteUri.Contains("export.arxiv.org/api/query", StringComparison.OrdinalIgnoreCase))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(atomXml, Encoding.UTF8, "application/atom+xml"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.ServiceUnavailable);
        });
        using var http = new HttpClient(handler);

        var result = await LibraryCliService.IngestAsync(
            db,
            source: "2405.00001",
            cols: new List<string>(),
            tags: new List<string>(),
            offline: false,
            dryRun: false,
            http: http,
            ct: CancellationToken.None);

        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(result));
        Assert.False(string.IsNullOrWhiteSpace(doc.RootElement.GetProperty("item_key").GetString()));
        Assert.Equal(JsonValueKind.Null, doc.RootElement.GetProperty("attachment_key").ValueKind);
        Assert.False(doc.RootElement.GetProperty("deduplicated").GetBoolean());
        var warning = doc.RootElement.GetProperty("warning").GetString();
        Assert.False(string.IsNullOrWhiteSpace(warning));
        Assert.Contains("2405.00001", warning);

        var leftover = Directory.GetFiles(Path.GetTempPath(), "quillore-2405.00001-*.pdf");
        Assert.Empty(leftover);
    }

    [Theory]
    [InlineData("10.1145/3544548.3580919", "10.1145/3544548.3580919", "ACM Sample Paper")]
    [InlineData("10.1109/TPAMI.2023.3245678", "10.1109/tpami.2023.3245678", "IEEE Sample Paper")]
    public async Task IngestAsync_PublisherDois_RouteToCrossrefInsteadOfArxiv(
        string sourceDoi,
        string expectedNormalizedDoi,
        string expectedTitle)
    {
        using var db = new VaultDatabase(_vaultRoot);
        var requestedUris = new List<string>();
        var crossrefJson = JsonSerializer.Serialize(new
        {
            message = new
            {
                title = new[] { expectedTitle },
                author = new[] { new { given = "Ada", family = "Lovelace" } },
                published = new Dictionary<string, object> { ["date-parts"] = new[] { new[] { 2023 } } },
                URL = $"https://doi.org/{expectedNormalizedDoi}",
                type = "journal-article",
            },
        });

        using var handler = new StubHttpMessageHandler(req =>
        {
            var uri = req.RequestUri!.AbsoluteUri;
            requestedUris.Add(uri);
            if (uri.StartsWith("https://api.crossref.org/works/", StringComparison.OrdinalIgnoreCase))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(crossrefJson, Encoding.UTF8, "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.InternalServerError);
        });
        using var http = new HttpClient(handler);

        var result = await LibraryCliService.IngestAsync(
            db,
            source: sourceDoi,
            cols: new List<string>(),
            tags: new List<string>(),
            offline: false,
            dryRun: false,
            http: http,
            ct: CancellationToken.None);

        Assert.Single(requestedUris);
        Assert.StartsWith("https://api.crossref.org/works/", requestedUris[0], StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain(requestedUris, u => u.Contains("arxiv.org", StringComparison.OrdinalIgnoreCase));

        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(result));
        Assert.Equal(expectedNormalizedDoi, doc.RootElement.GetProperty("doi").GetString());
        Assert.Equal(expectedTitle, doc.RootElement.GetProperty("title").GetString());
        Assert.False(doc.RootElement.GetProperty("deduplicated").GetBoolean());
    }

    [Fact]
    public async Task IngestAsync_DataCiteArxivDoi_RoutesToArxivInsteadOfCrossref()
    {
        using var db = new VaultDatabase(_vaultRoot);
        const string atomXml = """
<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <title>DataCite ArXiv Preprint</title>
    <summary>Abstract text.</summary>
    <published>2024-05-01T00:00:00Z</published>
    <author><name>Alan Turing</name></author>
  </entry>
</feed>
""";
        var requestedUris = new List<string>();

        using var handler = new StubHttpMessageHandler(req =>
        {
            var uri = req.RequestUri!.AbsoluteUri;
            requestedUris.Add(uri);
            if (uri.Contains("export.arxiv.org/api/query", StringComparison.OrdinalIgnoreCase))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(atomXml, Encoding.UTF8, "application/atom+xml"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.ServiceUnavailable);
        });
        using var http = new HttpClient(handler);

        var result = await LibraryCliService.IngestAsync(
            db,
            source: "10.48550/arXiv.2405.00001",
            cols: new List<string>(),
            tags: new List<string>(),
            offline: false,
            dryRun: true,
            http: http,
            ct: CancellationToken.None);

        Assert.Single(requestedUris);
        Assert.Contains("export.arxiv.org/api/query", requestedUris[0], StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain(requestedUris, u => u.Contains("crossref.org", StringComparison.OrdinalIgnoreCase));

        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(result));
        Assert.Equal("2405.00001", doc.RootElement.GetProperty("arxiv_id").GetString());
        Assert.Equal("DataCite ArXiv Preprint", doc.RootElement.GetProperty("Title").GetString());
    }

    [Theory]
    [InlineData(@"C:\missing\2023.32456\paper")]
    [InlineData("/missing/2023.32456/paper")]
    public void ReadItem_MissingPathWithEmbeddedArxivDigits_ThrowsPdfNotFound(string missingPath)
    {
        using var db = new VaultDatabase(_vaultRoot);
        var ex = Assert.Throws<CliErrorException>(() => LibraryCliService.ReadItem(
            db,
            idOrPath: missingPath,
            pagesSpec: null,
            includeOutline: false,
            includeNotes: false,
            includeAnnotations: false,
            maxChars: 12000));

        Assert.Equal(4, ex.ExitCode);
        Assert.Contains("PDF not found", ex.Message);
    }

    [Fact]
    public async Task IngestAsync_ArxivHtmlCaptchaResponse_RejectsNonPdfAndLeavesNoAttachmentRow()
    {
        using var db = new VaultDatabase(_vaultRoot);
        const string atomXml = """
<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <title>Rate Limited Paper</title>
    <summary>Abstract text.</summary>
    <published>2024-05-01T00:00:00Z</published>
    <author><name>Jane Researcher</name></author>
  </entry>
</feed>
""";

        var validator = new IngestPublicHostValidator(_ => new[] { IPAddress.Parse("93.184.216.34") });
        using var handler = new StubHttpMessageHandler(req =>
        {
            if (req.RequestUri!.AbsoluteUri.Contains("export.arxiv.org/api/query", StringComparison.OrdinalIgnoreCase))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(atomXml, Encoding.UTF8, "application/atom+xml"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent("<html><body>CAPTCHA rate limit</body></html>", Encoding.UTF8, "text/html"),
            };
        });
        using var http = new HttpClient(handler);

        var result = await LibraryCliService.IngestAsync(
            db,
            source: "2405.00002",
            cols: new List<string>(),
            tags: new List<string>(),
            offline: false,
            dryRun: false,
            http: http,
            hostValidator: validator,
            ct: CancellationToken.None);

        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(result));
        var itemKey = doc.RootElement.GetProperty("item_key").GetString()!;
        Assert.False(string.IsNullOrWhiteSpace(itemKey));
        Assert.Equal(JsonValueKind.Null, doc.RootElement.GetProperty("attachment_key").ValueKind);
        Assert.Contains("%PDF-", doc.RootElement.GetProperty("warning").GetString(), StringComparison.OrdinalIgnoreCase);

        Assert.Equal(0, CountAttachmentRows(db, itemKey));
        Assert.Empty(Directory.GetFiles(Path.GetTempPath(), "quillore-arXiv_2405.00002-*.pdf"));
    }

    [Fact]
    public async Task IngestAsync_MissingPdfHeaderBytes_RejectsAndLeavesNoAttachmentRow()
    {
        using var db = new VaultDatabase(_vaultRoot);
        const string atomXml = """
<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <title>Binary Garbage Paper</title>
    <summary>Abstract text.</summary>
    <published>2024-05-01T00:00:00Z</published>
    <author><name>Jane Researcher</name></author>
  </entry>
</feed>
""";

        var validator = new IngestPublicHostValidator(_ => new[] { IPAddress.Parse("93.184.216.34") });
        using var handler = new StubHttpMessageHandler(req =>
        {
            if (req.RequestUri!.AbsoluteUri.Contains("export.arxiv.org/api/query", StringComparison.OrdinalIgnoreCase))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(atomXml, Encoding.UTF8, "application/atom+xml"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new ByteArrayContent(Encoding.ASCII.GetBytes("NOTPDF-1.7\nbody")),
            };
        });
        using var http = new HttpClient(handler);

        var result = await LibraryCliService.IngestAsync(
            db,
            source: "2405.00003",
            cols: new List<string>(),
            tags: new List<string>(),
            offline: false,
            dryRun: false,
            http: http,
            hostValidator: validator,
            ct: CancellationToken.None);

        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(result));
        var itemKey = doc.RootElement.GetProperty("item_key").GetString()!;
        Assert.Equal(JsonValueKind.Null, doc.RootElement.GetProperty("attachment_key").ValueKind);
        Assert.Contains("%PDF-", doc.RootElement.GetProperty("warning").GetString(), StringComparison.OrdinalIgnoreCase);
        Assert.Equal(0, CountAttachmentRows(db, itemKey));
    }

    [Fact]
    public async Task IngestAsync_OversizedPdfResponse_RejectsByContentLengthAndStreamedBytesWithNoAttachmentRow()
    {
        using var db = new VaultDatabase(_vaultRoot);
        const string atomXml = """
<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <title>Huge Paper</title>
    <summary>Abstract text.</summary>
    <published>2024-05-01T00:00:00Z</published>
    <author><name>Jane Researcher</name></author>
  </entry>
</feed>
""";

        var validator = new IngestPublicHostValidator(_ => new[] { IPAddress.Parse("93.184.216.34") });

        // Case 1: Advertised Content-Length > 300 MiB
        using (var handler = new StubHttpMessageHandler(req =>
        {
            if (req.RequestUri!.AbsoluteUri.Contains("export.arxiv.org/api/query", StringComparison.OrdinalIgnoreCase))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(atomXml, Encoding.UTF8, "application/atom+xml"),
                };
            }

            var content = new ByteArrayContent(Encoding.ASCII.GetBytes("%PDF-1.7\n"));
            content.Headers.ContentLength = LibraryCliService.MaxIngestPdfBytes + 1;
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = content };
        }))
        using (var http = new HttpClient(handler))
        {
            var result = await LibraryCliService.IngestAsync(
                db,
                source: "2405.00004",
                cols: new List<string>(),
                tags: new List<string>(),
                offline: false,
                dryRun: false,
                http: http,
                hostValidator: validator,
                ct: CancellationToken.None);

            using var doc = JsonDocument.Parse(JsonSerializer.Serialize(result));
            var itemKey = doc.RootElement.GetProperty("item_key").GetString()!;
            Assert.Equal(JsonValueKind.Null, doc.RootElement.GetProperty("attachment_key").ValueKind);
            Assert.Contains("limit", doc.RootElement.GetProperty("warning").GetString(), StringComparison.OrdinalIgnoreCase);
            Assert.Equal(0, CountAttachmentRows(db, itemKey));
        }

        // Case 2: Streamed payload exceeds cap without Content-Length header
        using (var handler = new StubHttpMessageHandler(req =>
        {
            if (req.RequestUri!.AbsoluteUri.Contains("export.arxiv.org/api/query", StringComparison.OrdinalIgnoreCase))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(atomXml, Encoding.UTF8, "application/atom+xml"),
                };
            }

            var payload = new byte[2048];
            Encoding.ASCII.GetBytes("%PDF-1.7\n").CopyTo(payload, 0);
            var streamContent = new StreamContent(new MemoryStream(payload));
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = streamContent };
        }))
        using (var http = new HttpClient(handler))
        {
            var result = await LibraryCliService.IngestAsync(
                db,
                source: "2405.00005",
                cols: new List<string>(),
                tags: new List<string>(),
                offline: false,
                dryRun: false,
                http: http,
                hostValidator: validator,
                maxPdfBytes: 1024,
                ct: CancellationToken.None);

            using var doc = JsonDocument.Parse(JsonSerializer.Serialize(result));
            var itemKey = doc.RootElement.GetProperty("item_key").GetString()!;
            Assert.Equal(JsonValueKind.Null, doc.RootElement.GetProperty("attachment_key").ValueKind);
            Assert.Contains("limit", doc.RootElement.GetProperty("warning").GetString(), StringComparison.OrdinalIgnoreCase);
            Assert.Equal(0, CountAttachmentRows(db, itemKey));
        }
    }

    [Fact]
    public void ImportLocalPdf_RejectsNonPdfFileBeforeCopyingIntoVault()
    {
        using var db = new VaultDatabase(_vaultRoot);
        var created = LibraryCliService.CreateItemFull(
            db, "Non PDF Test", "journalArticle", new List<string> { "Ada Lovelace" },
            2024, "Journal", null, null, null, null, null, new List<string>(), new List<string>());

        var fakePdf = Path.Combine(_vaultRoot, "fake.pdf");
        File.WriteAllText(fakePdf, "<html><body>Not a PDF</body></html>");

        var ex = Assert.Throws<Quillore.Windows.Bridge.RpcException>(() =>
            db.ImportLocalPdf(created.item_key, fakePdf));
        Assert.Equal("invalidFormat", ex.Category);
        Assert.Contains("%PDF-", ex.Message, StringComparison.OrdinalIgnoreCase);

        Assert.Equal(0, CountAttachmentRows(db, created.item_key));
        var itemLibDir = Path.Combine(_vaultRoot, "library", created.item_key);
        Assert.False(Directory.Exists(itemLibDir));
    }

    [Fact]
    public async Task IngestAsync_GenericPublicPaperUrl_ResolvesHtmlMetadataAndDownloadsPdf()
    {
        using var db = new VaultDatabase(_vaultRoot);
        const string paperHtml = """
<!doctype html>
<html>
<head>
  <title>Ignored HTML Title</title>
  <meta name="citation_title" content="Efficient Attention via Sparse Kernels">
  <meta name="citation_author" content="Grace Hopper">
  <meta name="citation_author" content="Alan Turing">
  <meta name="citation_publication_date" content="2025/03/15">
  <meta name="citation_journal_title" content="Journal of Systems">
  <meta name="citation_abstract" content="A concise paper abstract.">
  <meta name="citation_pdf_url" content="/papers/sparse-kernels.pdf">
</head>
<body>Paper page</body>
</html>
""";
        var pdfBytes = Encoding.ASCII.GetBytes("%PDF-1.7\n%Fake valid PDF header\n");
        var validator = new IngestPublicHostValidator(_ => new[] { IPAddress.Parse("93.184.216.34") });

        using var handler = new StubHttpMessageHandler(req =>
        {
            var uri = req.RequestUri!.AbsoluteUri;
            if (uri == "https://papers.example.org/papers/sparse-kernels")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(paperHtml, Encoding.UTF8, "text/html"),
                };
            }
            if (uri == "https://papers.example.org/papers/sparse-kernels.pdf")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(pdfBytes),
                };
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });
        using var http = new HttpClient(handler);

        var result = await LibraryCliService.IngestAsync(
            db,
            source: "https://papers.example.org/papers/sparse-kernels",
            cols: new List<string>(),
            tags: new List<string>(),
            offline: false,
            dryRun: false,
            http: http,
            hostValidator: validator,
            ct: CancellationToken.None);

        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(result));
        var itemKey = doc.RootElement.GetProperty("item_key").GetString()!;
        var attKey = doc.RootElement.GetProperty("attachment_key").GetString();
        Assert.False(string.IsNullOrWhiteSpace(itemKey));
        Assert.False(string.IsNullOrWhiteSpace(attKey));
        Assert.Equal("Efficient Attention via Sparse Kernels", doc.RootElement.GetProperty("title").GetString());
        Assert.False(doc.RootElement.GetProperty("deduplicated").GetBoolean());

        var shown = LibraryCliService.ShowItem(db, itemKey);
        Assert.Equal(2025, shown.year);
        Assert.Equal("Journal of Systems", shown.venue);
        Assert.Equal(1, CountAttachmentRows(db, itemKey));
    }

    [Fact]
    public async Task IngestAsync_GenericPaperUrlWithEmbeddedDoi_ResolvesViaCrossref()
    {
        using var db = new VaultDatabase(_vaultRoot);
        const string html = """
<html><head>
  <meta name="citation_doi" content="10.1145/3544548.3580919">
</head><body></body></html>
""";
        var crossrefJson = JsonSerializer.Serialize(new
        {
            message = new
            {
                title = new[] { "Embedded DOI Paper" },
                author = new[] { new { given = "Ada", family = "Lovelace" } },
                published = new Dictionary<string, object> { ["date-parts"] = new[] { new[] { 2024 } } },
                URL = "https://doi.org/10.1145/3544548.3580919",
                type = "journal-article",
            },
        });
        var validator = new IngestPublicHostValidator(_ => new[] { IPAddress.Parse("93.184.216.34") });

        using var handler = new StubHttpMessageHandler(req =>
        {
            var uri = req.RequestUri!.AbsoluteUri;
            if (uri == "https://publisher.example.org/article/1")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(html, Encoding.UTF8, "text/html"),
                };
            }
            if (uri.StartsWith("https://api.crossref.org/works/", StringComparison.OrdinalIgnoreCase))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(crossrefJson, Encoding.UTF8, "application/json"),
                };
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });
        using var http = new HttpClient(handler);

        var result = await LibraryCliService.IngestAsync(
            db,
            source: "https://publisher.example.org/article/1",
            cols: new List<string>(),
            tags: new List<string>(),
            offline: false,
            dryRun: false,
            http: http,
            hostValidator: validator,
            ct: CancellationToken.None);

        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(result));
        Assert.Equal("10.1145/3544548.3580919", doc.RootElement.GetProperty("doi").GetString());
        Assert.Equal("Embedded DOI Paper", doc.RootElement.GetProperty("title").GetString());
    }

    [Theory]
    [InlineData("http://localhost/paper")]
    [InlineData("http://sub.localhost/paper")]
    [InlineData("http://127.0.0.1/paper")]
    [InlineData("http://10.0.0.1/paper")]
    [InlineData("http://172.16.0.1/paper")]
    [InlineData("http://192.168.1.1/paper")]
    [InlineData("http://169.254.169.254/latest/meta-data/")]
    [InlineData("http://[::1]/paper")]
    [InlineData("http://[fc00::1]/paper")]
    [InlineData("http://[fe80::1]/paper")]
    [InlineData("http://[::ffff:127.0.0.1]/paper")]
    public async Task IngestAsync_DisallowedLocalOrPrivateUrls_FailBeforeNetworkRequest(string blockedUrl)
    {
        using var db = new VaultDatabase(_vaultRoot);
        int requestCount = 0;
        using var handler = new StubHttpMessageHandler(_ =>
        {
            requestCount++;
            return new HttpResponseMessage(HttpStatusCode.OK);
        });
        using var http = new HttpClient(handler);

        var ex = await Assert.ThrowsAsync<CliErrorException>(() =>
            LibraryCliService.IngestAsync(
                db,
                source: blockedUrl,
                cols: new List<string>(),
                tags: new List<string>(),
                offline: false,
                dryRun: false,
                http: http,
                hostValidator: IngestPublicHostValidator.Live,
                ct: CancellationToken.None));

        Assert.Equal(5, ex.ExitCode);
        Assert.Contains("Disallowed ingest URL", ex.Message, StringComparison.OrdinalIgnoreCase);
        Assert.Equal(0, requestCount);
    }

    [Fact]
    public async Task IngestAsync_RedirectToPrivateHost_IsBlocked()
    {
        using var db = new VaultDatabase(_vaultRoot);
        var requested = new List<string>();
        var validator = new IngestPublicHostValidator(host =>
            host.Equals("public.example.org", StringComparison.OrdinalIgnoreCase)
                ? new[] { IPAddress.Parse("93.184.216.34") }
                : new[] { IPAddress.Parse("127.0.0.1") });

        using var handler = new StubHttpMessageHandler(req =>
        {
            requested.Add(req.RequestUri!.AbsoluteUri);
            var redirect = new HttpResponseMessage(HttpStatusCode.Found);
            redirect.Headers.Location = new Uri("http://127.0.0.1:8080/internal");
            return redirect;
        });
        using var http = new HttpClient(handler);

        var ex = await Assert.ThrowsAsync<CliErrorException>(() =>
            LibraryCliService.IngestAsync(
                db,
                source: "https://public.example.org/redirect",
                cols: new List<string>(),
                tags: new List<string>(),
                offline: false,
                dryRun: false,
                http: http,
                hostValidator: validator,
                ct: CancellationToken.None));

        Assert.Equal(5, ex.ExitCode);
        Assert.Contains("Disallowed ingest URL", ex.Message, StringComparison.OrdinalIgnoreCase);
        Assert.Single(requested);
        Assert.Equal("https://public.example.org/redirect", requested[0]);
    }

    private static int CountAttachmentRows(VaultDatabase db, string itemKey)
    {
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "SELECT COUNT(*) FROM attachments WHERE parent_item_key = $k";
            cmd.Parameters.AddWithValue("$k", itemKey);
            return Convert.ToInt32(cmd.ExecuteScalar() ?? 0);
        }
    }

    [Fact]
    public void UpdateItem_UpdatesAllFields_PreservesOmitted_ClearsOnEmpty_AndRefreshesFts()
    {
        using var db = new VaultDatabase(_vaultRoot);
        var created = LibraryCliService.CreateItemFull(
            db,
            title: "Original Paper",
            itemType: "journalArticle",
            authors: new List<string> { "Initial Author" },
            year: 2021,
            venue: "ICML",
            doi: "10.1000/initial",
            arxiv: "2101.00001",
            url: "https://initial.example.org",
            abs: "Initial abstract",
            citeKey: "Author2021Original",
            cols: new List<string>(),
            tags: new List<string>());

        // Seed an unrelated raw_zotero_json key to confirm it is preserved across bibliographic updates
        lock (db.SyncRoot)
        {
            using var seed = db.Connection.CreateCommand();
            seed.CommandText = "UPDATE items SET raw_zotero_json = '{\"conferenceName\":\"ICML 2021\"}', sync_state = 'synced', updated_at = 1 WHERE zotero_key = $k";
            seed.Parameters.AddWithValue("$k", created.item_key);
            seed.ExecuteNonQuery();
        }

        // Update all metadata fields
        var updated = LibraryCliService.UpdateItem(
            db,
            created.item_key,
            title: "Expanded Paper",
            venue: "NeurIPS",
            year: 2026,
            doi: "10.1145/9999.1111",
            arxiv: "2602.15927",
            url: "https://updated.example.org",
            abs: "Expanded abstract with unique_fts_token",
            citeKey: "Turing2026Expanded",
            itemType: "conferencePaper",
            authors: new List<string> { "Alan Turing", "Ada Lovelace" },
            dateRaw: "2026-12-01",
            publisher: "ACM",
            pages: "10-25",
            volume: "12",
            issue: "3",
            place: "Montreal");

        Assert.Equal("Expanded Paper", updated.title);
        Assert.Equal("conferencePaper", updated.item_type);
        Assert.Equal(new List<string> { "Alan Turing", "Ada Lovelace" }, updated.creators);
        Assert.Equal(2026, updated.year);
        Assert.Equal("2026-12-01", updated.date_raw);
        Assert.Equal("NeurIPS", updated.venue);
        Assert.Equal("ACM", updated.publisher);
        Assert.Equal("10-25", updated.pages);
        Assert.Equal("12", updated.volume);
        Assert.Equal("3", updated.issue);
        Assert.Equal("Montreal", updated.place);
        Assert.Equal("10.1145/9999.1111", updated.doi);
        Assert.Equal("2602.15927", updated.arxiv_id);
        Assert.Equal("https://updated.example.org", updated.url);
        Assert.Equal("Expanded abstract with unique_fts_token", updated.@abstract);
        Assert.Equal("Turing2026Expanded", updated.cite_key);
        Assert.Equal("dirty", updated.sync_state);

        // Verify FTS index was refreshed
        using (var conn = db.OpenReadConnection())
        {
            using var fts = conn.CreateCommand();
            fts.CommandText = "SELECT COUNT(*) FROM fts_items WHERE fts_items MATCH 'unique_fts_token'";
            Assert.Equal(1L, Convert.ToInt64(fts.ExecuteScalar()));
        }

        // Omitted options must preserve existing values
        var partial = LibraryCliService.UpdateItem(db, created.item_key, publisher: "IEEE");
        Assert.Equal("Expanded Paper", partial.title);
        Assert.Equal("IEEE", partial.publisher);
        Assert.Equal("10-25", partial.pages);
        Assert.Equal("NeurIPS", partial.venue);
        Assert.Equal(new List<string> { "Alan Turing", "Ada Lovelace" }, partial.creators);

        // Empty-string values clear optional columns to NULL and remove keys from raw_zotero_json
        var cleared = LibraryCliService.UpdateItem(
            db,
            created.item_key,
            venue: "",
            doi: "",
            arxiv: "",
            url: "",
            abs: "",
            citeKey: "",
            dateRaw: "",
            publisher: "",
            pages: "",
            volume: "",
            issue: "",
            place: "",
            clearYear: true);

        Assert.Equal("Expanded Paper", cleared.title);
        Assert.Equal("conferencePaper", cleared.item_type);
        Assert.Null(cleared.year);
        Assert.Null(cleared.date_raw);
        Assert.Null(cleared.venue);
        Assert.Null(cleared.doi);
        Assert.Null(cleared.arxiv_id);
        Assert.Null(cleared.url);
        Assert.Null(cleared.@abstract);
        Assert.Null(cleared.cite_key);
        Assert.Null(cleared.publisher);
        Assert.Null(cleared.pages);
        Assert.Null(cleared.volume);
        Assert.Null(cleared.issue);
        Assert.Null(cleared.place);

        // Confirm SQLite columns are NULL and conferenceName survived in raw_zotero_json
        using (var conn = db.OpenReadConnection())
        {
            using var cmd = conn.CreateCommand();
            cmd.CommandText = "SELECT year, date_raw, venue, doi, arxiv_id, url, abstract, cite_key, raw_zotero_json, updated_at FROM items WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$k", created.item_key);
            using var r = cmd.ExecuteReader();
            Assert.True(r.Read());
            for (int i = 0; i < 8; i++)
            {
                Assert.True(r.IsDBNull(i), $"Expected column {i} to be NULL after clearing");
            }
            var rawJson = r.GetString(8);
            using var rawDoc = JsonDocument.Parse(rawJson);
            Assert.False(rawDoc.RootElement.TryGetProperty("publisher", out _));
            Assert.False(rawDoc.RootElement.TryGetProperty("pages", out _));
            Assert.False(rawDoc.RootElement.TryGetProperty("volume", out _));
            Assert.False(rawDoc.RootElement.TryGetProperty("issue", out _));
            Assert.False(rawDoc.RootElement.TryGetProperty("place", out _));
            Assert.Equal("ICML 2021", rawDoc.RootElement.GetProperty("conferenceName").GetString());
            Assert.True(r.GetInt64(9) > 1);
        }

        // Blank title or type is rejected with exit code 2
        var blankTitleEx = Assert.Throws<CliErrorException>(() => LibraryCliService.UpdateItem(db, created.item_key, title: "   "));
        Assert.Equal(2, blankTitleEx.ExitCode);

        var blankTypeEx = Assert.Throws<CliErrorException>(() => LibraryCliService.UpdateItem(db, created.item_key, itemType: ""));
        Assert.Equal(2, blankTypeEx.ExitCode);
    }

    private sealed class StubHttpMessageHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, HttpResponseMessage> _responder;

        public StubHttpMessageHandler(Func<HttpRequestMessage, HttpResponseMessage> responder)
        {
            _responder = responder;
        }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            Task.FromResult(_responder(request));
    }
}
