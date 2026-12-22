using System.Collections.Concurrent;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Quillore.Windows.Core.Search;

public sealed record PreparedTokens(
    long[] InputIds,
    long[] AttentionMask,
    long[] PositionIds,
    int LastTokenIndex,
    int ContentLength);

/// <summary>
/// Pure-C# HuggingFace <c>tokenizer.json</c> byte-level BPE tokenizer for Qwen2 / Qwen3 models.
/// Zero extra native dependencies.
/// </summary>
public sealed class QwenBpeTokenizer
{
    private const int MaxCacheEntries = 65_536;

    // Exact pre-tokenizer split regex from Qwen3-Embedding-0.6B-ONNX/tokenizer.json.
    private static readonly Regex PreTokenizerRegex = new(
        @"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    private static readonly char[] ByteToUnicode = BuildByteToUnicode();

    private readonly Dictionary<string, int> _vocab;
    private readonly Dictionary<(string Left, string Right), int> _mergeRanks;
    private readonly ConcurrentDictionary<string, int[]> _pieceCache = new(StringComparer.Ordinal);

    private QwenBpeTokenizer(
        Dictionary<string, int> vocab,
        Dictionary<(string Left, string Right), int> mergeRanks)
    {
        _vocab = vocab;
        _mergeRanks = mergeRanks;
    }

    public static QwenBpeTokenizer LoadFromFile(string tokenizerJsonPath)
    {
        if (!File.Exists(tokenizerJsonPath))
        {
            throw new FileNotFoundException($"Tokenizer file not found: {tokenizerJsonPath}", tokenizerJsonPath);
        }

        using var stream = File.OpenRead(tokenizerJsonPath);
        using var doc = JsonDocument.Parse(stream);
        var root = doc.RootElement;
        if (!root.TryGetProperty("model", out var modelEl))
        {
            throw new InvalidDataException("tokenizer.json is missing the 'model' section.");
        }

        var vocab = new Dictionary<string, int>(160_000, StringComparer.Ordinal);
        if (modelEl.TryGetProperty("vocab", out var vocabEl) && vocabEl.ValueKind == JsonValueKind.Object)
        {
            foreach (var prop in vocabEl.EnumerateObject())
            {
                if (prop.Value.TryGetInt32(out var id))
                {
                    vocab[prop.Name] = id;
                }
            }
        }

        if (root.TryGetProperty("added_tokens", out var addedEl) && addedEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var entry in addedEl.EnumerateArray())
            {
                if (entry.TryGetProperty("content", out var contentEl)
                    && contentEl.ValueKind == JsonValueKind.String
                    && entry.TryGetProperty("id", out var idEl)
                    && idEl.TryGetInt32(out var id))
                {
                    var content = contentEl.GetString();
                    if (!string.IsNullOrEmpty(content))
                    {
                        vocab[content] = id;
                    }
                }
            }
        }

        var mergeRanks = new Dictionary<(string Left, string Right), int>(160_000);
        if (modelEl.TryGetProperty("merges", out var mergesEl) && mergesEl.ValueKind == JsonValueKind.Array)
        {
            int rank = 0;
            foreach (var item in mergesEl.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.Array)
                {
                    if (item.GetArrayLength() >= 2)
                    {
                        var left = item[0].GetString();
                        var right = item[1].GetString();
                        if (left is not null && right is not null)
                        {
                            mergeRanks.TryAdd((left, right), rank++);
                        }
                    }
                }
                else if (item.ValueKind == JsonValueKind.String)
                {
                    var line = item.GetString();
                    if (line is null) continue;
                    var sep = line.IndexOf(' ');
                    if (sep > 0 && sep + 1 < line.Length)
                    {
                        var left = line[..sep];
                        var right = line[(sep + 1)..];
                        mergeRanks.TryAdd((left, right), rank++);
                    }
                }
            }
        }

        if (vocab.Count == 0)
        {
            throw new InvalidDataException("tokenizer.json contained an empty vocabulary.");
        }

