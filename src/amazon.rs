//! Opt-in bridge for the Amazon Basics USB touchpad (VID 0x248a,
//! PID 0x8278). The Swift probe in `probes/apple-gestures-usb-probe`
//! owns the USB side and streams raw PTP report id 4 (30 bytes, hex,
//! one per line). This module decodes those reports into the existing
//! [`crate::gesture::State`] and its [`Output`] trait.
//!
//! Differences from the default HID path, all confined to this mode:
//!
//! - Three/four-finger swipes do not drive the synthetic DockSwipe
//!   backend. [`Session`] tracks each segment with at least three Tip
//!   contacts on its own, independent of the engine's early axis lock
//!   and of its latch until full lift. A segment ends on full lift or
//!   when fewer than three fingers remain for [`SEGMENT_DROPOUT_GRACE`];
//!   it then posts at most one Control+arrow shortcut through a
//!   [`ShortcutSink`], on the axis dominant in its net travel (fingers
//!   left → Ctrl+Left, right → Ctrl+Right, up → Ctrl+Up, down →
//!   Ctrl+Down). One touch, up to the moment no Tip contact remains,
//!   posts at most one shortcut: after a 3 → 2 → 3 sequence the later
//!   segments post nothing until the full release. Two gestures
//!   separated by a full release post one shortcut each. The engine's
//!   swipe phases are only observed.
//! - A tap-derived click is suppressed when the physical button was
//!   pressed during the same touch, so a physical click is not doubled.
//! - A physical press that starts with two or more Tip contacts is not
//!   forwarded at all until the button is physically released, even if
//!   fingers lift meanwhile. A press started with zero or one finger
//!   is forwarded unchanged (click and drag).
//! - [`Session::quiet_lift`] closes every in-flight gesture without
//!   clicks, shortcuts or inertia, and releases a held button. Used on
//!   shutdown, producer loss and stale touches.
//!
//! Everything here is pure logic: [`replay`] runs it against a
//! recording [`Output`] without hardware and without posting events.

use crate::gesture::{CursorAccel, State};
use crate::output::{MouseButton, Output, Phase, SwipeAxis};
use crate::report::{Contact, Frame};
use crate::time::Timestamp;
use std::cell::{Cell, RefCell};
use std::fmt;
use std::io::{BufRead, Write};
use std::time::Duration;

pub const VENDOR_ID: u16 = 0x248a;
pub const PRODUCT_ID: u16 = 0x8278;
pub const REPORT_ID: u8 = 0x04;
pub const REPORT_LENGTH: usize = 30;
pub const SLOT_COUNT: usize = 5;
const SLOT_STRIDE: usize = 5;
const FIRST_SLOT_OFFSET: usize = 1;
const SCAN_TIME_OFFSET: usize = 26;
const CONTACT_COUNT_OFFSET: usize = 28;
const BUTTON_OFFSET: usize = 29;
pub const LOGICAL_MAX_X: u16 = 1973;
pub const LOGICAL_MAX_Y: u16 = 1458;
pub const PHYSICAL_WIDTH_MM: f64 = 155.8;
pub const PHYSICAL_HEIGHT_MM: f64 = 115.2;
pub const MAXIMUM_LINE_LENGTH: usize = 4096;
/// Final swipe progress (finger travel / 50 mm along the locked axis)
/// needed on lift to post a desktop shortcut. 0.4 is 20 mm: far above
/// jitter, comfortably reachable with three fingers on a 155 mm pad.
pub const SHORTCUT_PROGRESS_THRESHOLD: f64 = 0.4;
/// Finger travel (mm) that maps to progress 1.0, as in the engine.
pub const SWIPE_PROGRESS_REFERENCE_MM: f64 = 50.0;
/// Fewest Tip contacts that form a desktop swipe segment.
pub const SWIPE_MINIMUM_FINGERS: usize = 3;
/// A drop below three fingers shorter than this is a sensor dropout
/// inside one swipe, not the end of the segment. Kept below the ~40 ms
/// two-finger gap measured between two deliberate swipes.
pub const SEGMENT_DROPOUT_GRACE: Duration = Duration::from_millis(24);
/// Per-report displacement above which a contact is treated as a
/// reassigned identifier rather than finger motion, and ignored.
pub const MAXIMUM_CONTACT_STEP_MM: f64 = 15.0;
/// Scan-time step used for the synthetic end-of-input frame in replay.
const REPLAY_TAIL: Duration = Duration::from_millis(8);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RawContact {
    pub slot: usize,
    pub id: u8,
    pub confidence: bool,
    pub tip: bool,
    pub x: u16,
    pub y: u16,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RawReport {
    pub contacts: Vec<RawContact>,
    pub scan_time: u16,
    pub button: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Rejection {
    Empty,
    LineTooLong(usize),
    InvalidHexCharacter(char),
    OddHexDigitCount(usize),
    Length(usize),
    ReportId(u8),
    ContactCount(u8),
    ReservedButtonBits(u8),
    ReservedFlagBits { slot: usize, flags: u8 },
    Coordinate { slot: usize, x: u16, y: u16 },
    DuplicateId(u8),
    UnusedSlotNotEmpty(usize),
}

impl fmt::Display for Rejection {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Rejection::Empty => write!(formatter, "empty line"),
            Rejection::LineTooLong(length) => write!(formatter, "line too long ({length} characters)"),
            Rejection::InvalidHexCharacter(character) => {
                write!(formatter, "invalid hex character {character:?}")
            }
            Rejection::OddHexDigitCount(count) => write!(formatter, "odd hex digit count {count}"),
            Rejection::Length(length) => {
                write!(formatter, "report length {length}, expected {REPORT_LENGTH}")
            }
            Rejection::ReportId(report_id) => write!(formatter, "report id 0x{report_id:02x}, expected 0x04"),
            Rejection::ContactCount(count) => write!(formatter, "contact count {count} above {SLOT_COUNT}"),
            Rejection::ReservedButtonBits(value) => write!(formatter, "reserved button bits 0x{value:02x}"),
            Rejection::ReservedFlagBits { slot, flags } => {
                write!(formatter, "reserved flag bits 0x{flags:02x} in slot {slot}")
            }
            Rejection::Coordinate { slot, x, y } => {
                write!(formatter, "coordinate out of range in slot {slot} x={x} y={y}")
            }
            Rejection::DuplicateId(id) => write!(formatter, "duplicate contact id {id}"),
            Rejection::UnusedSlotNotEmpty(slot) => write!(formatter, "slot {slot} beyond contact count is not empty"),
        }
    }
}

/// Parse one line of hex (spaces and tabs allowed between digits).
pub fn parse_hex_line(text: &str) -> Result<Vec<u8>, Rejection> {
    if text.len() > MAXIMUM_LINE_LENGTH {
        return Err(Rejection::LineTooLong(text.len()));
    }
    let mut nibbles: Vec<u8> = Vec::with_capacity(REPORT_LENGTH * 2);
    for character in text.chars() {
        if matches!(character, ' ' | '\t' | '\r' | '\n') {
            continue;
        }
        let value = character
            .to_digit(16)
            .ok_or(Rejection::InvalidHexCharacter(character))?;
        nibbles.push(value as u8);
    }
    if nibbles.is_empty() {
        return Err(Rejection::Empty);
    }
    if nibbles.len() % 2 != 0 {
        return Err(Rejection::OddHexDigitCount(nibbles.len()));
    }
    Ok(nibbles
        .chunks_exact(2)
        .map(|pair| (pair[0] << 4) | pair[1])
        .collect())
}

/// Strict decoder for the 30-byte report id 4, same rules as the
/// Swift probe's `ReportDecoder.decodeTouch`.
pub fn decode_report(bytes: &[u8]) -> Result<RawReport, Rejection> {
    if bytes.len() != REPORT_LENGTH {
        return Err(Rejection::Length(bytes.len()));
    }
    if bytes[0] != REPORT_ID {
        return Err(Rejection::ReportId(bytes[0]));
    }
    let reported = bytes[CONTACT_COUNT_OFFSET];
    if usize::from(reported) > SLOT_COUNT {
        return Err(Rejection::ContactCount(reported));
    }
    let button_byte = bytes[BUTTON_OFFSET];
    if button_byte & 0xfe != 0 {
        return Err(Rejection::ReservedButtonBits(button_byte));
    }
    let mut contacts = Vec::with_capacity(usize::from(reported));
    let mut seen_ids = 0u8;
    for slot in 0..SLOT_COUNT {
        let base = FIRST_SLOT_OFFSET + SLOT_STRIDE * slot;
        let slot_bytes = &bytes[base..base + SLOT_STRIDE];
        if slot >= usize::from(reported) {
            if slot_bytes.iter().any(|byte| *byte != 0) {
                return Err(Rejection::UnusedSlotNotEmpty(slot));
            }
            continue;
        }
        let flags = slot_bytes[0];
        if flags & 0xe0 != 0 {
            return Err(Rejection::ReservedFlagBits { slot, flags });
        }
        let id = (flags >> 2) & 0x07;
        let x = u16::from_le_bytes([slot_bytes[1], slot_bytes[2]]);
        let y = u16::from_le_bytes([slot_bytes[3], slot_bytes[4]]);
        if x > LOGICAL_MAX_X || y > LOGICAL_MAX_Y {
            return Err(Rejection::Coordinate { slot, x, y });
        }
        let id_bit = 1u8 << id;
        if seen_ids & id_bit != 0 {
            return Err(Rejection::DuplicateId(id));
        }
        seen_ids |= id_bit;
        contacts.push(RawContact {
            slot,
            id,
            confidence: flags & 0x01 != 0,
            tip: flags & 0x02 != 0,
            x,
            y,
        });
    }
    let scan_time = u16::from_le_bytes([bytes[SCAN_TIME_OFFSET], bytes[SCAN_TIME_OFFSET + 1]]);
    Ok(RawReport {
        contacts,
        scan_time,
        button: button_byte & 0x01 != 0,
    })
}

/// Inverse of [`decode_report`]; contacts fill slots in order. Used by
/// tests and to build replay series.
pub fn encode_report(contacts: &[RawContact], scan_time: u16, button: bool) -> [u8; REPORT_LENGTH] {
    let mut bytes = [0u8; REPORT_LENGTH];
    bytes[0] = REPORT_ID;
    let used = contacts.len().min(SLOT_COUNT);
    for (slot, contact) in contacts.iter().take(used).enumerate() {
        let base = FIRST_SLOT_OFFSET + SLOT_STRIDE * slot;
        bytes[base] = u8::from(contact.confidence) | (u8::from(contact.tip) << 1) | ((contact.id & 0x07) << 2);
        bytes[base + 1..base + 3].copy_from_slice(&contact.x.to_le_bytes());
        bytes[base + 3..base + 5].copy_from_slice(&contact.y.to_le_bytes());
    }
    bytes[SCAN_TIME_OFFSET..SCAN_TIME_OFFSET + 2].copy_from_slice(&scan_time.to_le_bytes());
    bytes[CONTACT_COUNT_OFFSET] = used as u8;
    bytes[BUTTON_OFFSET] = u8::from(button);
    bytes
}

pub fn to_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect::<Vec<_>>().join(" ")
}

impl RawReport {
    pub fn has_active_contact(&self) -> bool {
        self.contacts.iter().any(|contact| contact.tip)
    }

