using System.Diagnostics;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;

namespace Quillore.Cli;

internal static class Program
{
    private const string AppVersion = "0.10.0-win";

    private static readonly UTF8Encoding Utf8NoBom = new(encoderShouldEmitUTF8Identifier: false);

    private static readonly string[] GlobalFlags = { "json", "quiet", "help" };
    private static readonly string[] GlobalOptions = { "vault" };

    private static void ValidateArgs(CliArgs args, string[]? flags = null, string[]? options = null)
    {
        args.ValidateAllowedArgs(
            flags is null ? GlobalFlags : GlobalFlags.Concat(flags),
            options is null ? GlobalOptions : GlobalOptions.Concat(options));
    }

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    private static Task<int> Main(string[] rawArgs)
    {
        Console.OutputEncoding = Utf8NoBom;
        Console.InputEncoding = Utf8NoBom;
        return RunAsync(rawArgs);
    }

    internal static async Task<int> RunAsync(
        string[] rawArgs,
        Action<string>? openUrlHandler = null,
        Func<VaultDatabase, OnnxSearchService, DoctorReportDto>? doctorRunner = null,
        ICredentialStore? credentialStore = null,
        Func<VaultDatabase, PostgresSyncClient>? pgClientFactory = null,
        IBlobStore? blobStoreOverride = null,
        IPdfPageRasterizer? pdfRasterizer = null,
        CancellationToken serveCancellationToken = default,
        Action<int>? onServeStarted = null,
        AutoExportBibStore? autoExportBibStore = null,
        HttpClient? httpClientOverride = null,
        Func<VaultDatabase, OnnxSearchService, CancellationToken, Task<IndexSummary>>? indexRunner = null,
        IngestPublicHostValidator? hostValidator = null)
    {
        var args = CliArgs.Parse(rawArgs);
        bool json = args.HasFlag("json");
        bool quiet = args.HasFlag("quiet") || json;

        if (args.HasFlag("help"))
        {
            PrintHelp();
            return 0;
        }

        if (args.Positionals.Count == 0)
        {
            try
            {
                ValidateArgs(args, flags: new[] { "version" });
            }
            catch (ArgumentException ex)
            {
                WriteError(json, 2, ex.Message);
                return 2;
            }
            if (args.HasFlag("version"))
            {
                WriteVersion(json);
                return 0;
            }
            PrintHelp();
            return 0;
        }

        var cmd = args.Positionals[0].ToLowerInvariant();
        if (cmd is "help")
        {
            try
            {
                ValidateArgs(args);
            }
            catch (ArgumentException ex)
            {
                WriteError(json, 2, ex.Message);
                return 2;
            }
            PrintHelp();
            return 0;
        }
        if (cmd is "version")
        {
            try
            {
                ValidateArgs(args, flags: new[] { "version" });
            }
            catch (ArgumentException ex)
            {
                WriteError(json, 2, ex.Message);
                return 2;
            }
            WriteVersion(json);
            return 0;
        }

        ConfigureStartupProxy(credentialStore);

        using var searchService = new OnnxSearchService();
        using var http = ProxySettings.CreateHttpClient(TimeSpan.FromMinutes(2));
        http.DefaultRequestHeaders.UserAgent.ParseAdd($"Quillore-CLI/{AppVersion}");

        try
        {
            switch (cmd)
            {
                case "init":
                {
                    ValidateArgs(args);
                    if (args.Positionals.Count < 2) throw new CliErrorException(2, "Usage: quillore init <emptyDir>");
                    var target = Path.GetFullPath(VaultConfigStore.ExpandHome(args.Positionals[1]));
                    if (Directory.Exists(target) && Directory.EnumerateFileSystemEntries(target).Any())
                    {
                        throw new CliErrorException(2, $"Directory is not empty: {target}");
                    }
                    using var db = new VaultDatabase(target);
                    Emit(json, quiet, new { vault_root = db.VaultRoot }, db.VaultRoot);
                    return 0;
                }

                case "status":
                {
                    ValidateArgs(args);
                    var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
                    using var db = OpenVault(vaultRoot);
                    var doc = LibraryCliService.Doctor(db, searchService);
                    Emit(json, quiet, doc, $"vault: {vaultRoot}\ndb: {db.DbPath}");
                    return 0;
                }

                case "doctor":
                {
                    ValidateArgs(args);
                    var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
                    using var db = OpenVault(vaultRoot);
                    var report = (doctorRunner ?? LibraryCliService.Doctor)(db, searchService);
                    var text = report.ok
                        ? $"ok: true\nvault: {vaultRoot}"
                        : $"ok: false\nvault: {vaultRoot}\nissues:\n- {string.Join("\n- ", report.issues)}";
                    Emit(json, quiet, report, text);
                    return report.ok ? 0 : 1;
                }

                case "search":
                {
                    ValidateArgs(args, options: new[] { "mode", "top", "col", "tag", "year" });
                    if (args.Positionals.Count < 2) throw new CliErrorException(2, "Usage: quillore search <query>");
                    var query = args.Positionals[1];
                    var mode = args.GetOption("mode") ?? "hybrid";
                    var top = args.GetInt("top") ?? 5;
                    if (top < 1) throw new CliErrorException(2, "--top must be >= 1.");

                    var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
                    using var db = OpenVault(vaultRoot);

                    string? colKey = null;
                    if (args.GetOption("col") is { } colSpec)
                    {
                        colKey = LibraryCliService.ResolveCollectionKey(db, colSpec);
                    }

                    var req = new SearchRequest(
                        Query: query,
                        Mode: mode,
                        Top: top,
                        CollectionKey: colKey,
                        Tag: args.GetOption("tag"),
                        YearSpec: args.GetOption("year"));

                    var response = await searchService.QueryAsync(db, req);
                    if (!quiet && !string.IsNullOrEmpty(response.warning))
                    {
                        Console.Error.WriteLine(response.warning);
                    }

                    var cliResults = new List<object>(response.results.Count);
                    var hitInfos = new List<ItemDetailDto>(response.results.Count);
                    foreach (var hit in response.results)
                    {
                        var info = LibraryCliService.ShowItem(db, hit.itemKey);
                        hitInfos.Add(info);
                        var passages = hit.passages.Select(p => new
                        {
                            page_num = p.page,
                            score = p.score,
                            text = p.text,
                        }).ToList();

                        cliResults.Add(new
                        {
                            item_key = hit.itemKey,
                            cite_key = info.cite_key,
                            title = info.title,
                            year = info.year,
                            score = hit.score,
                            dense_score = hit.denseScore,
                            lexical_score = hit.lexicalScore,
                            folder_path = info.folder_path,
                            page_num = hit.page,
                            text = hit.snippet,
                            deep_link = LibraryCliService.MakeDeepLink(hit.itemKey, hit.page, hit.page.HasValue ? "read" : null),
                            passages,
                        });
                    }

                    var payload = new
                    {
                        query,
                        mode = response.mode,
                        took_ms = response.elapsedMs,
                        warning = response.warning,
                        results = cliResults,
                    };

                    if (json)
                    {
                        WriteJson(payload);
                    }
                    else
                    {
                        if (cliResults.Count == 0) Console.WriteLine("no hits");
                        for (int i = 0; i < response.results.Count; i++)
                        {
                            var hit = response.results[i];
                            var info = hitInfos[i];
                            var cite = !string.IsNullOrEmpty(info.cite_key) ? $" {info.cite_key}" : "";
                            var pg = hit.page?.ToString() ?? "-";
                            Console.WriteLine($"{hit.score:F4}\t{hit.itemKey}{cite}\tp.{pg}\t{info.title}");
                            Console.WriteLine(hit.snippet);
                            Console.WriteLine(info.folder_path);
                        }
                    }
                    return 0;
                }

                case "list":
                {
                    ValidateArgs(args, flags: new[] { "tree", "unfiled" }, options: new[] { "col", "tag", "recent" });
                    var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
                    using var db = OpenVault(vaultRoot);
                    if (args.HasFlag("tree"))
                    {
                        var tree = LibraryCliService.ListTree(db);
                        Emit(json, quiet, tree, JsonSerializer.Serialize(tree, JsonOptions));
                    }
                    else
                    {
                        var list = LibraryCliService.ListItems(
                            db,
                            args.GetOption("col"),
                            args.HasFlag("unfiled"),
                            args.GetOption("tag"),
                            args.GetInt("recent"));
                        Emit(json, quiet, list, JsonSerializer.Serialize(list, JsonOptions));
                    }
                    return 0;
                }

                case "show":
                {
                    ValidateArgs(args);
                    if (args.Positionals.Count < 2) throw new CliErrorException(2, "Usage: quillore show <id>");
                    var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
                    using var db = OpenVault(vaultRoot);
                    var detail = LibraryCliService.ShowItem(db, args.Positionals[1]);
                    Emit(json, quiet, detail, JsonSerializer.Serialize(detail, JsonOptions));
                    return 0;
                }

                case "read":
                {
                    ValidateArgs(args, flags: new[] { "outline", "notes", "annotations" }, options: new[] { "pages", "max-chars" });
                    if (args.Positionals.Count < 2) throw new CliErrorException(2, "Usage: quillore read <id> [--pages 1-3] [--outline] [--notes] [--annotations] [--max-chars N]");
                    var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
                    using var db = OpenVault(vaultRoot);
                    var maxChars = args.GetInt("max-chars") ?? 12000;
                    var result = LibraryCliService.ReadItem(
                        db,
                        args.Positionals[1],
                        args.GetOption("pages"),
                        args.HasFlag("outline"),
                        args.HasFlag("notes"),
                        args.HasFlag("annotations"),
                        maxChars);
                    Emit(json, quiet, result, JsonSerializer.Serialize(result, JsonOptions));
                    return 0;
                }

                case "render":
                    return await HandleRenderAsync(args, json, quiet, pdfRasterizer);

                case "serve":
                    return await HandleServeAsync(args, quiet, credentialStore, serveCancellationToken, onServeStarted);

                case "note":
                    return HandleNote(args, json, quiet);

                case "annotate":
                    return HandleAnnotate(args, json, quiet);

                case "item":
                    return await HandleItemAsync(args, json, quiet, credentialStore, blobStoreOverride);

                case "attach":
                    return await HandleAttachAsync(args, json, quiet, credentialStore, blobStoreOverride);

                case "collection":
                    return HandleCollection(args, json, quiet);

                case "organize":
                {
                    ValidateArgs(args, options: new[] { "add-col", "rm-col", "add-tag", "rm-tag" });
                    if (args.Positionals.Count < 2) throw new CliErrorException(2, "Usage: quillore organize <id> [--add-col C] [--rm-col C] [--add-tag T] [--rm-tag T]");
                    var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
                    using var db = OpenVault(vaultRoot);
                    var res = LibraryCliService.OrganizeItem(
                        db,
                        args.Positionals[1],
                        args.GetOptions("add-col"),
                        args.GetOptions("rm-col"),
                        args.GetOptions("add-tag"),
                        args.GetOptions("rm-tag"));
                    Emit(json, quiet, res, JsonSerializer.Serialize(res, JsonOptions));
                    return 0;
                }

                case "bib":
                {
                    ValidateArgs(args, flags: new[] { "stdout" }, options: new[] { "col", "keys", "output" });
                    var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
                    using var db = OpenVault(vaultRoot);
                    var entries = LibraryCliService.ExportBibTeX(db, args.GetOption("col"), args.GetOption("keys"));
                    var bibtex = string.Concat(entries.Select(e => e.Bibtex));
                    var outPath = args.GetOption("output");
                    bool toStdout = args.HasFlag("stdout");
                    string? savedPath = null;
                    if (!string.IsNullOrWhiteSpace(outPath))
                    {
                        savedPath = Path.GetFullPath(VaultConfigStore.ExpandHome(outPath));
                        var parentDir = Path.GetDirectoryName(savedPath);
                        if (!string.IsNullOrEmpty(parentDir))
                        {
                            Directory.CreateDirectory(parentDir);
                        }
                        File.WriteAllText(savedPath, bibtex, Utf8NoBom);
                    }
                    if (!json && (toStdout || savedPath is null))
                    {
                        Console.Write(bibtex);
                    }

                    if (json)
                    {
                        WriteJson(new
                        {
                            count = entries.Count,
                            path = savedPath,
                            entries = entries.Select(e => new { item_key = e.ItemKey, cite_key = e.CiteKey, bibtex = e.Bibtex }).ToList(),
                        });
                    }
                    else if (savedPath is not null && !quiet)
                    {
                        Console.Error.WriteLine($"wrote {entries.Count} entries to {savedPath}");
                    }
                    return 0;
                }

                case "ingest":
                    return await HandleIngestAsync(
                        args,
                        searchService,
                        json,
                        quiet,
                        credentialStore,
                        pgClientFactory,
                        blobStoreOverride,
                        httpClientOverride,
                        indexRunner,
                        hostValidator);

                case "index":
                {
                    ValidateArgs(args, flags: new[] { "rebuild" });
                    var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
                    using var db = OpenVault(vaultRoot);
                    bool rebuild = args.HasFlag("rebuild");
                    var summary = await searchService.IndexLibraryAsync(
                        db,
                        rebuild,
                        progress =>
                        {
                            if (quiet) return;
                            if (progress.state == "indexing")
                            {
                                var done = progress.indexed + progress.skipped + progress.failed;
                                Console.Error.WriteLine($"indexing {done}/{progress.total}: {progress.currentTitle}");
                            }
                            else
                            {
                                Console.Error.WriteLine($"index {progress.state}: indexed={progress.indexed} skipped={progress.skipped} failed={progress.failed}");
                            }
                        });
                    Emit(json, quiet, summary, $"indexed={summary.indexed} skipped={summary.skipped} failed={summary.failed} chunks={summary.stats.totalChunks}");
                    return 0;
                }

                case "model":
                    return await HandleModelAsync(args, searchService, json, quiet);

                case "sync":
                    return await HandleSyncAsync(args, searchService, json, quiet, credentialStore, pgClientFactory, blobStoreOverride, autoExportBibStore);

                case "auth":
                    return await HandleAuthAsync(args, json, quiet, credentialStore);

                case "open":
                    return HandleOpen(args, json, quiet, openUrlHandler);

                default:
                    throw new CliErrorException(2, $"Unknown command: {cmd}. Run 'quillore --help' for usage.");
            }
        }
        catch (CliErrorException ex)
        {
            WriteError(json, ex.ExitCode, ex.Message);
            return ex.ExitCode;
        }
        catch (RpcException ex)
        {
            var code = ex.Category switch
            {
                "notFound" => 4,
                "vault" => 3,
                "invalid" or "invalidFormat" => 2,
                _ => 1,
            };
            WriteError(json, code, ex.Message);
            return code;
        }
        catch (ArgumentException ex)
        {
            WriteError(json, 2, ex.Message);
            return 2;
        }
        catch (FileNotFoundException ex)
        {
            WriteError(json, 4, ex.Message);
            return 4;
        }
        catch (Exception ex)
        {
            WriteError(json, 1, ex.Message);
            return 1;
        }
    }

