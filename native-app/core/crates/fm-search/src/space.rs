//! Count logical file sizes by first path component. Only directory totals
//! and the largest 200 regular files are retained across directory listings.
use crate::{DirectoryWalker, Skipped};
use fm_adapter::Remote;
use fm_model::{CoreError, FileKind};
use fm_transfer::CancellationToken;
use std::collections::{BinaryHeap, HashMap};

const MAX_ITEMS: usize = 200;

#[derive(Default, Debug, Clone, Copy)]
pub struct Usage {
    pub files: u64,
    pub directories: u64,
    pub bytes: u64,
}

impl Usage {
    fn merge(&mut self, other: Self) {
        self.files += other.files;
        self.directories += other.directories;
        self.bytes = self.bytes.saturating_add(other.bytes);
    }
}

#[derive(Default, Debug)]
pub struct SpaceItem {
    pub name: String,
    pub path: String,
    pub usage: Usage,
    pub others: u64,
}

pub struct SpaceReport {
    pub items: Vec<SpaceItem>,
    pub usage: Usage,
    pub skipped: Skipped,
}

#[derive(Default)]
struct Top {
    // The smallest file, last alphabetically on a tie, is evicted first.
    files: BinaryHeap<(std::cmp::Reverse<u64>, String)>,
    dirs: HashMap<String, Usage>,
    rest: SpaceItem,
    total: Usage,
}

impl Top {
    fn record(&mut self, relative: &str, kind: FileKind, size: u64) {
        let is_dir = kind == FileKind::Dir;
        let usage = Usage {
            files: u64::from(!is_dir),
            directories: u64::from(is_dir),
            bytes: if is_dir { 0 } else { size },
        };
        self.total.merge(usage);
        if let Some((parent, _)) = relative.split_once('/') {
            self.dirs.entry(parent.into()).or_default().merge(usage);
        } else if is_dir {
            self.dirs.entry(relative.into()).or_default().merge(usage);
        } else {
            self.files.push((std::cmp::Reverse(size), relative.into()));
            if self.files.len() > MAX_ITEMS {
                let (std::cmp::Reverse(bytes), _) = self.files.pop().unwrap();
                self.rest.usage.merge(Usage {
                    bytes,
                    files: 1,
                    directories: 0,
                });
                self.rest.others += 1;
            }
        }
    }

    fn finish(mut self, root: &str, skipped: Skipped) -> SpaceReport {
        let files = self
            .files
            .into_iter()
            .map(|(std::cmp::Reverse(bytes), name)| {
                (
                    name,
                    Usage {
                        files: 1,
                        bytes,
                        directories: 0,
                    },
                )
            });
        let mut items = self.dirs.into_iter().chain(files).collect::<Vec<_>>();
        items.sort_unstable_by(|a, b| b.1.bytes.cmp(&a.1.bytes).then_with(|| a.0.cmp(&b.0)));
        for (_, usage) in items.iter().skip(MAX_ITEMS) {
            self.rest.others += 1;
            self.rest.usage.merge(*usage);
        }
        let mut items = items
            .into_iter()
            .take(MAX_ITEMS)
            .map(|(name, usage)| SpaceItem {
                path: format!("{}/{name}", root.trim_end_matches('/')),
                name,
                usage,
                others: 0,
            })
            .collect::<Vec<_>>();
        if self.rest.others > 0 {
            items.push(self.rest);
        }
        SpaceReport {
            items,
            usage: self.total,
            skipped,
        }
    }
}

