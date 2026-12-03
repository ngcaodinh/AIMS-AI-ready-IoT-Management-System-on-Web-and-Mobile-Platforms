//! Metadata/revoke probe hai pool, không cần provider và không in accept capability.

use super::{
    ApplicationError, AuthService, PgIdentityStore, PgPool, ProbeConfig, WorkspaceRole,
    preferences_probe::seed_session, request_key,
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use iot_platform_backend::{
    adapters::security::{CryptoService, PasswordService},
    application::{invitation_ports::InvitationMutationError, ports::IdentitySecurity},
    domain::{
        idempotency::IdempotencyKey, identity::SessionProof,
        invitation_management::InvitationStatus,
    },
    postgres::connection::connect_local_probe,
};
use sha2::{Digest, Sha256};
use uuid::Uuid;

struct InvitationProbe<'a> {
    first: &'a AuthService,
    second: &'a AuthService,
    pool: &'a PgPool,
    config: &'a ProbeConfig,
    admin: &'a SessionProof,
    recipient: &'a SessionProof,
    workspace_id: Uuid,
    crypto: &'a CryptoService,
}

impl InvitationProbe<'_> {
    /**
     * Phát invitation USER qua use case thật cho nhiều nhánh probe, không lặp hoặc seed capability giả.
     * Input
     * Param: `email_index` — vị trí email synthetic do launcher cấp; chỉ dùng index nội bộ đã biết.
     * Output: invitation mới cùng token một lần trong bộ nhớ; Errors: authority/conflict/storage đã lọc.
     */
    async fn issue(
        &self,
        email_index: usize,
    ) -> Result<iot_platform_backend::domain::invitation::IssuedInvitation, ApplicationError> {
        self.first
            .create_invitation(
                self.admin,
                self.workspace_id,
                &self.config.emails[email_index],
                WorkspaceRole::User,
                &request_key(),
                self.config.run_id,
            )
            .await
    }
}

/**
 * Chạy quản trị invitation với Admin/recipient synthetic từ các phase trước, không đọc credential.
 * Input
 * Param: config — DB transport và identity/correlation thuộc run.
 * Param: checks — tên invariant chỉ thêm sau khi đạt thật.
 * Output: hoàn tất và đóng hai pool; Errors: ownership/invariant/storage đã lọc.
 */
pub(super) async fn verify(
    config: ProbeConfig,
    checks: &mut Vec<&'static str>,
) -> Result<(), ApplicationError> {
    let pool = connect_local_probe(config.port, &config.username, &config.password).await?;
    let second_pool = connect_local_probe(config.port, &config.username, &config.password).await?;
    let crypto = CryptoService::new(PasswordService::default(), config.limiter_key).await?;
    let first = AuthService::new(PgIdentityStore::new(pool.clone()), crypto.clone());
    let second = AuthService::new(PgIdentityStore::new(second_pool.clone()), crypto.clone());
    // Actor5 đã được CRT tạo có marker, current Admin của tenant riêng; không chọn account người dùng.
    let workspace:Uuid=sqlx::query_scalar("SELECT workspace_id FROM workspaces JOIN users account ON account.user_id=created_by_user_id WHERE created_by_user_id=$1 AND account.activation_provenance=$2").bind(config.user_ids[5]).bind(format!("REPOSITORY_PROBE:{}",config.run_id)).fetch_one(&pool).await.map_err(|_|ApplicationError::Unavailable)?;
    let admin = seed_session(&first, &pool, config.user_ids[5], false).await?;
    let recipient = seed_session(&first, &pool, config.user_ids[1], false).await?;
    let context = InvitationProbe {
        first: &first,
        second: &second,
        pool: &pool,
        config: &config,
        admin: &admin,
        recipient: &recipient,
        workspace_id: workspace,
        crypto: &crypto,
    };
    for index in [11, 12, 13] {
        first
            .create_invitation(
                &admin,
                workspace,
                &config.emails[index],
                WorkspaceRole::User,
                &request_key(),
                config.run_id,
            )
            .await?;
    }
    verify_pages(&context).await?;
    checks.push("PASS: current Admin reads metadata-only invitation pages with stable keyset/status and bounded limits");
    verify_workspace_invitation_create(&context).await?;
    checks.push("PASS: 066 create stores decoded-byte digest, emits one capability and replays current metadata across two pools");
    verify_expired_create_receipt(&context).await?;
    checks.push("PASS: expired create receipt rolls back on pending conflict, then reissues once without changing the other route");
    verify_revoke(&context).await?;
    checks.push("PASS: two-pool revoke CAS has one winner, native revision2, one audit and current-revision no-op; revoked token cannot join");
    verify_accept_race(&context).await?;
    checks.push("PASS: accept versus revoke has one winner; stale USED fails CAS and current USED fails transition");
    verify_scope_and_expiry(&context).await?;
    checks.push("PASS: clock-expired metadata needs no cron, supports revoke, and stays scoped against foreign Admin and full USER");
    verify_expired_slot_reissue(&context).await?;
    checks.push("PASS: create materializes an expired predecessor and leaves exactly one pending invitation for the email");
    pool.close().await;
    second_pool.close().await;
    Ok(())
}