    /// Convert to the gesture engine's frame, in millimeters. Every
    /// reported contact is kept with its Tip and Confidence bits; the
    /// engine only tracks contacts whose Tip is set.
    pub fn frame(&self) -> Frame {
        let millimeters_per_x = PHYSICAL_WIDTH_MM / f64::from(LOGICAL_MAX_X);
        let millimeters_per_y = PHYSICAL_HEIGHT_MM / f64::from(LOGICAL_MAX_Y);
        Frame {
            contacts: self
                .contacts
                .iter()
                .map(|contact| Contact {
                    id: contact.id,
                    x: f64::from(contact.x) * millimeters_per_x,
                    y: f64::from(contact.y) * millimeters_per_y,
                    tip: contact.tip,
                    confidence: contact.confidence,
                })
                .collect(),
            scan_time_100us: self.scan_time,
            button: self.button,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum DesktopShortcut {
    /// Fingers moved right: Control+Right arrow.
    NextDesktop,
    /// Fingers moved left: Control+Left arrow.
    PreviousDesktop,
    /// Fingers moved up: Control+Up arrow.
    MissionControl,
    /// Fingers moved down: Control+Down arrow.
    AppExpose,
}

impl DesktopShortcut {
    /// macOS virtual key code of the arrow.
    pub fn arrow_key_code(self) -> u16 {
        match self {
            DesktopShortcut::NextDesktop => 124,
            DesktopShortcut::PreviousDesktop => 123,
            DesktopShortcut::MissionControl => 126,
            DesktopShortcut::AppExpose => 125,
        }
    }

    pub fn keys(self) -> &'static str {
        match self {
            DesktopShortcut::NextDesktop => "ctrl+right",
            DesktopShortcut::PreviousDesktop => "ctrl+left",
            DesktopShortcut::MissionControl => "ctrl+up",
            DesktopShortcut::AppExpose => "ctrl+down",
        }
    }

    pub fn meaning(self) -> &'static str {
        match self {
            DesktopShortcut::NextDesktop => "next-desktop",
            DesktopShortcut::PreviousDesktop => "previous-desktop",
            DesktopShortcut::MissionControl => "mission-control",
            DesktopShortcut::AppExpose => "app-expose",
        }
    }
}

/// Map a finished swipe to its shortcut. Positive progress means the
/// fingers moved right (horizontal) or down (vertical).
pub fn shortcut_for(axis: SwipeAxis, signed_progress: f64) -> Option<DesktopShortcut> {
    if !signed_progress.is_finite() || signed_progress.abs() < SHORTCUT_PROGRESS_THRESHOLD {
        return None;
    }
    Some(match (axis, signed_progress < 0.0) {
        (SwipeAxis::Horizontal, false) => DesktopShortcut::NextDesktop,
        (SwipeAxis::Horizontal, true) => DesktopShortcut::PreviousDesktop,
        (SwipeAxis::Vertical, true) => DesktopShortcut::MissionControl,
        (SwipeAxis::Vertical, false) => DesktopShortcut::AppExpose,
    })
}

/// Receiver of desktop shortcuts. The live binary posts key events;
/// replay records them.
pub trait ShortcutSink {
    fn post_shortcut(&self, shortcut: DesktopShortcut);
    /// Swipe phases seen by [`AmazonOutput`], for observation only.
    fn observe_swipe(&self, _axis: SwipeAxis, _signed_progress: f64, _phase: Phase) {}
}

/// [`Output`] decorator for the Amazon mode. Forwards cursor, button,
/// click, scroll, pinch and rotate to `inner`; only observes the
/// engine's swipes and never forwards them to `inner`, so the
/// synthetic DockSwipe backend is not used here. Shortcuts come from
/// [`Session`]'s own segment tracking.
pub struct AmazonOutput<O: Output, K: ShortcutSink> {
    inner: O,
    shortcuts: K,
    button_held: Cell<bool>,
    button_used_this_touch: Cell<bool>,
    quiet: Cell<bool>,
}

impl<O: Output, K: ShortcutSink> AmazonOutput<O, K> {
    pub fn new(inner: O, shortcuts: K) -> Self {
        Self {
            inner,
            shortcuts,
            button_held: Cell::new(false),
            button_used_this_touch: Cell::new(false),
            quiet: Cell::new(false),
        }
    }

    pub fn button_held(&self) -> bool {
        self.button_held.get()
    }

    fn set_quiet(&self, quiet: bool) {
        self.quiet.set(quiet);
    }

    fn end_touch(&self) {
        self.button_used_this_touch.set(false);
    }

    fn mark_physical_press(&self) {
        self.button_used_this_touch.set(true);
    }

    fn swipe_admitted(&self, axis: SwipeAxis) -> bool {
        self.inner.swipe_admissible_now(axis)
    }

    fn post_shortcut(&self, shortcut: DesktopShortcut) {
        if !self.quiet.get() {
            self.shortcuts.post_shortcut(shortcut);
        }
    }

    fn release_button_if_held(&self) {
        if self.button_held.replace(false) {
            self.inner.set_left_button_held(false);
        }
    }
}

impl<O: Output, K: ShortcutSink> Output for &AmazonOutput<O, K> {
    fn set_event_time(&self, ts: Timestamp) {
        self.inner.set_event_time(ts);
    }
    fn pinch_admissible_now(&self) -> bool {
        self.inner.pinch_admissible_now()
    }
    fn rotate_admissible_now(&self) -> bool {
        self.inner.rotate_admissible_now()
    }
    fn swipe_admissible_now(&self, axis: SwipeAxis) -> bool {
        self.inner.swipe_admissible_now(axis)
    }
    fn move_cursor_by(&self, dx_px: i32, dy_px: i32) {
        if !self.quiet.get() {
            self.inner.move_cursor_by(dx_px, dy_px);
        }
    }
    fn click(&self, button: MouseButton) {
        if self.quiet.get() || self.button_used_this_touch.get() {
            return;
        }
        self.inner.click(button);
    }
    fn set_left_button_held(&self, held: bool) {
        if held {
            if self.quiet.get() || self.button_held.get() {
                return;
            }
            self.button_used_this_touch.set(true);
        } else if !self.button_held.get() {
            return;
        }
        self.button_held.set(held);
        self.inner.set_left_button_held(held);
    }
    fn scroll(&self, dx_mm: f64, dy_mm: f64, phase: Phase) {
        self.inner.scroll(dx_mm, dy_mm, phase);
    }
    fn scroll_inertia(&self, vx_mm_per_sec: f64, vy_mm_per_sec: f64) {
        if !self.quiet.get() {
            self.inner.scroll_inertia(vx_mm_per_sec, vy_mm_per_sec);
        }
    }
    fn cancel_inertia(&self) -> bool {
        self.inner.cancel_inertia()
    }
    fn pinch(&self, delta: f64, phase: Phase) {
        self.inner.pinch(delta, phase);
    }
    fn rotate(&self, delta_degrees: f64, phase: Phase) {
        self.inner.rotate(delta_degrees, phase);
    }
    fn swipe(&self, axis: SwipeAxis, signed_progress: f64, _velocity_mm_per_sec: f64, phase: Phase) {
        self.shortcuts.observe_swipe(axis, signed_progress, phase);
    }
}

#[derive(Clone, Copy, Debug)]
struct TrackedPoint {
    id: u8,
    x: f64,
    y: f64,
}

/// One stretch of at least [`SWIPE_MINIMUM_FINGERS`] Tip contacts.
/// Travel is the sum, report after report, of the mean step of the
/// contacts whose identifier is present in both reports, so a finger
/// landing, lifting or changing identifier adds no false jump.
struct SwipeSegment {
    previous: Vec<TrackedPoint>,
    net_x: f64,
    net_y: f64,
    horizontal_admitted: bool,
    vertical_admitted: bool,
    dropped_at: Option<Timestamp>,
}

impl SwipeSegment {
    fn advance(&mut self, current: Vec<TrackedPoint>) {
        let mut sum_x = 0.0;
        let mut sum_y = 0.0;
        let mut matched = 0u32;
        for point in &current {
            let Some(earlier) = self.previous.iter().find(|candidate| candidate.id == point.id) else {
                continue;
            };
            let step_x = point.x - earlier.x;
            let step_y = point.y - earlier.y;
            if step_x.hypot(step_y) <= MAXIMUM_CONTACT_STEP_MM {
                sum_x += step_x;
                sum_y += step_y;
                matched += 1;
            }
        }
        if matched > 0 {
            self.net_x += sum_x / f64::from(matched);
            self.net_y += sum_y / f64::from(matched);
        }
        self.previous = current;
    }

    fn shortcut(&self) -> Option<DesktopShortcut> {
        let (axis, travel, admitted) = if self.net_x.abs() >= self.net_y.abs() {
            (SwipeAxis::Horizontal, self.net_x, self.horizontal_admitted)
        } else {
            (SwipeAxis::Vertical, self.net_y, self.vertical_admitted)
        };
        if !admitted {
            return None;
        }
        shortcut_for(axis, travel / SWIPE_PROGRESS_REFERENCE_MM)
    }
}

/// Drives one [`State`] from decoded reports. Shared by replay and the
/// live binary so both run the exact same path.
pub struct Session<'a, O: Output, K: ShortcutSink> {
    output: &'a AmazonOutput<O, K>,
    state: State<&'a AmazonOutput<O, K>>,
    last_scan: u16,
    last_now: Option<Timestamp>,
    touching: bool,
    segment: Option<SwipeSegment>,
    /// Set once a shortcut was posted during the current touch; cleared
    /// only when no Tip contact remains. One gesture up to its release
    /// posts at most one shortcut.
    shortcut_latched: bool,
    physical_button: bool,
    press_suppressed: bool,
}

impl<'a, O: Output, K: ShortcutSink> Session<'a, O, K> {
    pub fn new(output: &'a AmazonOutput<O, K>, cursor_accel: CursorAccel) -> Self {
        Self {
            output,
            state: State::new(output, cursor_accel),
            last_scan: 0,
            last_now: None,
            touching: false,
            segment: None,
            shortcut_latched: false,
            physical_button: false,
            press_suppressed: false,
        }
    }

    /// Replaces the cursor tuning. Only applied while nothing touches the
    /// pad, so no gesture is cut; returns whether it was applied.
    pub fn set_cursor_accel(&mut self, cursor_accel: CursorAccel) -> bool {
        if self.touching || self.segment.is_some() {
            return false;
        }
        self.state = State::new(self.output, cursor_accel);
        true
    }

    /// True while a physical press that began with several fingers is
    /// being withheld from the system.
    pub fn press_suppressed(&self) -> bool {
        self.press_suppressed
    }

    /// Button state forwarded to the engine for this report. A press
    /// whose first report has two or more Tip contacts stays withheld
    /// until the physical release.
    fn forwarded_button(&mut self, report: &RawReport) -> bool {
        let tip_count = report.contacts.iter().filter(|contact| contact.tip).count();
        if report.button && !self.physical_button && tip_count >= 2 {
            self.press_suppressed = true;
        }
        if !report.button {
            self.press_suppressed = false;
        }
        self.physical_button = report.button;
        if self.press_suppressed {
            self.output.mark_physical_press();
        }
        report.button && !self.press_suppressed
    }

    fn track_swipe(&mut self, frame: &Frame, now: Timestamp) {
        let points: Vec<TrackedPoint> = frame
            .contacts
            .iter()
            .filter(|contact| contact.tip)
            .map(|contact| TrackedPoint {
                id: contact.id,
                x: contact.x,
                y: contact.y,
            })
            .collect();
        let fingers = points.len();
        if let Some(segment) = self.segment.as_mut() {
            let expired = segment
                .dropped_at
                .is_some_and(|dropped_at| now.saturating_duration_since(dropped_at) >= SEGMENT_DROPOUT_GRACE);
            if !expired && fingers >= SWIPE_MINIMUM_FINGERS {
                segment.dropped_at = None;
                segment.advance(points);
                return;
            }
            if !expired && fingers > 0 {
                if segment.dropped_at.is_none() {
                    segment.dropped_at = Some(now);
                }
                segment.previous = points;
                return;
            }
            let finished = self.segment.take();
            if let Some(shortcut) = finished.and_then(|segment| segment.shortcut()) {
                if !self.shortcut_latched {
                    self.shortcut_latched = true;
                    self.output.post_shortcut(shortcut);
                }
            }
        }
        if fingers == 0 {
            self.shortcut_latched = false;
        }
        if fingers >= SWIPE_MINIMUM_FINGERS {
            self.segment = Some(SwipeSegment {
                previous: points,
                net_x: 0.0,
                net_y: 0.0,
                horizontal_admitted: self.output.swipe_admitted(SwipeAxis::Horizontal),
                vertical_admitted: self.output.swipe_admitted(SwipeAxis::Vertical),
                dropped_at: None,
            });
        }
    }

