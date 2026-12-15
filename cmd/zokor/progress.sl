// Live build progress reporting for zokor start / zokor watch.
//
// On an interactive terminal (stderr is a TTY), renders an in-place spinner
// with elapsed time and clears the line when the build finishes or is
// cancelled. When stderr is not a TTY (CI, redirected logs), prints a single
// start line and a periodic heartbeat for long builds without ANSI escapes.

import "io";
import "os";
import "time";

gc struct BuildProgress {
    label: str,
    start_ns: int,
    is_tty: bool,
    stop: chan[bool],
    done: chan[bool],
    stopped: bool
}

// Formats a duration in nanoseconds as human-readable elapsed time:
// "0.4s", "12.3s", "1m 04s".
fn format_elapsed(ns: int) -> str {
    if ns < 0 { ns = 0; }
    let tenths = ns / 100000000;
    if tenths < 600 {
        let secs = tenths / 10;
        let rem = tenths % 10;
        return to_str(secs) + "." + to_str(rem) + "s";
    }
    let total_secs = tenths / 10;
    let mins = total_secs / 60;
    let secs = total_secs % 60;
    let sec_str = to_str(secs);
    if secs < 10 {
        sec_str = "0" + sec_str;
    }
    return to_str(mins) + "m " + sec_str + "s";
}

// Formats a byte count as a compact human-readable size: "512 B", "42 KB", "18.4 MB".
fn format_bytes(n: int) -> str {
    if n < 0 { return "0 B"; }
    if n < 1024 {
        return to_str(n) + " B";
    }
    if n < 1024 * 1024 {
        return to_str(n / 1024) + " KB";
    }
    let tenths_mb = (n * 10) / (1024 * 1024);
    let whole = tenths_mb / 10;
    let rem = tenths_mb % 10;
    return to_str(whole) + "." + to_str(rem) + " MB";
}

fn is_ignored_count_dir(name: str) -> bool {
    return name == ".git" || name == ".zokor" || name == "bin" ||
           name == "build" || name == "dist" || name == "node_modules" ||
           name == ".cache" || name == "testdata" || name == "tests";
}

// Counts non-test .sl source files under `dir` recursively (bounded depth so
// symlinks or giant trees cannot stall startup).
fn count_sl_files_dir(dir: str, depth: int) -> int {
    if depth > 12 { return 0; }
    let r = os.read_dir(dir);
    guard let entries = r else | _ | { return 0; }
    let total = 0;
    for name in entries {
        if len(name) == 0 { continue; }
        if is_ignored_count_dir(name) { continue; }
        let path = name;
        if dir != "." && len(dir) > 0 {
            path = dir + "/" + name;
        }
        if os.is_dir(path) {
            total = total + count_sl_files_dir(path, depth + 1);
        } else if strings_has_suffix(name, ".sl") && !strings_has_suffix(name, "_test.sl") {
            total = total + 1;
        }
    }
    return total;
}

// Counts source files relevant to `entry` (its parent directory, e.g. "src",
// or "." if entry is in the current directory).
fn count_source_files(entry: str) -> int {
    let dir = parent_of(entry);
    if len(dir) == 0 {
        dir = ".";
    }
    let n = count_sl_files_dir(dir, 0);
    if n <= 0 && os.is_file(entry) {
        return 1;
    }
    return n;
}

fn build_label(entry: str, bin_path: str, release: bool) -> str {
    let n = count_source_files(entry);
    let mode = "dev";
    if release {
        mode = "release";
    }
    let files_part = "";
    if n == 1 {
        files_part = "1 file, ";
    } else if n > 1 {
        files_part = to_str(n) + " files, ";
    }
    if len(bin_path) > 0 {
        return "building " + entry + " -> " + bin_path + " (" + files_part + mode + ")";
    }
    return "building " + entry + " (" + files_part + mode + ")";
}

fn build_summary(bin_path: str, elapsed_ns: int) -> str {
    let dur = format_elapsed(elapsed_ns);
    let sz_r = os.size(bin_path);
    guard let sz = sz_r else | _ | {
        return "[zokor] built " + bin_path + " in " + dur;
    }
    return "[zokor] built " + bin_path + " (" + format_bytes(sz) + ") in " + dur;
}

fn progress_worker(p: BuildProgress) {
    let frames: [str] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];
    let frame_idx = 0;
    let tick = 0;
    let last_heartbeat_sec = 0;

    if p.is_tty {
        io.eprint("\r\x1b[2K[zokor] " + frames[0] + " " + p.label + "... 0.0s");
    } else {
        log_info("[zokor] " + p.label + "...");
    }

    while true {
        let should_stop = false;
        select {
            case let _ = chan_recv(p.stop) {
                should_stop = true;
            }
            default {}
        }
        if should_stop {
            break;
        }
        time.sleep(50000000); // 50ms for crisp cancellation
        tick = tick + 1;

        // Re-check stop right after waking so we don't draw a stale frame
        // after the compiler already exited.
        select {
            case let _ = chan_recv(p.stop) {
                should_stop = true;
            }
            default {}
        }
        if should_stop {
            break;
        }

        let elapsed_ns = (time.mono() as int) - p.start_ns;
        if p.is_tty {
            if tick % 2 == 0 {
                frame_idx = (frame_idx + 1) % len(frames);
                io.eprint("\r\x1b[2K[zokor] " + frames[frame_idx] + " " + p.label + "... " + format_elapsed(elapsed_ns));
            }
        } else {
            let secs = elapsed_ns / 1000000000;
            if secs >= last_heartbeat_sec + 10 {
                last_heartbeat_sec = (secs / 10) * 10;
                log_info("[zokor] still building... (" + to_str(last_heartbeat_sec) + "s)");
            }
        }
    }

    if p.is_tty {
        io.eprint("\r\x1b[2K");
    }
    chan_send(p.done, true);
}

fn start_build_progress(entry: str, bin_path: str, release: bool) -> BuildProgress {
    let p = BuildProgress {
        label: build_label(entry, bin_path, release),
        start_ns: time.mono() as int,
        is_tty: io.is_tty(2),
        stop: make_chan(1),
        done: make_chan(1),
        stopped: false
    };
    spawn progress_worker(p);
    return p;
}

// Stops the progress reporter and returns elapsed nanoseconds. Safe to call
// more than once.
fn stop_build_progress(p: BuildProgress) -> int {
    let elapsed_ns = (time.mono() as int) - p.start_ns;
    if p.stopped {
        return elapsed_ns;
    }
    p.stopped = true;
    select {
        case chan_send(p.stop, true) {}
        default {}
    }
    let _ = chan_recv(p.done);
    return elapsed_ns;
}
