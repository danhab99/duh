use std::io::{self, Write};

use crate::dedup::DedupProgress;
use crate::diff::DiffFragment;
use crate::objects::FileFragment;

const RAINBOW: &[u8] = &[196, 202, 208, 214, 220, 118, 46, 51, 27, 21, 93, 201];
pub const MAX_COLS: u64 = 60;

fn wrap(code: &str, s: &str) -> String {
    format!("\x1b[{}m{}\x1b[0m", code, s)
}

pub fn rainbow_block(col: u64) -> String {
    wrap(
        &format!("38;5;{}", RAINBOW[col as usize % RAINBOW.len()]),
        "=",
    )
}

pub fn white_block() -> String {
    wrap("97", "=")
}

pub fn generate_bar_segment(width: u64, symbol: char, color: &str) -> String {
    let mut s = String::new();
    for _ in 0..width {
        s.push(symbol);
    }
    wrap(color, &s)
}

pub struct ProgressPrinter {
    bytes_per_col: u64,
    old_started: bool,
    old_bytes: u64,
    old_cols: u64,
    new_started: bool,
    new_bytes: u64,
    new_cols: u64,
}

impl ProgressPrinter {
    pub fn new(bytes_per_col: u64) -> Self {
        Self {
            bytes_per_col,
            old_started: false,
            old_bytes: 0,
            old_cols: 0,
            new_started: false,
            new_bytes: 0,
            new_cols: 0,
        }
    }

    pub fn on_event(&mut self, event: DedupProgress) {
        match event {
            DedupProgress::OldChunk { index: _, len } => {
                if !self.old_started {
                    crate::out!("Old [");
                    self.old_started = true;
                }
                self.old_bytes += len as u64;
                let target = (self.old_bytes / self.bytes_per_col).min(MAX_COLS);
                while self.old_cols < target {
                    crate::out!("{}", rainbow_block(self.old_cols));
                    self.old_cols += 1;
                }
                let _ = io::stdout().flush();
            }
            DedupProgress::NewChunk {
                index: _,
                len,
                old_index,
            } => {
                if !self.new_started {
                    if self.old_started {
                        crate::outln!("]");
                    }
                    crate::out!("New [");
                    self.new_started = true;
                }
                self.new_bytes += len as u64;
                let target = (self.new_bytes / self.bytes_per_col).min(MAX_COLS);
                while self.new_cols < target {
                    let block = if old_index.is_some() {
                        rainbow_block(self.new_cols)
                    } else {
                        white_block()
                    };
                    crate::out!("{}", block);
                    self.new_cols += 1;
                }
                let _ = io::stdout().flush();
            }
        }
    }

    pub fn finish(&self) {
        if self.old_started || self.new_started {
            crate::outln!("]");
        }
    }
}

pub fn generate_diff_bar(frag_events: &[(u64, char, &'static str)]) -> String {
    let total_bytes: u64 = frag_events.iter().map(|(len, _, _)| *len).sum();
    if total_bytes == 0 {
        return generate_bar_segment(MAX_COLS, '+', "32");
    }

    // Round each fragment to columns on its own, then give the rounding
    // slack to the largest fragment so the bar is exactly MAX_COLS wide. An
    // addition or removal always keeps at least one column, so a small edit
    // in a big file still shows (kept runs may round away).
    let mut widths: Vec<i64> = frag_events
        .iter()
        .map(|(len, symbol, _)| {
            let w = ((*len as u128 * MAX_COLS as u128 + total_bytes as u128 / 2) / total_bytes as u128) as i64;
            if *len > 0 && *symbol != '=' { w.max(1) } else { w }
        })
        .collect();
    let slack = MAX_COLS as i64 - widths.iter().sum::<i64>();
    if let Some((largest, _)) = frag_events.iter().enumerate().max_by_key(|(_, (len, _, _))| *len) {
        widths[largest] = (widths[largest] + slack).max(0);
    }

    let mut s = String::new();
    for ((_, symbol, color), width) in frag_events.iter().zip(widths) {
        if width > 0 {
            s.push_str(&generate_bar_segment(width as u64, *symbol, *color));
        }
    }
    s
}

pub fn format_diff_bar(bar: &str) -> String {
    format!("Dif[{}]", bar)
}

pub fn fragment_to_entry(fragment: DiffFragment) -> (u64, char, &'static str) {
    match fragment {
        DiffFragment::ADDED { body } => (body.len() as u64, '+', "32"),
        DiffFragment::UNCHANGED { len } => (len as u64, '=', "37"),
        DiffFragment::DELETED { len } => (len as u64, '-', "31"),
    }
}

/// Bar entry for a stored fragment (ADDED bodies are referenced by hash, so
/// only their length is known here).
pub fn file_fragment_to_entry(fragment: &FileFragment) -> (u64, char, &'static str) {
    match fragment {
        FileFragment::ADDED { len, .. } => (*len as u64, '+', "32"),
        FileFragment::UNCHANGED { len } => (*len as u64, '=', "37"),
        FileFragment::DELETED { len } => (*len as u64, '-', "31"),
    }
}

/// A change-strip span as a diff-bar entry.
pub fn span_to_entry(span: &crate::ops::Span) -> (u64, char, &'static str) {
    match *span {
        crate::ops::Span::Added(n) => (n, '+', "32"),
        crate::ops::Span::Kept(n) => (n, '=', "37"),
        crate::ops::Span::Removed(n) => (n, '-', "31"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn plain(bar: &str) -> String {
        let mut out = String::new();
        let mut skip = false;
        for c in bar.chars() {
            match c {
                '\x1b' => skip = true,
                'm' if skip => skip = false,
                _ if !skip => out.push(c),
                _ => {}
            }
        }
        out
    }

    #[test]
    fn a_small_edit_in_a_big_file_still_shows() {
        // 30 KB swapped in the middle of 24 MB: well under half a column.
        let bar = plain(&generate_diff_bar(&[
            (7_000_000, '=', "37"),
            (30_000, '-', "31"),
            (30_000, '+', "32"),
            (17_070_000, '=', "37"),
        ]));
        assert_eq!(bar.chars().count(), MAX_COLS as usize);
        assert_eq!(bar.matches('-').count(), 1);
        assert_eq!(bar.matches('+').count(), 1);
    }

    #[test]
    fn a_new_file_is_all_added() {
        let bar = plain(&generate_diff_bar(&[(300_000, '+', "32")]));
        assert_eq!(bar, "+".repeat(MAX_COLS as usize));
    }
}
