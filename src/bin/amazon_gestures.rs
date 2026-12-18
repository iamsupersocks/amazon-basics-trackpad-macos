//! Opt-in gestures for the Amazon Basics USB touchpad (248a:8278).
//!
//! - `check`: whether this process may post input events. Never
//!   prompts, never touches USB.
//! - `replay [FILE]`: replays id4 hex reports (stdin when FILE is
//!   absent or `-`) through the gesture engine with a recorder. No
//!   hardware, no event posting.
//! - `live --probe PATH`: refuses to start without event-posting
//!   access or while another companion holds the instance lock; then
//!   launches the Swift probe in `stream` mode, reads its compact
//!   lines from a pipe and drives the gesture engine. On Ctrl-C,
//!   SIGTERM, SIGHUP, producer exit or stall, it closes every gesture
//!   quietly (no click, no shortcut, button released), closes the pipe
//!   and waits for the probe to restore the device.
//! - `live --probe PATH --service reset|wait`: permanent continuous
//!   service driven by the Gestes Pavé menu bar app. Machine status
//!   lines on stdout (`etat …`, `fin <VERDICT> <code>`), commands on
//!   stdin (`curseur <value>`), and stdin end of file stops it with the
//!   same restoration, so a dead app never leaves the probe running.

#![allow(non_upper_case_globals)]

use anyhow::{Context, Result, bail};
use clap::{Parser, Subcommand};
use core_foundation_sys::base::CFRelease;
use core_foundation_sys::runloop::{CFRunLoopRunInMode, kCFRunLoopDefaultMode};
use macos_trackpad_companion::amazon::{
    AmazonOutput, ContactGate, DesktopShortcut, PROBE_EXIT_DEVICE_GONE, PROBE_EXIT_MOUSE_ONLY,
    PROBE_EXIT_NO_CONTACT, PROBE_EXIT_REARM_REFUSED, PROBE_EXIT_RESET_FAILED, PROBE_EXIT_RESET_NOT_REPUBLISHED,
    PROBE_EXIT_RESET_REFUSED, PROBE_EXIT_RESTORE_UNVERIFIED, ProbeLaunch, ProbeLine, ProbeMarkers, ServiceCommand,
    ServiceStatus, ServiceStatusTracker, Session, ShortcutSink, decode_report, live_outcome, order_broken_outcome,
    parse_hex_line, parse_service_command, probe_arguments, replay, service_status_for_marker,
};
use macos_trackpad_companion::{config, gesture, instance_lock, output};
use macos_trackpad_companion::scan_clock::ScanTimeClock;
use macos_trackpad_companion::time::Timestamp;
use std::ffi::c_void;
use std::io::{BufReader, Read, Write};
use std::os::fd::AsRawFd;
use std::path::PathBuf;
use std::process::{Command as ProcessCommand, ExitStatus, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGPreflightPostEventAccess() -> bool;
    fn CGEventSourceCreate(state: i32) -> *mut c_void;
    fn CGEventCreateKeyboardEvent(source: *mut c_void, key_code: u16, key_down: bool) -> *mut c_void;
    fn CGEventSetFlags(event: *mut c_void, flags: u64);
    fn CGEventPost(tap: u32, event: *mut c_void);
}

const kCGEventSourceStateHIDSystemState: i32 = 1;
const kCGHIDEventTap: u32 = 0;
const kCGEventFlagMaskControl: u64 = 0x0004_0000;
const kCGEventFlagMaskNumericPad: u64 = 0x0020_0000;
const kCGEventFlagMaskSecondaryFn: u64 = 0x0080_0000;

const EXIT_POST_ACCESS_MISSING: i32 = 10;
const EXIT_ALREADY_RUNNING: i32 = 11;
const POLL_MILLISECONDS: i32 = 10;
const STALE_TOUCH: Duration = Duration::from_secs(2);
const STALL_BEFORE_READY: Duration = Duration::from_secs(15);
const STALL_AFTER_READY: Duration = Duration::from_secs(3);

static STOP_REQUESTED: AtomicBool = AtomicBool::new(false);

