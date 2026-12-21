using System.Text;

namespace Quillore.Windows.Core.Search;

/// <summary>
/// Shared text segmentation and safe FTS5 query builder for <c>fts_items</c> and <c>fts_chunks</c>.
/// Mirrors macOS <c>SearchTextTokenizer.swift</c> using overlapping CJK bigrams so SQLite FTS5
/// <c>unicode61</c> matches Chinese/Japanese/Korean phrases without requiring Apple NLTokenizer.
/// </summary>
public static class SearchTextTokenizer
{
    private const int MaxQueryTerms = 32;

    private static readonly HashSet<string> EnglishStopwords = new(StringComparer.OrdinalIgnoreCase)
    {
        "a", "an", "the", "of", "in", "on", "at", "to", "for", "with", "by", "from", "as",
        "is", "are", "was", "were", "be", "been", "being",
        "and", "or", "not", "but", "if",
        "it", "its", "this", "that", "these", "those",
        "we", "our", "you", "your", "they", "their",
        "what", "which", "who", "how", "when", "where", "why",
        "can", "could", "would", "should",
        "do", "does", "did", "has", "have", "had",
        "into", "about", "than", "then",
    };

    private static readonly HashSet<string> CjkStopwords = new(StringComparer.Ordinal)
    {
        "的", "了", "在", "是", "和", "与", "中", "对", "为", "从",
        "将", "以", "及", "或", "等", "之", "其", "该", "这", "那",
        "个", "于", "而", "被", "把", "就", "也", "都",
    };

    /// <summary>
    /// Segments CJK runs into overlapping bigrams while preserving ASCII words/hyphens/numbers.
    /// Used identically for indexing <c>fts_chunks</c> and <c>fts_items</c>.
    /// </summary>
    public static string TokenizeForIndex(string? text)
    {
        if (string.IsNullOrEmpty(text)) return "";
        if (!ContainsCjk(text)) return text;

        var parts = new List<string>();
        foreach (var run in SplitRuns(text))
        {
            if (run.IsCjk)
            {
                parts.AddRange(SegmentCjk(run.Text));
            }
            else
            {
                var trimmed = run.Text.Trim();
                if (trimmed.Length > 0) parts.Add(trimmed);
            }
        }
        return string.Join(' ', parts);
    }

    /// <summary>
    /// Builds a safe, quoted OR-joined FTS5 MATCH expression, or returns null when no searchable terms exist.
    /// </summary>
    public static string? BuildFtsMatchQuery(string? query)
    {
        var terms = ExtractQueryTerms(query);
        if (terms.Count == 0) return null;
        var quoted = new string[terms.Count];
        for (int i = 0; i < terms.Count; i++)
        {
            quoted[i] = "\"" + terms[i].Replace("\"", "\"\"", StringComparison.Ordinal) + "\"";
        }
        return string.Join(" OR ", quoted);
    }

    /// <summary>
    /// Lowercased query keywords derived with the same segmentation and stopword filtering
    /// as <see cref="BuildFtsMatchQuery"/>.
    /// </summary>
    public static List<string> ExtractQueryKeywords(string? query)
    {
        var terms = ExtractQueryTerms(query);
        var keywords = new List<string>(terms.Count);
        foreach (var term in terms)
        {
            keywords.Add(term.ToLowerInvariant());
        }
        return keywords;
    }

    public static bool IsCjkRune(Rune r)
    {
        int v = r.Value;
        return (v >= 0x3400 && v <= 0x4DBF)   // CJK Unified Ideographs Extension A
            || (v >= 0x4E00 && v <= 0x9FFF)   // CJK Unified Ideographs
            || (v >= 0xF900 && v <= 0xFAFF)   // CJK Compatibility Ideographs
            || (v >= 0x20000 && v <= 0x2EBEF) // CJK Unified Ideographs Extensions B-F
            || (v >= 0x2F800 && v <= 0x2FA1F) // CJK Compatibility Ideographs Supplement
            || (v >= 0x30000 && v <= 0x323AF) // CJK Unified Ideographs Extensions G-I
            || (v >= 0x3040 && v <= 0x309F)   // Hiragana
            || (v >= 0x30A0 && v <= 0x30FF)   // Katakana
            || (v >= 0x31F0 && v <= 0x31FF)   // Katakana Phonetic Extensions
            || (v >= 0x1100 && v <= 0x11FF)   // Hangul Jamo
            || (v >= 0x3130 && v <= 0x318F)   // Hangul Compatibility Jamo
            || (v >= 0xAC00 && v <= 0xD7AF);  // Hangul Syllables
    }

