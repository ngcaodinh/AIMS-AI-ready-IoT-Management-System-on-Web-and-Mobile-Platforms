//! FEAT-TN-015: mã hóa cell CSV đã phân kiểu, độc lập với DB, HTTP và audit.

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum TelemetryCsvCell<'a> {
    Text(&'a str),
    Number(f64),
    Count(u64),
    Boolean(bool),
    Empty,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NonFiniteCsvNumber;

/**
 * Mã hóa một record FEAT-TN-015 với quote-all và CRLF; caller cấp đúng thứ tự trường.
 *
 * # Input
 * Param: cells — các field được phân kiểu, bao gồm metadata text từ nguồn bên ngoài.
 *
 * # Output
 * Trả record hoàn chỉnh, hoặc lỗi nếu number chưa hợp lệ; caller chỉ thêm BOM một lần cho cả tệp.
 */
pub fn encode_csv_record(cells: &[TelemetryCsvCell<'_>]) -> Result<String, NonFiniteCsvNumber> {
    let mut record = String::new();
    for (index, cell) in cells.iter().enumerate() {
        if index != 0 {
            record.push(',');
        }
        record.push('"');
        match cell {
            TelemetryCsvCell::Text(text) => append_csv_text(&mut record, text),
            TelemetryCsvCell::Number(number) if number.is_finite() => {
                // Chuẩn hóa zero âm thành biểu diễn zero của contract.
                let number = if *number == 0.0 { 0.0 } else { *number };
                record.push_str(&number.to_string());
            }
            TelemetryCsvCell::Number(_) => return Err(NonFiniteCsvNumber),
            TelemetryCsvCell::Count(count) => record.push_str(&count.to_string()),
            TelemetryCsvCell::Boolean(boolean) => {
                record.push_str(if *boolean { "true" } else { "false" })
            }
            TelemetryCsvCell::Empty => {}
        }
        record.push('"');
    }
    record.push_str("\r\n");
    Ok(record)
}

/**
 * Thêm text đã vô hiệu hóa công thức, giữ nguyên nội dung để giải mã prefix một lần.
 *
 * # Input
 * Param: record — record đang xây dựng sau dấu nháy mở.
 * Param: text — text gốc chưa quote.
 */
fn append_csv_text(record: &mut String, text: &str) {
    let first_visible = text
        .trim_start_matches(|character: char| character.is_whitespace() || character == '\u{feff}')
        .chars()
        .next();
    if text.starts_with("text:")
        || text.starts_with(['\t', '\r', '\n'])
        || matches!(
            first_visible,
            Some('=' | '+' | '-' | '@' | '＝' | '＋' | '－' | '＠')
        )
    {
        record.push_str("text:");
    }
    for character in text.chars() {
        if character == '"' {
            record.push('"');
        }
        record.push(character);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Giữ zero, số âm, giá trị thiếu và quote/newline của text.
    #[test]
    fn preserves_types_and_quotes_embedded_delimiters() {
        use TelemetryCsvCell::{Boolean, Empty, Number, Text};
        let row = encode_csv_record(&[
            Number(-0.0),
            Number(-12.5),
            Empty,
            Boolean(false),
            Text("a,\"b\"\n"),
        ]);
        assert_eq!(
            row,
            Ok("\"0\",\"-12.5\",\"\",\"false\",\"a,\"\"b\"\"\n\"\r\n".to_owned())
        );
    }

    /// Vô hiệu hóa công thức text và phân biệt literal đã bắt đầu bằng prefix.
    #[test]
    fn protects_text_without_modifying_the_original_payload() {
        for text in [
            "=1+1",
            " \u{feff}＠literal",
            "\tplain",
            "\rplain",
            "\nplain",
            "text:plain",
            "-12.5",
        ] {
            let record = encode_csv_record(&[TelemetryCsvCell::Text(text)]).unwrap();
            assert_eq!(record, format!("\"text:{text}\"\r\n"));
        }
        assert_eq!(
            encode_csv_record(&[TelemetryCsvCell::Number(f64::NAN)]),
            Err(NonFiniteCsvNumber)
        );
    }
}
