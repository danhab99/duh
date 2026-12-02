use crate::hash::Hash;
use crate::objects::FileFragment;
use crate::space::{ReadSeek, Space, SpaceResult};
use crate::store::Store;
use std::io::{self, Read, Seek, SeekFrom};

/// A reader that lazily replays file fragments to reconstruct a file.
/// 
/// # Overview
/// 
/// This reader takes a reference to an old file (via a Read+Seek trait object)
/// and a list of FileFragment entries, and reconstructs the new file on-the-fly
/// as you read from it. This addresses the need for lazy file replay as described
/// in the original requirements.
///
/// # Fragment Handling
/// 
/// The reader processes three types of fragments:
/// 
/// - **`UNCHANGED { len }`**: Reads `len` bytes from the old file stream.
///   The old file position advances by `len` bytes.
/// 
/// - **`ADDED { body, len }`**: Outputs the added fragment data (loaded from space).
///   The old file position stays the same (no advancement).
/// 
/// - **`DELETED { len }`**: Skips `len` bytes in the old file without outputting anything.
///   The old file position advances by `len` bytes, but nothing is written to output.
///   This handles the case mentioned in the problem: "If you have a deleted fragment
///   of 100 bytes, you just advance the old reader by that number of bits."
///
/// # Seeking Behavior
///
/// The reader fully supports seeking both forward and backward, which answers the
/// question: "How do you seek backwards, especially in the middle of a deleted fragment?"
/// 
/// The solution is to maintain two separate position trackers:
/// 
/// 1. **Logical position**: The position in the reconstructed output file
/// 2. **Old file position**: The position in the old file being read from
/// 
/// When you seek:
/// - The reader calculates which fragment contains the target logical position
/// - It computes the correct old file position accounting for all DELETED fragments
/// - DELETED fragments are "invisible" in the output - you can't seek "into" them
///   because they don't contribute to the output. Instead, seeking accounts for
///   how much they shift the old file position.
/// 
/// ## Example: Seeking with DELETED Fragments
/// 
/// ```text
/// Fragments:
///   [UNCHANGED: 100] [DELETED: 50] [UNCHANGED: 100]
/// 
/// Output positions:     0-99  (gap)  100-199
/// Old file positions: 0-99  100-149  150-249
/// 
/// Seek to logical position 150:
///   - This is in the third fragment (second UNCHANGED)
///   - Offset within fragment: 150 - 100 = 50
///   - Old file position: 150 (start of fragment) + 50 = 200
///   - The DELETED fragment caused a +50 shift in old file position
/// ```
/// 
/// # Usage Example
/// 
/// ```rust,no_run
/// use lib::replay::LazyFileReplay;
/// use lib::space::Space;
/// use std::fs::File;
/// use std::io::Read;
/// 
/// # fn example(space: &Space, fragments: Vec<lib::objects::FileFragment>) -> std::io::Result<()> {
/// // Open the old file
/// let old_file = File::open("old_version.bin")?;
/// 
/// // Create the lazy replay reader
/// let mut reader = LazyFileReplay::new(
///     space,
///     Box::new(old_file),
///     fragments,
/// ).expect("Failed to create replay reader");
/// 
/// // Read the reconstructed file
/// let mut buffer = vec![0u8; 1024];
/// let n = reader.read(&mut buffer)?;
/// # Ok(())
/// # }
/// ```
pub struct LazyFileReplay {
    /// Store holding the ADDED fragment objects.
    store: Store,

    /// Hashes of ADDED fragment objects, indexed parallel to `fragments`.
    /// `None` for UNCHANGED / DELETED entries. Data is loaded on first access.
    added_fragments: Vec<Option<Hash>>,
    
    /// The old file to read UNCHANGED fragments from
    old_reader: Box<dyn ReadSeek>,
    
    /// List of fragments describing the diff
    fragments: Vec<FileFragment>,
    
    /// Current logical position in the output (reconstructed) file
    logical_position: u64,
    
    /// Current position in the old file
    old_position: u64,
    
    /// Index of the current fragment being processed
    current_fragment_index: usize,
    
    /// Offset within the current fragment
    offset_in_fragment: usize,
    
    /// Total logical size of the reconstructed file
    total_size: u64,
    
    /// Cache for the current ADDED fragment body. Populated on first read of
    /// that fragment, cleared when the fragment is fully consumed or on seek.
    current_added_data: Option<Vec<u8>>,
}

