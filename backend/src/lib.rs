//! Composition boundary của modular monolith; dependency hướng vào application/domain.

pub mod adapters;
mod device_canonical;
pub mod device_messages;
#[cfg(feature = "http-server")]
pub mod http;
#[path = "http/input.rs"]
mod input;
pub mod rule_preview;
pub mod telemetry_ingest;
pub use iot_application as application;
pub use iot_domain as domain;
pub use iot_postgres as postgres;
