//! Navigation and type inference for a bounded JSON preview. Formatting
//! rewrites only whitespace outside strings, preserving duplicate keys,
//! numeric spellings, Unicode escapes and the original member order.
use regex::Regex;
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet, HashSet},
    sync::LazyLock,
};

static TOKEN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
    r#"^\s*(?:\.([A-Za-z_$][a-zA-Z0-9_$]*)|\[([0-9]+|\*)\]|\['([^']*)'\]|\["((?:[^"\\]|\\.)*)"\])\s*"#).unwrap()
});
static IDENTIFIER: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^[A-Za-z_$][a-zA-Z0-9_$]*$").unwrap());

pub fn child<'a>(parent: &'a Value, key: &str) -> Option<&'a Value> {
    if parent.is_array() {
        parent.get(key.parse::<usize>().ok()?)
    } else {
        parent.get(key)
    }
}

pub fn query(root: &Value, path: &str) -> Result<String, &'static str> {
    let path = path.trim();
    let mut rest = if path.is_empty() {
        ""
    } else {
        path.strip_prefix('$').ok_or("Expected $")?
    };
    let mut current = vec![root];
    let mut wildcard = false;
    let mut steps = 0;
    while !rest.is_empty() {
        steps += 1;
        if steps > 128 || rest.len() > 8192 {
            return Err("Path too long");
        }
        let token = TOKEN.captures(rest).ok_or("Invalid JSON path")?;
        rest = &rest[token[0].len()..];
        if token.get(2).is_some_and(|s| s.as_str() == "*") {
            wildcard = true;
            let mut next = Vec::new();
            for value in current {
                next.extend(value.as_array().ok_or("Expected array")?);
            }
            current = next;
        } else {
            let key = if let Some(raw) = token.get(4) {
                serde_json::from_str::<String>(&format!("\"{}\"", raw.as_str()))
                    .map_err(|_| "Invalid key")?
            } else {
                (1..=3)
                    .find_map(|n| token.get(n))
                    .unwrap()
                    .as_str()
                    .to_owned()
            };
            for value in &mut current {
                *value = child(value, &key).ok_or("Key or index not found")?;
            }
        }
    }
    if wildcard {
        serde_json::to_string_pretty(&current)
    } else {
        serde_json::to_string_pretty(current[0])
    }
    .map_err(|_| "Cannot serialize selection")
}

pub fn pretty(source: &str) -> Result<String, &'static str> {
    let mut out = String::with_capacity(source.len());
    if source.starts_with('\u{feff}') {
        out.push('\u{feff}');
    }
    let newline = if source.contains("\r\n") {
        "\r\n"
    } else {
        "\n"
    };
    let mut depth = 0usize;
    let mut quoted = false;
    let mut escaped = false;
    let mut previous = ' ';
    for ch in source.trim_start_matches('\u{feff}').chars() {
        if out.len() > 32 * 1024 * 1024 {
            return Err("Formatted text is too large");
        }
        if quoted {
            out.push(ch);
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == '"' {
                quoted = false;
            }
            continue;
        }
        if matches!(ch, ' ' | '\n' | '\t' | '\r') {
            continue;
        }
        let close = matches!(ch, '}' | ']');
        let open = matches!(previous, '{' | '[');
        if close {
            depth = depth.checked_sub(1).ok_or("Unbalanced JSON")?;
        }
        if close != open || previous == ',' {
            out.push_str(newline);
            for _ in 0..depth {
                out.push_str("  ");
            }
        }
        out.push(ch);
        match ch {
            ':' => out.push(' '),
            '{' | '[' => depth += 1,
            '"' => quoted = true,
            _ => {}
        }
        previous = ch;
    }
    if source.ends_with('\n') {
        out.push_str(newline);
    }
    Ok(out)
}

fn property(key: &str) -> String {
    if IDENTIFIER.is_match(key) {
        key.to_owned()
    } else {
        Value::String(key.to_owned()).to_string()
    }
}
fn suffix(key: &str) -> String {
    let mut word = true;
    let mut name = String::new();
    for ch in key.chars() {
        if !ch.is_ascii_alphanumeric() && ch != '_' && ch != '$' {
            word = true;
            continue;
        }
        name.push(if word { ch.to_ascii_uppercase() } else { ch });
        word = false;
        if name.len() >= 60 {
            break;
        }
    }
    if name.is_empty() {
        "Field".into()
    } else {
        name
    }
}

#[derive(Default)]
struct Schema {
    declared: HashSet<String>,
    blocks: Vec<String>,
}