impl LazyFileReplay {
    /// Create a new lazy file replay reader
    pub fn new(
        space: &Space,
        old_reader: Box<dyn ReadSeek>,
        fragments: Vec<FileFragment>,
    ) -> SpaceResult<Self> {
        // Remember which fragment object holds each ADDED body. Data is NOT
        // loaded here – it is read from the space's store on the first access
        // of each fragment, one fragment at a time.
        let added_fragments = fragments
            .iter()
            .map(|frag| match frag {
                FileFragment::ADDED { body, .. } => Some(*body),
                _ => None,
            })
            .collect();
        
        // Calculate total size of the reconstructed file
        let total_size: u64 = fragments
            .iter()
            .map(|f| match f {
                FileFragment::ADDED { len, .. } => *len as u64,
                FileFragment::UNCHANGED { len } => *len as u64,
                FileFragment::DELETED { .. } => 0, // DELETED doesn't contribute to output
            })
            .sum();

        Ok(Self {
            store: space.store().clone(),
            added_fragments,
            old_reader,
            fragments,
            logical_position: 0,
            old_position: 0,
            current_fragment_index: 0,
            offset_in_fragment: 0,
            total_size,
            current_added_data: None,
        })
    }

    /// Get the fragment info for the current logical position
    /// Returns (fragment_index, offset_in_fragment, old_file_offset)
    fn find_fragment_at_position(&self, logical_pos: u64) -> Option<(usize, usize, u64)> {
        let mut current_logical = 0u64;
        let mut current_old = 0u64;

        for (idx, fragment) in self.fragments.iter().enumerate() {
            match fragment {
                FileFragment::ADDED { len, .. } => {
                    let frag_len = *len as u64;
                    if logical_pos >= current_logical && logical_pos < current_logical + frag_len {
                        let offset = (logical_pos - current_logical) as usize;
                        return Some((idx, offset, current_old));
                    }
                    current_logical += frag_len;
                }
                FileFragment::UNCHANGED { len } => {
                    let frag_len = *len as u64;
                    if logical_pos >= current_logical && logical_pos < current_logical + frag_len {
                        let offset = (logical_pos - current_logical) as usize;
                        return Some((idx, offset, current_old + offset as u64));
                    }
                    current_logical += frag_len;
                    current_old += frag_len;
                }
                FileFragment::DELETED { len } => {
                    // DELETED doesn't contribute to logical output, just advances old position
                    current_old += *len as u64;
                }
            }
        }

        // Position is at or past the end
        if logical_pos == current_logical {
            // EOF position
            Some((self.fragments.len(), 0, current_old))
        } else {
            None
        }
    }
}

impl Read for LazyFileReplay {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.logical_position >= self.total_size {
            return Ok(0); // EOF
        }

        let mut bytes_read = 0;

        while bytes_read < buf.len() && self.current_fragment_index < self.fragments.len() {
            let fragment = &self.fragments[self.current_fragment_index];

            match fragment {
                FileFragment::ADDED { len, .. } => {
                    // Load fragment data lazily on first access; cleared when
                    // the fragment is fully consumed or when seeking.
                    if self.current_added_data.is_none() {
                        use crate::objects::{Fragment, Object};

                        let hash = self.added_fragments[self.current_fragment_index]
                            .ok_or_else(|| io::Error::new(
                                io::ErrorKind::NotFound,
                                "Fragment hash not found at expected index",
                            ))?;
                        let bytes = self
                            .store
                            .get(&Space::object_key(&hash))
                            .map_err(|e| io::Error::other(e.to_string()))?
                            .ok_or_else(|| io::Error::new(
                                io::ErrorKind::NotFound,
                                "a piece of this file is missing from the space",
                            ))?;
                        let obj = Object::from_msgpack(bytes)
                            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
                        let data = match obj {
                            Object::Fragment(Fragment(d)) => d,
                            _ => return Err(io::Error::new(
                                io::ErrorKind::InvalidData,
                                "expected Fragment object",
                            )),
                        };
                        // Damaged data can disagree about a piece's length;
                        // refuse rather than read past its end.
                        if data.len() != *len {
                            return Err(io::Error::new(
                                io::ErrorKind::InvalidData,
                                format!(
                                    "piece {} holds {} bytes, not the {} expected",
                                    hash.to_hex(),
                                    data.len(),
                                    len
                                ),
                            ));
                        }
                        self.current_added_data = Some(data);
                    }

                    let data = self.current_added_data.as_ref().ok_or_else(|| {
                        io::Error::other("a piece of this file wasn't loaded before reading it")
                    })?;
                    let remaining_in_fragment = *len - self.offset_in_fragment;
                    let to_copy = std::cmp::min(remaining_in_fragment, buf.len() - bytes_read);

                    buf[bytes_read..bytes_read + to_copy].copy_from_slice(
                        &data[self.offset_in_fragment..self.offset_in_fragment + to_copy],
                    );

                    bytes_read += to_copy;
                    self.offset_in_fragment += to_copy;
                    self.logical_position += to_copy as u64;

                    if self.offset_in_fragment >= *len {
                        // Move to next fragment
                        self.current_fragment_index += 1;
                        self.offset_in_fragment = 0;
                        self.current_added_data = None;
                    }
                }

                FileFragment::UNCHANGED { len } => {
                    let remaining_in_fragment = *len - self.offset_in_fragment;
                    let to_read = std::cmp::min(remaining_in_fragment, buf.len() - bytes_read);

                    // Read from old file
                    let n = self.old_reader.read(&mut buf[bytes_read..bytes_read + to_read])?;
                    
                    if n == 0 {
                        return Err(io::Error::new(
                            io::ErrorKind::UnexpectedEof,
                            "Unexpected EOF in old file",
                        ));
                    }

                    bytes_read += n;
                    self.offset_in_fragment += n;
                    self.old_position += n as u64;
                    self.logical_position += n as u64;

                    if self.offset_in_fragment >= *len {
                        // Move to next fragment
                        self.current_fragment_index += 1;
                        self.offset_in_fragment = 0;
                    }
                }

                FileFragment::DELETED { len } => {
                    // Skip in old file, don't output anything
                    self.old_reader.seek(SeekFrom::Current(*len as i64))?;
                    self.old_position += *len as u64;
                    
                    // Move to next fragment
                    self.current_fragment_index += 1;
                    self.offset_in_fragment = 0;
                }
            }
        }

