use std::io::ErrorKind;
use std::path::PathBuf;
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use flume::{Receiver, RecvTimeoutError, TryRecvError};
use tracing::{error, warn};

use super::command::PlayerCommand;
use super::decoder::{DecodePacket, DecoderSession};
use super::error::PlayerError;
use super::format::AudioFormat;
use super::output::{CpalOutput, WriteStatus};
use super::queue::PlaybackQueue;
use super::state::{PlaybackState, SharedProgress};

/// Orchestrates commands, decoding, and output.
///
/// Composition root for the decode thread: owns concrete session/output types and
/// connects them through shared DTOs (`AudioFormat`, `WriteStatus`, `PlayerCommand`).
pub(crate) struct DecodeWorker {
    cmd_rx: Receiver<PlayerCommand>,
    progress: Arc<SharedProgress>,
    session: Option<DecoderSession>,
    output: Option<CpalOutput>,
    queue: PlaybackQueue,
    /// Failures on the current track. Reset on a new file or an explicit Play.
    output_recoveries: u32,
    /// Dropped a stream this pass; wait one loop so ALSA can release the device.
    reopen_after_yield: bool,
}

enum RecvCommand {
    None,
    Command(PlayerCommand),
    Disconnected,
}

/// Result of inspecting the live output stream.
enum OutputHealth {
    Ready,
    /// Stream was torn down; skip decode so the next recv can wait before reopen.
    Dropped,
}

/// Whether the current CPAL stream can accept this decoder layout.
enum OutputPrepare {
    Reuse,
    Open,
    /// Format changed; the old stream is gone. Reopen on the next decode pass.
    YieldUntilNextPass,
}

impl DecodeWorker {
    /// Per-track reopen attempts after ALSA/CPAL failures. Reset when opening a
    /// new file or when the user presses Play, so skips do not share one budget.
    const OUTPUT_RECOVER_LIMIT: u32 = 8;

    pub(crate) fn spawn(
        cmd_rx: Receiver<PlayerCommand>,
        progress: Arc<SharedProgress>,
    ) -> thread::JoinHandle<()> {
        thread::Builder::new()
            .name("mofu-decode".into())
            .spawn(move || {
                Self {
                    cmd_rx,
                    progress,
                    session: None,
                    output: None,
                    queue: PlaybackQueue::new(),
                    output_recoveries: 0,
                    reopen_after_yield: false,
                }
                .run();
            })
            .expect("failed to spawn decode worker")
    }

    fn run(mut self) {
        loop {
            match self.recv_command() {
                RecvCommand::Disconnected => return,
                RecvCommand::None => {}
                RecvCommand::Command(PlayerCommand::Shutdown) => return,
                RecvCommand::Command(cmd) => self.handle_command(cmd),
            }

            if matches!(self.check_output_health(), OutputHealth::Dropped) {
                continue;
            }

            if !self.progress.state().is_playing() {
                continue;
            }

            if self.take_reopen_yield() {
                continue;
            }

            // Drain leftover samples before decoding more so seek stays low-latency.
            if self.flush_pending_output() {
                continue;
            }

            self.decode_step();
        }
    }

    /// Wait/poll for the next command.
    ///
    /// Idle/paused: block until a command arrives. Playing with a full ring: short wait so
    /// seek/pause stay responsive. Playing with free ring capacity: non-blocking poll.
    fn recv_command(&self) -> RecvCommand {
        let playing = self.progress.state().is_playing();
        let ring_backlog = self.output.as_ref().is_some_and(CpalOutput::has_pending);

        if !playing {
            return match self.cmd_rx.recv() {
                Ok(cmd) => RecvCommand::Command(cmd),
                Err(_) => RecvCommand::Disconnected,
            };
        }

        // Pending ring, or a dropped stream waiting to reopen: yield so seek/pause
        // stay responsive and device-busy retries are not a tight spin.
        if ring_backlog || self.output.is_none() {
            return match self.cmd_rx.recv_timeout(Duration::from_millis(15)) {
                Ok(cmd) => RecvCommand::Command(cmd),
                Err(RecvTimeoutError::Timeout) => RecvCommand::None,
                Err(RecvTimeoutError::Disconnected) => RecvCommand::Disconnected,
            };
        }

        match self.cmd_rx.try_recv() {
            Ok(cmd) => RecvCommand::Command(cmd),
            Err(TryRecvError::Empty) => RecvCommand::None,
            Err(TryRecvError::Disconnected) => RecvCommand::Disconnected,
        }
    }

