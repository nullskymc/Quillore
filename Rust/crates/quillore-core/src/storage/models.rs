use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Creator {
    #[serde(default)]
    pub first_name: String,
    #[serde(default)]
    pub last_name: String,
    #[serde(default)]
    pub name: String,
    #[serde(default = "default_creator_type")]
    pub creator_type: String,
}

fn default_creator_type() -> String {
    "author".to_string()
}

impl Creator {
    pub fn display_name(&self) -> String {
        if !self.name.trim().is_empty() {
            return self.name.trim().to_string();
        }
        format!("{} {}", self.first_name.trim(), self.last_name.trim())
            .trim()
            .to_string()
    }

    pub fn first_author_last_name(&self) -> Option<&str> {
        if !self.last_name.trim().is_empty() {
            Some(self.last_name.trim())
        } else if !self.name.trim().is_empty() {
            Some(self.name.trim())
        } else {
            None
        }
    }

    /// Parses `"Last, First"`, `"First Last"`, or single-token institutional name.
    pub fn parse_author(raw: &str) -> Self {
        let trimmed = raw.trim();
        if let Some((last, first)) = trimmed.split_once(',') {
            Self {
                first_name: first.trim().to_string(),
                last_name: last.trim().to_string(),
                name: String::new(),
                creator_type: "author".to_string(),
            }
        } else if let Some((first, last)) = trimmed.rsplit_once(' ') {
            Self {
                first_name: first.trim().to_string(),
                last_name: last.trim().to_string(),
                name: String::new(),
                creator_type: "author".to_string(),
            }
        } else {
            Self {
                first_name: String::new(),
                last_name: String::new(),
                name: trimmed.to_string(),
                creator_type: "author".to_string(),
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Item {
    pub key: String,
    pub item_type: String,
    pub title: String,
    pub creators: Vec<Creator>,
    pub year: Option<i32>,
    pub date_raw: Option<String>,
    pub venue: Option<String>,
    pub doi: Option<String>,
    pub arxiv_id: Option<String>,
    pub url: Option<String>,
    pub abstract_text: Option<String>,
    pub cite_key: Option<String>,
    pub folder_rel_path: String,
    pub extra: Option<String>,
    pub raw_json: String,
    pub starred: bool,
    pub read_status: Option<String>,
    pub trashed_at: Option<i64>,
    pub collections: Vec<String>,
    pub tags: Vec<String>,
    pub created_at: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NewItem {
    pub key: Option<String>,
    pub item_type: String,
    pub title: String,
    pub creators: Vec<Creator>,
    pub year: Option<i32>,
    pub date_raw: Option<String>,
    pub venue: Option<String>,
    pub doi: Option<String>,
    pub arxiv_id: Option<String>,
    pub url: Option<String>,
    pub abstract_text: Option<String>,
    pub cite_key: Option<String>,
    pub extra: Option<String>,
    pub fields: BTreeMap<String, String>,
    pub collections: Vec<String>,
    pub tags: Vec<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ItemPatch {
    pub title: Option<String>,
    pub item_type: Option<String>,
    pub creators: Option<Vec<Creator>>,
    pub year: Option<Option<i32>>,
    pub venue: Option<Option<String>>,
    pub doi: Option<Option<String>>,
    pub arxiv_id: Option<Option<String>>,
    pub url: Option<Option<String>>,
    pub abstract_text: Option<Option<String>>,
    pub cite_key: Option<Option<String>>,
    pub starred: Option<bool>,
    pub read_status: Option<Option<String>>,
    pub tags: Option<Vec<String>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Collection {
    pub key: String,
    pub parent_key: Option<String>,
    pub name: String,
    pub updated_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Note {
    pub key: String,
    pub parent_item_key: String,
    pub title: Option<String>,
    pub markdown: String,
    pub updated_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Attachment {
    pub key: String,
    pub parent_item_key: String,
    pub filename: String,
    pub content_type: String,
    pub rel_path: String,
    pub sha256: Option<String>,
    pub size_bytes: Option<i64>,
    pub page_count: Option<i32>,
    pub local_state: String,
    pub updated_at: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Annotation {
    pub key: String,
    pub attachment_key: String,
    pub parent_item_key: String,
    pub annotation_type: String,
    pub color: String,
    pub page_index: i32,
    pub page_label: String,
    pub text: Option<String>,
    pub comment: Option<String>,
    pub rects: Vec<[f64; 4]>,
    pub position_json: String,
    pub sort_index: String,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NewAnnotation {
    pub key: Option<String>,
    pub attachment_key: String,
    pub parent_item_key: String,
    pub annotation_type: String,
    pub color: Option<String>,
    pub page_index: i32,
    pub page_label: Option<String>,
    pub text: Option<String>,
    pub comment: Option<String>,
    pub rects: Vec<[f64; 4]>,
    pub text_offset: i32,
    pub page_height: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VaultSettings {
    /// Whether to materialize `collections/` relative symlinks.
    /// Defaults to `true` on Unix/macOS and `false` on Windows.
    pub collections_symlinks: bool,
}

impl Default for VaultSettings {
    fn default() -> Self {
        Self {
            collections_symlinks: !cfg!(windows),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SearchHit {
    pub item_key: String,
    pub title: String,
    pub year: Option<i32>,
    pub venue: Option<String>,
    pub bm25_score: f64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VaultStatus {
    pub vault_root: String,
    pub database_path: String,
    pub database_bytes: u64,
    pub items: usize,
    pub collections: usize,
    pub notes: usize,
    pub attachments: usize,
    pub annotations: usize,
    pub collections_symlinks: bool,
}