/**
 * Chạy create và retry 066 qua hai pool DB để kiểm receipt và token chỉ xuất hiện một lần.
 * Input
 * Param: context — workspace và current Admin thuộc run, hai service độc lập dùng cùng DB.
 * Output: xác nhận digest, pending uniqueness, current metadata replay và receipt allowlist.
 * # Errors
 * Conflict hoặc lỗi storage; hàm chỉ đưa digest qua SQL và không in raw token.
 */
async fn verify_workspace_invitation_create(
    context: &InvitationProbe<'_>,
) -> Result<(), ApplicationError> {
    let email = format!("invite-{}@example.invalid", context.config.run_id.simple());
    let key = request_key();
    // Cùng intent chạy qua hai pool thật và giữ đúng identity, không seed receipt giả.
    let create = async |service: &AuthService, role, key: &IdempotencyKey| {
        service
            .create_workspace_invitation(
                context.admin,
                context.workspace_id,
                &email,
                role,
                key,
                context.config.run_id,
            )
            .await
    };
    let (first, other) = tokio::try_join!(
        create(context.first, WorkspaceRole::User, &key),
        create(context.second, WorkspaceRole::User, &key),
    )?;
    let first_metadata = first.invitation.metadata;
    let other_metadata = other.invitation.metadata;
    if first_metadata.invitation_id != other_metadata.invitation_id
        || first_metadata.workspace_id != context.workspace_id
        || first_metadata.email_normalized != email
        || first_metadata.role != WorkspaceRole::User
        || first_metadata.revision != 1
        || first_metadata.expires_at - first_metadata.issued_at != chrono::Duration::hours(24)
        || first_metadata.expires_at != other_metadata.expires_at
    {
        return Err(ApplicationError::Conflict);
    }
    let token = match (first.token, other.token) {
        (Some(token), None) | (None, Some(token)) => token,
        _ => return Err(ApplicationError::Conflict),
    };
    let decoded = URL_SAFE_NO_PAD
        .decode(token.expose())
        .map_err(|_| ApplicationError::Conflict)?;
    if decoded.len() != 32 || token.expose().len() != 43 {
        return Err(ApplicationError::Conflict);
    }
    let digest = Sha256::digest(decoded);
    let invitation_id = first_metadata.invitation_id;
    let key_digest = context.crypto.token_digest(key.expose());
    // DB kiểm digest và allowlist của receipt/audit, giữ raw capability bên ngoài truy vấn.
    let safe: bool = sqlx::query_scalar(
        "SELECT EXISTS(
            SELECT 1 FROM workspace_invitations
            WHERE workspace_id=$1 AND invitation_id=$2 AND token_digest=$3
        ) AND EXISTS(
            SELECT 1 FROM workspace_idempotency_records
            WHERE workspace_id=$1 AND key_digest=$4
              AND route_key='INVITATION_CREATE_V1' AND response_status=201
              AND sanitized_result=jsonb_build_object('workspaceId',$1::uuid::text,'invitationId',$2::uuid::text)
        ) AND (
            SELECT count(*)=1 AND bool_and(redacted_diff=jsonb_build_object(
                'schema_version',1,'phase','MUTATION','result','COMMITTED','actor_type','USER','role','USER'
            ))
            FROM audit_events
            WHERE workspace_id=$1 AND resource_id=$2::uuid::text AND event_type='INVITATION_CREATED'
        )",
    )
    .bind(context.workspace_id)
    .bind(invitation_id)
    .bind(digest.as_slice())
    .bind(key_digest.as_slice())
    .fetch_one(context.pool)
    .await
    .map_err(|_| ApplicationError::Unavailable)?;
    if !safe
        || !matches!(
            create(context.second, WorkspaceRole::Admin, &request_key()).await,
            Err(InvitationMutationError::Application(
                ApplicationError::InvitationExists
            ))
        )
        || !matches!(
            create(context.second, WorkspaceRole::Admin, &key).await,
            Err(InvitationMutationError::IdempotencyConflict)
        )
    {
        return Err(ApplicationError::Conflict);
    }
    context
        .first
        .revoke_invitation(
            context.admin,
            context.workspace_id,
            invitation_id,
            1,
            context.config.run_id,
        )
        .await?;
    let replay = create(context.second, WorkspaceRole::User, &key).await?;
    if replay.token.is_some()
        || replay.invitation.status != InvitationStatus::Revoked
        || replay.invitation.metadata.invitation_id != invitation_id
        || replay.invitation.metadata.revision != 2
        || replay.invitation.metadata.expires_at != first_metadata.expires_at
    {
        return Err(ApplicationError::Conflict);
    }
    // Hai intent khác nhau cùng tranh đúng một pending slot sau khi lời mời cũ bị revoke.
    let user_key = request_key();
    let admin_key = request_key();
    let (user, admin) = tokio::join!(
        create(context.first, WorkspaceRole::User, &user_key),
        create(context.second, WorkspaceRole::Admin, &admin_key),
    );
    let (replacement, role) = match (user, admin) {
        (
            Ok(issued),
            Err(InvitationMutationError::Application(ApplicationError::InvitationExists)),
        ) => (issued, WorkspaceRole::User),
        (
            Err(InvitationMutationError::Application(ApplicationError::InvitationExists)),
            Ok(issued),
        ) => (issued, WorkspaceRole::Admin),
        _ => return Err(ApplicationError::Conflict),
    };
    if replacement.token.is_none()
        || replacement.invitation.status != InvitationStatus::Pending
        || replacement.invitation.metadata.role != role
        || replacement.invitation.metadata.invitation_id == invitation_id
    {
        return Err(ApplicationError::Conflict);
    }
    Ok(())
}

