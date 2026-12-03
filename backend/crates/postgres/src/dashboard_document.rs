//! Codec cấu hình Dashboard v1 dùng chung cho HTTP và JSONB.

use iot_domain::{
    dashboard::{ValueBinding, ValueWidget},
    dashboard_candidate::WidgetLayout,
};
use serde::{Deserialize, Deserializer, Serialize, de};
use uuid::Uuid;

/// Biểu diễn canonical VALUE ở hai biên; từ chối trường lạ cả khi đọc JSONB.
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DashboardWidgetDocument {
    id: String,
    #[serde(rename = "type")]
    kind: WidgetKind,
    #[serde(with = "BindingDocument")]
    binding: ValueBinding,
    #[serde(with = "LayoutDocument")]
    layout: WidgetLayout,
    mobile_order: u32,
    #[serde(rename = "config", default, skip_serializing)]
    _config: EmptyConfig,
}

#[derive(Serialize, Deserialize)]
enum WidgetKind {
    #[serde(rename = "VALUE")]
    Value,
}

#[derive(Serialize, Deserialize)]
#[serde(remote = "ValueBinding", rename_all = "camelCase", deny_unknown_fields)]
struct BindingDocument {
    #[serde(deserialize_with = "deserialize_device_id")]
    device_id: Uuid,
    stream: String,
}

#[derive(Serialize, Deserialize)]
#[serde(remote = "WidgetLayout", deny_unknown_fields)]
struct LayoutDocument {
    x: u16,
    y: u16,
    #[serde(rename = "w")]
    width: u16,
    #[serde(rename = "h")]
    height: u16,
}

/// Chỉ chấp nhận config vắng hoặc object rỗng, không giữ dữ liệu thừa trong domain.
#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct EmptyConfig {}

/** Đọc UUID dạng gạch nối 36 ký tự ở cả HTTP và JSONB, giữ format của Dashboard v1. */
fn deserialize_device_id<'de, D: Deserializer<'de>>(input: D) -> Result<Uuid, D::Error> {
    let value = String::deserialize(input)?;
    if value.len() == 36 {
        if let Ok(id) = Uuid::try_parse(&value) {
            return Ok(id);
        }
    }
    Err(de::Error::custom("invalid Dashboard deviceId"))
}

impl From<ValueWidget> for DashboardWidgetDocument {
    /** Tạo DTO lưu/trả canonical từ widget đã qua kiểm tra nghiệp vụ. */
    fn from(widget: ValueWidget) -> Self {
        Self {
            id: widget.id,
            kind: WidgetKind::Value,
            binding: widget.binding,
            layout: widget.layout,
            mobile_order: widget.mobile_order,
            _config: EmptyConfig::default(),
        }
    }
}

impl From<DashboardWidgetDocument> for ValueWidget {
    /** Chuyển document đã kiểm cấu trúc thành dữ liệu core cho use case. */
    fn from(document: DashboardWidgetDocument) -> Self {
        Self {
            id: document.id,
            binding: document.binding,
            layout: document.layout,
            mobile_order: document.mobile_order,
        }
    }
}
