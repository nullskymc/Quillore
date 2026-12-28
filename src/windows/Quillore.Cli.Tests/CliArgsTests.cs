using Quillore.Cli;
using Xunit;

namespace Quillore.Cli.Tests;

public sealed class CliArgsTests
{
    [Fact]
    public void Parse_OpenSubcommandWithLeadingOptions_TreatsUrlAsFlag()
    {
        var args = CliArgs.Parse(new[] { "--vault", "/tmp/vault", "open", "ITEM1234", "--url", "--json" });

        Assert.Equal(new[] { "open", "ITEM1234" }, args.Positionals);
        Assert.Equal("/tmp/vault", args.GetOption("vault"));
        Assert.True(args.HasFlag("url"));
        Assert.True(args.HasFlag("json"));
        Assert.Null(args.GetOption("url"));
    }

    [Fact]
    public void Parse_OpenSubcommandWithUrlBeforeItemKey_DoesNotConsumeKey()
    {
        var args = CliArgs.Parse(new[] { "--vault", "/tmp/vault", "open", "--url", "ITEM1234" });

        Assert.Equal(new[] { "open", "ITEM1234" }, args.Positionals);
        Assert.True(args.HasFlag("url"));
        Assert.Null(args.GetOption("url"));
    }

    [Fact]
    public void Parse_NonOpenSubcommand_TreatsUrlAsOptionWithValue()
    {
        var args = CliArgs.Parse(new[] { "item", "update", "ITEM1234", "--url", "https://example.com/paper", "--json" });

        Assert.Equal(new[] { "item", "update", "ITEM1234" }, args.Positionals);
        Assert.Equal("https://example.com/paper", args.GetOption("url"));
        Assert.False(args.HasFlag("url"));
        Assert.True(args.HasFlag("json"));
    }

    [Fact]
    public void Parse_UnknownOptionFollowedByDoubleDashFlag_DoesNotConsumeFollowingFlag()
    {
        var args = CliArgs.Parse(new[] { "list", "--unknown-flag", "--json", "--vault", "/tmp/vault" });

        Assert.Equal(new[] { "list" }, args.Positionals);
        Assert.True(args.HasFlag("unknown-flag"));
        Assert.Null(args.GetOption("unknown-flag"));
        Assert.True(args.HasFlag("json"));
        Assert.Equal("/tmp/vault", args.GetOption("vault"));
    }

    [Fact]
    public void Parse_UnknownOptionFollowedByEndOfOptionsSeparator_DoesNotConsumeSeparator()
    {
        var args = CliArgs.Parse(new[] { "search", "--unknown", "--", "--literal-query" });

        Assert.Equal(new[] { "search", "--literal-query" }, args.Positionals);
        Assert.True(args.HasFlag("unknown"));
        Assert.Null(args.GetOption("unknown"));
    }

    [Fact]
    public void Parse_ShortAliasesAndEqualsSyntaxAndGetInt()
    {
        var args = CliArgs.Parse(new[] { "bib", "-o", "refs.bib", "--top=10", "-v" });

        Assert.Equal("refs.bib", args.GetOption("output"));
        Assert.Equal(10, args.GetInt("top"));
        Assert.True(args.HasFlag("version"));

        var badInt = CliArgs.Parse(new[] { "search", "q", "--top", "abc" });
        Assert.Throws<ArgumentException>(() => badInt.GetInt("top"));
    }

    [Fact]
    public void Parse_KnownOptions_ConsumeValuesStartingWithDoubleDash()
    {
        var args = CliArgs.Parse(new[]
        {
            "note", "ITEM1234", "set",
            "--text", "-- markdown heading",
            "--title", "--flag-like-title",
            "--comment", "--",
            "--json",
        });

        Assert.Equal(new[] { "note", "ITEM1234", "set" }, args.Positionals);
        Assert.Equal("-- markdown heading", args.GetOption("text"));
        Assert.Equal("--flag-like-title", args.GetOption("title"));
        Assert.Equal("--", args.GetOption("comment"));
        Assert.True(args.HasFlag("json"));
    }

    [Theory]
    [InlineData("fix")]
    [InlineData("local-only")]
    public void Parse_RemovedNoOpFlags_AreNotTreatedAsKnownFlags(string flag)
    {
        var args = CliArgs.Parse(new[] { "list", $"--{flag}", "value" });

        Assert.False(args.HasFlag(flag));
        Assert.Equal("value", args.GetOption(flag));
        Assert.Equal(new[] { "list" }, args.Positionals);
    }

    [Theory]
    [InlineData("no-sync")]
    [InlineData("no-index")]
    public void Parse_IngestFlagsBeforePositionalSource_ParseAsFlagsAndKeepSource(string flag)
    {
        var args = CliArgs.Parse(new[] { "ingest", $"--{flag}", "2401.12345", "--json" });

        Assert.True(args.HasFlag(flag));
        Assert.Null(args.GetOption(flag));
        Assert.Equal(new[] { "ingest", "2401.12345" }, args.Positionals);
        Assert.True(args.HasFlag("json"));
    }

