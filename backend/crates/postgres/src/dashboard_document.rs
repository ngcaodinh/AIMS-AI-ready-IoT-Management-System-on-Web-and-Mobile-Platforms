//! Codec canonical của sáu loại widget dashboard v1, dùng chung cho HTTP và JSONB.

use iot_domain::{
    dashboard::{DashboardWidget, DashboardWidgetKind},
    dashboard_candidate::WidgetLayout,
    template::StreamValue,
    template_value::DecimalLiteral,
};
use serde::{Deserialize, Deserializer, Serialize, Serializer, de};
use sqlx::types::JsonValue;
use std::{fmt, marker::PhantomData};
use uuid::Uuid;

pub struct DashboardWidgetDocument(DashboardWidget);

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct WidgetFields {
    id: String,
    #[serde(rename = "type")]
    kind: WireKind,
    #[serde(deserialize_with = "object")]
    binding: Binding,
    #[serde(deserialize_with = "object")]
    layout: Layout,
    mobile_order: u32,
    #[serde(
        default,
        deserialize_with = "optional_object",
        skip_serializing_if = "Option::is_none"
    )]
    config: Option<Config>,
}

#[derive(Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
enum WireKind {
    Value,
    Gauge,
    Status,
    Switch,
    Button,
    Chart,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Binding {
    #[serde(deserialize_with = "device_id")]
    device_id: Uuid,
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    stream: Option<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Layout {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
}

#[derive(Serialize, Deserialize)]
#[serde(untagged)]
enum Config {
    Empty(Empty),
    Gauge(Gauge),
    Status(Status),
    Button(Button),
    Chart(Chart),
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Empty {}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Gauge {
    #[serde(serialize_with = "gauge_bound")]
    min: f64,
    #[serde(serialize_with = "gauge_bound")]
    max: f64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Status {
    source: StatusSource,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
enum StatusSource {
    Stream,
    Presence,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Button {
    value: JsonValue,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Chart {
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    window_seconds: Option<u32>,
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    resolution: Option<String>,
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    aggregate: Option<String>,
}

struct ObjectVisitor<T>(PhantomData<T>);

impl<'de, T: Deserialize<'de>> de::Visitor<'de> for ObjectVisitor<T> {
    type Value = T;

    /// Báo format object mà không phản chiếu input.
    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("a Dashboard configuration object")
    }

    /// Chỉ chuyển map vào Serde để loại bỏ deserialize struct từ mảng.
    fn visit_map<A: de::MapAccess<'de>>(self, map: A) -> Result<T, A::Error> {
        T::deserialize(de::value::MapAccessDeserializer::new(map))
    }
}

/// Bắt buộc JSON object trước khi decode widget, binding, layout hoặc config.
fn object<'de, D: Deserializer<'de>, T: Deserialize<'de>>(input: D) -> Result<T, D::Error> {
    input.deserialize_map(ObjectVisitor(PhantomData))
}

/// Field config có thể vắng, nhưng khi có phải là object.
fn optional_object<'de, D: Deserializer<'de>, T: Deserialize<'de>>(
    input: D,
) -> Result<Option<T>, D::Error> {
    object(input).map(Some)
}

/// Field optional có thể vắng; explicit null không phải giá trị hợp lệ.
fn present<'de, D: Deserializer<'de>, T: Deserialize<'de>>(
    input: D,
) -> Result<Option<T>, D::Error> {
    T::deserialize(input).map(Some)
}

/// Giữ dạng UUID gạch nối 36 ký tự đã dùng trong dashboard v1.
fn device_id<'de, D: Deserializer<'de>>(input: D) -> Result<Uuid, D::Error> {
    let value = String::deserialize(input)?;
    if value.len() == 36
        && let Ok(id) = Uuid::try_parse(&value)
    {
        return Ok(id);
    }
    Err(de::Error::custom("invalid Dashboard deviceId"))
}

/// Chỉ chấp nhận scalar có thể đối chiếu capability từ pin.
fn button_value(value: JsonValue) -> Option<StreamValue> {
    match value {
        JsonValue::Bool(value) => Some(StreamValue::Boolean(value)),
        JsonValue::String(value) => Some(StreamValue::Text(value)),
        JsonValue::Number(value) => {
            DecimalLiteral::new(&value.to_string()).map(StreamValue::Number)
        }
        _ => None,
    }
}

/// Ghi bound nguyên an toàn ở dạng integer canonical, tránh đổi shape fixture và client.
fn gauge_bound<S: Serializer>(value: &f64, serializer: S) -> Result<S::Ok, S::Error> {
    if value.abs() <= 9_007_199_254_740_991.0 && value.fract() == 0.0 {
        serializer.serialize_i64(*value as i64)
    } else {
        serializer.serialize_f64(*value)
    }
}

/// Kiểm đúng config của loại widget và chuẩn hóa config không có nội dung.
fn widget_kind(kind: WireKind, config: Option<Config>) -> Option<DashboardWidgetKind> {
    use DashboardWidgetKind as Domain;
    match (kind, config) {
        (WireKind::Value, None | Some(Config::Empty(_))) => Some(Domain::Value),
        (WireKind::Switch, None | Some(Config::Empty(_))) => Some(Domain::Switch),
        (WireKind::Status, Some(Config::Status(status))) => Some(match status.source {
            StatusSource::Stream => Domain::StatusStream,
            StatusSource::Presence => Domain::StatusPresence,
        }),
        (WireKind::Gauge, None | Some(Config::Empty(_))) => Some(Domain::Gauge(None)),
        (WireKind::Gauge, Some(Config::Gauge(gauge)))
            if gauge.min.is_finite() && gauge.max.is_finite() && gauge.min < gauge.max =>
        {
            Some(Domain::Gauge(Some((gauge.min, gauge.max))))
        }
        (WireKind::Button, Some(Config::Button(button))) => {
            button_value(button.value).map(Domain::Button)
        }
        (WireKind::Chart, None | Some(Config::Empty(_))) => Some(Domain::Chart {
            window_seconds: None,
            resolution: None,
            aggregate: None,
        }),
        (WireKind::Chart, Some(Config::Chart(chart)))
            if chart
                .window_seconds
                .is_none_or(|window| (1..=604_800).contains(&window))
                && matches!(
                    chart.resolution.as_deref(),
                    None | Some("RAW" | "MINUTE" | "HOUR")
                )
                && matches!(
                    chart.aggregate.as_deref(),
                    None | Some("min" | "max" | "avg" | "count")
                )
                && (chart.resolution.as_deref() != Some("RAW") || chart.aggregate.is_none()) =>
        {
            Some(Domain::Chart {
                window_seconds: chart.window_seconds,
                resolution: chart.resolution,
                aggregate: chart.aggregate,
            })
        }
        _ => None,
    }
}

impl<'de> Deserialize<'de> for DashboardWidgetDocument {
    /// Kiểm wire và JSONB cùng một đường, gồm sự có mặt của stream theo loại binding.
    fn deserialize<D: Deserializer<'de>>(input: D) -> Result<Self, D::Error> {
        let fields: WidgetFields = object(input)?;
        let kind = widget_kind(fields.kind, fields.config)
            .ok_or_else(|| de::Error::custom("invalid Dashboard widget configuration"))?;
        if fields.binding.stream.is_none() != matches!(kind, DashboardWidgetKind::StatusPresence) {
            return Err(de::Error::custom("invalid Dashboard widget binding"));
        }
        Ok(Self(DashboardWidget {
            id: fields.id,
            device_id: fields.binding.device_id,
            stream: fields.binding.stream,
            layout: WidgetLayout {
                x: fields.layout.x,
                y: fields.layout.y,
                width: fields.layout.w,
                height: fields.layout.h,
            },
            mobile_order: fields.mobile_order,
            kind,
        }))
    }
}

