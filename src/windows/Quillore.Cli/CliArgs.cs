namespace Quillore.Cli;

/// <summary>
/// Minimal zero-dependency CLI argument parser allowing flags (including <c>--json</c>,
/// <c>--vault</c>, and <c>--quiet</c>) anywhere after the subcommand, matching <c>skills/quillore/SKILL.md</c>.
/// </summary>
public sealed class CliArgs
{
    private static readonly HashSet<string> KnownFlags = new(StringComparer.OrdinalIgnoreCase)
    {
        "json", "quiet", "tree", "unfiled", "stdin", "to-note", "stdout",
        "dry-run", "offline", "no-sync", "no-index", "rebuild", "skip-verify", "outline",
        "notes", "annotations", "new-window", "help", "version",
        "meta-only", "files", "reindex", "clear", "clear-token",
    };

    private static readonly HashSet<string> KnownOptions = new(StringComparer.OrdinalIgnoreCase)
    {
        "vault", "mode", "top", "col", "tag", "year", "recent", "max-chars",
        "pages", "dpi", "out", "host", "port", "token", "token-file", "idle-timeout",
        "add-col", "rm-col", "add-tag", "rm-tag", "keys", "output",
        "note-key", "page", "text", "comment", "color", "title", "type",
        "author", "date", "venue", "publisher", "volume", "issue", "place",
        "doi", "arxiv", "url", "abstract", "cite-key", "endpoint",
        "parent", "tab", "note", "annotation",
    };

    private static readonly Dictionary<string, string> ShortAliases = new(StringComparer.Ordinal)
    {
        ["-o"] = "output",
        ["-h"] = "help",
        ["-v"] = "version",
    };

    public List<string> Positionals { get; } = new();
    private readonly Dictionary<string, List<string>> _options = new(StringComparer.OrdinalIgnoreCase);
    private readonly HashSet<string> _flags = new(StringComparer.OrdinalIgnoreCase);

    public static CliArgs Parse(IReadOnlyList<string> rawArgs)
    {
        var parsed = new CliArgs();
        bool endOfOptions = false;

        for (int i = 0; i < rawArgs.Count; i++)
        {
            var token = rawArgs[i];
            if (endOfOptions)
            {
                parsed.Positionals.Add(token);
                continue;
            }
            if (token == "--")
            {
                endOfOptions = true;
                continue;
            }

            if (ShortAliases.TryGetValue(token, out var alias))
            {
                if (alias is "help" or "version")
                {
                    parsed._flags.Add(alias);
                }
                else if (i + 1 < rawArgs.Count)
                {
                    parsed.AddOption(alias, rawArgs[++i]);
                }
                else
                {
                    parsed.AddOption(alias, "");
                }
                continue;
            }

            if (token.StartsWith("--", StringComparison.Ordinal))
            {
                var body = token[2..];
                var eq = body.IndexOf('=');
                if (eq >= 0)
                {
                    var key = body[..eq];
                    var val = body[(eq + 1)..];
                    parsed.AddOption(key, val);
                    continue;
                }

                bool isOpenCmd = parsed.Positionals.Count > 0 &&
                    string.Equals(parsed.Positionals[0], "open", StringComparison.OrdinalIgnoreCase);
                if (KnownFlags.Contains(body) || (isOpenCmd && string.Equals(body, "url", StringComparison.OrdinalIgnoreCase)))
                {
                    parsed._flags.Add(body);
                    continue;
                }

                if (KnownOptions.Contains(body))
                {
                    if (i + 1 < rawArgs.Count)
                    {
                        parsed.AddOption(body, rawArgs[++i]);
                    }
                    else
                    {
                        parsed.AddOption(body, "");
                    }
                    continue;
                }

                if (i + 1 < rawArgs.Count && !rawArgs[i + 1].StartsWith("--", StringComparison.Ordinal))
                {
                    parsed.AddOption(body, rawArgs[++i]);
                }
                else
                {
                    parsed._flags.Add(body);
                }
                continue;
            }

            parsed.Positionals.Add(token);
        }

        return parsed;
    }

    public bool HasFlag(string name) => _flags.Contains(name);

    public IReadOnlyCollection<string> FlagNames => _flags;

    public IReadOnlyCollection<string> OptionNames => _options.Keys;

    public void ValidateAllowedArgs(IEnumerable<string> allowedFlags, IEnumerable<string> allowedOptions)
    {
        var flags = new HashSet<string>(allowedFlags, StringComparer.OrdinalIgnoreCase);
        var options = new HashSet<string>(allowedOptions, StringComparer.OrdinalIgnoreCase);

        foreach (var flag in _flags)
        {
            if (!flags.Contains(flag))
            {
                throw new ArgumentException($"Unknown flag: --{flag}");
            }
        }

        foreach (var option in _options.Keys)
        {
            if (!options.Contains(option))
            {
                throw new ArgumentException($"Unknown option: --{option}");
            }
        }
    }

    public string? GetOption(string name) =>
        _options.TryGetValue(name, out var list) && list.Count > 0 ? list[^1] : null;

    public List<string> GetOptions(string name) =>
        _options.TryGetValue(name, out var list) ? new List<string>(list) : new List<string>();

    public int? GetInt(string name)
    {
        var raw = GetOption(name);
        if (raw is null) return null;
        return int.TryParse(raw, out var val) ? val : throw new ArgumentException($"Invalid integer for --{name}: {raw}");
    }

    private void AddOption(string key, string value)
    {
        if (!_options.TryGetValue(key, out var list))
        {
            list = new List<string>();
            _options[key] = list;
        }
        list.Add(value);
    }
}
