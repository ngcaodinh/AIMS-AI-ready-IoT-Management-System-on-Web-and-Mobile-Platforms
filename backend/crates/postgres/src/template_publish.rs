//! Immutable publication cùng origin marker native0013; không đọc root metadata mutable để sửa version đã pin.

use crate::{storage_error, template_values, PgUnitOfWork};
use iot_application::{error::ApplicationError, template_ports::NewTemplateVersion};
use iot_domain::template_snapshot::{PublishedTemplate, TemplateSnapshot};

/// Stage ghi snapshot cố định để không đưa nội dung database vào chẩn đoán.
#[derive(Clone, Copy)]
enum TemplatePublishStorageStage {
    ParentInsert,
    DefinitionInsert,
    EnumInsert,
    CapabilityInsert,
    RootCas,
}

impl TemplatePublishStorageStage {
    /**
     * Trả nhãn ASCII cố định tương ứng với thao tác ghi hiện hành.
     *
     * # Output
     * Nhãn nội bộ không chứa SQL, tham số hoặc giá trị do database trả về.
     */
    const fn label(self) -> &'static str {
        match self {
            Self::ParentInsert => "PARENT_INSERT",
            Self::DefinitionInsert => "DEFINITION_INSERT",
            Self::EnumInsert => "ENUM_INSERT",
            Self::CapabilityInsert => "CAPABILITY_INSERT",
            Self::RootCas => "ROOT_CAS",
        }
    }
}

/**
 * Giữ nguyên mapper storage và chỉ ghi stage cho lỗi trở thành HTTP 503.
 *
 * # Input
 * Param: stage — enum đóng của câu ghi snapshot hoặc CAS đang chạy.
 * Param: error — lỗi SQLx chỉ dùng cho mapper, tuyệt đối không format ra log.
 *
 * # Output
 * ApplicationError đã lọc theo quy tắc hiện hành để transaction rollback như cũ.
 *
 * Side effects: bản debug chỉ ghi stage cố định; riêng capability insert có thể kèm SQLSTATE/class allowlist vào stderr; bản release không ghi.
 */
fn map_template_publish_storage_error(
    stage: TemplatePublishStorageStage,
    error: sqlx::Error,
) -> ApplicationError {
    #[cfg(debug_assertions)]
    let capability_sqlstate = if matches!(stage, TemplatePublishStorageStage::CapabilityInsert) {
        Some(safe_template_publish_sqlstate(&error))
    } else {
        None
    };
    let mapped = storage_error(error);
    #[cfg(debug_assertions)]
    if matches!(
        &mapped,
        ApplicationError::Unavailable | ApplicationError::CommitUnknown
    ) {
        if let Some((sqlstate, class)) = capability_sqlstate {
            eprintln!(
                "TEMPLATE_PUBLISH_DIAGNOSTIC|{}|SQLSTATE={}|CLASS={}",
                stage.label(), sqlstate, class,
            );
        } else {
            eprintln!("TEMPLATE_PUBLISH_DIAGNOSTIC|{}", stage.label());
        }
    }

    #[cfg(not(debug_assertions))]
    let _ = stage;

    mapped
}

#[cfg(debug_assertions)]
fn safe_template_publish_sqlstate(error: &sqlx::Error) -> (&'static str, &'static str) {
    let Some(code) = error.as_database_error().and_then(|database| database.code()) else {
        return ("UNKNOWN", "UNKNOWN");
    };
    match code.as_ref() {
        "23502" => ("23502", "23"),
        "23503" => ("23503", "23"),
        "23505" => ("23505", "23"),
        "23514" => ("23514", "23"),
        "40001" => ("40001", "40"),
        "40P01" => ("40P01", "40"),
        "25P02" => ("25P02", "25"),
        "42501" => ("42501", "42"),
        "P0001" => ("P0001", "P0"),
        _ => ("UNKNOWN", "UNKNOWN"),
    }
}

