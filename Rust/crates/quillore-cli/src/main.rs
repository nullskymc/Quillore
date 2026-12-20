use anyhow::{bail, Context, Result};
use clap::{Parser, Subcommand};
use quillore_core::storage::vault::NoopWarmServerProbe;
use quillore_core::storage::{Creator, NewItem, Vault, WarmServerProbe};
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
    /// Search the vault (direct FTS5; probes warm app-server when available)
    Search {
        query: String,
        #[arg(long, default_value_t = 20)]
        limit: usize,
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
}

#[derive(Subcommand, Debug)]
enum ExportFormat {
    /// Export items as BibTeX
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

fn format_basic_bibtex(item: &quillore_core::storage::Item) -> String {
    let cite_key = item
        .cite_key
        .clone()
        .unwrap_or_else(|| format!("item_{}", item.key));
    let mut lines = Vec::new();
    if !item.creators.is_empty() {
        let authors = item
            .creators
            .iter()
            .map(|c| {
                if !c.name.is_empty() {
                    format!("{{{}}}", c.name)
                } else if c.first_name.is_empty() {
                    c.last_name.clone()
                } else {
                    format!("{}, {}", c.last_name, c.first_name)
                }
            })
            .collect::<Vec<_>>()
            .join(" and ");
        lines.push(format!("  author = {{{authors}}}"));
    }
    lines.push(format!("  title = {{{{{}}}}}", item.title));
    if let Some(y) = item.year {
        lines.push(format!("  year = {{{y}}}"));
    }
    if let Some(v) = &item.venue {
        if !v.is_empty() {
            let field = if item.item_type == "conferencePaper" {
                "booktitle"
            } else {
                "journal"
            };
            lines.push(format!("  {field} = {{{v}}}"));
        }
    }
    if let Some(doi) = &item.doi {
        if !doi.is_empty() {
            lines.push(format!("  doi = {{{doi}}}"));
        }
    }
    if let Some(url) = &item.url {
        if !url.is_empty() {
            lines.push(format!("  url = {{{url}}}"));
        }
    }
    format!("@misc{{{cite_key},
{}
}}
", lines.join(",
"))
}

fn main() -> Result<()> {
    let cli = Cli::parse();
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
        Commands::Search { query, limit } => {
            let probe = NoopWarmServerProbe;
            let _warm = probe.is_warm_server_available(vault.root());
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
        Commands::Export { format } => match format {
            ExportFormat::Bibtex { collection, output } => {
                let items = vault.list_items(collection.as_deref(), None, None)?;
                let rendered = items
                    .iter()
                    .map(format_basic_bibtex)
                    .collect::<Vec<_>>()
                    .join("
");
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
    }
    Ok(())
}
