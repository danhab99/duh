//! Everything DUH prints for people, through one place that can't panic.
//!
//! `println!` panics when it can't write, and that's ordinary: `duh history
//! | head` closes the pipe after ten lines. Here a failed write instead
//! stops the printing, and the command carries on and finishes as it would
//! have (it may be partway through changing a space; quitting there could
//! lose work). A closed pipe is what the reader wanted, so it isn't
//! mentioned; any other failure (a full disk) is, once, on stderr, and
//! [`failed`] says so, for the exit status.
//!
//! Use [`outln!`](crate::outln), [`out!`](crate::out) and
//! [`errln!`](crate::errln) where `println!`, `print!` and `eprintln!`
//! would go; clippy denies those in DUH's crates.

use std::fmt;
use std::io::{self, Write};
use std::sync::atomic::{AtomicBool, Ordering};

/// Stdout stopped taking output.
static STOPPED: AtomicBool = AtomicBool::new(false);
/// ...for a reason other than the reader closing it.
static FAILED: AtomicBool = AtomicBool::new(false);

/// Output was lost, not just no longer wanted: the command should end
/// with a failing status.
pub fn failed() -> bool {
    FAILED.load(Ordering::Relaxed)
}

/// Write to stdout, unless writing there already failed.
pub fn stdout(args: fmt::Arguments) {
    if STOPPED.load(Ordering::Relaxed) {
        return;
    }
    let mut out = io::stdout().lock();
    if let Err(e) = out.write_fmt(args) {
        STOPPED.store(true, Ordering::Relaxed);
        if e.kind() != io::ErrorKind::BrokenPipe {
            FAILED.store(true, Ordering::Relaxed);
            stderr(format_args!("duh: stopped printing: {e}\n"));
        }
    }
}

/// Write to stderr. If even that fails, there's no one left to tell.
pub fn stderr(args: fmt::Arguments) {
    let _ = io::stderr().lock().write_fmt(args);
}

/// `println!`, without the panic.
#[macro_export]
macro_rules! outln {
    () => {
        $crate::out::stdout(format_args!("\n"))
    };
    ($($arg:tt)*) => {
        $crate::out::stdout(format_args!("{}\n", format_args!($($arg)*)))
    };
}

/// `print!`, without the panic.
#[macro_export]
macro_rules! out {
    ($($arg:tt)*) => {
        $crate::out::stdout(format_args!($($arg)*))
    };
}

/// `eprintln!`, without the panic.
#[macro_export]
macro_rules! errln {
    () => {
        $crate::out::stderr(format_args!("\n"))
    };
    ($($arg:tt)*) => {
        $crate::out::stderr(format_args!("{}\n", format_args!($($arg)*)))
    };
}