    private static bool ContainsCjk(string text)
    {
        foreach (var rune in text.EnumerateRunes())
        {
            if (IsCjkRune(rune)) return true;
        }
        return false;
    }

    private static List<string> ExtractQueryTerms(string? query)
    {
        var trimmed = (query ?? "").Trim();
        if (trimmed.Length == 0) return new List<string>();

        var rawTokens = new List<(string Text, bool IsCjk)>();
        foreach (var run in SplitRuns(trimmed))
        {
            if (run.IsCjk)
            {
                foreach (var word in SegmentCjk(run.Text))
                {
                    if (word.Length > 0) rawTokens.Add((word, true));
                }
            }
            else
            {
                foreach (var token in ExtractNonCjkTokens(run.Text))
                {
                    rawTokens.Add((token, false));
                }
            }
        }

        if (rawTokens.Count == 0) return new List<string>();

        var filtered = new List<(string Text, bool IsCjk)>(rawTokens.Count);
        foreach (var token in rawTokens)
        {
            if (token.IsCjk)
            {
                if (!CjkStopwords.Contains(token.Text)) filtered.Add(token);
            }
            else
            {
                if (token.Text.Length >= 2 && !EnglishStopwords.Contains(token.Text))
                {
                    filtered.Add(token);
                }
            }
        }

        var chosen = filtered.Count > 0 ? filtered : rawTokens;
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var terms = new List<string>(Math.Min(chosen.Count, MaxQueryTerms));

        foreach (var token in chosen)
        {
            var dedupKey = token.IsCjk ? token.Text : token.Text.ToLowerInvariant();
            if (!seen.Add(dedupKey)) continue;
            terms.Add(token.Text);
            if (terms.Count >= MaxQueryTerms) break;
        }
        return terms;
    }

    private readonly record struct TextRun(string Text, bool IsCjk);

    private static List<TextRun> SplitRuns(string text)
    {
        var runs = new List<TextRun>();
        var current = new StringBuilder();
        bool? currentIsCjk = null;

        foreach (var rune in text.EnumerateRunes())
        {
            var isCjk = IsCjkRune(rune);
            if (currentIsCjk.HasValue && currentIsCjk.Value != isCjk)
            {
                if (current.Length > 0)
                {
                    runs.Add(new TextRun(current.ToString(), currentIsCjk.Value));
                    current.Clear();
                }
            }
            currentIsCjk = isCjk;
            current.Append(rune.ToString());
        }

        if (currentIsCjk.HasValue && current.Length > 0)
        {
            runs.Add(new TextRun(current.ToString(), currentIsCjk.Value));
        }
        return runs;
    }

    private static List<string> SegmentCjk(string text)
    {
        var runes = new List<Rune>();
        foreach (var rune in text.EnumerateRunes())
        {
            runes.Add(rune);
        }
        if (runes.Count == 0) return new List<string>();
        if (runes.Count == 1) return new List<string> { runes[0].ToString() };

        var bigrams = new List<string>(runes.Count - 1);
        for (int i = 0; i < runes.Count - 1; i++)
        {
            bigrams.Add(string.Concat(runes[i].ToString(), runes[i + 1].ToString()));
        }
        return bigrams;
    }

    private static List<string> ExtractNonCjkTokens(string text)
    {
        var tokens = new List<string>();
        var current = new StringBuilder();

        void Flush()
        {
            if (current.Length == 0) return;
            var cleaned = current.ToString().Trim('-', '_');
            current.Clear();
            if (cleaned.Length == 0) return;
            foreach (var ch in cleaned)
            {
                if (char.IsLetterOrDigit(ch))
                {
                    tokens.Add(cleaned);
                    return;
                }
            }
        }

        foreach (var ch in text)
        {
            if (char.IsLetterOrDigit(ch) || ch == '-' || ch == '_')
            {
                current.Append(ch);
            }
            else
            {
                Flush();
            }
        }
        Flush();
        return tokens;
    }
}