    private static int HandleNote(CliArgs args, bool json, bool quiet)
    {
        if (args.Positionals.Count < 3) throw new CliErrorException(2, "Usage: quillore note <id> <get|set|append|create|delete> [noteKey]");
        var id = args.Positionals[1];
        var action = args.Positionals[2].ToLowerInvariant();
        switch (action)
        {
            case "get":
                ValidateArgs(args);
                break;
            case "set":
                ValidateArgs(args, flags: new[] { "stdin" }, options: new[] { "text", "note-key" });
                break;
            case "append":
                ValidateArgs(args, flags: new[] { "stdin" }, options: new[] { "text" });
                break;
            case "create":
                ValidateArgs(args, flags: new[] { "stdin" }, options: new[] { "text" });
                break;
            case "delete":
                ValidateArgs(args, options: new[] { "note-key" });
                break;
            default:
                throw new CliErrorException(2, $"Unknown note action: {action}");
        }

        var posKey = args.Positionals.Count >= 4 ? args.Positionals[3] : null;
        var optKey = args.GetOption("note-key");
        var chosenKey = optKey ?? posKey;

        var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
        using var db = OpenVault(vaultRoot);

        switch (action)
        {
            case "get":
            {
                var doc = LibraryCliService.GetNotes(db, id);
                Emit(json, quiet, doc, JsonSerializer.Serialize(doc, JsonOptions));
                return 0;
            }
            case "set":
            {
                var md = ReadNoteInput(args, required: true);
                var res = !string.IsNullOrWhiteSpace(chosenKey)
                    ? LibraryCliService.SaveNoteForCli(db, id, chosenKey, md)
                    : LibraryCliService.SetFirstNote(db, id, md);
                Emit(json, quiet, res, "updated");
                return 0;
            }
            case "append":
            {
                var text = ReadNoteInput(args, required: true);
                var res = LibraryCliService.AppendNote(db, id, text);
                Emit(json, quiet, res, "appended");
                return 0;
            }
            case "create":
            {
                var md = ReadNoteInput(args, required: true);
                if (string.IsNullOrWhiteSpace(md))
                {
                    throw new CliErrorException(2, "Provide non-empty note markdown via --text or --stdin.");
                }
                var res = LibraryCliService.SaveNoteForCli(db, id, null, md);
                Emit(json, quiet, res, "created");
                return 0;
            }
            case "delete":
            {
                var key = chosenKey ?? throw new CliErrorException(2, "note delete requires a note key.");
                var res = LibraryCliService.DeleteNote(db, id, key);
                Emit(json, quiet, res, $"deleted {key}");
                return 0;
            }
            default:
                throw new CliErrorException(2, $"Unknown note action: {action}");
        }
    }