    fn check_output_health(&mut self) -> OutputHealth {
        let Some(out) = self.output.as_ref() else {
            return OutputHealth::Ready;
        };
        Self::drain_stream_events(out);
        let xruns = out.take_xruns();
        if xruns > 0 {
            warn!(
                xruns,
                "audio buffer underrun or overrun; backend recovery attempted"
            );
        }
        if out.stream_failed() {
            self.recover_failed_output();
            return OutputHealth::Dropped;
        }
        OutputHealth::Ready
    }

    fn drain_stream_events(out: &CpalOutput) {
        while let Some(err) = out.next_stream_event() {
            warn!(%err, "cpal stream event");
        }
    }

    /// Tear down a dead stream and keep Playing until this track's reopen budget is spent.
    fn recover_failed_output(&mut self) {
        self.output = None;
        self.note_output_failure();
        if self.progress.state().is_playing()
            && self.output_recoveries <= Self::OUTPUT_RECOVER_LIMIT
        {
            warn!(
                recoveries = self.output_recoveries,
                "audio stream failed; dropping output to reopen while playing"
            );
        }
    }

    /// Count one device failure on the current track; pause only after the budget is exhausted.
    fn note_output_failure(&mut self) {
        self.output_recoveries = self.output_recoveries.saturating_add(1);
        if self.output_recoveries > Self::OUTPUT_RECOVER_LIMIT {
            error!(
                recoveries = self.output_recoveries,
                "audio stream failed repeatedly; paused"
            );
            self.progress.set_state(PlaybackState::Paused);
        }
    }

    fn take_reopen_yield(&mut self) -> bool {
        let yield_now = self.reopen_after_yield;
        self.reopen_after_yield = false;
        yield_now
    }

    /// Drop a failed stream without consuming the per-track budget (user Play / new file).
    fn discard_dead_output(&mut self) {
        let Some(out) = self.output.as_ref() else {
            return;
        };
        Self::drain_stream_events(out);
        if !out.stream_failed() {
            return;
        }
        self.output = None;
        self.reopen_after_yield = true;
    }

    fn handle_command(&mut self, cmd: PlayerCommand) {
        match cmd {
            PlayerCommand::Shutdown => unreachable!("shutdown is handled by the run loop"),
            PlayerCommand::Open { path, reply } => {
                let _ = reply.send(self.open_media(path));
            }
            PlayerCommand::Play { reply } => {
                // A stream can fail while paused, when this worker is waiting
                // for a command. Drop it and yield one loop so reopen is not immediate.
                self.discard_dead_output();
                if self.session.is_some() {
                    self.output_recoveries = 0;
                    self.progress.set_state(PlaybackState::Playing);
                }
                let _ = reply.send(Ok(()));
            }
            PlayerCommand::Pause { reply } => {
                if self.session.is_some() && self.progress.state().is_playing() {
                    self.progress.set_state(PlaybackState::Paused);
                }
                let _ = reply.send(Ok(()));
            }
            PlayerCommand::Stop { reply } => {
                self.clear_media(PlaybackState::Idle);
                let _ = reply.send(Ok(()));
            }
            PlayerCommand::Seek { position, reply } => {
                let _ = reply.send(self.seek(position));
            }
            PlayerCommand::SeekRelative { delta_ms, reply } => {
                let current = self.progress.snapshot().position.as_millis() as i128;
                let target = (current + i128::from(delta_ms)).clamp(0, i128::from(u64::MAX)) as u64;
                let _ = reply.send(self.seek(Duration::from_millis(target)));
            }
            PlayerCommand::SetQueue {
                paths,
                start_index,
                autoplay,
                reply,
            } => {
                let result = self.set_queue(paths, start_index, autoplay);
                let _ = reply.send(result);
            }
            PlayerCommand::PlayIndex { index, reply } => {
                let result = self.play_index(index);
                let _ = reply.send(result);
            }
            PlayerCommand::EnqueueNext { path, reply } => {
                self.queue.enqueue_next(path);
                self.publish_queue();
                let _ = reply.send(Ok(()));
            }
            PlayerCommand::Next { reply } => {
                let result = self.change_track(false, true);
                let _ = reply.send(result);
            }
            PlayerCommand::Previous { reply } => {
                let result = self.change_track(false, false);
                let _ = reply.send(result);
            }
            PlayerCommand::SetPlaybackMode { mode, reply } => {
                self.queue.set_mode(mode);
                self.publish_queue();
                let _ = reply.send(Ok(()));
            }
            PlayerCommand::SetVolume { volume, reply } => {
                self.progress.set_volume(volume);
                let _ = reply.send(Ok(()));
            }
        }
    }

