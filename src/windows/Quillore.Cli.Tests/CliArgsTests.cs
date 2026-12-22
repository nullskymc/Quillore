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
}
