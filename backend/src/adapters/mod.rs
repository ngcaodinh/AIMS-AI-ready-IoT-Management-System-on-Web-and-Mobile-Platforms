//! Adapter ngoài core; composition root lựa chọn implementation cụ thể.

pub mod auth_diagnostics;
#[cfg(feature = "provisioning-escrow")]
pub mod credential_escrow;
#[cfg(feature = "provisioning-escrow")]
pub mod credential_identity;
pub mod security;
