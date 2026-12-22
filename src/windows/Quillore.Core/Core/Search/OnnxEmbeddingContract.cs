using System.Text;
using System.Text.RegularExpressions;

namespace Quillore.Windows.Core.Search;

public enum EmbeddingPurpose
{
    Passage,
    Query,
}

/// <summary>
/// Model contract, install paths, and PDF text sanitization helpers for Windows local ONNX embedding search.
/// Mirrors macOS <c>EmbeddingContract.swift</c> with Qwen3-Embedding-0.6B-ONNX (<c>q4f16</c>).
/// </summary>
public static partial class OnnxEmbeddingContract
{
    public const int SequenceLength = 128;
    /// <summary><c>&lt;|endoftext|&gt;</c>. Qwen3-Embedding left-pads (when fixed-length) and pools on EOS.</summary>
    public const int PadTokenId = 151643;
    public const int EosTokenId = 151643;
    public const int VectorDimension = 1024;

    public const string DefaultQueryPrefix =
        "Instruct: Given a web search query, retrieve relevant passages that answer the query\nQuery:";
    public const string AcademicQueryPrefix =
        "Instruct: Given an academic research query, retrieve relevant passages from scientific papers that answer the query\nQuery:";
    public const string QueryPrefix = AcademicQueryPrefix;

    public const string EmbedderId = "qwen3-embedding-0.6b-onnx-q4f16-v1";
    public const string ModelFileName = "model.onnx";
    public const string TokenizerFileName = "tokenizer.json";
    public const string ModelScopeRepo = "onnx-community/Qwen3-Embedding-0.6B-ONNX";
    public const string HuggingFaceRepo = "onnx-community/Qwen3-Embedding-0.6B-ONNX";
    public const string RemoteModelRelPath = "onnx/model_q4f16.onnx";
    public const string RemoteTokenizerRelPath = "tokenizer.json";

    public const long ExpectedModelBytes = 567_458_583L;
    public const string ExpectedModelSha256 = "7f9ebb9a77c428f2b4c2d8ed8a2ee64f292a0b1ce7a3f027ccaaef150ef7bdd1";
    public const long ExpectedTokenizerBytes = 11_423_705L;
    public const string ExpectedTokenizerSha256 = "def76fb086971c7867b829c23a26261e38d9d74e02139253b38aeb9df8b4b50a";
    public const long ExpectedTotalDownloadBytes = ExpectedModelBytes + ExpectedTokenizerBytes;

    private static readonly string[] PreferredModelFileNames =
    {
        "model.onnx",
        "model_q4f16.onnx",
        "model_int8.onnx",
        "model_quantized.onnx",
    };

