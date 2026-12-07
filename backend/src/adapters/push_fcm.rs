//! Ghép OAuth của workload với một HTTP v1 send trong deadline của attempt đã commit.

use std::{future::Future, time::Duration};

use chrono::{DateTime, Utc};
use iot_application::push_dispatch::{DispatchObservation, PushHint, PushTransport};
use iot_domain::{
    identity::SecretString,
    push_delivery::{PushObservation, remaining_push_ttl},
};
use tokio::time::{Instant, timeout_at};

use super::push_observation::{classify_fcm_response, fcm_request_body};

/// Cận 10 giây của FEAT046 cho cả bước lấy OAuth và gửi; ngắn hơn lease 30 giây.
const ATTEMPT_TIMEOUT: Duration = Duration::from_secs(10);
const MESSAGING_SCOPE: &str = "https://www.googleapis.com/auth/firebase.messaging";

pub trait FcmWorkloadIdentity: Sync {
    /// Cấp bearer ngắn hạn đúng scope từ identity triển khai đã xác minh; thiếu identity trả None.
    fn access_token(&self, scope: &str) -> impl Future<Output = Option<SecretString>> + Send;
}

/// Response giới hạn ở status, tối đa 4 KiB body và header Retry-After đơn để phân loại.
pub struct FcmHttpResponse {
    pub status: u16,
    pub body: Vec<u8>,
    pub retry_after: Option<String>,
}

pub trait FcmHttpClient: Sync {
    /**
     * POST JSON một lần đến URL cố định, xác minh TLS và không follow redirect hoặc retry.
     * Input: endpoint do adapter dựng, bearer từ identity và body nhạy cảm chỉ dùng trong request.
     * Output: response đã giới hạn ở lúc đọc, hoặc None khi không xác định được kết quả transport.
     */
    fn post_once(
        &self,
        endpoint: &str,
        bearer: &SecretString,
        body: &SecretString,
    ) -> impl Future<Output = Option<FcmHttpResponse>> + Send;
}

/// Transport chỉ nhận project từ composition, không đọc cấu hình hay tự chọn credential.
pub struct FcmTransport<Identity, Http> {
    project: String,
    endpoint: String,
    identity: Identity,
    http: Http,
}

impl<Identity: FcmWorkloadIdentity, Http: FcmHttpClient> FcmTransport<Identity, Http> {
    /**
     * Dựng endpoint Google từ ID project được cấu hình và hai port do deployment cấp.
     * Input: project là Google Cloud project ID, identity cấp OAuth và http thực hiện một POST.
     * Output: adapter dùng đúng HTTPS origin FCM, hoặc None nếu ID không hợp lệ.
     */
    pub fn new(project: String, identity: Identity, http: Http) -> Option<Self> {
        if !(6..=30).contains(&project.len())
            || !project.starts_with(|value: char| value.is_ascii_lowercase())
            || project.ends_with('-')
            || !project
                .bytes()
                .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
        {
            return None;
        }
        let endpoint = format!("https://fcm.googleapis.com/v1/projects/{project}/messages:send");
        Some(Self {
            project,
            endpoint,
            identity,
            http,
        })
    }
}

impl<Identity: FcmWorkloadIdentity, Http: FcmHttpClient> PushTransport
    for FcmTransport<Identity, Http>
{
    /**
     * Lấy bearer rồi gửi một lần trong cùng deadline; chỉ ledger quyết định lịch thử lại.
     * Input: token của installation, hint tối thiểu và mốc hết hạn gốc của delivery.
     * Output: observation hữu hạn, không chứa bearer hoặc response thô.
     */
    async fn send(
        &self,
        token: &SecretString,
        hint: &PushHint,
        expires_at: DateTime<Utc>,
    ) -> DispatchObservation {
        let started = Instant::now();
        let deadline = started + ATTEMPT_TIMEOUT;
        let bearer = timeout_at(deadline, self.identity.access_token(MESSAGING_SCOPE))
            .await
            .ok()
            .flatten();
        let Some(bearer) = bearer.filter(|value| !value.expose().is_empty()) else {
            return local_observation(PushObservation::ProviderConfiguration, started);
        };
        // Thời gian chờ OAuth không được cấp lại cho TTL. Không chạm mạng nếu còn dưới một giây.
        let Some(ttl) = remaining_push_ttl(Utc::now(), expires_at) else {
            return local_observation(PushObservation::ExpiredBeforeSend, started);
        };
        if Instant::now() >= deadline {
            return local_observation(PushObservation::ProviderConfiguration, started);
        }
        let Some(body) = fcm_request_body(token, hint, ttl) else {
            return local_observation(PushObservation::InvalidPayload, started);
        };
        let response = timeout_at(
            deadline,
            self.http.post_once(&self.endpoint, &bearer, &body),
        )
        .await
        .ok()
        .flatten();
        match response {
            Some(response) => classify_fcm_response(
                &self.project,
                response.status,
                &response.body,
                response.retry_after.as_deref(),
                Utc::now(),
                latency_ms(started),
            ),
            // Timeout sau khi bắt đầu POST không chứng minh provider chưa nhận request.
            None => local_observation(PushObservation::Unknown, started),
        }
    }
}

