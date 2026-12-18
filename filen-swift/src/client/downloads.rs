use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
pub(crate) struct Downloads {
    tokens: Mutex<HashMap<String, Vec<Arc<CancellationToken>>>>,
}

// A dropped UniFFI future can leave its spawned Tokio task running. Cancel it
// and remove only this registration, even when a retry has reused the UUID.
struct Registration<'a> {
    downloads: &'a Downloads,
    uuid: String,
    token: Arc<CancellationToken>,
    finished: bool,
}

impl Drop for Registration<'_> {
    fn drop(&mut self) {
        let mut tokens = self.downloads.tokens.lock().unwrap();
        if let Some(active) = tokens.get_mut(&self.uuid) {
            active.retain(|other| !Arc::ptr_eq(other, &self.token));
            if active.is_empty() {
                tokens.remove(&self.uuid);
            }
        }
        drop(tokens);
        if !self.finished {
            self.token.cancel();
        }
    }
}

impl Downloads {
    pub(super) async fn track<E, F: Future<Output = Result<Result<(), E>, E>>>(
        &self,
        uuid: String,
        run: impl FnOnce(CancellationToken) -> F,
    ) -> Result<(), E> {
        let token = CancellationToken::new();
        let mut registration = Registration {
            downloads: self,
            uuid,
            token: Arc::new(token.clone()),
            finished: false,
        };
        self.tokens
            .lock()
            .unwrap()
            .entry(registration.uuid.clone())
            .or_default()
            .push(registration.token.clone());
        let result = run(token).await;
        registration.finished = true;
        result?
    }

    pub(super) fn cancel(&self, uuid: &str) {
        let active = self.tokens.lock().unwrap().remove(uuid);
        for token in active.into_iter().flatten() {
            token.cancel();
        }
    }

    pub(super) fn cancel_all(&self) {
        let active = std::mem::take(&mut *self.tokens.lock().unwrap());
        for token in active.into_values().flatten() {
            token.cancel();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::task::{Context, Poll, Waker};
    use tokio::sync::oneshot;

    // Drive the actual registry one poll at a time, with no live client or clock.
    fn poll<T>(mut task: std::pin::Pin<&mut impl Future<Output = T>>) -> Poll<T> {
        task.as_mut().poll(&mut Context::from_waker(Waker::noop()))
    }

    type Outcome = Result<(), &'static str>;

    fn start<'a>(
        downloads: &'a Downloads,
        id: &str,
    ) -> (
        std::pin::Pin<Box<impl Future<Output = Outcome> + 'a>>,
        oneshot::Sender<()>,
        CancellationToken,
    ) {
        let (done, finish) = oneshot::channel();
        let (started, mut token) = oneshot::channel();
        let mut task = Box::pin(
            downloads.track(id.to_owned(), move |registered| async move {
                started.send(registered).unwrap();
                finish.await.unwrap();
                Ok(Ok(()))
            }),
        );
        assert!(poll(task.as_mut()).is_pending());
        (task, done, token.try_recv().unwrap())
    }

    #[test]
    fn dropping_future_cancels_only_its_own_task() {
        let downloads = Downloads::default();
        let (first, _, token) = start(&downloads, "photo");
        let (_second, _, other) = start(&downloads, "photo");
        drop(first);
        assert!(token.is_cancelled());
        assert!(!other.is_cancelled());
        downloads.cancel("photo");
        assert!(other.is_cancelled());
    }

    #[test]
    fn older_completion_does_not_unregister_newer_download() {
        let downloads = Downloads::default();
        let (mut first, done, _) = start(&downloads, "photo");
        let (_second, _, token) = start(&downloads, "photo");
        done.send(()).unwrap();
        assert_eq!(poll(first.as_mut()), Poll::Ready(Ok(())));
        downloads.cancel("photo");
        assert!(token.is_cancelled());
    }

    #[test]
    fn cancelling_by_uuid_reaches_both_overlapping_requests() {
        let downloads = Downloads::default();
        let (_first, _, first) = start(&downloads, "photo");
        let (_second, _, second) = start(&downloads, "photo");
        downloads.cancel("photo");
        assert!(first.is_cancelled() && second.is_cancelled());
    }

    #[test]
    fn cancelled_request_finishing_during_retry_preserves_retry() {
        let downloads = Downloads::default();
        let (mut first, done, old_token) = start(&downloads, "photo");
        downloads.cancel("photo");
        downloads.cancel("photo");
        assert!(old_token.is_cancelled());
        let (_retry, _, retry_token) = start(&downloads, "photo");
        assert!(!retry_token.is_cancelled());
        done.send(()).unwrap();
        assert_eq!(poll(first.as_mut()), Poll::Ready(Ok(())));
        downloads.cancel("photo");
        assert!(retry_token.is_cancelled());
    }

    #[test]
    fn cancel_all_includes_overlapping_downloads_after_another_finishes() {
        let downloads = Downloads::default();
        let (mut finished, done, finished_token) = start(&downloads, "complete");
        let (_a, _, a) = start(&downloads, "photo");
        let (_b, _, b) = start(&downloads, "photo");
        let (_c, _, c) = start(&downloads, "video");
        done.send(()).unwrap();
        assert_eq!(poll(finished.as_mut()), Poll::Ready(Ok(())));
        downloads.cancel_all();
        assert!(!finished_token.is_cancelled());
        assert!(downloads.tokens.lock().unwrap().is_empty());
        assert!(a.is_cancelled() && b.is_cancelled() && c.is_cancelled());
    }

    #[test]
    fn cancelled_and_completed_requests_cleanup_idempotently() {
        let downloads = Downloads::default();
        let (mut task, done, token) = start(&downloads, "photo");
        let (_other, _, other) = start(&downloads, "other");
        downloads.cancel("photo");
        downloads.cancel("photo");
        done.send(()).unwrap();
        assert_eq!(poll(task.as_mut()), Poll::Ready(Ok(())));
        assert!(token.is_cancelled());
        assert!(!other.is_cancelled());
        downloads.cancel_all();
        assert!(other.is_cancelled());
        assert!(downloads.tokens.lock().unwrap().is_empty());
    }

    #[test]
    fn failure_before_streaming_removes_token() {
        let downloads = Downloads::default();
        let mut task = Box::pin(downloads.track("photo".into(), |_| async { Ok(Err("lookup")) }));
        assert_eq!(poll(task.as_mut()), Poll::Ready(Err("lookup")));
        assert!(downloads.tokens.lock().unwrap().is_empty());
    }

    #[test]
    fn task_execution_failure_removes_token() {
        let downloads = Downloads::default();
        let mut task = Box::pin(downloads.track("photo".into(), |_| async { Err("join") }));
        assert_eq!(poll(task.as_mut()), Poll::Ready(Err("join")));
        assert!(downloads.tokens.lock().unwrap().is_empty());
    }

    #[test]
    fn cancel_all_racing_completion_reaches_remaining_transfer() {
        let downloads = Downloads::default();
        let (mut finishing, done, _) = start(&downloads, "finishing");
        let (_pending, _, pending) = start(&downloads, "pending");
        let start_race = std::sync::Barrier::new(2);
        std::thread::scope(|scope| {
            scope.spawn(|| {
                start_race.wait();
                downloads.cancel_all();
            });
            done.send(()).unwrap();
            start_race.wait();
            assert_eq!(poll(finishing.as_mut()), Poll::Ready(Ok(())));
        });
        assert!(pending.is_cancelled());
        assert!(downloads.tokens.lock().unwrap().is_empty());
    }
}
