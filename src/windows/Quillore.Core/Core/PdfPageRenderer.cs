using System.Security.Cryptography;
using System.Text;
using Windows.Data.Pdf;
using Windows.Graphics.Imaging;
using Windows.UI;

namespace Quillore.Windows.Core;

public sealed record RenderedPageDto(
    int page,
    string image_path,
    int width,
    int height);

public sealed record RenderDocumentDto(
    string path,
    int dpi,
    List<RenderedPageDto> pages);

/// <summary>
/// Rasterizes requested 1-based PDF pages into PNG images inside <paramref name="outputDirectory"/>.
/// </summary>
public interface IPdfPageRasterizer
{
    Task<RenderDocumentDto> RenderAsync(
        string pdfPath,
        IReadOnlyList<int> pages,
        int dpi,
        string outputDirectory,
        CancellationToken ct = default);
}

/// <summary>
/// Self-contained Windows PDF page renderer backed by WinRT <see cref="PdfDocument"/>
/// (built into Windows 10/11 on both win-x64 and win-arm64 with no external PATH tools).
/// </summary>
public sealed class WindowsPdfPageRasterizer : IPdfPageRasterizer
{
    public static readonly WindowsPdfPageRasterizer Instance = new();

    public async Task<RenderDocumentDto> RenderAsync(
        string pdfPath,
        IReadOnlyList<int> pages,
        int dpi,
        string outputDirectory,
        CancellationToken ct = default)
    {
        if (!OperatingSystem.IsWindows())
        {
            throw new PlatformNotSupportedException("WindowsPdfPageRasterizer requires Windows 10 or later.");
        }

        if (!File.Exists(pdfPath))
        {
            throw new CliErrorException(4, $"PDF not found: {pdfPath}");
        }

        if (pages.Count == 0)
        {
            throw new CliErrorException(2, "At least one page must be specified.");
        }

        int clampedDpi = Math.Clamp(dpi, PdfPageRenderer.MinDpi, PdfPageRenderer.MaxDpi);
        Directory.CreateDirectory(outputDirectory);

        await using var fileStream = new FileStream(pdfPath, FileMode.Open, FileAccess.Read, FileShare.Read);
        using var randomAccess = fileStream.AsRandomAccessStream();
        PdfDocument document;
        try
        {
            document = await PdfDocument.LoadFromStreamAsync(randomAccess).AsTask(ct).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            throw new CliErrorException(1, $"Failed to open PDF '{pdfPath}': {ex.Message}", ex);
        }

        if (document.PageCount == 0)
        {
            throw new CliErrorException(1, $"PDF has no pages: {pdfPath}");
        }

        foreach (var pageNumber in pages)
        {
            if (pageNumber < 1 || pageNumber > document.PageCount)
            {
                throw new CliErrorException(2, $"Page {pageNumber} is out of range (1..{document.PageCount}).");
            }
        }

        var rendered = new List<RenderedPageDto>(pages.Count);
        // WinRT PdfPage.Size is expressed in 96-DPI DIPs.
        double scale = clampedDpi / 96.0;

        foreach (var pageNumber in pages)
        {
            ct.ThrowIfCancellationRequested();
            using var page = document.GetPage((uint)(pageNumber - 1));
            int pixelWidth = Math.Max(1, (int)Math.Round(page.Size.Width * scale));
            int pixelHeight = Math.Max(1, (int)Math.Round(page.Size.Height * scale));

            var options = new PdfPageRenderOptions
            {
                DestinationWidth = (uint)pixelWidth,
                DestinationHeight = (uint)pixelHeight,
                BackgroundColor = Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF),
                BitmapEncoderId = BitmapEncoder.PngEncoderId,
            };

            var imagePath = Path.Combine(outputDirectory, $"page-{pageNumber}.png");
            await using (var outFile = new FileStream(imagePath, FileMode.Create, FileAccess.ReadWrite, FileShare.None))
            using (var outRandomAccess = outFile.AsRandomAccessStream())
            {
                await page.RenderToStreamAsync(outRandomAccess, options).AsTask(ct).ConfigureAwait(false);
                await outRandomAccess.FlushAsync().AsTask(ct).ConfigureAwait(false);
            }

            rendered.Add(new RenderedPageDto(pageNumber, imagePath, pixelWidth, pixelHeight));
        }

        return new RenderDocumentDto(pdfPath, clampedDpi, rendered);
    }
}

