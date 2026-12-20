use crate::error::Result;
use crate::storage::{Creator, Item, Vault};
use std::collections::{BTreeMap, HashMap};
use unicode_normalization::UnicodeNormalization;

#[derive(Debug, Clone, Default)]
pub struct BibtexEntryInput {
    pub cite_key: String,
    pub item_type: String,
    pub title: String,
    pub creators: Vec<Creator>,
    pub year: Option<i32>,
    pub venue: Option<String>,
    pub doi: Option<String>,
    pub url: Option<String>,
    pub arxiv_id: Option<String>,
    pub primary_class: Option<String>,
    pub fields: BTreeMap<String, String>,
}

/// Escapes LaTeX special characters matching `Storage/BibTeX.swift`.
pub fn escape_bibtex(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        match c {
            '\\' => out.push_str("\\textbackslash{}"),
            '&' => out.push_str("\\&"),
            '%' => out.push_str("\\%"),
            '$' => out.push_str("\\$"),
            '#' => out.push_str("\\#"),
            '_' => out.push_str("\\_"),
            '{' => out.push_str("\\{"),
            '}' => out.push_str("\\}"),
            '~' => out.push_str("\\textasciitilde{}"),
            '^' => out.push_str("\\textasciicircum{}"),
            _ => out.push(c),
        }
    }
    out
}

pub fn unescape_bibtex(text: &str) -> String {
    text.replace("\\textbackslash{}", "\\")
        .replace("\\textasciitilde{}", "~")
        .replace("\\textasciicircum{}", "^")
        .replace("\\&", "&")
        .replace("\\%", "%")
        .replace("\\$", "$")
        .replace("\\#", "#")
        .replace("\\_", "_")
        .replace("\\{", "{")
        .replace("\\}", "}")
}

fn mapping(item_type: &str) -> (&'static str, Option<&'static str>) {
    match item_type {
        "journalArticle" => ("article", Some("journal")),
        "conferencePaper" => ("inproceedings", Some("booktitle")),
        "preprint" => ("misc", None),
        "book" => ("book", None),
        "bookSection" => ("incollection", Some("booktitle")),
        "thesis" => ("phdthesis", None),
        "report" => ("techreport", None),
        _ => ("misc", None),
    }
}

fn reverse_mapping(bib_type: &str) -> &'static str {
    match bib_type.to_ascii_lowercase().as_str() {
        "article" => "journalArticle",
        "inproceedings" | "conference" => "conferencePaper",
        "book" => "book",
        "incollection" | "inbook" => "bookSection",
        "phdthesis" | "mastersthesis" => "thesis",
        "techreport" => "report",
        "misc" => "preprint",
        _ => "journalArticle",
    }
}

fn non_empty(v: Option<&str>) -> Option<&str> {
    v.map(str::trim).filter(|s| !s.is_empty())
}

fn format_creator(c: &Creator) -> String {
    if !c.name.is_empty() {
        return format!("{{{}}}", escape_bibtex(&c.name));
    }
    let last = escape_bibtex(&c.last_name);
    let first = escape_bibtex(&c.first_name);
    if first.is_empty() {
        last
    } else if last.is_empty() {
        first
    } else {
        format!("{last}, {first}")
    }
}

fn format_authors(creators: &[Creator]) -> Option<String> {
    let authors: Vec<&Creator> = creators
        .iter()
        .filter(|c| c.creator_type == "author")
        .collect();
    let chosen: Vec<&Creator> = if !authors.is_empty() {
        authors
    } else {
        creators.iter().collect()
    };
    if chosen.is_empty() {
        return None;
    }
    Some(
        chosen
            .into_iter()
            .map(format_creator)
            .collect::<Vec<_>>()
            .join(" and "),
    )
}

