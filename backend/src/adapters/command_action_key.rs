//! Tạo khóa idempotency v1 cho command từ action snapshot đã validate.

use iot_application::error::ApplicationError;
use serde_json::Value;
use sha2::{Digest, Sha256};
use uuid::Uuid;

/// Param: rule_version, execution, index — identity bất biến của action trong execution.
/// Param: definition — object FEAT023 đã validate, giữ kiểu JSON của command value và text gốc.
/// Output: stableActionId v1 đầy đủ dạng hex thường để ghi cùng intent đầu tiên.
pub fn stable_action_id(
    rule_version: Uuid,
    execution: Uuid,
    index: u8,
    definition: &Value,
) -> serde_json::Result<String> {
    let definition_hash = crate::device_canonical::body_hash(definition)?;
    let mut hash = Sha256::new();
    hash.update(b"aims/action/v1\0");
    hash.update(rule_version.as_bytes());
    hash.update(execution.as_bytes());
    hash.update([index]);
    hash.update(definition_hash);
    Ok(format!("{:x}", hash.finalize()))
}

/// Tính khóa cho mọi action của immutable version, theo thứ tự đã lưu trong snapshot.
pub fn rule_execution_action_keys(
    rule_version: Uuid,
    execution: Uuid,
    definition: &Value,
) -> Result<Vec<String>, ApplicationError> {
    let actions = definition
        .get("actions")
        .and_then(Value::as_array)
        .filter(|rows| (1..=5).contains(&rows.len()))
        .ok_or(ApplicationError::Unavailable)?;
    actions
        .iter()
        .enumerate()
        .map(|(index, action)| {
            let index = u8::try_from(index).map_err(|_| ApplicationError::Unavailable)?;
            stable_action_id(rule_version, execution, index, action)
                .map_err(|_| ApplicationError::Unavailable)
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Đối chiếu SET_VALUE và WAIT với golden key trên snapshot bất biến của contract.
    #[test]
    fn matches_frozen_action_keys() {
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../contracts/fixtures/rule/action-runtime.v1.json"
        ))
        .unwrap();
        for action in fixture["execution"]["actions"].as_array().unwrap() {
            let version = action["ruleVersionId"].as_str().unwrap().parse().unwrap();
            let execution = action["executionId"].as_str().unwrap().parse().unwrap();
            let index = action["index"].as_u64().unwrap().try_into().unwrap();
            let key = stable_action_id(version, execution, index, &action["definition"]).unwrap();
            assert_eq!(key, action["stableActionId"]);
            assert_ne!(
                key,
                stable_action_id(version, execution, index + 1, &action["definition"]).unwrap()
            );
        }
    }
}
