use super::{
    CAPS_LOCK_KEYCODE, CAPS_LOCK_STATELESS_FLAGS, Deadline, SYNTHETIC_SHARING_EVENT_MARKER,
    gesture, permission_result,
};
use crate::{PlatformError, PlatformResult};
#[cfg(not(test))]
use core_graphics::event::CGEventTapLocation;
use core_graphics::{
    event::{CGEvent, CGEventFlags, CGEventType, CGMouseButton, EventField, ScrollEventUnit},
    event_source::{CGEventSource, CGEventSourceStateID},
    geometry::CGPoint,
};
use deskfuse_core::{DisplayDescriptor, GesturePhase, InputSessionId, SharedInputEvent};
use foreign_types::ForeignType;
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    sync::{
        Arc, Condvar, Mutex,
        mpsc::{self, SyncSender},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};
use tokio::sync::Notify;

// The pinned core-graphics crate does not expose these Quartz setters.
#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGEventSetLocation(event: core_graphics::sys::CGEventRef, location: CGPoint);
    // 手势类型不在 core-graphics 的 CGEventType 枚举里，只能按原始值设置。
    fn CGEventSetType(event: core_graphics::sys::CGEventRef, kind: u32);
    fn CGEventSourceSetUserData(source: core_graphics::sys::CGEventSourceRef, user_data: i64);
    // 空事件源返回的事件只用来读当前光标位置，读完必须释放。
    // 测试用注入的假光标，不需要这几个符号。
    #[cfg(not(test))]
    fn CGEventCreate(
        source: core_graphics::sys::CGEventSourceRef,
    ) -> core_graphics::sys::CGEventRef;
    #[cfg(not(test))]
    fn CGEventGetLocation(event: core_graphics::sys::CGEventRef) -> CGPoint;
    #[cfg(not(test))]
    fn CFRelease(value: *const std::ffi::c_void);
}

/// IOHIDSystem owns the Caps Lock latch, and Caps is also a specialty key
/// (IME switch). Quartz FlagsChanged updates neither: the receiver posts the
/// HID aux Caps key for the physical edge, then mirrors the controller latch.
#[cfg(not(test))]
mod caps_lock {
    use std::ffi::{c_char, c_void};

    // IOKit/hidsystem/IOHIDParameter.h, IOHIDShared.h, IOLLEvent.h, ev_keymap.h.
    const IOHID_PARAM_CONNECT_TYPE: u32 = 1;
    const IOHID_CAPS_LOCK_STATE: i32 = 1;
    const NX_SYSDEFINED: u32 = 14;
    const NX_SUBTYPE_AUX_CONTROL_BUTTONS: i16 = 8;
    const NX_KEYTYPE_CAPS_LOCK: i32 = 4;
    const NX_KEYDOWN: i32 = 10;
    const NX_KEYUP: i32 = 11;
    const NX_EVENT_DATA_VERSION: u32 = 2;

    #[repr(C)]
    struct IOGPoint {
        x: i16,
        y: i16,
    }

    #[repr(C)]
    struct NXEventData {
        reserved: i16,
        sub_type: i16,
        misc_l: [i32; 11],
    }

    #[link(name = "IOKit", kind = "framework")]
    unsafe extern "C" {
        fn IOServiceMatching(name: *const c_char) -> *mut c_void;
        fn IOServiceGetMatchingService(main_port: u32, matching: *mut c_void) -> u32;
        fn IOServiceOpen(service: u32, owning_task: u32, kind: u32, connect: *mut u32) -> i32;
        fn IOServiceClose(connect: u32) -> i32;
        fn IOObjectRelease(object: u32) -> i32;
        fn IOHIDGetModifierLockState(connect: u32, selector: i32, state: *mut bool) -> i32;
        fn IOHIDSetModifierLockState(connect: u32, selector: i32, state: bool) -> i32;
        fn IOHIDPostEvent(
            connect: u32,
            event_type: u32,
            location: IOGPoint,
            event_data: *const NXEventData,
            event_data_version: u32,
            event_flags: u32,
            options: u32,
        ) -> i32;
    }
    unsafe extern "C" {
        static mach_task_self_: u32;
    }

    pub(super) struct CapsLock(u32);
    impl CapsLock {
        pub(super) fn open() -> Option<Self> {
            // SAFETY: the matching dictionary is consumed by the lookup; the
            // service reference is released after opening its connection.
            unsafe {
                let service =
                    IOServiceGetMatchingService(0, IOServiceMatching(c"IOHIDSystem".as_ptr()));
                if service == 0 {
                    return None;
                }
                let mut connect = 0;
                let status = IOServiceOpen(
                    service,
                    mach_task_self_,
                    IOHID_PARAM_CONNECT_TYPE,
                    &mut connect,
                );
                IOObjectRelease(service);
                (status == 0).then_some(Self(connect))
            }
        }
        pub(super) fn set(&self, on: bool) -> bool {
            let mut current = false;
            // SAFETY: self.0 is an open IOHIDSystem parameter connection.
            unsafe {
                IOHIDGetModifierLockState(self.0, IOHID_CAPS_LOCK_STATE, &mut current) == 0
                    && (current == on
                        || IOHIDSetModifierLockState(self.0, IOHID_CAPS_LOCK_STATE, on) == 0)
            }
        }
        pub(super) fn post_key(&self, down: bool) -> bool {
            let mut data = NXEventData {
                reserved: 0,
                sub_type: NX_SUBTYPE_AUX_CONTROL_BUTTONS,
                misc_l: [0; 11],
            };
            data.misc_l[0] =
                (NX_KEYTYPE_CAPS_LOCK << 16) | ((if down { NX_KEYDOWN } else { NX_KEYUP }) << 8);
            // SAFETY: self.0 is an open IOHIDSystem parameter connection;
            // data lives for the duration of the call.
            unsafe {
                IOHIDPostEvent(
                    self.0,
                    NX_SYSDEFINED,
                    IOGPoint { x: 0, y: 0 },
                    &data,
                    NX_EVENT_DATA_VERSION,
                    0,
                    0,
                ) == 0
            }
        }
    }
    impl Drop for CapsLock {
        fn drop(&mut self) {
            // SAFETY: the connection was opened by Self::open and is closed once.
            unsafe {
                IOServiceClose(self.0);
            }
        }
    }
}

/// 与真实光标对账的最小间隔。漂移是慢过程，按显示帧节流即可，不必每个
/// 相对事件都创建一次 Quartz 事件。
const CURSOR_RECONCILE_INTERVAL: Duration = Duration::from_millis(8);

/// 内部位置与真实光标相差超过这个逻辑点距离就采纳真实光标。
const CURSOR_DRIFT_TOLERANCE: f64 = 2.0;

type Reply = SyncSender<PlatformResult<()>>;
const MAILBOX_CAPACITY: usize = 256;

const WAIT_SAMPLE_CAPACITY: usize = 512;

/// Metadata-only counters for this injector's lifetime. Waiting is measured
/// locally from accepted enqueue to immediately before the worker's native
/// injection call, NOT until the pointer becomes visible on screen.
#[derive(Clone, Debug, Default, serde::Serialize)]
pub struct InputInjectionDiagnostics {
    pub enqueued_batches: u64,
    pub enqueued_events: u64,
    pub coalesced_events: u64,
    pub executed_events: u64,
    /// Pending queue only; excludes a batch already taken by the worker.
    pub queued_batches: usize,
    pub queued_events: usize,
    pub queue_wait_samples: u64,
    pub queue_wait_max_us: u64,
    /// Nearest-rank percentiles of the most recent at most 512 attempts.
    pub queue_wait_recent_samples: usize,
    pub queue_wait_p95_us: u64,
    pub queue_wait_p99_us: u64,
}

struct InjectionMetrics {
    counters: InputInjectionDiagnostics,
    waits_us: [u64; WAIT_SAMPLE_CAPACITY],
    next_wait: usize,
}
impl Default for InjectionMetrics {
    fn default() -> Self {
        Self {
            counters: InputInjectionDiagnostics::default(),
            waits_us: [0; WAIT_SAMPLE_CAPACITY],
            next_wait: 0,
        }
    }
}
impl InjectionMetrics {
    fn accepted(&mut self, events: usize, coalesced: usize) {
        self.counters.enqueued_batches = self.counters.enqueued_batches.saturating_add(1);
        self.counters.enqueued_events = self.counters.enqueued_events.saturating_add(events as u64);
        self.counters.coalesced_events = self
            .counters
            .coalesced_events
            .saturating_add(coalesced as u64);
    }
    fn observe_wait(&mut self, wait: Duration) {
        let micros = u64::try_from(wait.as_micros()).unwrap_or(u64::MAX);
        self.waits_us[self.next_wait] = micros;
        self.next_wait = (self.next_wait + 1) % WAIT_SAMPLE_CAPACITY;
        self.counters.queue_wait_samples = self.counters.queue_wait_samples.saturating_add(1);
        self.counters.queue_wait_recent_samples =
            (self.counters.queue_wait_recent_samples + 1).min(WAIT_SAMPLE_CAPACITY);
        self.counters.queue_wait_max_us = self.counters.queue_wait_max_us.max(micros);
    }
    fn snapshot(&self) -> InputInjectionDiagnostics {
        let mut result = self.counters.clone();
        let count = result.queue_wait_recent_samples;
        if count != 0 {
            let mut samples = self.waits_us[..count].to_vec();
            samples.sort_unstable();
            result.queue_wait_p95_us = samples[(count * 95).div_ceil(100) - 1];
            result.queue_wait_p99_us = samples[(count * 99).div_ceil(100) - 1];
        }
        result
    }
}

struct PendingInput {
    enqueued_at: Instant,
    generation: u64,
    session: InputSessionId,
    display: DisplayDescriptor,
    event: SharedInputEvent,
    remaining_events: Vec<SharedInputEvent>,
    // None keeps legacy callers separate from explicitly versioned batches.
    state_epoch: Option<u64>,
    reply: Option<Reply>,
}

impl PendingInput {
    fn events(&self) -> impl Iterator<Item = &SharedInputEvent> {
        std::iter::once(&self.event).chain(&self.remaining_events)
    }
    fn event_count(&self) -> usize {
        1 + self.remaining_events.len()
    }
    fn pure_motion(&self) -> bool {
        self.events()
            .all(|event| matches!(event, SharedInputEvent::Motion { .. }))
    }
    fn validate_batch(&self) -> PlatformResult<()> {
        if !self.display.frame_x.is_finite() || !self.display.frame_y.is_finite() {
            return Err(PlatformError::InputInjectionFailed);
        }
        for event in self.events() {
            event
                .validate()
                .map_err(|_| PlatformError::InputInjectionFailed)?;
            if let SharedInputEvent::Motion { x, y } = event
                && !self.display.contains(*x, *y)
            {
                return Err(PlatformError::InputInjectionFailed);
            }
        }
        Ok(())
    }
}