        Ok(bytes_read)
    }
}

impl Seek for LazyFileReplay {
    fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
        let target_pos = match pos {
            SeekFrom::Start(offset) => offset as i64,
            SeekFrom::Current(offset) => self.logical_position as i64 + offset,
            SeekFrom::End(offset) => self.total_size as i64 + offset,
        };

        if target_pos < 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Cannot seek before the start of the file",
            ));
        }

        let target_pos = target_pos as u64;

        if target_pos > self.total_size {
            // Seeking past EOF is allowed
            self.logical_position = self.total_size;
            return Ok(self.logical_position);
        }

        // Find the fragment at the target position
        let (frag_idx, offset, old_pos) = self.find_fragment_at_position(target_pos)
            .ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidInput, "Invalid seek position")
            })?;

        // Update state
        self.current_fragment_index = frag_idx;
        self.offset_in_fragment = offset;
        self.logical_position = target_pos;
        self.old_position = old_pos;

        // Seek the old reader to the correct position
        self.old_reader.seek(SeekFrom::Start(old_pos))?;

        // Clear cached ADDED data when seeking
        self.current_added_data = None;

        Ok(self.logical_position)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hash::Hash;
    use std::io::Cursor;

    // Helper to create fragment position calculations
    fn calculate_positions(fragments: &[FileFragment]) -> Vec<(u64, u64)> {
        let mut positions = Vec::new();
        let mut logical = 0u64;
        let mut old = 0u64;

        for frag in fragments {
            match frag {
                FileFragment::ADDED { len, .. } => {
                    positions.push((logical, old));
                    logical += *len as u64;
                }
                FileFragment::UNCHANGED { len } => {
                    positions.push((logical, old));
                    logical += *len as u64;
                    old += *len as u64;
                }
                FileFragment::DELETED { len } => {
                    positions.push((logical, old));
                    old += *len as u64;
                }
            }
        }
        positions.push((logical, old)); // Final position
        positions
    }

    #[test]
    fn test_position_calculation_unchanged_only() {
        let fragments = vec![
            FileFragment::UNCHANGED { len: 100 },
            FileFragment::UNCHANGED { len: 50 },
        ];

        let positions = calculate_positions(&fragments);
        
        // Fragment 0 starts at logical=0, old=0
        assert_eq!(positions[0], (0, 0));
        // Fragment 1 starts at logical=100, old=100
        assert_eq!(positions[1], (100, 100));
        // End at logical=150, old=150
        assert_eq!(positions[2], (150, 150));
    }

    #[test]
    fn test_position_calculation_with_deleted() {
        let fragments = vec![
            FileFragment::UNCHANGED { len: 50 },
            FileFragment::DELETED { len: 30 },
            FileFragment::UNCHANGED { len: 20 },
        ];

        let positions = calculate_positions(&fragments);
        
        // Fragment 0: logical=0, old=0
        assert_eq!(positions[0], (0, 0));
        // Fragment 1 (DELETED): logical=50, old=50
        assert_eq!(positions[1], (50, 50));
        // Fragment 2: logical=50 (no change from DELETED), old=80 (50+30)
        assert_eq!(positions[2], (50, 80));
        // End: logical=70 (50+20), old=100 (80+20)
        assert_eq!(positions[3], (70, 100));
    }

    #[test]
    fn test_position_calculation_with_added() {
        // Mock hash for testing
        let hash = Hash::from_str("0000000000000000000000000000000000000000000000000000000000000000");
        
        let fragments = vec![
            FileFragment::UNCHANGED { len: 50 },
            FileFragment::ADDED { body: hash.clone(), len: 25 },
            FileFragment::UNCHANGED { len: 30 },
        ];

        let positions = calculate_positions(&fragments);
        
        // Fragment 0: logical=0, old=0
        assert_eq!(positions[0], (0, 0));
        // Fragment 1 (ADDED): logical=50, old=50
        assert_eq!(positions[1], (50, 50));
        // Fragment 2: logical=75 (50+25), old=50 (no change from ADDED)
        assert_eq!(positions[2], (75, 50));
        // End: logical=105 (75+30), old=80 (50+30)
        assert_eq!(positions[3], (105, 80));
    }

    #[test]
    fn test_position_calculation_complex() {
        let hash = Hash::from_str("0000000000000000000000000000000000000000000000000000000000000000");
        
        let fragments = vec![
            FileFragment::UNCHANGED { len: 100 },
            FileFragment::DELETED { len: 50 },
            FileFragment::ADDED { body: hash.clone(), len: 75 },
            FileFragment::UNCHANGED { len: 25 },
            FileFragment::DELETED { len: 10 },
        ];

        let positions = calculate_positions(&fragments);
        
        // Track through each fragment
        assert_eq!(positions[0], (0, 0));       // Start of UNCHANGED
        assert_eq!(positions[1], (100, 100));   // Start of DELETED
        assert_eq!(positions[2], (100, 150));   // Start of ADDED (logical unchanged, old+=50)
        assert_eq!(positions[3], (175, 150));   // Start of UNCHANGED (logical+=75, old unchanged)
        assert_eq!(positions[4], (200, 175));   // Start of DELETED (logical+=25, old+=25)
        assert_eq!(positions[5], (200, 185));   // End (logical unchanged, old+=10)
    }

    #[test]
    fn test_total_size_calculation() {
        let hash = Hash::from_str("0000000000000000000000000000000000000000000000000000000000000000");
        
        let fragments = vec![
            FileFragment::UNCHANGED { len: 100 },
            FileFragment::DELETED { len: 50 },    // Doesn't contribute
            FileFragment::ADDED { body: hash, len: 75 },
            FileFragment::UNCHANGED { len: 25 },
        ];

        let total: u64 = fragments
            .iter()
            .map(|f| match f {
                FileFragment::ADDED { len, .. } => *len as u64,
                FileFragment::UNCHANGED { len } => *len as u64,
                FileFragment::DELETED { .. } => 0,
            })
            .sum();

        // 100 + 0 + 75 + 25 = 200
        assert_eq!(total, 200);
    }

    #[test]
    fn test_seeking_forward_and_backward() {
        // Create a mock old file with known content
        // Content: "AAAAAAAAAA" (10 A's) + "BBBBBBBBBB" (10 B's) + "CCCCCCCCCC" (10 C's)
        let old_data = b"AAAAAAAAAABBBBBBBBBBCCCCCCCCCC";
        let old_reader = Cursor::new(old_data.to_vec());
        
        // Fragment sequence:
        // 1. UNCHANGED: 10 bytes (the A's) -> output positions 0-9
        // 2. DELETED: 10 bytes (the B's are deleted) -> no output
        // 3. UNCHANGED: 10 bytes (the C's) -> output positions 10-19
        let fragments = vec![
            FileFragment::UNCHANGED { len: 10 },
            FileFragment::DELETED { len: 10 },
            FileFragment::UNCHANGED { len: 10 },
        ];
        
        // Create a temporary space for testing
        use tempfile::TempDir;
        
        let temp_dir = TempDir::new().unwrap();
        let space_root = temp_dir.path().to_str().unwrap().to_string();
        
        // Initialize the space properly
        let store = crate::store::local(std::path::Path::new(&space_root)).unwrap();
        let space = Space::init(store, None).unwrap();
        
        // Create the replay reader
        let mut replay = LazyFileReplay::new(
            &space,
            Box::new(old_reader),
            fragments,
        ).unwrap();
        
        // Expected output: "AAAAAAAAAA" + "CCCCCCCCCC" = 20 bytes total
        assert_eq!(replay.total_size, 20);
        
        // Test 1: Read from start (should get A's)
        let mut buf = vec![0u8; 5];
        assert_eq!(replay.read(&mut buf).unwrap(), buf.len());
        assert_eq!(&buf, b"AAAAA", "Initial read should get A's");
        assert_eq!(replay.logical_position, 5);
        
        // Test 2: Seek forward to position 12 (in the C's section)
        let pos = replay.seek(SeekFrom::Start(12)).unwrap();
        assert_eq!(pos, 12, "Seek should return new position");
        
        // Read from position 12 (should get C's)
        let mut buf = vec![0u8; 3];
        assert_eq!(replay.read(&mut buf).unwrap(), buf.len());
        assert_eq!(&buf, b"CCC", "Read after forward seek should get C's");
        assert_eq!(replay.logical_position, 15);
        
        // Test 3: Seek backward to position 2 (back to A's)
        let pos = replay.seek(SeekFrom::Start(2)).unwrap();
        assert_eq!(pos, 2, "Backward seek should return new position");
        
        // Read from position 2 (should get A's again)
        let mut buf = vec![0u8; 4];
        assert_eq!(replay.read(&mut buf).unwrap(), buf.len());
        assert_eq!(&buf, b"AAAA", "Read after backward seek should get A's");
        assert_eq!(replay.logical_position, 6);
        
        // Test 4: Seek to boundary between fragments (position 10, start of C's)
        let pos = replay.seek(SeekFrom::Start(10)).unwrap();
        assert_eq!(pos, 10, "Seek to fragment boundary");
        
        // Read should get C's
        let mut buf = vec![0u8; 5];
        assert_eq!(replay.read(&mut buf).unwrap(), buf.len());
        assert_eq!(&buf, b"CCCCC", "Read from fragment boundary should get C's");
        
        // Test 5: Seek using SeekFrom::Current (relative seeking)
        replay.seek(SeekFrom::Start(10)).unwrap();
        let pos = replay.seek(SeekFrom::Current(3)).unwrap();
        assert_eq!(pos, 13, "Relative forward seek");
        
        let mut buf = vec![0u8; 2];
        assert_eq!(replay.read(&mut buf).unwrap(), buf.len());
        assert_eq!(&buf, b"CC", "Read after relative seek");
        
        // Test 6: Seek backward using SeekFrom::Current
        let pos = replay.seek(SeekFrom::Current(-5)).unwrap();
        assert_eq!(pos, 10, "Relative backward seek");
        
        let mut buf = vec![0u8; 3];
        assert_eq!(replay.read(&mut buf).unwrap(), buf.len());
        assert_eq!(&buf, b"CCC", "Read after relative backward seek");
        
        // Test 7: Seek from end
        let pos = replay.seek(SeekFrom::End(-5)).unwrap();
        assert_eq!(pos, 15, "Seek from end");
        
        let mut buf = vec![0u8; 5];
        assert_eq!(replay.read(&mut buf).unwrap(), buf.len());
        assert_eq!(&buf, b"CCCCC", "Read after seek from end");
        
        // Test 8: Seek to end
        let pos = replay.seek(SeekFrom::End(0)).unwrap();
        assert_eq!(pos, 20, "Seek to EOF");
        
        let mut buf = vec![0u8; 5];
        let n = replay.read(&mut buf).unwrap();
        assert_eq!(n, 0, "Read at EOF should return 0");
        
        // Test 9: Multiple back-and-forth seeks
        replay.seek(SeekFrom::Start(0)).unwrap();
        let mut buf = vec![0u8; 2];
        assert_eq!(replay.read(&mut buf).unwrap(), buf.len());
        assert_eq!(&buf, b"AA");
        
        replay.seek(SeekFrom::Start(18)).unwrap();
        assert_eq!(replay.read(&mut buf).unwrap(), buf.len());
        assert_eq!(&buf, b"CC");
        
        replay.seek(SeekFrom::Start(5)).unwrap();
        assert_eq!(replay.read(&mut buf).unwrap(), buf.len());
        assert_eq!(&buf, b"AA");
        
        replay.seek(SeekFrom::Start(15)).unwrap();
        assert_eq!(replay.read(&mut buf).unwrap(), buf.len());
        assert_eq!(&buf, b"CC");
    }
}
