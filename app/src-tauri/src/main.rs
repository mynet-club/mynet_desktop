#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

fn main() {
    if matches!(std::env::args_os().nth(1).as_deref(), Some(arg) if arg == "--version" || arg == "-V")
    {
        #[cfg(windows)]
        {
            #[link(name = "kernel32")]
            extern "system" {
                fn AttachConsole(process_id: u32) -> i32;
            }
            // The Windows GUI subsystem starts without a console.
            unsafe {
                AttachConsole(u32::MAX);
            }
        }
        println!("mynet-desktop {}", env!("CARGO_PKG_VERSION"));
        println!("build: {}", mynet_desktop_lib::RELEASE_BUILD);
        return;
    }
    mynet_desktop_lib::run();
}