#[derive(Parser, Debug)]
#[command(version, about = "Opt-in gestures for the Amazon Basics USB touchpad 248a:8278")]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand, Debug)]
enum Command {
    /// Report whether event posting is authorized. No prompt, no USB.
    Check,
    /// Replay id4 hex reports (one per line) without hardware or event posting.
    Replay {
        /// Input file; stdin when absent or `-`.
        #[arg(value_name = "FILE")]
        file: Option<PathBuf>,
        /// Print only the final summary line.
        #[arg(long)]
        summary_only: bool,
    },
    /// Launch the Swift probe in stream mode and drive real gestures.
    Live {
        /// Path to the compiled apple-gestures-usb-probe binary.
        #[arg(long, value_name = "PATH")]
        probe: PathBuf,
        /// Bounded trial length in seconds.
        #[arg(
            long,
            value_name = "SECONDS",
            conflicts_with = "continuous",
            required_unless_present_any = ["continuous", "service"],
            value_parser = clap::value_parser!(u32).range(1..=3600)
        )]
        seconds: Option<u32>,
        /// Permanent service for the Gestes Pavé menu bar app, always
        /// continuous. `reset`: subscribe to the next connection, then
        /// reset the single present pad once and take only its
        /// republication (bounded by --wait-seconds). `wait`: wait without
        /// limit, allowing one reset for a missed connection. Prints machine
        /// status lines on stdout and stops when stdin reaches end of file.
        #[arg(long, value_enum, value_name = "KIND", conflicts_with_all = ["seconds", "continuous", "present", "rearm"])]
        service: Option<ServiceKind>,
        /// Run until Ctrl-C, SIGTERM, unplug or probe exit.
        #[arg(long)]
        continuous: bool,
        /// Take the already connected pad instead of waiting for a replug.
        #[arg(long)]
        present: bool,
        /// Experimental: rearm the single pad already driven by macOS, in
        /// place (hands off, deconfigure, reconfigure, then touch when
        /// told). One bounded attempt; needs --seconds.
        #[arg(long, requires = "seconds", conflicts_with_all = ["present", "continuous", "wait_seconds"])]
        rearm: bool,
        /// How long to wait for the replug (wait mode only).
        #[arg(
            long,
            value_name = "SECONDS",
            default_value_t = 60,
            conflicts_with = "present",
            value_parser = clap::value_parser!(u32).range(1..=120)
        )]
        wait_seconds: u32,
        /// TOML config (cursor, scroll, pinch/rotate/swipe policies).
        #[arg(long, value_name = "PATH")]
        config: Option<PathBuf>,
    },
}

#[derive(clap::ValueEnum, Clone, Copy, Debug, PartialEq, Eq)]
enum ServiceKind {
    Reset,
    Wait,
}

fn main() {
    let cli = Cli::parse();
    let code = match cli.command {
        Command::Check => run_check(),
        Command::Replay { file, summary_only } => match run_replay(file, summary_only) {
            Ok(code) => code,
            Err(error) => {
                report(&format!("replay failed: {error:#}"));
                2
            }
        },
        Command::Live {
            probe,
            seconds,
            service,
            continuous,
            present,
            rearm,
            wait_seconds,
            config,
        } => {
            let plan = LivePlan {
                probe,
                seconds: if continuous || service.is_some() { None } else { seconds },
                service,
                present,
                rearm,
                wait_seconds,
                config,
            };
            let service_mode = plan.service.is_some();
            match run_live(plan) {
                Ok(code) => code,
                Err(error) => {
                    report(&format!("live refused: {error:#}"));
                    if service_mode {
                        status_line("fin INCONCLUSIVE 2");
                    }
                    2
                }
            }
        }
    };
    std::process::exit(code);
}

fn report(message: &str) {
    let _ = writeln!(std::io::stderr(), "amazon-gestures: {message}");
}

/// Service mode only: one machine status line on stdout, flushed at once.
/// A closed stdout is ignored (stdin end of file stops the service).
fn status_line(line: &str) {
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "{line}");
    let _ = out.flush();
}

fn post_access_granted() -> bool {
    unsafe { CGPreflightPostEventAccess() }
}

fn run_check() -> i32 {
    if post_access_granted() {
        println!("event posting: authorized");
        0
    } else {
        println!(
            "event posting: NOT authorized for this binary (System Settings > Privacy & Security > \
             Accessibility). No prompt was shown and no USB access was attempted."
        );
        1
    }
}

fn run_replay(file: Option<PathBuf>, summary_only: bool) -> Result<i32> {
    let stdout = std::io::stdout();
    let mut out = stdout.lock();
    let result = match file {
        Some(path) if path.as_os_str() != "-" => {
            let handle = std::fs::File::open(&path)
                .with_context(|| format!("open {}", path.display()))?;
            replay(BufReader::new(handle), &mut out, summary_only)?
        }
        _ => replay(std::io::stdin().lock(), &mut out, summary_only)?,
    };
    out.flush()?;
    Ok(result.exit_code())
}

