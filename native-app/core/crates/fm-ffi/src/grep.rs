//! Content search. Host resolution only applies to the local filesystem.
use super::*;

#[derive(uniffi::Record)]
pub struct ContentQuery {
    pub pattern: String,
    pub is_regex: bool,
    pub case_sensitive: bool,
    pub include: String,
    pub exclude: String,
    pub limit: Option<u32>,
}

#[derive(uniffi::Record)]
pub struct ContentHit {
    pub path: String,
    pub line: u64,
    pub column: u64,
    pub length: u64,
    pub text: String,
    pub highlight_start: u32,
    pub highlight_length: u32,
}

#[derive(uniffi::Record)]
pub struct ContentReport {
    pub matches: u64,
    pub truncated: bool,
    pub binary: u64,
    pub oversized: u64,
    pub skipped: u64,
    pub examples: Vec<String>,
    pub used_ripgrep: bool,
}

#[uniffi::export(callback_interface)]
pub trait ContentObserver: Send + Sync {
    fn on_matches(&self, hits: Vec<ContentHit>);
}

#[uniffi::export(async_runtime = "tokio")]
impl FileToolRun {
    pub async fn search_content(
        &self,
        root: ToolFile,
        query: ContentQuery,
        observer: Box<dyn ContentObserver>,
    ) -> Result<ContentReport, ffi::CoreError> {
        let state = self.state.upgrade().ok_or(ffi::CoreError::Cancelled)?;
        let token = self.run.token();
        let io = tools::reader(&state, &root)?;
        let query = fm_search::GrepQuery {
            pattern: query.pattern,
            is_regex: query.is_regex,
            case_sensitive: query.case_sensitive,
            include: query.include,
            exclude: query.exclude,
            limit: query.limit.map(|v| v as usize),
        };
        let emit = |batch: Vec<fm_search::GrepHit>| {
            observer.on_matches(
                batch
                    .into_iter()
                    .map(|hit| ContentHit {
                        path: hit.path,
                        line: hit.line,
                        column: hit.column,
                        length: hit.length,
                        text: hit.text,
                        highlight_start: hit.highlight_start,
                        highlight_length: hit.highlight_length,
                    })
                    .collect(),
            );
        };
        let rg = (root.device_id == LOCAL_DEVICE_ID)
            .then(|| {
                state
                    .host_bridge
                    .resolve_bundled_tool(ffi::BundledTool::Ripgrep)
            })
            .flatten()
            .map(std::path::PathBuf::from)
            .filter(|path| path.is_absolute() && path.is_file());
        let search = async {
            if let Some(tool) = &rg {
                fm_search::grep_local(tool, &root.path, &query, token, emit).await
            } else {
                fm_search::grep_stream(io.as_ref(), &root.path, &query, token, emit).await
            }
        };
        let result = tokio::select! {
            biased;
            _ = token.cancelled() => return Err(ffi::CoreError::Cancelled),
            _ = state.devices.shutdown.cancelled() => return Err(ffi::CoreError::Cancelled),
            result = search => result?,
        };
        if token.is_cancelled() {
            return Err(ffi::CoreError::Cancelled);
        }
        Ok(ContentReport {
            matches: result.matches as u64,
            truncated: result.truncated,
            binary: result.binary,
            oversized: result.oversized,
            skipped: result.skipped.count,
            examples: result.skipped.examples,
            used_ripgrep: rg.is_some(),
        })
    }
}
