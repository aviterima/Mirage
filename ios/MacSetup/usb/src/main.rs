use std::path::{Path, PathBuf};

fn main() {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let ipa = match args.as_slice() {
        [] => None,
        [file] if Path::new(file).is_file() => Some(PathBuf::from(file)),
        _ => std::process::exit(19),
    };
    std::process::exit(mirage_usb_setup::run(ipa));
}
