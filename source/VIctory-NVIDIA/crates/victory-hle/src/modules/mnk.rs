use super::{
    A, B, DOWN, LEFT, LEFT_SHOULDER, LEFT_STICK, MENU, PadState, RIGHT, RIGHT_SHOULDER,
    RIGHT_STICK, UP, VIEW, X, Y,
};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};
use windows_sys::Win32::{
    Foundation::{HWND, POINT, RECT},
    UI::{Input::KeyboardAndMouse::GetAsyncKeyState, WindowsAndMessaging as wm},
};

const BUTTONS: &[(&str, u32)] = &[
    ("A", A),
    ("B", B),
    ("X", X),
    ("Y", Y),
    ("LB", LEFT_SHOULDER),
    ("RB", RIGHT_SHOULDER),
    ("LS", LEFT_STICK),
    ("RS", RIGHT_STICK),
    ("Menu", MENU),
    ("View", VIEW),
    ("DpadUp", UP),
    ("DpadDown", DOWN),
    ("DpadLeft", LEFT),
    ("DpadRight", RIGHT),
];
const AXES: [&str; 6] = ["LT", "RT", "MoveLeft", "MoveRight", "MoveDown", "MoveUp"];

struct Bindings {
    buttons: Vec<(u8, u32)>,
    axes: [Vec<u8>; 6],
    sensitivity: f32,
    /// Time constant of the mouse velocity filter; smaller is snappier.
    smoothing: f32,
}

fn key(name: &str) -> Option<u8> {
    let name = name.trim().to_ascii_uppercase();
    if name.len() == 1 && name.as_bytes()[0].is_ascii_alphanumeric() {
        return Some(name.as_bytes()[0]);
    }
    if let Some(hex) = name.strip_prefix("0X") {
        return u8::from_str_radix(hex, 16)
            .ok()
            .filter(|v| *v > 0 && *v < 255);
    }
    // F1..F12 (and F13..F24 for keyboards that have them).
    if let Some(n) = name.strip_prefix('F').and_then(|n| n.parse::<u8>().ok()) {
        if (1..=24).contains(&n) {
            return Some(0x6F + n);
        }
    }
    // NUMPAD0..NUMPAD9.
    if let Some(n) = name.strip_prefix("NUMPAD").and_then(|n| n.parse::<u8>().ok()) {
        if n <= 9 {
            return Some(0x60 + n);
        }
    }
    Some(match name.as_str() {
        "MOUSE1" => 1,
        "MOUSE2" => 2,
        "MOUSE3" => 4,
        "MOUSE4" => 5,
        "MOUSE5" => 6,
        "BACKSPACE" => 8,
        "TAB" => 9,
        "ENTER" => 13,
        "SHIFT" => 16,
        "CTRL" => 17,
        "ALT" => 18,
        "ESC" => 27,
        "SPACE" => 32,
        "PAGEUP" => 33,
        "PAGEDOWN" => 34,
        "END" => 35,
        "HOME" => 36,
        "LEFT" => 37,
        "UP" => 38,
        "RIGHT" => 39,
        "DOWN" => 40,
        "INSERT" => 45,
        "DELETE" => 46,
        "MULTIPLY" => 106,
        "ADD" => 107,
        "SUBTRACT" => 109,
        "DECIMAL" => 110,
        "DIVIDE" => 111,
        "LSHIFT" => 160,
        "RSHIFT" => 161,
        "LCTRL" => 162,
        "RCTRL" => 163,
        "LALT" => 164,
        "RALT" => 165,
        _ => return None,
    })
}

