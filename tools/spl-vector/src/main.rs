//! spl-vector <out-dir> [amount]
//! Writes <out-dir>/spl-transfer.public and <out-dir>/spl-transfer.input: the SPL Token
//! `Transfer` vector (default 250) exactly as the sBPF interpreter's tests build it.
use rand_zkvm::sbpf::spl_transfer;
use std::fs;

fn words(w: &[u32]) -> String {
    w.iter().map(|x| x.to_string()).collect::<Vec<_>>().join(" ")
}

fn main() {
    let mut a = std::env::args().skip(1);
    let out = a.next().expect("usage: spl-vector <out-dir> [amount]");
    let amount: u64 = a.next().map(|s| s.parse().expect("amount")).unwrap_or(250);
    let call = spl_transfer(amount);
    fs::write(format!("{out}/spl-transfer.public"), words(&call.public_words())).unwrap();
    fs::write(format!("{out}/spl-transfer.input"), words(&call.input_words())).unwrap();
    eprintln!(
        "spl-transfer: {} public words (the ELF), {} private words (the instruction)",
        call.public_words().len(),
        call.input_words().len()
    );
}
