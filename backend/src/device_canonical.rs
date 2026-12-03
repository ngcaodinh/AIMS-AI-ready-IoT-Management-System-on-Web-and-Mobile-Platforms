//! RFC 8785 cho wire đã qua strict parser. Receipt store sẽ giữ version cùng hash.

use serde_json::{Number, Value};
use sha2::{Digest, Sha256};

/** Format shortest decimal của parser theo ngưỡng fixed/scientific của ECMAScript. */
fn write_number(number: &Number, output: &mut Vec<u8>) {
    let rendered = number.to_string();
    let (negative, unsigned) = rendered
        .strip_prefix('-')
        .map_or((false, rendered.as_str()), |value| (true, value));
    let (mantissa, exponent) = unsigned
        .split_once(['e', 'E'])
        .map_or((unsigned, 0), |(m, e)| {
            (m, e.parse::<i32>().expect("serializer exponent"))
        });
    let digits = mantissa.replace('.', "");
    let without_leading = digits.trim_start_matches('0');
    let significant = without_leading.trim_end_matches('0');
    if significant.is_empty() {
        output.push(b'0');
        return;
    }
    if negative {
        output.push(b'-');
    }
    let decimal_at = mantissa.find('.').unwrap_or(mantissa.len()) as i32 + exponent
        - (digits.len() - without_leading.len()) as i32;
    let digits = significant.as_bytes();
    match decimal_at {
        -5..=0 => {
            output.extend_from_slice(b"0.");
            output.extend(std::iter::repeat_n(b'0', (-decimal_at) as usize));
            output.extend_from_slice(digits);
        }
        1..=21 => {
            let split = decimal_at as usize;
            if split >= digits.len() {
                output.extend_from_slice(digits);
                output.extend(std::iter::repeat_n(b'0', split - digits.len()));
            } else {
                output.extend_from_slice(&digits[..split]);
                output.push(b'.');
                output.extend_from_slice(&digits[split..]);
            }
        }
        _ => {
            output.push(digits[0]);
            if digits.len() > 1 {
                output.push(b'.');
                output.extend_from_slice(&digits[1..]);
            }
            output.push(b'e');
            let exponent = decimal_at - 1;
            if exponent >= 0 {
                output.push(b'+');
            }
            output.extend_from_slice(exponent.to_string().as_bytes());
        }
    }
}

/** Ghi JSON gọn, sort object theo UTF-16 và giữ nguyên thứ tự của các phần tử mảng. */
fn write_value(value: &Value, output: &mut Vec<u8>) -> serde_json::Result<()> {
    match value {
        Value::Number(number) => write_number(number, output),
        Value::Array(items) => {
            output.push(b'[');
            for (index, item) in items.iter().enumerate() {
                if index != 0 {
                    output.push(b',');
                }
                write_value(item, output)?;
            }
            output.push(b']');
        }
        Value::Object(fields) => {
            output.push(b'{');
            let mut fields: Vec<_> = fields.iter().collect();
            fields.sort_unstable_by(|(left, _), (right, _)| {
                left.encode_utf16().cmp(right.encode_utf16())
            });
            for (index, (key, value)) in fields.into_iter().enumerate() {
                if index != 0 {
                    output.push(b',');
                }
                serde_json::to_writer(&mut *output, key)?;
                output.push(b':');
                write_value(value, output)?;
            }
            output.push(b'}');
        }
        scalar => serde_json::to_writer(&mut *output, scalar)?,
    }
    Ok(())
}

/** Trả hash trên canonical bytes, không đưa giá trị wire vào log hoặc receipt. */
pub(super) fn body_hash(value: &Value) -> serde_json::Result<[u8; 32]> {
    let mut bytes = Vec::new();
    write_value(value, &mut bytes)?;
    Ok(Sha256::digest(bytes).into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::device_messages::TelemetryEnvelope;

    /// Golden contract phân biệt biểu diễn tương đương, array reorder và timestamp text.
    #[test]
    fn telemetry_jcs_matches_shared_digest_vectors() {
        let fixture: Value = serde_json::from_str(include_str!(
            "../../contracts/fixtures/api/telemetry.v1.json"
        ))
        .unwrap();
        let digest = |wire: &Value| {
            TelemetryEnvelope::parse(wire.as_str().unwrap().as_bytes())
                .unwrap()
                .body_hash()
                .unwrap()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect::<String>()
        };
        for vector in fixture["canonicalBodyVectors"].as_array().unwrap() {
            for wire in vector["wireInputs"].as_array().unwrap() {
                assert_eq!(digest(wire), vector["sha256"]);
            }
        }
        for vector in fixture["canonicalConflictVectors"].as_array().unwrap() {
            for (wire, expected) in vector["canonicalBodies"]
                .as_array()
                .unwrap()
                .iter()
                .zip(vector["sha256"].as_array().unwrap())
            {
                assert_eq!(digest(wire), *expected);
            }
        }
    }

    /// Giữ ngưỡng exponent, âm zero, subnormal và thứ tự astral trong key.
    #[test]
    fn sorts_utf16_and_formats_ecmascript_number_boundaries() {
        let in_wire =
            r#"{"\ue000":-0.0,"\ud83d\ude00":[1e-7,1e-6,1e20,1e21,5e-324,333333333.33333329]}"#;
        let parsed: Value = serde_json::from_str(in_wire).unwrap();
        let mut bytes = Vec::new();
        write_value(&parsed, &mut bytes).unwrap();
        assert_eq!(
            String::from_utf8(bytes).unwrap(),
            r#"{"😀":[1e-7,0.000001,100000000000000000000,1e+21,5e-324,333333333.3333333],"":0}"#
        );
    }
}