impl PgUnitOfWork {
    /**
     * Persist exact validated snapshot và tăng root revision atomically trước required audit của service.
     * Input
     * Param: before — root/draft dưới User→Workspace→Template lock đã current authorize/CAS.
     * Param: version — ID/version/digest/actor/clock do server cấp, không là authority từ client.
     * Output: metadata publication với revision draft nguồn và revision root sau publish.
     * Errors: storage/CAS rollback parent và mọi child chưa commit.
     */
    pub(super) async fn persist_template_publication(
        &mut self,
        before: &TemplateSnapshot,
        version: &NewTemplateVersion,
    ) -> Result<PublishedTemplate, ApplicationError> {
        /* Parent INSERT tạo native marker trước children. Bind revision của draft
         * đang khóa cùng nội dung snapshot để giữ đúng nguồn khi root tăng revision.
         */
        sqlx::query("INSERT INTO template_versions(workspace_id,template_version_id,template_id,version_number,name,model,published_at,published_by_user_id,content_digest,source_revision) VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)")
            .bind(before.workspace_id).bind(version.template_version_id).bind(before.template_id).bind(version.version_number).bind(&before.draft.draft().name).bind(&before.draft.draft().model).bind(version.published_at).bind(version.published_by_user_id).bind(version.content_digest.as_slice())
            .bind(before.revision)
            .execute(&mut *self.transaction).await.map_err(|error| {
                map_template_publish_storage_error(TemplatePublishStorageStage::ParentInsert, error)
            })?;
        for stream in &before.draft.draft().streams {
            let (default_kind, default_text) =
                template_values::optional_scalar_parts(stream.default_value.as_ref());
            // Snapshot từ validated memory dưới root fence, gồm cả loại kênh/direction, không lấy scope từ payload.
            sqlx::query("INSERT INTO datastream_definitions(workspace_id,template_version_id,stream_key,display_name,data_type,direction,channel_kind,unit,min_value,max_value,string_max_length,default_value) VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,CASE $12::text WHEN 'NUMBER' THEN $13::jsonb WHEN 'BOOLEAN' THEN to_jsonb($13::boolean) WHEN 'STRING' THEN to_jsonb($13::text) END)")
                .bind(before.workspace_id).bind(version.template_version_id).bind(&stream.key).bind(&stream.display_name).bind(template_values::stream_type_code(stream.data_type)).bind(template_values::direction_code(stream.direction)).bind(template_values::channel_kind_code(stream.channel_kind))
                .bind(&stream.unit).bind(stream.minimum).bind(stream.maximum).bind(stream.string_max_length)
                .bind(default_kind).bind(default_text).execute(&mut *self.transaction).await.map_err(|error| {
                    map_template_publish_storage_error(TemplatePublishStorageStage::DefinitionInsert, error)
                })?;
            for value in &stream.enum_values {
                let (kind, text) = template_values::scalar_parts(value);
                sqlx::query("INSERT INTO datastream_enum_values(workspace_id,template_version_id,stream_key,enum_value) VALUES($1,$2,$3,CASE $4::text WHEN 'NUMBER' THEN $5::jsonb ELSE to_jsonb($5::text) END)")
                    .bind(before.workspace_id).bind(version.template_version_id).bind(&stream.key).bind(kind).bind(text).execute(&mut *self.transaction).await.map_err(|error| {
                        map_template_publish_storage_error(TemplatePublishStorageStage::EnumInsert, error)
                    })?;
            }
            if let Some(value) = &stream.safe_value {
                let (kind, text) = template_values::scalar_parts(value);
                sqlx::query("INSERT INTO datastream_capabilities(workspace_id,template_version_id,stream_key,command_type,safe_value) VALUES($1,$2,$3,'SET_VALUE',CASE $4::text WHEN 'NUMBER' THEN $5::jsonb WHEN 'BOOLEAN' THEN to_jsonb($5::boolean) ELSE to_jsonb($5::text) END)")
                    .bind(before.workspace_id).bind(version.template_version_id).bind(&stream.key).bind(kind).bind(text).execute(&mut *self.transaction).await.map_err(|error| {
                        map_template_publish_storage_error(TemplatePublishStorageStage::CapabilityInsert, error)
                    })?;
            }
        }
        let changed=sqlx::query("UPDATE templates SET lifecycle_status='PUBLISHED',revision=$4,updated_at=$5 WHERE workspace_id=$1 AND template_id=$2 AND revision=$3 AND lifecycle_status='DRAFT'")
            .bind(before.workspace_id).bind(before.template_id).bind(before.revision).bind(version.template_revision).bind(version.published_at).execute(&mut *self.transaction).await.map_err(|error| {
                map_template_publish_storage_error(TemplatePublishStorageStage::RootCas, error)
            })?.rows_affected();
        if changed != 1 {
            return Err(ApplicationError::StaleRevision);
        }
        Ok(PublishedTemplate {
            workspace_id: before.workspace_id,
            template_id: before.template_id,
            template_version_id: version.template_version_id,
            version_number: version.version_number,
            source_revision: before.revision,
            template_revision: version.template_revision,
            published_at: version.published_at,
            content_digest: version.content_digest,
        })
    }
}