/**
 * Kiểm cùng key sau hạn giữ receipt cũ khi create rollback, rồi chỉ một lần phát token khi đủ điều kiện.
 * Input
 * Param: context — current Admin và workspace synthetic, hai pool độc lập.
 * Output: receipt mới cùng ID nội bộ, không động đến receipt route khác cùng actor và key.
 * Errors: Conflict khi lệch invariant hoặc Unavailable nếu fixture/SQL thất bại.
 */
async fn verify_expired_create_receipt(
    context: &InvitationProbe<'_>,
) -> Result<(), ApplicationError> {
    let email = format!("receipt-{}@example.invalid", context.config.run_id.simple());
    let key = request_key();
    let key_digest = context.crypto.token_digest(key.expose());
    let actor = context.config.user_ids[5];
    let workspace = context.workspace_id;
    /* Dùng cùng intent key trên hai pool thật để kiểm winner/loser, không đọc raw token. */
    let create = async |service: &AuthService, role| {
        service
            .create_workspace_invitation(
                context.admin,
                workspace,
                &email,
                role,
                &key,
                context.config.run_id,
            )
            .await
    };
    let old = create(context.first, WorkspaceRole::User).await?;
    let old_invitation = old.invitation.metadata.invitation_id;
    // Dời clock receipt của fixture về hết hạn, giữ lời mời cũ còn pending để ép rollback.
    let (receipt_id, expired_at, old_digest): (Uuid, chrono::DateTime<chrono::Utc>, Vec<u8>) =
        sqlx::query_as(
            "UPDATE workspace_idempotency_records
             SET admitted_at=fixture_clock.now-interval '24 hours',expires_at=fixture_clock.now
             FROM (SELECT clock_timestamp() AS now) AS fixture_clock
             WHERE workspace_id=$1 AND user_id=$2 AND key_digest=$3 AND route_key='INVITATION_CREATE_V1'
             RETURNING idempotency_record_id,expires_at,request_digest",
        )
        .bind(workspace).bind(actor).bind(key_digest.as_slice())
        .fetch_one(context.pool).await.map_err(|_| ApplicationError::Unavailable)?;
    let other_route_id = Uuid::new_v4();
    // Cùng workspace/actor/key nhưng khác route để bắt lỗi ghi lan sang receipt 003.
    sqlx::query(
        "INSERT INTO workspace_idempotency_records
            (workspace_id,idempotency_record_id,user_id,route_key,key_digest,
             request_digest,admitted_at,expires_at,state,response_status,sanitized_result)
         SELECT workspace_id,$3,user_id,'MEMBER_CREATE_V1',key_digest,
                request_digest,admitted_at,expires_at,state,response_status,sanitized_result
         FROM workspace_idempotency_records WHERE workspace_id=$1 AND idempotency_record_id=$2",
    )
    .bind(workspace)
    .bind(receipt_id)
    .bind(other_route_id)
    .execute(context.pool)
    .await
    .map_err(|_| ApplicationError::Unavailable)?;

    // Với receipt còn hạn, đổi role sẽ báo idempotency conflict. Receipt hết hạn phải tới pending guard.
    if !matches!(
        create(context.second, WorkspaceRole::Admin).await,
        Err(InvitationMutationError::Application(
            ApplicationError::InvitationExists
        ))
    ) {
        return Err(ApplicationError::Conflict);
    }
    let rolled_back: bool = sqlx::query_scalar(
        "SELECT EXISTS(
           SELECT 1 FROM workspace_idempotency_records
           WHERE workspace_id=$1 AND idempotency_record_id=$2 AND expires_at=$3
             AND request_digest=$4 AND state='COMPLETED' AND response_status=201
             AND sanitized_result=jsonb_build_object('workspaceId',$1::uuid::text,'invitationId',$5::uuid::text)
         )",
    )
    .bind(workspace).bind(receipt_id).bind(expired_at).bind(old_digest.as_slice()).bind(old_invitation)
    .fetch_one(context.pool).await.map_err(|_| ApplicationError::Unavailable)?;
    if !rolled_back {
        return Err(ApplicationError::Conflict);
    }
    context
        .first
        .revoke_invitation(
            context.admin,
            workspace,
            old_invitation,
            1,
            context.config.run_id,
        )
        .await?;

    let (first, second) = tokio::try_join!(
        create(context.first, WorkspaceRole::Admin),
        create(context.second, WorkspaceRole::Admin),
    )?;
    let issued = first.invitation.metadata;
    if first.token.is_some() == second.token.is_some()
        || issued.invitation_id == old_invitation
        || issued.invitation_id != second.invitation.metadata.invitation_id
        || issued.role != WorkspaceRole::Admin
    {
        return Err(ApplicationError::Conflict);
    }
    // Giờ receipt mới khớp DB clock của invitation; route 003 vẫn giữ nguyên receipt synthetic.
    let isolated: bool = sqlx::query_scalar(
        "SELECT (
           SELECT count(*)=1 AND count(*) FILTER (
             WHERE idempotency_record_id=$4 AND admitted_at=$5 AND expires_at=$6
               AND request_digest<>$7 AND state='COMPLETED' AND response_status=201
               AND sanitized_result=jsonb_build_object('workspaceId',$1::uuid::text,'invitationId',$8::uuid::text)
           )=1
           FROM workspace_idempotency_records
           WHERE workspace_id=$1 AND user_id=$2 AND key_digest=$3 AND route_key='INVITATION_CREATE_V1'
         ) AND EXISTS(
           SELECT 1 FROM workspace_idempotency_records
           WHERE workspace_id=$1 AND user_id=$2 AND key_digest=$3 AND route_key='MEMBER_CREATE_V1'
             AND idempotency_record_id=$9 AND expires_at=$10 AND request_digest=$7
             AND state='COMPLETED' AND response_status=201
             AND sanitized_result=jsonb_build_object('workspaceId',$1::uuid::text,'invitationId',$11::uuid::text)
         )",
    )
    .bind(workspace).bind(actor).bind(key_digest.as_slice()).bind(receipt_id)
    .bind(issued.issued_at).bind(issued.expires_at).bind(old_digest.as_slice()).bind(issued.invitation_id)
    .bind(other_route_id).bind(expired_at).bind(old_invitation)
    .fetch_one(context.pool).await.map_err(|_| ApplicationError::Unavailable)?;
    if !isolated {
        return Err(ApplicationError::Conflict);
    }
    Ok(())
}

