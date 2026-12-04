//! Ghi receipt, history, latest và event sau khi khóa cùng workspace và Device.

use crate::{PgUnitOfWork, storage_error};
use chrono::SecondsFormat;
use iot_application::{
    error::ApplicationError,
    telemetry_history::StoredValue,
    telemetry_ingest::{
        FencedTelemetry, IngestPoint, TelemetryIdentity, TelemetryIngress, TelemetryTransaction,
    },
};
use iot_domain::{
    telemetry_time::{TelemetryQuality, TelemetryTimeBasis},
    template::StreamType,
};
use uuid::Uuid;

impl TelemetryTransaction for PgUnitOfWork {
    /// Giữ thứ tự khóa Workspace → Device → runtime → credential/boot và so lại generation.
    async fn fence_telemetry(
        &mut self,
        ingress: &TelemetryIngress,
    ) -> Result<Option<FencedTelemetry>, ApplicationError> {
        let workspace_exists: Option<Uuid> = sqlx::query_scalar(
            "SELECT workspace_id FROM workspaces WHERE workspace_id=$1 AND status='ACTIVE' FOR SHARE",
        ).bind(ingress.workspace).fetch_optional(&mut *self.transaction).await.map_err(storage_error)?;
        if workspace_exists.is_none() {
            return Ok(None);
        }
        let template_version: Option<Uuid> = sqlx::query_scalar(
            "SELECT template_version_id FROM devices
             WHERE workspace_id=$1 AND device_id=$2 AND lifecycle_status='ACTIVE' FOR UPDATE",
        )
        .bind(ingress.workspace)
        .bind(ingress.device)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let Some(template_version) = template_version else {
            return Ok(None);
        };
        let boot = ingress.boot.to_string();
        let runtime: Option<Uuid> = sqlx::query_scalar(
            "SELECT device_id FROM device_runtime WHERE workspace_id=$1 AND device_id=$2
               AND current_boot_id=$3 AND connection_generation=$4 FOR UPDATE",
        )
        .bind(ingress.workspace)
        .bind(ingress.device)
        .bind(&boot)
        .bind(ingress.connection_generation)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        if runtime.is_none() {
            return Ok(None);
        }
        // Bind cả generation của boot và credential để packet cũ không dùng active row mới.
        let floor: Option<i64> = sqlx::query_scalar(
            "SELECT b.source_sequence_floor FROM device_credentials c JOIN device_boot_sessions b
               ON (b.workspace_id,b.device_id,b.credential_generation)
                  =(c.workspace_id,c.device_id,c.credential_generation)
             WHERE c.workspace_id=$1 AND c.device_id=$2 AND c.credential_generation=$3
               AND c.credential_state='ACTIVE' AND c.revoked_at IS NULL AND b.boot_id=$4
               AND b.connection_generation=$5 AND b.retired_at IS NULL
             FOR SHARE OF c FOR UPDATE OF b",
        )
        .bind(ingress.workspace)
        .bind(ingress.device)
        .bind(ingress.credential_generation)
        .bind(boot)
        .bind(ingress.connection_generation)
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        Ok(floor.map(|source_sequence_floor| FencedTelemetry {
            template_version,
            source_sequence_floor,
        }))
    }

