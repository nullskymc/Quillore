use anyhow::{bail, Context, Result};
use clap::{Parser, Subcommand};
use quillore_core::ingest::{export_vault_bibtex, import_bibtex_file, import_pdf_folder};
use quillore_core::search::{HashEmbedder, HybridSearchEngine, MmapVectorIndex, RrfConfig};
use quillore_core::server::{run_app_server, run_http_serve, AppServerConfig, HttpServeConfig};
use quillore_core::storage::vault::NoopWarmServerProbe;
use quillore_core::storage::{Creator, NewItem, Vault, WarmServerProbe};
use quillore_core::sync::{BlobMetadataSyncEngine, LocalBlobStore};
use std::fs;
use std::path::PathBuf;

#[derive(Parser, Debug)]
#[command(
    name = "quillore",
    version,
    about = "Quillore literature vault CLI (direct SQLite WAL mode)"
)]
struct Cli {
    /// Path to the Quillore vault directory
    #[arg(long, env = "QUILLORE_VAULT", default_value = ".", global = true)]
    vault: PathBuf,

    /// Emit machine-readable JSON output
    #[arg(long, global = true)]
    json: bool,

    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand, Debug)]
enum Commands {
    /// Initialize a new Quillore vault
    Init,
    /// Show vault status and entity counts
    Status,
    /// List items in the vault
    List {
        #[arg(long)]
        collection: Option<String>,
        #[arg(long)]
        tag: Option<String>,
        #[arg(long, default_value_t = 50)]
        limit: usize,
    },
    /// Show full details for one item
    Get { key: String },
    /// Add a paper/item (metadata, optional PDF attachment, optional note)
    Add {
        #[arg(long)]
        title: String,
        #[arg(long, default_value = "journalArticle")]
        item_type: String,
        #[arg(long = "author")]
        authors: Vec<String>,
        #[arg(long)]
        year: Option<i32>,
        #[arg(long)]
        venue: Option<String>,
        #[arg(long)]
        doi: Option<String>,
        #[arg(long)]
        arxiv: Option<String>,
        #[arg(long)]
        url: Option<String>,
        #[arg(long = "abstract")]
        abstract_text: Option<String>,
        #[arg(long)]
        cite_key: Option<String>,
        #[arg(long = "tag")]
        tags: Vec<String>,
        #[arg(long = "collection")]
        collections: Vec<String>,
        #[arg(long)]
        pdf: Option<PathBuf>,
        #[arg(long)]
        note: Option<String>,
    },
    /// Attach a local PDF file to an existing item
    Attach {
        item_key: String,
        pdf: PathBuf,
        #[arg(long)]
        page_count: Option<i32>,
    },
    /// Synchronize metadata with a local BlobStore directory
    Sync {
        #[arg(long)]
        local_root: PathBuf,
        #[arg(long, default_value = "cli")]
        device_id: String,
    },
    /// Batch-import BibTeX files or PDF folders (AI-agent library migration)
    Import {
        #[command(subcommand)]
        source: ImportSource,
    },
    /// Search the vault (direct FTS5; probes warm app-server when available)
    Search {
        query: String,
        #[arg(long, default_value_t = 20)]
        limit: usize,
        /// Run RRF hybrid search (FTS5 + mmap vector index if present)
        #[arg(long)]
        hybrid: bool,
    },
    /// Export library records
    Export {
        #[command(subcommand)]
        format: ExportFormat,
    },
    /// Manage collections
    Collections {
        #[command(subcommand)]
        action: CollectionAction,
    },
    /// Manage item notes
    Notes {
        #[command(subcommand)]
        action: NoteAction,
    },
    /// Run JSON-Lines IPC app-server over Unix domain socket / Windows named pipe
    AppServer {
        #[arg(long)]
        socket: String,
        #[arg(long)]
        token: String,
    },
    /// Run lightweight HTTP JSON-RPC server with idle-timeout auto-unload
    Serve {
        #[arg(long, default_value = "127.0.0.1:7420")]
        bind: String,
        #[arg(long, default_value_t = 300)]
        idle_timeout: u64,
        #[arg(long)]
        token: Option<String>,
    },
}