    fn set_queue(
        &mut self,
        paths: Vec<PathBuf>,
        start_index: Option<usize>,
        autoplay: bool,
    ) -> Result<(), PlayerError> {
        if start_index.is_some_and(|index| index >= paths.len()) {
            return Err(PlayerError::InvalidQueueIndex);
        }
        let selected = self.queue.replace(paths, start_index);
        self.publish_queue();
        match selected {
            Some(path) => {
                self.open_media(path)?;
                if autoplay {
                    self.progress.set_state(PlaybackState::Playing);
                }
            }
            None => self.clear_media(PlaybackState::Idle),
        }
        Ok(())
    }

    fn play_index(&mut self, index: usize) -> Result<(), PlayerError> {
        let path = self
            .queue
            .select(index)
            .ok_or(PlayerError::InvalidQueueIndex)?;
        self.publish_queue();
        self.open_media(path)?;
        self.progress.set_state(PlaybackState::Playing);
        Ok(())
    }

    fn change_track(&mut self, ended: bool, forward: bool) -> Result<(), PlayerError> {
        let path = if forward {
            self.queue.next(ended)
        } else {
            self.queue.previous()
        };
        self.publish_queue();
        let Some(path) = path else {
            if ended {
                self.progress.set_state(PlaybackState::Ended);
            }
            return Ok(());
        };
        self.open_media(path)?;
        self.progress.set_state(PlaybackState::Playing);
        Ok(())
    }

    fn publish_queue(&self) {
        self.progress.set_queue(self.queue.snapshot());
    }

    fn open_media(&mut self, open_path: PathBuf) -> Result<(), PlayerError> {
        self.session = None;
        self.output_recoveries = 0;
        self.prepare_output_for_new_media();
        self.progress.reset_timing();
        self.progress.clear_metadata();
        match DecoderSession::open(&open_path) {
            Ok(opened) => {
                self.progress.set_duration_ms(opened.duration_ms());
                self.progress.set_position_ms(0);
                self.progress.set_metadata(opened.metadata().clone());
                self.progress.set_state(PlaybackState::Ready);
                self.session = Some(opened);
                Ok(())
            }
            Err(err) => {
                error!(%err, "player open failed");
                self.progress.set_state(PlaybackState::Idle);
                Err(err)
            }
        }
    }

    fn clear_media(&mut self, state: PlaybackState) {
        self.output = None;
        self.session = None;
        self.output_recoveries = 0;
        self.reopen_after_yield = false;
        self.progress.reset_timing();
        self.progress.clear_metadata();
        self.progress.set_state(state);
    }

    /// Keep a healthy stream (flush only). A failed stream is dropped, never flushed.
    fn prepare_output_for_new_media(&mut self) {
        if let Some(out) = self.output.as_ref() {
            Self::drain_stream_events(out);
        }
        if self.output.as_ref().is_some_and(CpalOutput::stream_failed) {
            self.output = None;
            self.reopen_after_yield = true;
            return;
        }
        if let Some(out) = self.output.as_mut() {
            out.clear_buffered();
        }
    }

