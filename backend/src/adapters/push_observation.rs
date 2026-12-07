//! Phân loại FCM response đã giới hạn, không gọi mạng và không giữ nội dung provider.

use chrono::{DateTime, NaiveDateTime, TimeDelta, Utc};
use iot_application::{
    notifications::NotificationTarget,
    push_dispatch::{DispatchObservation, PushHint},
};
use iot_domain::{identity::SecretString, push_delivery::PushObservation};
use serde_json::{Value, json};

/// Tạo đúng bốn string fields từ target server; không gửi resource ID, actor hoặc private text.
#[must_use]
pub fn push_hint_wire(hint: &PushHint) -> Value {
    let route = match hint.target {
        NotificationTarget::Event(_) => "EVENT",
        NotificationTarget::Device(_) => "DEVICE",
        NotificationTarget::Execution(_) => "EXECUTION",
        NotificationTarget::PushTest(_) => "NOTIFICATION",
    };
    json!({
        "schemaVersion":"1","notificationId":hint.notification_id.to_string(),
        "workspaceId":hint.workspace_id.to_string(),"routeType":route
    })
}

/**
 * Tạo body HTTP v1 từ intent đã authorize, với nội dung chung và tag ổn định theo Notification.
 * Input: token hiện hành từ vault, hint đã derive từ ledger và TTL còn lại tính bằng giây.
 * Output: body nhạy cảm chỉ dùng ở biên transport; None nếu token rỗng hoặc TTL ngoài phạm vi.
 */
#[must_use]
pub fn fcm_request_body(
    token: &SecretString,
    hint: &PushHint,
    ttl_seconds: u32,
) -> Option<SecretString> {
    if token.expose().is_empty() || !(1..=3600).contains(&ttl_seconds) {
        return None;
    }
    // Serialize token qua reference để không tạo bản sao rõ trong cây JSON trước khi gửi.
    #[derive(serde::Serialize)]
    struct Message<'a> {
        token: &'a str,
        data: Value,
        android: Value,
    }
    #[derive(serde::Serialize)]
    struct Request<'a> {
        message: Message<'a>,
    }
    let request = Request {
        message: Message {
            token: token.expose(),
            data: push_hint_wire(hint),
            android: json!({
                "ttl": format!("{ttl_seconds}s"),
                "notification": {
                    "title": "Có cập nhật từ hệ thống IoT",
                    "body": "Mở ứng dụng để xem",
                    "tag": hint.notification_id.to_string(),
                }
            }),
        },
    };
    serde_json::to_string(&request).ok().map(SecretString::new)
}

/**
 * Đọc HTTP status và structured FCM response để chọn duy nhất observation hữu hạn.
 * Input: project đã được triển khai cấp, status/bounded_body từ response, retry_after nguyên bản,
 * observed_at là clock UTC khi quan sát response và latency_ms là thời gian đo.
 * Output: observation giữ metadata an toàn, 404 chỉ invalid token khi có typed FcmError.UNREGISTERED.
 */
#[must_use]
pub fn classify_fcm_response(
    project: &str,
    status: u16,
    bounded_body: &[u8],
    retry_after: Option<&str>,
    observed_at: DateTime<Utc>,
    latency_ms: u32,
) -> DispatchObservation {
    let body = (bounded_body.len() <= 4096)
        .then(|| serde_json::from_slice::<Value>(bounded_body).ok())
        .flatten();
    let error = body.as_ref().and_then(|value| value.get("error"));
    let typed = error
        .and_then(|value| value.get("details"))
        .and_then(Value::as_array)
        .and_then(|details| {
            details.iter().find(|entry| {
                entry.get("@type").and_then(Value::as_str)
                    == Some("type.googleapis.com/google.firebase.fcm.v1.FcmError")
            })
        })
        .and_then(|entry| entry.get("errorCode"))
        .and_then(Value::as_str);
    let result = match (status, typed) {
        (200, _)
            if body
                .as_ref()
                .and_then(|value| value.get("name"))
                .and_then(Value::as_str)
                .is_some_and(|value| valid_message_name(project, value)) =>
        {
            PushObservation::Accepted
        }
        // Khi phản hồi 200 thiếu receipt hợp lệ, request vẫn có thể đã được FCM nhận.
        (200, _) => PushObservation::Unknown,
        (404, Some("UNREGISTERED")) => PushObservation::TokenUnregistered,
        (400, _) => PushObservation::InvalidPayload,
        (401 | 403, _) => PushObservation::ProviderConfiguration,
        (429, _) => PushObservation::Quota,
        (408 | 500..=599, _) => PushObservation::Transient,
        _ => PushObservation::ProviderProtocol,
    };
    DispatchObservation {
        result,
        http_status: Some(status),
        retry_after: retry_after.and_then(|value| parse_retry_after(value, observed_at)),
        latency_ms: Some(latency_ms),
    }
}