    private static int HandleAnnotate(CliArgs args, bool json, bool quiet)
    {
        if (args.Positionals.Count < 3) throw new CliErrorException(2, "Usage: quillore annotate <id> <list|add|update|delete> [annKey]");
        var id = args.Positionals[1];
        var action = args.Positionals[2].ToLowerInvariant();
        switch (action)
        {
            case "list":
                ValidateArgs(args);
                break;
            case "add":
                ValidateArgs(args, flags: new[] { "to-note" }, options: new[] { "page", "text", "comment", "color" });
                break;
            case "update":
                ValidateArgs(args, options: new[] { "comment", "color" });
                break;
            case "delete":
                ValidateArgs(args);
                break;
            default:
                throw new CliErrorException(2, $"Unknown annotate action: {action}");
        }

        var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
        using var db = OpenVault(vaultRoot);

        switch (action)
        {
            case "list":
            {
                var res = LibraryCliService.ListAnnotationsForCli(db, id);
                Emit(json, quiet, res, JsonSerializer.Serialize(res, JsonOptions));
                return 0;
            }
            case "add":
            {
                var page = args.GetInt("page") ?? throw new CliErrorException(2, "--page is required.");
                var text = args.GetOption("text") ?? throw new CliErrorException(2, "--text is required.");
                var res = LibraryCliService.AddAnnotation(
                    db, id, page, text, args.GetOption("comment"), args.GetOption("color"), args.HasFlag("to-note"));
                Emit(json, quiet, res, JsonSerializer.Serialize(res, JsonOptions));
                return 0;
            }
            case "update":
            {
                var annKey = args.Positionals.Count >= 4 ? args.Positionals[3] : throw new CliErrorException(2, "annotate update requires <annKey>.");
                var res = LibraryCliService.UpdateAnnotation(db, id, annKey, args.GetOption("comment"), args.GetOption("color"));
                Emit(json, quiet, res, $"updated {annKey}");
                return 0;
            }
            case "delete":
            {
                var annKey = args.Positionals.Count >= 4 ? args.Positionals[3] : throw new CliErrorException(2, "annotate delete requires <annKey>.");
                var res = LibraryCliService.DeleteAnnotation(db, id, annKey);
                Emit(json, quiet, res, $"deleted {annKey}");
                return 0;
            }
            default:
                throw new CliErrorException(2, $"Unknown annotate action: {action}");
        }
    }

    private static async Task<int> HandleItemAsync(
        CliArgs args,
        bool json,
        bool quiet,
        ICredentialStore? credentialStore = null,
        IBlobStore? blobStoreOverride = null)
    {
        if (args.Positionals.Count < 2) throw new CliErrorException(2, "Usage: quillore item <create|update|delete>");
        var action = args.Positionals[1].ToLowerInvariant();
        switch (action)
        {
            case "create":
                ValidateArgs(args, options: new[] { "title", "type", "author", "year", "venue", "doi", "arxiv", "url", "abstract", "cite-key", "col", "tag" });
                break;
            case "update":
                ValidateArgs(args, options: new[] { "title", "type", "author", "year", "date", "venue", "publisher", "pages", "volume", "issue", "place", "doi", "arxiv", "url", "abstract", "cite-key" });
                break;
            case "delete":
                ValidateArgs(args);
                break;
            default:
                throw new CliErrorException(2, $"Unknown item action: {action}");
        }

        var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
        using var db = OpenVault(vaultRoot);

        switch (action)
        {
            case "create":
            {
                var title = args.GetOption("title") ?? throw new CliErrorException(2, "--title is required.");
                var created = LibraryCliService.CreateItemFull(
                    db,
                    title,
                    args.GetOption("type") ?? "journalArticle",
                    args.GetOptions("author"),
                    args.GetInt("year"),
                    args.GetOption("venue"),
                    args.GetOption("doi"),
                    args.GetOption("arxiv"),
                    args.GetOption("url"),
                    args.GetOption("abstract"),
                    args.GetOption("cite-key"),
                    args.GetOptions("col"),
                    args.GetOptions("tag"));
                Emit(json, quiet, created, JsonSerializer.Serialize(created, JsonOptions));
                return 0;
            }
            case "update":
            {
                if (args.Positionals.Count < 3)
                {
                    throw new CliErrorException(2, "Usage: quillore item update <id> [--title ...] [--type ...] [--author ...] [--year N] [--date ...] [--venue ...] [--publisher ...] [--pages ...] [--volume ...] [--issue ...] [--place ...] [--doi ...] [--arxiv ...] [--url ...] [--abstract ...] [--cite-key ...]");
                }
                var rawYear = args.GetOption("year");
                bool clearYear = rawYear is not null && string.IsNullOrWhiteSpace(rawYear);
                int? year = clearYear ? null : args.GetInt("year");
                var authors = args.GetOptions("author");
                var updated = LibraryCliService.UpdateItem(
                    db,
                    args.Positionals[2],
                    title: args.GetOption("title"),
                    venue: args.GetOption("venue"),
                    year: year,
                    doi: args.GetOption("doi"),
                    arxiv: args.GetOption("arxiv"),
                    url: args.GetOption("url"),
                    abs: args.GetOption("abstract"),
                    citeKey: args.GetOption("cite-key"),
                    itemType: args.GetOption("type"),
                    authors: authors.Count > 0 ? authors : null,
                    dateRaw: args.GetOption("date"),
                    publisher: args.GetOption("publisher"),
                    pages: args.GetOption("pages"),
                    volume: args.GetOption("volume"),
                    issue: args.GetOption("issue"),
                    place: args.GetOption("place"),
                    clearYear: clearYear);
                Emit(json, quiet, updated, JsonSerializer.Serialize(updated, JsonOptions));
                return 0;
            }
            case "delete":
            {
                if (args.Positionals.Count < 3) throw new CliErrorException(2, "Usage: quillore item delete <id>");
                var itemKey = LibraryCliService.ResolveItemKey(db, args.Positionals[2]);
                db.PurgeItems(new[] { itemKey });
                await DrainPendingBlobDeletesAsync(db, credentialStore, blobStoreOverride);
                Emit(json, quiet, new { deleted = itemKey }, $"deleted {itemKey}");
                return 0;
            }
            default:
                throw new CliErrorException(2, $"Unknown item action: {action}");
        }
    }

