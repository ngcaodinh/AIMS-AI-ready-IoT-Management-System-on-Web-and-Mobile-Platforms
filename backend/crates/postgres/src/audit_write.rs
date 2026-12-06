//! Serialize metadata audit bằng enum/bool/counter; không nhận JSON hoặc chuỗi từ request.

use iot_domain::{
    audit_write::AuditDetail,
    membership::MembershipStatus,
    telemetry_history::{Aggregate, HistoryRange, Resolution},
    template::valid_stream_key,
    workspace::WorkspaceRole,
};

/** Mã hóa các cận timestamp UTC hữu hạn của audit, không lấy raw query từ caller. */
fn range(value: HistoryRange) -> String {
    format!(
        r#"{{"from":"{}","to":"{}"}}"#,
        value.from().to_rfc3339(),
        value.to().to_rfc3339()
    )
}

/// Ánh xạ role domain sang literal hữu hạn để metadata không chứa chuỗi người dùng cung cấp.
fn role_value(role: WorkspaceRole) -> &'static str {
    match role {
        WorkspaceRole::Admin => "ADMIN",
        WorkspaceRole::User => "USER",
    }
}

/// Ánh xạ trạng thái membership vào snapshot audit, độc lập account global.
fn status_value(status: MembershipStatus) -> &'static str {
    match status {
        MembershipStatus::Active => "ACTIVE",
        MembershipStatus::Suspended => "SUSPENDED",
        MembershipStatus::Removed => "REMOVED",
    }
}

/**
 * Dựng JSON allowlist từ kiểu hữu hạn, diff membership chỉ ghi tên field và không chứa PII.
 * Input
 * Param: detail — metadata của mutation đã được application authorize và thực thi trong transaction.
 * Param: `has_actor` — actor có identity đã biết; false chỉ biểu thị anonymous failed login.
 * Output: JSON hợp lệ để bind sang jsonb; không chèn giá trị vào cú pháp SQL.
 */
