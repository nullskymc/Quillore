use crate::error::Result;
use crate::ingest::bibtex::parse_bibtex;
use crate::ingest::pdf::{LopdfExtractor, PdfExtractor};
use crate::storage::{Creator, Item, NewItem, Vault};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fs;
use std::path::Path;

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MigrationReport {
    pub imported: usize,
    pub skipped_duplicates: usize,
    pub attachments_linked: usize,
    pub item_keys: Vec<String>,
}

fn norm_title(title: &str) -> String {
    title
        .chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(|c| c.to_lowercase())
        .collect()
}

fn existing_dedup_sets(vault: &Vault) -> Result<(HashSet<String>, HashSet<String>, HashSet<String>, HashSet<(String, Option<i32>)>)> {
    let items: Vec<Item> = vault.list_items(None, None, None)?;
    let mut dois = HashSet::new();
    let mut arxivs = HashSet::new();
    let mut cite_keys = HashSet::new();
    let mut titles = HashSet::new();
    for it in items {
        if let Some(d) = it.doi {
            if !d.trim().is_empty() {
                dois.insert(d.trim().to_ascii_lowercase());
            }
        }
        if let Some(a) = it.arxiv_id {
            if !a.trim().is_empty() {
                arxivs.insert(a.trim().to_ascii_lowercase());
            }
        }
        if let Some(ck) = it.cite_key {
            if !ck.trim().is_empty() {
                cite_keys.insert(ck.trim().to_string());
            }
        }
        titles.insert((norm_title(&it.title), it.year));
    }
    Ok((dois, arxivs, cite_keys, titles))
}

/// Batch-imports a `.bib` file into a Quillore `Vault` with deduplication by DOI, arXiv ID,
/// cite key, or normalized (title, year).
pub fn import_bibtex_file(
    vault: &Vault,
    bib_path: &Path,
    collection_key: Option<&str>,
) -> Result<MigrationReport> {
    let raw = fs::read_to_string(bib_path)?;
    let entries = parse_bibtex(&raw);
    let (mut dois, mut arxivs, mut cite_keys, mut titles) = existing_dedup_sets(vault)?;
    let mut report = MigrationReport::default();

    for entry in entries {
        let dup_doi = entry
            .doi
            .as_deref()
            .map(|d| dois.contains(&d.trim().to_ascii_lowercase()))
            .unwrap_or(false);
        let dup_arxiv = entry
            .arxiv_id
            .as_deref()
            .map(|a| arxivs.contains(&a.trim().to_ascii_lowercase()))
            .unwrap_or(false);
        let dup_cite = !entry.cite_key.is_empty() && cite_keys.contains(&entry.cite_key);
        let dup_title = titles.contains(&(norm_title(&entry.title), entry.year));

        if dup_doi || dup_arxiv || dup_cite || dup_title {
            report.skipped_duplicates += 1;
            continue;
        }

        let collections = collection_key.map(|c| vec![c.to_string()]).unwrap_or_default();
        let created = vault.create_item(NewItem {
            item_type: entry.item_type,
            title: entry.title.clone(),
            creators: entry.creators,
            year: entry.year,
            venue: entry.venue,
            doi: entry.doi.clone(),
            arxiv_id: entry.arxiv_id.clone(),
            url: entry.url,
            abstract_text: entry.abstract_text,
            cite_key: if entry.cite_key.is_empty() {
                None
            } else {
                Some(entry.cite_key.clone())
            },
            fields: entry.fields,
            collections,
            ..Default::default()
        })?;

        if let Some(d) = entry.doi {
            dois.insert(d.trim().to_ascii_lowercase());
        }
        if let Some(a) = entry.arxiv_id {
            arxivs.insert(a.trim().to_ascii_lowercase());
        }
        if !entry.cite_key.is_empty() {
            cite_keys.insert(entry.cite_key);
        }
        titles.insert((norm_title(&entry.title), entry.year));

        report.imported += 1;
        report.item_keys.push(created.key);
    }

    Ok(report)
}

/// Batch-imports a folder of PDF files into a Quillore `Vault`, extracting title/author/page_count
/// via `PdfExtractor` and deduplicating by normalized title.
pub fn import_pdf_folder(
    vault: &Vault,
    folder: &Path,
    collection_key: Option<&str>,
    extractor: Option<&dyn PdfExtractor>,
) -> Result<MigrationReport> {
    let default_ext = LopdfExtractor;
    let ext: &dyn PdfExtractor = extractor.unwrap_or(&default_ext);
    let (_, _, _, mut titles) = existing_dedup_sets(vault)?;
    let mut report = MigrationReport::default();

    let mut pdfs = Vec::new();
    for entry in fs::read_dir(folder)? {
        let entry = entry?;
        let path = entry.path();
        if path.is_file()
            && path
                .extension()
                .and_then(|s| s.to_str())
                .map(|s| s.eq_ignore_ascii_case("pdf"))
                .unwrap_or(false)
        {
            pdfs.push(path);
        }
    }
    pdfs.sort();

    for pdf_path in pdfs {
        let extracted = ext.extract(&pdf_path).ok();
        let fallback_title = pdf_path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("Untitled")
            .replace('_', " ");
        let title = extracted
            .as_ref()
            .and_then(|d| d.title.clone())
            .filter(|t| !t.trim().is_empty())
            .unwrap_or(fallback_title);
        let key_pair = (norm_title(&title), None);
        if titles.contains(&key_pair) {
            report.skipped_duplicates += 1;
            continue;
        }
        let creators = extracted
            .as_ref()
            .and_then(|d| d.author.as_deref())
            .map(|a| vec![Creator::parse_author(a)])
            .unwrap_or_default();
        let page_count = extracted.as_ref().map(|d| d.page_count as i32);
        let collections = collection_key.map(|c| vec![c.to_string()]).unwrap_or_default();

        let item = vault.create_item(NewItem {
            item_type: "journalArticle".into(),
            title,
            creators,
            collections,
            ..Default::default()
        })?;
        vault.add_attachment_from_file(&item.key, &pdf_path, page_count)?;
        titles.insert(key_pair);

        report.imported += 1;
        report.attachments_linked += 1;
        report.item_keys.push(item.key);
    }

    Ok(report)
}
