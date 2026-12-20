use crate::error::{CoreError, Result};
use serde_json::{Map, Value};

/// Zotero/Quillore `annotationSortIndex`: `PPPPP|OOOOOO|TTTTT`.
/// `top` is `floor(pageHeight - max(y2) + 0.5)`, matching JavaScript `Math.round`.
pub struct AnnotationSortIndex;

impl AnnotationSortIndex {
    pub fn make(page_index: i32, text_offset: i32, top: i32) -> String {
        let p = page_index.clamp(0, 99_999);
        let o = text_offset.clamp(0, 999_999);
        let t = top.clamp(0, 99_999);
        format!("{p:05}|{o:06}|{t:05}")
    }

    pub fn top(page_height: f64, rects: &[[f64; 4]]) -> i32 {
        let max_y = rects
            .iter()
            .map(|r| r[3])
            .fold(f64::NEG_INFINITY, f64::max);
        let max_y = if max_y.is_finite() { max_y } else { 0.0 };
        Self::js_round(page_height - max_y)
    }

    /// Half toward +infinity, matching JavaScript `Math.round` (`floor(x + 0.5)`).
    pub fn js_round(value: f64) -> i32 {
        if !value.is_finite() {
            return 0;
        }
        (value + 0.5).floor() as i32
    }
}

/// PDF annotation geometry normalization & derived [0,1] top-left view.
/// Stored rects are PDF user-space points `[x1, y1, x2, y2]` with bottom-left origin,
/// rounded to 3 decimals (nearest, ties away from zero).
pub struct AnnotationGeometry;

impl AnnotationGeometry {
    pub const DEFAULT_COLOR: &'static str = "#ffd400";
    pub const NOTE_SIZE: f64 = 22.0;

    pub fn is_allowed_type(kind: &str) -> bool {
        matches!(kind, "highlight" | "underline" | "note" | "image")
    }

    pub fn normalize_color(raw: Option<&str>) -> String {
        let trimmed = raw.unwrap_or("").trim().to_ascii_lowercase();
        if trimmed.is_empty() {
            return Self::DEFAULT_COLOR.to_string();
        }
        let hex = trimmed.strip_prefix('#').unwrap_or(&trimmed);
        if hex.len() == 6 && hex.chars().all(|c| c.is_ascii_hexdigit()) {
            format!("#{hex}")
        } else {
            Self::DEFAULT_COLOR.to_string()
        }
    }

    /// Round to 3 decimal places, nearest, ties away from zero (matches Swift `Double.rounded()`).
    pub fn round3(value: f64) -> f64 {
        (value * 1000.0).round() / 1000.0
    }

    /// Round to 6 decimal places for the derived [0,1] view.
    pub fn round6(value: f64) -> f64 {
        (value * 1_000_000.0).round() / 1_000_000.0
    }

    pub fn normalize_rects(
        rects: &[[f64; 4]],
        annotation_type: &str,
        page_height: Option<f64>,
    ) -> Vec<[f64; 4]> {
        let mut cleaned: Vec<[f64; 4]> = Vec::new();
        for row in rects {
            let (mut x1, mut y1, mut x2, mut y2) = (row[0], row[1], row[2], row[3]);
            if x1 > x2 {
                std::mem::swap(&mut x1, &mut x2);
            }
            if y1 > y2 {
                std::mem::swap(&mut y1, &mut y2);
            }
            if (x2 - x1) > 0.0 && (y2 - y1) > 0.0 {
                cleaned.push([
                    Self::round3(x1),
                    Self::round3(y1),
                    Self::round3(x2),
                    Self::round3(y2),
                ]);
            }
        }
        if annotation_type == "note" && cleaned.is_empty() {
            let top = page_height.unwrap_or(Self::NOTE_SIZE);
            let y2 = Self::round3(top);
            let y1 = Self::round3((top - Self::NOTE_SIZE).max(0.0));
            cleaned.push([0.0, y1, Self::NOTE_SIZE, y2]);
        }
        cleaned
    }

    /// Converts stored PDF-point rects (bottom-left origin) to normalized [0,1] rects (top-left origin).
    pub fn to_unit_rects_top_left(
        rects: &[[f64; 4]],
        page_width: f64,
        page_height: f64,
    ) -> Result<Vec<[f64; 4]>> {
        if page_width <= 0.0 || page_height <= 0.0 {
            return Err(CoreError::InvalidArgument(
                "page dimensions must be positive".into(),
            ));
        }
        Ok(rects
            .iter()
            .map(|r| {
                [
                    Self::round6(r[0] / page_width),
                    Self::round6((page_height - r[3]) / page_height),
                    Self::round6(r[2] / page_width),
                    Self::round6((page_height - r[1]) / page_height),
                ]
            })
            .collect())
    }

    /// Converts normalized [0,1] top-left rects back to stored PDF-point rects (bottom-left origin), rounded to 3 decimals.
    pub fn from_unit_rects_top_left(
        unit_rects: &[[f64; 4]],
        page_width: f64,
        page_height: f64,
    ) -> Result<Vec<[f64; 4]>> {
        if page_width <= 0.0 || page_height <= 0.0 {
            return Err(CoreError::InvalidArgument(
                "page dimensions must be positive".into(),
            ));
        }
        Ok(unit_rects
            .iter()
            .map(|u| {
                let x1 = u[0] * page_width;
                let x2 = u[2] * page_width;
                let y2 = page_height - u[1] * page_height;
                let y1 = page_height - u[3] * page_height;
                [
                    Self::round3(x1),
                    Self::round3(y1),
                    Self::round3(x2),
                    Self::round3(y2),
                ]
            })
            .collect())
    }

    /// Compact sorted-key JSON matching `StableJSON` for `position_json`.
    pub fn position_json(page_index: i32, rects: &[[f64; 4]], page_label: &str) -> Result<String> {
        let mut obj = Map::new();
        obj.insert("pageIndex".to_string(), Value::from(page_index));
        obj.insert("pageLabel".to_string(), Value::from(page_label));
        let rects_val: Vec<Value> = rects
            .iter()
            .map(|r| {
                Value::Array(
                    r.iter()
                        .map(|&v| {
                            if v.fract() == 0.0 && v.is_finite() {
                                Value::from(v as i64)
                            } else {
                                Value::from(v)
                            }
                        })
                        .collect(),
                )
            })
            .collect();
        obj.insert("rects".to_string(), Value::Array(rects_val));
        Ok(serde_json::to_string(&Value::Object(obj))?)
    }

    pub fn parse_position(text: &str) -> (Option<i32>, Vec<[f64; 4]>, Option<String>) {
        let Ok(val) = serde_json::from_str::<Value>(text) else {
            return (None, Vec::new(), None);
        };
        if let Some(inner) = val.as_str() {
            return Self::parse_position(inner);
        }
        let Some(obj) = val.as_object() else {
            return (None, Vec::new(), None);
        };
        let page = obj
            .get("pageIndex")
            .and_then(|v| v.as_i64())
            .map(|v| v as i32);
        let label = obj
            .get("pageLabel")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());
        let mut rects = Vec::new();
        if let Some(arr) = obj.get("rects").and_then(|v| v.as_array()) {
            for row in arr {
                if let Some(nums) = row.as_array() {
                    if nums.len() >= 4 {
                        if let (Some(x1), Some(y1), Some(x2), Some(y2)) = (
                            nums[0].as_f64(),
                            nums[1].as_f64(),
                            nums[2].as_f64(),
                            nums[3].as_f64(),
                        ) {
                            rects.push([x1, y1, x2, y2]);
                        }
                    }
                }
            }
        }
        (page, rects, label)
    }
}
