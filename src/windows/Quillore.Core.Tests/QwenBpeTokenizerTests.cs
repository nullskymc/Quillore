using System.Text;
using System.Text.Json;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class QwenBpeTokenizerTests : IDisposable
{
    private readonly string _tempDir;

    public QwenBpeTokenizerTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), $"quillore-bpe-tests-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    [Fact]
    public void LoadFromFile_MissingFile_ThrowsFileNotFoundException()
    {
        var missingPath = Path.Combine(_tempDir, "does-not-exist.json");
        Assert.Throws<FileNotFoundException>(() => QwenBpeTokenizer.LoadFromFile(missingPath));
    }

    [Fact]
    public void LoadFromFile_MissingModelSection_ThrowsInvalidDataException()
    {
        var path = Path.Combine(_tempDir, "no-model.json");
        File.WriteAllText(path, """{"version": "1.0"}""");

        Assert.Throws<InvalidDataException>(() => QwenBpeTokenizer.LoadFromFile(path));
    }

    [Fact]
    public void LoadFromFile_EmptyVocab_ThrowsInvalidDataException()
    {
        var path = Path.Combine(_tempDir, "empty-vocab.json");
        File.WriteAllText(path, """{"model": {"vocab": {}, "merges": []}}""");

        Assert.Throws<InvalidDataException>(() => QwenBpeTokenizer.LoadFromFile(path));
    }

    [Fact]
    public void EncodeAndTokenCount_AppliesByteLevelBpeMergesInRankOrder()
    {
        var tokenizerPath = WriteSyntheticTokenizer(useArrayMerges: false);
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokenizerPath);

        Assert.Empty(tokenizer.Encode(""));
        Assert.Equal(0, tokenizer.TokenCount(""));

        // "hello" should merge h+e -> he, l+l -> ll, he+ll -> hell, hell+o -> hello (single token 1004)
        var helloIds = tokenizer.Encode("hello");
        Assert.Single(helloIds);
        Assert.Equal(1004, helloIds[0]);
        Assert.Equal(helloIds.Count, tokenizer.TokenCount("hello"));

        // " world" starts with space (mapped to U+0120 'Ġ' in GPT-2/Qwen byte_to_unicode)
        var phraseIds = tokenizer.Encode("hello world");
        Assert.Equal(2, phraseIds.Count);
        Assert.Equal(1004, phraseIds[0]); // "hello"
        Assert.Equal(1009, phraseIds[1]); // "Ġworld"
        Assert.Equal(phraseIds.Count, tokenizer.TokenCount("hello world"));
    }

    [Fact]
    public void LoadFromFile_SupportsArrayFormatMergesAndAddedTokens()
    {
        var tokenizerPath = WriteSyntheticTokenizer(useArrayMerges: true);
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokenizerPath);

        var ids = tokenizer.Encode("hello world");
        Assert.Equal(new[] { 1004, 1009 }, ids);
    }

    [Fact]
    public void Encode_HandlesMultiByteUtf8AndCjkCharacters()
    {
        var tokenizerPath = WriteSyntheticTokenizer(useArrayMerges: false);
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokenizerPath);

        // "论文" is 6 UTF-8 bytes -> 6 byte-level tokens when no CJK merges exist
        var ids = tokenizer.Encode("论文");
        Assert.Equal(6, ids.Count);
        Assert.Equal(6, tokenizer.TokenCount("论文"));
    }

    [Fact]
    public void NormalizeSafe_NormalizesNfdToNfcAndReplacesUnpairedSurrogates()
    {
        // "e" + combining acute accent -> single NFC 'é'
        var decomposed = "cafe\u0301";
        var normalized = QwenBpeTokenizer.NormalizeSafe(decomposed);
        Assert.Equal("caf\u00E9", normalized);

        // Valid surrogate pair (😀) is preserved; lone high/low surrogates become U+FFFD
        var mixed = "ok \uD83D\uDE00 bad \uD800 end \uDC00";
        var sanitized = QwenBpeTokenizer.NormalizeSafe(mixed);
        Assert.Contains("\uD83D\uDE00", sanitized);
        Assert.Contains("\uFFFD", sanitized);
        Assert.Equal(sanitized, sanitized.Normalize(NormalizationForm.FormC));
    }

    [Fact]
    public void Prepare_PassageAndQuery_AppliesContractAndAppendsEos()
    {
        var tokenizerPath = WriteSyntheticTokenizer(useArrayMerges: false);
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokenizerPath);

        var passage = tokenizer.Prepare("  hello   world  ", EmbeddingPurpose.Passage);
        Assert.Equal(3, passage.ContentLength); // "hello", " world", EOS
        Assert.Equal(OnnxEmbeddingContract.EosTokenId, passage.InputIds[^1]);
        Assert.Equal(passage.ContentLength - 1, passage.LastTokenIndex);
        Assert.All(passage.AttentionMask, m => Assert.Equal(1L, m));
        Assert.Equal(new long[] { 0, 1, 2 }, passage.PositionIds);

        var query = tokenizer.Prepare("  hello  ", EmbeddingPurpose.Query);
        // Query prepends OnnxEmbeddingContract.QueryPrefix, so it has significantly more tokens than passage
        Assert.True(query.ContentLength > passage.ContentLength);
        Assert.Equal(OnnxEmbeddingContract.EosTokenId, query.InputIds[^1]);
        Assert.Equal(query.ContentLength - 1, query.LastTokenIndex);
    }

    [Fact]
    public void Prepare_WithFixedSequenceLength_LeftPadsAndTruncatesWithEos()
    {
        var tokenizerPath = WriteSyntheticTokenizer(useArrayMerges: false);
        var tokenizer = QwenBpeTokenizer.LoadFromFile(tokenizerPath);

        // Short input left-padded to fixed length 8
        var padded = tokenizer.Prepare("hello world", EmbeddingPurpose.Passage, fixedSequenceLength: 8);
        Assert.Equal(8, padded.InputIds.Length);
        Assert.Equal(3, padded.ContentLength);
        Assert.Equal(7, padded.LastTokenIndex);
        // First 5 positions are pad tokens with attention_mask = 0 and position_ids = 0
        for (int i = 0; i < 5; i++)
        {
            Assert.Equal(OnnxEmbeddingContract.PadTokenId, padded.InputIds[i]);
            Assert.Equal(0L, padded.AttentionMask[i]);
            Assert.Equal(0L, padded.PositionIds[i]);
        }
        // Last 3 positions are content + EOS with attention_mask = 1 and position_ids = 0, 1, 2
        Assert.Equal(1004L, padded.InputIds[5]);
        Assert.Equal(1009L, padded.InputIds[6]);
        Assert.Equal(OnnxEmbeddingContract.EosTokenId, padded.InputIds[7]);
        Assert.Equal(new long[] { 1, 1, 1 }, padded.AttentionMask[5..]);
        Assert.Equal(new long[] { 0, 1, 2 }, padded.PositionIds[5..]);

        // Long input truncated to fixed length 5 with EOS preserved at index 4
        var longText = string.Join(' ', Enumerable.Repeat("abcdefghij", 30));
        var truncated = tokenizer.Prepare(longText, EmbeddingPurpose.Passage, fixedSequenceLength: 5);
        Assert.Equal(5, truncated.InputIds.Length);
        Assert.Equal(5, truncated.ContentLength);
        Assert.Equal(4, truncated.LastTokenIndex);
        Assert.Equal(OnnxEmbeddingContract.EosTokenId, truncated.InputIds[4]);
        Assert.All(truncated.AttentionMask, m => Assert.Equal(1L, m));

        // Dynamic length still caps at OnnxEmbeddingContract.SequenceLength (128)
        var dynamicTrunc = tokenizer.Prepare(longText, EmbeddingPurpose.Passage);
        Assert.Equal(OnnxEmbeddingContract.SequenceLength, dynamicTrunc.InputIds.Length);
        Assert.Equal(OnnxEmbeddingContract.EosTokenId, dynamicTrunc.InputIds[^1]);
    }

    private string WriteSyntheticTokenizer(bool useArrayMerges)
    {
        // Build complete 256-entry byte-to-unicode base vocab so any UTF-8 text encodes cleanly.
        var byteTable = BuildByteToUnicode();
        var vocab = new Dictionary<string, int>(StringComparer.Ordinal);
        for (int b = 0; b < 256; b++)
        {
            vocab[byteTable[b].ToString()] = b;
        }

        // Merged tokens for "hello" and " world" (space -> '\u0120' = 'Ġ')
        vocab["he"] = 1000;
        vocab["ll"] = 1001;
        vocab["hell"] = 1002;
        vocab["wo"] = 1003;
        vocab["hello"] = 1004;
        vocab["rl"] = 1005;
        vocab["worl"] = 1006;
        vocab["world"] = 1007;
        vocab["\u0120w"] = 1008;
        vocab["\u0120world"] = 1009;

        var mergePairs = new (string Left, string Right)[]
        {
            ("h", "e"),
            ("l", "l"),
            ("he", "ll"),
            ("hell", "o"),
            ("w", "o"),
            ("r", "l"),
            ("wo", "rl"),
            ("worl", "d"),
            ("\u0120", "world"),
        };

        object mergesObj = useArrayMerges
            ? mergePairs.Select(p => new[] { p.Left, p.Right }).ToArray()
            : mergePairs.Select(p => $"{p.Left} {p.Right}").ToArray();

        var root = new
        {
            model = new
            {
                type = "BPE",
                vocab,
                merges = mergesObj,
            },
            added_tokens = new[]
            {
                new { id = OnnxEmbeddingContract.EosTokenId, content = "<|endoftext|>" },
            },
        };

        var path = Path.Combine(_tempDir, useArrayMerges ? "tokenizer-array.json" : "tokenizer.json");
        File.WriteAllText(path, JsonSerializer.Serialize(root));
        return path;
    }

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
            if (!present[b]) table[b] = (char)nextCodePoint++;
        }
        return table;
    }
}
