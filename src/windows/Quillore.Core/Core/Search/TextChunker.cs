using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace Quillore.Windows.Core.Search;

public sealed record TextChunk(
    string ChunkId,
    string AttachmentKey,
    int PageNumber,
    int ChunkIndex,
    string Text,
    string EmbedText);

/// <summary>
/// SHA-256 of <c>attachmentKey|pageNumber|chunkIndex</c> (UTF-8, lowercase hex).
/// </summary>
public static class ChunkIdentifier
{
    public static string Make(string attachmentKey, int pageNumber, int chunkIndex)
    {
        var payload = Encoding.UTF8.GetBytes($"{attachmentKey}|{pageNumber}|{chunkIndex}");
        var digest = SHA256.HashData(payload);
        return Convert.ToHexString(digest).ToLowerInvariant();
    }
}

/// <summary>
/// Sentence-aware, token-budgeted chunker across all PDF pages.
/// Port of macOS <c>Chunker.swift</c> v2:
/// - Covers every page without page-count or per-page character caps.
/// - Skips reference/bibliography sections in the latter part of the paper and resumes on appendix headings.
/// - Truncates paper title once per document to <see cref="DefaultMaxTitleTokens"/> and packs sentences up to
///   <see cref="DefaultTargetBodyTokens"/> with <see cref="DefaultOverlapTokens"/> overlap.
/// - Hard-splits oversized sentences/tables so no chunk's <c>EmbedText</c> exceeds 127 content tokens (+1 EOS = 128).
/// </summary>
public sealed class TextChunker
{
    public const int DefaultMaxTitleTokens = 24;
    public const int DefaultTargetBodyTokens = 96;
    public const int DefaultOverlapTokens = 16;
    public const int DefaultMinimumPageCharacters = 50;
    public const int DefaultMinimumChunkCharacters = 40;

    private const int MaxEmbedContentTokens = OnnxEmbeddingContract.SequenceLength - 1;

