use fm_text::{color::*, filter::*};
use serde_json::{json, Value};

fn reference() -> Value {
    serde_json::from_str(include_str!("fixtures/log-analysis.json")).unwrap()
}
fn document(raw: &Value) -> LogDocument {
    LogDocument::new(
        raw["lines"]
            .as_array()
            .unwrap()
            .iter()
            .map(|l| l.as_str().unwrap())
            .collect::<Vec<_>>()
            .join("\r\n"),
    )
    .unwrap()
}
#[test]
fn expression_equivalence() {
    let fixture = reference();
    let doc = document(&fixture);
    let levels = serde_json::from_value(fixture["levels"].clone()).unwrap();
    for case in fixture["filters"].as_array().unwrap() {
        let expr = Expression::parse(case["expression"].as_str().unwrap(), &levels).unwrap();
        let Selection::Filtered { rows, hits } =
            doc.filter(&expr, Context::default(), || false).unwrap()
        else {
            panic!()
        };
        assert_eq!(case["matches"], json!(rows), "{case}");
        assert_eq!(hits as usize, rows.len());
    }
    for invalid in fixture["invalid"].as_array().unwrap() {
        assert!(
            Expression::parse(invalid.as_str().unwrap(), &levels).is_err(),
            "{invalid}"
        );
    }
}
#[test]
fn source_number_context_and_inversion() {
    let fixture = reference();
    let doc = document(&fixture);
    let expr = Expression::parse("level(error)", &Vocabulary::new()).unwrap();
    for case in fixture["context"].as_array().unwrap() {
        let options = &case["options"];
        let context = Context {
            invert: options["invert"].as_bool().unwrap(),
            before: options["contextBefore"].as_u64().unwrap() as u32,
            after: options["contextAfter"].as_u64().unwrap() as u32,
        };
        let Selection::Filtered { rows, hits } = doc.filter(&expr, context, || false).unwrap()
        else {
            panic!()
        };
        assert_eq!(case["visible"], json!(rows));
        assert_eq!(hits as usize, rows.iter().filter(|&&v| v > 0).count());
    }
}
#[test]
fn scheme_priority_and_utf16() {
    let fixture = reference();
    for case in fixture["schemes"].as_array().unwrap() {
        let scheme = Scheme::parse(&case["scheme"].to_string()).unwrap();
        let mut colors = vec![];
        for text in fixture["lines"].as_array().unwrap() {
            let h = scheme.highlights(text.as_str().unwrap());
            let fragments=h.fragments.iter().map(|f|json!({"start":f.start,"end":f.end,"className":format!("fma-hl-frag-{}",f.key)})).collect::<Vec<_>>();
            colors.push(json!({"lineClass":h.line.map(|s|format!("fma-hl-line-{s}")),"fragments":fragments}));
        }
        assert_eq!(case["colors"], json!(colors));
        for (key, bad) in [("colorKey", "bad"), ("scope", "bad"), ("value", "")] {
            let mut broken = case["scheme"].clone();
            broken["rules"][0][key] = json!(bad);
            assert!(Scheme::parse(&broken.to_string()).is_err());
        }
    }
}
#[test]
fn cancellation_bounds_and_positions() {
    let doc = LogDocument::new("a\n".repeat(9_000)).unwrap();
    assert_eq!(doc.count(), 9_001);
    assert_eq!(doc.reader().line(9_001).unwrap(), "");
    assert!(doc.reader().line(0).is_err());
    let mut times = 0;
    let expr = |s: &str| Expression::parse(s, &Vocabulary::new());
    assert!(doc
        .filter(&expr("co(a)").unwrap(), Context::default(), || {
            times += 1;
            times > 2
        })
        .is_err());
    assert!(matches!(
        doc.filter(&expr("").unwrap(), Context::default(), || false),
        Ok(Selection::All)
    ));
    assert!(expr(&"not ".repeat(4096)).is_err());
    assert_eq!(expr("co(😊) and reg([)").unwrap_err().position, 15);
}

#[test]
#[ignore = "manual 50 MiB release benchmark"]
fn filter_50_mib() {
    let line = "2026-12-23 09:00:00 [INFO] read file safely /tmp/report.txt\n";
    let n = 50 * 1024 * 1024 / line.len() + 1;
    let mut text = String::with_capacity(n * line.len());
    for i in 0..n {
        if i % 100 == 0 {
            text.push_str(&line.replace("INFO", "ERROR"))
        } else {
            text.push_str(line)
        }
    }
    let start = std::time::Instant::now();
    let doc = LogDocument::new(text).unwrap();
    println!("index {:?}, rows {}", start.elapsed(), doc.count());
    for expr in [
        "co(error)",
        "level(error) and not co(debug)",
        "lines(100-1200)",
    ] {
        let query = Expression::parse(expr, &Vocabulary::new()).unwrap();
        let start = std::time::Instant::now();
        let Selection::Filtered { hits, .. } =
            doc.filter(&query, Context::default(), || false).unwrap()
        else {
            panic!()
        };
        println!("filter {expr} {:?}, hits {hits}", start.elapsed());
        assert_eq!(
            hits as usize,
            if expr.starts_with("lines") {
                1101
            } else {
                n.div_ceil(100)
            }
        );
    }
}

#[test]
fn windowed_snapshot_and_encoding_boundaries() {
    let window = 256 * 1024;
    let utf8 = format!(
        "\u{feff}{}😀\r\n{}last",
        "x".repeat(window - 4),
        "文\n".repeat(1_100_000)
    );
    let doc = LogDocument::read(utf8.as_bytes(), utf8.len(), || false).unwrap();
    let mut reader = doc.reader();
    assert_eq!(reader.line(doc.count()).unwrap(), "last");
    assert_eq!(reader.line(1).unwrap(), &utf8[3..window + 3]);
    assert_eq!(reader.line(doc.count() - 1).unwrap(), "文");
    let expr = Expression::parse("co(last)", &Vocabulary::new()).unwrap();
    assert!(matches!(
        doc.filter(&expr, Context::default(), || false).unwrap(),
        Selection::Filtered { hits: 1, .. }
    ));
    let utf16 = format!("\u{feff}{}😀\nfinal", "a".repeat(window / 2 - 2));
    for encode in [u16::to_be_bytes, u16::to_le_bytes] {
        let bytes: Vec<_> = utf16.encode_utf16().flat_map(encode).collect();
        let doc = LogDocument::read(bytes.as_slice(), bytes.len(), || false).unwrap();
        assert!(doc.reader().line(1).unwrap().ends_with('😀'));
        assert_eq!(doc.reader().line(2).unwrap(), "final");
    }
    assert!(LogDocument::read(&[0xff, 0xfe, 1][..], 3, || false).is_err());
    assert!(LogDocument::read(&[0xF0, 0x9F][..], 2, || false).is_err());
    assert!(LogDocument::read(&[1][..], 1, || true).is_err());
}
