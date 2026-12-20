use unicode_normalization::UnicodeNormalization;

/// Vault folder naming rules matching `VaultPath.swift` and `protocol/fixtures/storage-vault.json`.
pub struct VaultPath;

impl VaultPath {
    pub const MAX_SHORT_TITLE_LEN: usize = 48;

    fn is_removed_punctuation(c: char) -> bool {
        matches!(c, '*' | '?' | '"' | '<' | '>' | '|')
    }

    fn collapse_whitespace(s: &str) -> String {
        let mut out = String::with_capacity(s.len());
        let mut in_ws = false;
        for c in s.chars() {
            if c.is_whitespace() {
                if !in_ws {
                    out.push(' ');
                    in_ws = true;
                }
            } else {
                out.push(c);
                in_ws = false;
            }
        }
        out
    }

    fn replace_slashes(s: &str) -> String {
        let mut out = s.to_string();
        while out.contains(" / ") {
            out = out.replace(" / ", " · ");
        }
        out.replace('/', "·")
    }

    pub fn year_token(year: Option<i32>) -> String {
        match year {
            Some(y) if (0..=9999).contains(&y) => format!("{y:04}"),
            _ => "0000".to_string(),
        }
    }

    pub fn author_token(last_name: Option<&str>) -> String {
        let Some(name) = last_name else {
            return "Unknown".to_string();
        };
        let folded: String = name
            .nfd()
            .filter(|c| !unicode_normalization::char::is_combining_mark(*c))
            .collect();
        let mut token = String::new();
        for c in folded.chars() {
            if c.is_whitespace()
                || (c as u32) < 32
                || Self::is_removed_punctuation(c)
                || c == ':'
                || c == '/'
            {
                continue;
            }
            token.push(c);
        }
        let trimmed = token.trim_matches(|c| c == '.' || c == '_');
        if trimmed.is_empty() || !trimmed.chars().any(|c| c.is_alphanumeric()) {
            return "Unknown".to_string();
        }
        trimmed.chars().take(Self::MAX_SHORT_TITLE_LEN).collect()
    }

    pub fn short_title(title: &str) -> String {
        let s = Self::replace_slashes(title);
        let filtered: String = s
            .chars()
            .filter(|&c| {
                !Self::is_removed_punctuation(c) && c != ':' && c != '\\' && (c as u32) >= 32
            })
            .collect();
        let collapsed = Self::collapse_whitespace(&filtered);
        let trimmed = collapsed.trim();
        let truncated: String = if trimmed.chars().count() > Self::MAX_SHORT_TITLE_LEN {
            trimmed
                .chars()
                .take(Self::MAX_SHORT_TITLE_LEN)
                .collect::<String>()
                .trim()
                .to_string()
        } else {
            trimmed.to_string()
        };
        if truncated.is_empty() || truncated == "." || truncated == ".." {
            "Untitled".to_string()
        } else {
            truncated
        }
    }

    /// Returns `library/{YYYY}_{Author}_{ShortTitle} [{key}]`.
    pub fn folder_rel_path(
        year: Option<i32>,
        first_author_last_name: Option<&str>,
        title: &str,
        key: &str,
    ) -> String {
        format!(
            "library/{}_{}_{} [{}]",
            Self::year_token(year),
            Self::author_token(first_author_last_name),
            Self::short_title(title),
            key
        )
    }

    pub fn sanitize_component(name: &str) -> String {
        let s = Self::replace_slashes(name);
        let filtered: String = s
            .chars()
            .filter(|&c| {
                !Self::is_removed_punctuation(c) && c != ':' && c != '\\' && (c as u32) >= 32
            })
            .collect();
        let collapsed = Self::collapse_whitespace(&filtered);
        let trimmed = collapsed.trim();
        if trimmed.is_empty() || trimmed == "." || trimmed == ".." {
            "Untitled".to_string()
        } else {
            trimmed.chars().take(80).collect()
        }
    }

    /// Normalizes a vault-relative path to POSIX '/' separators and rejects traversal ('..'),
    /// absolute paths, NUL bytes, and Windows drive prefixes.
    pub fn normalize_rel_path(rel: &str) -> crate::error::Result<String> {
        if rel.is_empty() || rel.contains('\0') {
            return Err(crate::error::CoreError::InvalidArgument(
                "invalid relative path".into(),
            ));
        }
        let replaced = rel.replace('\\', "/");
        if replaced.starts_with('/') {
            return Err(crate::error::CoreError::InvalidArgument(format!(
                "path must be relative: {rel}"
            )));
        }
        let bytes = replaced.as_bytes();
        if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
            return Err(crate::error::CoreError::InvalidArgument(format!(
                "drive-qualified path not allowed: {rel}"
            )));
        }
        let mut parts = Vec::new();
        for seg in replaced.split('/') {
            if seg.is_empty() || seg == "." {
                continue;
            }
            if seg == ".." {
                return Err(crate::error::CoreError::InvalidArgument(format!(
                    "path traversal not allowed: {rel}"
                )));
            }
            parts.push(seg);
        }
        if parts.is_empty() {
            return Err(crate::error::CoreError::InvalidArgument(
                "empty relative path".into(),
            ));
        }
        Ok(parts.join("/"))
    }

    /// Safely resolves a normalized POSIX relative path under `root` on any OS.
    pub fn resolve_safe(root: &std::path::Path, rel: &str) -> crate::error::Result<std::path::PathBuf> {
        let norm = Self::normalize_rel_path(rel)?;
        let mut out = root.to_path_buf();
        for seg in norm.split('/') {
            out.push(seg);
        }
        Ok(out)
    }
}