fn parse(file: &str) -> Result<Bindings, String> {
    let mut b = Bindings {
        buttons: Vec::new(),
        axes: Default::default(),
        sensitivity: 0.045,
        smoothing: 0.020,
    };
    for (i, line) in file.trim_start_matches('\u{feff}').lines().enumerate() {
        let line = line.split('#').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        let err = || format!("Invalid binding on line {}: {}", i + 1, line);
        let (out, input) = line.split_once('=').ok_or_else(err)?;
        let out = out.trim();
        if out.eq_ignore_ascii_case("Sensitivity") {
            b.sensitivity = input
                .trim()
                .parse::<f32>()
                .ok()
                .filter(|s| s.is_finite() && *s > 0.0)
                .ok_or_else(err)?;
            continue;
        }
        if out.eq_ignore_ascii_case("Smoothing") {
            b.smoothing = input
                .trim()
                .parse::<f32>()
                .ok()
                .filter(|s| s.is_finite() && *s > 0.0 && *s <= 0.1)
                .ok_or_else(err)?;
            continue;
        }
        let keys = input
            .split(',')
            .map(|k| key(k).ok_or_else(err))
            .collect::<Result<Vec<_>, _>>()?;
        if let Some((_, bit)) = BUTTONS
            .iter()
            .find(|(name, _)| name.eq_ignore_ascii_case(out))
        {
            b.buttons.extend(keys.into_iter().map(|k| (k, *bit)));
        } else {
            let index = AXES
                .iter()
                .position(|s| s.eq_ignore_ascii_case(out))
                .ok_or_else(err)?;
            b.axes[index].extend(keys);
        }
    }
    Ok(b)
}

fn default_path() -> PathBuf {
    let home = std::env::var_os("VICTORY_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(std::env::var_os("LOCALAPPDATA").unwrap_or_default()).join("victory"));
    home.join("bindings.ini")
}

fn load_from(path: &Path) -> Option<Bindings> {
    match std::fs::read_to_string(path)
        .map_err(|e| e.to_string())
        .and_then(|s| parse(&s))
    {
        Ok(b) => Some(b),
        Err(e) => {
            eprintln!(
                "Mouse and keyboard: keeping the last bindings ({}): {e}",
                path.display()
            );
            None
        }
    }
}

#[derive(Default)]
struct ConfigState {
    /// Modification time and length of the file the bindings came from.
    modified: Option<(std::time::SystemTime, u64)>,
    config: Option<Arc<Bindings>>,
    checked: Option<Instant>,
}

/// The bindings are read from disk again when the file changes (checked at
/// most twice a second), so editing `bindings.ini` applies without restarting
/// the game. A file that stops parsing keeps the last good bindings.
fn config() -> Option<Arc<Bindings>> {
    let mode = std::env::var_os("VICTORY_MNK");
    if mode.as_deref().is_some_and(|v| v == "0") {
        return None;
    }
    static STATE: OnceLock<Mutex<ConfigState>> = OnceLock::new();
    let now = Instant::now();
    let mut state = STATE.get_or_init(Default::default).lock().unwrap_or_else(|e| e.into_inner());
    if state.checked.is_none_or(|at| now.duration_since(at) >= Duration::from_millis(500)) {
        let path = std::env::var_os("VICTORY_MNK_BINDINGS")
            .map(PathBuf::from)
            .unwrap_or_else(default_path);
        let stamp = std::fs::metadata(&path).ok().and_then(|m| {
            m.modified().ok().map(|time| (time, m.len()))
        });
        if stamp.is_some() && (state.checked.is_none() || stamp != state.modified) {
            if let Some(bindings) = load_from(&path) {
                state.config = Some(Arc::new(bindings));
            }
        }
        if state.config.is_none() && mode.as_deref().is_some_and(|v| v == "1") {
            let defaults = include_str!("../../../../bindings.ini");
            state.config = Some(Arc::new(parse(defaults).expect("shipped MnK bindings")));
        }
        state.checked = Some(now);
        state.modified = stamp;
    }
    state.config.clone()
}

pub(crate) fn enabled() -> bool {
    config().is_some()
}

pub(super) const FAST_POLL: Duration = Duration::from_millis(4);

pub(super) fn responsive() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_INPUT_RESPONSIVE").is_none_or(|v| v != "0"))
}

#[derive(Default)]
struct Mouse {
    window: usize,
    velocity: [f32; 2],
    stick: [f32; 2],
    last: Option<Instant>,
    last_motion: Option<Instant>,
    centered: bool,
}
fn mouse() -> std::sync::MutexGuard<'static, Mouse> {
    static STATE: OnceLock<Mutex<Mouse>> = OnceLock::new();
    STATE.get_or_init(Default::default).lock().unwrap()
}