public static class PdfPageRenderer
{
    public const int MinDpi = 72;
    public const int MaxDpi = 300;
    public const int DefaultDpi = 150;

    /// <summary>
    /// Parses a 1-based page specification such as <c>"4"</c> or <c>"4-5,19"</c>,
    /// returning unique page numbers in requested order.
    /// </summary>
    public static List<int> ParsePageSelection(string? specification)
    {
        if (string.IsNullOrWhiteSpace(specification))
        {
            throw new CliErrorException(2, "Missing required --pages option (for example: --pages 4 or --pages 4-5,19).");
        }

        var ordered = new List<int>();
        var seen = new HashSet<int>();

        foreach (var rawPart in specification.Split(','))
        {
            var part = rawPart.Trim();
            if (part.Length == 0)
            {
                throw new CliErrorException(2, $"Invalid page range: {specification}");
            }

            var dash = part.IndexOf('-');
            if (dash >= 0)
            {
                if (part.IndexOf('-', dash + 1) >= 0)
                {
                    throw new CliErrorException(2, $"Invalid page range: {specification}");
                }

                if (!int.TryParse(part[..dash].Trim(), out int start)
                    || !int.TryParse(part[(dash + 1)..].Trim(), out int end)
                    || start < 1
                    || end < start)
                {
                    throw new CliErrorException(2, $"Invalid page range: {specification}");
                }

                for (int p = start; p <= end; p++)
                {
                    if (seen.Add(p))
                    {
                        ordered.Add(p);
                    }
                }
            }
            else
            {
                if (!int.TryParse(part, out int page) || page < 1)
                {
                    throw new CliErrorException(2, $"Invalid page range: {specification}");
                }

                if (seen.Add(page))
                {
                    ordered.Add(page);
                }
            }
        }

        if (ordered.Count == 0)
        {
            throw new CliErrorException(2, $"Invalid page range: {specification}");
        }

        return ordered;
    }

    public static (string PdfPath, string? ItemKey) ResolveTargetPdf(
        string idOrPath,
        string? vaultOption,
        Func<string, VaultDatabase> openVault)
    {
        var trimmed = (idOrPath ?? "").Trim();
        if (trimmed.Length == 0)
        {
            throw new CliErrorException(2, "Item id or PDF path must not be empty.");
        }

        var expandedPath = VaultConfigStore.ExpandHome(trimmed);
        bool looksLikePath = trimmed.Contains('/') || trimmed.Contains('\\')
            || trimmed.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase);

        if (looksLikePath && File.Exists(expandedPath))
        {
            return (Path.GetFullPath(expandedPath), null);
        }

        if (trimmed.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase))
        {
            throw new CliErrorException(4, $"PDF not found: {trimmed}");
        }

        var vaultRoot = VaultConfigStore.ResolveVaultRoot(vaultOption);
        using var db = openVault(vaultRoot);
        string itemKey;
        try
        {
            itemKey = LibraryCliService.ResolveItemKey(db, trimmed);
        }
        catch (CliErrorException) when (looksLikePath && LibraryCliService.NormalizeArxivId(trimmed) is null)
        {
            throw new CliErrorException(4, $"PDF not found: {trimmed}");
        }

        var detail = LibraryCliService.ShowItem(db, itemKey);
        if (string.IsNullOrEmpty(detail.pdf_path) || !File.Exists(detail.pdf_path))
        {
            throw new CliErrorException(4, $"No local PDF found for item {itemKey}.");
        }

        return (detail.pdf_path, itemKey);
    }

    public static string ResolveOutputDirectory(string? explicitOut, string pdfPath, string? itemKey)
    {
        if (!string.IsNullOrWhiteSpace(explicitOut))
        {
            return Path.GetFullPath(VaultConfigStore.ExpandHome(explicitOut));
        }

        var bucket = !string.IsNullOrEmpty(itemKey) ? itemKey : ShortHash(pdfPath);
        return Path.Combine(Path.GetTempPath(), "quillore-renders", bucket);
    }

    public static string ShortHash(string value)
    {
        var digest = SHA256.HashData(Encoding.UTF8.GetBytes(value));
        var sb = new StringBuilder(16);
        for (int i = 0; i < 8; i++)
        {
            sb.Append(digest[i].ToString("x2"));
        }
        return sb.ToString();
    }
}
