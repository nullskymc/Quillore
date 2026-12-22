using System.Text;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class TextChunkerUnicodeTests : IDisposable
{
    private readonly string _tempRoot;

    public TextChunkerUnicodeTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-unicode-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private QwenBpeTokenizer CreateSyntheticTokenizer()
    {
        // Build a minimal byte-level vocabulary covering all 256 byte-to-Unicode chars.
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

        var vocabEntries = new List<string>(256);
        for (int i = 0; i < 256; i++)
        {
            var escaped = System.Text.Json.JsonSerializer.Serialize(table[i].ToString());
            vocabEntries.Add($"{escaped}: {i}");
        }

        var json = $$"""
        {
          "model": {
            "vocab": { {{string.Join(", ", vocabEntries)}} },
            "merges": []
          }
        }
        """;

        var path = Path.Combine(_tempRoot, "tokenizer.json");
        File.WriteAllText(path, json, Encoding.UTF8);
        return QwenBpeTokenizer.LoadFromFile(path);
    }

    [Fact]
    public void TextChunker_SupplementaryMathUnicode_NeverSplitsSurrogatesInBinarySearches()
    {
        // Strict token counter that mimics FormC normalization and throws ArgumentException on any lone surrogate.
        static int StrictNormalizeTokenCounter(string text)
        {
            var normalized = text.Normalize(NormalizationForm.FormC);
            int count = 0;
            foreach (var _ in normalized.EnumerateRunes())
            {
                count++;
            }
            return count;
        }

        // Dense stream of supplementary UTF-16 mathematical symbols (each is a 2-char surrogate pair):
        // 𝐀 (U+1D400), 𝑥 (U+1D465), 𝛂 (U+1D6C2), 𝔼 (U+1D53C), 𝔓 (U+1D513), 𝛺 (U+1D6FA)
        var mathSymbols = string.Concat(Enumerable.Repeat("𝐀𝑥𝛂𝔼𝔓𝛺", 40)); // 240 surrogate pairs, no spaces -> forces HardSplit + overlap
        var longMathTitle = string.Concat(Enumerable.Repeat("𝐀𝑥𝛂𝔼𝔓", 15)); // forces TruncateToTokenBudget on title
        var multiSentenceMath =
            string.Concat(Enumerable.Repeat("𝐀𝑥𝛂 ", 20)) + ". " +
            string.Concat(Enumerable.Repeat("𝔼𝔓𝛺 ", 20)) + ". " +
            mathSymbols;

        var chunker = new TextChunker(
            maxTitleTokens: 10,
            targetBodyTokens: 32,
            overlapTokens: 8,
            minimumPageCharacters: 10,
            minimumChunkCharacters: 10,
            title: longMathTitle,
            tokenCounter: StrictNormalizeTokenCounter);

        var chunks = chunker.Chunk(new[] { multiSentenceMath }, "ATT_MATH");

        Assert.NotEmpty(chunks);
        foreach (var chunk in chunks)
        {
            // Every emitted chunk text and embedText must be valid UTF-16 with zero unpaired surrogates.
            _ = chunk.Text.Normalize(NormalizationForm.FormC);
            _ = chunk.EmbedText.Normalize(NormalizationForm.FormC);
        }
    }

    [Fact]
    public void TextChunker_WithQwenBpeTokenizer_IndexesSupplementaryMathSymbolsWithoutException()
    {
        var tokenizer = CreateSyntheticTokenizer();
        var mathPage =
            "Theorem 1: Let 𝐀 ∈ ℝ^{𝑛×𝑛} and 𝐱 ∈ ℂ^𝑛 satisfy 𝔼[‖𝐀𝐱 − 𝐛‖₂²] ≤ 𝛂·Tr(𝔓). " +
            string.Concat(Enumerable.Repeat("𝐀𝑥𝛂𝔼𝔓𝛺 ", 60));

        var chunker = new TextChunker(
            maxTitleTokens: 12,
            targetBodyTokens: 48,
            overlapTokens: 10,
            minimumPageCharacters: 10,
            minimumChunkCharacters: 10,
            title: "Spectral Bounds for 𝐀𝑥𝛂𝔼𝔓𝛺 Operators " + string.Concat(Enumerable.Repeat("𝐀", 30)),
            tokenCounter: tokenizer.TokenCount);

        var chunks = chunker.Chunk(new[] { mathPage }, "ATT_BPE_MATH");
        Assert.NotEmpty(chunks);
        foreach (var chunk in chunks)
        {
            Assert.True(tokenizer.TokenCount(chunk.EmbedText) > 0);
        }
    }

    [Theory]
    [InlineData("\uD835")]                 // lone high surrogate
    [InlineData("\uDC00")]                 // lone low surrogate
    [InlineData("prefix \uD835 suffix")]   // embedded lone high surrogate
    [InlineData("prefix \uDC00 suffix")]   // embedded lone low surrogate
    [InlineData("\uDC00\uD835")]           // reversed surrogate pair
    [InlineData("\uD835\uDC00\uD835")]     // valid pair followed by lone high
    [InlineData("\uDC00\uD835\uDC00")]     // lone low followed by valid pair
    public void QwenBpeTokenizer_MalformedLoneSurrogates_DoesNotThrowArgumentException(string malformed)
    {
        var tokenizer = CreateSyntheticTokenizer();

        int count = tokenizer.TokenCount(malformed);
        var encoded = tokenizer.Encode(malformed);

        Assert.True(count > 0);
        Assert.Equal(count, encoded.Count);
    }
}