    /// True while the last report had a Tip contact or the button down.
    pub fn touching(&self) -> bool {
        self.touching
    }

    fn monotonic(&mut self, now: Timestamp) -> Timestamp {
        let now = match self.last_now {
            Some(last) if now < last => last,
            _ => now,
        };
        self.last_now = Some(now);
        now
    }

    pub fn feed(&mut self, report: &RawReport, now: Timestamp) {
        let now = self.monotonic(now);
        let idle = !report.button && !report.has_active_contact();
        let mut frame = report.frame();
        frame.button = self.forwarded_button(report);
        self.last_scan = report.scan_time;
        if idle {
            // A second empty frame lets the engine leave its post-swipe
            // latch, so the next swipe is recognized even when the pad
            // sends a single lift report.
            self.state.on_frame_at(frame.clone(), now);
            self.state.on_frame_at(frame.clone(), now);
        } else {
            self.state.on_frame_at(frame.clone(), now);
        }
        self.track_swipe(&frame, now);
        if idle {
            self.output.end_touch();
        }
        self.touching = !idle;
    }

    /// Close every in-flight gesture without click, shortcut or inertia
    /// and release a held button. Safe to call at any time. A pending
    /// swipe segment is dropped without shortcut; a withheld press
    /// stays withheld until its physical release.
    pub fn quiet_lift(&mut self, now: Timestamp) {
        let now = self.monotonic(now);
        self.segment = None;
        self.shortcut_latched = false;
        self.output.set_quiet(true);
        let frame = Frame {
            contacts: Vec::new(),
            scan_time_100us: self.last_scan,
            button: false,
        };
        self.state.on_frame_at(frame.clone(), now);
        self.state.on_frame_at(frame, now);
        self.output.release_button_if_held();
        self.output.end_touch();
        self.output.set_quiet(false);
        self.touching = false;
    }
}

/// Deterministic report clock for replay: time comes only from the
/// 16-bit scan time (100 µs ticks), extended across wraps.
pub struct ReplayClock {
    base: Timestamp,
    ticks: u64,
    last_raw: Option<u16>,
}

impl ReplayClock {
    pub fn new(base: Timestamp) -> Self {
        Self { base, ticks: 0, last_raw: None }
    }

    pub fn observe(&mut self, raw: u16) -> Timestamp {
        if let Some(previous) = self.last_raw {
            self.ticks += u64::from(raw.wrapping_sub(previous));
        }
        self.last_raw = Some(raw);
        self.current()
    }

    fn current(&self) -> Timestamp {
        self.base + Duration::from_micros(self.ticks * 100)
    }

    pub fn after_last(&self) -> Timestamp {
        self.current() + REPLAY_TAIL
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct IntentCounts {
    pub cursor_moves: u64,
    pub cursor_dx_px: i64,
    pub cursor_dy_px: i64,
    pub button_down: u64,
    pub button_up: u64,
    pub clicks_left: u64,
    pub clicks_right: u64,
    pub scroll_began: u64,
    pub scroll_changed: u64,
    pub scroll_ended: u64,
    pub scroll_dx_mm: f64,
    pub scroll_dy_mm: f64,
    pub scroll_inertia: u64,
    pub pinch_began: u64,
    pub pinch_changed: u64,
    pub pinch_ended: u64,
    pub pinch_total: f64,
    pub rotate_began: u64,
    pub rotate_changed: u64,
    pub rotate_ended: u64,
    pub rotate_total_degrees: f64,
    pub swipe_began: u64,
    pub swipe_ended: u64,
    pub swipe_cancelled: u64,
    pub next_desktop: u64,
    pub previous_desktop: u64,
    pub mission_control: u64,
    pub app_expose: u64,
}

impl IntentCounts {
    pub fn shortcuts(&self) -> u64 {
        self.next_desktop + self.previous_desktop + self.mission_control + self.app_expose
    }

    pub fn summary_fields(&self) -> String {
        format!(
            "cursor_moves={} cursor_dx_px={} cursor_dy_px={} button_down={} button_up={} \
             clicks_left={} clicks_right={} scroll_began={} scroll_changed={} scroll_ended={} \
             scroll_dx_mm={:.3} scroll_dy_mm={:.3} scroll_inertia={} pinch_began={} \
             pinch_changed={} pinch_ended={} pinch_total={:.4} rotate_began={} \
             rotate_changed={} rotate_ended={} rotate_total_deg={:.2} swipe_began={} \
             swipe_ended={} swipe_cancelled={} shortcuts={} ctrl_right={} ctrl_left={} \
             ctrl_up={} ctrl_down={}",
            self.cursor_moves,
            self.cursor_dx_px,
            self.cursor_dy_px,
            self.button_down,
            self.button_up,
            self.clicks_left,
            self.clicks_right,
            self.scroll_began,
            self.scroll_changed,
            self.scroll_ended,
            self.scroll_dx_mm,
            self.scroll_dy_mm,
            self.scroll_inertia,
            self.pinch_began,
            self.pinch_changed,
            self.pinch_ended,
            self.pinch_total,
            self.rotate_began,
            self.rotate_changed,
            self.rotate_ended,
            self.rotate_total_degrees,
            self.swipe_began,
            self.swipe_ended,
            self.swipe_cancelled,
            self.shortcuts(),
            self.next_desktop,
            self.previous_desktop,
            self.mission_control,
            self.app_expose,
        )
    }
}

fn phase_name(phase: Phase) -> &'static str {
    match phase {
        Phase::Began => "began",
        Phase::Changed => "changed",
        Phase::Ended => "ended",
        Phase::Cancelled => "cancelled",
    }
}

fn axis_name(axis: SwipeAxis) -> &'static str {
    match axis {
        SwipeAxis::Horizontal => "horizontal",
        SwipeAxis::Vertical => "vertical",
    }
}

/// Recording [`Output`] and [`ShortcutSink`] used by replay. Posts
/// nothing to the system.
#[derive(Default)]
pub struct Recorder {
    lines: RefCell<Vec<String>>,
    counts: RefCell<IntentCounts>,
}

impl Recorder {
    pub fn take_lines(&self) -> Vec<String> {
        std::mem::take(&mut *self.lines.borrow_mut())
    }

    pub fn counts(&self) -> IntentCounts {
        self.counts.borrow().clone()
    }

    fn push(&self, line: String) {
        self.lines.borrow_mut().push(line);
    }
}

impl Output for &Recorder {
    fn move_cursor_by(&self, dx_px: i32, dy_px: i32) {
        {
            let mut counts = self.counts.borrow_mut();
            counts.cursor_moves += 1;
            counts.cursor_dx_px += i64::from(dx_px);
            counts.cursor_dy_px += i64::from(dy_px);
        }
        self.push(format!("cursor {dx_px:+} {dy_px:+}"));
    }
    fn click(&self, button: MouseButton) {
        let name = match button {
            MouseButton::Left => {
                self.counts.borrow_mut().clicks_left += 1;
                "left"
            }
            MouseButton::Right => {
                self.counts.borrow_mut().clicks_right += 1;
                "right"
            }
        };
        self.push(format!("click {name}"));
    }
    fn set_left_button_held(&self, held: bool) {
        if held {
            self.counts.borrow_mut().button_down += 1;
            self.push("button down".to_string());
        } else {
            self.counts.borrow_mut().button_up += 1;
            self.push("button up".to_string());
        }
    }
    fn scroll(&self, dx_mm: f64, dy_mm: f64, phase: Phase) {
        {
            let mut counts = self.counts.borrow_mut();
            match phase {
                Phase::Began => counts.scroll_began += 1,
                Phase::Changed => {
                    counts.scroll_changed += 1;
                    counts.scroll_dx_mm += dx_mm;
                    counts.scroll_dy_mm += dy_mm;
                }
                Phase::Ended | Phase::Cancelled => counts.scroll_ended += 1,
            }
        }
        self.push(format!("scroll {} {dx_mm:+.3} {dy_mm:+.3}", phase_name(phase)));
    }
    fn scroll_inertia(&self, vx_mm_per_sec: f64, vy_mm_per_sec: f64) {
        self.counts.borrow_mut().scroll_inertia += 1;
        self.push(format!("scroll inertia {vx_mm_per_sec:+.1} {vy_mm_per_sec:+.1}"));
    }
    fn cancel_inertia(&self) -> bool {
        false
    }
    fn pinch(&self, delta: f64, phase: Phase) {
        {
            let mut counts = self.counts.borrow_mut();
            match phase {
                Phase::Began => counts.pinch_began += 1,
                Phase::Changed => {
                    counts.pinch_changed += 1;
                    counts.pinch_total += delta;
                }
                Phase::Ended | Phase::Cancelled => counts.pinch_ended += 1,
            }
        }
        self.push(format!("pinch {} {delta:+.4}", phase_name(phase)));
    }
    fn rotate(&self, delta_degrees: f64, phase: Phase) {
        {
            let mut counts = self.counts.borrow_mut();
            match phase {
                Phase::Began => counts.rotate_began += 1,
                Phase::Changed => {
                    counts.rotate_changed += 1;
                    counts.rotate_total_degrees += delta_degrees;
                }
                Phase::Ended | Phase::Cancelled => counts.rotate_ended += 1,
            }
        }
        self.push(format!("rotate {} {delta_degrees:+.2}", phase_name(phase)));
    }
    fn swipe(&self, axis: SwipeAxis, signed_progress: f64, _velocity_mm_per_sec: f64, phase: Phase) {
        self.push(format!(
            "unexpected inner swipe {} {} {signed_progress:+.3}",
            axis_name(axis),
            phase_name(phase)
        ));
    }
}

impl ShortcutSink for &Recorder {
    fn post_shortcut(&self, shortcut: DesktopShortcut) {
        {
            let mut counts = self.counts.borrow_mut();
            match shortcut {
                DesktopShortcut::NextDesktop => counts.next_desktop += 1,
                DesktopShortcut::PreviousDesktop => counts.previous_desktop += 1,
                DesktopShortcut::MissionControl => counts.mission_control += 1,
                DesktopShortcut::AppExpose => counts.app_expose += 1,
            }
        }
        self.push(format!("shortcut {} {}", shortcut.keys(), shortcut.meaning()));
    }
    fn observe_swipe(&self, axis: SwipeAxis, signed_progress: f64, phase: Phase) {
        {
            let mut counts = self.counts.borrow_mut();
            match phase {
                Phase::Began => counts.swipe_began += 1,
                Phase::Changed => {}
                Phase::Ended => counts.swipe_ended += 1,
                Phase::Cancelled => counts.swipe_cancelled += 1,
            }
        }
        self.push(format!(
            "swipe {} {} {signed_progress:+.3}",
            axis_name(axis),
            phase_name(phase)
        ));
    }
}

/// Stream probe exit codes, mirrored from the Swift `ProbeExit`.
pub const PROBE_EXIT_DONE: i32 = 0;
pub const PROBE_EXIT_INCONCLUSIVE: i32 = 2;
pub const PROBE_EXIT_ABSENT: i32 = 3;
pub const PROBE_EXIT_RESTORE_UNVERIFIED: i32 = 4;
pub const PROBE_EXIT_MOUSE_ONLY: i32 = 7;
pub const PROBE_EXIT_NO_CONTACT: i32 = 8;
pub const PROBE_EXIT_REARM_REFUSED: i32 = 9;
/// Service mode only: the pad was unplugged.
pub const PROBE_EXIT_DEVICE_GONE: i32 = 20;
/// Service reset: no single pad with the exact identity; nothing touched.
pub const PROBE_EXIT_RESET_REFUSED: i32 = 21;
/// Service reset: macOS refused the targeted reset; nothing stays seized.
pub const PROBE_EXIT_RESET_FAILED: i32 = 22;
/// Service reset: the reset pad did not come back in the wait window.
pub const PROBE_EXIT_RESET_NOT_REPUBLISHED: i32 = 23;