struct LivePlan {
    probe: PathBuf,
    seconds: Option<u32>,
    service: Option<ServiceKind>,
    present: bool,
    rearm: bool,
    wait_seconds: u32,
    config: Option<PathBuf>,
}

impl LivePlan {
    fn launch(&self) -> ProbeLaunch {
        if let Some(kind) = self.service {
            match kind {
                ServiceKind::Reset => ProbeLaunch::ServiceReset {
                    wait_seconds: self.wait_seconds,
                },
                ServiceKind::Wait => ProbeLaunch::ServiceWait,
            }
        } else if self.rearm {
            ProbeLaunch::Rearm
        } else if self.present {
            ProbeLaunch::Present
        } else {
            ProbeLaunch::Wait {
                wait_seconds: self.wait_seconds,
            }
        }
    }
}

/// Posts Control+arrow as one key-down/key-up pair. Both events are
/// created before either is posted, so a half-posted key cannot stay
/// down.
struct KeyPoster {
    source: *mut c_void,
}

impl KeyPoster {
    fn new() -> Self {
        Self {
            source: unsafe { CGEventSourceCreate(kCGEventSourceStateHIDSystemState) },
        }
    }
}

impl Drop for KeyPoster {
    fn drop(&mut self) {
        if !self.source.is_null() {
            unsafe { CFRelease(self.source as *const c_void) };
        }
    }
}

impl ShortcutSink for KeyPoster {
    fn post_shortcut(&self, shortcut: DesktopShortcut) {
        let key_code = shortcut.arrow_key_code();
        let flags = kCGEventFlagMaskControl | kCGEventFlagMaskSecondaryFn | kCGEventFlagMaskNumericPad;
        let pressed = unsafe { CGEventCreateKeyboardEvent(self.source, key_code, true) };
        let released = unsafe { CGEventCreateKeyboardEvent(self.source, key_code, false) };
        if !pressed.is_null() && !released.is_null() {
            unsafe {
                CGEventSetFlags(pressed, flags);
                CGEventSetFlags(released, flags);
                CGEventPost(kCGHIDEventTap, pressed);
                CGEventPost(kCGHIDEventTap, released);
            }
            report(&format!("shortcut {} ({})", shortcut.keys(), shortcut.meaning()));
        }
        for event in [pressed, released] {
            if !event.is_null() {
                unsafe { CFRelease(event as *const c_void) };
            }
        }
    }
}

extern "C" fn on_stop_signal(_signal: libc::c_int) {
    STOP_REQUESTED.store(true, Ordering::SeqCst);
}

fn install_stop_handlers() {
    let handler = on_stop_signal as extern "C" fn(libc::c_int) as libc::sighandler_t;
    unsafe {
        libc::signal(libc::SIGINT, handler);
        libc::signal(libc::SIGTERM, handler);
        libc::signal(libc::SIGHUP, handler);
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
    }
}

fn enable_to_policy(enable: &config::GestureEnable) -> output::GesturePolicy {
    match enable {
        config::GestureEnable::On => output::GesturePolicy::On,
        config::GestureEnable::Off => output::GesturePolicy::Off,
        config::GestureEnable::Only(apps) => output::GesturePolicy::Only(apps.clone()),
        config::GestureEnable::Except(apps) => output::GesturePolicy::Except(apps.clone()),
    }
}