impl Schema {
    fn object(&mut self, samples: Vec<&Value>, base: &str) -> String {
        let mut name = base.to_owned();
        let mut n = 1;
        while !self.declared.insert(name.clone()) {
            n += 1;
            name = format!("{base}{n}");
        }
        let index = self.blocks.len();
        self.blocks.push(String::new());
        let mut body = format!("interface {name} {{\n");
        let mut fields: BTreeMap<&str, Vec<&Value>> = BTreeMap::new();
        for sample in &samples {
            for (key, value) in sample.as_object().unwrap() {
                fields.entry(key).or_default().push(value);
            }
        }
        for (key, values) in fields {
            let optional = if values.len() < samples.len() {
                "?"
            } else {
                ""
            };
            let ty = self.types(values, &format!("{}{}", name, suffix(key)));
            body += &format!("  {}{optional}: {ty};\n", property(key));
        }
        body.push('}');
        self.blocks[index] = body;
        name
    }

    fn types(&mut self, values: Vec<&Value>, base: &str) -> String {
        let mut types = BTreeSet::<String>::new();
        let mut objects = vec![];
        let mut array = false;
        let mut elements = vec![];
        for value in values {
            let literal = match value {
                Value::String(_) => "string",
                Value::Number(_) => "number",
                Value::Bool(_) => "boolean",
                Value::Null => "null",
                Value::Object(_) => {
                    objects.push(value);
                    continue;
                }
                Value::Array(list) => {
                    array = true;
                    elements.extend(list);
                    continue;
                }
            };
            types.insert(literal.into());
        }
        if !objects.is_empty() {
            types.insert(self.object(objects, base));
        }
        if array {
            let element = self.types(elements, base);
            types.insert(if element.contains(" | ") {
                format!("({element})[]")
            } else {
                format!("{element}[]")
            });
        }
        if types.is_empty() {
            return "unknown".into();
        }
        types.into_iter().collect::<Vec<_>>().join(" | ")
    }
}

pub fn interfaces(root: &Value) -> Option<String> {
    let mut schema = Schema::default();
    let samples = match root {
        Value::Object(_) => vec![root],
        Value::Array(items) => items.iter().filter(|v| v.is_object()).collect(),
        _ => return None,
    };
    if samples.is_empty() {
        return None;
    }
    schema.object(samples, "Root");
    Some(schema.blocks.join("\n\n"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn keys_indices_wildcards_invalid() {
        let value = json!({"k-1":{"items":[{"id":1},{"id":2}]},"*":3});
        assert_eq!(query(&value, "$['k-1'].items[1].id").unwrap(), "2");
        assert_eq!(
            query(&value, "$[\"k-1\"].items[*].id").unwrap(),
            "[\n  1,\n  2\n]"
        );
        assert_eq!(query(&value, "$['*']").unwrap(), "3");
        assert_eq!(query(&value, "").unwrap(), query(&value, "$").unwrap());
        for path in [
            "a.b",
            "$.a[",
            "$$bad",
            "$.absent",
            "$[*]",
            "$['k-1'].items[8]",
            "$['*'].a",
        ] {
            assert!(query(&value, path).is_err(), "{path}");
        }
    }

    #[test]
    fn merged_shapes_arrays_collisions_and_special_keys() {
        let value = json!([{"id":1,"tag":"abc","k-1":4,"user":{"ok":true},"data":[{"n":2}],"user-x":{},"userX":{}},
                          {"id":"2","data":[{"n":null}],"user":{"ok":false}}]);
        let ts = interfaces(&value).unwrap();
        for part in [
            "interface Root {",
            "id: number | string;",
            "tag?: string;",
            "\"k-1\"?: number;",
            "user: RootUser;",
            "interface RootUser {",
            "ok: boolean;",
            "data: RootData[];",
            "n: null | number;",
            "interface RootUserX2 {",
        ] {
            assert!(ts.contains(part), "{part} missing from {ts}");
        }
        assert!(interfaces(&json!(42)).is_none());
    }

    #[test]
    fn whitespace_preserves_lexical_content() {
        let source =
            "\u{feff}{\"z\":1e+09,\"z\":900719925474099312345,\"x\":[{},[],\"a\\\" : , b\"]}\r\n";
        let result = pretty(source).unwrap();
        assert!(
            result.starts_with("\u{feff}{\r\n  \"z\": 1e+09,\r\n  \"z\": 900719925474099312345")
        );
        assert!(result.ends_with("\r\n}\r\n"));
        assert!(result.contains("\"a\\\" : , b\""));
        assert_eq!(result, pretty(&result).unwrap());
    }
}
