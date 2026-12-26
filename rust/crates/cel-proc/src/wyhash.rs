//! Wyhash with seed 0, as Bun's `Bun.hash` and Zig's `std.hash.Wyhash` compute
//! it. omp files each service its worker daemon runs under this hash of the
//! project folder of the agent that started it, so the hash of an agent's
//! folder says which services are its own (src/started.rs).

const SECRET: [u64; 4] = [
    0xa076_1d64_78bd_642f,
    0xe703_7ed1_a0b4_28db,
    0x8ebc_6af0_9c88_c6e3,
    0x5899_65cc_7537_4cc3,
];

fn wide(a: u64, b: u64) -> (u64, u64) {
    let r = u128::from(a) * u128::from(b);
    (r as u64, (r >> 64) as u64)
}

fn mix(a: u64, b: u64) -> u64 {
    let (lo, hi) = wide(a, b);
    lo ^ hi
}

/// The `n` bytes (at most 8) at `i`, little-endian.
fn read(s: &[u8], i: usize, n: usize) -> u64 {
    s[i..i + n]
        .iter()
        .rev()
        .fold(0, |v, b| (v << 8) | u64::from(*b))
}

pub fn wyhash(s: &[u8]) -> u64 {
    let len = s.len();
    let mut seed = mix(SECRET[0], SECRET[1]);
    let (a, b) = match len {
        0 => (0, 0),
        1..=3 => (
            (u64::from(s[0]) << 16) | (u64::from(s[len >> 1]) << 8) | u64::from(s[len - 1]),
            0,
        ),
        4..=16 => {
            let q = (len >> 3) << 2;
            (
                (read(s, 0, 4) << 32) | read(s, q, 4),
                (read(s, len - 4, 4) << 32) | read(s, len - 4 - q, 4),
            )
        }
        _ => {
            let mut i = 0;
            if len >= 48 {
                let mut lanes = [seed; 3];
                while i + 48 < len {
                    for (j, lane) in lanes.iter_mut().enumerate() {
                        let at = i + 16 * j;
                        *lane = mix(read(s, at, 8) ^ SECRET[j + 1], read(s, at + 8, 8) ^ *lane);
                    }
                    i += 48;
                }
                seed = lanes[0] ^ lanes[1] ^ lanes[2];
            }
            while i + 16 < len {
                seed = mix(read(s, i, 8) ^ SECRET[1], read(s, i + 8, 8) ^ seed);
                i += 16;
            }
            (read(s, len - 16, 8), read(s, len - 8, 8))
        }
    };
    let (lo, hi) = wide(a ^ SECRET[1], b ^ seed);
    mix(lo ^ SECRET[0] ^ len as u64, hi ^ SECRET[1])
}

#[cfg(test)]
mod tests {
    use super::wyhash;

    /// What `Bun.hash` (Bun 1.5.0) gives for the first n bytes of one text,
    /// around every length at which the algorithm takes another path.
    #[test]
    fn the_answers_are_buns() {
        let text = "/home/u/ws/alpha/repos/widget/0123456789abcdefghijklmnopqrstuvwxyz/ABCDEFGHIJKLMNOPQRSTUVWXYZ/the/quick/brown/fox";
        for (n, want) in [
            (0, 0x0409_638e_e2bd_e459_u64),
            (1, 0x165d_3143_00e5_aadc),
            (3, 0x029d_cb27_b967_8938),
            (4, 0xaf83_365a_27f7_4193),
            (7, 0xa1cc_9112_1f58_85b9),
            (8, 0x6001_df37_cb6a_bb6a),
            (9, 0x2759_c58e_e211_6a7f),
            (15, 0x66be_f88d_2453_ee1a),
            (16, 0x8020_da74_b106_341c),
            (17, 0x5463_6b2f_8230_4a16),
            (31, 0x1e98_7ef6_1d78_dc64),
            (32, 0x44dd_153f_5260_219a),
            (33, 0x5c8f_5060_8fed_5ab8),
            (47, 0x264f_ea8d_70a5_5800),
            (48, 0xf57e_3b40_68cd_c678),
            (49, 0xdb99_1365_df0b_58b0),
            (63, 0xfa95_7204_6d15_1544),
            (64, 0xe279_0f1b_f361_d951),
            (65, 0x9de0_3e38_30bf_a05d),
            (95, 0xd482_2e65_11c6_6adc),
            (96, 0x9f65_cf62_e71d_38ee),
            (97, 0xc110_8f92_14d0_f4db),
            (112, 0x2c75_d56f_05ec_d904),
        ] {
            assert_eq!(wyhash(&text.as_bytes()[..n]), want, "{n} bytes");
        }
    }
}
