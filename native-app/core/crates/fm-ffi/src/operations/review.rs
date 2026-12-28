//! A conflict prompt refers to one set of live sessions and exact destination
//! entries. No new collision can inherit an earlier overwrite decision.
use super::*;
use model::ConflictStrategy;

#[derive(uniffi::Object)]
pub struct TransferReview {
    route: Mutex<Option<remote_ops::Route>>,
    paths: Vec<String>,
    destination: String,
    op: Op,
    conflicts: Vec<String>,
    replaceable: bool,
}

fn invalid() -> ffi::CoreError {
    ffi::CoreError::Protocol {
        detail: "Transfer review expired or invalid".into(),
    }
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn review_transfer(
    source_device_id: String,
    target_device_id: String,
    paths: Vec<String>,
    destination: String,
    moving: bool,
) -> Result<Arc<TransferReview>, ffi::CoreError> {
    if paths.is_empty()
        || (source_device_id == LOCAL_DEVICE_ID && target_device_id == LOCAL_DEVICE_ID)
    {
        return Err(invalid());
    }
    let state = runtime()?;
    let op = if moving { Op::Move } else { Op::Copy };
    let mut route = remote_ops::prepare(
        &state,
        op,
        source_device_id,
        target_device_id,
        &paths,
        Some(&destination),
    )
    .await?;
    let (conflicts, replaceable) = route.review(&destination).await?;
    Ok(Arc::new(TransferReview {
        route: Mutex::new(Some(route)),
        paths,
        destination,
        op,
        conflicts,
        replaceable,
    }))
}

#[uniffi::export(async_runtime = "tokio")]
impl TransferReview {
    pub fn conflicts(&self) -> Vec<String> {
        self.conflicts.clone()
    }
    pub fn can_replace(&self) -> bool {
        self.replaceable
    }

    pub async fn commit(&self, choice: ffi::ConflictStrategy) -> Result<String, ffi::CoreError> {
        let state = runtime()?;
        let strategy: ConflictStrategy = choice.into();
        if strategy == ConflictStrategy::Overwrite && !self.replaceable {
            return Err(invalid());
        }
        let _guard = state.devices.edit.lock().await;
        let mut route = self.route.lock().unwrap().take().ok_or_else(invalid)?;
        route.confirm(&state, &self.destination, strategy)?;
        submit(
            &state,
            self.op,
            Some(self.destination.clone()),
            strategy,
            PreparedPaths {
                cleanup: None,
                remote: Some(route),
                paths: self.paths.clone(),
                identities: vec![],
                destinations: vec![],
                undo_id: None,
                install: None,
                images: None,
                video: None,
                archive_name: None,
                archive_password: None,
            },
        )
    }
}