#[derive(Default)]
struct MailboxState {
    metrics: InjectionMetrics,
    inputs: VecDeque<PendingInput>,
    generation: u64,
    session: Option<InputSessionId>,
    release_pending: bool,
    release_replies: Vec<Reply>,
    error: Option<PlatformError>,
    stopped: bool,
}
impl MailboxState {
    fn invalidate(&mut self) {
        self.generation = self.generation.wrapping_add(1);
        self.session = None;
        self.release_pending = true;
        for input in self.inputs.drain(..) {
            if let Some(reply) = input.reply {
                let _ = reply.try_send(Err(PlatformError::InputInjectionDisabled));
            }
        }
    }
    fn fail(&mut self, error: PlatformError) {
        self.invalidate();
        // Keep the first cause until the coordinator handles it.
        self.error.get_or_insert(error);
    }
    fn expire(&mut self, deadline: &Deadline) -> bool {
        if self.session.is_some() && deadline.expired() {
            self.fail(PlatformError::InputInjectionDisabled);
            deadline.clear();
            true
        } else {
            false
        }
    }
    fn accepts(&self, input: &PendingInput) -> bool {
        !self.stopped
            && self.error.is_none()
            && self.generation == input.generation
            && self.session == Some(input.session)
    }
    fn push(&mut self, mut input: PendingInput) -> PlatformResult<()> {
        if !self.accepts(&input) {
            return Err(PlatformError::InputInjectionDisabled);
        }
        let submitted_events = input.event_count();
        // Validate the complete versioned batch before replacing or appending
        // anything. Failure retires all work, never admitting a valid prefix.
        if input.state_epoch.is_some() {
            if let Err(error) = input.validate_batch() {
                self.fail(error.clone());
                return Err(error);
            }
            if input.event_count() > MAILBOX_CAPACITY {
                self.fail(PlatformError::InputInjectionFailed);
                return Err(PlatformError::InputInjectionFailed);
            }
            if input.pure_motion()
                && let Some(latest) = input.remaining_events.pop()
            {
                input.event = latest;
                input.remaining_events.clear();
            }
        }
        // Absolute positions are replaceable, but never move them across a
        // button, key, scroll, display, session, or synchronous-call boundary.
        if input.reply.is_none()
            && input.pure_motion()
            && let Some(last) = self.inputs.back_mut()
            && last.reply.is_none()
            && last.generation == input.generation
            && last.session == input.session
            && last.display == input.display
            && last.state_epoch == input.state_epoch
            && last.pure_motion()
        {
            let coalesced = submitted_events - input.event_count() + last.event_count();
            std::mem::swap(&mut last.event, &mut input.event);
            last.enqueued_at = input.enqueued_at;
            self.metrics.accepted(submitted_events, coalesced);
            return Ok(());
        }
        if self
            .inputs
            .iter()
            .map(PendingInput::event_count)
            .sum::<usize>()
            + input.event_count()
            > MAILBOX_CAPACITY
        {
            self.fail(PlatformError::InputInjectionFailed);
            return Err(PlatformError::InputInjectionFailed);
        }
        self.metrics
            .accepted(submitted_events, submitted_events - input.event_count());
        self.inputs.push_back(input);
        Ok(())
    }
}
#[derive(Default)]
struct Mailbox {
    state: Mutex<MailboxState>,
    wake: Condvar,
    // Control boundaries serialize with native posting, not producer enqueue.
    // No native permission query or per-event acknowledgement blocks enqueue.
    execution: Mutex<()>,
    errors: Arc<Notify>,
}

enum Work {
    Batch(PendingInput),
    Release(Vec<Reply>),
}

/// Quartz and its pressed-state ledger remain confined to this worker.
/// Producers wake it immediately and only retain the latest adjacent motion.
pub struct MacOSSharingInjector {
    mailbox: Arc<Mailbox>,
    deadline: Arc<Deadline>,
    thread: Option<JoinHandle<()>>,
}
impl MacOSSharingInjector {
    pub fn new() -> PlatformResult<Self> {
        permission_result()?;
        let mailbox = Arc::new(Mailbox::default());
        let deadline = Arc::new(Deadline::new());
        let worker_mailbox = mailbox.clone();
        let worker_deadline = deadline.clone();
        let (ready_tx, ready_rx) = mpsc::sync_channel(1);
        let thread = thread::Builder::new()
            .name("deskfuse-sharing-injector".into())
            .spawn(move || {
                super::prioritize_current_thread();
                let mut native = match NativeInjector::new() {
                    Ok(native) => native,
                    Err(error) => {
                        let _ = ready_tx.send(Err(error));
                        return;
                    }
                };
                let _ = ready_tx.send(Ok(()));
                run_worker(&worker_mailbox, &worker_deadline, &mut native);
                let _ = native.release_all();
            })
            .map_err(|_| PlatformError::InputInjectionFailed)?;
        if matches!(ready_rx.recv_timeout(Duration::from_secs(2)), Ok(Ok(()))) {
            Ok(Self {
                mailbox,
                deadline,
                thread: Some(thread),
            })
        } else {
            if let Ok(mut state) = mailbox.state.lock() {
                state.stopped = true;
            }
            mailbox.wake.notify_one();
            let _ = thread.join();
            Err(PlatformError::InputInjectionFailed)
        }
    }
    pub fn arm_session(&self, session: InputSessionId, duration: Duration) -> bool {
        // Permission is checked on entry, never in the per-event worker. The
        // coordinator's independent observer gates hot input with fresh actual
        // permission/session observations and reclaims on revocation.
        if let Err(error) = permission_result() {
            self.deadline.clear();
            if let Ok(mut state) = self.mailbox.state.lock() {
                state.fail(error);
            }
            self.mailbox.errors.notify_one();
            self.mailbox.wake.notify_one();
            return false;
        }
        let Ok(_execution) = self.mailbox.execution.lock() else {
            return false;
        };
        let Ok(mut state) = self.mailbox.state.lock() else {
            return false;
        };
        if state.stopped || state.error.is_some() || !self.deadline.arm(session, duration) {
            return false;
        }
        // Even re-entry into the same leased session starts a new native epoch.
        state.invalidate();
        state.session = Some(session);
        self.mailbox.wake.notify_one();
        true
    }
    pub fn renew_deadline(&self, duration: Duration) -> bool {
        self.deadline.renew(duration)
    }
    pub fn lease_expired(&self) -> bool {
        self.deadline.expired()
    }