/// How the probe takes the pad.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProbeLaunch {
    Wait { wait_seconds: u32 },
    Present,
    /// Experimental hot rearm of the pad already driven by macOS. One
    /// bounded attempt; never continuous.
    Rearm,
    /// Permanent service, lab mode T7b: the probe subscribes to the next
    /// publication, ignores the initial registry, then resets the single
    /// present pad once and takes only its republication. Continuous.
    ServiceReset { wait_seconds: u32 },
    /// Wait for a connection; recover a missed publication once.
    ServiceWait,
}

impl ProbeLaunch {
    pub fn is_service(self) -> bool {
        matches!(self, ProbeLaunch::ServiceReset { .. } | ProbeLaunch::ServiceWait)
    }
}

/// Probe command line for `live`. `None` when the rearm mode is asked
/// without a bounded trial length, or a service mode with one.
pub fn probe_arguments(launch: ProbeLaunch, seconds: Option<u32>) -> Option<Vec<String>> {
    let mut arguments: Vec<String> = vec!["stream".into()];
    match (launch, seconds) {
        (ProbeLaunch::ServiceReset { .. } | ProbeLaunch::ServiceWait, Some(_)) => return None,
        (ProbeLaunch::ServiceReset { wait_seconds }, None) => {
            for word in ["wait", "--service", "--reset-present", "--wait-seconds"] {
                arguments.push(word.into());
            }
            arguments.push(wait_seconds.to_string());
            return Some(arguments);
        }
        (ProbeLaunch::ServiceWait, None) => {
            for word in ["wait", "--service", "--wait-forever", "--recover-present"] {
                arguments.push(word.into());
            }
            return Some(arguments);
        }
        _ => {}
    }
    match launch {
        ProbeLaunch::Present => arguments.push("present".into()),
        ProbeLaunch::Wait { wait_seconds } => {
            arguments.push("wait".into());
            arguments.push("--wait-seconds".into());
            arguments.push(wait_seconds.to_string());
        }
        ProbeLaunch::Rearm => arguments.push("rearm".into()),
        ProbeLaunch::ServiceReset { .. } | ProbeLaunch::ServiceWait => return None,
    }
    match (launch, seconds) {
        (ProbeLaunch::Rearm, None) => return None,
        (_, Some(seconds)) => {
            arguments.push("--seconds".into());
            arguments.push(seconds.to_string());
        }
        (_, None) => arguments.push("--continuous".into()),
    }
    Some(arguments)
}

/// Probe control markers (`#lift`, `#ready`, `#touch`). In rearm mode
/// the touch invitation is announced only after the hands-off phase and
/// the armed reads; armed reads and the touch signal never activate
/// gestures, only a real Tip contact does ([`ContactGate`]).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ProbeMarkers {
    rearm: bool,
    lifted: bool,
    armed: bool,
    touch_signalled: bool,
    order_broken: bool,
    /// Service modes: `#waiting` seen (subscribed to the next publication).
    waiting: bool,
    /// Service reset: `#reset` seen. It may arrive after `#ready`.
    reset_done: bool,
}

/// What the live consumer does with one probe line.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProbeLine<'a> {
    Blank,
    /// A `#` marker, with the message to print if any.
    Marker(Option<&'static str>),
    /// A report line that may be decoded and fed to the session.
    Report(&'a str),
    /// Rearm only: a report line before `#touch`. It must not be decoded
    /// or fed; the consumer stops.
    OutOfOrder,
}

impl ProbeMarkers {
    pub fn new(rearm: bool) -> Self {
        Self {
            rearm,
            ..Self::default()
        }
    }

    pub fn armed(&self) -> bool {
        self.armed
    }

    pub fn touch_signalled(&self) -> bool {
        self.touch_signalled
    }

    pub fn waiting(&self) -> bool {
        self.waiting
    }

    pub fn reset_done(&self) -> bool {
        self.reset_done
    }

    /// Message to print for one marker, if any.
    pub fn observe(&mut self, marker: &str) -> Option<&'static str> {
        match marker {
            "lift" if self.rearm && !self.lifted && !self.armed => {
                self.lifted = true;
                Some("hands off: lift every finger and keep the pad untouched until TOUCH NOW")
            }
            "ready" if !self.armed => {
                self.armed = true;
                Some(match (self.rearm, self.lifted) {
                    (false, _) => "reads armed: touch the pad to activate gestures",
                    (true, true) => "reads armed after the requested activation; keep hands off until TOUCH NOW",
                    (true, false) => "reads armed without a hands-off phase; do not touch",
                })
            }
            "touch" if self.rearm && self.lifted && self.armed && !self.touch_signalled && !self.order_broken => {
                self.touch_signalled = true;
                Some("TOUCH NOW: activation requested and both reads armed; gestures start on the first real contact")
            }
            "waiting" if !self.rearm && !self.waiting => {
                self.waiting = true;
                Some("probe subscribed to the next connection")
            }
            "reset" if !self.rearm && !self.reset_done => {
                self.reset_done = true;
                Some("targeted software reset done; waiting for the pad to come back")
            }
            _ => None,
        }
    }

    /// Whether a rearm stream sent a report before `#touch`.
    pub fn order_broken(&self) -> bool {
        self.order_broken
    }

    /// Classifies one probe line. In rearm mode no report line passes
    /// before `#touch`; the first one latches the broken order for good,
    /// so a later `#touch` never readmits reports. Other modes pass
    /// reports as before.
    pub fn route<'a>(&mut self, line: &'a str) -> ProbeLine<'a> {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            return ProbeLine::Blank;
        }
        if let Some(marker) = trimmed.strip_prefix('#') {
            return ProbeLine::Marker(self.observe(marker));
        }
        if self.rearm && (self.order_broken || !self.touch_signalled) {
            self.order_broken = true;
            return ProbeLine::OutOfOrder;
        }
        ProbeLine::Report(trimmed)
    }
}

/// Outcome of a rearm stream stopped for a broken marker order. The
/// session saw no report, so the result is never better than
/// INCONCLUSIVE; ABSENT, REARM_REFUSED and an unverified restoration keep
/// their code.
pub fn order_broken_outcome(outcome: LiveOutcome) -> LiveOutcome {
    match outcome.code {
        PROBE_EXIT_RESTORE_UNVERIFIED | PROBE_EXIT_ABSENT | PROBE_EXIT_REARM_REFUSED => outcome,
        _ => LiveOutcome {
            verdict: "INCONCLUSIVE",
            code: PROBE_EXIT_INCONCLUSIVE,
        },
    }
}

/// Live activation gate. The probe's `#ready` only means both reads
/// are armed; gestures count as active from the first valid id 4
/// report carrying a Tip contact.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ContactGate {
    active: bool,
}

impl ContactGate {
    /// True exactly once, on the first report with a Tip contact.
    pub fn observe(&mut self, report: &RawReport) -> bool {
        if self.active || !report.has_active_contact() {
            return false;
        }
        self.active = true;
        true
    }

    pub fn active(&self) -> bool {
        self.active
    }
}

/// Machine status of `amazon-gestures live --service`, one line on
/// stdout each (read by the Gestes Pavé menu bar app).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ServiceStatus {
    Waiting,
    Resetting,
    Armed,
    Active,
    Restoring,
}

impl ServiceStatus {
    pub fn line(self) -> &'static str {
        match self {
            ServiceStatus::Waiting => "etat attente",
            ServiceStatus::Resetting => "etat reinitialisation",
            ServiceStatus::Armed => "etat arme",
            ServiceStatus::Active => "etat actif",
            ServiceStatus::Restoring => "etat restitution",
        }
    }

    fn rank(self) -> u8 {
        match self {
            ServiceStatus::Waiting => 1,
            ServiceStatus::Resetting => 2,
            ServiceStatus::Armed => 3,
            ServiceStatus::Active => 4,
            ServiceStatus::Restoring => 5,
        }
    }
}

/// Status lines only move forward: a late `#reset` after `#ready`
/// never shows "reinitialisation" over "arme" or "actif".
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ServiceStatusTracker {
    last: Option<ServiceStatus>,
}

impl ServiceStatusTracker {
    /// The line to print for `next`, if it moves the status forward.
    pub fn advance(&mut self, next: ServiceStatus) -> Option<&'static str> {
        if self.last.is_some_and(|last| last.rank() >= next.rank()) {
            return None;
        }
        self.last = Some(next);
        Some(next.line())
    }

    pub fn current(&self) -> Option<ServiceStatus> {
        self.last
    }
}

/// Status for one probe marker in service mode.
pub fn service_status_for_marker(marker: &str) -> Option<ServiceStatus> {
    match marker {
        "waiting" => Some(ServiceStatus::Waiting),
        "reset" => Some(ServiceStatus::Resetting),
        "ready" => Some(ServiceStatus::Armed),
        _ => None,
    }
}

/// Cursor sensitivity bounds accepted from the menu bar app (px per mm).
pub const CURSOR_SENSITIVITY_RANGE: std::ops::RangeInclusive<f64> = 5.0..=80.0;

/// One command line written by the menu bar app on the engine's stdin.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum ServiceCommand {
    Cursor(f64),
}

/// Strict parser: `curseur <value>` with a finite value in
/// [`CURSOR_SENSITIVITY_RANGE`]; anything else is ignored.
pub fn parse_service_command(line: &str) -> Option<ServiceCommand> {
    let mut words = line.split_whitespace();
    let (Some("curseur"), Some(value), None) = (words.next(), words.next(), words.next()) else {
        return None;
    };
    let value: f64 = value.parse().ok()?;
    (value.is_finite() && CURSOR_SENSITIVITY_RANGE.contains(&value)).then_some(ServiceCommand::Cursor(value))
}

/// Final verdict of `amazon-gestures live`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LiveOutcome {
    pub verdict: &'static str,
    pub code: i32,
}

/// Combines the probe exit (`None` when killed by a signal), whether a
/// Tip contact ever activated gestures and whether the consumer itself
/// failed (read error or stall). An unverified restoration always wins
/// with code 4, and success needs a contact and a clean consumer.
pub fn live_outcome(probe_code: Option<i32>, gestures_active: bool, consumer_failed: bool) -> LiveOutcome {
    let (verdict, code) = match probe_code {
        None | Some(PROBE_EXIT_RESTORE_UNVERIFIED) => ("RESTORE_UNVERIFIED", PROBE_EXIT_RESTORE_UNVERIFIED),
        Some(PROBE_EXIT_MOUSE_ONLY) => ("MOUSE_ONLY", PROBE_EXIT_MOUSE_ONLY),
        Some(PROBE_EXIT_NO_CONTACT) => ("NO_CONTACT", PROBE_EXIT_NO_CONTACT),
        Some(PROBE_EXIT_ABSENT) => ("ABSENT", PROBE_EXIT_ABSENT),
        Some(PROBE_EXIT_REARM_REFUSED) => ("REARM_REFUSED", PROBE_EXIT_REARM_REFUSED),
        Some(PROBE_EXIT_DEVICE_GONE) => ("DEVICE_GONE", PROBE_EXIT_DEVICE_GONE),
        Some(PROBE_EXIT_RESET_REFUSED) => ("RESET_REFUSED", PROBE_EXIT_RESET_REFUSED),
        Some(PROBE_EXIT_RESET_FAILED) => ("RESET_FAILED", PROBE_EXIT_RESET_FAILED),
        Some(PROBE_EXIT_RESET_NOT_REPUBLISHED) => ("RESET_NOT_REPUBLISHED", PROBE_EXIT_RESET_NOT_REPUBLISHED),
        Some(PROBE_EXIT_DONE) if !gestures_active => ("NO_CONTACT", PROBE_EXIT_NO_CONTACT),
        Some(PROBE_EXIT_DONE) if consumer_failed => ("INCONCLUSIVE", PROBE_EXIT_INCONCLUSIVE),
        Some(PROBE_EXIT_DONE) => ("GESTURES_DONE", PROBE_EXIT_DONE),
        Some(other) => ("INCONCLUSIVE", other),
    };
    LiveOutcome { verdict, code }
}

