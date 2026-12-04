//! Literal số chính xác cho template ENUM; không dùng float làm identity hoặc đưa JSON framework vào core.

/// Chuỗi JSON number canonical bảo toàn decimal; các cách viết cùng giá trị có cùng identity.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct DecimalLiteral(String);

impl DecimalLiteral {
    /**
     * So sánh giá trị decimal chính xác cho điều kiện NUMBER, không làm tròn qua float8.
     * Input
     * Param: self — literal bên trái đã chuẩn hóa.
     * Param: other — literal bên phải đã chuẩn hóa.
     * Output: thứ tự số học, độc lập với thứ tự chuỗi canonical dùng cho identity.
     */
    #[must_use]
    pub fn numeric_cmp(&self, other: &Self) -> std::cmp::Ordering {
        use std::cmp::Ordering;

        let (left_sign, left_digits, left_places) = self.numeric_parts();
        let (right_sign, right_digits, right_places) = other.numeric_parts();
        match left_sign.cmp(&right_sign) {
            Ordering::Equal if left_sign != 0 => {
                // Cùng bậc thập phân thì hệ số canonical so theo chữ số; phần đuôi ngầm là số 0.
                let magnitude = left_places
                    .cmp(&right_places)
                    .then_with(|| left_digits.cmp(right_digits));
                if left_sign < 0 {
                    magnitude.reverse()
                } else {
                    magnitude
                }
            }
            sign_order => sign_order,
        }
    }

    /**
     * Tách dấu, hệ số và bậc decimal để so sánh mà không mở rộng các số mũ lớn.
     * Input
     * Param: self — literal sinh từ bộ chuẩn hóa `DecimalLiteral`.
     * Output: dấu −1/0/1, chữ số hệ số và vị trí dấu thập phân tương đối.
     */
    fn numeric_parts(&self) -> (i8, &str, i64) {
        if self.0 == "0" {
            return (0, "0", 0);
        }
        let (sign, unsigned) = self
            .0
            .strip_prefix('-')
            .map_or((1, self.0.as_str()), |text| (-1, text));
        let (digits, exponent) =
            unsigned
                .split_once('e')
                .map_or((unsigned, 0), |(digits, exponent)| {
                    (
                        digits,
                        exponent.parse::<i64>().expect("canonical decimal exponent"),
                    )
                });
        let length = i64::try_from(digits.len()).expect("canonical decimal digit count");
        (sign, digits, length + exponent)
    }

    /**
     * Kiểm cú pháp JSON number và chuẩn hóa hệ số/số mũ bằng chuỗi để không mất integer precision.
     * Input
     * Param: text — token số nguyên bản, không bao gồm khoảng trắng hoặc dấu nháy JSON string.
     * Output: literal exact trong miền numeric PostgreSQL hoặc None khi syntax/range không phù hợp.
     * Không tính toán bằng float; cận131072 chữ số phần nguyên/16383 phần thập phân theo PostgreSQL 17 đã công bố.
     */
    #[must_use]
    pub fn new(text: &str) -> Option<Self> {
        let negative = text.starts_with('-');
        let unsigned = text.strip_prefix('-').unwrap_or(text);
        let (mantissa, exponent) = match unsigned.split_once(['e', 'E']) {
            Some((mantissa, exponent)) => (mantissa, exponent.parse::<i64>().ok()?),
            None => (unsigned, 0),
        };
        let (whole, fraction) = match mantissa.split_once('.') {
            Some((whole, fraction)) if !fraction.is_empty() => (whole, fraction),
            Some(_) => return None,
            None => (mantissa, ""),
        };
        if whole.is_empty()
            || !whole.bytes().all(|byte| byte.is_ascii_digit())
            || !fraction.bytes().all(|byte| byte.is_ascii_digit())
            || (whole.len() > 1 && whole.starts_with('0'))
        {
            return None;
        }
        let joined = format!("{whole}{fraction}");
        let significant = joined.trim_start_matches('0');
        if significant.is_empty() {
            // JSONB equality không phân biệt âm0 hoặc số chữ số0; giữ một identity duy nhất.
            return Some(Self("0".to_owned()));
        }
        let digits = significant.trim_end_matches('0');
        let trailing = i64::try_from(significant.len() - digits.len()).ok()?;
        let scale = i64::try_from(fraction.len()).ok()?;
        let exponent = exponent.checked_sub(scale)?.checked_add(trailing)?;
        let integer_digits = i64::try_from(digits.len()).ok()?.checked_add(exponent)?;
        if integer_digits > 131_072 || exponent < -16_383 {
            return None;
        }
        let sign = if negative { "-" } else { "" };
        let canonical = if exponent == 0 {
            format!("{sign}{digits}")
        } else {
            format!("{sign}{digits}e{exponent}")
        };
        Some(Self(canonical))
    }

    /// Trả JSON number đã kiểm, không có dấu nháy hoặc cú pháp SQL; adapter vẫn phải bind khi ghi JSONB.
    #[must_use]
    pub fn json_number(&self) -> &str {
        &self.0
    }

    /**
     * Chiếu sang float8 cho bounds của kênh NUMBER; identity ENUM vẫn dùng decimal exact.
     * Output: float hữu hạn khác0 với literal khác0, hoặc None khi overflow/underflow.
     * Projection không thay đổi literal lưu trữ; không dùng giá trị này để dedupe ENUM.
     */
    #[must_use]
    pub fn finite_float(&self) -> Option<f64> {
        let value = self.0.parse::<f64>().ok()?;
        (value.is_finite() && (value != 0.0 || self.0 == "0")).then_some(value)
    }
}
