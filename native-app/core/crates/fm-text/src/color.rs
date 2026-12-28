//! Fileman v1 scheme validation and ordered highlighting. Coordinates are
//! half-open UTF-16 ranges, as used by both AppKit and the Electron baseline.
use crate::filter::pattern;
use regex::Regex;
use serde_json::Value;
use std::collections::BTreeMap;

const PALETTE: [&str; 9] = [
    "red", "orange", "yellow", "green", "cyan", "blue", "purple", "pink", "gray",
];
struct Rule {
    re: Regex,
    color: String,
}
pub struct Scheme {
    pub name: String,
    line: Vec<Rule>,
    fragments: Vec<Rule>,
}
#[derive(Debug, PartialEq)]
pub struct Fragment {
    pub start: u32,
    pub end: u32,
    pub key: String,
}
#[derive(Debug, PartialEq)]
pub struct Highlights {
    pub line: Option<String>,
    pub fragments: Vec<Fragment>,
}
impl Scheme {
    pub fn parse(json: &str) -> Result<Self, String> {
        if json.len() > 256 * 1024 {
            return Err("Scheme exceeds 256 KiB".into());
        }
        let data: Value = serde_json::from_str(json).map_err(|e| e.to_string())?;
        if data["type"] != "fileman-color-scheme" || data["version"] != 1 {
            return Err("Expected Fileman color scheme v1".into());
        }
        let name = data["name"].as_str().unwrap_or("").trim();
        if name.is_empty() {
            return Err("Scheme name is required".into());
        }
        let rules = data["rules"].as_array().ok_or("Missing rules")?;
        if !(1..=128).contains(&rules.len()) {
            return Err("Expected 1–128 rules".into());
        }
        let mut result = Scheme {
            name: name.into(),
            line: vec![],
            fragments: vec![],
        };
        for (index, rule) in rules.iter().enumerate() {
            let fail = |reason: &str| format!("Rule {}: {reason}", index + 1);
            let field = |key: &str| {
                rule[key]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .ok_or_else(|| fail(key))
            };
            let color = field("colorKey")?;
            if !PALETTE.contains(&color) {
                return Err(fail("Unknown color"));
            }
            let name = match field("matchType")? {
                "word" => "word",
                "equals" => "EQ",
                "regex" => "reg",
                "contains" => "co",
                _ => return Err(fail("Unknown match type")),
            };
            let compiled = Rule {
                re: pattern(name, field("value")?).map_err(|e| fail(&e))?,
                color: color.into(),
            };
            match field("scope")? {
                "line" => result.line.push(compiled),
                "fragment" => result.fragments.push(compiled),
                _ => return Err(fail("Unknown scope")),
            }
        }
        Ok(result)
    }

    pub fn matches(&self, text: &str) -> bool {
        self.line.iter().any(|r| r.re.is_match(text))
            || self
                .fragments
                .iter()
                .any(|r| r.re.find_iter(text).any(|m| !m.is_empty()))
    }

    pub fn highlights(&self, text: &str) -> Highlights {
        let line = self
            .line
            .iter()
            .find(|rule| rule.re.is_match(text))
            .map(|r| r.color.clone());
        let mut claimed = BTreeMap::new();
        'rules: for rule in &self.fragments {
            for m in rule.re.find_iter(text).filter(|m| !m.is_empty()) {
                if claimed
                    .range(..m.end())
                    .next_back()
                    .is_some_and(|(_, (end, _))| *end > m.start())
                {
                    continue;
                }
                claimed.insert(m.start(), (m.end(), rule.color.as_str()));
                if claimed.len() >= 4096 {
                    break 'rules;
                }
            }
        }
        let mut fragments = Vec::with_capacity(claimed.len());
        let (mut cursor, mut offset) = (0, 0);
        for (a, (b, key)) in claimed {
            let start = offset + text[cursor..a].encode_utf16().count() as u32;
            let end = start + text[a..b].encode_utf16().count() as u32;
            fragments.push(Fragment {
                start,
                end,
                key: key.into(),
            });
            cursor = b;
            offset = end;
        }
        Highlights { line, fragments }
    }
}