    fn seek(&mut self, position: Duration) -> Result<(), PlayerError> {
        let Some(active) = self.session.as_mut() else {
            return Ok(());
        };
        if let Some(out) = self.output.as_ref() {
            Self::drain_stream_events(out);
        }
        if self.output.as_ref().is_some_and(CpalOutput::stream_failed) {
            self.output = None;
            self.reopen_after_yield = true;
        } else if let Some(out) = self.output.as_mut() {
            out.clear_buffered();
        }
        match active.seek(position) {
            Ok(position_ms) => {
                self.progress.set_position_ms(position_ms);
                self.progress.notify_change();
                // Seeking out of Ended returns to a paused media, not idle.
                if self.progress.state() == PlaybackState::Ended {
                    self.progress.set_state(PlaybackState::Paused);
                }
                Ok(())
            }
            Err(err) => {
                warn!(%err, requested_position_ms = position.as_millis(), duration_ms = active.duration_ms(), "player seek failed");
                Err(err)
            }
        }
    }

    /// Returns `true` when the ring still has pending samples and decode should wait.
    fn flush_pending_output(&mut self) -> bool {
        let Some(out) = self.output.as_mut() else {
            return false;
        };
        out.has_pending() && out.try_flush() == WriteStatus::Pending
    }

    fn decode_step(&mut self) {
        let Some(active) = self.session.as_mut() else {
            self.progress.set_state(PlaybackState::Idle);
            return;
        };

        let packet = match active.decode_next_packet() {
            Ok(packet) => packet,
            Err(err) if is_unexpected_eof(&err) => {
                self.on_track_ended();
                return;
            }
            Err(err) => {
                error!(%err, "decode failed");
                self.progress.set_state(PlaybackState::Paused);
                return;
            }
        };

        match packet {
            DecodePacket::Samples {
                interleaved,
                position_ms,
            } => self.write_decoded_samples(interleaved, position_ms),
            DecodePacket::Ended => self.on_track_ended(),
        }
    }

    fn prepare_output_for_format(&mut self, format: AudioFormat) -> OutputPrepare {
        match self.output.as_ref() {
            Some(out) if out.source_format() == format => OutputPrepare::Reuse,
            Some(_) => {
                self.output = None;
                OutputPrepare::YieldUntilNextPass
            }
            None => OutputPrepare::Open,
        }
    }

    fn write_decoded_samples(&mut self, interleaved: Vec<f32>, position_ms: u64) {
        let format = self
            .session
            .as_ref()
            .expect("session present while writing samples")
            .pcm_format();
        match self.prepare_output_for_format(format) {
            OutputPrepare::YieldUntilNextPass => return,
            OutputPrepare::Reuse => {}
            OutputPrepare::Open => {
                match CpalOutput::try_open(format, self.progress.shared_volume()) {
                    Ok(opened) => self.output = Some(opened),
                    Err(err) => {
                        error!(%err, "audio output open failed");
                        self.note_output_failure();
                        return;
                    }
                }
            }
        }

        match self
            .output
            .as_mut()
            .expect("output opened above")
            .write_interleaved(&interleaved)
        {
            Ok(WriteStatus::Drained | WriteStatus::Pending) => {
                self.progress.set_position_ms(position_ms);
            }
            Err(err) => {
                error!(%err, "audio write failed");
                self.progress.set_state(PlaybackState::Paused);
            }
        }
    }

    fn on_track_ended(&mut self) {
        if let Some(out) = self.output.as_ref() {
            Self::drain_stream_events(out);
        }
        if self.output.as_ref().is_some_and(CpalOutput::stream_failed) {
            self.output = None;
        } else if let Some(out) = self.output.as_mut() {
            out.clear_buffered();
        }
        if let Some(active) = self.session.as_ref()
            && active.duration_ms() > 0
        {
            self.progress.set_position_ms(active.duration_ms());
        }
        if let Err(err) = self.change_track(true, true) {
            error!(%err, "automatic queue advance failed");
            self.progress.set_state(PlaybackState::Ended);
        }
    }
}