/**
 * Kiểm keyset/status trên metadata projection không chứa raw token/digest.
 * Input
 * Param: context — full Admin/tenant của fixture, hai pool dùng cùng DB.
 * Output: ít nhất hai trang khác nhau và không vượt limit; Errors: Conflict/storage.
 */
async fn verify_pages(context: &InvitationProbe<'_>) -> Result<(), ApplicationError> {
    let page = context
        .first
        .list_invitations(context.admin, context.workspace_id, None, None, 1)
        .await?;
    if page.entries.len() != 1
        || page.entries[0].status != InvitationStatus::Pending
        || page.next_cursor.is_none()
    {
        return Err(ApplicationError::Conflict);
    }
    let next = context
        .second
        .list_invitations(
            context.admin,
            context.workspace_id,
            Some(InvitationStatus::Pending),
            page.next_cursor.as_ref(),
            1,
        )
        .await?;
    if next.entries.len() != 1
        || page.entries[0].metadata.invitation_id == next.entries[0].metadata.invitation_id
    {
        return Err(ApplicationError::Conflict);
    }
    let read = context
        .first
        .get_invitation(
            context.admin,
            context.workspace_id,
            page.entries[0].metadata.invitation_id,
        )
        .await?;
    if read.metadata.workspace_id != context.workspace_id
        || read.metadata.revision != 1
        || read.status != InvitationStatus::Pending
        || !matches!(
            context
                .first
                .list_invitations(context.admin, context.workspace_id, None, None, 101)
                .await,
            Err(ApplicationError::InvalidInput)
        )
    {
        return Err(ApplicationError::Conflict);
    }
    Ok(())
}

