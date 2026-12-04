//! Cursor FEAT040 dùng nội bộ, chỉ verify sau current Admin authorization.

use chrono::{DateTime, TimeDelta, Utc};
use iot_application::audit::{AuditContinuation, AuditFilters, AuditPageError};
use iot_domain::{
    audit::{AuditCursor, AuditReadWindow},
    workspace::WorkspaceAdmission,
};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use super::owner_config::{CURSOR_SORT, CURSOR_TTL_SECONDS, decode_signed, encode_signed, epochs};

const PURPOSE: &[u8] = b"workspace-audit-list-v1:";

#[derive(Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct FilterBinding {
    actor_id: Option<Uuid>,
    action: Option<String>,
    resource_type: Option<String>,
    resource_id: Option<Uuid>,
    correlation_id: Option<Uuid>,
}

impl From<AuditFilters<'_>> for FilterBinding {
    /// Khóa các filter exact đã parse, không bind từ string JSON chưa normalize.
    fn from(filters: AuditFilters<'_>) -> Self {
        Self {
            actor_id: filters.actor_id,
            action: filters.action.map(str::to_owned),
            resource_type: filters.resource_type.map(str::to_owned),
            resource_id: filters.resource_id,
            correlation_id: filters.correlation_id,
        }
    }
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Claims {
    version: u8,
    actor: Uuid,
    workspace: Uuid,
    epochs: [i64; 3],
    sort: String,
    issued_at: DateTime<Utc>,
    expires_at: DateTime<Utc>,
    filters: FilterBinding,
    from: DateTime<Utc>,
    to: DateTime<Utc>,
    last_time: DateTime<Utc>,
    last_id: Uuid,
}

/// Ký continuation từ trang đã đọc; key/purpose nội bộ và scope/clock đến từ service đã authorize.
pub fn encode(
    key: &[u8; 32],
    scope: &WorkspaceAdmission,
    now: DateTime<Utc>,
    filters: AuditFilters<'_>,
    continuation: &AuditContinuation,
) -> Result<String, AuditPageError> {
    let claims = Claims {
        version: 1,
        actor: scope.user_id,
        workspace: scope.workspace_id,
        epochs: epochs(scope),
        sort: CURSOR_SORT.to_owned(),
        issued_at: now,
        expires_at: now
            .checked_add_signed(TimeDelta::seconds(CURSOR_TTL_SECONDS))
            .ok_or(AuditPageError::InvalidCursor)?,
        filters: filters.into(),
        from: continuation.window.from,
        to: continuation.window.to,
        last_time: continuation.before.created_at,
        last_id: continuation.before.audit_event_id,
    };
    let token = encode_signed(key, PURPOSE, &claims).map_err(|_| AuditPageError::InvalidCursor)?;
    if token.len() > 1024 {
        return Err(AuditPageError::InvalidCursor);
    }
    Ok(token)
}

/**
 * Kiểm cursor sau khóa quyền, so khớp purpose/tuple/filter/window và thời hạn.
 * Input: key nội bộ, token chưa tin, scope/clock đã authorize, filters của lần gọi hiện tại.
 * Output: cận đã đóng và keyset giữ nguyên ở trang tiếp theo; không trả authority từ token.
 * # Errors
 * Token không hợp lệ, khác tenant/filter/sort hoặc đã hết hạn.
 */
pub fn decode(
    key: &[u8; 32],
    token: &str,
    scope: &WorkspaceAdmission,
    now: DateTime<Utc>,
    filters: AuditFilters<'_>,
) -> Result<AuditContinuation, AuditPageError> {
    let claims: Claims =
        decode_signed(key, PURPOSE, token).map_err(|_| AuditPageError::InvalidCursor)?;
    if claims.version != 1
        || claims.actor != scope.user_id
        || claims.workspace != scope.workspace_id
        || claims.epochs != epochs(scope)
        || claims.sort != CURSOR_SORT
        || claims.filters != filters.into()
        || claims.issued_at > now
        || claims.expires_at <= now
        || claims
            .issued_at
            .checked_add_signed(TimeDelta::seconds(CURSOR_TTL_SECONDS))
            != Some(claims.expires_at)
        || claims.last_id.is_nil()
        || claims.last_time < claims.from
        || claims.last_time >= claims.to
    {
        return Err(AuditPageError::InvalidCursor);
    }
    let window = AuditReadWindow::resolve(Some(claims.from), Some(claims.to), now)
        .map_err(|_| AuditPageError::InvalidCursor)?;
    Ok(AuditContinuation {
        window,
        before: AuditCursor {
            created_at: claims.last_time,
            audit_event_id: claims.last_id,
        },
    })
}
