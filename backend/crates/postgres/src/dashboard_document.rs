//! Codec cấu hình Dashboard v1 dùng chung cho HTTP và JSONB.

use iot_domain::{
    dashboard::{ValueBinding, ValueWidget},
    dashboard_candidate::WidgetLayout,
};
use serde::{Deserialize, Deserializer, Serialize, de};
use std::{fmt, marker::PhantomData};
use uuid::Uuid;

/// Biểu diễn canonical VALUE ở hai biên; từ chối trường lạ cả khi đọc JSONB.
#[derive(Serialize, Deserialize)]
#[serde(transparent)]
pub struct DashboardWidgetDocument(#[serde(deserialize_with = "deserialize_object")] WidgetFields);

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct WidgetFields {
    id: String,
    #[serde(rename = "type")]
    kind: WidgetKind,
    #[serde(deserialize_with = "deserialize_object")]
    binding: BindingDocument,
    #[serde(deserialize_with = "deserialize_object")]
    layout: LayoutDocument,
    mobile_order: u32,
    #[serde(
        rename = "config",
        default,
        skip_serializing,
        deserialize_with = "deserialize_object"
    )]
    _config: EmptyConfig,
}

#[derive(Serialize, Deserialize)]
enum WidgetKind {
    #[serde(rename = "VALUE")]
    Value,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct BindingDocument {
    #[serde(deserialize_with = "deserialize_device_id")]
    device_id: Uuid,
    stream: String,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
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

struct ObjectVisitor<T>(PhantomData<T>);

impl<'de, T: Deserialize<'de>> de::Visitor<'de> for ObjectVisitor<T> {
    type Value = T;

    /** Báo kiểu wire mong đợi mà không phản chiếu dữ liệu đầu vào. */
    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("a Dashboard configuration object")
    }

    /** Giữ kiểm field của cấu trúc Serde, sau khi đã chặn dạng mảng theo vị trí. */
    fn visit_map<A: de::MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
        T::deserialize(de::value::MapAccessDeserializer::new(map))
    }
}

/** Bắt buộc JSON object trước khi decode các field của widget, binding, layout hoặc config. */
fn deserialize_object<'de, D: Deserializer<'de>, T: Deserialize<'de>>(
    input: D,
) -> Result<T, D::Error> {
    input.deserialize_map(ObjectVisitor(PhantomData))
}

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
        Self(WidgetFields {
            id: widget.id,
            kind: WidgetKind::Value,
            binding: BindingDocument {
                device_id: widget.binding.device_id,
                stream: widget.binding.stream,
            },
            layout: LayoutDocument {
                x: widget.layout.x,
                y: widget.layout.y,
                width: widget.layout.width,
                height: widget.layout.height,
            },
            mobile_order: widget.mobile_order,
            _config: EmptyConfig::default(),
        })
    }
}

impl From<DashboardWidgetDocument> for ValueWidget {
    /** Chuyển document đã kiểm cấu trúc thành dữ liệu core cho use case. */
    fn from(document: DashboardWidgetDocument) -> Self {
        let DashboardWidgetDocument(fields) = document;
        Self {
            id: fields.id,
            binding: ValueBinding {
                device_id: fields.binding.device_id,
                stream: fields.binding.stream,
            },
            layout: WidgetLayout {
                x: fields.layout.x,
                y: fields.layout.y,
                width: fields.layout.width,
                height: fields.layout.height,
            },
            mobile_order: fields.mobile_order,
        }
    }
}
