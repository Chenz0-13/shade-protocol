//! Embeds the same data the Solidity verifier reads from its data contracts: the constraint program
//! (program.hex), the tables blob (constants, periodic entries, Fiat-Shamir separators) and the layout
//! constants from PoolStarkConsts.sol. Both blobs are the runtime code of the data contracts (leading 0x00).
use std::{env, fs, path::Path};

fn unhex(s: &str) -> Vec<u8> {
    let s = s.trim();
    (0..s.len() / 2).map(|i| u8::from_str_radix(&s[2 * i..2 * i + 2], 16).unwrap()).collect()
}

fn main() {
    let evm = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../contracts/evm");
    let fx = evm.join("test/fixtures/pq-pool");
    let consts = evm.join("src/pq/pool/PoolStarkConsts.sol");
    for p in [fx.join("program.hex"), fx.join("tables.hex"), consts.clone()] {
        println!("cargo:rerun-if-changed={}", p.display());
    }
    let out = Path::new(&env::var("OUT_DIR").unwrap()).to_path_buf();
    fs::write(out.join("program.bin"), &unhex(&fs::read_to_string(fx.join("program.hex")).unwrap())[1..]).unwrap();
    fs::write(out.join("tables.bin"), &unhex(&fs::read_to_string(fx.join("tables.hex")).unwrap())[1..]).unwrap();
    let src = fs::read_to_string(&consts).unwrap();
    let mut rs = String::new();
    for name in ["WIDTH", "NUM_PV", "NUM_SEL", "R_PV", "R_PER", "R_SEL", "R_CONST", "N_REGS", "N_OPS", "N_CONSTS", "N_ENTRIES", "ENTRIES_OFF"] {
        let pat = format!("uint256 internal constant {name} = ");
        let i = src.find(&pat).unwrap_or_else(|| panic!("{name}")) + pat.len();
        let v: usize = src[i..].split(';').next().unwrap().trim().parse().unwrap();
        rs.push_str(&format!("pub const {name}: usize = {v};\n"));
    }
    // if (logN == n) return (o0, l0, o1, l1, o2, l2);
    rs.push_str("pub const SEPS: [(usize, [usize; 6]); 6] = [\n");
    for line in src.lines().filter(|l| l.contains("if (logN == ")) {
        let n: usize = line.split("logN == ").nth(1).unwrap().split(')').next().unwrap().trim().parse().unwrap();
        let inner = line.split("return (").nth(1).unwrap().split(')').next().unwrap();
        let v: Vec<usize> = inner.split(',').map(|x| x.trim().parse().unwrap()).collect();
        rs.push_str(&format!("    ({n}, [{}, {}, {}, {}, {}, {}]),\n", v[0], v[1], v[2], v[3], v[4], v[5]));
    }
    rs.push_str("];\n");
    fs::write(out.join("consts.rs"), rs).unwrap();
}
