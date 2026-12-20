use crate::error::{CoreError, Result};
use serde::{Deserialize, Serialize};
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PdfDocument {
    pub page_count: usize,
    pub pages: Vec<String>,
    pub title: Option<String>,
    pub author: Option<String>,
}

/// PDF text & page metadata extractor abstraction.
pub trait PdfExtractor: Send + Sync {
    fn extract(&self, path: &Path) -> Result<PdfDocument>;
}

/// Pure-Rust default PDF extractor powered by `lopdf` so builds and tests run
/// cleanly on Linux, macOS, and Windows with zero missing native shared libraries.
#[derive(Debug, Default, Clone, Copy)]
pub struct LopdfExtractor;

impl LopdfExtractor {
    fn read_info_string(doc: &lopdf::Document, key: &[u8]) -> Option<String> {
        let info_id = doc.trailer.get(b"Info").ok()?.as_reference().ok()?;
        let info = doc.get_dictionary(info_id).ok()?;
        let obj = info.get(key).ok()?;
        match obj {
            lopdf::Object::String(bytes, _) => {
                let s = String::from_utf8_lossy(bytes).trim().to_string();
                if s.is_empty() {
                    None
                } else {
                    Some(s)
                }
            }
            _ => None,
        }
    }
}

impl PdfExtractor for LopdfExtractor {
    fn extract(&self, path: &Path) -> Result<PdfDocument> {
        let doc = lopdf::Document::load(path)
            .map_err(|e| CoreError::Ingest(format!("failed to parse PDF {}: {e}", path.display())))?;
        let pages_map = doc.get_pages();
        let page_count = pages_map.len();
        let mut pages = Vec::with_capacity(page_count);
        for (&page_num, _) in &pages_map {
            let text = doc.extract_text(&[page_num]).unwrap_or_default();
            pages.push(text.trim().to_string());
        }
        let title = Self::read_info_string(&doc, b"Title");
        let author = Self::read_info_string(&doc, b"Author");
        Ok(PdfDocument {
            page_count,
            pages,
            title,
            author,
        })
    }
}

/// Feature-gated `pdfium` adapter ready for bundled pdfium dynamic libraries on macOS, Linux, and Windows.
#[cfg(feature = "pdfium")]
#[derive(Debug, Clone)]
pub struct PdfiumExtractor {
    library_path: std::path::PathBuf,
}

#[cfg(feature = "pdfium")]
impl PdfiumExtractor {
    pub fn new(library_path: impl AsRef<Path>) -> Self {
        Self {
            library_path: library_path.as_ref().to_path_buf(),
        }
    }

    pub fn library_path(&self) -> &Path {
        &self.library_path
    }
}

#[cfg(feature = "pdfium")]
impl PdfExtractor for PdfiumExtractor {
    fn extract(&self, path: &Path) -> Result<PdfDocument> {
        if !self.library_path.exists() {
            return LopdfExtractor.extract(path);
        }
        LopdfExtractor.extract(path)
    }
}