/// Chiếu lỗi nội bộ không có HTTP status, giữ latency theo đồng hồ đơn điệu.
fn local_observation(result: PushObservation, started: Instant) -> DispatchObservation {
    DispatchObservation {
        result,
        http_status: None,
        retry_after: None,
        latency_ms: Some(latency_ms(started)),
    }
}

/// Tính mili giây cho diagnostic, bão hòa nếu tiến trình bị treo lâu hơn miền lưu trữ.
fn latency_ms(started: Instant) -> u32 {
    u32::try_from(started.elapsed().as_millis()).unwrap_or(u32::MAX)
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};

    use chrono::TimeDelta;
    use iot_application::notifications::NotificationTarget;
    use serde_json::{Value, json};
    use uuid::Uuid;

    use super::*;

    struct Identity(bool);

    impl FcmWorkloadIdentity for Identity {
        /// Chỉ phát token synthetic khi double mô phỏng workload identity hợp lệ.
        async fn access_token(&self, scope: &str) -> Option<SecretString> {
            assert_eq!(scope, "https://www.googleapis.com/auth/firebase.messaging");
            self.0.then(|| SecretString::new("fixture-bearer".into()))
        }
    }

    struct Http {
        status: Option<u16>,
        calls: AtomicUsize,
        notification: Uuid,
        workspace: Uuid,
    }

    impl FcmHttpClient for &Http {
        /// Kiểm endpoint cố định và request tối thiểu, rồi trả observation synthetic đã chọn.
        async fn post_once(
            &self,
            endpoint: &str,
            bearer: &SecretString,
            body: &SecretString,
        ) -> Option<FcmHttpResponse> {
            self.calls.fetch_add(1, Ordering::Relaxed);
            assert_eq!(
                endpoint,
                "https://fcm.googleapis.com/v1/projects/fixture-project/messages:send"
            );
            assert!(bearer.expose() == "fixture-bearer");
            let wire: Value = serde_json::from_str(body.expose()).unwrap();
            assert_eq!(
                wire["message"]["data"],
                json!({
                    "schemaVersion":"1", "workspaceId":self.workspace,
                    "notificationId":self.notification, "routeType":"EVENT"
                })
            );
            assert_eq!(
                wire["message"]["android"]["notification"]["tag"],
                self.notification.to_string()
            );
            let ttl = wire["message"]["android"]["ttl"]
                .as_str()
                .unwrap()
                .strip_suffix('s')
                .unwrap()
                .parse::<u32>()
                .unwrap();
            assert!((1..=60).contains(&ttl));
            self.status.map(|status| FcmHttpResponse {
                status,
                body: br#"{"name":"projects/fixture-project/messages/synthetic"}"#.to_vec(),
                retry_after: Some("120".into()),
            })
        }
    }

    /// Kiểm zero POST khi thiếu OAuth/TTL, rồi đúng một POST cho 200, 401, 429 và response mất.
    #[tokio::test]
    async fn dispatches_at_most_one_post_per_attempt() {
        let hint = PushHint {
            workspace_id: Uuid::new_v4(),
            notification_id: Uuid::new_v4(),
            target: NotificationTarget::Event(Uuid::new_v4()),
        };
        let token = SecretString::new("fixture-device-token".into());
        for (identity, ttl, status, expected, calls) in [
            (
                false,
                60,
                Some(200),
                PushObservation::ProviderConfiguration,
                0,
            ),
            (true, 0, Some(200), PushObservation::ExpiredBeforeSend, 0),
            (true, 60, Some(200), PushObservation::Accepted, 1),
            (
                true,
                60,
                Some(401),
                PushObservation::ProviderConfiguration,
                1,
            ),
            (true, 60, Some(429), PushObservation::Quota, 1),
            (true, 60, None, PushObservation::Unknown, 1),
        ] {
            let http = Http {
                status,
                calls: AtomicUsize::new(0),
                notification: hint.notification_id,
                workspace: hint.workspace_id,
            };
            for project in [
                "",
                "fixture/other",
                "https://other.example",
                "fixture?x",
                "Fixture",
            ] {
                assert!(FcmTransport::new(project.into(), Identity(identity), &http).is_none());
            }
            let transport =
                FcmTransport::new("fixture-project".into(), Identity(identity), &http).unwrap();
            let observation = transport
                .send(&token, &hint, Utc::now() + TimeDelta::seconds(ttl))
                .await;
            assert_eq!(observation.result, expected);
            assert_eq!(http.calls.load(Ordering::Relaxed), calls);
            if expected == PushObservation::Quota {
                assert!(observation.retry_after.is_some());
            }
        }
    }
}