    [Fact]
    public void Parse_IngestWithBothNoSyncAndNoIndexBeforeSource_KeepsSourceInPositionals()
    {
        var args = CliArgs.Parse(new[] { "ingest", "--no-sync", "--no-index", "2401.12345", "--json" });

        Assert.True(args.HasFlag("no-sync"));
        Assert.True(args.HasFlag("no-index"));
        Assert.True(args.HasFlag("json"));
        Assert.Null(args.GetOption("no-sync"));
        Assert.Null(args.GetOption("no-index"));
        Assert.Equal(new[] { "ingest", "2401.12345" }, args.Positionals);
    }

    [Theory]
    [InlineData("meta-only")]
    [InlineData("files")]
    [InlineData("reindex")]
    [InlineData("clear")]
    [InlineData("clear-token")]
    public void Parse_SyncFlags_AreTreatedAsKnownFlags(string flag)
    {
        var args = CliArgs.Parse(new[] { "sync", $"--{flag}", "extra-positional" });

        Assert.True(args.HasFlag(flag));
        Assert.Null(args.GetOption(flag));
        Assert.Equal(new[] { "sync", "extra-positional" }, args.Positionals);
    }

    [Fact]
    public void Parse_PgConfigOptionsAndValidateAllowedArgs_WorkStrictly()
    {
        var args = CliArgs.Parse(new[]
        {
            "sync", "pg-config",
            "--url", "https://sync.example.com",
            "--token", "jwt-token",
            "--token-file", "/tmp/tok",
            "--json",
        });

        Assert.Equal(new[] { "sync", "pg-config" }, args.Positionals);
        Assert.Equal("https://sync.example.com", args.GetOption("url"));
        Assert.Equal("jwt-token", args.GetOption("token"));
        Assert.Equal("/tmp/tok", args.GetOption("token-file"));
        Assert.True(args.HasFlag("json"));

        args.ValidateAllowedArgs(
            new[] { "json", "quiet", "clear", "clear-token" },
            new[] { "vault", "url", "token", "token-file" });

        var unknownFlagArgs = CliArgs.Parse(new[] { "sync", "--bogus-flag" });
        Assert.Throws<ArgumentException>(() =>
            unknownFlagArgs.ValidateAllowedArgs(new[] { "json" }, new[] { "vault" }));
    }

    [Fact]
    public void Parse_OpenNewWindowFlag_IsKnownFlagAndDoesNotConsumePositional()
    {
        var args = CliArgs.Parse(new[] { "open", "--new-window", "ITEM1234", "--page", "12" });

        Assert.True(args.HasFlag("new-window"));
        Assert.Equal(new[] { "open", "ITEM1234" }, args.Positionals);
        Assert.Equal(12, args.GetInt("page"));
    }

    [Fact]
    public void Parse_BibliographicOptions_ParseSeparatedAndEmptyValuesAsOptions()
    {
        var args = CliArgs.Parse(new[]
        {
            "item", "update", "ITEM1234",
            "--publisher", "ACM",
            "--date", "2026-05-01",
            "--volume", "4",
            "--issue", "2",
            "--place", "New York",
            "--json",
        });

        Assert.Equal(new[] { "item", "update", "ITEM1234" }, args.Positionals);
        Assert.Equal("ACM", args.GetOption("publisher"));
        Assert.Equal("2026-05-01", args.GetOption("date"));
        Assert.Equal("4", args.GetOption("volume"));
        Assert.Equal("2", args.GetOption("issue"));
        Assert.Equal("New York", args.GetOption("place"));
        Assert.True(args.HasFlag("json"));

        var clearArgs = CliArgs.Parse(new[]
        {
            "item", "update", "ITEM1234",
            "--publisher", "",
            "--date", "",
            "--volume", "",
            "--issue", "",
            "--place", "",
            "--json",
        });

        Assert.Equal("", clearArgs.GetOption("publisher"));
        Assert.Equal("", clearArgs.GetOption("date"));
        Assert.Equal("", clearArgs.GetOption("volume"));
        Assert.Equal("", clearArgs.GetOption("issue"));
        Assert.Equal("", clearArgs.GetOption("place"));
        Assert.False(clearArgs.HasFlag("publisher"));
        Assert.False(clearArgs.HasFlag("date"));
        Assert.False(clearArgs.HasFlag("volume"));
        Assert.False(clearArgs.HasFlag("issue"));
        Assert.False(clearArgs.HasFlag("place"));
        Assert.True(clearArgs.HasFlag("json"));
    }
}