fn is_unexpected_eof(err: &PlayerError) -> bool {
    matches!(err, PlayerError::Io(io_err) if io_err.kind() == ErrorKind::UnexpectedEof)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture_path() -> PathBuf {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/tone.flac")
    }

    fn worker_with_session() -> (DecodeWorker, Arc<SharedProgress>) {
        let (_, rx) = flume::unbounded();
        let (progress, _notify) = SharedProgress::new();
        let progress = Arc::new(progress);
        let worker = DecodeWorker {
            cmd_rx: rx,
            progress: progress.clone(),
            session: Some(DecoderSession::open(&fixture_path()).unwrap()),
            output: None,
            queue: PlaybackQueue::new(),
            output_recoveries: 0,
            reopen_after_yield: false,
        };
        (worker, progress)
    }

    #[test]
    fn output_failure_drops_stream_and_keeps_playing() {
        let (mut worker, progress) = worker_with_session();
        progress.set_position_ms(500);
        progress.set_state(PlaybackState::Playing);
        worker.recover_failed_output();
        assert_eq!(progress.state(), PlaybackState::Playing);
        assert_eq!(progress.snapshot().position, Duration::from_millis(500));
        assert!(worker.session.is_some());
        assert!(worker.output.is_none());
        assert_eq!(worker.output_recoveries, 1);
    }

    #[test]
    fn repeated_output_failure_pauses() {
        let (mut worker, progress) = worker_with_session();
        worker.output_recoveries = DecodeWorker::OUTPUT_RECOVER_LIMIT;
        progress.set_state(PlaybackState::Playing);
        worker.recover_failed_output();
        assert_eq!(progress.state(), PlaybackState::Paused);
        assert!(worker.session.is_some());
        assert!(worker.output.is_none());
    }

    #[test]
    fn try_open_failure_under_limit_keeps_playing() {
        let (mut worker, progress) = worker_with_session();
        progress.set_state(PlaybackState::Playing);
        worker.note_output_failure();
        assert_eq!(progress.state(), PlaybackState::Playing);
        assert_eq!(worker.output_recoveries, 1);
    }

    #[test]
    fn open_media_resets_recovery_budget() {
        let (mut worker, progress) = worker_with_session();
        worker.output_recoveries = 5;
        progress.set_state(PlaybackState::Playing);
        worker.open_media(fixture_path()).unwrap();
        assert_eq!(worker.output_recoveries, 0);
        assert!(!worker.reopen_after_yield);
    }

    #[test]
    fn missing_output_prepares_open_same_format() {
        let (mut worker, _) = worker_with_session();
        let format = worker.session.as_ref().unwrap().pcm_format();
        assert!(matches!(
            worker.prepare_output_for_format(format),
            OutputPrepare::Open
        ));
        assert!(worker.output.is_none());
    }

    #[test]
    fn healthy_check_does_not_reset_per_track_budget() {
        let (mut worker, progress) = worker_with_session();
        worker.output_recoveries = 3;
        progress.set_state(PlaybackState::Playing);
        assert!(matches!(worker.check_output_health(), OutputHealth::Ready));
        assert_eq!(worker.output_recoveries, 3);
    }

    #[test]
    fn play_resets_budget_and_starts_playback() {
        let (mut worker, progress) = worker_with_session();
        worker.output_recoveries = 7;
        progress.set_state(PlaybackState::Paused);
        let (reply, reply_rx) = flume::bounded(1);
        worker.handle_command(PlayerCommand::Play { reply });
        assert!(reply_rx.recv().unwrap().is_ok());
        assert_eq!(progress.state(), PlaybackState::Playing);
        assert_eq!(worker.output_recoveries, 0);
        assert!(!worker.reopen_after_yield);
    }

    #[test]
    fn reopen_yield_is_consumed_once() {
        let (mut worker, _) = worker_with_session();
        worker.reopen_after_yield = true;
        assert!(worker.take_reopen_yield());
        assert!(!worker.take_reopen_yield());
    }
}