    private static async Task<int> HandleAttachAsync(
        CliArgs args,
        bool json,
        bool quiet,
        ICredentialStore? credentialStore = null,
        IBlobStore? blobStoreOverride = null)
    {
        if (args.Positionals.Count < 2) throw new CliErrorException(2, "Usage: quillore attach <add|add-link|rename|set-primary|delete> ...");
        var action = args.Positionals[1].ToLowerInvariant();
        switch (action)
        {
            case "add":
            case "add-link":
            case "rename":
                ValidateArgs(args, options: new[] { "title" });
                break;
            case "set-primary":
            case "delete":
                ValidateArgs(args);
                break;
            default:
                throw new CliErrorException(2, $"Unknown attach action: {action}");
        }

        var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
        using var db = OpenVault(vaultRoot);

        switch (action)
        {
            case "add":
            {
                if (args.Positionals.Count < 4) throw new CliErrorException(2, "Usage: quillore attach add <id> <filePath> [--title <title>]");
                var itemKey = LibraryCliService.ResolveItemKey(db, args.Positionals[2]);
                var filePath = Path.GetFullPath(VaultConfigStore.ExpandHome(args.Positionals[3]));
                if (!File.Exists(filePath)) throw new CliErrorException(4, $"File not found: {filePath}");
                var attKey = db.ImportLocalFile(itemKey, filePath, contentType: null, title: args.GetOption("title"));
                Emit(json, quiet, new { item_key = itemKey, attachment_key = attKey, path = filePath }, attKey);
                return 0;
            }
            case "add-link":
            {
                if (args.Positionals.Count < 4) throw new CliErrorException(2, "Usage: quillore attach add-link <id> <url> [--title <title>]");
                var itemKey = LibraryCliService.ResolveItemKey(db, args.Positionals[2]);
                var url = args.Positionals[3];
                var attKey = db.AddLinkAttachment(itemKey, url, args.GetOption("title"));
                Emit(json, quiet, new { attachment_key = attKey, item_key = itemKey }, attKey);
                return 0;
            }
            case "rename":
            {
                if (args.Positionals.Count < 3) throw new CliErrorException(2, "Usage: quillore attach rename <attachmentKey> --title <title>");
                var attKey = args.Positionals[2];
                var title = args.GetOption("title") ?? throw new CliErrorException(2, "--title is required.");
                db.RenameAttachment(attKey, title);
                Emit(json, quiet, new { attachment_key = attKey, title = title.Trim() }, $"renamed {attKey}");
                return 0;
            }
            case "set-primary":
            {
                if (args.Positionals.Count < 4) throw new CliErrorException(2, "Usage: quillore attach set-primary <id> <attachmentKey>");
                var itemKey = LibraryCliService.ResolveItemKey(db, args.Positionals[2]);
                var attKey = args.Positionals[3];
                db.SetPrimaryAttachment(itemKey, attKey);
                Emit(json, quiet, new { item_key = itemKey, primary_attachment_key = attKey }, $"primary {attKey}");
                return 0;
            }
            case "delete":
            {
                if (args.Positionals.Count < 3) throw new CliErrorException(2, "Usage: quillore attach delete <attachmentKey>");
                var attKey = args.Positionals[2];
                db.DeleteAttachment(attKey);
                await DrainPendingBlobDeletesAsync(db, credentialStore, blobStoreOverride);
                Emit(json, quiet, new { deleted = attKey }, $"deleted {attKey}");
                return 0;
            }
            default:
                throw new CliErrorException(2, $"Unknown attach action: {action}");
        }
    }

    private static async Task DrainPendingBlobDeletesAsync(
        VaultDatabase db,
        ICredentialStore? credentialStore,
        IBlobStore? blobStoreOverride)
    {
        if (blobStoreOverride is not null)
        {
            try
            {
                await AttachmentFileSync.ProcessPendingDeletesAsync(
                    db,
                    blobStoreOverride,
                    dryRun: false,
                    report: null,
                    ct: CancellationToken.None);
            }
            catch
            {
                // Leave queued in pending_blob_deletes for retry on next sync.
            }
            return;
        }

        var creds = credentialStore ?? new DpapiCredentialStore();
        using var google = new GoogleDriveClient(creds);
        using var blobs = new S3BlobClient();
        await VaultSyncService.TryDrainPendingBlobDeletesAsync(db, creds, google, blobs, CancellationToken.None);
    }

    private static int HandleCollection(CliArgs args, bool json, bool quiet)
    {
        if (args.Positionals.Count < 2) throw new CliErrorException(2, "Usage: quillore collection <create|rename|delete> ...");
        var action = args.Positionals[1].ToLowerInvariant();
        switch (action)
        {
            case "create":
                ValidateArgs(args, options: new[] { "parent" });
                break;
            case "rename":
            case "delete":
                ValidateArgs(args);
                break;
            default:
                throw new CliErrorException(2, $"Unknown collection action: {action}");
        }

        var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
        using var db = OpenVault(vaultRoot);

        switch (action)
        {
            case "create":
            {
                if (args.Positionals.Count < 3) throw new CliErrorException(2, "Usage: quillore collection create <name> [--parent <col>]");
                var name = args.Positionals[2];
                string? parentKey = args.GetOption("parent") is { } p ? LibraryCliService.ResolveCollectionKey(db, p) : null;
                var (cKey, cName, cParent) = db.CreateCollectionTuple(name, parentKey);
                Emit(json, quiet, new { key = cKey, name = cName, parent_key = cParent }, $"{cKey}\t{cName}");
                return 0;
            }
            case "rename":
            {
                if (args.Positionals.Count < 4) throw new CliErrorException(2, "Usage: quillore collection rename <col> <newName>");
                var key = LibraryCliService.ResolveCollectionKey(db, args.Positionals[2]);
                var newName = args.Positionals[3];
                db.RenameCollection(key, newName);
                Emit(json, quiet, new { key, name = newName }, $"renamed {key} -> {newName}");
                return 0;
            }
            case "delete":
            {
                if (args.Positionals.Count < 3) throw new CliErrorException(2, "Usage: quillore collection delete <col>");
                var key = LibraryCliService.ResolveCollectionKey(db, args.Positionals[2]);
                db.DeleteEntity("collections", "collection", key);
                Emit(json, quiet, new { deleted = key }, $"deleted {key}");
                return 0;
            }
            default:
                throw new CliErrorException(2, $"Unknown collection action: {action}");
        }
    }

    private static async Task<int> HandleModelAsync(CliArgs args, OnnxSearchService searchService, bool json, bool quiet)
    {
        var action = args.Positionals.Count >= 2 ? args.Positionals[1].ToLowerInvariant() : "status";
        switch (action)
        {
            case "status":
            {
                ValidateArgs(args);
                var status = searchService.GetModelStatus();
                Emit(json, quiet, status, FormatModelStatus(status));
                return 0;
            }
            case "install":
            {
                ValidateArgs(args, flags: new[] { "skip-verify" }, options: new[] { "url" });
                var status = await searchService.InstallModelAsync(
                    args.GetOption("url"),
                    args.HasFlag("skip-verify"),
                    (phase, done, total) =>
                    {
                        if (quiet) return;
                        if (phase == "downloading" && total > 0)
                        {
                            var pct = (int)Math.Round((double)done / total * 100);
                            Console.Error.WriteLine($"downloading {pct}% ({done / 1_048_576.0:F1}/{total / 1_048_576.0:F1} MiB)");
                        }
                        else
                        {
                            Console.Error.WriteLine(phase);
                        }
                    });
                Emit(json, quiet, status, FormatModelStatus(status));
                return 0;
            }
            case "uninstall":
            {
                ValidateArgs(args);
                var status = await searchService.UninstallModelAsync();
                Emit(json, quiet, status, FormatModelStatus(status));
                return 0;
            }
            default:
                throw new CliErrorException(2, $"Unknown model action: {action}");
        }
    }