/**
 * Tranh cùng revoke revision qua hai pool, rồi kiểm no-op không audit lặp và accept bị vô hiệu.
 * Input
 * Param: context — issuer Admin và recipient đúng email, không cross-account token giả.
 * Output:1 terminal/audit, revision2 và không có membership mới; Errors: Conflict/storage.
 */
async fn verify_revoke(context: &InvitationProbe<'_>) -> Result<(), ApplicationError> {
    let invitation = context.issue(1).await?;
    let (left, right) = tokio::join!(
        context.first.revoke_invitation(
            context.admin,
            context.workspace_id,
            invitation.invitation_id,
            1,
            context.config.run_id
        ),
        context.second.revoke_invitation(
            context.admin,
            context.workspace_id,
            invitation.invitation_id,
            1,
            context.config.run_id
        )
    );
    if !matches!(
        (left, right),
        (Ok(()), Err(ApplicationError::StaleRevision))
            | (Err(ApplicationError::StaleRevision), Ok(()))
    ) {
        return Err(ApplicationError::Conflict);
    }
    let read = context
        .first
        .get_invitation(
            context.admin,
            context.workspace_id,
            invitation.invitation_id,
        )
        .await?;
    if read.status != InvitationStatus::Revoked || read.metadata.revision != 2 {
        return Err(ApplicationError::Conflict);
    }
    context
        .first
        .revoke_invitation(
            context.admin,
            context.workspace_id,
            invitation.invitation_id,
            2,
            context.config.run_id,
        )
        .await?;
    let token = invitation.token.ok_or(ApplicationError::Conflict)?;
    if !matches!(
        context
            .second
            .accept_invitation(
                context.recipient,
                token.expose(),
                &request_key(),
                context.config.run_id
            )
            .await,
        Err(ApplicationError::InvitationUnavailable)
    ) {
        return Err(ApplicationError::Conflict);
    }
    // Resource/correlation chọn đúng mutation; no-op/retry không thêm audit hoặc member ngầm.
    let correct:bool=sqlx::query_scalar("SELECT (SELECT count(*)=1 AND bool_and(redacted_diff->>'revision_before'='1' AND redacted_diff->>'revision_after'='2') FROM audit_events WHERE workspace_id=$1 AND resource_id=$2::uuid::text AND correlation_id=$3 AND event_type='INVITATION_REVOKED') AND NOT EXISTS(SELECT 1 FROM memberships WHERE workspace_id=$1 AND user_id=$4)").bind(context.workspace_id).bind(invitation.invitation_id).bind(context.config.run_id).bind(context.config.user_ids[1]).fetch_one(context.pool).await.map_err(|_|ApplicationError::Unavailable)?;
    if !correct {
        return Err(ApplicationError::Conflict);
    }
    Ok(())
}