#[derive(Subcommand, Debug)]
enum ImportSource {
    /// Import entries from a .bib file with deduplication
    Bibtex {
        path: PathBuf,
        #[arg(long)]
        collection: Option<String>,
    },
    /// Import all PDFs in a folder with metadata & page count extraction
    Pdfs {
        dir: PathBuf,
        #[arg(long)]
        collection: Option<String>,
    },
}

#[derive(Subcommand, Debug)]
enum ExportFormat {
    /// Export items as canonical BibTeX
    Bibtex {
        #[arg(long)]
        collection: Option<String>,
        #[arg(long)]
        output: Option<PathBuf>,
    },
}

#[derive(Subcommand, Debug)]
enum CollectionAction {
    List,
    Create {
        name: String,
        #[arg(long)]
        parent: Option<String>,
    },
    Delete {
        key: String,
    },
    AddItem {
        collection_key: String,
        item_key: String,
    },
    RemoveItem {
        collection_key: String,
        item_key: String,
    },
    Project,
}

#[derive(Subcommand, Debug)]
enum NoteAction {
    List {
        item_key: String,
    },
    Add {
        item_key: String,
        #[arg(long)]
        title: Option<String>,
        #[arg(long)]
        markdown: String,
    },
    Update {
        note_key: String,
        #[arg(long)]
        markdown: String,
    },
    Delete {
        note_key: String,
    },
}