#[derive(Clone, Debug, PartialEq)]
pub struct ReplayResult {
    pub accepted: u64,
    pub rejected: u64,
    pub counts: IntentCounts,
}

impl ReplayResult {
    /// 0 when at least one report was accepted and none rejected,
    /// 5 otherwise (same convention as the probe's `decode`).
    pub fn exit_code(&self) -> i32 {
        if self.accepted > 0 && self.rejected == 0 { 0 } else { 5 }
    }
}

/// Replay hex reports (one per line; blank lines and `#` lines are
/// ignored) through the Amazon session with a [`Recorder`]. Uses
/// default cursor tuning so results do not depend on the user config.
/// Ends with a quiet lift, exactly like the live mode at shutdown.
pub fn replay<R: BufRead, W: Write>(
    mut input: R,
    out: &mut W,
    summary_only: bool,
) -> std::io::Result<ReplayResult> {
    let recorder = Recorder::default();
    let output = AmazonOutput::new(&recorder, &recorder);
    let mut session = Session::new(&output, CursorAccel::default());
    let mut clock = ReplayClock::new(Timestamp::now());
    let mut accepted = 0u64;
    let mut rejected = 0u64;
    let mut line_number = 0u64;
    let mut raw_line = Vec::new();
    loop {
        raw_line.clear();
        if input.read_until(b'\n', &mut raw_line)? == 0 {
            break;
        }
        line_number += 1;
        let text = String::from_utf8_lossy(&raw_line);
        let trimmed = text.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        match parse_hex_line(trimmed).and_then(|bytes| decode_report(&bytes)) {
            Ok(report) => {
                accepted += 1;
                let now = clock.observe(report.scan_time);
                session.feed(&report, now);
                for line in recorder.take_lines() {
                    if !summary_only {
                        writeln!(out, "line {line_number}: {line}")?;
                    }
                }
            }
            Err(rejection) => {
                rejected += 1;
                if !summary_only {
                    writeln!(out, "line {line_number}: reject {rejection}")?;
                }
            }
        }
    }
    session.quiet_lift(clock.after_last());
    for line in recorder.take_lines() {
        if !summary_only {
            writeln!(out, "end: {line}")?;
        }
    }
    let counts = recorder.counts();
    writeln!(
        out,
        "summary accepted={accepted} rejected={rejected} {}",
        counts.summary_fields()
    )?;
    Ok(ReplayResult { accepted, rejected, counts })
}

#[cfg(test)]
mod tests {
    use super::*;

    const PUBLIC_VECTOR: &str =
        "04 03 44 04 71 01 07 01 04 92 02 0b b6 04 4f 03 0f bd 06 a2 03 00 00 00 00 00 fc 86 04 00";

    fn contact(id: u8, x: i32, y: i32) -> RawContact {
        RawContact {
            slot: 0,
            id,
            confidence: true,
            tip: true,
            x: x.clamp(0, i32::from(LOGICAL_MAX_X)) as u16,
            y: y.clamp(0, i32::from(LOGICAL_MAX_Y)) as u16,
        }
    }

    /// Builds a replay series: one line per report, scan time +8 ms.
    struct Series {
        text: String,
        scan: u16,
    }

    impl Series {
        fn new() -> Self {
            Self { text: String::new(), scan: 1000 }
        }

        fn report(&mut self, contacts: &[RawContact], button: bool) -> &mut Self {
            let bytes = encode_report(contacts, self.scan, button);
            self.text.push_str(&to_hex(&bytes));
            self.text.push('\n');
            self.scan = self.scan.wrapping_add(80);
            self
        }

        fn lift(&mut self) -> &mut Self {
            self.report(&[], false)
        }

        fn pause(&mut self, ticks: u16) -> &mut Self {
            self.scan = self.scan.wrapping_add(ticks);
            self
        }

        /// Three fingers moving by (step_x, step_y) per report.
        fn three_finger_swipe(&mut self, step_x: i32, step_y: i32, reports: i32) -> &mut Self {
            for index in 0..reports {
                let offset_x = step_x * index;
                let offset_y = step_y * index;
                self.report(
                    &[
                        contact(0, 1000 + offset_x, 700 + offset_y),
                        contact(1, 800 + offset_x, 720 + offset_y),
                        contact(2, 600 + offset_x, 700 + offset_y),
                    ],
                    false,
                );
            }
            self
        }

        /// Fingers `ids` around the centroid (`center_x`, `center_y`) in mm.
        fn fingers_at(&mut self, ids: &[u8], center_x: f64, center_y: f64, button: bool) -> &mut Self {
            let spread = [(-15.0, 0.0), (0.0, 1.5), (15.0, 0.0), (-7.0, 8.0), (7.0, 8.0)];
            let contacts: Vec<RawContact> = ids
                .iter()
                .zip(spread.iter())
                .map(|(id, (offset_x, offset_y))| {
                    contact(*id, units_x(center_x + offset_x), units_y(center_y + offset_y))
                })
                .collect();
            self.report(&contacts, button)
        }

        /// Linear centroid motion from `from` to `to` (mm) over `reports`.
        fn glide(&mut self, ids: &[u8], from: (f64, f64), to: (f64, f64), reports: u32) -> &mut Self {
            for index in 1..=reports {
                let fraction = f64::from(index) / f64::from(reports);
                let center_x = from.0 + (to.0 - from.0) * fraction;
                let center_y = from.1 + (to.1 - from.1) * fraction;
                self.fingers_at(ids, center_x, center_y, false);
            }
            self
        }

        fn hold(&mut self, ids: &[u8], at: (f64, f64), reports: u32) -> &mut Self {
            for _ in 0..reports {
                self.fingers_at(ids, at.0, at.1, false);
            }
            self
        }

        fn run(&self) -> (ReplayResult, String) {
            let mut out = Vec::new();
            let result = replay(self.text.as_bytes(), &mut out, false).expect("replay");
            (result, String::from_utf8(out).expect("utf8"))
        }
    }

    fn units_x(millimeters: f64) -> i32 {
        (millimeters * f64::from(LOGICAL_MAX_X) / PHYSICAL_WIDTH_MM).round() as i32
    }

    fn units_y(millimeters: f64) -> i32 {
        (millimeters * f64::from(LOGICAL_MAX_Y) / PHYSICAL_HEIGHT_MM).round() as i32
    }

    fn shortcut_lines(printed: &str) -> Vec<String> {
        printed
            .lines()
            .filter_map(|line| line.split_once(": shortcut ").map(|(_, keys)| keys.to_string()))
            .collect()
    }

    const THREE: [u8; 3] = [0, 1, 2];
    const TWO: [u8; 2] = [0, 1];

    #[test]
    fn contact_gate_activates_once_on_first_tip_report() {
        let mut gate = ContactGate::default();
        let lift = decode_report(&encode_report(&[], 10, false)).expect("lift");
        let mut hovering = contact(0, 500, 500);
        hovering.tip = false;
        let without_tip = decode_report(&encode_report(&[hovering], 20, false)).expect("hover");
        let touch = decode_report(&encode_report(&[contact(0, 500, 500)], 30, false)).expect("touch");
        assert!(!gate.observe(&lift));
        assert!(!gate.observe(&without_tip));
        assert!(!gate.active());
        assert!(gate.observe(&touch));
        assert!(gate.active());
        assert!(!gate.observe(&touch));
        assert!(!gate.observe(&lift));
        assert!(gate.active());
    }

    #[test]
    fn live_outcome_requires_contact_and_puts_restoration_first() {
        let outcome = |code, active, failed| {
            let result = live_outcome(code, active, failed);
            (result.verdict, result.code)
        };
        assert_eq!(outcome(Some(0), true, false), ("GESTURES_DONE", 0));
        assert_eq!(outcome(Some(0), false, false), ("NO_CONTACT", 8));
        assert_eq!(outcome(Some(0), true, true), ("INCONCLUSIVE", 2));
        assert_eq!(outcome(Some(7), false, false), ("MOUSE_ONLY", 7));
        assert_eq!(outcome(Some(8), false, true), ("NO_CONTACT", 8));
        assert_eq!(outcome(Some(3), false, false), ("ABSENT", 3));
        assert_eq!(outcome(Some(2), true, false), ("INCONCLUSIVE", 2));
        for active in [false, true] {
            for failed in [false, true] {
                assert_eq!(outcome(Some(4), active, failed), ("RESTORE_UNVERIFIED", 4));
                assert_eq!(outcome(None, active, failed), ("RESTORE_UNVERIFIED", 4));
            }
        }
        assert_eq!(outcome(Some(9), false, false), ("REARM_REFUSED", 9));
    }

    fn owned(words: &[&str]) -> Option<Vec<String>> {
        Some(words.iter().map(|word| word.to_string()).collect())
    }

    #[test]
    fn probe_arguments_keep_existing_modes_and_bound_rearm() {
        assert_eq!(
            probe_arguments(ProbeLaunch::Wait { wait_seconds: 60 }, Some(120)),
            owned(&["stream", "wait", "--wait-seconds", "60", "--seconds", "120"])
        );
        assert_eq!(
            probe_arguments(ProbeLaunch::Wait { wait_seconds: 30 }, None),
            owned(&["stream", "wait", "--wait-seconds", "30", "--continuous"])
        );
        assert_eq!(
            probe_arguments(ProbeLaunch::Present, Some(120)),
            owned(&["stream", "present", "--seconds", "120"])
        );
        assert_eq!(
            probe_arguments(ProbeLaunch::Rearm, Some(60)),
            owned(&["stream", "rearm", "--seconds", "60"])
        );
        assert_eq!(probe_arguments(ProbeLaunch::Rearm, None), None);
    }

    #[test]
    fn service_probe_arguments_are_continuous_only() {
        assert_eq!(
            probe_arguments(ProbeLaunch::ServiceReset { wait_seconds: 18 }, None),
            owned(&["stream", "wait", "--service", "--reset-present", "--wait-seconds", "18"])
        );
        assert_eq!(
            probe_arguments(ProbeLaunch::ServiceWait, None),
            owned(&["stream", "wait", "--service", "--wait-forever", "--recover-present"])
        );
        assert_eq!(probe_arguments(ProbeLaunch::ServiceReset { wait_seconds: 18 }, Some(60)), None);
        assert_eq!(probe_arguments(ProbeLaunch::ServiceWait, Some(60)), None);
        assert!(ProbeLaunch::ServiceWait.is_service());
        assert!(ProbeLaunch::ServiceReset { wait_seconds: 18 }.is_service());
        assert!(!ProbeLaunch::Present.is_service());
        assert!(!ProbeLaunch::Rearm.is_service());
        assert!(!ProbeLaunch::Wait { wait_seconds: 60 }.is_service());
    }

    #[test]
    fn service_markers_are_announced_once_and_ignored_in_rearm() {
        let mut markers = ProbeMarkers::new(false);
        assert!(markers.observe("waiting").is_some());
        assert_eq!(markers.observe("waiting"), None);
        assert!(markers.observe("ready").is_some());
        assert!(markers.observe("reset").is_some());
        assert_eq!(markers.observe("reset"), None);
        assert!(markers.waiting() && markers.reset_done() && markers.armed());
        let mut rearm = ProbeMarkers::new(true);
        assert_eq!(rearm.observe("waiting"), None);
        assert_eq!(rearm.observe("reset"), None);
    }