/**
 * Chuẩn hóa Retry-After từ delta-seconds hoặc IMF-fixdate sang UTC theo mốc quan sát server.
 * Input: value là một header chưa tin cậy; observed_at là mốc bắt đầu cho delta-seconds.
 * Output: mốc hiện hành hoặc tương lai; malformed, overflow và HTTP-date đã qua dùng backoff.
 */
fn parse_retry_after(value: &str, observed_at: DateTime<Utc>) -> Option<DateTime<Utc>> {
    const HTTP_DATE: &str = "%a, %d %b %Y %H:%M:%S GMT";
    let value = value.trim_matches([' ', '\t']);
    if value.is_empty() || value.len() > 29 {
        return None;
    }
    if value.bytes().all(|byte| byte.is_ascii_digit()) {
        let delay = TimeDelta::try_seconds(value.parse::<i64>().ok()?)?;
        return observed_at.checked_add_signed(delay);
    }
    let parsed = NaiveDateTime::parse_from_str(value, HTTP_DATE).ok()?;
    if parsed.format(HTTP_DATE).to_string() != value {
        return None;
    }
    let deadline = parsed.and_utc();
    (deadline >= observed_at).then_some(deadline)
}

/// Chấp nhận resource name message trả về đúng project; không chiếu identifier này ra DTO.
fn valid_message_name(project: &str, value: &str) -> bool {
    !project.is_empty()
        && value
            .strip_prefix("projects/")
            .and_then(|value| value.strip_prefix(project))
            .and_then(|value| value.strip_prefix("/messages/"))
            .is_some_and(|id| {
                !id.is_empty()
                    && !id.contains('/')
                    && id.bytes().all(|byte| byte.is_ascii_graphic())
            })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Chỉ typed UNREGISTERED đúng HTTP 404 hạ token; malformed success và lỗi payload được giữ riêng.
    #[test]
    fn distinguishes_provider_acceptance_from_other_observations() {
        let valid = br#"{"name":"projects/fixture/messages/message"}"#;
        let invalid = br#"{"name":"projects/other/messages/message"}"#;
        let unregistered = br#"{"error":{"details":[{"@type":"type.googleapis.com/google.firebase.fcm.v1.FcmError","errorCode":"UNREGISTERED"}]}}"#;
        let observed_at = DateTime::from_timestamp(1_790_000_000, 0).unwrap();
        for (status, body, expected) in [
            (200, valid.as_slice(), PushObservation::Accepted),
            (200, invalid.as_slice(), PushObservation::Unknown),
            (200, b"{}", PushObservation::Unknown),
            (
                400,
                unregistered.as_slice(),
                PushObservation::InvalidPayload,
            ),
            (
                404,
                unregistered.as_slice(),
                PushObservation::TokenUnregistered,
            ),
            (404, b"{}", PushObservation::ProviderProtocol),
            (429, b"{}", PushObservation::Quota),
            (503, b"{}", PushObservation::Transient),
        ] {
            assert_eq!(
                classify_fcm_response("fixture", status, body, None, observed_at, 5).result,
                expected
            );
        }
        let oversized = vec![b' '; 4097];
        assert_eq!(
            classify_fcm_response("fixture", 200, &oversized, None, observed_at, 5).result,
            PushObservation::Unknown
        );
    }

    /// Kiểm hai dạng Retry-After hợp lệ; giá trị lỗi không lấn mốc backoff đã tính trong policy.
    #[test]
    fn normalizes_retry_after_against_observation_time() {
        let now = "2026-12-04T00:00:00Z".parse::<DateTime<Utc>>().unwrap();
        let deadline = now + TimeDelta::seconds(120);
        for value in ["120", " 120\t", "Fri, 04 Dec 2026 00:02:00 GMT"] {
            let observation = classify_fcm_response("fixture", 429, b"{}", Some(value), now, 5);
            assert_eq!(observation.retry_after, Some(deadline));
        }
        for value in [
            "+120",
            "-1",
            "1.0",
            "120, 180",
            "",
            "99999999999999999999999",
            "Thu, 03 Dec 2026 23:59:59 GMT",
            "Sat, 04 Dec 2026 00:02:00 GMT",
            "Fri, 4 Dec 2026 00:02:00 GMT",
        ] {
            assert_eq!(parse_retry_after(value, now), None, "{value}");
        }
    }
}