    /// Non-blocking with respect to native injection and permission sampling.
    /// Queue saturation fails closed rather than dropping a key/button edge.
    pub fn enqueue(
        &self,
        session_id: InputSessionId,
        display: &DisplayDescriptor,
        event: &SharedInputEvent,
    ) -> PlatformResult<()> {
        self.queue(Some(session_id), display, event, None)
    }
    /// Atomically queue a versioned injection batch. Anchors and their state
    /// edges execute under one native execution lock; only pure-motion batches
    /// in the same epoch can replace one another. Success acknowledges enqueue,
    /// not Quartz completion. Native failures still release all held input.
    pub fn enqueue_batch(
        &self,
        session_id: InputSessionId,
        display: &DisplayDescriptor,
        state_epoch: u64,
        events: &[SharedInputEvent],
    ) -> PlatformResult<()> {
        self.queue_input(Some(session_id), display, events, Some(state_epoch), None)
    }
    /// Aggregate queue/worker telemetry only; never includes input values.
    /// Percentiles use a bounded recent sample window, while max/counts span
    /// this injector's lifetime, including session changes and releases.
    pub fn diagnostics(&self) -> InputInjectionDiagnostics {
        let state = self
            .mailbox
            .state
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let mut result = state.metrics.snapshot();
        result.queued_batches = state.inputs.len();
        result.queued_events = state.inputs.iter().map(PendingInput::event_count).sum();
        result
    }
    pub fn error_notification(&self) -> Arc<Notify> {
        self.mailbox.errors.clone()
    }
    pub fn take_error(&self) -> Option<PlatformError> {
        self.mailbox.state.lock().ok()?.error.take()
    }
    /// Compatibility API for callers that explicitly require native completion.
    pub fn inject(
        &self,
        display: &DisplayDescriptor,
        event: &SharedInputEvent,
    ) -> PlatformResult<()> {
        let (tx, rx) = mpsc::sync_channel(1);
        self.queue(None, display, event, Some(tx))?;
        self.wait_reply(rx)
    }
    fn queue(
        &self,
        session: Option<InputSessionId>,
        display: &DisplayDescriptor,
        event: &SharedInputEvent,
        reply: Option<Reply>,
    ) -> PlatformResult<()> {
        self.queue_input(session, display, std::slice::from_ref(event), None, reply)
    }
    fn queue_input(
        &self,
        session: Option<InputSessionId>,
        display: &DisplayDescriptor,
        events: &[SharedInputEvent],
        state_epoch: Option<u64>,
        reply: Option<Reply>,
    ) -> PlatformResult<()> {
        let mut state = self
            .mailbox
            .state
            .lock()
            .map_err(|_| PlatformError::InputInjectionFailed)?;
        let session = session
            .or(state.session)
            .ok_or(PlatformError::InputInjectionDisabled)?;
        if self.deadline.expired() {
            return Err(PlatformError::InputInjectionDisabled);
        }
        if events.is_empty() || events.len() > MAILBOX_CAPACITY {
            state.fail(PlatformError::InputInjectionFailed);
            self.deadline.clear();
            self.mailbox.errors.notify_one();
            self.mailbox.wake.notify_one();
            return Err(PlatformError::InputInjectionFailed);
        }
        let event = &events[0];
        let remaining_events = &events[1..];
        let generation = state.generation;
        let result = state.push(PendingInput {
            enqueued_at: Instant::now(),
            generation,
            session,
            display: display.clone(),
            event: event.clone(),
            remaining_events: remaining_events.to_vec(),
            state_epoch,
            reply,
        });
        if state.error.is_some() {
            self.deadline.clear();
            self.mailbox.errors.notify_one();
        }
        self.mailbox.wake.notify_one();
        result
    }
    pub fn release_all(&self) -> PlatformResult<()> {
        let (tx, rx) = mpsc::sync_channel(1);
        {
            let _execution = self
                .mailbox
                .execution
                .lock()
                .map_err(|_| PlatformError::InputInjectionFailed)?;
            let mut state = self
                .mailbox
                .state
                .lock()
                .map_err(|_| PlatformError::InputInjectionFailed)?;
            self.deadline.pause();
            state.invalidate();
            if state.release_replies.len() >= MAILBOX_CAPACITY {
                return Err(PlatformError::InputInjectionFailed);
            }
            state.release_replies.push(tx);
        }
        self.mailbox.wake.notify_one();
        self.wait_reply(rx)
    }
    /// Queue a full release without waiting for the worker.
    ///
    /// `invalidate` already sets `release_pending`, so the worker performs the
    /// native release on its next turn; waiting here only blocked the
    /// coordinator's single-threaded async `select!` behind the worker's
    /// execution lock, which stalled unrelated capture and injection branches.
    /// A native failure still reaches the coordinator through
    /// `error_notification` and `take_error`.
    pub fn release_all_nowait(&self) -> PlatformResult<()> {
        {
            let mut state = self
                .mailbox
                .state
                .lock()
                .map_err(|_| PlatformError::InputInjectionFailed)?;
            self.deadline.pause();
            state.invalidate();
        }
        self.mailbox.wake.notify_one();
        Ok(())
    }
    fn wait_reply(&self, rx: mpsc::Receiver<PlatformResult<()>>) -> PlatformResult<()> {
        rx.recv_timeout(Duration::from_millis(250))
            .unwrap_or_else(|_| {
                self.deadline.clear();
                if let Ok(mut state) = self.mailbox.state.lock() {
                    state.fail(PlatformError::InputInjectionFailed);
                }
                self.mailbox.errors.notify_one();
                self.mailbox.wake.notify_one();
                Err(PlatformError::InputInjectionFailed)
            })
    }
}
impl Drop for MacOSSharingInjector {
    fn drop(&mut self) {
        self.deadline.clear();
        if let Ok(mut state) = self.mailbox.state.lock() {
            state.invalidate();
            state.stopped = true;
        }
        self.mailbox.wake.notify_one();
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

fn run_worker(mailbox: &Mailbox, deadline: &Deadline, native: &mut NativeInjector) {
    let mut last_generation = None;
    let mut last_slow_batch: Option<Instant> = None;
    loop {
        let work = {
            let Ok(mut state) = mailbox.state.lock() else {
                break;
            };
            if state.stopped {
                break;
            }
            if state.expire(deadline) {
                mailbox.errors.notify_one();
            }
            if state.release_pending {
                state.release_pending = false;
                Work::Release(std::mem::take(&mut state.release_replies))
            } else if let Some(input) = state.inputs.pop_front() {
                Work::Batch(input)
            } else {
                // Timeout only services the independent native lease watchdog;
                // input arrival always wakes the worker immediately.
                if mailbox
                    .wake
                    .wait_timeout(state, Duration::from_millis(10))
                    .is_err()
                {
                    break;
                }
                continue;
            }
        };
        let Ok(_execution) = mailbox.execution.lock() else {
            break;
        };
        match work {
            Work::Release(replies) => {
                let result = native.release_all();
                for reply in replies {
                    let _ = reply.try_send(result.clone());
                }
                if let Err(error) = result {
                    if let Ok(mut state) = mailbox.state.lock() {
                        state.fail(error);
                        state.release_pending = false;
                    }
                    deadline.clear();
                    mailbox.errors.notify_one();
                }
            }
            Work::Batch(input) => {
                let current = mailbox
                    .state
                    .lock()
                    .is_ok_and(|state| state.accepts(&input));
                if !current {
                    if let Some(reply) = input.reply {
                        let _ = reply.try_send(Err(PlatformError::InputInjectionDisabled));
                    }
                    continue;
                }
                let first_batch = last_generation != Some(input.generation);
                last_generation = Some(input.generation);
                let debug_enabled = super::timing::enabled();
                let injection_started = debug_enabled.then(Instant::now);
                let result = inject_batch(mailbox, deadline, native, &input, debug_enabled);
                if let Some(injection_started) = injection_started {
                    let injection_time = injection_started.elapsed();
                    let queue_wait = injection_started.saturating_duration_since(input.enqueued_at);
                    let slow = queue_wait >= Duration::from_millis(16)
                        || injection_time >= Duration::from_millis(8);
                    if first_batch
                        || (slow
                            && last_slow_batch
                                .is_none_or(|last| last.elapsed() >= Duration::from_secs(1)))
                    {
                        if slow {
                            last_slow_batch = Some(Instant::now());
                        }
                        super::timing::record!(
                            if first_batch {
                                "inject_first_batch"
                            } else {
                                "inject_slow_batch"
                            },
                            injection_time,
                            format!(
                                "session={:?} epoch={:?} generation={} queue_wait_us={} events={} ok={}",
                                input.session,
                                input.state_epoch,
                                input.generation,
                                queue_wait.as_micros(),
                                input.event_count(),
                                result.is_ok()
                            ),
                        );
                    }
                }
                if let Err(error) = &result {
                    deadline.clear();
                    if let Ok(mut state) = mailbox.state.lock() {
                        state.fail(error.clone());
                    }
                    let _ = native.release_all();
                    mailbox.errors.notify_one();
                }
                if let Some(reply) = input.reply {
                    let _ = reply.try_send(result);
                }
            }
        }
    }
}
// The worker owns mailbox.execution for the entire batch. Enqueue cannot
// interleave native events, while expiry/fault invalidation is checked between
// events so a large batch cannot postpone fail-safe release.
fn inject_batch(
    mailbox: &Mailbox,
    deadline: &Deadline,
    native: &mut NativeInjector,
    input: &PendingInput,
    debug_enabled: bool,
) -> PlatformResult<()> {
    if debug_enabled
        && input
            .events()
            .any(|event| matches!(event, SharedInputEvent::Button { .. }))
    {
        deskfuse_platform::timing::record!(
            "remote_pointer_batch",
            Duration::ZERO,
            format!(
                "display={} session={:?} generation={} queue_wait_us={} events={}",
                input.display.id.0,
                input.session,
                input.generation,
                input.enqueued_at.elapsed().as_micros(),
                input.event_count()
            ),
        );
    }
    let batch_start = debug_enabled.then(Instant::now);
    let mut executed = 0_u64;
    let mut total_lock_time = Duration::ZERO;
    let mut total_inject_time = Duration::ZERO;
    let result = (|| {
        for event in input.events() {
            if deadline.expired() {
                return Err(PlatformError::InputInjectionDisabled);
            }
            {
                let lock_start = debug_enabled.then(Instant::now);
                let mut state = mailbox
                    .state
                    .lock()
                    .map_err(|_| PlatformError::InputInjectionDisabled)?;
                if !state.accepts(input) {
                    return Err(PlatformError::InputInjectionDisabled);
                }
                if debug_enabled {
                    state.metrics.observe_wait(input.enqueued_at.elapsed());
                    if let Some(lock_start) = lock_start {
                        total_lock_time += lock_start.elapsed();
                    }
                }
            }
            let inject_start = debug_enabled.then(Instant::now);
            native.inject(&input.display, event)?;
            if let Some(inject_start) = inject_start {
                total_inject_time += inject_start.elapsed();
            }
            executed += 1;
        }
        Ok(())
    })();
    if debug_enabled
        && result.is_err()
        && (input.display.id.0 == "remote-application"
            || input
                .events()
                .any(|event| matches!(event, SharedInputEvent::Button { .. })))
    {
        deskfuse_platform::timing::record!(
            "remote_pointer_batch_failed",
            Duration::ZERO,
            format!(
                "display={} session={:?} generation={} executed={} error={:?}",
                input.display.id.0, input.session, input.generation, executed, result
            ),
        );
    }
    // One additional bookkeeping lock per batch, outside Quartz posting. Count
    // only completed injections, including a successful prefix before failure.
    if let Ok(mut state) = mailbox.state.lock() {
        state.metrics.counters.executed_events = state
            .metrics
            .counters
            .executed_events
            .saturating_add(executed);
    }
    if let Some(batch_start) = batch_start {
        let batch_time = batch_start.elapsed();
        if batch_time >= Duration::from_millis(8)
            || total_lock_time >= Duration::from_millis(2)
            || total_inject_time >= Duration::from_millis(4)
        {
            super::timing::record!(
                "inject_batch_slow",
                batch_time,
                format!(
                    "session={:?} events={} executed={} lock={}us inject={}us",
                    input.session,
                    input.event_count(),
                    executed,
                    total_lock_time.as_micros(),
                    total_inject_time.as_micros()
                ),
            );
        }
    }
    result
}

struct NativeInjector {
    source: CGEventSource,
    position: CGPoint,
    positioned: bool,
    keys: BTreeSet<u16>,
    buttons: BTreeSet<u8>,
    modifier_keys: BTreeSet<u16>,
    modifiers: u64,
    /// Controller Caps latch last mirrored into IOHIDSystem.
    caps_latch: Option<bool>,
    /// Physical Caps key last posted as an HID aux event.
    caps_hid_down: bool,
    #[cfg(not(test))]
    caps_lock: Option<caps_lock::CapsLock>,
    #[cfg(test)]
    caps_lock_writes: std::cell::RefCell<Vec<bool>>,
    #[cfg(test)]
    caps_key_posts: std::cell::RefCell<Vec<bool>>,
    scroll_residual: (f64, f64),
    /// 已开始但未结束的手势（IOHIDEventType）。捏合和旋转可以同时进行。
    gestures: BTreeSet<i64>,
    /// 相对移动的小数残差。整数部分才发给 Quartz。
    motion_residual: (f64, f64),
    clicks: BTreeMap<u8, (Instant, CGPoint, i64)>,
    // Diagnostics only: monotonic hold duration and drift, never input policy.
    pointer_downs: BTreeMap<u8, (Instant, CGPoint, u64)>,
    /// 上次与真实光标对账的时刻。
    last_reconcile: Instant,
    #[cfg(test)]
    posted: std::cell::RefCell<Vec<CGEvent>>,
    /// 测试可以设置的假光标；生产走系统查询。
    #[cfg(test)]
    fake_cursor: std::cell::RefCell<Option<CGPoint>>,
}
impl NativeInjector {
    fn new() -> PlatformResult<Self> {
        let source = CGEventSource::new(CGEventSourceStateID::Private)
            .map_err(|()| PlatformError::InputInjectionFailed)?;
        // Tag the source, not individual events: a per-event user-data override
        // survives CGEvent copies and prevents scroll processors such as Mos
        // from replacing it with their own recursion marker.
        // SAFETY: source is a live, exclusively initialized Quartz source on
        // this worker; user_data is an opaque integer, not a pointer.
        unsafe {
            CGEventSourceSetUserData(source.as_ptr(), SYNTHETIC_SHARING_EVENT_MARKER);
        }
        Ok(Self {
            source,
            position: CGPoint::new(0.0, 0.0),
            positioned: false,
            keys: BTreeSet::new(),
            buttons: BTreeSet::new(),
            modifier_keys: BTreeSet::new(),
            modifiers: 0,
            caps_latch: None,
            caps_hid_down: false,
            #[cfg(not(test))]
            caps_lock: None,
            #[cfg(test)]
            caps_lock_writes: std::cell::RefCell::new(Vec::new()),
            #[cfg(test)]
            caps_key_posts: std::cell::RefCell::new(Vec::new()),
            scroll_residual: (0.0, 0.0),
            gestures: BTreeSet::new(),
            motion_residual: (0.0, 0.0),
            clicks: BTreeMap::new(),
            pointer_downs: BTreeMap::new(),
            // 首次相对移动就该对账，因此把上次时刻推到间隔之前。
            last_reconcile: Instant::now()
                .checked_sub(CURSOR_RECONCILE_INTERVAL)
                .unwrap_or_else(Instant::now),
            #[cfg(test)]
            posted: std::cell::RefCell::new(Vec::new()),
            #[cfg(test)]
            fake_cursor: std::cell::RefCell::new(None),
        })
    }
    fn post(&self, event: CGEvent) {
        event.set_flags(CGEventFlags::from_bits_retain(self.modifiers));
        // Inject at the HID level, like real pointing hardware and like Deskflow.
        // `input_native.rs` already posts its synthetic MouseMoved at HID; session
        // level posting sits downstream of the window server's HID handling.
        #[cfg(not(test))]
        event.post(CGEventTapLocation::HID);
        #[cfg(test)]
        self.posted.borrow_mut().push(event);
    }
    /// 读系统当前的真实光标位置。空事件源返回的事件带当前光标坐标。
    #[cfg(not(test))]
    fn system_cursor() -> Option<CGPoint> {
        // SAFETY: 空源是合法的默认源；返回的事件由这里负责释放。
        unsafe {
            let event = CGEventCreate(std::ptr::null_mut());
            if event.is_null() {
                return None;
            }
            let location = CGEventGetLocation(event);
            CFRelease(event.cast());
            Some(location)
        }
    }
    /// 让内部位置追上真实光标。macOS 的绝对注入必须自己维护位置：远端只给
    /// 相对步长，落点由 self.position 累加得出。真实光标一旦被系统钳制、被
    /// 别的程序移动，或落点被系统改写，内部基准就会脱节，之后每一步都带着
    /// 这个偏移，表现出来就是指针越走越偏。偏差超过容差就采纳真实光标，
    /// 与上游 Windows 侧注入的 2 像素吸收一致。
    fn reconcile_cursor(&mut self, now: Instant) {
        if now.duration_since(self.last_reconcile) < CURSOR_RECONCILE_INTERVAL {
            return;
        }
        self.last_reconcile = now;
        #[cfg(test)]
        let actual = *self.fake_cursor.borrow();
        #[cfg(not(test))]
        let actual = Self::system_cursor();
        let Some(actual) = actual else {
            return;
        };
        if (actual.x - self.position.x).hypot(actual.y - self.position.y) > CURSOR_DRIFT_TOLERANCE {
            self.position = actual;
        }
    }
    fn post_pointer(&mut self, point: CGPoint, delta_x: f64, delta_y: f64) -> PlatformResult<()> {
        let button = self.buttons.iter().next().copied();
        let kind = match button {
            Some(0) => CGEventType::LeftMouseDragged,
            Some(1) => CGEventType::RightMouseDragged,
            Some(_) => CGEventType::OtherMouseDragged,
            None => CGEventType::MouseMoved,
        };
        let event = CGEvent::new_mouse_event(
            self.source.clone(),
            kind,
            point,
            native_button(button.unwrap_or(0)),
        )
        .map_err(|()| PlatformError::InputInjectionFailed)?;
        if let Some(button) = button {
            event.set_integer_value_field(EventField::MOUSE_EVENT_BUTTON_NUMBER, i64::from(button));
        }
        event.set_double_value_field(EventField::MOUSE_EVENT_DELTA_X, delta_x);
        event.set_double_value_field(EventField::MOUSE_EVENT_DELTA_Y, delta_y);
        for (_, _, moves) in self.pointer_downs.values_mut() {
            *moves = moves.saturating_add(1);
        }
        self.position = point;
        self.positioned = true;
        self.post(event);
        Ok(())
    }
    fn inject(
        &mut self,
        display: &DisplayDescriptor,
        event: &SharedInputEvent,
    ) -> PlatformResult<()> {
        let inject_start = Instant::now();
        event
            .validate()
            .map_err(|_| PlatformError::InputInjectionFailed)?;
        match event {
            SharedInputEvent::Motion { x, y } => {
                if !display.contains(*x, *y)
                    || !display.frame_x.is_finite()
                    || !display.frame_y.is_finite()
                {
                    return Err(PlatformError::InputInjectionFailed);
                }
                let point = CGPoint::new(display.frame_x + x, display.frame_y + y);
                // Both remote-application button packets and hybrid keyboard/mouse
                // sharing Transition packets include a position anchor before button-up.
                // An unchanged anchor must not become a zero-displacement drag:
                // only an actual position change should emit MouseDragged.
                if self.positioned
                    && !self.buttons.is_empty()
                    && point.x == self.position.x
                    && point.y == self.position.y
                {
                    return Ok(());
                }
                let delta_x = if self.positioned {
                    point.x - self.position.x
                } else {
                    0.0
                };
                let delta_y = if self.positioned {
                    point.y - self.position.y
                } else {
                    0.0
                };
                self.post_pointer(point, delta_x, delta_y)?;
            }
            SharedInputEvent::RelativeMotion { dx, dy } => {
                // 绝对 Enter 会先定位。未定位时不能把光标打到原点。
                if !self.positioned {
                    return Err(PlatformError::InputInjectionFailed);
                }
                // 相对步长要从真实光标累加，否则外部移动会让指针持续偏移。
                self.reconcile_cursor(inject_start);
                let total_x = self.motion_residual.0 + dx;
                let total_y = self.motion_residual.1 + dy;
                let step_x = total_x.trunc();
                let step_y = total_y.trunc();
                let saved = self.motion_residual;
                self.motion_residual = (total_x - step_x, total_y - step_y);
                if step_x != 0.0 || step_y != 0.0 {
                    let point = CGPoint::new(self.position.x + step_x, self.position.y + step_y);
                    if let Err(error) = self.post_pointer(point, step_x, step_y) {
                        self.motion_residual = saved;
                        return Err(error);
                    }
                }
            }
            SharedInputEvent::Button { button, pressed } => {
                if !self.positioned {
                    return Err(PlatformError::InputInjectionFailed);
                }

                let count = if *pressed {
                    let now = Instant::now();
                    let count = self
                        .clicks
                        .get(button)
                        .filter(|(last, point, _)| {
                            now.duration_since(*last) <= Duration::from_millis(500)
                                && (point.x - self.position.x).hypot(point.y - self.position.y)
                                    <= 4.0
                        })
                        .map_or(1, |(_, _, count)| count + 1);
                    self.clicks.insert(*button, (now, self.position, count));
                    count
                } else {
                    self.clicks.get(button).map_or(1, |(_, _, count)| *count)
                };
                self.post_button(*button, *pressed, count)?;
                let previous = self.pointer_downs.get(button);
                deskfuse_platform::timing::record!(
                    "remote_pointer_post",
                    Duration::ZERO,
                    format!(
                        "display={} kind={} button={} count={} x={} y={} flags={} was_pressed={} hold_us={} drift={} dragged_events={} delivery_ack=false",
                        display.id.0,
                        if *pressed { "down" } else { "up" },
                        button,
                        count,
                        self.position.x,
                        self.position.y,
                        self.modifiers,
                        self.buttons.contains(button),
                        previous.map_or(0, |(at, _, _)| at.elapsed().as_micros()),
                        previous.map_or(0.0, |(_, p, _)| (p.x - self.position.x)
                            .hypot(p.y - self.position.y)),
                        previous.map_or(0, |(_, _, moves)| *moves)
                    ),
                );
                if *pressed {
                    self.pointer_downs
                        .insert(*button, (Instant::now(), self.position, 0));
                } else {
                    self.pointer_downs.remove(button);
                }
                if *pressed {
                    self.buttons.insert(*button);
                } else {
                    self.buttons.remove(button);
                }
            }
            SharedInputEvent::Key {
                code,
                pressed,
                modifiers,
                repeat,
            } => {
                let caps_event = *code == CAPS_LOCK_KEYCODE;
                self.set_modifiers(*modifiers, caps_event.then_some(*code))?;
                if caps_event {
                    self.post_caps_key(*pressed);
                }
                self.sync_caps_lock(*modifiers);

                let event = CGEvent::new_keyboard_event(self.source.clone(), *code, *pressed)
                    .map_err(|()| PlatformError::InputInjectionFailed)?;
                if caps_event {
                    event.set_type(CGEventType::FlagsChanged);
                }
                event.set_integer_value_field(
                    EventField::KEYBOARD_EVENT_AUTOREPEAT,
                    i64::from(*repeat),
                );
                self.post(event);
                if !caps_event {
                    if *pressed {
                        self.keys.insert(*code);
                    } else {
                        self.keys.remove(code);
                    }
                }
            }
            SharedInputEvent::Modifiers { modifiers } => {
                self.set_modifiers(*modifiers, None)?;
                self.sync_caps_lock(*modifiers);
            }
            SharedInputEvent::Scroll { dx, dy, phase } => {
                // Point-delta fields are integers, while fixed-point fields
                // preserve 16.16 fractions. Carry fractional points for clients
                // which only consume the integer fields instead of losing them.
                let total_x = self.scroll_residual.0 + dx;
                let total_y = self.scroll_residual.1 + dy;
                let point_x = total_x.round() as i32;
                let point_y = total_y.round() as i32;
                self.scroll_residual = (total_x - f64::from(point_x), total_y - f64::from(point_y));
                let event = CGEvent::new_scroll_event(
                    self.source.clone(),
                    ScrollEventUnit::PIXEL,
                    2,
                    point_y,
                    point_x,
                    0,
                )
                .map_err(|()| PlatformError::InputInjectionFailed)?;
                if self.positioned {
                    // SAFETY: event is a live owned Quartz event. Position was
                    // validated by the preceding motion/entry on this worker.
                    // Scroll targets the controlled pointer, not the receiver's
                    // physical cursor position sampled when the event is made.
                    unsafe {
                        CGEventSetLocation(event.as_ptr(), self.position);
                    }
                }
                event.set_integer_value_field(EventField::SCROLL_WHEEL_EVENT_IS_CONTINUOUS, 1);
                event.set_integer_value_field(
                    EventField::SCROLL_WHEEL_EVENT_POINT_DELTA_AXIS_1,
                    i64::from(point_y),
                );
                event.set_integer_value_field(
                    EventField::SCROLL_WHEEL_EVENT_POINT_DELTA_AXIS_2,
                    i64::from(point_x),
                );
                event.set_double_value_field(
                    EventField::SCROLL_WHEEL_EVENT_FIXED_POINT_DELTA_AXIS_1,
                    *dy,
                );
                event.set_double_value_field(
                    EventField::SCROLL_WHEEL_EVENT_FIXED_POINT_DELTA_AXIS_2,
                    *dx,
                );
                event.set_integer_value_field(gesture::SCROLL_PHASE, i64::from(phase.scroll));
                event.set_integer_value_field(gesture::MOMENTUM_PHASE, i64::from(phase.momentum));
                self.post(event);
            }
            SharedInputEvent::Magnify {
                phase,
                magnification,
            } => self.post_gesture(
                gesture::HID_ZOOM,
                Some(*phase),
                Some((gesture::ZOOM_VALUE, *magnification)),
            )?,
            SharedInputEvent::Rotate { phase, degrees } => self.post_gesture(
                gesture::HID_ROTATION,
                Some(*phase),
                Some((gesture::ROTATION_VALUE, *degrees)),
            )?,
            SharedInputEvent::SmartMagnify => {
                self.post_gesture(gesture::HID_SMART_MAGNIFY, None, None)?
            }
        }
        let inject_time = inject_start.elapsed();
        let inject_micros = u64::try_from(inject_time.as_micros()).unwrap_or(u64::MAX);
        if inject_time >= Duration::from_micros(500) {
            super::timing::record!(
                "inject_single_slow",
                inject_time,
                format!("event={:?}", event),
            );
        }
        // 慢注入计数和阶段均值各记一份：均值会把少数几次长卡顿摊平到看不见。
        deskfuse_core::note_injection_duration(inject_micros);
        deskfuse_core::record_input_stage(deskfuse_core::InputStage::Inject, inject_micros);
        Ok(())
    }
    fn post_gesture(
        &mut self,
        hid_type: i64,
        phase: Option<GesturePhase>,
        value: Option<(u32, f64)>,
    ) -> PlatformResult<()> {
        let event =
            CGEvent::new(self.source.clone()).map_err(|()| PlatformError::InputInjectionFailed)?;
        // SAFETY: event is a live owned Quartz event; 29 is NSEventTypeGesture.
        // 手势和滚轮一样落在受控指针所在的窗口上。
        unsafe {
            CGEventSetType(event.as_ptr(), gesture::EVENT_TYPE);
            if self.positioned {
                CGEventSetLocation(event.as_ptr(), self.position);
            }
        }
        event.set_integer_value_field(gesture::HID_TYPE, hid_type);
        if let Some((field, value)) = value {
            event.set_double_value_field(field, value);
        }
        if let Some(phase) = phase {
            event.set_integer_value_field(gesture::PHASE, gesture::phase_to_raw(phase));
            if matches!(phase, GesturePhase::Began | GesturePhase::Changed) {
                self.gestures.insert(hid_type);
            } else {
                self.gestures.remove(&hid_type);
            }
        }
        self.post(event);
        Ok(())
    }
    fn post_button(&self, button: u8, pressed: bool, count: i64) -> PlatformResult<()> {
        let event = CGEvent::new_mouse_event(
            self.source.clone(),
            button_type(button, pressed),
            self.position,
            native_button(button),
        )
        .map_err(|()| PlatformError::InputInjectionFailed)?;
        event.set_integer_value_field(EventField::MOUSE_EVENT_BUTTON_NUMBER, i64::from(button));
        event.set_integer_value_field(EventField::MOUSE_EVENT_CLICK_STATE, count);
        self.post(event);
        Ok(())
    }
    fn set_modifiers(&mut self, flags: u64, event_key: Option<u16>) -> PlatformResult<()> {
        let target = modifier_keycodes(flags);
        let changes = self
            .modifier_keys
            .symmetric_difference(&target)
            .copied()
            .filter(|code| Some(*code) != event_key)
            .collect::<Vec<_>>();
        self.modifiers = flags;
        for code in changes {
            let down = target.contains(&code);
            let event = CGEvent::new_keyboard_event(self.source.clone(), code, down)
                .map_err(|()| PlatformError::InputInjectionFailed)?;
            event.set_type(CGEventType::FlagsChanged);
            self.post(event);
            if down {
                self.modifier_keys.insert(code);
            } else {
                self.modifier_keys.remove(&code);
            }
        }
        // The caller posts this key's physical event. Keep its state in sync
        // so a subsequent flags snapshot cannot replay the same transition.
        if let Some(code) = event_key {
            if target.contains(&code) {
                self.modifier_keys.insert(code);
            } else {
                self.modifier_keys.remove(&code);
            }
        }
        Ok(())
    }
    #[cfg(not(test))]
    fn ensure_caps_lock(&mut self) -> bool {
        if self.caps_lock.is_none() {
            self.caps_lock = caps_lock::CapsLock::open();
        }
        self.caps_lock.is_some()
    }
    fn post_caps_key(&mut self, down: bool) {
        if self.caps_hid_down == down {
            return;
        }
        self.caps_hid_down = down;
        #[cfg(not(test))]
        {
            if !self.ensure_caps_lock()
                || !self
                    .caps_lock
                    .as_ref()
                    .is_some_and(|lock| lock.post_key(down))
            {
                deskfuse_platform::timing::record(
                    "caps_lock_key_failed",
                    Duration::ZERO,
                    format!("down={down}"),
                );
            }
        }
        #[cfg(test)]
        self.caps_key_posts.borrow_mut().push(down);
    }
    fn sync_caps_lock(&mut self, flags: u64) {
        let latched = flags & CGEventFlags::CGEventFlagAlphaShift.bits() != 0;
        if self.caps_latch == Some(latched) {
            return;
        }
        #[cfg(not(test))]
        {
            if self.ensure_caps_lock()
                && self
                    .caps_lock
                    .as_ref()
                    .is_some_and(|lock| lock.set(latched))
            {
                self.caps_latch = Some(latched);
            } else {
                deskfuse_platform::timing::record(
                    "caps_lock_sync_failed",
                    Duration::ZERO,
                    format!("latched={latched}"),
                );
            }
        }
        #[cfg(test)]
        {
            self.caps_latch = Some(latched);
            self.caps_lock_writes.borrow_mut().push(latched);
        }
    }
    fn release_all(&mut self) -> PlatformResult<()> {
        let mut error = None;
        for code in self.keys.iter().copied().collect::<Vec<_>>() {
            match CGEvent::new_keyboard_event(self.source.clone(), code, false) {
                Ok(event) => {
                    self.post(event);
                    self.keys.remove(&code);
                }
                Err(()) => error = Some(PlatformError::InputInjectionFailed),
            }
        }
        for button in self.buttons.iter().copied().collect::<Vec<_>>() {
            if let Some((at, _, moves)) = self.pointer_downs.remove(&button) {
                deskfuse_platform::timing::record!(
                    "remote_pointer_forced_release",
                    Duration::ZERO,
                    format!(
                        "button={button} hold_us={} dragged_events={moves}",
                        at.elapsed().as_micros()
                    ),
                );
            }
            if let Err(e) = self.post_button(button, false, 1) {
                error = Some(e);
            } else {
                self.buttons.remove(&button);
            }
        }
        if let Err(e) = self.set_modifiers(0, None) {
            error = Some(e);
        }
        self.clicks.clear();
        self.pointer_downs.clear();
        if self.caps_hid_down {
            self.post_caps_key(false);
        }
        // 控制中断时应用仍停在缩放/旋转中，补发取消让它收尾。
        for hid_type in std::mem::take(&mut self.gestures) {
            if let Err(e) = self.post_gesture(hid_type, Some(GesturePhase::Cancelled), None) {
                error = Some(e);
            }
        }
        // The receiver keeps its latch; the next controller re-syncs it.
        self.caps_latch = None;
        self.scroll_residual = (0.0, 0.0);
        self.motion_residual = (0.0, 0.0);
        self.positioned = false;
        error.map_or(Ok(()), Err)
    }
}
impl Drop for NativeInjector {
    fn drop(&mut self) {
        let _ = self.release_all();
    }
}
fn native_button(button: u8) -> CGMouseButton {
    match button {
        0 => CGMouseButton::Left,
        1 => CGMouseButton::Right,
        _ => CGMouseButton::Center,
    }
}
fn button_type(button: u8, pressed: bool) -> CGEventType {
    match (button, pressed) {
        (0, true) => CGEventType::LeftMouseDown,
        (0, false) => CGEventType::LeftMouseUp,
        (1, true) => CGEventType::RightMouseDown,
        (1, false) => CGEventType::RightMouseUp,
        (_, true) => CGEventType::OtherMouseDown,
        (_, false) => CGEventType::OtherMouseUp,
    }
}
/// Preserve left/right hardware modifier bits when Quartz supplies them. A
/// platform-independent aggregate flag falls back to the left-hand modifier.
pub(super) fn modifier_keycodes(flags: u64) -> BTreeSet<u16> {
    let mut keys = BTreeSet::new();
    for (aggregate, left_bit, right_bit, left_code, right_code) in [
        (1 << 17, 0x2, 0x4, 56, 60),
        (1 << 18, 0x1, 0x2000, 59, 62),
        (1 << 19, 0x20, 0x40, 58, 61),
        (1 << 20, 0x8, 0x10, 55, 54),
    ] {
        if flags & aggregate != 0 {
            if flags & left_bit != 0 || flags & (left_bit | right_bit) == 0 {
                keys.insert(left_code);
            }
            if flags & right_bit != 0 {
                keys.insert(right_code);
            }
        }
    }
    if flags & ((1 << 16) | CAPS_LOCK_STATELESS_FLAGS) != 0 {
        keys.insert(CAPS_LOCK_KEYCODE);
    }
    if flags & (1 << 23) != 0 {
        keys.insert(63);
    }
    keys
}

impl deskfuse_platform::SharedInputInjector for MacOSSharingInjector {
    fn arm_session(&self, session: InputSessionId, duration: Duration) -> bool {
        MacOSSharingInjector::arm_session(self, session, duration)
    }
    fn renew_deadline(&self, duration: Duration) -> bool {
        MacOSSharingInjector::renew_deadline(self, duration)
    }
    fn lease_expired(&self) -> bool {
        MacOSSharingInjector::lease_expired(self)
    }
    fn enqueue_batch(
        &self,
        session: InputSessionId,
        display: &DisplayDescriptor,
        state_epoch: u64,
        events: &[SharedInputEvent],
    ) -> PlatformResult<()> {
        MacOSSharingInjector::enqueue_batch(self, session, display, state_epoch, events)
    }
    fn error_notification(&self) -> Arc<Notify> {
        MacOSSharingInjector::error_notification(self)
    }
    fn take_error(&self) -> Option<PlatformError> {
        MacOSSharingInjector::take_error(self)
    }
    fn release_all(&self) -> PlatformResult<()> {
        MacOSSharingInjector::release_all(self)
    }
    fn release_all_nowait(&self) -> PlatformResult<()> {
        MacOSSharingInjector::release_all_nowait(self)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn pending(state: &MailboxState, event: SharedInputEvent) -> PendingInput {
        PendingInput {
            enqueued_at: Instant::now(),
            generation: state.generation,
            session: state.session.unwrap(),
            display: display(),
            event,
            remaining_events: vec![],
            state_epoch: None,
            reply: None,
        }
    }
    fn armed_mailbox() -> MailboxState {
        MailboxState {
            session: Some(InputSessionId::new()),
            ..Default::default()
        }
    }
    fn batch(state: &MailboxState, epoch: u64, events: Vec<SharedInputEvent>) -> PendingInput {
        let mut input = pending(state, events[0].clone());
        input.remaining_events = events[1..].to_vec();
        input.state_epoch = Some(epoch);
        input
    }
    #[test]
    fn diagnostics_use_bounded_recent_waits_and_lifetime_counts() {
        let mut metrics = InjectionMetrics::default();
        for value in 1..=100 {
            metrics.observe_wait(Duration::from_micros(value));
        }
        metrics.accepted(3, 2);
        let snapshot = metrics.snapshot();
        assert_eq!(snapshot.enqueued_batches, 1);
        assert_eq!(snapshot.enqueued_events, 3);
        assert_eq!(snapshot.coalesced_events, 2);
        assert_eq!(snapshot.executed_events, 0);
        assert_eq!(snapshot.queue_wait_p95_us, 95);
        assert_eq!(snapshot.queue_wait_p99_us, 99);
        assert_eq!(snapshot.queue_wait_max_us, 100);
        for _ in 0..WAIT_SAMPLE_CAPACITY {
            metrics.observe_wait(Duration::from_micros(7));
        }
        let snapshot = metrics.snapshot();
        assert_eq!(snapshot.queue_wait_samples, 612);
        assert_eq!(snapshot.queue_wait_recent_samples, 512);
        assert_eq!(snapshot.queue_wait_max_us, 100);
        assert_eq!(snapshot.queue_wait_p95_us, 7);
        assert_eq!(snapshot.queue_wait_p99_us, 7);
    }
    #[test]
    fn batch_motion_coalescing_respects_epoch_and_state_boundaries() {
        let mut state = armed_mailbox();
        let motion = |x| SharedInputEvent::Motion { x, y: 1.0 };
        state.push(batch(&state, 1, vec![motion(1.0)])).unwrap();
        state
            .push(batch(&state, 1, vec![motion(2.0), motion(3.0)]))
            .unwrap();
        assert_eq!(state.inputs.len(), 1);
        assert!(matches!(
            state.inputs[0].event,
            SharedInputEvent::Motion { x: 3.0, .. }
        ));
        state.push(batch(&state, 2, vec![motion(4.0)])).unwrap();
        state
            .push(batch(
                &state,
                2,
                vec![
                    motion(5.0),
                    SharedInputEvent::Button {
                        button: 0,
                        pressed: true,
                    },
                ],
            ))
            .unwrap();
        state.push(batch(&state, 2, vec![motion(6.0)])).unwrap();
        assert_eq!(state.inputs.len(), 4);
        assert_eq!(state.inputs[2].event_count(), 2);
        assert!(!state.inputs[2].pure_motion());
        let counters = state.metrics.snapshot();
        assert_eq!(counters.enqueued_batches, 5);
        assert_eq!(counters.enqueued_events, 7);
        assert_eq!(counters.coalesced_events, 2);
        assert_eq!(counters.executed_events, 0);
    }
    #[test]
    fn invalid_batch_never_commits_valid_anchor_prefix() {
        let mut state = armed_mailbox();
        let input = batch(
            &state,
            1,
            vec![
                SharedInputEvent::Motion { x: 1.0, y: 1.0 },
                SharedInputEvent::Motion {
                    x: f64::NAN,
                    y: 1.0,
                },
            ],
        );
        assert!(state.push(input).is_err());
        assert!(state.inputs.is_empty());
        assert!(state.release_pending);
        assert!(state.session.is_none());
    }
    #[test]
    fn batch_capacity_counts_events_and_fails_without_partial_commit() {
        let mut state = armed_mailbox();
        for _ in 0..MAILBOX_CAPACITY - 1 {
            state
                .push(pending(&state, SharedInputEvent::scroll(0.0, 1.0)))
                .unwrap();
        }
        let input = batch(
            &state,
            1,
            vec![
                SharedInputEvent::Motion { x: 1.0, y: 1.0 },
                SharedInputEvent::Button {
                    button: 0,
                    pressed: true,
                },
            ],
        );
        assert!(state.push(input).is_err());
        assert!(state.inputs.is_empty());
        assert!(state.release_pending);
        assert_eq!(state.error, Some(PlatformError::InputInjectionFailed));
    }
    #[test]
    fn batch_anchor_down_drag_posts_in_order_and_release_rejects_popped_batch() {
        // Quartz event creation can block under WindowServer load. This test
        // checks ordering and explicit revocation; TTL has separate tests.
        let mut native = NativeInjector::new().unwrap();
        let mailbox = Mailbox::default();
        let deadline = Deadline::new();
        let mut state = armed_mailbox();
        let session = state.session.unwrap();
        assert!(deadline.arm(session, Duration::from_secs(1)));
        deadline
            .until
            .store(u64::MAX, std::sync::atomic::Ordering::Release);
        state
            .push(batch(
                &state,
                1,
                vec![
                    SharedInputEvent::Motion { x: 1.0, y: 1.0 },
                    SharedInputEvent::Button {
                        button: 0,
                        pressed: true,
                    },
                ],
            ))
            .unwrap();
        state
            .push(batch(
                &state,
                1,
                vec![SharedInputEvent::Motion { x: 2.0, y: 2.0 }],
            ))
            .unwrap();
        let first = state.inputs.pop_front().unwrap();
        let drag = state.inputs.pop_front().unwrap();
        *mailbox.state.lock().unwrap() = state;
        {
            let _execution = mailbox.execution.lock().unwrap();
            inject_batch(&mailbox, &deadline, &mut native, &first, true).unwrap();
            inject_batch(&mailbox, &deadline, &mut native, &drag, true).unwrap();
        }
        {
            let state = mailbox.state.lock().unwrap();
            assert_eq!(state.metrics.counters.executed_events, 3);
            assert_eq!(state.metrics.counters.queue_wait_samples, 3);
        }
        let kinds: Vec<_> = native
            .posted
            .borrow()
            .iter()
            .map(|event| event.get_type() as u32)
            .collect();
        assert_eq!(
            kinds,
            vec![
                CGEventType::MouseMoved as u32,
                CGEventType::LeftMouseDown as u32,
                CGEventType::LeftMouseDragged as u32
            ]
        );
        {
            let _execution = mailbox.execution.lock().unwrap();
            mailbox.state.lock().unwrap().invalidate();
            native.release_all().unwrap();
            let count = native.posted.borrow().len();
            assert!(inject_batch(&mailbox, &deadline, &mut native, &first, true).is_err());
            assert_eq!(native.posted.borrow().len(), count);
            assert!(native.buttons.is_empty());
        }
    }
    #[test]
    fn mailbox_coalesces_motion_but_preserves_button_and_scroll_boundaries() {
        let mut state = armed_mailbox();
        for x in 0..10_000 {
            state
                .push(pending(
                    &state,
                    SharedInputEvent::Motion {
                        x: x as f64,
                        y: 0.0,
                    },
                ))
                .unwrap();
        }
        assert_eq!(state.inputs.len(), 1);
        state
            .push(pending(
                &state,
                SharedInputEvent::Button {
                    button: 0,
                    pressed: true,
                },
            ))
            .unwrap();
        state
            .push(pending(&state, SharedInputEvent::Motion { x: 3.0, y: 1.0 }))
            .unwrap();
        state
            .push(pending(&state, SharedInputEvent::scroll(0.0, 1.0)))
            .unwrap();
        state
            .push(pending(&state, SharedInputEvent::Motion { x: 4.0, y: 1.0 }))
            .unwrap();
        assert_eq!(state.inputs.len(), 5);
        assert_eq!(
            state.inputs[0].event,
            SharedInputEvent::Motion { x: 9999.0, y: 0.0 }
        );
        assert!(matches!(
            state.inputs[1].event,
            SharedInputEvent::Button { pressed: true, .. }
        ));
        assert!(matches!(
            state.inputs[3].event,
            SharedInputEvent::Scroll { .. }
        ));
    }
    #[test]
    fn mailbox_does_not_coalesce_display_or_completion_boundaries() {
        let mut state = armed_mailbox();
        let motion = SharedInputEvent::Motion { x: 1.0, y: 2.0 };
        state.push(pending(&state, motion.clone())).unwrap();
        let mut other = pending(&state, motion.clone());
        other.display.id = "other".into();
        state.push(other).unwrap();
        let (tx, _rx) = mpsc::sync_channel(1);
        let mut synchronous = pending(&state, motion.clone());
        synchronous.reply = Some(tx);
        state.push(synchronous).unwrap();
        state.push(pending(&state, motion)).unwrap();
        assert_eq!(state.inputs.len(), 4);
    }
    #[test]
    fn same_session_rearm_rejects_popped_work_and_cancels_queued_work() {
        let mut state = armed_mailbox();
        let session = state.session;
        let popped = pending(&state, SharedInputEvent::Motion { x: 1.0, y: 2.0 });
        let (tx, rx) = mpsc::sync_channel(1);
        let mut queued = pending(
            &state,
            SharedInputEvent::Button {
                button: 0,
                pressed: true,
            },
        );
        queued.reply = Some(tx);
        state.push(queued).unwrap();
        state.invalidate();
        state.session = session;
        assert!(!state.accepts(&popped));
        assert!(state.inputs.is_empty());
        assert!(state.release_pending);
        assert_eq!(
            rx.try_recv().unwrap(),
            Err(PlatformError::InputInjectionDisabled)
        );
        assert!(state.accepts(&pending(
            &state,
            SharedInputEvent::Motion { x: 2.0, y: 3.0 }
        )));
    }
    #[test]
    fn mailbox_overflow_releases_state_instead_of_dropping_input_edges() {
        let mut state = armed_mailbox();
        for _ in 0..MAILBOX_CAPACITY {
            state
                .push(pending(&state, SharedInputEvent::scroll(1.0, 0.0)))
                .unwrap();
        }
        let old = pending(
            &state,
            SharedInputEvent::Button {
                button: 0,
                pressed: false,
            },
        );
        let extra = pending(
            &state,
            SharedInputEvent::Button {
                button: 0,
                pressed: false,
            },
        );
        assert_eq!(state.push(extra), Err(PlatformError::InputInjectionFailed));
        assert!(state.inputs.is_empty());
        assert_eq!(state.session, None);
        assert_eq!(state.error, Some(PlatformError::InputInjectionFailed));
        assert!(state.release_pending);
        assert!(!state.accepts(&old));
    }
    #[test]
    fn lease_expiry_clears_mailbox_and_retires_session_before_rearm() {
        let mut state = armed_mailbox();
        let session = state.session.unwrap();
        let deadline = Deadline::new();
        assert!(deadline.arm(session, Duration::from_millis(1500)));
        let popped = pending(&state, SharedInputEvent::Motion { x: 1.0, y: 2.0 });
        state
            .push(pending(
                &state,
                SharedInputEvent::Button {
                    button: 0,
                    pressed: true,
                },
            ))
            .unwrap();
        deadline
            .until
            .store(0, std::sync::atomic::Ordering::Release);
        assert!(state.expire(&deadline));
        assert!(!state.expire(&deadline));
        assert!(state.inputs.is_empty());
        assert!(!state.accepts(&popped));
        assert!(state.release_pending);
        assert!(!deadline.arm(session, Duration::from_millis(1500)));
        assert!(!deadline.renew(Duration::from_millis(1500)));
    }
    #[test]
    fn fault_retains_first_cause_and_rejects_input_until_explicit_rearm() {
        let mut state = armed_mailbox();
        let old = pending(&state, SharedInputEvent::Motion { x: 1.0, y: 2.0 });
        state.fail(PlatformError::InputPermissionRequired);
        state.fail(PlatformError::InputInjectionFailed);
        assert_eq!(
            state.error.take(),
            Some(PlatformError::InputPermissionRequired)
        );
        assert!(!state.accepts(&old));
        assert!(state.release_pending);
    }
    #[test]
    fn modifier_sides_and_aggregate_fallback() {
        assert_eq!(modifier_keycodes((1 << 17) | 4), BTreeSet::from([60]));
        assert_eq!(
            modifier_keycodes((1 << 18) | (1 << 20)),
            BTreeSet::from([55, 59])
        );
        assert!(modifier_keycodes(0).is_empty());
    }
    #[test]
    fn native_modifier_pairs_release_one_side_without_releasing_the_other() {
        for (aggregate, left_bit, right_bit, left, right) in [
            (1 << 17, 0x2, 0x4, 56, 60),
            (1 << 18, 0x1, 0x2000, 59, 62),
            (1 << 19, 0x20, 0x40, 58, 61),
            (1 << 20, 0x8, 0x10, 55, 54),
        ] {
            let mut n = NativeInjector::new().unwrap();
            let d = display();
            let both = aggregate | left_bit | right_bit;
            n.inject(&d, &SharedInputEvent::Modifiers { modifiers: both })
                .unwrap();
            n.inject(&d, &SharedInputEvent::Modifiers { modifiers: both })
                .unwrap();
            assert_eq!(n.posted.borrow().len(), 2);
            let remaining = aggregate | right_bit;
            n.inject(
                &d,
                &SharedInputEvent::Modifiers {
                    modifiers: remaining,
                },
            )
            .unwrap();
            n.inject(&d, &SharedInputEvent::Modifiers { modifiers: 0 })
                .unwrap();
            let events = n.posted.borrow();
            assert_eq!(events.len(), 4);
            assert!(
                events
                    .iter()
                    .all(|event| event.get_type() as u32 == CGEventType::FlagsChanged as u32)
            );
            let downs: BTreeSet<_> = events[..2]
                .iter()
                .map(|event| event.get_integer_value_field(EventField::KEYBOARD_EVENT_KEYCODE))
                .collect();
            assert_eq!(downs, BTreeSet::from([left, right]));
            assert_eq!(
                events[2].get_integer_value_field(EventField::KEYBOARD_EVENT_KEYCODE),
                left
            );
            assert_eq!(events[2].get_flags().bits(), remaining);
            assert_eq!(
                events[3].get_integer_value_field(EventField::KEYBOARD_EVENT_KEYCODE),
                right
            );
            assert!(events[3].get_flags().is_empty());
            assert!(n.modifier_keys.is_empty());
        }
    }
    #[test]
    fn native_fn_globe_press_and_release_keep_their_native_key_identity() {
        let mut n = NativeInjector::new().unwrap();
        let flags = 1 << 23;
        for modifiers in [flags, flags, 0] {
            n.inject(&display(), &SharedInputEvent::Modifiers { modifiers })
                .unwrap();
        }
        let events = n.posted.borrow();
        assert_eq!(events.len(), 2);
        for event in events.iter() {
            assert_eq!(event.get_type() as u32, CGEventType::FlagsChanged as u32);
            assert_eq!(
                event.get_integer_value_field(EventField::KEYBOARD_EVENT_KEYCODE),
                63
            );
        }
        assert_eq!(events[0].get_flags().bits(), flags);
        assert!(events[1].get_flags().is_empty());
    }
    #[test]
    fn caps_physical_flags_are_independent_of_the_uppercase_latch() {
        for flags in [0x80, 1 << 24, 1 << 16, CAPS_LOCK_STATELESS_FLAGS] {
            assert_eq!(
                modifier_keycodes(flags),
                BTreeSet::from([CAPS_LOCK_KEYCODE])
            );
        }
    }
    #[test]
    fn native_caps_short_presses_and_latched_releases_are_posted_once() {
        let mut n = NativeInjector::new().unwrap();
        let d = display();
        let alpha_shift = 1 << 16;
        let command = (1 << 20) | 0x10;
        n.inject(&d, &SharedInputEvent::Modifiers { modifiers: command })
            .unwrap();
        n.posted.borrow_mut().clear();
        for flags in [
            0x80,
            0,
            1 << 24,
            0,
            CAPS_LOCK_STATELESS_FLAGS,
            CAPS_LOCK_STATELESS_FLAGS | alpha_shift,
            alpha_shift,
            alpha_shift,
        ] {
            let before = n.posted.borrow().len();
            let modifiers = flags | command;
            n.inject(
                &d,
                &SharedInputEvent::Key {
                    code: CAPS_LOCK_KEYCODE,
                    pressed: flags & CAPS_LOCK_STATELESS_FLAGS != 0,
                    modifiers,
                    repeat: false,
                },
            )
            .unwrap();
            n.inject(&d, &SharedInputEvent::Modifiers { modifiers })
                .unwrap();
            let events = n.posted.borrow();
            assert_eq!(events.len(), before + 1, "Caps must not be duplicated");
            let event = events.last().unwrap();
            assert_eq!(event.get_type() as u32, CGEventType::FlagsChanged as u32);
            assert_eq!(
                event.get_integer_value_field(EventField::KEYBOARD_EVENT_KEYCODE),
                i64::from(CAPS_LOCK_KEYCODE)
            );
            assert_eq!(event.get_flags().bits(), modifiers);
            assert_eq!(
                event.get_integer_value_field(EventField::EVENT_SOURCE_USER_DATA),
                SYNTHETIC_SHARING_EVENT_MARKER
            );
            assert!(!n.keys.contains(&CAPS_LOCK_KEYCODE));
        }
        let before = n.posted.borrow().len();
        n.release_all().unwrap();
        let events = n.posted.borrow();
        let releases = &events[before..];
        assert_eq!(releases.len(), 2);
        assert!(releases.iter().all(|event| {
            event.get_type() as u32 == CGEventType::FlagsChanged as u32
                && event.get_flags().is_empty()
        }));
        assert!(n.modifier_keys.is_empty());
    }
    #[test]
    fn controller_caps_latch_is_mirrored_into_the_system_lock() {
        let mut n = NativeInjector::new().unwrap();
        let d = display();
        let alpha_shift = 1 << 16;
        for (pressed, modifiers) in [
            (true, CAPS_LOCK_STATELESS_FLAGS | alpha_shift),
            (false, alpha_shift),
        ] {
            n.inject(
                &d,
                &SharedInputEvent::Key {
                    code: CAPS_LOCK_KEYCODE,
                    pressed,
                    modifiers,
                    repeat: false,
                },
            )
            .unwrap();
        }
        n.inject(&d, &SharedInputEvent::Modifiers { modifiers: 0 })
            .unwrap();
        n.release_all().unwrap();
        // A new session re-syncs even when the latch matches the last one.
        n.inject(&d, &SharedInputEvent::Modifiers { modifiers: 0 })
            .unwrap();
        assert_eq!(*n.caps_lock_writes.borrow(), [true, false, false]);
    }
    #[test]
    fn physical_caps_press_posts_one_hid_aux_edge_even_when_the_latch_is_unchanged() {
        let mut n = NativeInjector::new().unwrap();
        let d = display();
        let alpha_shift = 1 << 16;
        for (pressed, modifiers) in [
            (true, CAPS_LOCK_STATELESS_FLAGS),
            (true, CAPS_LOCK_STATELESS_FLAGS),
            (false, 0),
            (false, 0),
            (true, CAPS_LOCK_STATELESS_FLAGS | alpha_shift),
            (false, alpha_shift),
        ] {
            n.inject(
                &d,
                &SharedInputEvent::Key {
                    code: CAPS_LOCK_KEYCODE,
                    pressed,
                    modifiers,
                    repeat: false,
                },
            )
            .unwrap();
        }
        n.release_all().unwrap();
        assert_eq!(*n.caps_key_posts.borrow(), [true, false, true, false]);
    }
    #[test]
    fn release_all_releases_caps_when_only_the_physical_key_is_down() {
        let mut n = NativeInjector::new().unwrap();
        n.inject(
            &display(),
            &SharedInputEvent::Key {
                code: CAPS_LOCK_KEYCODE,
                pressed: true,
                modifiers: 0x80,
                repeat: false,
            },
        )
        .unwrap();
        n.release_all().unwrap();
        let events = n.posted.borrow();
        assert_eq!(events.len(), 2);
        assert_eq!(
            events[1].get_type() as u32,
            CGEventType::FlagsChanged as u32
        );
        assert_eq!(
            events[1].get_integer_value_field(EventField::KEYBOARD_EVENT_KEYCODE),
            i64::from(CAPS_LOCK_KEYCODE)
        );
        assert!(events[1].get_flags().is_empty());
        assert!(n.modifier_keys.is_empty());
    }
    #[test]
    fn side_buttons_use_other_native_events() {
        assert_eq!(
            button_type(4, true) as u32,
            CGEventType::OtherMouseDown as u32
        );
        assert_eq!(
            button_type(4, false) as u32,
            CGEventType::OtherMouseUp as u32
        );
    }
    fn display() -> DisplayDescriptor {
        DisplayDescriptor {
            id: "test".into(),
            frame_x: -900.0,
            frame_y: -100.0,
            width: 800,
            height: 600,
            scale_factor: 2.0,
            rotation_degrees: 90,
            is_primary: false,
            physical_width_mm: None,
            physical_height_mm: None,
        }
    }
    #[test]
    fn relative_motion_resumes_from_the_real_cursor_after_external_drift() {
        let mut n = NativeInjector::new().unwrap();
        let d = display();
        n.inject(&d, &SharedInputEvent::Motion { x: 100.0, y: 200.0 })
            .unwrap();
        assert_eq!((n.position.x, n.position.y), (-800.0, 100.0));
        // 别的程序或系统钳制把真实光标挪走，内部位置不再代表屏幕上的点。
        *n.fake_cursor.borrow_mut() = Some(CGPoint::new(-700.0, 140.0));
        n.last_reconcile = Instant::now() - Duration::from_millis(50);
        n.inject(&d, &SharedInputEvent::RelativeMotion { dx: 5.0, dy: -3.0 })
            .unwrap();
        // 步长从真实光标续上，而不是从脱节的 (-800, 100) 继续累加。
        assert_eq!((n.position.x, n.position.y), (-695.0, 137.0));
    }
    #[test]
    fn cursor_disagreement_within_tolerance_keeps_the_internal_position() {
        let mut n = NativeInjector::new().unwrap();
        let d = display();
        n.inject(&d, &SharedInputEvent::Motion { x: 100.0, y: 200.0 })
            .unwrap();
        // 一像素的差异可能只是系统取整，不该改写内部基准。
        *n.fake_cursor.borrow_mut() = Some(CGPoint::new(-799.0, 100.0));
        n.last_reconcile = Instant::now() - Duration::from_millis(50);
        n.inject(&d, &SharedInputEvent::RelativeMotion { dx: 1.0, dy: 0.0 })
            .unwrap();
        // 采纳了真实光标就会走到 -798，未采纳才停在 -799。
        assert_eq!((n.position.x, n.position.y), (-799.0, 100.0));
    }
    #[test]
    fn remote_click_position_anchors_do_not_generate_a_drag() {
        for display_id in ["display-1", "remote-application"] {
            let mut n = NativeInjector::new().unwrap();
            let mut d = display();
            d.id = display_id.into();
            let point = SharedInputEvent::Motion { x: 100.0, y: 200.0 };
            for event in [
                point.clone(),
                SharedInputEvent::Button {
                    button: 0,
                    pressed: true,
                },
                point,
                SharedInputEvent::Button {
                    button: 0,
                    pressed: false,
                },
            ] {
                n.inject(&d, &event).unwrap();
            }
            let types: Vec<_> = n
                .posted
                .borrow()
                .iter()
                .map(|event| event.get_type() as u32)
                .collect();
            assert_eq!(
                types,
                [
                    CGEventType::MouseMoved as u32,
                    CGEventType::LeftMouseDown as u32,
                    CGEventType::LeftMouseUp as u32,
                ]
            );
            n.inject(
                &d,
                &SharedInputEvent::Button {
                    button: 0,
                    pressed: true,
                },
            )
            .unwrap();
            n.inject(&d, &SharedInputEvent::Motion { x: 101.0, y: 201.0 })
                .unwrap();
            assert_eq!(
                n.posted.borrow().last().unwrap().get_type() as u32,
                CGEventType::LeftMouseDragged as u32
            );
            assert_eq!(n.pointer_downs.get(&0).unwrap().2, 1);
            n.inject(
                &d,
                &SharedInputEvent::Button {
                    button: 0,
                    pressed: false,
                },
            )
            .unwrap();
            assert!(n.buttons.is_empty());
            assert!(n.pointer_downs.is_empty());
        }
    }
    #[test]
    fn native_mouse_coordinates_drag_double_click_and_side_button_ledger() {
        let mut n = NativeInjector::new().unwrap();
        let d = display();
        n.inject(&d, &SharedInputEvent::Motion { x: 100.0, y: 200.0 })
            .unwrap();
        n.inject(
            &d,
            &SharedInputEvent::Button {
                button: 0,
                pressed: true,
            },
        )
        .unwrap();
        let point = n.posted.borrow().last().unwrap().location();
        assert_eq!((point.x, point.y), (-800.0, 100.0));
        n.inject(&d, &SharedInputEvent::Motion { x: 101.0, y: 201.0 })
            .unwrap();
        assert_eq!(
            n.posted.borrow().last().unwrap().get_type() as u32,
            CGEventType::LeftMouseDragged as u32
        );
        n.inject(
            &d,
            &SharedInputEvent::Button {
                button: 0,
                pressed: false,
            },
        )
        .unwrap();
        n.inject(
            &d,
            &SharedInputEvent::Button {
                button: 0,
                pressed: true,
            },
        )
        .unwrap();
        assert_eq!(
            n.posted
                .borrow()
                .last()
                .unwrap()
                .get_integer_value_field(EventField::MOUSE_EVENT_CLICK_STATE),
            2
        );
        n.inject(
            &d,
            &SharedInputEvent::Button {
                button: 4,
                pressed: true,
            },
        )
        .unwrap();
        assert_eq!(
            n.posted
                .borrow()
                .last()
                .unwrap()
                .get_integer_value_field(EventField::MOUSE_EVENT_BUTTON_NUMBER),
            4
        );
        assert!(n.posted.borrow().iter().all(|event| {
            event.get_integer_value_field(EventField::EVENT_SOURCE_USER_DATA)
                == SYNTHETIC_SHARING_EVENT_MARKER
        }));
        n.release_all().unwrap();
        assert!(n.buttons.is_empty());
        assert!(n.keys.is_empty());
        assert!(n.modifier_keys.is_empty());
    }
    #[test]
    fn trackpad_gestures_and_scroll_phases_reach_quartz() {
        let mut n = NativeInjector::new().unwrap();
        n.inject(
            &display(),
            &SharedInputEvent::Scroll {
                dx: 0.0,
                dy: 0.0,
                phase: deskfuse_core::ScrollPhase {
                    scroll: 1,
                    momentum: 0,
                },
            },
        )
        .unwrap();
        n.inject(
            &display(),
            &SharedInputEvent::Magnify {
                phase: GesturePhase::Began,
                magnification: 0.25,
            },
        )
        .unwrap();
        n.inject(
            &display(),
            &SharedInputEvent::Rotate {
                phase: GesturePhase::Changed,
                degrees: -3.0,
            },
        )
        .unwrap();
        {
            let events = n.posted.borrow();
            assert_eq!(events[0].get_integer_value_field(gesture::SCROLL_PHASE), 1);
            assert_eq!(events[1].get_integer_value_field(gesture::HID_TYPE), 8);
            assert_eq!(events[1].get_double_value_field(gesture::ZOOM_VALUE), 0.25);
            assert_eq!(events[1].get_integer_value_field(gesture::PHASE), 1);
            assert_eq!(
                events[2].get_double_value_field(gesture::ROTATION_VALUE),
                -3.0
            );
        }
        assert_eq!(n.gestures.len(), 2);
        // 控制中断时，未结束的捏合和旋转都要补发取消。
        n.release_all().unwrap();
        assert!(n.gestures.is_empty());
        let events = n.posted.borrow();
        let cancelled = events
            .iter()
            .filter(|e| e.get_integer_value_field(gesture::PHASE) == 8)
            .map(|e| e.get_integer_value_field(gesture::HID_TYPE))
            .collect::<Vec<_>>();
        assert_eq!(cancelled, vec![5, 8]);
    }
    #[test]
    fn scroll_marker_allows_downstream_smoothing_to_retag_events() {
        let mut n = NativeInjector::new().unwrap();
        n.inject(&display(), &SharedInputEvent::scroll(0.0, -10.0))
            .unwrap();
        let events = n.posted.borrow();
        let event = events.last().unwrap();
        assert_eq!(
            event.get_integer_value_field(EventField::EVENT_SOURCE_USER_DATA),
            SYNTHETIC_SHARING_EVENT_MARKER
        );
        // Native scroll processors must be able to mark their derived events
        // without repeatedly processing and swallowing their own output.
        let downstream_marker = 0x1234_5678;
        event.set_integer_value_field(EventField::EVENT_SOURCE_USER_DATA, downstream_marker);
        assert_eq!(
            event.get_integer_value_field(EventField::EVENT_SOURCE_USER_DATA),
            downstream_marker
        );
        assert_eq!(
            event.get_integer_value_field(EventField::EVENT_SOURCE_UNIX_PROCESS_ID),
            i64::from(std::process::id())
        );
    }

    #[test]
    fn scroll_uses_remote_pointer_location_on_offset_display() {
        let mut n = NativeInjector::new().unwrap();
        let mut d = display();
        d.frame_x = -1920.0;
        d.frame_y = -500.0;
        n.inject(&d, &SharedInputEvent::Motion { x: 40.0, y: 50.0 })
            .unwrap();
        for (dx, dy) in [(0.0, -10.0), (20.0, 0.0), (0.25, -0.5)] {
            n.inject(&d, &SharedInputEvent::scroll(dx, dy)).unwrap();
            let events = n.posted.borrow();
            let event = events.last().unwrap();
            assert_eq!(event.get_type() as u32, CGEventType::ScrollWheel as u32);
            let location = event.location();
            assert_eq!((location.x, location.y), (-1880.0, -450.0));
        }
    }

    #[test]
    fn native_repeat_flags_fractional_scroll_and_release_all() {
        let mut n = NativeInjector::new().unwrap();
        let d = display();
        let flags = (1 << 17) | 4 | (1 << 20) | 8;
        n.inject(&d, &SharedInputEvent::Motion { x: 4.0, y: 5.0 })
            .unwrap();
        n.inject(
            &d,
            &SharedInputEvent::Key {
                code: 0,
                pressed: true,
                modifiers: flags,
                repeat: true,
            },
        )
        .unwrap();
        assert_eq!(
            n.posted
                .borrow()
                .last()
                .unwrap()
                .get_integer_value_field(EventField::KEYBOARD_EVENT_AUTOREPEAT),
            1
        );
        n.inject(
            &d,
            &SharedInputEvent::Button {
                button: 0,
                pressed: true,
            },
        )
        .unwrap();
        assert_eq!(
            n.posted.borrow().last().unwrap().get_flags().bits() & flags,
            flags
        );
        n.inject(&d, &SharedInputEvent::scroll(0.25, -1.75))
            .unwrap();
        assert_eq!(
            n.posted
                .borrow()
                .last()
                .unwrap()
                .get_double_value_field(EventField::SCROLL_WHEEL_EVENT_FIXED_POINT_DELTA_AXIS_2),
            0.25
        );
        assert_eq!(
            n.posted
                .borrow()
                .last()
                .unwrap()
                .get_double_value_field(EventField::SCROLL_WHEEL_EVENT_FIXED_POINT_DELTA_AXIS_1),
            -1.75
        );
        n.release_all().unwrap();
        assert!(n.keys.is_empty());
        assert!(n.buttons.is_empty());
        assert_eq!(n.modifiers, 0);
        let events = n.posted.borrow();
        assert!(
            events
                .iter()
                .any(|event| event.get_type() as u32 == CGEventType::KeyUp as u32
                    && event.get_integer_value_field(EventField::KEYBOARD_EVENT_KEYCODE) == 0)
        );
        assert!(
            events
                .iter()
                .any(|event| event.get_type() as u32 == CGEventType::LeftMouseUp as u32)
        );
    }
    #[test]
    fn button_before_target_position_is_rejected() {
        let mut n = NativeInjector::new().unwrap();
        assert!(
            n.inject(
                &display(),
                &SharedInputEvent::Button {
                    button: 0,
                    pressed: true
                }
            )
            .is_err()
        );
        assert!(n.posted.borrow().is_empty());
    }
    #[test]
    fn fractional_scroll_accumulates_for_integer_point_consumers() {
        let mut n = NativeInjector::new().unwrap();
        let d = display();
        for _ in 0..4 {
            n.inject(&d, &SharedInputEvent::scroll(0.25, 0.0)).unwrap();
        }
        assert_eq!(
            n.posted
                .borrow()
                .iter()
                .map(|e| e
                    .get_integer_value_field(EventField::SCROLL_WHEEL_EVENT_POINT_DELTA_AXIS_2))
                .sum::<i64>(),
            1
        );
    }
}