    private static readonly Regex LatexitFullRegex = new(
        @"<latexit\b[^>]*>[\s\S]*?</latexit>",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex LatexitTagRegex = new(
        @"</?latexit\b[^>]*>",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex Base64BlobRegex = new(
        @"(?<![A-Za-z0-9+/=:/._-])([A-Za-z0-9+/]{40,}={0,2})(?![A-Za-z0-9+/=])",
        RegexOptions.Compiled);

    private static readonly Regex HorizontalSpaceRegex = new(
        @"[ \t]{2,}",
        RegexOptions.Compiled);

    public static string DefaultInstallDirectory =>
        Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Quillore",
            "models",
            "qwen3_onnx");

    public static string ResolvedModelDirectory()
    {
        var rawOverride = Environment.GetEnvironmentVariable("QUILLORE_MODEL_DIR")?.Trim();
        if (!string.IsNullOrEmpty(rawOverride))
        {
            return Path.GetFullPath(rawOverride);
        }
        return DefaultInstallDirectory;
    }

    public static string? FindModelFile(string directory)
    {
        if (string.IsNullOrWhiteSpace(directory) || !Directory.Exists(directory))
        {
            return null;
        }
        foreach (var name in PreferredModelFileNames)
        {
            var candidate = Path.Combine(directory, name);
            if (File.Exists(candidate)) return candidate;
        }
        try
        {
            return Directory.EnumerateFiles(directory, "*.onnx", SearchOption.TopDirectoryOnly)
                .OrderBy(p => p, StringComparer.OrdinalIgnoreCase)
                .FirstOrDefault();
        }
        catch
        {
            return null;
        }
    }

    public static bool IsModelDirectoryReady(string directory)
    {
        if (FindModelFile(directory) is null) return false;
        return File.Exists(Path.Combine(directory, TokenizerFileName));
    }

    public static string DefaultBaseUrl()
    {
        var overrideUrl = Environment.GetEnvironmentVariable("QUILLORE_MODEL_URL")?.Trim();
        if (!string.IsNullOrEmpty(overrideUrl)
            && Uri.TryCreate(overrideUrl, UriKind.Absolute, out var uri)
            && string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            return overrideUrl.TrimEnd('/');
        }

        var hfEndpoint = Environment.GetEnvironmentVariable("HF_ENDPOINT")?.Trim();
        if (!string.IsNullOrEmpty(hfEndpoint)
            && Uri.TryCreate(hfEndpoint, UriKind.Absolute, out var hfUri)
            && string.Equals(hfUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            return $"{hfEndpoint.TrimEnd('/')}/{HuggingFaceRepo}/resolve/main";
        }

        return $"https://modelscope.cn/models/{ModelScopeRepo}/resolve/master";
    }

    public static string SanitizePassage(string? text)
    {
        if (string.IsNullOrEmpty(text)) return "";
        var stripped = StripPdfNoise(text);
        if (stripped.Length == 0) return "";
        var parts = stripped.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        return string.Join(' ', parts);
    }

    public static string StripPdfNoise(string? text)
    {
        if (string.IsNullOrEmpty(text)) return "";
        var cleaned = StripControlCharacters(text);
        if (cleaned.Length == 0) return cleaned;

        var lower = cleaned.ToLowerInvariant();
        if (lower.Contains("<latexit", StringComparison.Ordinal)
            || lower.Contains("</latexit", StringComparison.Ordinal))
        {
            cleaned = LatexitFullRegex.Replace(cleaned, " ");
            cleaned = LatexitTagRegex.Replace(cleaned, " ");
        }

        if (cleaned.Length >= 40)
        {
            cleaned = Base64BlobRegex.Replace(cleaned, match =>
                IsLikelyBase64Noise(match.Groups[1].Value) ? " " : match.Value);
        }

        cleaned = HorizontalSpaceRegex.Replace(cleaned, " ");
        var lines = cleaned.Split(new[] { "\r\n", "\r", "\n" }, StringSplitOptions.None);
        for (int i = 0; i < lines.Length; i++)
        {
            lines[i] = lines[i].Trim(' ');
        }
        return string.Join('\n', lines);
    }

    public static bool ContainsPdfNoise(string? text)
    {
        if (string.IsNullOrEmpty(text)) return false;
        var lower = text.ToLowerInvariant();
        if (lower.Contains("<latexit", StringComparison.Ordinal)
            || lower.Contains("</latexit", StringComparison.Ordinal)
            || lower.Contains("sha1_base64", StringComparison.Ordinal))
        {
            return true;
        }
        if (text.Length < 40) return false;
        foreach (Match match in Base64BlobRegex.Matches(text))
        {
            if (IsLikelyBase64Noise(match.Groups[1].Value)) return true;
        }
        return false;
    }

    public static string StripControlCharacters(string? text)
    {
        if (string.IsNullOrEmpty(text)) return "";
        bool hasNoise = false;
        foreach (var ch in text)
        {
            if (IsControlNoiseChar(ch))
            {
                hasNoise = true;
                break;
            }
        }
        if (!hasNoise) return text;

        var sb = new StringBuilder(text.Length);
        foreach (var ch in text)
        {
            if (!IsControlNoiseChar(ch)) sb.Append(ch);
        }
        return sb.ToString();
    }

    public static bool IsGarbledControlText(string? text)
    {
        if (string.IsNullOrEmpty(text)) return false;
        int total = 0;
        int noise = 0;
        foreach (var ch in text)
        {
            total++;
            if (IsControlNoiseChar(ch)) noise++;
        }
        if (total == 0 || noise == 0) return false;
        return noise >= 3 || (double)noise / total > 0.15;
    }

    private static bool IsLikelyBase64Noise(string token)
    {
        if (token.Length < 40) return false;
        bool hasUpper = false, hasLower = false, hasDigit = false, hasBase64Punct = false;
        foreach (var ch in token)
        {
            if (ch is >= 'A' and <= 'Z') hasUpper = true;
            else if (ch is >= 'a' and <= 'z') hasLower = true;
            else if (ch is >= '0' and <= '9') hasDigit = true;
            else if (ch is '+' or '/' or '=') hasBase64Punct = true;
        }
        return hasUpper && hasLower && (hasDigit || hasBase64Punct);
    }

    private static bool IsControlNoiseChar(char ch) =>
        ch == '\uFFFD' || ch == '\u007F' || (ch < '\u0020' && ch != '\t' && ch != '\n' && ch != '\r');
}