/// In this mode swipes become Control+arrow shortcuts; the configured
/// swipe backend is not used, only its `enable` policy.
fn swipe_policy_only(axis: &config::SwipeAxisCfg) -> output::SwipeConfig {
    output::SwipeConfig {
        policy: enable_to_policy(&axis.enable),
        backend: output::SwipeBackend::Off,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum StopReason {
    Signal,
    ProducerEnded,
    ProducerStalled,
    ReadError,
    MarkerOrder,
    /// Service mode: the supervising app closed our stdin (it quit,
    /// crashed or asked to stop).
    ParentGone,
}

fn run_live(plan: LivePlan) -> Result<i32> {
    let service = plan.service.is_some();
    if !post_access_granted() {
        report(
            "event posting is not authorized for this binary; no USB access attempted. \
             Grant Accessibility, then run `amazon-gestures check`.",
        );
        if service {
            status_line("etat permission");
            status_line(&format!("fin POST_ACCESS_MISSING {EXIT_POST_ACCESS_MISSING}"));
        }
        return Ok(EXIT_POST_ACCESS_MISSING);
    }
    if !plan.probe.is_file() {
        bail!("probe binary {} not found", plan.probe.display());
    }
    let launch = plan.launch();
    let Some(arguments) = probe_arguments(launch, plan.seconds) else {
        bail!("--rearm needs a bounded --seconds trial; no USB access attempted");
    };
    let (cfg, _) = config::load(plan.config.as_deref())?;
    let lock = match instance_lock::acquire() {
        Ok(lock) => lock,
        Err(error) => {
            report(&format!("{error:#}; no USB access attempted"));
            if service {
                status_line(&format!("fin ALREADY_RUNNING {EXIT_ALREADY_RUNNING}"));
            }
            return Ok(EXIT_ALREADY_RUNNING);
        }
    };
    env_logger::Builder::new()
        .filter_level(log::LevelFilter::Warn)
        .init();
    install_stop_handlers();

    let mut child = ProcessCommand::new(&plan.probe)
        .args(&arguments)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .with_context(|| format!("launch {}", plan.probe.display()))?;
    let mut producer = child.stdout.take().context("probe stdout pipe")?;
    report(&format!(
        "probe launched ({}); {}",
        arguments.join(" "),
        match launch {
            ProbeLaunch::Present => "taking the connected pad",
            ProbeLaunch::Rearm => "experimental rearm of the connected pad, one attempt; wait for the hands-off phase",
            ProbeLaunch::Wait { .. } => "unplug and replug the pad now",
            ProbeLaunch::ServiceReset { .. } => "service: one targeted reset of the present pad after the probe subscribes",
            ProbeLaunch::ServiceWait => "service: waiting for the pad to be plugged in",
        }
    ));

    let emitter = output::Emitter::new(output::Config {
        scroll_accel: cfg.scroll.sensitivity,
        natural_scroll: cfg.scroll.natural,
        pinch: enable_to_policy(&cfg.gestures.pinch.enable),
        rotate: enable_to_policy(&cfg.gestures.rotate.enable),
        horizontal_swipe: swipe_policy_only(&cfg.gestures.swipe.horizontal),
        vertical_swipe: swipe_policy_only(&cfg.gestures.swipe.vertical),
    });
    let cursor_accel = gesture::CursorAccel {
        px_per_mm_at_ref: cfg.cursor.sensitivity,
        exponent: cfg.cursor.accel_exponent,
        ref_mm_per_sec: cfg.cursor.accel_ref,
    };
    let amazon_output = AmazonOutput::new(emitter, KeyPoster::new());
    let mut session = Session::new(&amazon_output, cursor_accel);
    let mut clock = ScanTimeClock::new();

    let descriptor = producer.as_raw_fd();
    let mut pending: Vec<u8> = Vec::with_capacity(512);
    let mut chunk = [0u8; 4096];
    let mut markers = ProbeMarkers::new(plan.rearm);
    let mut gate = ContactGate::default();
    let mut accepted = 0u64;
    let mut rejected = 0u64;
    let mut last_bytes_at = Instant::now();
    let mut last_report_at = Instant::now();
    let mut status = ServiceStatusTracker::default();
    let mut advance_status = |next: ServiceStatus| {
        if service {
            if let Some(line) = status.advance(next) {
                status_line(line);
            }
        }
    };
    let parent = std::io::stdin();
    let parent_descriptor = parent.as_raw_fd();
    let mut parent_pending: Vec<u8> = Vec::with_capacity(128);
    let mut pending_cursor: Option<f64> = None;
    let reason = 'stream: loop {
        if STOP_REQUESTED.load(Ordering::SeqCst) {
            break StopReason::Signal;
        }
        let mut poll_entries = [
            libc::pollfd {
                fd: descriptor,
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: if service { parent_descriptor } else { -1 },
                events: libc::POLLIN,
                revents: 0,
            },
        ];
        let polled = unsafe { libc::poll(poll_entries.as_mut_ptr(), 2, POLL_MILLISECONDS) };
        if polled < 0 {
            if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            break StopReason::ReadError;
        }
        if service && poll_entries[1].revents != 0 {
            let mut command_chunk = [0u8; 256];
            let count = unsafe {
                libc::read(parent_descriptor, command_chunk.as_mut_ptr().cast(), command_chunk.len())
            };
            if count == 0 {
                break StopReason::ParentGone;
            }
            if count < 0 {
                let error = std::io::Error::last_os_error();
                if error.kind() != std::io::ErrorKind::Interrupted && error.kind() != std::io::ErrorKind::WouldBlock {
                    break StopReason::ParentGone;
                }
            } else {
                parent_pending.extend_from_slice(&command_chunk[..count as usize]);
                while let Some(position) = parent_pending.iter().position(|byte| *byte == b'\n') {
                    let line: Vec<u8> = parent_pending.drain(..=position).collect();
                    match parse_service_command(&String::from_utf8_lossy(&line[..line.len() - 1])) {
                        Some(ServiceCommand::Cursor(value)) => pending_cursor = Some(value),
                        None => report("ignored an unknown command from the menu bar app"),
                    }
                }
                if parent_pending.len() > 1024 {
                    parent_pending.clear();
                }
            }
        }
        if let Some(value) = pending_cursor {
            let tuned = gesture::CursorAccel {
                px_per_mm_at_ref: value,
                ..cursor_accel
            };
            if session.set_cursor_accel(tuned) {
                pending_cursor = None;
                report(&format!("cursor sensitivity set to {value}"));
            }
        }
        if poll_entries[0].revents != 0 {
            match producer.read(&mut chunk) {
                Ok(0) => break StopReason::ProducerEnded,
                Ok(count) => {
                    last_bytes_at = Instant::now();
                    pending.extend_from_slice(&chunk[..count]);
                    while let Some(position) = pending.iter().position(|byte| *byte == b'\n') {
                        let line: Vec<u8> = pending.drain(..=position).collect();
                        let text = String::from_utf8_lossy(&line[..line.len() - 1]);
                        if let Some(next) = text.trim().strip_prefix('#').and_then(service_status_for_marker) {
                            advance_status(next);
                        }
                        let trimmed = match markers.route(&text) {
                            ProbeLine::Blank => continue,
                            ProbeLine::Marker(message) => {
                                if let Some(message) = message {
                                    report(message);
                                }
                                continue;
                            }
                            ProbeLine::OutOfOrder => break 'stream StopReason::MarkerOrder,
                            ProbeLine::Report(trimmed) => trimmed,
                        };
                        match parse_hex_line(trimmed).and_then(|bytes| decode_report(&bytes)) {
                            Ok(decoded) => {
                                accepted += 1;
                                last_report_at = Instant::now();
                                let now = clock.observe(decoded.scan_time, Timestamp::now());
                                session.feed(&decoded, now);
                                if gate.observe(&decoded) {
                                    report("ready: gestures active");
                                    advance_status(ServiceStatus::Active);
                                }
                            }
                            Err(_) => rejected += 1,
                        }
                    }
                    if pending.len() > 4096 {
                        pending.clear();
                        rejected += 1;
                    }
                }
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
                Err(_) => break StopReason::ReadError,
            }
        }
        unsafe {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, 1);
        }
        if session.touching() && last_report_at.elapsed() > STALE_TOUCH {
            session.quiet_lift(Timestamp::now());
        }
        let stall_limit = if markers.armed() { STALL_AFTER_READY } else { STALL_BEFORE_READY };
        if last_bytes_at.elapsed() > stall_limit {
            break StopReason::ProducerStalled;
        }
    };

    session.quiet_lift(Timestamp::now());
    drop(session);
    drop(amazon_output);
    drop(producer);
    advance_status(ServiceStatus::Restoring);

    let status = match child.try_wait() {
        Ok(Some(status)) => status,
        _ => {
            unsafe {
                libc::kill(child.id() as libc::pid_t, libc::SIGTERM);
            }
            child.wait().context("wait for probe")?
        }
    };
    drop(lock);
    let consumer_failed = matches!(
        reason,
        StopReason::ReadError | StopReason::ProducerStalled | StopReason::MarkerOrder
    );
    let mut outcome = live_outcome(status.code(), gate.active(), consumer_failed);
    if reason == StopReason::MarkerOrder {
        report("rearm stream sent a report before TOUCH NOW; stopped without feeding it");
        outcome = order_broken_outcome(outcome);
    }
    report(&format!(
        "stopped reason={reason:?} reports={accepted} rejected={rejected} probe_exit={}",
        describe_status(status)
    ));
    match outcome.code {
        PROBE_EXIT_RESTORE_UNVERIFIED => report("device restoration not confirmed: unplug and replug the pad"),
        PROBE_EXIT_MOUSE_ONLY => report("the pad sent mouse reports but no touch contact; it was handed back to macOS"),
        PROBE_EXIT_NO_CONTACT => report("no touch contact reached the gestures; the pad was handed back to macOS"),
        PROBE_EXIT_REARM_REFUSED => {
            report("rearm refused: both interfaces were not HID boot 3/1/2 with their Apple HID driver attached; nothing was seized")
        }
        PROBE_EXIT_DEVICE_GONE => report("the pad was unplugged; the next plug-in can be taken again"),
        PROBE_EXIT_RESET_REFUSED => report("reset refused: no single pad with the exact identity; nothing was touched"),
        PROBE_EXIT_RESET_FAILED => report("macOS refused the targeted reset; nothing stays seized"),
        PROBE_EXIT_RESET_NOT_REPUBLISHED => report("the pad did not come back after the reset; it stays with macOS"),
        _ => {}
    }
    report(&format!("verdict {} exit={}", outcome.verdict, outcome.code));
    if service {
        status_line(&format!("fin {} {}", outcome.verdict, outcome.code));
    }
    Ok(outcome.code)
}