    private static void ConfigureStartupProxy(ICredentialStore? credentialStore = null)
    {
        try
        {
            var creds = credentialStore ?? new DpapiCredentialStore();
            var savedProxy = creds.Get(ProxySettings.Service, ProxySettings.Account);
            if (!string.IsNullOrWhiteSpace(savedProxy))
            {
                ProxySettings.Configure(savedProxy);
            }
            else
            {
                ProxySettings.Configure("");
            }
        }
        catch
        {
            ProxySettings.Configure("");
        }
    }

    private static async Task<int> HandleSyncAsync(
        CliArgs args,
        OnnxSearchService searchService,
        bool json,
        bool quiet,
        ICredentialStore? credentialStore = null,
        Func<VaultDatabase, PostgresSyncClient>? pgClientFactory = null,
        IBlobStore? blobStoreOverride = null,
        AutoExportBibStore? autoExportBibStore = null)
    {
        bool explicitSubcommand = args.Positionals.Count >= 2;
        var subcommand = explicitSubcommand ? args.Positionals[1].ToLowerInvariant() : "run";

        switch (subcommand)
        {
            case "run":
            {
                int maxPositionals = explicitSubcommand ? 2 : 1;
                if (args.Positionals.Count > maxPositionals)
                {
                    throw new CliErrorException(2, $"Unexpected argument for sync: {args.Positionals[maxPositionals]}");
                }
                args.ValidateAllowedArgs(
                    allowedFlags: new[] { "json", "quiet", "meta-only", "files", "reindex", "dry-run" },
                    allowedOptions: new[] { "vault", "endpoint" });

                bool metaOnly = args.HasFlag("meta-only");
                bool filesOnly = args.HasFlag("files");
                if (metaOnly && filesOnly)
                {
                    throw new CliErrorException(2, "Cannot combine --meta-only and --files.");
                }

                var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
                using var db = OpenVault(vaultRoot);
                var creds = credentialStore ?? new DpapiCredentialStore();
                using var google = new GoogleDriveClient(creds);
                using var blobs = new S3BlobClient();
                using var pg = pgClientFactory is not null ? pgClientFactory(db) : new PostgresSyncClient(db);

                var options = new VaultSyncOptions(
                    MetaOnly: metaOnly,
                    FilesOnly: filesOnly,
                    Reindex: args.HasFlag("reindex"),
                    DryRun: args.HasFlag("dry-run"),
                    ExplicitEndpoint: args.GetOption("endpoint"),
                    RunIndexing: true);

                Action<VaultSyncProgress>? onProgress = quiet
                    ? null
                    : p => Console.Error.WriteLine($"{p.Phase} {p.Completed}/{p.Total} {p.Message}");

                var result = await VaultSyncService.RunAsync(
                    db,
                    pg,
                    creds,
                    google,
                    blobs,
                    options,
                    searchService: searchService,
                    blobStoreOverride: blobStoreOverride,
                    onProgress: onProgress,
                    ct: CancellationToken.None,
                    autoExportBibStore: autoExportBibStore);

                if (result.DryRun)
                {
                    Emit(json, quiet, result, $"dry-run endpoint={result.Endpoint ?? "(none)"} blob_backend={result.BlobBackend ?? "none"}");
                }
                else
                {
                    Emit(json, quiet, result, JsonSerializer.Serialize(result, JsonOptions));
                }
                return 0;
            }

            case "local":
            {
                if (args.Positionals.Count != 3)
                {
                    throw new CliErrorException(2, "Usage: quillore sync local <directory>");
                }
                args.ValidateAllowedArgs(
                    allowedFlags: new[] { "json", "quiet" },
                    allowedOptions: new[] { "vault" });

                var targetPath = Path.GetFullPath(VaultConfigStore.ExpandHome(args.Positionals[2]));
                if (File.Exists(targetPath))
                {
                    throw new CliErrorException(2, $"Path is not a directory: {targetPath}");
                }
                if (!Directory.Exists(targetPath))
                {
                    throw new CliErrorException(4, $"Path does not exist: {targetPath}");
                }

                var objectCount = Directory.EnumerateFiles(targetPath, "*", SearchOption.AllDirectories)
                    .Count(f => !Path.GetFileName(f).EndsWith(".partial", StringComparison.OrdinalIgnoreCase));

                var payload = new { backend = "local", objects = objectCount, path = targetPath };
                Emit(json, quiet, payload, $"backend: local\nobjects: {objectCount}\npath: {targetPath}");
                return 0;
            }

            case "pg-config":
            {
                if (args.Positionals.Count != 2)
                {
                    throw new CliErrorException(2, "Usage: quillore sync pg-config [--url <url>] [--token <jwt> | --token-file <path>] [--clear] [--clear-token]");
                }
                args.ValidateAllowedArgs(
                    allowedFlags: new[] { "json", "quiet", "clear", "clear-token" },
                    allowedOptions: new[] { "vault", "url", "token", "token-file" });

                var explicitVault = args.GetOption("vault");
                VaultDatabase? db = null;
                try
                {
                    if (!string.IsNullOrWhiteSpace(explicitVault))
                    {
                        db = OpenVault(VaultConfigStore.ResolveVaultRoot(explicitVault));
                    }
                    else
                    {
                        var defaultRoot = VaultConfigStore.ResolveVaultRoot(null);
                        var defaultDbPath = Path.Combine(defaultRoot, ".quillore", "library.sqlite");
                        if (File.Exists(defaultDbPath))
                        {
                            db = new VaultDatabase(defaultRoot);
                        }
                    }

                    var creds = credentialStore ?? new DpapiCredentialStore();
                    bool clear = args.HasFlag("clear");
                    bool clearToken = args.HasFlag("clear-token");
                    var urlOpt = args.GetOption("url");
                    var tokenOpt = args.GetOption("token");
                    var tokenFileOpt = args.GetOption("token-file");

                    if (clear)
                    {
                        var prev = PostgresSyncSettings.GetEndpoint(creds);
                        PostgresSyncSettings.SetEndpoint(creds, null);
                        PostgresSyncSettings.DeleteStaticToken(creds, prev);
                    }
                    else
                    {
                        var activeEndpoint = PostgresSyncSettings.ResolveEndpoint(creds, db);
                        if (urlOpt is not null)
                        {
                            activeEndpoint = PostgresSyncSettings.SetEndpoint(creds, urlOpt);
                        }

                        if (clearToken)
                        {
                            PostgresSyncSettings.DeleteStaticToken(creds, activeEndpoint);
                        }

                        if (!string.IsNullOrEmpty(tokenOpt) && !string.IsNullOrEmpty(tokenFileOpt))
                        {
                            throw new CliErrorException(2, "Pass only one of --token or --token-file.");
                        }

                        if (tokenFileOpt is not null)
                        {
                            if (string.IsNullOrWhiteSpace(activeEndpoint))
                            {
                                throw new CliErrorException(3, "PostgreSQL sync endpoint is not configured. Pass --url <url> first.");
                            }
                            var tokenPath = Path.GetFullPath(VaultConfigStore.ExpandHome(tokenFileOpt));
                            if (!File.Exists(tokenPath))
                            {
                                throw new CliErrorException(4, $"Token file not found: {tokenPath}");
                            }
                            var raw = File.ReadAllText(tokenPath).Trim();
                            if (string.IsNullOrEmpty(raw))
                            {
                                throw new CliErrorException(2, "Static sync JWT token cannot be empty.");
                            }
                            PostgresSyncSettings.SetStaticToken(creds, activeEndpoint, raw);
                        }
                        else if (tokenOpt is not null)
                        {
                            if (string.IsNullOrWhiteSpace(activeEndpoint))
                            {
                                throw new CliErrorException(3, "PostgreSQL sync endpoint is not configured. Pass --url <url> first.");
                            }
                            var raw = tokenOpt.Trim();
                            if (string.IsNullOrEmpty(raw))
                            {
                                throw new CliErrorException(2, "Static sync JWT token cannot be empty.");
                            }
                            PostgresSyncSettings.SetStaticToken(creds, activeEndpoint, raw);
                        }
                    }

                    var savedEndpoint = PostgresSyncSettings.GetEndpoint(creds);
                    var tokenConfigured = !string.IsNullOrEmpty(PostgresSyncSettings.GetStaticToken(creds, savedEndpoint));
                    var payload = new
                    {
                        endpoint = savedEndpoint,
                        tokenConfigured,
                    };
                    Emit(json, quiet, payload, $"endpoint: {savedEndpoint ?? "(none)"}\ntoken_configured: {tokenConfigured.ToString().ToLowerInvariant()}");
                    return 0;
                }
                finally
                {
                    db?.Dispose();
                }
            }

            case "pg-status":
            {
                if (args.Positionals.Count != 2)
                {
                    throw new CliErrorException(2, "Usage: quillore sync pg-status [--endpoint <url>]");
                }
                args.ValidateAllowedArgs(
                    allowedFlags: new[] { "json", "quiet" },
                    allowedOptions: new[] { "vault", "endpoint" });

                var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
                using var db = OpenVault(vaultRoot);
                var creds = credentialStore ?? new DpapiCredentialStore();
                using var google = new GoogleDriveClient(creds);
                using var pg = pgClientFactory is not null ? pgClientFactory(db) : new PostgresSyncClient(db);

                var url = VaultSyncService.ResolveEndpoint(creds, db, args.GetOption("endpoint"));
                if (string.IsNullOrWhiteSpace(url))
                {
                    throw new CliErrorException(3, "PostgreSQL sync endpoint is not configured. Configure it via 'quillore sync pg-config --url <url>' or pass --endpoint <url>.");
                }

                var (provider, authMode) = VaultSyncService.ResolveSyncTokenProvider(creds, google, url);
                var status = await pg.StatusAsync(url, provider, authMode == "google", CancellationToken.None);
                var localSeq = pg.ReadLastSeq();

                string? userId = status.TryGetProperty("userId", out var uidEl) && uidEl.ValueKind == JsonValueKind.String
                    ? uidEl.GetString()
                    : null;
                int schemaVersion = status.TryGetProperty("schemaVersion", out var svEl) && svEl.ValueKind == JsonValueKind.Number
                    ? svEl.GetInt32()
                    : 0;
                long serverLatestSeq = status.TryGetProperty("latestSeq", out var lsEl) && lsEl.ValueKind == JsonValueKind.Number
                    ? lsEl.GetInt64()
                    : 0;
                long serverTimeMs = status.TryGetProperty("serverTimeMs", out var stEl) && stEl.ValueKind == JsonValueKind.Number
                    ? stEl.GetInt64()
                    : 0;

                var payload = new
                {
                    endpoint = url,
                    authMode,
                    userId,
                    schemaVersion,
                    serverLatestSeq,
                    localSeq,
                    serverTimeMs,
                };
                var lines = new List<string>
                {
                    $"endpoint: {url}",
                    $"auth_mode: {authMode}",
                };
                if (!string.IsNullOrEmpty(userId)) lines.Add($"user_id: {userId}");
                lines.Add($"schema_version: {schemaVersion}");
                lines.Add($"server_latest_seq: {serverLatestSeq}");
                lines.Add($"local_seq: {localSeq}");
                Emit(json, quiet, payload, string.Join("\n", lines));
                return 0;
            }

            case "pg-migrate":
            {
                if (args.Positionals.Count != 2)
                {
                    throw new CliErrorException(2, "Usage: quillore sync pg-migrate [--dry-run] [--endpoint <url>]");
                }
                args.ValidateAllowedArgs(
                    allowedFlags: new[] { "json", "quiet", "dry-run" },
                    allowedOptions: new[] { "vault", "endpoint" });

                var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
                using var db = OpenVault(vaultRoot);
                var creds = credentialStore ?? new DpapiCredentialStore();
                using var google = new GoogleDriveClient(creds);
                using var pg = pgClientFactory is not null ? pgClientFactory(db) : new PostgresSyncClient(db);

                var url = VaultSyncService.ResolveEndpoint(creds, db, args.GetOption("endpoint"));
                if (string.IsNullOrWhiteSpace(url))
                {
                    throw new CliErrorException(3, "PostgreSQL sync endpoint is not configured. Configure it via 'quillore sync pg-config --url <url>' or pass --endpoint <url>.");
                }

                var dryRun = args.HasFlag("dry-run");
                var (provider, authMode) = VaultSyncService.ResolveSyncTokenProvider(creds, google, url);
                var pushed = await pg.PushAsync(url, provider, authMode == "google", CancellationToken.None, forceAll: true, dryRun: dryRun);

                var payload = new
                {
                    ok = true,
                    dry_run = dryRun,
                    endpoint = url,
                    auth_mode = authMode,
                    pushed,
                };
                Emit(json, quiet, payload, dryRun ? $"dry-run pg-migrate endpoint={url} mutations={pushed}" : $"pushed={pushed}");
                return 0;
            }

            default:
                throw new CliErrorException(2, $"Unknown sync subcommand: {subcommand}. Expected one of: run, local, pg-config, pg-status, pg-migrate.");
        }
    }