/**
 * Tranh accept/revoke bằng đúng recipient và issuer, giữ một terminal và kiểm used409.
 * Input
 * Param: context — snapshot principal hiện hành cùng namespace fixture.
 * Output: winner duy nhất; nếu revoke thắng tạo invitation mới để kiểm used branch thực tế.
 */
async fn verify_accept_race(context: &InvitationProbe<'_>) -> Result<(), ApplicationError> {
    let issued = context.issue(1).await?;
    let token = issued.token.ok_or(ApplicationError::Conflict)?;
    let accept_key = request_key();
    let (revoked, accepted) = tokio::join!(
        context.first.revoke_invitation(
            context.admin,
            context.workspace_id,
            issued.invitation_id,
            1,
            context.config.run_id
        ),
        context.second.accept_invitation(
            context.recipient,
            token.expose(),
            &accept_key,
            context.config.run_id
        )
    );
    let used_id = match (revoked, accepted) {
        (Err(ApplicationError::StaleRevision), Ok(workspace))
            if workspace == context.workspace_id =>
        {
            issued.invitation_id
        }
        (Ok(()), Err(ApplicationError::InvitationUnavailable)) => {
            let next = context.issue(1).await?;
            let token = next.token.ok_or(ApplicationError::Conflict)?;
            context
                .second
                .accept_invitation(
                    context.recipient,
                    token.expose(),
                    &request_key(),
                    context.config.run_id,
                )
                .await?;
            next.invitation_id
        }
        (Ok(()), Err(error)) | (Err(error), _) => return Err(error),
        (Ok(()), Ok(_)) => return Err(ApplicationError::Conflict),
    };
    let used = context
        .first
        .get_invitation(context.admin, context.workspace_id, used_id)
        .await?;
    if used.status != InvitationStatus::Used
        || used.metadata.revision != 2
        || !matches!(
            context
                .first
                .revoke_invitation(
                    context.admin,
                    context.workspace_id,
                    used_id,
                    1,
                    context.config.run_id
                )
                .await,
            Err(ApplicationError::StaleRevision)
        )
        || !matches!(
            context
                .first
                .revoke_invitation(
                    context.admin,
                    context.workspace_id,
                    used_id,
                    2,
                    context.config.run_id
                )
                .await,
            Err(ApplicationError::InvalidTransition)
        )
    {
        return Err(ApplicationError::Conflict);
    }
    let page = context
        .first
        .list_invitations(
            context.admin,
            context.workspace_id,
            Some(InvitationStatus::Used),
            None,
            100,
        )
        .await?;
    if page.entries.is_empty()
        || page
            .entries
            .iter()
            .any(|entry| entry.status != InvitationStatus::Used)
    {
        return Err(ApplicationError::Conflict);
    }
    Ok(())
}

/**
 * Dựng row đã quá deadline nhưng chưa có terminal timestamp để kiểm revoke và reissue trên DB.
 * Input
 * Param: context — fixture scope/Admin/crypto thuộc lượt probe.
 * Param: email — email tổng hợp riêng của ca kiểm.
 * Output: ID lời mời revision1; chỉ digest capability được ghi vào DB.
 * # Errors
 * Thiếu quyền Admin hoặc lỗi storage đã lọc.
 */