    private static readonly Regex ReferencesHeadingRegex = new(
        @"^(?:(?:\d+(?:\.\d+)*\.?|[IVXLCDM]+\.?)\s+)?(?:references|bibliography|works\s+cited|参考文献)\s*:?$",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex AppendixKeywordRegex = new(
        @"^(?:(?:[A-Z]|\d+)(?:\.\d+)*\.?\s+)?(?:appendix|appendices|附录)(?:[\s:.\-–—].{0,80})?$",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex SupplementaryHeadingRegex = new(
        @"^(?:(?:[A-Z]|\d+)(?:\.\d+)*\.?\s+)?(?:supplementary|supplemental)(?:\s+(?:material|materials|information|appendix|results|experiments|details))?(?:[\s:.\-–—].{0,60})?$",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex LetteredAppendixRegex = new(
        @"^A(?:\.\d+)?\.?\s+[A-Z]",
        RegexOptions.Compiled);

    private static readonly Regex YearRegex = new(
        @"\b(?:19|20)\d{2}\b",
        RegexOptions.Compiled);

    private static readonly Regex SentenceBoundaryRegex = new(
        @"(?<=[.!?。！？；]+)\s+",
        RegexOptions.Compiled);

    private static readonly string[] Abbreviations =
    {
        "fig.", "eq.", "sec.", "vol.", "no.", "dr.", "prof.", "mr.", "mrs.", "ms.",
        "et al.", "e.g.", "i.e.", "vs.", "cf.", "al.", "tab.", "ref.", "refs.", "pp.",
    };

    public int MaxTitleTokens { get; }
    public int TargetBodyTokens { get; }
    public int OverlapTokens { get; }
    public int MinimumPageCharacters { get; }
    public int MinimumChunkCharacters { get; }
    public string? Title { get; }
    private readonly Func<string, int>? _tokenCounter;

    public TextChunker(
        int maxTitleTokens = DefaultMaxTitleTokens,
        int targetBodyTokens = DefaultTargetBodyTokens,
        int overlapTokens = DefaultOverlapTokens,
        int minimumPageCharacters = DefaultMinimumPageCharacters,
        int minimumChunkCharacters = DefaultMinimumChunkCharacters,
        string? title = null,
        Func<string, int>? tokenCounter = null)
    {
        MaxTitleTokens = Math.Max(0, maxTitleTokens);
        TargetBodyTokens = Math.Max(1, targetBodyTokens);
        OverlapTokens = Math.Max(0, Math.Min(overlapTokens, Math.Max(0, TargetBodyTokens - 1)));
        MinimumPageCharacters = Math.Max(0, minimumPageCharacters);
        MinimumChunkCharacters = Math.Max(0, minimumChunkCharacters);
        Title = title;
        _tokenCounter = tokenCounter;
    }

    public static int EstimateTokenCount(string? text)
    {
        if (string.IsNullOrEmpty(text)) return 0;
        double estimate = 0.0;
        foreach (var rune in text.EnumerateRunes())
        {
            if (SearchTextTokenizer.IsCjkRune(rune))
            {
                estimate += 1.0;
            }
            else if (rune.IsAscii)
            {
                int v = rune.Value;
                if (v is >= '0' and <= '9')
                {
                    estimate += 1.0;
                }
                else if (v is (>= 'A' and <= 'Z') or (>= 'a' and <= 'z') or ' ' or '\t' or '\n' or '\r')
                {
                    estimate += 1.0 / 3.5;
                }
                else
                {
                    estimate += 0.6;
                }
            }
            else
            {
                estimate += 1.5;
            }
        }
        return Math.Max(1, (int)Math.Ceiling(estimate));
    }

    public List<TextChunk> Chunk(IReadOnlyList<string> pages, string attachmentKey)
    {
        var chunks = new List<TextChunk>();
        if (pages.Count == 0) return chunks;

        var truncatedTitle = PrepareTruncatedTitle();
        int referenceStartPageIndex = Math.Min(4, Math.Max(1, (int)(pages.Count * 0.25)));
        bool inReferences = false;

        for (int pageIndex = 0; pageIndex < pages.Count; pageIndex++)
        {
            var filteredPage = FilterReferences(
                pages[pageIndex],
                allowReferencesStart: pageIndex >= referenceStartPageIndex,
                ref inReferences);
            var sanitized = OnnxEmbeddingContract.SanitizePassage(filteredPage);
            if (sanitized.Length == 0) continue;
            if (sanitized.Length < MinimumPageCharacters && CountTokens(sanitized) < 16) continue;

            var bodyPieces = BuildPageBodyChunks(sanitized);
            int chunkIndex = 0;
            foreach (var rawPiece in bodyPieces)
            {
                var text = rawPiece.Trim();
                if (text.Length == 0) continue;
                if (text.Length < MinimumChunkCharacters && CountTokens(text) < 16 && bodyPieces.Count > 1) continue;
                if (text.Length < MinimumChunkCharacters && CountTokens(text) < 16 && sanitized.Length < MinimumPageCharacters) continue;

                var embedText = BuildEmbedText(text, truncatedTitle, pageIndex, chunkIndex);
                chunks.Add(new TextChunk(
                    ChunkIdentifier.Make(attachmentKey, pageIndex + 1, chunkIndex),
                    attachmentKey,
                    pageIndex + 1,
                    chunkIndex,
                    text,
                    embedText));
                chunkIndex++;
            }
        }
        return chunks;
    }

    private int CountTokens(string text)
    {
        if (string.IsNullOrEmpty(text)) return 0;
        return _tokenCounter is not null ? _tokenCounter(text) : EstimateTokenCount(text);
    }

    private string? PrepareTruncatedTitle()
    {
        if (MaxTitleTokens <= 0 || string.IsNullOrWhiteSpace(Title)) return null;
        var sanitized = OnnxEmbeddingContract.SanitizePassage(Title);
        if (sanitized.Length == 0) return null;
        var truncated = TruncateToTokenBudget(sanitized, MaxTitleTokens);
        return truncated.Length > 0 ? truncated : null;
    }

    private string BuildEmbedText(string body, string? truncatedTitle, int pageIndex, int chunkIndex)
    {
        bool shouldPrefix = !string.IsNullOrEmpty(truncatedTitle)
            && !(pageIndex == 0 && chunkIndex == 0 && body.Contains(truncatedTitle, StringComparison.OrdinalIgnoreCase));

        var candidate = shouldPrefix ? $"{truncatedTitle}\n{body}" : body;
        if (CountTokens(OnnxEmbeddingContract.SanitizePassage(candidate)) <= MaxEmbedContentTokens)
        {
            return candidate;
        }

        if (shouldPrefix && !string.IsNullOrEmpty(truncatedTitle))
        {
            int prefixTokens = CountTokens(truncatedTitle) + 1;
            int remaining = Math.Max(1, MaxEmbedContentTokens - prefixTokens);
            var trimmedBody = TruncateToTokenBudget(body, remaining);
            var bounded = $"{truncatedTitle}\n{trimmedBody}";
            if (CountTokens(OnnxEmbeddingContract.SanitizePassage(bounded)) <= MaxEmbedContentTokens)
            {
                return bounded;
            }
        }
        return TruncateToTokenBudget(candidate, MaxEmbedContentTokens);
    }

    private List<string> BuildPageBodyChunks(string sanitizedPage)
    {
        var sentences = SplitSentences(sanitizedPage);
        if (sentences.Count == 0) return new List<string>();

        var emitted = new List<string>();
        var current = new List<(string Text, int Tokens)>();
        int currentTokens = 0;

        string? FlushCurrent()
        {
            if (current.Count == 0) return null;
            var joined = string.Join(' ', current.Select(s => s.Text));
            emitted.Add(joined);
            return joined;
        }

        foreach (var sentence in sentences)
        {
            int sentenceTokens = CountTokens(sentence);
            if (sentenceTokens > TargetBodyTokens)
            {
                var oversizedInput = sentence;
                if (current.Count > 0)
                {
                    var buffered = string.Join(' ', current.Select(s => s.Text));
                    if (buffered.Length < MinimumChunkCharacters && currentTokens < 16)
                    {
                        oversizedInput = buffered + " " + sentence;
                    }
                    else
                    {
                        FlushCurrent();
                    }
                    current.Clear();
                    currentTokens = 0;
                }

                var splitPieces = HardSplit(oversizedInput, TargetBodyTokens, OverlapTokens);
                if (splitPieces.Count == 0) continue;
                for (int i = 0; i < splitPieces.Count - 1; i++)
                {
                    emitted.Add(splitPieces[i]);
                }
                var lastPiece = splitPieces[^1];
                int lastTokens = CountTokens(lastPiece);
                if (lastTokens < TargetBodyTokens / 2)
                {
                    current.Add((lastPiece, lastTokens));
                    currentTokens = lastTokens;
                }
                else
                {
                    emitted.Add(lastPiece);
                }
                continue;
            }

            if (current.Count > 0 && currentTokens + sentenceTokens > TargetBodyTokens)
            {
                var prevChunk = FlushCurrent() ?? "";
                var overlapText = ExtractOverlapTail(current, prevChunk);
                current.Clear();
                currentTokens = 0;

                if (overlapText.Length > 0)
                {
                    int overlapCount = CountTokens(overlapText);
                    if (overlapCount + sentenceTokens <= TargetBodyTokens)
                    {
                        current.Add((overlapText, overlapCount));
                        currentTokens = overlapCount;
                    }
                    else if (TargetBodyTokens - sentenceTokens > 0)
                    {
                        var shrunk = TailToTokenBudget(overlapText, TargetBodyTokens - sentenceTokens);
                        if (shrunk.Length > 0)
                        {
                            int shrunkTokens = CountTokens(shrunk);
                            if (shrunkTokens + sentenceTokens <= TargetBodyTokens)
                            {
                                current.Add((shrunk, shrunkTokens));
                                currentTokens = shrunkTokens;
                            }
                        }
                    }
                }
            }

            current.Add((sentence, sentenceTokens));
            currentTokens += sentenceTokens;
        }

        if (current.Count > 0) FlushCurrent();

        for (int i = 0; i < emitted.Count; i++)
        {
            if (CountTokens(emitted[i]) > TargetBodyTokens)
            {
                emitted[i] = TruncateToTokenBudget(emitted[i], TargetBodyTokens);
            }
        }
        return emitted;
    }

    private string ExtractOverlapTail(List<(string Text, int Tokens)> sentences, string fullText)
    {
        if (OverlapTokens <= 0) return "";
        var picked = new List<string>();
        int total = 0;
        for (int i = sentences.Count - 1; i >= 0; i--)
        {
            if (total + sentences[i].Tokens <= OverlapTokens)
            {
                picked.Add(sentences[i].Text);
                total += sentences[i].Tokens;
            }
            else
            {
                break;
            }
        }
        if (picked.Count > 0)
        {
            picked.Reverse();
            return string.Join(' ', picked);
        }
        return TailToTokenBudget(fullText, OverlapTokens);
    }

    private List<string> HardSplit(string text, int maxTokens, int overlapTokens)
    {
        var trimmed = text.Trim();
        if (trimmed.Length == 0) return new List<string>();
        if (CountTokens(trimmed) <= maxTokens) return new List<string> { trimmed };

        var pieces = new List<string>();
        int total = trimmed.Length;
        int start = 0;

        while (start < total)
        {
            while (start < total && char.IsWhiteSpace(trimmed[start])) start++;
            if (start >= total) break;

            int minEnd = SnapForwardNotSplittingSurrogate(trimmed, start + 1, total);
            int low = start + 1;
            int high = total;
            int bestEnd = minEnd;
            while (low <= high)
            {
                int mid = low + (high - low) / 2;
                int probeEnd = SnapBackwardNotSplittingSurrogate(trimmed, mid);
                if (probeEnd <= start)
                {
                    probeEnd = SnapForwardNotSplittingSurrogate(trimmed, mid, total);
                }
                var slice = trimmed[start..probeEnd];
                if (CountTokens(slice) <= maxTokens)
                {
                    bestEnd = Math.Max(bestEnd, probeEnd);
                    low = mid + 1;
                }
                else
                {
                    high = mid - 1;
                }
            }

            int end = SnapBackwardNotSplittingSurrogate(trimmed, bestEnd);
            if (end < total)
            {
                int span = end - start;
                int searchFloor = start + Math.Max(1, (span * 3) / 4);
                for (int i = end - 1; i >= searchFloor; i--)
                {
                    if (char.IsWhiteSpace(trimmed[i]) && i > start)
                    {
                        end = i;
                        break;
                    }
                }
            }
            end = Math.Min(total, Math.Max(minEnd, end));

            var piece = trimmed[start..end].Trim();
            if (piece.Length > 0) pieces.Add(piece);
            if (end >= total) break;

            if (overlapTokens > 0 && end - start > 1)
            {
                int oLow = start + 1;
                int oHigh = end;
                int bestNextStart = end;
                while (oLow <= oHigh)
                {
                    int mid = oLow + (oHigh - oLow) / 2;
                    int probeStart = SnapForwardNotSplittingSurrogate(trimmed, mid, end);
                    var tail = trimmed[probeStart..end];
                    if (CountTokens(tail) <= overlapTokens)
                    {
                        bestNextStart = Math.Min(bestNextStart, probeStart);
                        oHigh = mid - 1;
                    }
                    else
                    {
                        oLow = mid + 1;
                    }
                }

                int nextStart = SnapForwardNotSplittingSurrogate(trimmed, bestNextStart, end);
                if (nextStart < end && nextStart > start && !char.IsWhiteSpace(trimmed[nextStart - 1]))
                {
                    int maxSnap = Math.Min(end, nextStart + Math.Max(1, (end - nextStart) / 3));
                    for (int i = nextStart; i < maxSnap; i++)
                    {
                        if (char.IsWhiteSpace(trimmed[i]) && i + 1 < end)
                        {
                            nextStart = i + 1;
                            break;
                        }
                    }
                }
                start = Math.Max(minEnd, Math.Min(nextStart, end));
            }
            else
            {
                start = Math.Max(minEnd, end);
            }
        }

        return pieces;
    }

    private string TruncateToTokenBudget(string text, int maxTokens)
    {
        var trimmed = text.Trim();
        if (trimmed.Length == 0 || maxTokens <= 0) return "";
        if (CountTokens(trimmed) <= maxTokens) return trimmed;

        int low = 1;
        int high = trimmed.Length;
        int best = 0;
        while (low <= high)
        {
            int mid = low + (high - low) / 2;
            int probeEnd = SnapBackwardNotSplittingSurrogate(trimmed, mid);
            if (probeEnd <= 0)
            {
                low = mid + 1;
                continue;
            }
            if (CountTokens(trimmed[..probeEnd]) <= maxTokens)
            {
                best = Math.Max(best, probeEnd);
                low = mid + 1;
            }
            else
            {
                high = mid - 1;
            }
        }
        if (best <= 0) return "";

        int end = SnapBackwardNotSplittingSurrogate(trimmed, best);
        if (end < trimmed.Length)
        {
            int floor = Math.Max(1, (end * 3) / 4);
            for (int i = end - 1; i >= floor; i--)
            {
                if (char.IsWhiteSpace(trimmed[i]) && i > 0)
                {
                    end = i;
                    break;
                }
            }
        }
        return trimmed[..end].Trim();
    }

    private string TailToTokenBudget(string text, int maxTokens)
    {
        var trimmed = text.Trim();
        if (trimmed.Length == 0 || maxTokens <= 0) return "";
        if (CountTokens(trimmed) <= maxTokens) return trimmed;

        int low = 0;
        int high = trimmed.Length - 1;
        int best = trimmed.Length;
        while (low <= high)
        {
            int mid = low + (high - low) / 2;
            int probeStart = SnapForwardNotSplittingSurrogate(trimmed, mid, trimmed.Length);
            if (CountTokens(trimmed[probeStart..]) <= maxTokens)
            {
                best = Math.Min(best, probeStart);
                high = mid - 1;
            }
            else
            {
                low = mid + 1;
            }
        }
        if (best >= trimmed.Length) return "";

        int start = SnapForwardNotSplittingSurrogate(trimmed, best, trimmed.Length);
        if (start > 0 && !char.IsWhiteSpace(trimmed[start - 1]))
        {
            int maxSnap = Math.Min(trimmed.Length, start + Math.Max(1, (trimmed.Length - start) / 3));
            for (int i = start; i < maxSnap; i++)
            {
                if (char.IsWhiteSpace(trimmed[i]) && i + 1 < trimmed.Length)
                {
                    start = i + 1;
                    break;
                }
            }
        }
        return trimmed[start..].Trim();
    }

    private static int SnapBackwardNotSplittingSurrogate(string s, int index)
    {
        if (index > 0 && index < s.Length && char.IsLowSurrogate(s[index]) && char.IsHighSurrogate(s[index - 1]))
        {
            return index - 1;
        }
        return index;
    }

    private static int SnapForwardNotSplittingSurrogate(string s, int index, int limit)
    {
        if (index > 0 && index < limit && char.IsLowSurrogate(s[index]) && char.IsHighSurrogate(s[index - 1]))
        {
            return index + 1;
        }
        return index;
    }

    private static List<string> SplitSentences(string text)
    {
        var rawParts = SentenceBoundaryRegex.Split(text);
        var sentences = new List<string>(rawParts.Length);
        var buffer = new StringBuilder();

        foreach (var raw in rawParts)
        {
            var part = raw.Trim();
            if (part.Length == 0) continue;

            if (buffer.Length > 0)
            {
                buffer.Append(' ');
            }
            buffer.Append(part);

            if (!EndsWithAbbreviation(part))
            {
                sentences.Add(buffer.ToString());
                buffer.Clear();
            }
        }

        if (buffer.Length > 0)
        {
            sentences.Add(buffer.ToString());
        }
        if (sentences.Count == 0 && text.Trim().Length > 0)
        {
            sentences.Add(text.Trim());
        }
        return sentences;
    }

    private static bool EndsWithAbbreviation(string part)
    {
        foreach (var abbr in Abbreviations)
        {
            if (part.EndsWith(abbr, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }
        // Single uppercase letter initial like "A." or "J."
        if (part.Length >= 2 && part[^1] == '.' && char.IsUpper(part[^2])
            && (part.Length == 2 || char.IsWhiteSpace(part[^3])))
        {
            return true;
        }
        return false;
    }

    private static string FilterReferences(string rawPage, bool allowReferencesStart, ref bool inReferences)
    {
        var lines = rawPage.Split(new[] { "\r\n", "\r", "\n" }, StringSplitOptions.None);
        var kept = new List<string>(lines.Length);

        foreach (var line in lines)
        {
            if (OnnxEmbeddingContract.IsGarbledControlText(line)) continue;
            var trimmed = OnnxEmbeddingContract.StripControlCharacters(line).Trim();
            if (!inReferences)
            {
                if (allowReferencesStart && IsReferencesHeading(trimmed))
                {
                    inReferences = true;
                    continue;
                }
                kept.Add(line);
            }
            else if (IsAppendixHeading(trimmed))
            {
                inReferences = false;
                kept.Add(line);
            }
        }
        return string.Join('\n', kept);
    }

    internal static bool IsReferencesHeading(string line) =>
        line.Length is > 0 and <= 60 && ReferencesHeadingRegex.IsMatch(line);

    internal static bool IsAppendixHeading(string line)
    {
        if (line.Length is 0 or > 100) return false;
        var lower = line.ToLowerInvariant();
        if (lower.Contains("http://", StringComparison.Ordinal)
            || lower.Contains("https://", StringComparison.Ordinal)
            || lower.Contains("available at", StringComparison.Ordinal))
        {
            return false;
        }

        if (AppendixKeywordRegex.IsMatch(line) && (!line.EndsWith('.') || line.Length <= 16))
        {
            return true;
        }
        if (SupplementaryHeadingRegex.IsMatch(line) && !line.EndsWith('.'))
        {
            return true;
        }
        if (line.Length <= 80
            && !line.EndsWith('.')
            && !line.EndsWith(',')
            && !line.Contains(", ", StringComparison.Ordinal)
            && !lower.Contains(" et al", StringComparison.Ordinal)
            && !YearRegex.IsMatch(line)
            && LetteredAppendixRegex.IsMatch(line))
        {
            return true;
        }
        return false;
    }
}