/// Canonical BibTeX entry writer matching `BibTeX.entry` in `Storage/BibTeX.swift`
/// and `protocol/fixtures/bibtex-export.json` 100%.
pub fn format_bibtex_entry(input: &BibtexEntryInput) -> String {
    let (kind, venue_field) = mapping(&input.item_type);
    let mut lines: Vec<(&str, String)> = Vec::new();

    if let Some(au) = format_authors(&input.creators) {
        lines.push(("author", au));
    }
    lines.push(("title", format!("{{{}}}", escape_bibtex(&input.title))));
    if let Some(y) = input.year {
        lines.push(("year", y.to_string()));
    }
    if venue_field == Some("journal") {
        if let Some(v) = non_empty(input.venue.as_deref()) {
            lines.push(("journal", escape_bibtex(v)));
        }
    }
    if venue_field == Some("booktitle") {
        let book = if input.item_type == "bookSection" {
            non_empty(input.fields.get("bookTitle").map(String::as_str))
                .or_else(|| non_empty(input.venue.as_deref()))
        } else {
            non_empty(input.venue.as_deref())
        };
        if let Some(b) = book {
            lines.push(("booktitle", escape_bibtex(b)));
        }
    }
    if let Some(vol) = non_empty(input.fields.get("volume").map(String::as_str)) {
        lines.push(("volume", escape_bibtex(vol)));
    }
    let number = non_empty(input.fields.get("issue").map(String::as_str))
        .or_else(|| non_empty(input.fields.get("number").map(String::as_str)))
        .or_else(|| non_empty(input.fields.get("reportNumber").map(String::as_str)));
    if let Some(num) = number {
        lines.push(("number", escape_bibtex(num)));
    }
    if let Some(pages) = non_empty(input.fields.get("pages").map(String::as_str)) {
        lines.push(("pages", escape_bibtex(pages)));
    }
    if let Some(pub_) = non_empty(input.fields.get("publisher").map(String::as_str)) {
        lines.push(("publisher", escape_bibtex(pub_)));
    }
    if let Some(doi) = non_empty(input.doi.as_deref()) {
        lines.push(("doi", doi.to_string()));
    }
    if let Some(url) = non_empty(input.url.as_deref()) {
        lines.push(("url", url.to_string()));
    }
    if let Some(arxiv) = non_empty(input.arxiv_id.as_deref()) {
        lines.push(("eprint", escape_bibtex(arxiv)));
        lines.push(("archivePrefix", "arXiv".to_string()));
        if let Some(pc) = non_empty(input.primary_class.as_deref()) {
            lines.push(("primaryClass", escape_bibtex(pc)));
        }
    }

    let mut text = format!("@{kind}{{{},\n", input.cite_key);
    for (idx, (k, v)) in lines.iter().enumerate() {
        let comma = if idx + 1 == lines.len() { "" } else { "," };
        text.push_str(&format!("  {k} = {{{v}}}{comma}\n"));
    }
    text.push_str("}\n");
    text
}

fn ascii_alnum_word(s: &str) -> String {
    s.nfd()
        .filter(|c| !unicode_normalization::char::is_combining_mark(*c))
        .filter(|c| c.is_ascii_alphanumeric())
        .collect()
}

fn title_keyword(title: &str) -> String {
    const STOP: &[&str] = &["a", "an", "the", "on", "of", "for", "in", "to", "with", "via"];
    for raw in title.split(|c: char| !c.is_alphanumeric()) {
        let w = ascii_alnum_word(raw);
        if w.is_empty() {
            continue;
        }
        if !STOP.contains(&w.to_ascii_lowercase().as_str()) {
            let mut chars = w.chars();
            if let Some(first) = chars.next() {
                return format!(
                    "{}{}",
                    first.to_ascii_uppercase(),
                    chars.as_str().to_ascii_lowercase()
                );
            }
        }
    }
    "Untitled".to_string()
}

/// Deterministic citekey generator `AuthorYearTitleword`.
pub fn generate_cite_key(creators: &[Creator], year: Option<i32>, title: &str) -> String {
    let author = creators
        .iter()
        .find(|c| c.creator_type == "author")
        .or_else(|| creators.first())
        .and_then(|c| c.first_author_last_name())
        .map(ascii_alnum_word)
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "Unknown".to_string());
    let yr = year.map(|y| y.to_string()).unwrap_or_default();
    let word = title_keyword(title);
    format!("{author}{yr}{word}")
}