async fn seed_clock_expired(
    context: &InvitationProbe<'_>,
    email: &str,
) -> Result<Uuid, ApplicationError> {
    let digest = context.crypto.bucket_digest(email)?;
    let (_, token_digest) = context.crypto.issue_token();
    let id = Uuid::new_v4();
    let admission = context
        .first
        .admit_workspace(context.admin, context.workspace_id, true)
        .await?;
    let mut transaction = context
        .pool
        .begin()
        .await
        .map_err(|_| ApplicationError::Unavailable)?;
    // Native-valid fixture đã hết hạn, không sửa identity timestamp của invitation đã phát hành.
    sqlx::query("INSERT INTO membership_admission_fences(workspace_id,email_digest,admission_generation) VALUES($1,$2,1) ON CONFLICT DO NOTHING").bind(context.workspace_id).bind(digest.as_slice()).execute(&mut *transaction).await.map_err(|_|ApplicationError::Unavailable)?;
    sqlx::query("INSERT INTO workspace_invitations(workspace_id,invitation_id,email_normalized,email_digest,token_digest,role,issued_by_user_id,issuer_grant_generation,issuer_authorization_version,admission_generation,issued_at,expires_at) VALUES($1,$2,$3,$4,$5,'USER',$6,$7,$8,1,statement_timestamp()-interval '25 hours',statement_timestamp()-interval '1 hour')").bind(context.workspace_id).bind(id).bind(email).bind(digest.as_slice()).bind(token_digest.as_slice()).bind(context.config.user_ids[5]).bind(admission.grant_generation).bind(admission.membership_authorization_version).execute(&mut *transaction).await.map_err(|_|ApplicationError::Unavailable)?;
    transaction
        .commit()
        .await
        .map_err(|_| ApplicationError::Unavailable)?;
    Ok(id)
}

/**
 * Kiểm deadline và CAS khi chưa materialize, đồng thời giữ từ chối theo scope.
 * Input
 * Param: context — current Admin và các principal của lượt probe.
 * Output: clock-only expiry giữ revision1 đến lúc một revoke commit, rồi REVOKED revision2.
 * # Errors
 * Conflict khi sai trạng thái/version hoặc quyền, hoặc lỗi storage.
 */
async fn verify_scope_and_expiry(context: &InvitationProbe<'_>) -> Result<(), ApplicationError> {
    let id = seed_clock_expired(context, &context.config.emails[10]).await?;
    let read = context
        .first
        .get_invitation(context.admin, context.workspace_id, id)
        .await?;
    if read.status != InvitationStatus::Expired
        || read.metadata.expired_at.is_some()
        || read.metadata.revision != 1
    {
        return Err(ApplicationError::Conflict);
    }
    let page = context
        .first
        .list_invitations(
            context.admin,
            context.workspace_id,
            Some(InvitationStatus::Expired),
            None,
            100,
        )
        .await?;
    if !page
        .entries
        .iter()
        .any(|entry| entry.metadata.invitation_id == id)
        || page
            .entries
            .iter()
            .any(|entry| entry.status != InvitationStatus::Expired)
    {
        return Err(ApplicationError::Conflict);
    }
    // Cả hai caller gửi revision1 của cùng row đã vượt deadline, chỉ một CAS được commit.
    let (first, second) = tokio::join!(
        context.first.revoke_invitation(
            context.admin,
            context.workspace_id,
            id,
            1,
            context.config.run_id,
        ),
        context.second.revoke_invitation(
            context.admin,
            context.workspace_id,
            id,
            1,
            context.config.run_id,
        ),
    );
    if !matches!(
        (first, second),
        (Ok(()), Err(ApplicationError::StaleRevision))
            | (Err(ApplicationError::StaleRevision), Ok(()))
    ) {
        return Err(ApplicationError::Conflict);
    }
    let revoked = context
        .first
        .get_invitation(context.admin, context.workspace_id, id)
        .await?;
    if revoked.status != InvitationStatus::Revoked || revoked.metadata.revision != 2 {
        return Err(ApplicationError::Conflict);
    }
    let foreign = seed_session(
        context.first,
        context.pool,
        context.config.user_ids[6],
        false,
    )
    .await?;
    if !matches!(
        context
            .first
            .get_invitation(&foreign, context.workspace_id, id)
            .await,
        Err(ApplicationError::Forbidden)
    ) || !matches!(
        context
            .first
            .revoke_invitation(
                context.recipient,
                context.workspace_id,
                id,
                1,
                context.config.run_id
            )
            .await,
        Err(ApplicationError::Forbidden)
    ) || !matches!(
        context
            .first
            .list_invitations(context.recipient, context.workspace_id, None, None, 1)
            .await,
        Err(ApplicationError::Forbidden)
    ) {
        return Err(ApplicationError::Conflict);
    }
    Ok(())
}