pub(crate) fn redacted_metadata(detail: &AuditDetail, has_actor: bool) -> String {
    let fields = match detail {
        AuditDetail::DeviceSuspendAdmitted {
            operation_id,
            revision_before,
            revision_after,
            lifecycle_epoch,
            ..
        } => format!(
            r#","operation_id":"{operation_id}","revision_before":{revision_before},"revision_after":{revision_after},"lifecycle_epoch":{lifecycle_epoch}"#
        ),
        AuditDetail::RulePublished(audit) => {
            let before = audit
                .published_before
                .map_or_else(|| "null".to_owned(), |id| format!(r#""{id}""#));
            let status = if audit.status_before == audit.status_after {
                String::new()
            } else {
                format!(
                    r#",{{"path":"status","before":"{}","after":"{}"}}"#,
                    audit.status_before.as_str(),
                    audit.status_after.as_str()
                )
            };
            format!(
                r#","http_projection_version":1,"entry_point":"POST /api/v1/rules/{{id}}/publish","revision_before":{},"revision_after":{},"source_draft_revision":{},"diff":[{{"path":"publishedVersionId","before":{before},"after":"{}"}}{status}]"#,
                audit.revision_before,
                audit.revision_after,
                audit.source_draft_revision,
                audit.published_after
            )
        }
        AuditDetail::RuleLifecycleChanged(audit) => {
            // Chỉ ghi metadata hữu hạn để đối soát fence; không đưa definition hay giá trị action vào audit.
            let active = audit
                .previous_active
                .map_or_else(|| "null".to_owned(), |id| format!(r#""{id}""#));
            let generation = audit
                .obsolete_generation
                .map_or_else(|| "null".to_owned(), |value| value.to_string());
            format!(
                r#","entry_point":"{}","revision_before":{},"revision_after":{},"status_before":"{}","status_after":"{}","previous_active_version_id":{active},"obsolete_generation":{generation}"#,
                audit.operation.entry_point(),
                audit.revision_before,
                audit.revision_after,
                audit.status_before.as_str(),
                audit.status_after.as_str(),
            )
        }
        AuditDetail::RuleDraftSaved(audit) => {
            // Shape cố định của v1: chỉ tên field allowlist và hai cặp revision.
            let before = audit.previous_revisions;
            let revision_before =
                before.map_or_else(|| "null".to_owned(), |pair| pair.0.to_string());
            let draft_before = before.map_or_else(|| "null".to_owned(), |pair| pair.1.to_string());
            let entry_point = if before.is_some() {
                "PATCH /api/v1/rules/{id}/draft"
            } else {
                "POST /api/v1/rules"
            };
            let diff = audit
                .changed
                .iter()
                .map(|field| format!("\"{}\"", field.as_str()))
                .collect::<Vec<_>>()
                .join(",");
            format!(
                r#", "http_projection_version":1,"entry_point":"{entry_point}","revision_before":{revision_before},"revision_after":{},"draft_revision_before":{draft_before},"draft_revision_after":{},"noOp":{},"diff":[{diff}]"#,
                audit.revision,
                audit.draft_revision,
                audit.changed.is_empty()
            )
        }
        AuditDetail::DashboardChanged {
            revision,
            deleted,
            name_changed,
            widgets_changed,
            ..
        } => {
            let changed_fields = match (*deleted, *name_changed, *widgets_changed) {
                (true, _, _) => r#"["lifecycleStatus"]"#,
                (false, true, true) => r#"["name","widgets"]"#,
                (false, true, false) => r#"["name"]"#,
                (false, false, true) => r#"["widgets"]"#,
                (false, false, false) => "[]",
            };
            let no_op = !deleted && !name_changed && !widgets_changed;
            format!(r#", "revision":{revision},"noOp":{no_op},"changedFields":{changed_fields}"#)
        }
        AuditDetail::TelemetryExportPrepared(export) => {
            let resolution = match export.resolution {
                Resolution::Raw => "RAW",
                Resolution::Minute => "MINUTE",
                Resolution::Hour => "HOUR",
            };
            let aggregate = match export.aggregate {
                None => "null",
                Some(Aggregate::Min) => r#""min""#,
                Some(Aggregate::Max) => r#""max""#,
                Some(Aggregate::Avg) => r#""avg""#,
                Some(Aggregate::Count) => r#""count""#,
            };
            let streams = export
                .streams
                .iter()
                .filter(|key| valid_stream_key(key))
                .take(64)
                .map(|key| format!(r#""{key}""#))
                .collect::<Vec<_>>()
                .join(",");
            let coverage = export.coverage.map_or_else(|| "null".to_owned(), range);
            format!(
                r#", "export_status":"PREPARED","row_count":{},"byte_count":{},"streams":[{streams}],"resolution":"{resolution}","aggregate":{aggregate},"requested_range":{},"coverage_range":{coverage}"#,
                export.row_count,
                export.byte_count,
                range(export.requested)
            )
        }
        AuditDetail::EventAcknowledged { revision, .. }
        | AuditDetail::EventResolved { revision, .. } => {
            format!(r#", "revision_after":{revision}"#)
        }
        AuditDetail::DeviceRegistered {
            template_version_id,
            actuator_count,
            ..
        } => format!(
            r#", "template_version_id":"{template_version_id}","actuator_count":{actuator_count}"#
        ),
        AuditDetail::DeviceMetadataPatched {
            revision_before,
            revision_after,
            changed_fields,
            no_op,
            ..
        } => {
            // Audit metadata chỉ giữ revision, outcome và tên field allowlist; không lưu giá trị mới/cũ.
            let diff = changed_fields
                .iter()
                .map(|field| format!("\"{}\"", field.as_str()))
                .collect::<Vec<_>>()
                .join(",");
            format!(
                r#", "revision_before":{revision_before},"revision_after":{revision_after},"noOp":{no_op},"diff":[{diff}]"#
            )
        }
        AuditDetail::NotificationRead { .. } => {
            r#", "http_projection_version":1,"entry_point":"POST /api/v1/notifications/{id}/read""#
                .to_owned()
        }
        AuditDetail::LoginSucceeded { limited, .. } => format!(r#", "limited":{limited}"#),
        AuditDetail::PasswordChanged { .. }
        | AuditDetail::TemporaryPasswordReset { .. }
        | AuditDetail::TemporaryAccountCreated { .. } => r#", "secret_changed":true"#.to_owned(),
        AuditDetail::MembershipResetAdmitted {
            revision_before,
            revision_after,
            ..
        }
        | AuditDetail::InvitationRevoked {
            revision_before,
            revision_after,
            ..
        }
        | AuditDetail::TemplateDraftChanged {
            revision_before,
            revision_after,
            ..
        } => format!(r#", "revision_before":{revision_before},"revision_after":{revision_after}"#),
        AuditDetail::TemplatePublished {
            template_id,
            version_number,
            revision_before,
            revision_after,
            ..
        } => format!(
            r#", "template_id":"{template_id}","version_number":{version_number},"revision_before":{revision_before},"revision_after":{revision_after}"#
        ),
        AuditDetail::PreferencesChanged {
            revision_before,
            revision_after,
            timezone_changed,
            ..
        } => format!(
            r#", "revision_before":{revision_before},"revision_after":{revision_after},"timezone_changed":{timezone_changed}"#
        ),
        AuditDetail::WorkspacePushPreferenceChanged {
            revision_before,
            revision_after,
            push_enabled_changed,
            min_severity_changed,
            ..
        } => {
            // Chỉ ghi tên field từ allowlist, không chiếu trạng thái installation hay thông tin provider.
            let mut fields = Vec::new();
            if *push_enabled_changed {
                fields.push(r#""pushEnabled""#);
            }
            if *min_severity_changed {
                fields.push(r#""minSeverity""#);
            }
            let no_op = fields.is_empty();
            let diff = fields.join(",");
            format!(
                r#", "http_projection_version":1,"entry_point":"PATCH /api/v1/me/workspace-notification-preferences","revision_before":{revision_before},"revision_after":{revision_after},"noOp":{no_op},"diff":[{diff}]"#
            )
        }
        AuditDetail::InvitationCreated { role, .. }
        | AuditDetail::MembershipCreated { role, .. } => {
            format!(r#", "role":"{}""#, role_value(*role))
        }
        AuditDetail::InvitationAccepted {
            grant_generation, ..
        } => format!(r#", "grant_generation":{grant_generation}"#),
        AuditDetail::MembershipChanged(member) => {
            // Diff chỉ gồm tên trường từ domain allowlist; nội dung alias/email không vào audit.
            let diff = member
                .diff
                .iter()
                .map(|field| format!("\"{field}\""))
                .collect::<Vec<_>>()
                .join(",");
            format!(
                r#", "revision_before":{},"revision_after":{},"authorization_version_before":{},"authorization_version_after":{},"role_before":"{}","role_after":"{}","status_before":"{}","status_after":"{}","alias_changed":{},"noOp":{},"diff":[{}]"#,
                member.revision_before,
                member.revision_after,
                member.authorization_version_before,
                member.authorization_version_after,
                role_value(member.role_before),
                role_value(member.role_after),
                status_value(member.status_before),
                status_value(member.status_after),
                member.alias_changed,
                member.no_op,
                diff
            )
        }
        _ => String::new(),
    };
    // SUCCESS của use case đồng bộ chỉ là local COMMITTED, không hứa board/provider success.
    let result = if detail.outcome() == "FAILURE" {
        "DENIED"
    } else {
        "COMMITTED"
    };
    let actor_type = if has_actor { "USER" } else { "ANONYMOUS" };
    format!(
        r#"{{"schema_version":1,"phase":"MUTATION","result":"{result}","actor_type":"{actor_type}"{fields}}}"#
    )
}
