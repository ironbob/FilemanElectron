//! Prefix and replacement act on the stem. A sequence by itself replaces
//! the whole stem, while combinations append the number after an underscore.
use std::collections::HashMap;
use std::path::Path;

#[derive(Default)]
pub struct RenameRule {
    pub prefix: String,
    pub find: String,
    pub replace: String,
    pub sequence: Option<(i64, i64, u8)>,
}

impl RenameRule {
    pub fn name(&self, file: &str, index: usize) -> String {
        let (stem, suffix) = match file.rfind('.') {
            Some(dot) if dot > 0 => file.split_at(dot),
            _ => (file, ""),
        };
        let mut base = format!("{}{stem}", self.prefix);
        if !self.find.is_empty() {
            base = base.replace(&self.find, &self.replace);
        }
        if let Some((start, step, padding)) = self.sequence {
            let n = i128::from(start) + index as i128 * i128::from(step);
            let digits = n.to_string();
            let zeroes = "0".repeat(usize::from(padding).saturating_sub(digits.len()));
            if self.prefix.is_empty() && self.find.is_empty() {
                base.clear();
            } else {
                base.push('_');
            }
            base.push_str(&zeroes);
            base.push_str(&digits);
        }
        base + suffix
    }
}

/// Mark all members of a collision, including unchanged source files.
/// A conflicting output in a different parent is an independent name.
pub fn rename_conflicts(paths: &[String], names: &[String]) -> Vec<bool> {
    let mut occupied = HashMap::new();
    let mut conflicts = vec![false; paths.len()];
    for (index, path) in paths.iter().enumerate() {
        occupied.insert(path.to_lowercase(), index);
    }
    for (index, (path, name)) in paths.iter().zip(names).enumerate() {
        let target = Path::new(path).with_file_name(name);
        if target == Path::new(path) {
            continue;
        }
        let key = target.to_string_lossy().to_lowercase();
        if let Some(&other) = occupied.get(&key) {
            if other != index {
                conflicts[other] = true;
                conflicts[index] = true;
            }
        } else {
            occupied.insert(key, index);
        }
    }
    conflicts
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn patterns_preserve_extension_and_hidden_names() {
        let mut rule = RenameRule::default();
        assert_eq!(rule.name("a.b.jpg", 0), "a.b.jpg");
        rule.prefix = "相片-".into();
        assert_eq!(rule.name(".gitignore", 0), "相片-.gitignore");
        rule.find = "IMG_".into();
        rule.replace = "DSC-".into();
        rule.sequence = Some((1, 2, 3));
        assert_eq!(rule.name("IMG_001.jpg", 2), "相片-DSC-001_005.jpg");
        let sequence = RenameRule {
            sequence: Some((10, -1, 3)),
            ..Default::default()
        };
        assert_eq!(sequence.name("IMG_002.jpg", 1), "009.jpg");
    }

    #[test]
    fn reports_each_collision_in_one_parent() {
        let paths = ["/a/1.jpg", "/a/2.jpg", "/b/2.jpg"].map(String::from);
        for names in [
            ["2.jpg", "2.jpg", "2.jpg"],
            ["new.jpg", "NEW.jpg", "new.jpg"],
        ] {
            assert_eq!(
                rename_conflicts(&paths, &names.map(String::from)),
                [true, true, false]
            );
        }
        assert_eq!(
            rename_conflicts(&paths, &["1.jpg", "2.jpg", "2.jpg"].map(String::from)),
            [false; 3]
        );
    }
}