// Sample cursor displacement on the input polling thread, independently of frame delivery.
fn recenter(hwnd: HWND) -> Option<[i32; 2]> {
    let mut rect = RECT::default();
    let mut cursor = POINT::default();
    unsafe {
        if wm::GetClientRect(hwnd, &mut rect) == 0 || rect.right <= 0 || rect.bottom <= 0 {
            return None;
        }
        let mut center = POINT {
            x: rect.right / 2,
            y: rect.bottom / 2,
        };
        if windows_sys::Win32::Graphics::Gdi::ClientToScreen(hwnd, &mut center) == 0
            || wm::GetCursorPos(&mut cursor) == 0
            || wm::GetForegroundWindow() != hwnd
        {
            return None;
        }
        let delta = [cursor.x - center.x, cursor.y - center.y];
        if delta != [0, 0] && wm::SetCursorPos(center.x, center.y) == 0 {
            return None;
        }
        // The title (or the system) warping the pointer — on a loading screen, on
        // capturing the cursor, on a display change — is not the player's hand: a
        // sample that moves the pointer farther than any hand can between two polls
        // is dropped, and only the re-centring stands. Without this the camera took
        // a jump of tens of degrees when a level began, and the saved view differed
        // from run to run (Frente 1, Jason's house: the same scripted start faced
        // the kitchen in one run and the room in another). A hand at 8 ms of 4 ms
        // polling moves some 20-40 px between samples.
        if delta[0].abs().max(delta[1].abs()) > warp_px() {
            return Some([0, 0]);
        }
        Some(delta)
    }
}

/// The largest single-sample cursor displacement taken for the player's hand,
/// in pixels: 240 unless `VICTORY_MOUSE_WARP_PX` says otherwise (0: no limit,
/// every displacement is motion).
fn warp_px() -> i32 {
    static PX: std::sync::OnceLock<i32> = std::sync::OnceLock::new();
    *PX.get_or_init(|| match std::env::var("VICTORY_MOUSE_WARP_PX") {
        Ok(v) => v.trim().parse().unwrap_or(240),
        Err(_) => 240,
    })
}

impl Mouse {
    fn update_look(
        &mut self,
        delta: [i32; 2],
        now: Instant,
        elapsed: Duration,
        sensitivity: f32,
        smoothing: f32,
    ) {
        if delta != [0, 0] {
            self.last_motion = Some(now);
        }
        if self
            .last_motion
            .is_none_or(|t| now.duration_since(t) >= Duration::from_millis(40))
        {
            self.velocity = [0.0; 2];
            self.stick = [0.0; 2];
            return;
        }
        let seconds = elapsed.as_secs_f32().max(0.001);
        let weight = 1.0 - (-seconds / smoothing.max(0.001)).exp();
        // Filter velocity before limiting it. Clamping bursts first loses motion at low FPS.
        for (v, d) in self
            .velocity
            .iter_mut()
            .zip([delta[0] as f32, -(delta[1] as f32)])
        {
            let target = d * sensitivity * 0.008 / seconds;
            *v += weight * (target - *v);
        }
        let length = self.velocity[0].hypot(self.velocity[1]);
        if length <= 0.001 {
            self.stick = [0.0; 2];
        } else {
            // Map small movements beyond the controller dead zone, retaining direction.
            let gain = (0.24 + 0.76 * length.min(1.0)) / length;
            self.stick = self.velocity.map(|v| v * gain);
        }
    }
}
pub(super) fn sample() -> Option<PadState> {
    use std::sync::atomic::Ordering;

    let b = config()?;
    let mut m = mouse();
    let hwnd = unsafe { wm::GetForegroundWindow() };
    let mut pid = 0;
    unsafe { wm::GetWindowThreadProcessId(hwnd, &mut pid) };
    let focused = !hwnd.is_null() && pid == std::process::id();
    let menu = victory_gpu::SETTINGS_MENU_OPEN.load(Ordering::Relaxed);

    if menu || !focused {
        *m = Mouse::default();
        return Some(PadState::default());
    }

    let free = victory_gpu::MOUSE_FREE.load(Ordering::Relaxed);
    if free {
        *m = Mouse::default();
    } else {
        if m.window != hwnd as usize {
            *m = Mouse {
                window: hwnd as usize,
                ..Default::default()
            };
        }
        let fast = responsive();
        let interval = if fast { FAST_POLL } else { Duration::from_millis(8) };
        let now = Instant::now();
        let elapsed = m.last.map_or(interval, |last| now.duration_since(last));
        if fast || elapsed >= interval {
            let displacement = recenter(hwnd);
            let delta = if m.centered { displacement.unwrap_or_default() } else { [0, 0] };
            m.centered = displacement.is_some();
            m.update_look(delta, now, elapsed, b.sensitivity, b.smoothing);
            m.last = Some(now);
        }
    }

    Some(bound_pad(&b, m.stick, free, |vk| unsafe { GetAsyncKeyState(vk.into()) } < 0))
}