    private static async Task<int> HandleAuthAsync(CliArgs args, bool json, bool quiet, ICredentialStore? credentialStore = null)
    {
        ValidateArgs(args);
        var provider = args.Positionals.Count >= 2 ? args.Positionals[1].ToLowerInvariant() : "gdrive";
        if (provider != "gdrive") throw new CliErrorException(2, $"Unsupported auth provider: {provider}");
        var action = args.Positionals.Count >= 3 ? args.Positionals[2].ToLowerInvariant() : "status";

        var creds = credentialStore ?? new DpapiCredentialStore();
        var google = new GoogleDriveClient(creds);
        switch (action)
        {
            case "status":
            {
                if (google.HasRefreshToken && string.IsNullOrEmpty(creds.Get(GoogleDriveClient.Service, "accountEmail")))
                {
                    await google.RefreshUserProfileAsync();
                }
                var st = google.GetStatus();
                Emit(json, quiet, st, JsonSerializer.Serialize(st, JsonOptions));
                return 0;
            }
            case "login":
            {
                var st = await google.LoginAsync();
                Emit(json, quiet, st, JsonSerializer.Serialize(st, JsonOptions));
                return 0;
            }
            case "logout":
            {
                google.Logout();
                var st = google.GetStatus();
                Emit(json, quiet, st, JsonSerializer.Serialize(st, JsonOptions));
                return 0;
            }
            default:
                throw new CliErrorException(2, $"Unknown auth action: {action}");
        }
    }

    private static async Task<int> HandleRenderAsync(
        CliArgs args,
        bool json,
        bool quiet,
        IPdfPageRasterizer? pdfRasterizer = null)
    {
        ValidateArgs(args, options: new[] { "pages", "dpi", "out" });
        if (args.Positionals.Count < 2)
        {
            throw new CliErrorException(2, "Usage: quillore render <id|pdfPath> --pages <spec> [--dpi 72-300] [--out <dir>] [--json] [--vault <path>] [--quiet]");
        }

        int dpi = args.GetInt("dpi") ?? PdfPageRenderer.DefaultDpi;
        if (dpi < PdfPageRenderer.MinDpi || dpi > PdfPageRenderer.MaxDpi)
        {
            throw new CliErrorException(2, $"--dpi must be between {PdfPageRenderer.MinDpi} and {PdfPageRenderer.MaxDpi}");
        }

        var pages = PdfPageRenderer.ParsePageSelection(args.GetOption("pages"));
        var (pdfPath, itemKey) = PdfPageRenderer.ResolveTargetPdf(
            args.Positionals[1],
            args.GetOption("vault"),
            OpenVault);
        var outputDir = PdfPageRenderer.ResolveOutputDirectory(args.GetOption("out"), pdfPath, itemKey);

        var rasterizer = pdfRasterizer ?? WindowsPdfPageRasterizer.Instance;
        var result = await rasterizer.RenderAsync(pdfPath, pages, dpi, outputDir);

        if (json)
        {
            WriteJson(result);
        }
        else if (!quiet)
        {
            foreach (var rendered in result.pages)
            {
                Console.WriteLine($"p.{rendered.page}\t{rendered.width}x{rendered.height}\t{rendered.image_path}");
            }
        }

        return 0;
    }