/**
 * Kiểm tạo lời mời mới giải phóng slot pending đã quá hạn mà giữ lịch sử của lời mời cũ.
 * Input
 * Param: context — hai pool cùng workspace và current Admin của lượt probe.
 * Output: row cũ EXPIRED với một lần tăng revision; row mới là PENDING duy nhất cho email.
 * # Errors
 * Conflict khi mất lịch sử, lọt hai row pending hoặc kết quả create thiếu token lần đầu.
 */
async fn verify_expired_slot_reissue(
    context: &InvitationProbe<'_>,
) -> Result<(), ApplicationError> {
    let email = format!(
        "expired-slot-{}@example.invalid",
        context.config.run_id.simple()
    );
    let previous_id = seed_clock_expired(context, &email).await?;
    let replacement = context
        .second
        .create_workspace_invitation(
            context.admin,
            context.workspace_id,
            &email,
            WorkspaceRole::User,
            &request_key(),
            context.config.run_id,
        )
        .await?;
    let previous = context
        .first
        .get_invitation(context.admin, context.workspace_id, previous_id)
        .await?;
    let pending = context
        .first
        .list_invitations(context.admin, context.workspace_id, None, None, 100)
        .await?;
    let mut matching = pending
        .entries
        .iter()
        .filter(|entry| entry.metadata.email_normalized == email);
    let replacement_id = replacement.invitation.metadata.invitation_id;
    if previous.status != InvitationStatus::Expired
        || previous.metadata.expired_at.is_none()
        || previous.metadata.revoked_at.is_some()
        || previous.metadata.revision != 2
        || replacement.token.is_none()
        || replacement.invitation.status != InvitationStatus::Pending
        || replacement_id == previous_id
        || matching.next().map(|entry| entry.metadata.invitation_id) != Some(replacement_id)
        || matching.next().is_some()
    {
        return Err(ApplicationError::Conflict);
    }
    Ok(())
}

/**
 * Required audit INSERT denial phải rollback cả `revoked_at` và native revision increment.
 * Input
 * Param: service — use case thật, role probe hiện không được INSERT audit.
 * Param: pool — fixture session seed/reader chỉ trong namespace đã chứng minh sở hữu.
 * Param: config — Admin5/email11 pending đã được normal phase tạo.
 * Output: pending revision1 vẫn giữ sau lỗi, không partial terminal; Errors: Conflict/storage.
 */
pub(super) async fn verify_failure(
    service: &AuthService,
    pool: &PgPool,
    config: &ProbeConfig,
) -> Result<(), ApplicationError> {
    let (workspace,id):(Uuid,Uuid)=sqlx::query_as("SELECT invitation.workspace_id,invitation_id FROM workspace_invitations invitation JOIN workspaces workspace USING(workspace_id) WHERE workspace.created_by_user_id=$1 AND email_normalized=$2 AND used_at IS NULL AND revoked_at IS NULL AND expired_at IS NULL").bind(config.user_ids[5]).bind(&config.emails[11]).fetch_one(pool).await.map_err(|_|ApplicationError::Unavailable)?;
    let proof = seed_session(service, pool, config.user_ids[5], false).await?;
    let before = service.get_invitation(&proof, workspace, id).await?;
    if !matches!(
        service
            .revoke_invitation(
                &proof,
                workspace,
                id,
                before.metadata.revision,
                config.run_id
            )
            .await,
        Err(ApplicationError::Unavailable)
    ) {
        return Err(ApplicationError::Conflict);
    }
    let after = service.get_invitation(&proof, workspace, id).await?;
    if before.status != InvitationStatus::Pending
        || after.status != InvitationStatus::Pending
        || after.metadata.revision != before.metadata.revision
        || after.metadata.revoked_at.is_some()
    {
        return Err(ApplicationError::Conflict);
    }
    Ok(())
}