    #[test]
    fn service_status_never_moves_backwards() {
        let mut tracker = ServiceStatusTracker::default();
        assert_eq!(tracker.advance(ServiceStatus::Waiting), Some("etat attente"));
        assert_eq!(tracker.advance(ServiceStatus::Waiting), None);
        assert_eq!(tracker.advance(ServiceStatus::Armed), Some("etat arme"));
        assert_eq!(tracker.advance(ServiceStatus::Resetting), None, "late #reset after #ready");
        assert_eq!(tracker.advance(ServiceStatus::Active), Some("etat actif"));
        assert_eq!(tracker.advance(ServiceStatus::Armed), None);
        assert_eq!(tracker.advance(ServiceStatus::Restoring), Some("etat restitution"));
        assert_eq!(tracker.current(), Some(ServiceStatus::Restoring));
        assert_eq!(service_status_for_marker("waiting"), Some(ServiceStatus::Waiting));
        assert_eq!(service_status_for_marker("reset"), Some(ServiceStatus::Resetting));
        assert_eq!(service_status_for_marker("ready"), Some(ServiceStatus::Armed));
        assert_eq!(service_status_for_marker("hb"), None);
    }

    #[test]
    fn service_commands_are_strict() {
        assert_eq!(parse_service_command("curseur 32"), Some(ServiceCommand::Cursor(32.0)));
        assert_eq!(parse_service_command("  curseur 25.5 "), Some(ServiceCommand::Cursor(25.5)));
        for refused in ["", "curseur", "curseur abc", "curseur 4.9", "curseur 80.1", "curseur NaN", "curseur inf", "curseur 20 30", "defilement 20", "CURSEUR 20"] {
            assert_eq!(parse_service_command(refused), None, "{refused:?}");
        }
    }

    #[test]
    fn service_exit_codes_keep_their_names_and_restoration_wins() {
        let outcome = |code| {
            let result = live_outcome(Some(code), true, false);
            (result.verdict, result.code)
        };
        assert_eq!(outcome(20), ("DEVICE_GONE", 20));
        assert_eq!(outcome(21), ("RESET_REFUSED", 21));
        assert_eq!(outcome(22), ("RESET_FAILED", 22));
        assert_eq!(outcome(23), ("RESET_NOT_REPUBLISHED", 23));
        assert_eq!(outcome(4), ("RESTORE_UNVERIFIED", 4));
    }

    #[test]
    fn markers_keep_the_default_ready_message() {
        let mut markers = ProbeMarkers::new(false);
        assert_eq!(markers.observe("hb"), None);
        assert_eq!(markers.observe("lift"), None);
        assert_eq!(markers.observe("touch"), None);
        assert!(!markers.armed());
        assert_eq!(
            markers.observe("ready"),
            Some("reads armed: touch the pad to activate gestures")
        );
        assert!(markers.armed());
        assert_eq!(markers.observe("ready"), None);
        assert_eq!(markers.observe("touch"), None);
        assert!(!markers.touch_signalled());
    }

    #[test]
    fn rearm_markers_announce_touch_only_after_lift_and_armed_reads() {
        let mut markers = ProbeMarkers::new(true);
        assert_eq!(markers.observe("touch"), None);
        assert!(markers.observe("lift").is_some_and(|text| text.starts_with("hands off")));
        assert_eq!(markers.observe("lift"), None);
        assert_eq!(markers.observe("touch"), None);
        let armed = markers.observe("ready").unwrap();
        assert!(!armed.contains("TOUCH NOW:") && armed.contains("keep hands off"));
        assert!(!markers.touch_signalled());
        assert!(markers.observe("touch").is_some_and(|text| text.starts_with("TOUCH NOW")));
        assert!(markers.touch_signalled());
        assert_eq!(markers.observe("touch"), None);
        assert_eq!(markers.observe("lift"), None);
    }

    #[test]
    fn rearm_markers_never_invite_touch_without_lift() {
        let mut markers = ProbeMarkers::new(true);
        assert_eq!(
            markers.observe("ready"),
            Some("reads armed without a hands-off phase; do not touch")
        );
        assert_eq!(markers.observe("lift"), None);
        assert_eq!(markers.observe("touch"), None);
        assert!(!markers.touch_signalled());
    }

    #[test]
    fn touch_signal_is_not_a_contact() {
        let mut markers = ProbeMarkers::new(true);
        for marker in ["lift", "ready", "touch"] {
            markers.observe(marker);
        }
        assert!(markers.touch_signalled());
        let gate = ContactGate::default();
        assert!(!gate.active());
    }

    struct Consumed {
        markers: ProbeMarkers,
        fed: u64,
        stopped: bool,
        active: bool,
        counts: IntentCounts,
    }

    /// Probe lines through the live consumer order: route first, then
    /// decode, feed and gate exactly like `amazon-gestures live`. No
    /// hardware, no event posting.
    fn consume(rearm: bool, lines: &[String]) -> Consumed {
        let recorder = Recorder::default();
        let output = AmazonOutput::new(&recorder, &recorder);
        let mut session = Session::new(&output, CursorAccel::default());
        let mut clock = ReplayClock::new(Timestamp::now());
        let mut markers = ProbeMarkers::new(rearm);
        let mut gate = ContactGate::default();
        let mut fed = 0u64;
        let mut stopped = false;
        for line in lines {
            match markers.route(line) {
                ProbeLine::Blank | ProbeLine::Marker(_) => {}
                ProbeLine::OutOfOrder => {
                    stopped = true;
                    break;
                }
                ProbeLine::Report(text) => {
                    let report = parse_hex_line(text).and_then(|bytes| decode_report(&bytes)).expect("report");
                    let now = clock.observe(report.scan_time);
                    session.feed(&report, now);
                    gate.observe(&report);
                    fed += 1;
                }
            }
        }
        session.quiet_lift(clock.after_last());
        drop(session);
        Consumed {
            markers,
            fed,
            stopped,
            active: gate.active(),
            counts: recorder.counts(),
        }
    }

    fn swipe_lines() -> Vec<String> {
        let mut series = Series::new();
        series.three_finger_swipe(-40, 0, 12).lift();
        series.text.lines().map(str::to_string).collect()
    }

    fn with_markers(before: &[&str], frames: &[String], after: &[&str]) -> Vec<String> {
        let mut lines: Vec<String> = before.iter().map(|line| line.to_string()).collect();
        lines.extend(frames.iter().cloned());
        lines.extend(after.iter().map(|line| line.to_string()));
        lines
    }

    #[test]
    fn rearm_frames_after_touch_reach_the_session() {
        let lines = with_markers(&["#hb", "#lift", "#hb", "#ready", "#touch", "#hb"], &swipe_lines(), &["#hb"]);
        let consumed = consume(true, &lines);
        assert!(!consumed.stopped && !consumed.markers.order_broken());
        assert_eq!(consumed.fed, 13);
        assert!(consumed.active);
        assert_eq!(consumed.counts.shortcuts(), 1);
    }

    #[test]
    fn rearm_early_frames_never_activate_nor_replay() {
        for before in [
            &[][..],
            &["#lift"][..],
            &["#lift", "#ready"][..],
            &["#ready", "#touch"][..],
            &["#touch", "#lift", "#ready"][..],
        ] {
            let mut lines = with_markers(before, &swipe_lines(), &["#lift", "#ready", "#touch"]);
            lines.extend(swipe_lines());
            let consumed = consume(true, &lines);
            assert!(consumed.stopped, "{before:?}");
            assert!(consumed.markers.order_broken(), "{before:?}");
            assert!(!consumed.markers.touch_signalled(), "{before:?}");
            assert_eq!(consumed.fed, 0, "{before:?}");
            assert!(!consumed.active, "{before:?}");
            assert_eq!(consumed.counts, IntentCounts::default(), "{before:?}");
        }
    }

    #[test]
    fn rearm_broken_order_is_latched() {
        let mut markers = ProbeMarkers::new(true);
        let frame = swipe_lines().remove(0);
        assert!(matches!(markers.route("#lift"), ProbeLine::Marker(Some(_))));
        assert_eq!(markers.route(&frame), ProbeLine::OutOfOrder);
        assert!(matches!(markers.route("#ready"), ProbeLine::Marker(_)));
        assert_eq!(markers.route("#touch"), ProbeLine::Marker(None));
        assert!(!markers.touch_signalled());
        assert_eq!(markers.route(&frame), ProbeLine::OutOfOrder);
        assert_eq!(markers.route("#hb"), ProbeLine::Marker(None));
        assert_eq!(markers.route("   "), ProbeLine::Blank);
    }

    #[test]
    fn other_modes_still_feed_frames_before_ready() {
        let consumed = consume(false, &with_markers(&["#hb"], &swipe_lines(), &["#ready", "#hb"]));
        assert!(!consumed.stopped && !consumed.markers.order_broken());
        assert_eq!(consumed.fed, 13);
        assert!(consumed.active);
        assert_eq!(consumed.counts.shortcuts(), 1);
    }

    #[test]
    fn broken_order_is_never_better_than_inconclusive() {
        let broken = |code, active, failed| {
            let outcome = order_broken_outcome(live_outcome(code, active, failed));
            (outcome.verdict, outcome.code)
        };
        assert_eq!(broken(Some(0), true, true), ("INCONCLUSIVE", 2));
        assert_eq!(broken(Some(0), false, true), ("INCONCLUSIVE", 2));
        assert_eq!(broken(Some(7), false, true), ("INCONCLUSIVE", 2));
        assert_eq!(broken(Some(8), false, true), ("INCONCLUSIVE", 2));
        assert_eq!(broken(Some(2), false, true), ("INCONCLUSIVE", 2));
        assert_eq!(broken(Some(4), false, true), ("RESTORE_UNVERIFIED", 4));
        assert_eq!(broken(None, false, true), ("RESTORE_UNVERIFIED", 4));
        assert_eq!(broken(Some(9), false, true), ("REARM_REFUSED", 9));
        assert_eq!(broken(Some(3), false, true), ("ABSENT", 3));
    }

    /// Swipe pattern from the real 248a:8278 recording: the pad returns
    /// to two fingers between segments instead of lifting. Up to the
    /// full release this is one gesture: only the first qualifying
    /// segment posts, the later ones post nothing.
    #[test]
    fn one_touch_with_three_two_three_segments_posts_at_most_once() {
        let mut series = Series::new();
        let start = (90.0, 50.0);
        let drift = (90.0, 54.0);
        let first = (50.0, 56.0);
        let second = (125.0, 61.0);
        let third = (83.0, 58.0);
        let fourth = (82.0, 66.0);
        series.fingers_at(&THREE, start.0, start.1, false);
        series.glide(&THREE, start, drift, 10);
        series.glide(&THREE, drift, first, 52);
        series.hold(&TWO, first, 11);
        series.glide(&[0, 1, 3], first, second, 22);
        series.hold(&TWO, second, 5);
        series.glide(&[0, 1, 4], second, third, 54);
        series.hold(&TWO, third, 6);
        series.glide(&[0, 1, 2], third, fourth, 20);
        series.lift();
        let (result, printed) = series.run();
        assert_eq!(
            shortcut_lines(&printed),
            vec!["ctrl+left previous-desktop".to_string()],
            "{printed}"
        );
        assert_eq!(result.counts.shortcuts(), 1, "{printed}");
        assert_eq!(result.counts.clicks_left + result.counts.clicks_right, 0, "{printed}");
        assert_eq!(result.counts.button_down, 0, "{printed}");
        assert!(!printed.contains("unexpected inner swipe"), "{printed}");
    }