fn main() -> Result<()> {
    let cli = Cli::parse();

    if let Commands::AppServer { socket, token } = cli.command {
        run_app_server(AppServerConfig {
            vault_path: cli.vault,
            endpoint: socket,
            token_hex: token,
        })?;
        return Ok(());
    }
    if let Commands::Serve {
        bind,
        idle_timeout,
        token,
    } = cli.command
    {
        run_http_serve(HttpServeConfig {
            vault_path: cli.vault,
            bind,
            idle_timeout_secs: idle_timeout,
            bearer_token: token,
        })?;
        return Ok(());
    }

    let vault = Vault::open(&cli.vault)
        .with_context(|| format!("failed to open vault at {}", cli.vault.display()))?;

    match cli.command {
        Commands::Init => {
            let status = vault.status()?;
            if cli.json {
                println!("{}", serde_json::to_string_pretty(&status)?);
            } else {
                println!("Initialized vault at {}", status.vault_root);
            }
        }
        Commands::Status => {
            let status = vault.status()?;
            if cli.json {
                println!("{}", serde_json::to_string_pretty(&status)?);
            } else {
                println!("Vault:       {}", status.vault_root);
                println!("Database:    {} ({} bytes)", status.database_path, status.database_bytes);
                println!("Items:       {}", status.items);
                println!("Collections: {}", status.collections);
                println!("Notes:       {}", status.notes);
                println!("Attachments: {}", status.attachments);
                println!("Annotations: {}", status.annotations);
                println!("Symlinks:    {}", status.collections_symlinks);
            }
        }
        Commands::List {
            collection,
            tag,
            limit,
        } => {
            let items = vault.list_items(collection.as_deref(), tag.as_deref(), Some(limit))?;
            if cli.json {
                println!("{}", serde_json::to_string_pretty(&items)?);
            } else {
                for it in items {
                    let yr = it.year.map(|y| y.to_string()).unwrap_or_else(|| "----".into());
                    println!("{}  {}  {}", it.key, yr, it.title);
                }
            }
        }
        Commands::Get { key } => {
            let Some(item) = vault.get_item(&key)? else {
                bail!("item not found: {key}");
            };
            let notes = vault.list_notes(&key)?;
            let attachments = vault.list_attachments(&key)?;
            if cli.json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "item": item,
                        "notes": notes,
                        "attachments": attachments,
                    }))?
                );
            } else {
                println!("[{}] {}", item.key, item.title);
                println!("Type:   {}", item.item_type);
                if let Some(y) = item.year {
                    println!("Year:   {y}");
                }
                if let Some(v) = &item.venue {
                    println!("Venue:  {v}");
                }
                println!("Folder: {}", item.folder_rel_path);
                println!("Notes:  {}", notes.len());
                println!("Files:  {}", attachments.len());
            }
        }
        Commands::Add {
            title,
            item_type,
            authors,
            year,
            venue,
            doi,
            arxiv,
            url,
            abstract_text,
            cite_key,
            tags,
            collections,
            pdf,
            note,
        } => {
            let creators = authors.iter().map(|a| Creator::parse_author(a)).collect();
            let item = vault.create_item(NewItem {
                item_type,
                title,
                creators,
                year,
                venue,
                doi,
                arxiv_id: arxiv,
                url,
                abstract_text,
                cite_key,
                tags,
                collections,
                ..Default::default()
            })?;
            if let Some(pdf_path) = pdf {
                vault.add_attachment_from_file(&item.key, &pdf_path, None)?;
            }
            if let Some(md) = note {
                vault.create_note(None, &item.key, None, &md)?;
            }
            if cli.json {
                println!("{}", serde_json::to_string_pretty(&item)?);
            } else {
                println!("Created {} ({})", item.key, item.folder_rel_path);
            }
        }
        Commands::Attach {
            item_key,
            pdf,
            page_count,
        } => {
            let att = vault.add_attachment_from_file(&item_key, &pdf, page_count)?;
            if cli.json {
                println!("{}", serde_json::to_string_pretty(&att)?);
            } else {
                println!("Attached {} ({}) to {}", att.key, att.filename, att.parent_item_key);
            }
        }
        Commands::Sync {
            local_root,
            device_id,
        } => {
            let store = LocalBlobStore::new(&local_root)?;
            let engine = BlobMetadataSyncEngine::new(&vault, &store, &device_id);
            let report = engine.sync()?;
            if cli.json {
                println!("{}", serde_json::to_string_pretty(&report)?);
            } else {
                println!(
                    "Synced: pulled {} items, {} collections, {} notes, {} tombstones; pushed {} entities",
                    report.pulled_items,
                    report.pulled_collections,
                    report.pulled_notes,
                    report.applied_tombstones,
                    report.pushed_entities
                );
            }
        }
        Commands::Import { source } => match source {
            ImportSource::Bibtex { path, collection } => {
                let report = import_bibtex_file(&vault, &path, collection.as_deref())?;
                if cli.json {
                    println!("{}", serde_json::to_string_pretty(&report)?);
                } else {
                    println!(
                        "Imported {} items ({} duplicates skipped)",
                        report.imported, report.skipped_duplicates
                    );
                }
            }
            ImportSource::Pdfs { dir, collection } => {
                let report = import_pdf_folder(&vault, &dir, collection.as_deref(), None)?;
                if cli.json {
                    println!("{}", serde_json::to_string_pretty(&report)?);
                } else {
                    println!(
                        "Imported {} PDFs ({} duplicates skipped)",
                        report.imported, report.skipped_duplicates
                    );
                }
            }
        },
        Commands::Search { query, limit, hybrid } => {
            let probe = NoopWarmServerProbe;
            let _warm = probe.is_warm_server_available(vault.root());
            if hybrid {
                let idx_path = vault.root().join(".quillore").join("vectors.qvec");
                let mmap_idx = if idx_path.is_file() {
                    MmapVectorIndex::open(&idx_path).ok()
                } else {
                    None
                };
                let emb = mmap_idx.as_ref().map(|idx| HashEmbedder::new(idx.dim()));
                let hits = HybridSearchEngine::search(
                    &vault,
                    mmap_idx.as_ref(),
                    emb.as_ref().map(|e| e as &dyn quillore_core::search::Embedder),
                    &query,
                    limit,
                    RrfConfig::default(),
                )?;
                if cli.json {
                    println!("{}", serde_json::to_string_pretty(&hits)?);
                } else {
                    for h in hits {
                        let yr = h.year.map(|y| y.to_string()).unwrap_or_else(|| "----".into());
                        println!("{}  {}  {:.6}  {}", h.item_key, yr, h.score, h.title);
                    }
                }
            } else {
                let hits = vault.search_fts(&query, limit)?;
                if cli.json {
                    println!("{}", serde_json::to_string_pretty(&hits)?);
                } else {
                    for h in hits {
                        let yr = h.year.map(|y| y.to_string()).unwrap_or_else(|| "----".into());
                        println!("{}  {}  {:.4}  {}", h.item_key, yr, h.bm25_score, h.title);
                    }
                }
            }
        }
        Commands::Export { format } => match format {
            ExportFormat::Bibtex { collection, output } => {
                let rendered = export_vault_bibtex(&vault, collection.as_deref())?;
                if let Some(out_path) = output {
                    fs::write(&out_path, &rendered)?;
                } else {
                    print!("{rendered}");
                }
            }
        },
        Commands::Collections { action } => match action {
            CollectionAction::List => {
                let cols = vault.list_collections()?;
                if cli.json {
                    println!("{}", serde_json::to_string_pretty(&cols)?);
                } else {
                    for c in cols {
                        println!("{}  {}", c.key, c.name);
                    }
                }
            }
            CollectionAction::Create { name, parent } => {
                let col = vault.create_collection(None, &name, parent.as_deref())?;
                if cli.json {
                    println!("{}", serde_json::to_string_pretty(&col)?);
                } else {
                    println!("Created collection {} ({})", col.key, col.name);
                }
            }
            CollectionAction::Delete { key } => {
                let ok = vault.delete_collection(&key)?;
                if cli.json {
                    println!("{}", serde_json::json!({ "deleted": ok }));
                } else {
                    println!("Deleted: {ok}");
                }
            }
            CollectionAction::AddItem {
                collection_key,
                item_key,
            } => {
                vault.add_item_to_collection(&collection_key, &item_key)?;
                if cli.json {
                    println!("{}", serde_json::json!({ "ok": true }));
                } else {
                    println!("Added {item_key} to {collection_key}");
                }
            }
            CollectionAction::RemoveItem {
                collection_key,
                item_key,
            } => {
                vault.remove_item_from_collection(&collection_key, &item_key)?;
                if cli.json {
                    println!("{}", serde_json::json!({ "ok": true }));
                } else {
                    println!("Removed {item_key} from {collection_key}");
                }
            }
            CollectionAction::Project => {
                let count = vault.project_collections()?;
                if cli.json {
                    println!("{}", serde_json::json!({ "symlinks": count }));
                } else {
                    println!("Projected {count} symlinks");
                }
            }
        },
        Commands::Notes { action } => match action {
            NoteAction::List { item_key } => {
                let notes = vault.list_notes(&item_key)?;
                if cli.json {
                    println!("{}", serde_json::to_string_pretty(&notes)?);
                } else {
                    for n in notes {
                        println!("{}  {}", n.key, n.markdown.lines().next().unwrap_or(""));
                    }
                }
            }
            NoteAction::Add {
                item_key,
                title,
                markdown,
            } => {
                let note = vault.create_note(None, &item_key, title.as_deref(), &markdown)?;
                if cli.json {
                    println!("{}", serde_json::to_string_pretty(&note)?);
                } else {
                    println!("Created note {}", note.key);
                }
            }
            NoteAction::Update { note_key, markdown } => {
                let note = vault.update_note(&note_key, &markdown)?;
                if cli.json {
                    println!("{}", serde_json::to_string_pretty(&note)?);
                } else {
                    println!("Updated note {}", note.key);
                }
            }
            NoteAction::Delete { note_key } => {
                let ok = vault.delete_note(&note_key)?;
                if cli.json {
                    println!("{}", serde_json::json!({ "deleted": ok }));
                } else {
                    println!("Deleted: {ok}");
                }
            }
        },
        Commands::AppServer { .. } | Commands::Serve { .. } => unreachable!(),
    }
    Ok(())
}