    private static async Task<int> HandleServeAsync(
        CliArgs args,
        bool quiet,
        ICredentialStore? credentialStore = null,
        CancellationToken externalCancellation = default,
        Action<int>? onServeStarted = null)
    {
        ValidateArgs(args, options: new[] { "host", "port", "token", "idle-timeout" });
        var host = args.GetOption("host") ?? RemoteSearchServer.DefaultHost;
        int port = args.GetInt("port") ?? RemoteSearchServer.DefaultPort;
        if (port < 0 || port > 65535)
        {
            throw new CliErrorException(2, $"--port must be between 0 and 65535 (got {port})");
        }

        int idleTimeout = args.GetInt("idle-timeout") ?? RemoteSearchServer.DefaultIdleTimeoutSeconds;
        if (idleTimeout < 1)
        {
            throw new CliErrorException(2, "--idle-timeout must be >= 1");
        }

        var token = ResolveServeBearerToken(args.GetOption("token"), credentialStore);
        if (string.IsNullOrEmpty(token))
        {
            throw new CliErrorException(
                2,
                $"Bearer token is required (pass --token, set QUILLORE_REMOTE_TOKEN, or store {RemoteSearchServer.CredentialAccount} in credentials)");
        }

        var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
        using (OpenVault(vaultRoot)) { }

        var config = new RemoteSearchServerConfiguration(
            VaultRoot: vaultRoot,
            BearerToken: token,
            Host: host,
            Port: port,
            IdleTimeoutSeconds: idleTimeout,
            Version: AppVersion);

        await using var server = new RemoteSearchServer(config);
        int boundPort = server.Start();
        onServeStarted?.Invoke(boundPort);

        if (!quiet)
        {
            Console.Error.WriteLine($"quillore serve listening on http://{host}:{boundPort} (idle-timeout: {idleTimeout}s)");
        }

        await WaitForTerminationAsync(externalCancellation);

        if (!quiet)
        {
            Console.Error.WriteLine("shutting down quillore serve");
        }

        await server.StopAsync();
        return 0;
    }

    private static string? ResolveServeBearerToken(string? explicitToken, ICredentialStore? credentialStore)
    {
        var explicitClean = explicitToken?.Trim();
        if (!string.IsNullOrEmpty(explicitClean)) return explicitClean;

        var envClean = Environment.GetEnvironmentVariable("QUILLORE_REMOTE_TOKEN")?.Trim();
        if (!string.IsNullOrEmpty(envClean)) return envClean;

        try
        {
            var creds = credentialStore ?? new DpapiCredentialStore();
            var stored = creds.Get(RemoteSearchServer.CredentialService, RemoteSearchServer.CredentialAccount)?.Trim();
            if (!string.IsNullOrEmpty(stored)) return stored;
        }
        catch
        {
            // Fall through to missing token error.
        }

        return null;
    }

    private static async Task WaitForTerminationAsync(CancellationToken externalCancellation)
    {
        var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        void OnCancelKeyPress(object? sender, ConsoleCancelEventArgs e)
        {
            e.Cancel = true;
            tcs.TrySetResult();
        }

        void OnProcessExit(object? sender, EventArgs e)
        {
            tcs.TrySetResult();
        }

        Console.CancelKeyPress += OnCancelKeyPress;
        AppDomain.CurrentDomain.ProcessExit += OnProcessExit;
        using var reg = externalCancellation.Register(() => tcs.TrySetResult());
        try
        {
            if (externalCancellation.IsCancellationRequested)
            {
                tcs.TrySetResult();
            }
            await tcs.Task;
        }
        finally
        {
            Console.CancelKeyPress -= OnCancelKeyPress;
            AppDomain.CurrentDomain.ProcessExit -= OnProcessExit;
        }
    }

    private static int HandleOpen(CliArgs args, bool json, bool quiet, Action<string>? openUrlHandler = null)
    {
        ValidateArgs(args, flags: new[] { "new-window", "url" }, options: new[] { "page", "tab", "note", "annotation" });
        if (args.Positionals.Count < 2)
        {
            throw new CliErrorException(2, "Usage: quillore open <id> [--page N] [--tab read|overview|notes|cite] [--note KEY] [--annotation KEY] [--new-window] [--url]");
        }

        int? page = args.GetInt("page");
        if (page.HasValue && page.Value < 1)
        {
            throw new CliErrorException(2, "--page must be >= 1");
        }

        string? explicitTab = null;
        if (args.GetOption("tab") is { } rawTab)
        {
            explicitTab = QuilloreDeepLink.NormalizeTab(rawTab);
            if (explicitTab is null)
            {
                throw new CliErrorException(2, $"Invalid --tab '{rawTab}'. Expected: read, overview, notes, or cite.");
            }
        }

        var note = args.GetOption("note");
        var annotation = args.GetOption("annotation");
        bool newWindow = args.HasFlag("new-window");

        string? effectiveTab = explicitTab;
        if (effectiveTab is null)
        {
            if (!string.IsNullOrWhiteSpace(note))
            {
                effectiveTab = "notes";
            }
            else if (page.HasValue || !string.IsNullOrWhiteSpace(annotation))
            {
                effectiveTab = "read";
            }
        }

        var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
        using var db = OpenVault(vaultRoot);
        var item = LibraryCliService.ShowItem(db, args.Positionals[1]);
        var linkString = LibraryCliService.MakeDeepLink(
            item.item_key,
            page,
            effectiveTab,
            note,
            annotation,
            newWindow);

        bool urlOnly = args.HasFlag("url");
        bool shouldLaunch = !urlOnly && !json;
        if (shouldLaunch)
        {
            try
            {
                if (openUrlHandler is not null)
                {
                    openUrlHandler(linkString);
                }
                else
                {
                    Process.Start(new ProcessStartInfo(linkString) { UseShellExecute = true });
                }
            }
            catch (CliErrorException)
            {
                throw;
            }
            catch (Exception ex)
            {
                throw new CliErrorException(1, $"Failed to open {linkString}: {ex.Message}", ex);
            }
        }

        if (json)
        {
            WriteJson(new
            {
                cite_key = item.cite_key,
                deep_link = linkString,
                item_key = item.item_key,
                launched = shouldLaunch,
                new_window = newWindow,
                page,
                tab = effectiveTab,
                title = item.title,
            });
        }
        else if (!quiet || urlOnly)
        {
            Console.WriteLine(linkString);
        }

        return 0;
    }

