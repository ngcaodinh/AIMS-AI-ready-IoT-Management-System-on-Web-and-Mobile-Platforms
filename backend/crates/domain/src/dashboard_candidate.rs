//! Các bất biến ngoài JSON Schema của candidate dashboard v1.

use crate::template::{ChannelKind, StreamDirection, StreamDraft, StreamType, StreamValue};
use std::collections::BTreeSet;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct WidgetLayout {
    pub x: u16,
    pub y: u16,
    pub width: u16,
    pub height: u16,
}

#[derive(Clone, Copy)]
pub enum WidgetKind<'a> {
    Value,
    Gauge(Option<(f64, f64)>),
    Status,
    Presence,
    Chart,
    Switch,
    Button(&'a StreamValue),
}

/// Binding tồn tại trong scope, do application resolve trước khi validate candidate.
pub enum AuthorizedBinding<'a> {
    Presence,
    Stream(&'a StreamDraft),
    Unavailable,
}

pub struct WidgetCandidate<'a> {
    pub id: &'a str,
    pub mobile_order: u32,
    pub layout: WidgetLayout,
    pub kind: WidgetKind<'a>,
    pub binding: AuthorizedBinding<'a>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum WidgetIssue {
    TooMany,
    InvalidId,
    DuplicateId,
    InvalidOrder,
    DuplicateOrder,
    OutOfGrid,
    Overlap,
    InvalidGaugeBounds,
    BindingUnavailable,
}

impl WidgetLayout {
    /// Kiểm biên 12 cột và 1000 hàng, widen trước cộng để loại overflow.
    fn in_grid(self) -> bool {
        self.width > 0
            && self.height > 0
            && u32::from(self.x) + u32::from(self.width) <= 12
            && u32::from(self.y) + u32::from(self.height) <= 1000
    }

    /// So hình chữ nhật half-open; cạnh chạm nhau không được tính là overlap.
    fn overlaps(self, other: Self) -> bool {
        self.x < other.x + other.width
            && other.x < self.x + self.width
            && self.y < other.y + other.height
            && other.y < self.y + self.height
    }
}

/// Kiểm giá trị BUTTON theo capability pin; type/range sai không được clamp hay coerce.
fn button_matches(stream: &StreamDraft, value: &StreamValue) -> bool {
    match (stream.data_type, value) {
        (StreamType::Number, StreamValue::Number(number)) => {
            number.finite_float().is_some_and(|v| {
                stream.minimum.is_none_or(|min| v >= min)
                    && stream.maximum.is_none_or(|max| v <= max)
            })
        }
        (StreamType::Boolean, StreamValue::Boolean(_)) => true,
        (StreamType::Enum, StreamValue::Text(_)) => stream.enum_values.contains(value),
        _ => false,
    }
}

/// Áp ma trận sáu kiểu, tách STATUS Presence và kiểm capability SET_VALUE của control.
fn compatible(widget: &WidgetCandidate<'_>) -> bool {
    let stream = match (&widget.kind, &widget.binding) {
        (WidgetKind::Presence, AuthorizedBinding::Presence) => return true,
        (_, AuthorizedBinding::Stream(stream)) => *stream,
        _ => return false,
    };
    let readable = stream.direction != StreamDirection::Write;
    let writable = stream.direction != StreamDirection::Read
        && stream.channel_kind == ChannelKind::State
        && stream.safe_value.is_some();
    match widget.kind {
        WidgetKind::Value => readable,
        WidgetKind::Gauge(_) | WidgetKind::Chart => {
            readable && stream.data_type == StreamType::Number
        }
        WidgetKind::Status => {
            readable && matches!(stream.data_type, StreamType::Boolean | StreamType::Enum)
        }
        WidgetKind::Switch => writable && stream.data_type == StreamType::Boolean,
        WidgetKind::Button(value) => writable && button_matches(stream, value),
        WidgetKind::Presence => false,
    }
}

/// Kiểm toàn bộ candidate trước CAS để một widget sai không ghi một phần dashboard.
pub fn validate_candidate(widgets: &[WidgetCandidate<'_>]) -> Result<(), WidgetIssue> {
    validate_placement(
        widgets
            .iter()
            .map(|widget| (widget.id, widget.mobile_order, widget.layout)),
    )?;
    for widget in widgets {
        validate_widget_binding(widget)?;
    }
    Ok(())
}

/// Kiểm loại widget và capability đã resolve mà không tính lại layout của cả dashboard.
pub fn validate_widget_binding(widget: &WidgetCandidate<'_>) -> Result<(), WidgetIssue> {
    if matches!(widget.kind, WidgetKind::Gauge(Some((min, max)))
        if !min.is_finite() || !max.is_finite() || min >= max)
    {
        return Err(WidgetIssue::InvalidGaugeBounds);
    }
    if !compatible(widget) {
        return Err(WidgetIssue::BindingUnavailable);
    }
    Ok(())
}

/// Kiểm giới hạn chung của aggregate trước khi tra quyền binding trong DB.
pub fn validate_placement<'a>(
    widgets: impl ExactSizeIterator<Item = (&'a str, u32, WidgetLayout)>,
) -> Result<(), WidgetIssue> {
    if widgets.len() > 20 {
        return Err(WidgetIssue::TooMany);
    }
    let mut ids = BTreeSet::new();
    let mut orders = BTreeSet::new();
    let mut layouts = Vec::with_capacity(widgets.len());
    for (id, order, layout) in widgets {
        if !(1..=64).contains(&id.len())
            || !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        {
            return Err(WidgetIssue::InvalidId);
        }
        if !ids.insert(id) {
            return Err(WidgetIssue::DuplicateId);
        }
        if order > i32::MAX as u32 {
            return Err(WidgetIssue::InvalidOrder);
        }
        if !orders.insert(order) {
            return Err(WidgetIssue::DuplicateOrder);
        }
        if !layout.in_grid() {
            return Err(WidgetIssue::OutOfGrid);
        }
        if layouts.iter().any(|other| layout.overlaps(*other)) {
            return Err(WidgetIssue::Overlap);
        }
        layouts.push(layout);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Candidate presence chuẩn có order sparse, phục vụ kiểm hình học và ID.
    fn presence(id: &str, order: u32, x: u16) -> WidgetCandidate<'_> {
        WidgetCandidate {
            id,
            mobile_order: order,
            layout: WidgetLayout {
                x,
                y: 0,
                width: 2,
                height: 2,
            },
            kind: WidgetKind::Presence,
            binding: AuthorizedBinding::Presence,
        }
    }

    /// Hai cạnh liền nhau hợp lệ; overlap và duplicate order làm hỏng toàn candidate.
    #[test]
    fn sparse_order_and_touching_layouts_remain_valid() {
        assert_eq!(
            validate_candidate(&[presence("first", 2, 0), presence("next", 20, 2)]),
            Ok(())
        );
        assert_eq!(
            validate_candidate(&[presence("first", 2, 0), presence("next", 20, 1)]),
            Err(WidgetIssue::Overlap)
        );
        assert_eq!(
            validate_candidate(&[presence("first", 2, 0), presence("next", 2, 2)]),
            Err(WidgetIssue::DuplicateOrder)
        );
        assert_eq!(
            validate_candidate(&[presence("first", 2, u16::MAX)]),
            Err(WidgetIssue::OutOfGrid)
        );
    }
}