/// Exports items from a `Vault` as canonical BibTeX sorted by `citeKey` then `itemKey`,
/// disambiguating duplicate generated citekeys with suffixes `a`, `b`, ...
pub fn export_vault_bibtex(vault: &Vault, collection_key: Option<&str>) -> Result<String> {
    let mut items: Vec<Item> = vault.list_items(collection_key, None, None)?;
    items.sort_by(|a, b| a.key.cmp(&b.key));

    let mut counts: HashMap<String, usize> = HashMap::new();
    let mut entries: Vec<(String, String, BibtexEntryInput)> = Vec::with_capacity(items.len());

    for it in items {
        let base_key = it
            .cite_key
            .clone()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| generate_cite_key(&it.creators, it.year, &it.title));
        let seen = counts.entry(base_key.clone()).or_insert(0);
        let final_key = if *seen == 0 {
            base_key.clone()
        } else {
            let suffix = (b'a' + ((*seen - 1) as u8 % 26)) as char;
            format!("{base_key}{suffix}")
        };
        *seen += 1;

        let mut fields = BTreeMap::new();
        if let Ok(raw) = serde_json::from_str::<serde_json::Value>(&it.raw_json) {
            if let Some(obj) = raw.get("fields").and_then(|v| v.as_object()) {
                for (k, v) in obj {
                    if let Some(s) = v.as_str() {
                        fields.insert(k.clone(), s.to_string());
                    }
                }
            }
        }
        let primary_class = fields.remove("primaryClass");

        let input = BibtexEntryInput {
            cite_key: final_key.clone(),
            item_type: it.item_type,
            title: it.title,
            creators: it.creators,
            year: it.year,
            venue: it.venue,
            doi: it.doi,
            url: it.url,
            arxiv_id: it.arxiv_id,
            primary_class,
            fields,
        };
        entries.push((final_key, it.key, input));
    }

    entries.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    let rendered = entries
        .iter()
        .map(|(_, _, inp)| format_bibtex_entry(inp))
        .collect::<Vec<_>>()
        .join("\n");
    Ok(rendered)
}

// ---------------- BibTeX Parser ----------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedBibtexEntry {
    pub cite_key: String,
    pub item_type: String,
    pub title: String,
    pub creators: Vec<Creator>,
    pub year: Option<i32>,
    pub venue: Option<String>,
    pub doi: Option<String>,
    pub url: Option<String>,
    pub arxiv_id: Option<String>,
    pub abstract_text: Option<String>,
    pub fields: BTreeMap<String, String>,
}

fn split_bibtex_authors(raw: &str) -> Vec<Creator> {
    let mut parts = Vec::new();
    let mut cur = String::new();
    let mut depth = 0usize;
    let chars: Vec<char> = raw.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        if c == '{' {
            depth += 1;
            cur.push(c);
            i += 1;
            continue;
        }
        if c == '}' {
            depth = depth.saturating_sub(1);
            cur.push(c);
            i += 1;
            continue;
        }
        if depth == 0 && i + 5 <= chars.len() {
            let slice: String = chars[i..i + 5].iter().collect();
            if slice.eq_ignore_ascii_case(" and ") {
                parts.push(cur.trim().to_string());
                cur.clear();
                i += 5;
                continue;
            }
        }
        cur.push(c);
        i += 1;
    }
    if !cur.trim().is_empty() {
        parts.push(cur.trim().to_string());
    }

    parts
        .into_iter()
        .filter(|p| !p.is_empty())
        .map(|p| {
            let trimmed = p.trim();
            if trimmed.starts_with('{') && trimmed.ends_with('}') && trimmed.len() >= 2 {
                Creator {
                    first_name: String::new(),
                    last_name: String::new(),
                    name: unescape_bibtex(&trimmed[1..trimmed.len() - 1]),
                    creator_type: "author".to_string(),
                }
            } else {
                let mut c = Creator::parse_author(&unescape_bibtex(trimmed));
                c.creator_type = "author".to_string();
                c
            }
        })
        .collect()
}

fn strip_outer_braces(s: &str) -> &str {
    let mut t = s.trim();
    while t.starts_with('{') && t.ends_with('}') && t.len() >= 2 {
        let inner = &t[1..t.len() - 1];
        let mut depth = 0i32;
        let mut balanced = true;
        for c in inner.chars() {
            if c == '{' {
                depth += 1;
            } else if c == '}' {
                depth -= 1;
                if depth < 0 {
                    balanced = false;
                    break;
                }
            }
        }
        if balanced && depth == 0 {
            t = inner.trim();
        } else {
            break;
        }
    }
    t
}

