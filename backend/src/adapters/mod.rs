//! Adapter ngoài core; composition root lựa chọn implementation cụ thể.

pub mod auth_diagnostics;
pub mod command_action_key;
pub mod command_result_read;
#[cfg(feature = "provisioning-escrow")]
pub mod credential_escrow;
#[cfg(feature = "provisioning-escrow")]
pub mod credential_identity;
pub mod ingress_record;
pub mod push_fcm;
pub mod push_observation;
pub mod push_vault;
pub mod rule_schedule_key;
pub mod rule_version_digest;
pub mod security;