    /// T5 on the Mac: 3 → 2 → 1 → 2 → 3 → 2 → 3 fingers, back and forth,
    /// without a full release, produced two shortcuts. It must give at
    /// most one.
    #[test]
    fn t5_back_and_forth_without_release_posts_at_most_once() {
        let mut series = Series::new();
        series.fingers_at(&THREE, 100.0, 50.0, false);
        series.glide(&THREE, (100.0, 50.0), (60.0, 50.0), 20);
        series.hold(&TWO, (60.0, 50.0), 6);
        series.hold(&[0], (60.0, 50.0), 6);
        series.hold(&TWO, (60.0, 50.0), 6);
        series.glide(&THREE, (60.0, 50.0), (100.0, 50.0), 20);
        series.hold(&TWO, (100.0, 50.0), 6);
        series.glide(&THREE, (100.0, 50.0), (60.0, 50.0), 20);
        series.lift();
        let (result, printed) = series.run();
        assert_eq!(result.counts.shortcuts(), 1, "{printed}");
        assert_eq!(
            shortcut_lines(&printed),
            vec!["ctrl+left previous-desktop".to_string()],
            "{printed}"
        );
    }

    /// Two real gestures separated by a full release each post their
    /// own shortcut, even in opposite directions.
    #[test]
    fn two_distinct_gestures_after_release_post_two() {
        let mut series = Series::new();
        series.fingers_at(&THREE, 100.0, 50.0, false);
        series.glide(&THREE, (100.0, 50.0), (60.0, 50.0), 20);
        series.lift();
        series.pause(800);
        series.fingers_at(&THREE, 60.0, 50.0, false);
        series.glide(&THREE, (60.0, 50.0), (100.0, 50.0), 20);
        series.lift();
        let (result, printed) = series.run();
        assert_eq!(
            shortcut_lines(&printed),
            vec!["ctrl+left previous-desktop".to_string(), "ctrl+right next-desktop".to_string()],
            "{printed}"
        );
        assert_eq!(result.counts.shortcuts(), 2, "{printed}");
    }

    /// A first segment too short to qualify does not use up the
    /// gesture's single shortcut.
    #[test]
    fn short_first_segment_leaves_the_single_shortcut_available() {
        let mut series = Series::new();
        series.fingers_at(&THREE, 100.0, 50.0, false);
        series.glide(&THREE, (100.0, 50.0), (95.0, 50.0), 6);
        series.hold(&TWO, (95.0, 50.0), 6);
        series.glide(&THREE, (95.0, 50.0), (55.0, 50.0), 20);
        series.lift();
        let (result, printed) = series.run();
        assert_eq!(result.counts.shortcuts(), 1, "{printed}");
        assert_eq!(result.counts.previous_desktop, 1, "{printed}");
    }

    #[test]
    fn short_dropout_inside_one_swipe_posts_once() {
        let mut series = Series::new();
        series.fingers_at(&THREE, 100.0, 50.0, false);
        series.glide(&THREE, (100.0, 50.0), (85.0, 50.0), 8);
        series.hold(&TWO, (85.0, 50.0), 1);
        series.glide(&THREE, (85.0, 50.0), (70.0, 50.0), 8);
        series.lift();
        let (result, printed) = series.run();
        assert_eq!(result.counts.previous_desktop, 1, "{printed}");
        assert_eq!(result.counts.shortcuts(), 1, "{printed}");
    }

    #[test]
    fn vertical_segments_after_two_finger_gap_post_only_the_first() {
        let mut series = Series::new();
        series.fingers_at(&THREE, 80.0, 70.0, false);
        series.glide(&THREE, (80.0, 70.0), (82.0, 40.0), 20);
        series.hold(&TWO, (82.0, 40.0), 8);
        series.glide(&THREE, (82.0, 40.0), (81.0, 75.0), 20);
        series.lift();
        let (_, printed) = series.run();
        assert_eq!(shortcut_lines(&printed), vec!["ctrl+up mission-control".to_string()], "{printed}");
    }

    #[test]
    fn vertical_up_then_down_after_release_post_both() {
        let mut series = Series::new();
        series.fingers_at(&THREE, 80.0, 70.0, false);
        series.glide(&THREE, (80.0, 70.0), (82.0, 40.0), 20);
        series.lift();
        series.pause(800);
        series.fingers_at(&THREE, 82.0, 40.0, false);
        series.glide(&THREE, (82.0, 40.0), (81.0, 75.0), 20);
        series.lift();
        let (_, printed) = series.run();
        assert_eq!(
            shortcut_lines(&printed),
            vec!["ctrl+up mission-control".to_string(), "ctrl+down app-expose".to_string()],
            "{printed}"
        );
    }

    #[test]
    fn identifier_reassignment_does_not_jump() {
        let mut series = Series::new();
        series.hold(&THREE, (90.0, 50.0), 5);
        series.report(
            &[contact(0, units_x(15.0), units_y(50.0)), contact(1, units_x(90.0), units_y(51.5)), contact(2, units_x(105.0), units_y(50.0))],
            false,
        );
        series.hold(&[5, 6, 7], (40.0, 50.0), 5);
        series.hold(&[5, 6, 7, 1], (40.0, 50.0), 5);
        series.lift();
        let (result, printed) = series.run();
        assert_eq!(result.counts.shortcuts(), 0, "{printed}");
    }

    #[test]
    fn end_of_stream_or_quiet_lift_after_three_two_drops_segment() {
        let mut series = Series::new();
        series.fingers_at(&THREE, 100.0, 50.0, false);
        series.glide(&THREE, (100.0, 50.0), (60.0, 50.0), 12);
        series.hold(&TWO, (60.0, 50.0), 1);
        let (result, printed) = series.run();
        assert_eq!(result.counts.shortcuts(), 0, "{printed}");
    }

    #[test]
    fn denied_axis_posts_nothing_but_other_axis_still_works() {
        let recorder = Recorder::default();
        let policy = HorizontalDenied(&recorder);
        let output = AmazonOutput::new(policy, &recorder);
        let mut session = Session::new(&output, CursorAccel::default());
        let mut series = Series::new();
        series.fingers_at(&THREE, 100.0, 50.0, false);
        series.glide(&THREE, (100.0, 50.0), (60.0, 50.0), 12);
        series.lift();
        series.fingers_at(&THREE, 100.0, 80.0, false);
        series.glide(&THREE, (100.0, 80.0), (100.0, 40.0), 12);
        series.lift();
        let mut clock = ReplayClock::new(Timestamp::from_nanos(1_000_000_000));
        for line in series.text.lines() {
            let report = decode_report(&parse_hex_line(line).unwrap()).unwrap();
            let now = clock.observe(report.scan_time);
            session.feed(&report, now);
        }
        session.quiet_lift(clock.after_last());
        let counts = recorder.counts();
        assert_eq!(counts.next_desktop + counts.previous_desktop, 0);
        assert_eq!(counts.mission_control, 1);
        assert_eq!(counts.shortcuts(), 1);
    }