impl Serialize for DashboardWidgetDocument {
    /// Ghi cấu hình canonical, bỏ object rỗng và giữ kiểu của scalar BUTTON.
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use DashboardWidgetKind as Domain;
        let widget = &self.0;
        let (kind, config) = match &widget.kind {
            Domain::Value => (WireKind::Value, None),
            Domain::Switch => (WireKind::Switch, None),
            Domain::Gauge(bounds) => (
                WireKind::Gauge,
                bounds.map(|(min, max)| Config::Gauge(Gauge { min, max })),
            ),
            Domain::StatusStream | Domain::StatusPresence => (
                WireKind::Status,
                Some(Config::Status(Status {
                    source: if matches!(widget.kind, Domain::StatusPresence) {
                        StatusSource::Presence
                    } else {
                        StatusSource::Stream
                    },
                })),
            ),
            Domain::Button(value) => {
                let value = match value {
                    StreamValue::Boolean(value) => JsonValue::Bool(*value),
                    StreamValue::Text(value) => JsonValue::String(value.clone()),
                    StreamValue::Number(value) => value
                        .json_number()
                        .parse()
                        .map_err(serde::ser::Error::custom)?,
                };
                (WireKind::Button, Some(Config::Button(Button { value })))
            }
            Domain::Chart {
                window_seconds,
                resolution,
                aggregate,
            } => {
                let config = (window_seconds.is_some()
                    || resolution.is_some()
                    || aggregate.is_some())
                .then(|| {
                    Config::Chart(Chart {
                        window_seconds: *window_seconds,
                        resolution: resolution.clone(),
                        aggregate: aggregate.clone(),
                    })
                });
                (WireKind::Chart, config)
            }
        };
        WidgetFields {
            id: widget.id.clone(),
            kind,
            binding: Binding {
                device_id: widget.device_id,
                stream: widget.stream.clone(),
            },
            layout: Layout {
                x: widget.layout.x,
                y: widget.layout.y,
                w: widget.layout.width,
                h: widget.layout.height,
            },
            mobile_order: widget.mobile_order,
            config,
        }
        .serialize(serializer)
    }
}

impl From<DashboardWidget> for DashboardWidgetDocument {
    /// Bọc domain widget đã qua kiểm tra để ghi canonical JSONB hoặc trả HTTP.
    fn from(widget: DashboardWidget) -> Self {
        Self(widget)
    }
}

impl From<DashboardWidgetDocument> for DashboardWidget {
    /// Bỏ wrapper transport sau khi đã kiểm config theo loại.
    fn from(document: DashboardWidgetDocument) -> Self {
        document.0
    }
}
