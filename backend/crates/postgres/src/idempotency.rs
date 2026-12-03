//! Receipt atomic cho workspace create; global namespace không dùng workspace NULL trong composite key.

use crate::{PgUnitOfWork, storage_error};
use chrono::{DateTime, Utc};
use iot_application::{
    auth_read::WorkspaceDetail,
    error::ApplicationError,
    ports::{WorkspaceCreationClaim, WorkspaceCreationTransaction},
};
use iot_domain::workspace::{WorkspaceRole, WorkspaceSummary};
use sqlx::Row;
use uuid::Uuid;

/// Decode role đã lưu trong receipt; giá trị ngoài enum phải dừng replay.
fn snapshot_role(value: &str) -> Result<WorkspaceRole, ApplicationError> {
    match value {
        "ADMIN" => Ok(WorkspaceRole::Admin),
        _ => Err(ApplicationError::Unavailable),
    }
}

impl WorkspaceCreationTransaction for PgUnitOfWork {
    /// Reserve receipt dưới User fence đã giữ; expiry chỉ xóa đúng User/route/key trước insert mới.
    async fn reserve_workspace_creation(
        &mut self,
        user_id: Uuid,
        key_digest: [u8; 32],
        request_digest: [u8; 32],
        now: DateTime<Utc>,
    ) -> Result<WorkspaceCreationClaim, ApplicationError> {
        // TTL24h theo contract; User fence serialize cả quota và retry, không chia check/act qua pool query.
        sqlx::query("DELETE FROM global_idempotency_records WHERE user_id=$1 AND route_key='WORKSPACE_CREATE_V1' AND key_digest=$2 AND expires_at<=$3")
            .bind(user_id).bind(key_digest.as_slice()).bind(now).execute(&mut *self.transaction).await.map_err(storage_error)?;
        let inserted=sqlx::query("INSERT INTO global_idempotency_records(user_id,route_key,key_digest,request_digest,admitted_at,expires_at,state) VALUES($1,'WORKSPACE_CREATE_V1',$2,$3,$4,$4+interval '24 hours','IN_PROGRESS') ON CONFLICT DO NOTHING")
            .bind(user_id).bind(key_digest.as_slice()).bind(request_digest.as_slice()).bind(now).execute(&mut *self.transaction).await.map_err(storage_error)?.rows_affected();
        if inserted == 1 {
            return Ok(WorkspaceCreationClaim::Reserved);
        }
        let row = sqlx::query(
            r#"
            SELECT request_digest,state,response_status,
                   sanitized_result->>'workspaceId' AS workspace_id,
                   sanitized_result ? 'originalResponse' AS has_original_response,
                   sanitized_result->>'snapshotVersion' AS snapshot_version,
                   sanitized_result#>>'{originalResponse,id}' AS original_id,
                   sanitized_result#>>'{originalResponse,name}' AS original_name,
                   sanitized_result#>>'{originalResponse,status}' AS original_status,
                   sanitized_result#>>'{originalResponse,role}' AS original_role,
                   (sanitized_result#>>'{originalResponse,revision}')::bigint AS original_revision,
                   sanitized_result#>>'{originalResponse,description}' AS original_description,
                   sanitized_result#>>'{originalResponse,defaultTimezone}' AS original_timezone,
                   (sanitized_result#>>'{originalResponse,creatorId}')::uuid AS original_creator_id,
                   (sanitized_result#>>'{originalResponse,authzVersion}')::bigint AS original_authz_version,
                   sanitized_result#>>'{originalResponse,membershipStatus}' AS original_membership_status,
                   (sanitized_result#>>'{originalResponse,membershipRevision}')::bigint AS original_membership_revision,
                   (sanitized_result#>>'{originalResponse,membershipAuthzVersion}')::bigint AS original_membership_authz_version,
                   (sanitized_result#>>'{originalResponse,createdAt}')::timestamptz AS original_created_at,
                   (sanitized_result#>>'{originalResponse,archivedAt}')::timestamptz AS original_archived_at
            FROM global_idempotency_records
            WHERE user_id=$1 AND route_key='WORKSPACE_CREATE_V1' AND key_digest=$2
            FOR UPDATE
            "#,
        )
            .bind(user_id).bind(key_digest.as_slice()).fetch_one(&mut *self.transaction).await.map_err(storage_error)?;
        let digest: Vec<u8> = row.try_get("request_digest").map_err(storage_error)?;
        let state: String = row.try_get("state").map_err(storage_error)?;
        let (workspace_id, original_detail) = match state.as_str() {
            "IN_PROGRESS" => (None, None),
            "COMPLETED" => {
                if row
                    .try_get::<Option<i32>, _>("response_status")
                    .map_err(storage_error)?
                    != Some(201)
                {
                    return Err(ApplicationError::Unavailable);
                }
                let value: String = row.try_get("workspace_id").map_err(storage_error)?;
                let workspace_id =
                    Uuid::parse_str(&value).map_err(|_| ApplicationError::Unavailable)?;
                let has_original_response: Option<bool> = row
                    .try_get("has_original_response")
                    .map_err(storage_error)?;
                let snapshot_version: Option<String> =
                    row.try_get("snapshot_version").map_err(storage_error)?;
                let original_detail = match (has_original_response, snapshot_version.as_deref()) {
                    (None | Some(false), None) => None,
                    (Some(true), Some("1")) => {
                        let original_id: String =
                            row.try_get("original_id").map_err(storage_error)?;
                        if Uuid::parse_str(&original_id)
                            .map_err(|_| ApplicationError::Unavailable)?
                            != workspace_id
                        {
                            return Err(ApplicationError::Unavailable);
                        }
                        let status: String =
                            row.try_get("original_status").map_err(storage_error)?;
                        let membership_status: String = row
                            .try_get("original_membership_status")
                            .map_err(storage_error)?;
                        let archived_at: Option<DateTime<Utc>> =
                            row.try_get("original_archived_at").map_err(storage_error)?;
                        if status != "ACTIVE"
                            || membership_status != "ACTIVE"
                            || archived_at.is_some()
                        {
                            return Err(ApplicationError::Unavailable);
                        }
                        Some(WorkspaceDetail {
                            summary: WorkspaceSummary {
                                workspace_id,
                                name: row.try_get("original_name").map_err(storage_error)?,
                                role: snapshot_role(
                                    &row.try_get::<String, _>("original_role")
                                        .map_err(storage_error)?,
                                )?,
                                revision: row
                                    .try_get("original_revision")
                                    .map_err(storage_error)?,
                            },
                            description: row
                                .try_get("original_description")
                                .map_err(storage_error)?,
                            default_timezone: row
                                .try_get("original_timezone")
                                .map_err(storage_error)?,
                            creator_id: row
                                .try_get("original_creator_id")
                                .map_err(storage_error)?,
                            authorization_version: row
                                .try_get("original_authz_version")
                                .map_err(storage_error)?,
                            membership_revision: row
                                .try_get("original_membership_revision")
                                .map_err(storage_error)?,
                            membership_authorization_version: row
                                .try_get("original_membership_authz_version")
                                .map_err(storage_error)?,
                            created_at: row
                                .try_get("original_created_at")
                                .map_err(storage_error)?,
                            archived_at,
                        })
                    }
                    _ => return Err(ApplicationError::Unavailable),
                };
                (Some(workspace_id), original_detail)
            }
            _ => return Err(ApplicationError::Unavailable),
        };
        Ok(WorkspaceCreationClaim::Existing {
            request_digest: digest
                .try_into()
                .map_err(|_| ApplicationError::Unavailable)?,
            workspace_id,
            original_detail,
        })
    }
    /// Complete receipt chỉ khi còn `IN_PROGRESS` của đúng actor/route/key, cùng commit với aggregate/audit.
    async fn complete_workspace_creation(
        &mut self,
        user_id: Uuid,
        key_digest: [u8; 32],
        workspace_id: Uuid,
        original_detail: &WorkspaceDetail,
    ) -> Result<(), ApplicationError> {
        if original_detail.summary.workspace_id != workspace_id
            || original_detail.creator_id != user_id
            || original_detail.summary.role != WorkspaceRole::Admin
            || original_detail.summary.revision != 1
            || original_detail.authorization_version != 1
            || original_detail.membership_revision != 1
            || original_detail.membership_authorization_version != 1
            || original_detail.archived_at.is_some()
        {
            return Err(ApplicationError::Unavailable);
        }
        let role = match original_detail.summary.role {
            WorkspaceRole::Admin => "ADMIN",
            WorkspaceRole::User => "USER",
        };
        let changed = sqlx::query(
            r#"
            UPDATE global_idempotency_records
            SET state='COMPLETED',
                response_status=201,
                sanitized_result=jsonb_build_object(
                    'workspaceId',$3::uuid::text,
                    'snapshotVersion',1,
                    'originalResponse',jsonb_build_object(
                        'id',$3::uuid::text,
                        'name',$4::text,
                        'status','ACTIVE',
                        'role',$5::text,
                        'revision',$6::bigint,
                        'description',$7::text,
                        'defaultTimezone',$8::text,
                        'creatorId',$9::uuid::text,
                        'membershipStatus','ACTIVE',
                        'authzVersion',$10::bigint,
                        'membershipRevision',$11::bigint,
                        'membershipAuthzVersion',$12::bigint,
                        'createdAt',to_char(
                            $13::timestamptz AT TIME ZONE 'UTC',
                            'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'
                        ),
                        'archivedAt',$14::timestamptz
                    )
                )
            WHERE user_id=$1 AND route_key='WORKSPACE_CREATE_V1'
              AND key_digest=$2 AND state='IN_PROGRESS'
            "#,
        )
        .bind(user_id)
        .bind(key_digest.as_slice())
        .bind(workspace_id)
        .bind(&original_detail.summary.name)
        .bind(role)
        .bind(original_detail.summary.revision)
        .bind(original_detail.description.as_deref())
        .bind(&original_detail.default_timezone)
        .bind(original_detail.creator_id)
        .bind(original_detail.authorization_version)
        .bind(original_detail.membership_revision)
        .bind(original_detail.membership_authorization_version)
        .bind(original_detail.created_at.clone())
        .bind(original_detail.archived_at.clone())
        .execute(&mut *self.transaction)
        .await
        .map_err(storage_error)?
        .rows_affected();
        if changed != 1 {
            return Err(ApplicationError::Conflict);
        }
        Ok(())
    }
}