    private static async Task<int> HandleIngestAsync(
        CliArgs args,
        OnnxSearchService searchService,
        bool json,
        bool quiet,
        ICredentialStore? credentialStore,
        Func<VaultDatabase, PostgresSyncClient>? pgClientFactory,
        IBlobStore? blobStoreOverride,
        HttpClient? httpClientOverride,
        Func<VaultDatabase, OnnxSearchService, CancellationToken, Task<IndexSummary>>? indexRunner,
        IngestPublicHostValidator? hostValidator)
    {
        if (args.Positionals.Count < 2)
        {
            throw new CliErrorException(2, "Usage: quillore ingest <doi|arxiv|url|pdf>");
        }
        if (args.Positionals.Count > 2)
        {
            throw new CliErrorException(2, $"Unexpected argument for ingest: {args.Positionals[2]}");
        }

        args.ValidateAllowedArgs(
            allowedFlags: new[] { "json", "quiet", "dry-run", "offline", "no-sync", "no-index" },
            allowedOptions: new[] { "vault", "col", "tag" });

        bool offline = args.HasFlag("offline");
        bool dryRun = args.HasFlag("dry-run");
        bool noSync = args.HasFlag("no-sync");
        bool noIndex = args.HasFlag("no-index");

        var vaultRoot = VaultConfigStore.ResolveVaultRoot(args.GetOption("vault"));
        using var db = OpenVault(vaultRoot);

        HttpClient? ownedHttp = null;
        try
        {
            HttpClient ingestHttp;
            if (httpClientOverride is not null)
            {
                ingestHttp = httpClientOverride;
            }
            else
            {
                ownedHttp = ProxySettings.CreateHttpClient(TimeSpan.FromMinutes(2), allowAutoRedirect: false);
                ownedHttp.DefaultRequestHeaders.UserAgent.ParseAdd($"Quillore-CLI/{AppVersion}");
                ingestHttp = ownedHttp;
            }

            var res = await LibraryCliService.IngestAsync(
                db,
                args.Positionals[1],
                args.GetOptions("col"),
                args.GetOptions("tag"),
                offline,
                dryRun,
                ingestHttp,
                hostValidator,
                ct: CancellationToken.None);

            if (dryRun || res is not IngestResultDto ingestResult)
            {
                Emit(json, quiet, res, JsonSerializer.Serialize(res, JsonOptions));
                return 0;
            }

            int indexedChunks = 0;
            if (!noIndex && !string.IsNullOrWhiteSpace(ingestResult.attachment_key))
            {
                int beforeChunks = searchService.GetIndexStatus(db).totalChunks;
                try
                {
                    var summary = indexRunner is not null
                        ? await indexRunner(db, searchService, CancellationToken.None)
                        : await searchService.IndexLibraryAsync(db, rebuild: false, onProgress: null, CancellationToken.None);
                    indexedChunks = Math.Max(0, summary.stats.totalChunks - beforeChunks);
                    if (summary.failed > 0)
                    {
                        ingestResult.warnings.Add($"Indexing completed with {summary.failed} failed attachment(s).");
                    }
                }
                catch (Exception ex)
                {
                    indexedChunks = 0;
                    ingestResult.warnings.Add($"Skipped indexing: {ex.Message}");
                }
            }
            ingestResult.indexed_chunks = indexedChunks;

            if (!noSync && !offline)
            {
                var creds = credentialStore ?? new DpapiCredentialStore();
                using var google = new GoogleDriveClient(creds);
                using var blobs = new S3BlobClient();

                var endpoint = VaultSyncService.ResolveEndpoint(creds, db, explicitEndpoint: null);
                bool hasAuth = !string.IsNullOrWhiteSpace(endpoint)
                    && (google.HasRefreshToken
                        || !string.IsNullOrWhiteSpace(PostgresSyncSettings.GetStaticToken(creds, endpoint)));

                if (string.IsNullOrWhiteSpace(endpoint) || !hasAuth)
                {
                    const string outboxMessage = "Queued in outbox; configure cloud sync and run 'quillore sync'.";
                    ingestResult.sync = new IngestSyncResultDto
                    {
                        Ran = false,
                        Message = outboxMessage,
                    };
                    ingestResult.warnings.Add($"Skipped sync: {outboxMessage}");
                }
                else
                {
                    using var pg = pgClientFactory is not null ? pgClientFactory(db) : new PostgresSyncClient(db);
                    try
                    {
                        var syncOptions = new VaultSyncOptions(RunIndexing: false);
                        var syncResult = await VaultSyncService.RunAsync(
                            db,
                            pg,
                            creds,
                            google,
                            blobs,
                            syncOptions,
                            searchService: searchService,
                            blobStoreOverride: blobStoreOverride,
                            onProgress: null,
                            ct: CancellationToken.None);

                        ingestResult.sync = new IngestSyncResultDto
                        {
                            Ran = true,
                            Pushed = syncResult.Pushed,
                        };
                    }
                    catch (Exception ex)
                    {
                        ingestResult.sync = new IngestSyncResultDto
                        {
                            Ran = false,
                            Message = ex.Message,
                            Warnings = new List<string> { ex.Message },
                        };
                        ingestResult.warnings.Add($"Sync failed: {ex.Message}");
                        Emit(json, quiet, ingestResult, JsonSerializer.Serialize(ingestResult, JsonOptions));
                        if (!json && !quiet)
                        {
                            foreach (var w in ingestResult.warnings)
                            {
                                Console.Error.WriteLine(w);
                            }
                        }
                        return 5;
                    }
                }
            }

            Emit(json, quiet, ingestResult, JsonSerializer.Serialize(ingestResult, JsonOptions));
            if (!json && !quiet)
            {
                foreach (var w in ingestResult.warnings)
                {
                    Console.Error.WriteLine(w);
                }
            }
            return 0;
        }
        finally
        {
            ownedHttp?.Dispose();
        }
    }

    private static VaultDatabase OpenVault(string vaultRoot)
    {
        var dbPath = Path.Combine(vaultRoot, ".quillore", "library.sqlite");
        if (!File.Exists(dbPath))
        {
            throw new CliErrorException(4, $"Vault database not found at {dbPath}. Run 'quillore init <dir>' or pass --vault <path>.");
        }
        return new VaultDatabase(vaultRoot);
    }

    private static string ReadNoteInput(CliArgs args, bool required)
    {
        if (args.HasFlag("stdin"))
        {
            return Console.In.ReadToEnd();
        }
        if (args.GetOption("text") is { } text)
        {
            return text;
        }
        if (required)
        {
            throw new CliErrorException(2, "Provide note markdown via --text or --stdin.");
        }
        return "";
    }

    private static void WriteVersion(bool json)
    {
        if (json) WriteJson(new { version = AppVersion });
        else Console.WriteLine(AppVersion);
    }

    private static void Emit(bool json, bool quiet, object payload, string text)
    {
        if (json) WriteJson(payload);
        else Console.WriteLine(text);
    }

    private static void WriteJson(object payload) =>
        Console.WriteLine(JsonSerializer.Serialize(payload, JsonOptions));

    private static void WriteError(bool json, int code, string message)
    {
        if (json)
        {
            WriteJson(new { error = new { code, message } });
        }
        else
        {
            Console.Error.WriteLine(message);
        }
    }

    private static string FormatModelStatus(ModelStatusDto status) =>
        $"status: {(status.installed ? "installed" : "not installed")}\nembedder: {status.embedderID}\naccelerator: {status.acceleratorLabel}\npath: {status.path}";

    private static void PrintHelp()
    {
        Console.WriteLine($"""
quillore {AppVersion} — Windows local-first academic library CLI (ONNX DirectML/CPU)

Usage:
  quillore <command> [arguments] [--json] [--vault <path>] [--quiet]

Commands:
  search <query>     Hybrid ONNX + FTS5 search (--top, --col, --tag, --year, --mode)
  list               List items (--col, --tag, --unfiled, --recent) or --tree
  show <id>          Show item metadata, attachments, collections, and tags
  read <id>          Read PDF pages (--pages 1-3, --outline, --notes, --annotations, --max-chars)
  render <id>        Render PDF pages to PNG (--pages 4-5, --dpi 150, --out <dir>)
  serve              Run authenticated HTTP/1.1 JSON-RPC 2.0 search server (--host, --port, --token, --idle-timeout)
  note <id>          get | set | append | create | delete
  annotate <id>      list | add | update | delete
  item               create | update | delete (update: --title, --type, --author, --year, --date, --venue, --publisher, --pages, --volume, --issue, --place, --doi, --arxiv, --url, --abstract, --cite-key)
  attach             add | add-link | rename | set-primary | delete
  collection         create | rename | delete
  organize <id>      --add-col, --rm-col, --add-tag, --rm-tag
  bib                Export BibTeX (--col, --keys, -o, --stdout)
  ingest <source>    Add arXiv ID, DOI, URL, or local .pdf (--col, --tag, --dry-run, --no-sync, --no-index, --offline)
  index              Build/update local ONNX vector index (--rebuild)
  model              status | install | uninstall
  sync               run | local | pg-config | pg-status | pg-migrate (--meta-only, --files, --reindex, --dry-run)
  auth gdrive        status | login | logout
  open <id>          Generate/open quillore:// deep link (--page, --tab, --note, --annotation, --new-window, --url)
  init <emptyDir>    Initialize a new empty vault
  status / doctor    Vault health, index counts, and model status
  version            Print CLI version
""");
    }
}