        return new QwenBpeTokenizer(vocab, mergeRanks);
    }

    public int TokenCount(string text)
    {
        if (string.IsNullOrEmpty(text)) return 0;
        var normalized = NormalizeSafe(text);
        int count = 0;
        foreach (Match match in PreTokenizerRegex.Matches(normalized))
        {
            var piece = match.Value;
            if (piece.Length == 0) continue;
            count += EncodePiece(piece).Length;
        }
        return count;
    }

    public List<int> Encode(string text)
    {
        var ids = new List<int>();
        if (string.IsNullOrEmpty(text)) return ids;

        var normalized = NormalizeSafe(text);
        foreach (Match match in PreTokenizerRegex.Matches(normalized))
        {
            var piece = match.Value;
            if (piece.Length == 0) continue;
            ids.AddRange(EncodePiece(piece));
        }
        return ids;
    }

    internal static string NormalizeSafe(string text)
    {
        var sanitized = SanitizeLoneSurrogates(text);
        return sanitized.Normalize(NormalizationForm.FormC);
    }

    private static string SanitizeLoneSurrogates(string text)
    {
        int len = text.Length;
        for (int i = 0; i < len; i++)
        {
            char c = text[i];
            if (!char.IsSurrogate(c)) continue;
            if (char.IsHighSurrogate(c) && i + 1 < len && char.IsLowSurrogate(text[i + 1]))
            {
                i++;
                continue;
            }

            // Slow path: found at least one unpaired surrogate; replace lone surrogates with U+FFFD.
            var sb = new StringBuilder(len);
            sb.Append(text, 0, i);
            for (int j = i; j < len; j++)
            {
                char ch = text[j];
                if (!char.IsSurrogate(ch))
                {
                    sb.Append(ch);
                }
                else if (char.IsHighSurrogate(ch) && j + 1 < len && char.IsLowSurrogate(text[j + 1]))
                {
                    sb.Append(ch);
                    sb.Append(text[j + 1]);
                    j++;
                }
                else
                {
                    sb.Append('\uFFFD');
                }
            }
            return sb.ToString();
        }
        return text;
    }

    public PreparedTokens Prepare(string text, EmbeddingPurpose purpose, int? fixedSequenceLength = null)
    {
        var prepared = purpose switch
        {
            EmbeddingPurpose.Passage => OnnxEmbeddingContract.SanitizePassage(text),
            EmbeddingPurpose.Query => OnnxEmbeddingContract.QueryPrefix + (text ?? "").Trim(),
            _ => OnnxEmbeddingContract.SanitizePassage(text),
        };

        var tokens = Encode(prepared);
        const int maxContentTokens = OnnxEmbeddingContract.SequenceLength - 1;
        if (tokens.Count > maxContentTokens)
        {
            tokens.RemoveRange(maxContentTokens, tokens.Count - maxContentTokens);
        }
        tokens.Add(OnnxEmbeddingContract.EosTokenId);

        int contentLen = tokens.Count;
        if (fixedSequenceLength is int fixedLen && fixedLen > 0)
        {
            if (contentLen > fixedLen)
            {
                tokens.RemoveRange(fixedLen - 1, contentLen - fixedLen);
                tokens[fixedLen - 1] = OnnxEmbeddingContract.EosTokenId;
                contentLen = fixedLen;
            }
            int padLen = fixedLen - contentLen;
            var inputIds = new long[fixedLen];
            var attentionMask = new long[fixedLen];
            var positionIds = new long[fixedLen];

            for (int i = 0; i < padLen; i++)
            {
                inputIds[i] = OnnxEmbeddingContract.PadTokenId;
                attentionMask[i] = 0;
                positionIds[i] = 0;
            }
            for (int i = 0; i < contentLen; i++)
            {
                inputIds[padLen + i] = tokens[i];
                attentionMask[padLen + i] = 1;
                positionIds[padLen + i] = i;
            }
            return new PreparedTokens(inputIds, attentionMask, positionIds, fixedLen - 1, contentLen);
        }
        else
        {
            var inputIds = new long[contentLen];
            var attentionMask = new long[contentLen];
            var positionIds = new long[contentLen];
            for (int i = 0; i < contentLen; i++)
            {
                inputIds[i] = tokens[i];
                attentionMask[i] = 1;
                positionIds[i] = i;
            }
            return new PreparedTokens(inputIds, attentionMask, positionIds, contentLen - 1, contentLen);
        }
    }

    private int[] EncodePiece(string piece)
    {
        if (_pieceCache.TryGetValue(piece, out var cached))
        {
            return cached;
        }

        var utf8 = Encoding.UTF8.GetBytes(piece);
        var symbols = new List<string>(utf8.Length);
        for (int i = 0; i < utf8.Length; i++)
        {
            symbols.Add(ByteToUnicode[utf8[i]].ToString());
        }

        ApplyBpeMerges(symbols);

        var ids = new List<int>(symbols.Count);
        foreach (var sym in symbols)
        {
            if (_vocab.TryGetValue(sym, out var id))
            {
                ids.Add(id);
            }
            else
            {
                // Byte-level fallback for any unexpected symbol.
                foreach (var ch in sym)
                {
                    if (_vocab.TryGetValue(ch.ToString(), out var cid))
                    {
                        ids.Add(cid);
                    }
                }
            }
        }

        var result = ids.ToArray();
        if (_pieceCache.Count > MaxCacheEntries)
        {
            _pieceCache.Clear();
        }
        _pieceCache.TryAdd(piece, result);
        return result;
    }

    private void ApplyBpeMerges(List<string> symbols)
    {
        while (symbols.Count > 1)
        {
            int bestRank = int.MaxValue;
            int bestIndex = -1;
            string bestLeft = "";
            string bestRight = "";

            for (int i = 0; i < symbols.Count - 1; i++)
            {
                var left = symbols[i];
                var right = symbols[i + 1];
                if (_mergeRanks.TryGetValue((left, right), out var rank) && rank < bestRank)
                {
                    bestRank = rank;
                    bestIndex = i;
                    bestLeft = left;
                    bestRight = right;
                }
            }

            if (bestIndex < 0) break;

            var merged = string.Concat(bestLeft, bestRight);
            int write = 0;
            int read = 0;
            while (read < symbols.Count)
            {
                if (read + 1 < symbols.Count
                    && symbols[read] == bestLeft
                    && symbols[read + 1] == bestRight)
                {
                    symbols[write++] = merged;
                    read += 2;
                }
                else
                {
                    symbols[write++] = symbols[read++];
                }
            }
            if (write < symbols.Count)
            {
                symbols.RemoveRange(write, symbols.Count - write);
            }
        }
    }

    /// <summary>
    /// Standard GPT-2 / Qwen byte-to-Unicode reversible mapping table (<c>bytes_to_unicode</c>).
    /// </summary>
    private static char[] BuildByteToUnicode()
    {
        var present = new bool[256];
        var table = new char[256];

        for (int b = '!'; b <= '~'; b++) { present[b] = true; table[b] = (char)b; }
        for (int b = 0xA1; b <= 0xAC; b++) { present[b] = true; table[b] = (char)b; }
        for (int b = 0xAE; b <= 0xFF; b++) { present[b] = true; table[b] = (char)b; }

        int nextCodePoint = 256;
        for (int b = 0; b < 256; b++)
        {
            if (!present[b])
            {
                table[b] = (char)nextCodePoint++;
            }
        }
        return table;
    }
}
