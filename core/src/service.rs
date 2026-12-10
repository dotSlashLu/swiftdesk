use swiftdesk_core::*;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    crate::common::load_custom_client();
    if args.len() > 1 && args[1] == "--write-plists" {
        if let Err(e) = swiftdesk_core::platform::write_plists() {
            eprintln!("Failed to write plists: {}", e);
            std::process::exit(1);
        }
        std::process::exit(0);
    }
    hbb_common::init_log(false, "service");
    crate::start_os_service();
}