fn bound_pad(
    b: &Bindings,
    stick: [f32; 2],
    mouse_free: bool,
    held: impl Fn(u8) -> bool,
) -> PadState {
    // Keep desktop clicks away from the title while the cursor is free.
    let held = |vk: u8| (!mouse_free || vk >= 8) && held(vk);
    let axes = b.axes.each_ref().map(|keys| u8::from(keys.iter().copied().any(held)) as f32);
    PadState {
        buttons: b.buttons.iter().filter(|(vk, _)| held(*vk)).fold(0, |v, (_, bit)| v | bit),
        left_trigger: axes[0],
        right_trigger: axes[1],
        left_x: axes[3] - axes[2],
        left_y: axes[5] - axes[4],
        right_x: stick[0],
        right_y: stick[1],
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn continuous_motion_and_release() {
        let mut m = Mouse::default();
        let start = Instant::now();
        let dt = Duration::from_millis(8);
        m.update_look([1, 0], start, dt, 0.135, 0.020);
        assert!(m.stick[0] > 0.24);
        for i in 1..12 {
            m.update_look([20, -20], start + dt * i, dt, 0.135, 0.020);
        }
        assert!((m.stick[0] - m.stick[1]).abs() < 0.001);
        assert!((m.stick[0].hypot(m.stick[1]) - 1.0).abs() < 0.001);
        m.update_look([0, 0], start + dt * 12, dt, 0.135, 0.020);
        assert!(m.stick[0] > 0.0);
        m.update_look([0, 0], start + dt * 17, dt, 0.135, 0.020);
        assert_eq!(m.stick, [0.0; 2]);
    }

    #[test]
    fn free_cursor_keeps_keyboard_and_suppresses_clicks() {
        let b = parse("\u{feff}MoveUp=W\nRT=Mouse1\nA=Enter").unwrap();
        let held = |vk| matches!(vk, b'W' | 1 | 13);
        let free = bound_pad(&b, [0.0; 2], true, held);
        assert_eq!((free.left_y, free.right_trigger, free.buttons), (1.0, 0.0, A));
        let captured = bound_pad(&b, [0.5, 0.0], false, held);
        assert_eq!((captured.left_y, captured.right_trigger, captured.right_x), (1.0, 1.0, 0.5));
    }

    #[test]
    fn faster_poll_keeps_mouse_sensitivity_per_second() {
        let now = Instant::now();
        let mut regular = Mouse::default();
        let mut fast = Mouse::default();
        let slow_dt = Duration::from_millis(8);
        for i in 1..=8 {
            regular.update_look([2, -2], now + slow_dt * i, slow_dt, 0.135, 0.020);
        }
        for i in 1..=16 {
            fast.update_look([1, -1], now + FAST_POLL * i, FAST_POLL, 0.135, 0.020);
        }
        assert!((regular.stick[0] - fast.stick[0]).abs() < 0.001);
        assert!((regular.stick[1] - fast.stick[1]).abs() < 0.001);
    }

    #[test]
    fn shipped_profile_maps_triggers_and_vehicle() {
        let b = parse(include_str!("../../../../bindings.ini")).unwrap();
        assert_eq!(b.axes[1], [1]);
        assert_eq!(b.axes[0], [2]);
        assert!(b.buttons.contains(&(b'F', Y)));
        assert!(parse("RT=NotAKey").is_err());
    }

    #[test]
    fn extra_key_names_and_smoothing_parse() {
        let b = parse(
            "Sensitivity = 0.100\n\
             Smoothing = 0.012\n\
             Y = F1, NUMPAD7, PAGEUP, LSHIFT, 0x2E",
        )
        .unwrap();
        assert!((b.sensitivity - 0.100).abs() < 1e-6);
        assert!((b.smoothing - 0.012).abs() < 1e-6);
        assert_eq!(
            b.buttons,
            vec![(0x70, Y), (0x67, Y), (33, Y), (160, Y), (0x2E, Y)]
        );
        assert!(parse("Smoothing = 9").is_err());
    }
}