    struct HorizontalDenied<'a>(&'a Recorder);

    impl Output for HorizontalDenied<'_> {
        fn swipe_admissible_now(&self, axis: SwipeAxis) -> bool {
            axis == SwipeAxis::Vertical
        }
        fn move_cursor_by(&self, dx_px: i32, dy_px: i32) {
            self.0.move_cursor_by(dx_px, dy_px);
        }
        fn click(&self, button: MouseButton) {
            self.0.click(button);
        }
        fn set_left_button_held(&self, held: bool) {
            self.0.set_left_button_held(held);
        }
        fn scroll(&self, dx_mm: f64, dy_mm: f64, phase: Phase) {
            self.0.scroll(dx_mm, dy_mm, phase);
        }
        fn scroll_inertia(&self, vx_mm_per_sec: f64, vy_mm_per_sec: f64) {
            self.0.scroll_inertia(vx_mm_per_sec, vy_mm_per_sec);
        }
        fn cancel_inertia(&self) -> bool {
            false
        }
        fn pinch(&self, delta: f64, phase: Phase) {
            self.0.pinch(delta, phase);
        }
        fn rotate(&self, delta_degrees: f64, phase: Phase) {
            self.0.rotate(delta_degrees, phase);
        }
        fn swipe(&self, axis: SwipeAxis, signed_progress: f64, velocity_mm_per_sec: f64, phase: Phase) {
            self.0.swipe(axis, signed_progress, velocity_mm_per_sec, phase);
        }
    }

    #[test]
    fn press_started_with_several_fingers_is_withheld_until_release() {
        let mut series = Series::new();
        series
            .fingers_at(&TWO, 90.0, 50.0, false)
            .fingers_at(&TWO, 90.0, 50.0, true)
            .fingers_at(&TWO, 90.5, 50.0, true)
            .fingers_at(&[0], 91.0, 50.0, true)
            .fingers_at(&[0], 95.0, 50.0, true)
            .fingers_at(&[0], 100.0, 50.0, true)
            .fingers_at(&[0], 100.0, 50.0, false)
            .lift();
        series.fingers_at(&THREE, 90.0, 50.0, false);
        series.fingers_at(&THREE, 90.2, 50.1, true);
        series.fingers_at(&THREE, 90.4, 50.0, true);
        series.report(&[], true);
        series.report(&[], false);
        let (result, printed) = series.run();
        assert_eq!(result.counts.button_down, 0, "{printed}");
        assert_eq!(result.counts.button_up, 0, "{printed}");
        assert_eq!(result.counts.clicks_left + result.counts.clicks_right, 0, "{printed}");
        assert_eq!(result.counts.shortcuts(), 0, "{printed}");
    }

    #[test]
    fn press_started_with_one_finger_still_clicks_and_drags_with_more_fingers() {
        let mut series = Series::new();
        series
            .fingers_at(&[0], 90.0, 50.0, false)
            .fingers_at(&[0], 90.0, 50.0, true)
            .fingers_at(&TWO, 92.0, 50.0, true)
            .fingers_at(&TWO, 96.0, 50.0, true)
            .fingers_at(&[0], 100.0, 50.0, true)
            .fingers_at(&[0], 100.0, 50.0, false)
            .lift();
        let (result, printed) = series.run();
        assert_eq!(result.counts.button_down, 1, "{printed}");
        assert_eq!(result.counts.button_up, 1, "{printed}");
        assert_eq!(result.counts.clicks_left + result.counts.clicks_right, 0, "{printed}");
    }

    #[test]
    fn press_started_with_one_finger_is_released_at_end_of_stream() {
        let mut series = Series::new();
        series
            .fingers_at(&[0], 90.0, 50.0, true)
            .fingers_at(&TWO, 90.0, 50.0, true)
            .fingers_at(&TWO, 90.0, 50.0, true);
        let (result, printed) = series.run();
        assert_eq!(result.counts.button_down, 1, "{printed}");
        assert_eq!(result.counts.button_up, 1, "{printed}");
        assert!(printed.contains("end: button up"), "{printed}");
    }

    #[test]
    fn swipe_with_withheld_press_posts_its_shortcut_once() {
        let mut series = Series::new();
        series.fingers_at(&THREE, 100.0, 50.0, false);
        series.fingers_at(&THREE, 100.0, 50.0, true);
        series.glide(&THREE, (100.0, 50.0), (60.0, 50.0), 12);
        series.lift();
        let (result, printed) = series.run();
        assert_eq!(result.counts.previous_desktop, 1, "{printed}");
        assert_eq!(result.counts.shortcuts(), 1, "{printed}");
        assert_eq!(result.counts.button_down, 0, "{printed}");
    }

    #[test]
    fn public_vector_decodes_like_the_probe() {
        let bytes = parse_hex_line(PUBLIC_VECTOR).unwrap();
        let report = decode_report(&bytes).unwrap();
        let positions: Vec<(u8, u16, u16)> =
            report.contacts.iter().map(|item| (item.id, item.x, item.y)).collect();
        assert_eq!(positions, vec![(0, 1092, 369), (1, 1025, 658), (2, 1206, 847), (3, 1725, 930)]);
        assert!(report.contacts.iter().all(|item| item.tip && item.confidence));
        assert_eq!(report.scan_time, 34556);
        assert!(!report.button);
        let frame = report.frame();
        assert!((frame.contacts[0].x - 1092.0 * 155.8 / 1973.0).abs() < 1e-9);
        assert!((frame.contacts[0].y - 369.0 * 115.2 / 1458.0).abs() < 1e-9);
        assert_eq!(encode_report(&report.contacts, report.scan_time, false).to_vec(), bytes);
    }

    #[test]
    fn boundary_coordinates_map_to_physical_size() {
        let bytes = encode_report(&[contact(0, 1973, 1458)], 0, false);
        let frame = decode_report(&bytes).unwrap().frame();
        assert!((frame.contacts[0].x - 155.8).abs() < 1e-9);
        assert!((frame.contacts[0].y - 115.2).abs() < 1e-9);
    }

    #[test]
    fn malformed_reports_are_rejected() {
        let valid = parse_hex_line(PUBLIC_VECTOR).unwrap();
        let mutated = |changes: &[(usize, u8)]| {
            let mut copy = valid.clone();
            for (offset, value) in changes {
                copy[*offset] = *value;
            }
            copy
        };
        assert_eq!(decode_report(&mutated(&[(0, 0x05)])), Err(Rejection::ReportId(0x05)));
        assert_eq!(decode_report(&mutated(&[(28, 6)])), Err(Rejection::ContactCount(6)));
        assert_eq!(
            decode_report(&mutated(&[(2, 0xb6), (3, 0x07)])),
            Err(Rejection::Coordinate { slot: 0, x: 1974, y: 369 })
        );
        assert_eq!(decode_report(&mutated(&[(6, 0x03)])), Err(Rejection::DuplicateId(0)));
        assert_eq!(decode_report(&mutated(&[(28, 3)])), Err(Rejection::UnusedSlotNotEmpty(3)));
        assert_eq!(
            decode_report(&mutated(&[(1, 0x23)])),
            Err(Rejection::ReservedFlagBits { slot: 0, flags: 0x23 })
        );
        assert_eq!(decode_report(&mutated(&[(29, 0x02)])), Err(Rejection::ReservedButtonBits(0x02)));
        assert_eq!(decode_report(&valid[..29]), Err(Rejection::Length(29)));
        assert_eq!(parse_hex_line("04 0"), Err(Rejection::OddHexDigitCount(3)));
        assert_eq!(parse_hex_line("04 zz"), Err(Rejection::InvalidHexCharacter('z')));
        assert_eq!(parse_hex_line("  "), Err(Rejection::Empty));
    }

    #[test]
    fn shortcut_mapping_follows_natural_direction() {
        assert_eq!(shortcut_for(SwipeAxis::Horizontal, -0.6), Some(DesktopShortcut::PreviousDesktop));
        assert_eq!(shortcut_for(SwipeAxis::Horizontal, 0.6), Some(DesktopShortcut::NextDesktop));
        assert_eq!(shortcut_for(SwipeAxis::Vertical, -0.6), Some(DesktopShortcut::MissionControl));
        assert_eq!(shortcut_for(SwipeAxis::Vertical, 0.6), Some(DesktopShortcut::AppExpose));
        assert_eq!(shortcut_for(SwipeAxis::Horizontal, -0.39), None);
        assert_eq!(shortcut_for(SwipeAxis::Vertical, f64::NAN), None);
        assert_eq!(DesktopShortcut::NextDesktop.arrow_key_code(), 124);
        assert_eq!(DesktopShortcut::PreviousDesktop.arrow_key_code(), 123);
        assert_eq!(DesktopShortcut::MissionControl.arrow_key_code(), 126);
        assert_eq!(DesktopShortcut::AppExpose.arrow_key_code(), 125);
    }

    #[test]
    fn bundled_vector_swipes_left_once() {
        let text = include_str!("../probes/apple-gestures-usb-probe/vectors/amazon-swipe-left.hex");
        let mut out = Vec::new();
        let result = replay(text.as_bytes(), &mut out, false).unwrap();
        let printed = String::from_utf8(out).unwrap();
        assert_eq!(result.accepted, 9, "{printed}");
        assert_eq!(result.rejected, 0, "{printed}");
        assert_eq!(result.counts.previous_desktop, 1, "{printed}");
        assert_eq!(result.counts.shortcuts(), 1, "{printed}");
        assert_eq!(result.exit_code(), 0);
        assert!(printed.contains("shortcut ctrl+left previous-desktop"), "{printed}");
    }

    #[test]
    fn each_direction_posts_exactly_its_shortcut() {
        let cases = [
            (-40, 0, DesktopShortcut::PreviousDesktop),
            (40, 0, DesktopShortcut::NextDesktop),
            (0, -40, DesktopShortcut::MissionControl),
            (0, 40, DesktopShortcut::AppExpose),
        ];
        for (step_x, step_y, expected) in cases {
            let mut series = Series::new();
            series.three_finger_swipe(step_x, step_y, 12).lift();
            let (result, printed) = series.run();
            let counts = &result.counts;
            assert_eq!(counts.shortcuts(), 1, "{expected:?}: {printed}");
            let hit = match expected {
                DesktopShortcut::NextDesktop => counts.next_desktop,
                DesktopShortcut::PreviousDesktop => counts.previous_desktop,
                DesktopShortcut::MissionControl => counts.mission_control,
                DesktopShortcut::AppExpose => counts.app_expose,
            };
            assert_eq!(hit, 1, "{expected:?}: {printed}");
            assert_eq!(counts.swipe_began, 1, "{printed}");
            assert_eq!(counts.swipe_ended, 1, "{printed}");
            assert_eq!(counts.clicks_left + counts.clicks_right, 0, "{printed}");
            assert!(!printed.contains("unexpected inner swipe"), "{printed}");
        }
    }

    #[test]
    fn jitter_and_short_swipes_post_nothing() {
        let mut series = Series::new();
        series.three_finger_swipe(2, 1, 20).lift();
        series.three_finger_swipe(-12, 0, 6).lift();
        let (result, printed) = series.run();
        assert_eq!(result.counts.shortcuts(), 0, "{printed}");
    }

    #[test]
    fn swipe_out_and_back_posts_nothing() {
        let mut series = Series::new();
        for index in 0..10 {
            let offset = -40 * index;
            series.report(
                &[contact(0, 1000 + offset, 700), contact(1, 800 + offset, 720), contact(2, 600 + offset, 700)],
                false,
            );
        }
        for index in 0..10 {
            let offset = -360 + 40 * index;
            series.report(
                &[contact(0, 1000 + offset, 700), contact(1, 800 + offset, 720), contact(2, 600 + offset, 700)],
                false,
            );
        }
        series.lift();
        let (result, printed) = series.run();
        assert_eq!(result.counts.shortcuts(), 0, "{printed}");
    }

    #[test]
    fn consecutive_swipes_each_post_once() {
        let mut series = Series::new();
        series.three_finger_swipe(-40, 0, 12).lift();
        series.pause(800);
        series.three_finger_swipe(-40, 0, 12).lift();
        series.pause(800);
        series.three_finger_swipe(40, 0, 12).lift();
        let (result, printed) = series.run();
        assert_eq!(result.counts.previous_desktop, 2, "{printed}");
        assert_eq!(result.counts.next_desktop, 1, "{printed}");
        assert_eq!(result.counts.shortcuts(), 3, "{printed}");
    }

    #[test]
    fn end_of_stream_mid_swipe_posts_no_shortcut() {
        let mut series = Series::new();
        series.three_finger_swipe(-40, 0, 12);
        let (result, printed) = series.run();
        assert_eq!(result.counts.swipe_began, 1, "{printed}");
        assert_eq!(result.counts.shortcuts(), 0, "{printed}");
        assert_eq!(result.counts.clicks_left + result.counts.clicks_right, 0, "{printed}");
    }

    #[test]
    fn physical_click_presses_and_releases_once_without_tap_click() {
        let mut series = Series::new();
        series
            .report(&[contact(0, 900, 700)], false)
            .report(&[contact(0, 900, 700)], true)
            .report(&[contact(0, 900, 700)], true)
            .report(&[contact(0, 900, 700)], false)
            .lift();
        let (result, printed) = series.run();
        assert_eq!(result.counts.button_down, 1, "{printed}");
        assert_eq!(result.counts.button_up, 1, "{printed}");
        assert_eq!(result.counts.clicks_left, 0, "{printed}");
    }

    #[test]
    fn end_of_stream_with_button_held_releases_it() {
        let mut series = Series::new();
        series
            .report(&[contact(0, 900, 700)], true)
            .report(&[contact(0, 960, 700)], true)
            .report(&[contact(0, 1020, 700)], true);
        let (result, printed) = series.run();
        assert_eq!(result.counts.button_down, 1, "{printed}");
        assert_eq!(result.counts.button_up, 1, "{printed}");
        assert_eq!(result.counts.clicks_left, 0, "{printed}");
        assert!(printed.contains("end: button up"), "{printed}");
    }

    #[test]
    fn end_of_stream_during_short_touch_does_not_click() {
        let mut series = Series::new();
        series.report(&[contact(0, 900, 700)], false).report(&[contact(0, 900, 700)], false);
        let (result, printed) = series.run();
        assert_eq!(result.counts.clicks_left, 0, "{printed}");
    }

    #[test]
    fn one_finger_tap_clicks_left() {
        let mut series = Series::new();
        series
            .report(&[contact(0, 900, 700)], false)
            .report(&[contact(0, 900, 700)], false)
            .lift();
        let (result, printed) = series.run();
        assert_eq!(result.counts.clicks_left, 1, "{printed}");
        assert_eq!(result.counts.cursor_moves, 0, "{printed}");
    }

    #[test]
    fn one_finger_drag_moves_cursor_right() {
        let mut series = Series::new();
        for index in 0..12 {
            series.report(&[contact(0, 600 + 30 * index, 700)], false);
        }
        series.lift();
        let (result, printed) = series.run();
        assert!(result.counts.cursor_moves > 0, "{printed}");
        assert!(result.counts.cursor_dx_px > 0, "{printed}");
        assert_eq!(result.counts.clicks_left, 0, "{printed}");
    }

    #[test]
    fn two_finger_pan_scrolls() {
        let mut series = Series::new();
        for index in 0..12 {
            series.report(&[contact(0, 700, 500 + 30 * index), contact(1, 1100, 500 + 30 * index)], false);
        }
        series.lift();
        let (result, printed) = series.run();
        assert_eq!(result.counts.scroll_began, 1, "{printed}");
        assert!(result.counts.scroll_changed > 0, "{printed}");
        assert_eq!(result.counts.scroll_ended, 1, "{printed}");
        assert!(result.counts.scroll_dy_mm > 0.0, "{printed}");
        assert_eq!(result.counts.pinch_began, 0, "{printed}");
    }

    #[test]
    fn two_finger_spread_pinches() {
        let mut series = Series::new();
        for index in 0..12 {
            series.report(&[contact(0, 900 - 25 * index, 700), contact(1, 1100 + 25 * index, 700)], false);
        }
        series.lift();
        let (result, printed) = series.run();
        assert_eq!(result.counts.pinch_began, 1, "{printed}");
        assert!(result.counts.pinch_total > 0.0, "{printed}");
        assert_eq!(result.counts.scroll_began, 0, "{printed}");
    }

    #[test]
    fn rejected_lines_are_counted_and_skipped() {
        let mut out = Vec::new();
        let text = format!("# comment\n\n{PUBLIC_VECTOR}\n05 00\nzz\n");
        let result = replay(text.as_bytes(), &mut out, true).unwrap();
        assert_eq!(result.accepted, 1);
        assert_eq!(result.rejected, 2);
        assert_eq!(result.exit_code(), 5);
    }

    #[test]
    fn scan_time_wrap_keeps_time_monotonic() {
        let mut clock = ReplayClock::new(Timestamp::from_nanos(1_000_000_000));
        let first = clock.observe(65_500);
        let second = clock.observe(44);
        assert_eq!(second - first, Duration::from_micros(8_000));
    }
}