pub async fn analyze_space(
    io: &dyn Remote,
    root: &str,
    cancel: &CancellationToken,
    mut progress: impl FnMut(Usage, &str),
) -> Result<SpaceReport, CoreError> {
    let mut walk = DirectoryWalker::new(io, root, cancel);
    let mut top = Top::default();
    progress(top.total, root);
    let prefix = format!("{}/", root.trim_end_matches('/'));
    while let Some(entry) = walk.next_entry().await? {
        let relative = entry
            .path
            .strip_prefix(&prefix)
            .ok_or_else(|| CoreError::Protocol {
                detail: "Outside analysis root".into(),
            })?;
        top.record(relative, entry.kind, entry.size);
        progress(top.total, &entry.path);
    }
    Ok(top.finish(root, walk.skipped))
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Tile {
    pub index: usize,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

// Bruls, Huizing and van Wijk. Greedily grow a strip along the
// shorter edge until the worst aspect ratio would increase.
pub fn squarify(values: &[u64], width: f64, height: f64) -> Vec<Tile> {
    let mut tiles = Vec::new();
    if width <= 0.0 || height <= 0.0 || !(width * height).is_finite() {
        return tiles;
    }
    let mut items = values
        .iter()
        .enumerate()
        .filter(|(_, n)| **n > 0)
        .map(|(i, n)| (i, *n as f64))
        .collect::<Vec<_>>();
    items.sort_by(|a, b| b.1.total_cmp(&a.1));
    let mut pending = items.as_slice();
    let (mut x, mut y, mut w, mut h) = (0., 0., width, height);
    while !pending.is_empty() && w > 0. && h > 0. {
        let total = pending.iter().map(|v| v.1).sum::<f64>();
        let side = w.min(h);
        let mut sum = 0.;
        let mut count = 0;
        let mut worst = f64::INFINITY;
        for &(_, weight) in pending {
            let next = sum + weight;
            let thickness = w.max(h) * (next / total);
            let ratio = (side * (pending[0].1 / next) / thickness)
                .max(thickness / (side * (weight / next)));
            if count != 0 && ratio > worst {
                break;
            }
            sum = next;
            worst = ratio;
            count += 1;
        }
        let vertical = w >= h;
        let thickness = w.max(h) * (sum / total);
        let mut cursor = 0.;
        for (i, &(index, weight)) in pending[..count].iter().enumerate() {
            let length = if i + 1 == count {
                side - cursor
            } else {
                side * (weight / sum)
            };
            let tile = if vertical {
                Tile {
                    index,
                    x,
                    y: y + cursor,
                    width: thickness,
                    height: length,
                }
            } else {
                Tile {
                    index,
                    x: x + cursor,
                    y,
                    width: length,
                    height: thickness,
                }
            };
            tiles.push(tile);
            cursor += length;
        }
        if vertical {
            x += thickness;
            w -= thickness;
        } else {
            y += thickness;
            h -= thickness;
        }
        pending = &pending[count..];
    }
    tiles
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn grouped_totals_keep_empty_and_fold_smallest() {
        let mut a = Top::default();
        a.record("nested", FileKind::Dir, 4096);
        a.record("nested/sub", FileKind::Dir, 4096);
        a.record("nested/sub/a", FileKind::File, 1234);
        a.record("empty", FileKind::Dir, 4096);
        for n in 1..=210 {
            a.record(&n.to_string(), FileKind::File, n);
        }
        let report = a.finish("/", Skipped::default());
        assert_eq!(report.items.len(), 201);
        assert_eq!(report.items[0].path, "/nested");
        assert_eq!(report.items[0].usage.directories, 2);
        assert_eq!(report.items[200].others, 12);
        assert_eq!(report.items[200].usage.bytes, 66);
        assert_eq!(report.items[200].usage.directories, 1);
        assert_eq!(report.usage.files, 211);
        assert_eq!(
            report.items.iter().map(|i| i.usage.bytes).sum::<u64>(),
            report.usage.bytes
        );
    }

    #[test]
    fn layout_is_proportional_disjoint_deterministic_and_bounded() {
        for values in [
            vec![5000, 1500, 800, 400, 200, 100],
            vec![1, 10000, 1],
            vec![0, 10],
            (1..=201).rev().collect(),
        ] {
            for (w, h) in [(1000., 600.), (300., 920.), (700., 700.)] {
                let tiles = squarify(&values, w, h);
                assert_eq!(tiles, squarify(&values, w, h));
                assert_eq!(tiles.len(), values.iter().filter(|n| **n != 0).count());
                let total = values.iter().sum::<u64>() as f64;
                for (i, a) in tiles.iter().enumerate() {
                    assert!(
                        a.x >= 0.
                            && a.y >= 0.
                            && a.x + a.width <= w + 1e-7
                            && a.y + a.height <= h + 1e-7
                    );
                    assert!(
                        (a.width * a.height / (w * h) - values[a.index] as f64 / total).abs()
                            < 1e-9
                    );
                    for b in &tiles[..i] {
                        assert!(
                            a.x >= b.x + b.width - 1e-7
                                || b.x >= a.x + a.width - 1e-7
                                || a.y >= b.y + b.height - 1e-7
                                || b.y >= a.y + a.height - 1e-7
                        );
                    }
                }
            }
        }
        assert!(squarify(&[0], 100., 100.).is_empty());
        assert!(squarify(&[1], f64::NAN, 1.).is_empty());
        assert!(squarify(&[3], 0., 200.).is_empty());
    }
}
