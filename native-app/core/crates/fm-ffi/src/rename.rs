use super::*;
use std::path::Path;

#[derive(Clone, uniffi::Record)]
pub struct BatchRenameRule {
    pub prefix: String,
    pub find: String,
    pub replace: String,
    pub start: Option<i64>,
    pub step: i64,
    pub padding: u8,
}

#[derive(uniffi::Record)]
pub struct RenamePreviewItem {
    pub source_path: String,
    pub new_name: String,
    pub conflict: bool,
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn preview_batch_rename(
    paths: Vec<String>,
    rule: BatchRenameRule,
) -> Result<Vec<RenamePreviewItem>, ffi::CoreError> {
    metadata::blocking(move || {
        let names = rename_names(&paths, rule);
        let conflicts = fm_transfer::local::batch_conflicts(&paths, &names);
        Ok(paths
            .into_iter()
            .zip(names)
            .zip(conflicts)
            .map(|((source_path, new_name), conflict)| RenamePreviewItem {
                source_path,
                new_name,
                conflict,
            })
            .collect())
    })
    .await
}

fn rename_names(paths: &[String], rule: BatchRenameRule) -> Vec<String> {
    let pattern = model::rename::RenameRule {
        prefix: rule.prefix,
        find: rule.find,
        replace: rule.replace,
        sequence: rule.start.map(|start| (start, rule.step, rule.padding)),
    };
    let names: Vec<_> = paths
        .iter()
        .enumerate()
        .map(|(idx, file)| {
            let name = Path::new(file)
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or_default();
            pattern.name(name, idx)
        })
        .collect();
    names
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn preview_remote_rename(
    device_id: String,
    paths: Vec<String>,
    rule: BatchRenameRule,
) -> Result<Vec<RenamePreviewItem>, ffi::CoreError> {
    let state = runtime()?;
    let names = rename_names(&paths, rule);
    let targets = remote_ops::rename_plan(&state, &device_id, &paths, &names).await?;
    Ok(paths
        .into_iter()
        .zip(names)
        .zip(targets)
        .map(|((source_path, new_name), target)| RenamePreviewItem {
            source_path,
            new_name,
            conflict: target.is_none(),
        })
        .collect())
}
