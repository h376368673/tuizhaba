// 推闸吧 · 电工接线模拟器 — 桌面端入口（Windows / macOS / Linux）
// 全部逻辑在 lib.rs 的 run() 里，移动端由 tauri::mobile_entry_point 直接调 run()。
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

fn main() {
    tuizha_lib::run()
}