    /// So receipt theo composite identity; raw history không cần còn tồn tại khi retry.
    async fn telemetry_receipt(
        &mut self,
        ingress: &TelemetryIngress,
        message: Uuid,
    ) -> Result<Option<[u8; 32]>, ApplicationError> {
        let digest: Option<Vec<u8>> = sqlx::query_scalar(
            "SELECT payload_digest FROM telemetry_receipts
             WHERE workspace_id=$1 AND device_id=$2 AND boot_id=$3 AND message_id=$4",
        )
        .bind(ingress.workspace)
        .bind(ingress.device)
        .bind(ingress.boot.to_string())
        .bind(message.to_string())
        .fetch_optional(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        digest
            .map(|d| d.try_into().map_err(|_| ApplicationError::Unavailable))
            .transpose()
    }

    /// Cấp ingestion sequence dưới khóa runtime và giữ receipt/outbox cùng commit với whole envelope.
    async fn insert_telemetry(
        &mut self,
        ingress: &TelemetryIngress,
        identity: &TelemetryIdentity,
        fence: &FencedTelemetry,
        points: &[IngestPoint],
    ) -> Result<(), ApplicationError> {
        let first = points.first().ok_or(ApplicationError::InvalidInput)?;
        let (effective, basis) = match first.time.time_basis {
            TelemetryTimeBasis::Device => (
                identity.observed_at.ok_or(ApplicationError::InvalidInput)?,
                "DEVICE",
            ),
            TelemetryTimeBasis::Server => (ingress.received_at, "SERVER"),
        };
        let sequence: i64 = sqlx::query_scalar(
            "UPDATE device_runtime SET ingestion_sequence=ingestion_sequence+1
             WHERE workspace_id=$1 AND device_id=$2 RETURNING ingestion_sequence",
        )
        .bind(ingress.workspace)
        .bind(ingress.device)
        .fetch_one(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let boot = ingress.boot.to_string();
        let message = identity.message.to_string();
        let envelope = Uuid::new_v4();
        sqlx::query(
            "INSERT INTO telemetry_receipts(workspace_id,device_id,boot_id,message_id,
                     source_sequence,payload_digest,first_received_at,ingestion_sequence)
                     VALUES($1,$2,$3,$4,$5,$6,$7,$8)",
        )
        .bind(ingress.workspace)
        .bind(ingress.device)
        .bind(&boot)
        .bind(&message)
        .bind(identity.sequence)
        .bind(&identity.digest[..])
        .bind(ingress.received_at)
        .bind(sequence)
        .execute(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        sqlx::query(
            "INSERT INTO telemetry_envelopes(workspace_id,envelope_id,device_id,boot_id,message_id,
                     observed_at,received_at,effective_at,time_basis,ingestion_sequence,point_count)
                     VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11)",
        )
        .bind(ingress.workspace)
        .bind(envelope)
        .bind(ingress.device)
        .bind(&boot)
        .bind(&message)
        .bind(identity.observed_at)
        .bind(ingress.received_at)
        .bind(effective)
        .bind(basis)
        .bind(sequence)
        .bind(i32::try_from(points.len()).map_err(|_| ApplicationError::InvalidInput)?)
        .execute(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let mut all_ids = Vec::with_capacity(points.len());
        let mut eligible_ids = Vec::new();
        let mut classifications = self
            .threshold_point_provenance
            .then(|| Vec::with_capacity(points.len()));
        for (index, point) in points.iter().enumerate() {
            let index = i32::try_from(index).map_err(|_| ApplicationError::InvalidInput)?;
            let (numeric, boolean, text) = match &point.value {
                Some(StoredValue::Number(value)) => (Some(*value), None, None),
                Some(StoredValue::Boolean(value)) => (None, Some(*value), None),
                Some(StoredValue::Text(value)) => (None, None, Some(value.as_str())),
                None => (None, None, None),
            };
            let quality = match point.time.quality {
                TelemetryQuality::Good => "GOOD",
                TelemetryQuality::Null => "NULL",
                TelemetryQuality::ServerTime => "SERVER_TIME",
            };
            let data_type = match point.data_type {
                StreamType::Number => "NUMBER",
                StreamType::Boolean => "BOOLEAN",
                StreamType::String => "STRING",
                StreamType::Enum => "ENUM",
            };
            // Cùng thuật toán point UUID với history, từ composite identity thay vì giá trị mẫu.
            let point_id: Uuid = sqlx::query_scalar(
                "INSERT INTO telemetry_points(workspace_id,envelope_id,point_index,device_id,stream_key,
                 observed_at,event_at,quality,value_type,numeric_value,boolean_value,text_value)
                 VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12)
                 RETURNING encode(substring(sha256(uuid_send(envelope_id)||int4send(point_index)) from 1 for 16),'hex')::uuid",
            ).bind(ingress.workspace).bind(envelope).bind(index).bind(ingress.device).bind(&point.key)
                .bind(identity.observed_at).bind(effective).bind(quality).bind(data_type)
                .bind(numeric).bind(boolean).bind(text)
                .fetch_one(&mut *self.transaction).await.map_err(storage_error)?;
            all_ids.push(point_id);
            let advanced = if effective <= ingress.received_at {
                let eligibility = if point.time.initially_rule_eligible {
                    "ELIGIBLE"
                } else if quality == "GOOD" {
                    "STALE"
                } else {
                    quality
                };
                // Dùng mẫu đang giữ để so effectiveAt; bằng nhau giữ winner commit đầu.
                // Định kiểu bind ngay trong SELECT để marker/timestamp cũng có kiểu ở nhánh conflict.
                sqlx::query(
                    "INSERT INTO device_latest_values AS latest(workspace_id,device_id,template_version_id,
                       stream_key,latest_marker_sequence,latest_received_at,latest_value,
                       rule_eligible_marker_sequence,rule_value,eligibility_reason)
                     SELECT $1::uuid,$2::uuid,$3::uuid,$4::text,$5::bigint,$6::timestamptz,v,
                            CASE WHEN $10::text='ELIGIBLE' THEN $5::bigint END,
                            CASE WHEN $10::text='ELIGIBLE' THEN v END,$10::text
                     FROM (SELECT coalesce(to_jsonb($7::float8),to_jsonb($8::boolean),to_jsonb($9::text)) AS v) input_value
                     ON CONFLICT(workspace_id,device_id,stream_key) DO UPDATE SET
                       latest_marker_sequence=excluded.latest_marker_sequence,latest_received_at=excluded.latest_received_at,
                       latest_value=excluded.latest_value,rule_eligible_marker_sequence=excluded.rule_eligible_marker_sequence,
                       rule_value=excluded.rule_value,eligibility_reason=excluded.eligibility_reason
                     WHERE latest.latest_received_at<=excluded.latest_received_at AND $11::timestamptz >
                       (SELECT prior.effective_at FROM telemetry_envelopes prior
                        WHERE prior.workspace_id=$1 AND prior.device_id=$2
                          AND prior.ingestion_sequence=latest.latest_marker_sequence)",
                ).bind(ingress.workspace).bind(ingress.device).bind(fence.template_version).bind(&point.key)
                    .bind(sequence).bind(ingress.received_at).bind(numeric).bind(boolean).bind(text)
                    .bind(eligibility).bind(effective)
                    .execute(&mut *self.transaction).await.map_err(storage_error)?.rows_affected() == 1
            } else {
                false
            };
            let eligible = advanced && point.time.initially_rule_eligible;
            if eligible {
                eligible_ids.push(point_id);
            }
            if let Some(classifications) = &mut classifications {
                classifications.push(match (advanced, eligible) {
                    (true, true) => "ELIGIBLE",
                    (true, false) => "UNUSABLE_MARKER",
                    (false, _) => "HISTORY_ONLY",
                });
            }
        }
        if let Some(classifications) = classifications {
            // Chốt kết quả UPDATE gốc; reader không suy luận lại từ latest đã thay đổi.
            sqlx::query(
                "INSERT INTO public.rule_threshold_point_provenance
                    (workspace_id,device_id,envelope_id,point_index,schema_version,classification)
                 SELECT $1,$2,$3,(p.position-1)::integer,1,p.classification
                 FROM unnest($4::text[]) WITH ORDINALITY AS p(classification,position)",
            )
            .bind(ingress.workspace)
            .bind(ingress.device)
            .bind(envelope)
            .bind(&classifications)
            .execute(&mut *self.transaction)
            .await
            .map_err(storage_error)?;
        }
        sqlx::query(
            "UPDATE device_boot_sessions SET last_source_sequence=greatest(last_source_sequence,$4)
                     WHERE workspace_id=$1 AND device_id=$2 AND boot_id=$3",
        )
        .bind(ingress.workspace)
        .bind(ingress.device)
        .bind(&boot)
        .bind(identity.sequence)
        .execute(&mut *self.transaction)
        .await
        .map_err(storage_error)?;
        let event = Uuid::new_v4();
        // Chỉ commit metadata phiên bản 1, consumer delivery được cài ở pipeline riêng.
        sqlx::query("INSERT INTO outbox_events(outbox_event_id,workspace_id,event_key,event_type,payload_schema_version,payload)
                     VALUES($1,$2,$3,'telemetry.stored',1,jsonb_build_object(
                         'eventId',$1::uuid,'workspaceId',$2::uuid,'deviceId',$4::uuid,'envelopeId',$5::uuid,
                         'bootId',$6::text,'messageId',$7::text,'pointIds',$8::uuid[],
                         'eligiblePointIds',$9::uuid[],'receivedAt',$10::text))")
            .bind(event).bind(ingress.workspace).bind(format!("telemetry.stored:{envelope}"))
            .bind(ingress.device).bind(envelope).bind(boot).bind(message).bind(all_ids).bind(eligible_ids)
            .bind(ingress.received_at.to_rfc3339_opts(SecondsFormat::Millis,true))
            .execute(&mut *self.transaction).await.map_err(storage_error)?;
        Ok(())
    }
}