/// Parses one or more BibTeX entries from `input`.
pub fn parse_bibtex(input: &str) -> Vec<ParsedBibtexEntry> {
    let bytes = input.as_bytes();
    let mut i = 0usize;
    let mut out = Vec::new();

    while i < bytes.len() {
        if bytes[i] != b'@' {
            i += 1;
            continue;
        }
        i += 1;
        let type_start = i;
        while i < bytes.len() && bytes[i].is_ascii_alphanumeric() {
            i += 1;
        }
        let bib_type = input[type_start..i].trim().to_string();
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() || (bytes[i] != b'{' && bytes[i] != b'(') {
            continue;
        }
        let close = if bytes[i] == b'{' { b'}' } else { b')' };
        let open = bytes[i];
        i += 1;

        let body_start = i;
        let mut depth = 1usize;
        while i < bytes.len() && depth > 0 {
            if bytes[i] == open {
                depth += 1;
            } else if bytes[i] == close {
                depth -= 1;
            }
            i += 1;
        }
        let body_end = if depth == 0 { i - 1 } else { i };
        if bib_type.eq_ignore_ascii_case("comment")
            || bib_type.eq_ignore_ascii_case("preamble")
            || bib_type.eq_ignore_ascii_case("string")
        {
            continue;
        }
        let body = &input[body_start..body_end];
        let Some((key_raw, fields_raw)) = body.split_once(',') else {
            continue;
        };
        let cite_key = key_raw.trim().to_string();
        let mut raw_fields: BTreeMap<String, String> = BTreeMap::new();

        let fchars: Vec<char> = fields_raw.chars().collect();
        let mut j = 0;
        while j < fchars.len() {
            while j < fchars.len() && (fchars[j].is_whitespace() || fchars[j] == ',') {
                j += 1;
            }
            if j >= fchars.len() {
                break;
            }
            let kstart = j;
            while j < fchars.len() && (fchars[j].is_alphanumeric() || fchars[j] == '_' || fchars[j] == '-') {
                j += 1;
            }
            let key: String = fchars[kstart..j].iter().collect::<String>().to_ascii_lowercase();
            while j < fchars.len() && fchars[j].is_whitespace() {
                j += 1;
            }
            if j >= fchars.len() || fchars[j] != '=' {
                while j < fchars.len() && fchars[j] != ',' {
                    j += 1;
                }
                continue;
            }
            j += 1; // skip '='
            while j < fchars.len() && fchars[j].is_whitespace() {
                j += 1;
            }
            if j >= fchars.len() {
                break;
            }
            let val: String = if fchars[j] == '{' {
                j += 1;
                let mut d = 1usize;
                let mut buf = String::new();
                while j < fchars.len() && d > 0 {
                    let c = fchars[j];
                    if c == '{' {
                        d += 1;
                        buf.push(c);
                    } else if c == '}' {
                        d -= 1;
                        if d > 0 {
                            buf.push(c);
                        }
                    } else {
                        buf.push(c);
                    }
                    j += 1;
                }
                buf
            } else if fchars[j] == '"' {
                j += 1;
                let mut buf = String::new();
                while j < fchars.len() && fchars[j] != '"' {
                    buf.push(fchars[j]);
                    j += 1;
                }
                if j < fchars.len() {
                    j += 1;
                }
                buf
            } else {
                let mut buf = String::new();
                while j < fchars.len() && fchars[j] != ',' {
                    buf.push(fchars[j]);
                    j += 1;
                }
                buf.trim().to_string()
            };
            if !key.is_empty() {
                raw_fields.insert(key, val.trim().to_string());
            }
        }

        let title = raw_fields
            .get("title")
            .map(|t| unescape_bibtex(strip_outer_braces(t)))
            .unwrap_or_else(|| "Untitled".to_string());
        let creators = raw_fields
            .get("author")
            .map(|a| split_bibtex_authors(a))
            .unwrap_or_default();
        let year = raw_fields
            .get("year")
            .and_then(|y| y.trim().parse::<i32>().ok());
        let item_type = reverse_mapping(&bib_type).to_string();
        let venue = raw_fields
            .get("journal")
            .or_else(|| raw_fields.get("booktitle"))
            .map(|v| unescape_bibtex(strip_outer_braces(v)));
        let doi = raw_fields.get("doi").cloned();
        let url = raw_fields.get("url").cloned();
        let arxiv_id = raw_fields.get("eprint").map(|s| unescape_bibtex(s));
        let abstract_text = raw_fields.get("abstract").map(|s| unescape_bibtex(s));

        let mut extra_fields = BTreeMap::new();
        for (src, dst) in [
            ("volume", "volume"),
            ("number", "issue"),
            ("pages", "pages"),
            ("publisher", "publisher"),
            ("primaryclass", "primaryClass"),
        ] {
            if let Some(v) = raw_fields.get(src) {
                extra_fields.insert(dst.to_string(), unescape_bibtex(v));
            }
        }
        if item_type == "bookSection" {
            if let Some(bt) = raw_fields.get("booktitle") {
                extra_fields.insert("bookTitle".to_string(), unescape_bibtex(strip_outer_braces(bt)));
            }
        }

        out.push(ParsedBibtexEntry {
            cite_key,
            item_type,
            title,
            creators,
            year,
            venue,
            doi,
            url,
            arxiv_id,
            abstract_text,
            fields: extra_fields,
        });
    }

    out
}
