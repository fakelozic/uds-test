//! The per-message work every engine does (see the README's "Protocol").

/// How many times the hash runs over the payload: the "CPU work" knob.
pub const WORK_ROUNDS: usize = 4;

/// 64-bit FNV-1a over `payload`, `WORK_ROUNDS` times in a row (the hash keeps
/// running from one round to the next, so no round can be skipped).
pub fn work_hash(payload: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for _ in 0..WORK_ROUNDS {
        for &b in payload {
            h ^= u64::from(b);
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
    }
    h
}

/// `h` as 16 lowercase hex digits.
pub fn hex16(h: u64) -> [u8; 16] {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = [0u8; 16];
    for (i, slot) in out.iter_mut().enumerate() {
        *slot = DIGITS[((h >> (60 - 4 * i)) & 0xf) as usize];
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn work_hash_is_fnv1a_of_the_repeated_payload() {
        let mut expected: u64 = 0xcbf2_9ce4_8422_2325;
        for &b in b"abcabcabcabc" {
            expected ^= u64::from(b);
            expected = expected.wrapping_mul(0x100_0000_01b3);
        }
        assert_eq!(work_hash(b"abc"), expected);
        assert_eq!(work_hash(b""), 0xcbf2_9ce4_8422_2325);
    }

    #[test]
    fn hex16_pads_to_16_digits() {
        assert_eq!(&hex16(0xab), b"00000000000000ab");
    }
}
