//! The bridge between DUH Studio (Dart) and DUH's engine (`lib`).
//! Everything Dart can call lives in `api`; `frb_generated` is written by
//! flutter_rust_bridge_codegen when Nix builds the bridge (nix/
//! studio-bindings.nix). `just studio-generated` puts a copy here.

pub mod api;
mod core;
// flutter_rust_bridge's generated glue, remade by its codegen; its own
// panics are its business, not DUH's.
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::unreachable, clippy::unimplemented, clippy::todo)]
mod frb_generated;