fn describe_status(status: ExitStatus) -> String {
    match status.code() {
        Some(code) => code.to_string(),
        None => "killed by signal".to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::CommandFactory;

    fn parse(extra: &[&str]) -> Result<Cli, clap::Error> {
        let mut words = vec!["amazon-gestures", "live", "--probe", "probe-binary"];
        words.extend_from_slice(extra);
        Cli::try_parse_from(words)
    }

    fn launch_of(cli: Cli) -> (ProbeLaunch, Option<u32>) {
        match cli.command {
            Command::Live {
                probe,
                seconds,
                service,
                continuous,
                present,
                rearm,
                wait_seconds,
                config,
            } => {
                let plan = LivePlan {
                    probe,
                    seconds: if continuous || service.is_some() { None } else { seconds },
                    service,
                    present,
                    rearm,
                    wait_seconds,
                    config,
                };
                (plan.launch(), plan.seconds)
            }
            other => panic!("unexpected command {other:?}"),
        }
    }

    #[test]
    fn cli_definition_is_consistent() {
        Cli::command().debug_assert();
    }

    #[test]
    fn rearm_is_bounded_and_exclusive() {
        let accepted = parse(&["--rearm", "--seconds", "60"]).expect("bounded rearm");
        assert_eq!(launch_of(accepted), (ProbeLaunch::Rearm, Some(60)));
        assert!(parse(&["--rearm"]).is_err());
        assert!(parse(&["--rearm", "--continuous"]).is_err());
        assert!(parse(&["--rearm", "--seconds", "60", "--continuous"]).is_err());
        assert!(parse(&["--rearm", "--present", "--seconds", "60"]).is_err());
        assert!(parse(&["--rearm", "--wait-seconds", "10", "--seconds", "60"]).is_err());
    }

    #[test]
    fn existing_live_modes_are_unchanged() {
        let present = parse(&["--present", "--seconds", "120"]).expect("present");
        assert_eq!(launch_of(present), (ProbeLaunch::Present, Some(120)));
        let waiting = parse(&["--continuous"]).expect("wait continuous");
        assert_eq!(launch_of(waiting), (ProbeLaunch::Wait { wait_seconds: 60 }, None));
        let custom = parse(&["--wait-seconds", "30", "--seconds", "90"]).expect("wait bounded");
        assert_eq!(launch_of(custom), (ProbeLaunch::Wait { wait_seconds: 30 }, Some(90)));
    }

    #[test]
    fn service_is_continuous_and_exclusive() {
        let reset = parse(&["--service", "reset", "--wait-seconds", "18"]).expect("service reset");
        assert_eq!(launch_of(reset), (ProbeLaunch::ServiceReset { wait_seconds: 18 }, None));
        let waiting = parse(&["--service", "wait"]).expect("service wait");
        assert_eq!(launch_of(waiting), (ProbeLaunch::ServiceWait, None));
        assert!(parse(&["--service", "reset", "--seconds", "60"]).is_err());
        assert!(parse(&["--service", "reset", "--continuous"]).is_err());
        assert!(parse(&["--service", "reset", "--present"]).is_err());
        assert!(parse(&["--service", "reset", "--rearm"]).is_err());
        assert!(parse(&["--service", "other"]).is_err());
        assert!(parse(&["--service"]).is_err());
        assert!(parse(&[]).is_err(), "a trial still needs --seconds or --continuous");
    }
}
