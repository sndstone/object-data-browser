use crate::{SidecarError, SidecarResult};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::future::{pending, Future};
use std::sync::{Arc, LazyLock, Mutex};
use tokio::sync::watch;
use uuid::Uuid;

static ACTIVE: LazyLock<Mutex<HashMap<String, Arc<TransferStop>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

tokio::task_local! {
    pub static TRANSFER: Arc<TransferStop>;
}

pub struct TransferStop {
    id: String,
    cancel: watch::Sender<bool>,
    latest: Mutex<Value>,
}

impl TransferStop {
    pub async fn cancelled(&self) {
        let mut flag = self.cancel.subscribe();
        let _ = flag.wait_for(|requested| *requested).await;
    }

    fn snapshot(&self, status: &str, message: &str) -> Value {
        let mut job = self.latest.lock().unwrap().clone();
        job["status"] = json!(status);
        job["canCancel"] = json!(false);
        job["outputLines"] = json!([message]);
        job
    }
}

struct Registration(String);

impl Drop for Registration {
    fn drop(&mut self) {
        ACTIVE.lock().unwrap().remove(&self.0);
    }
}

pub fn current() -> Option<Arc<TransferStop>> {
    TRANSFER.try_with(Arc::clone).ok()
}

pub fn id(direction: &str) -> String {
    TRANSFER
        .try_with(|stop| stop.id.clone())
        .unwrap_or_else(|_| format!("{direction}-{}", Uuid::new_v4()))
}

pub fn observe(job: &Value) {
    let _ = TRANSFER.try_with(|stop| *stop.latest.lock().unwrap() = job.clone());
}

pub fn check() -> Result<(), SidecarError> {
    if TRANSFER
        .try_with(|stop| *stop.cancel.borrow())
        .unwrap_or(false)
    {
        return Err(cancelled_error());
    }
    Ok(())
}

pub fn cancelled_error() -> SidecarError {
    SidecarError::new("transfer_cancelled", "Transfer cancelled.")
}

pub async fn signal(stop: Option<&TransferStop>) {
    match stop {
        Some(stop) => stop.cancelled().await,
        None => pending().await,
    }
}

pub async fn interrupt<T>(
    work: impl Future<Output = Result<T, SidecarError>>,
) -> Result<T, SidecarError> {
    let stop = current();
    tokio::select! {
        biased;
        _ = signal(stop.as_deref()) => Err(cancelled_error()),
        result = work => result,
    }
}

pub async fn run(
    direction: &str,
    count: usize,
    emit: fn(&Value),
    work: impl Future<Output = SidecarResult>,
) -> SidecarResult {
    let id = id(direction);
    let label = if direction == "upload" {
        format!("Upload {count} file(s)")
    } else {
        format!("Download {count} object(s)")
    };
    let job = json!({
        "id": id, "label": label, "direction": direction, "itemCount": count,
        "status": "queued", "progress": 0.0, "bytesTransferred": 0,
        "totalBytes": 0, "itemsCompleted": 0, "canCancel": true,
    });
    let stop = Arc::new(TransferStop {
        id: id.clone(),
        cancel: watch::channel(false).0,
        latest: Mutex::new(job.clone()),
    });
    ACTIVE.lock().unwrap().insert(id.clone(), stop.clone());
    let _registration = Registration(id);
    emit(&job);
    match TRANSFER.scope(stop.clone(), work).await {
        Err(error) if error.code == "transfer_cancelled" => Ok(stop.snapshot(
            "cancelled",
            "Transfer cancelled. Completed items are retained.",
        )),
        Err(error) if error.code == "transfer_cleanup_unknown" => {
            Ok(stop.snapshot("unknown", &error.message))
        }
        result => result,
    }
}

pub fn request(params: &Value) -> SidecarResult {
    let stop = params["jobId"]
        .as_str()
        .and_then(|id| ACTIVE.lock().unwrap().get(id).cloned());
    let Some(stop) = stop else {
        return Err(SidecarError::new(
            "invalid_config",
            "This transfer is no longer active.",
        ));
    };
    stop.cancel.send_replace(true);
    Ok(stop.snapshot(
        "cancelling",
        "Stopping transfer and cleaning up partial work.",
    ))
}
