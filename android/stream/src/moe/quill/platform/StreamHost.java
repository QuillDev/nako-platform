package moe.quill.platform;

import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.view.Choreographer;
import android.view.SurfaceView;

import androidx.media3.common.AudioAttributes;
import androidx.media3.common.MediaItem;
import androidx.media3.common.PlaybackException;
import androidx.media3.common.Player;
import androidx.media3.common.VideoSize;
import androidx.media3.common.text.Cue;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.datasource.DataSource;
import androidx.media3.exoplayer.ExoPlayer;
import androidx.media3.exoplayer.hls.HlsMediaSource;
import androidx.media3.exoplayer.source.MediaSource;
import androidx.media3.exoplayer.source.ProgressiveMediaSource;
import androidx.media3.extractor.text.Subtitle;
import androidx.media3.extractor.text.webvtt.WebvttParser;

import org.json.JSONException;
import org.json.JSONObject;

import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.function.Consumer;

/**
 * Plays one stream at a time on a SurfaceView the activity owns, usually behind a translucent window.
 * Takes the same JSON orders and gives the same events as browser/stream.js. Main thread only.
 */
@UnstableApi
public final class StreamHost {
    /** Where a stream is. `offsetMs` is where it starts in the whole video, and `complete` says its playlist is finished. */
    public static final class Found {
        public final Uri uri;
        public final boolean hls;
        public final long offsetMs;
        public final boolean complete;
        public final Runnable release;
        public Found(Uri uri, boolean hls, long offsetMs, boolean complete, Runnable release) {
            this.uri = uri;
            this.hls = hls;
            this.offsetMs = offsetMs;
            this.complete = complete;
            this.release = release;
        }
    }

    /** `error` is null when no address could be found, and `reason` is then the app's own code. */
    public static final class Problem {
        public final String source;
        public final Found found;
        public final PlaybackException error;
        public final int reason;
        public final int attempts;
        Problem(String source, Found found, PlaybackException error, int reason, int attempts) {
            this.source = source;
            this.found = found;
            this.error = error;
            this.reason = reason;
            this.attempts = attempts;
        }
    }

    public interface Answer { void found(Found found); void failed(int reason); }

    /** Captions the app draws over the video itself. Times are from the start of the whole video. */
    public interface Drawn { void at(long positionMs); void close(); }

    /** The app's side: addresses, sign-in and sessions. Every answer comes back on the main thread. */
    public interface App {
        DataSource.Factory data();
        /** Returns what cancels it. */
        Runnable resolve(String source, long positionMs, Answer answer);
        /** WebVTT timed from the start of the whole video, or null when there is none. Returns what cancels it. */
        Runnable captions(String source, String track, Consumer<byte[]> answer);
        /** Answers with captions the app draws itself, or null to show the plain ones. Returns what cancels it. */
        default Runnable styled(String source, String track, Consumer<Drawn> answer) {
            answer.accept(null);
            return () -> {};
        }
        /** How many milliseconds to wait before starting over, or -1 to give up. */
        long retry(Problem problem);
        String explain(Problem problem);
        void aspect(float ratio);
        void fullscreen();
    }

    private static final ExecutorService PARSER = Executors.newSingleThreadExecutor();
    private final Handler main = new Handler(Looper.getMainLooper());
    private final SurfaceView surface;
    private final App app;
    private final Consumer<String> event;
    private Stream current;
    private long id = -1;
    private boolean stopped;

    public StreamHost(SurfaceView surface, App app, Consumer<String> event) {
        this.surface = surface;
        this.app = app;
        this.event = event;
    }

    public void order(String json) throws JSONException {
        JSONObject order = new JSONObject(json);
        String op = order.getString("op");
        long target = order.getLong("id");
        if (op.equals("open") || op.equals("clear")) {
            close();
            id = target;
            if (op.equals("open")) {
                current = new Stream(order);
                if (!stopped) current.start();
            }
            return;
        }
        if (target != id) return;
        if (op.equals("close")) close();
        else if (op.equals("fullscreen")) app.fullscreen();
        else if (current != null) current.order(op, order);
    }

    /** Call from onStart and onStop, so nothing plays or holds a decoder off screen. */
    public void start() {
        stopped = false;
        if (current != null) current.start();
    }
    public void stop() {
        stopped = true;
        if (current != null) current.pause();
    }
    public void close() {
        if (current != null) current.close();
        current = null;
        id = -1;
    }

    private static String text(JSONObject from, String key) { return from.isNull(key) ? null : from.optString(key); }
    private static long millis(double seconds) { return Math.max(0, Math.round(seconds * 1000)); }

    private final class Stream implements Player.Listener {
        private final long own;
        private final String source;
        private long position;
        private boolean playing, active, ended;
        private float rate, volume;
        private String track;
        private int attempts;
        /** These go up with every load, so an older answer is ignored. */
        private int turn, captionTurn;
        private Runnable lookup, captionLookup;
        private Found found;
        private ExoPlayer player;
        private Subtitle cues;
        private Drawn drawn;
        private final Choreographer.FrameCallback frame = this::drawFrame;
        private final Runnable tick = this::report;
        private final Runnable again = this::load;

        Stream(JSONObject open) throws JSONException {
            own = open.getLong("id");
            source = open.getString("source");
            position = millis(open.optDouble("position", 0));
            playing = open.optBoolean("playing", true);
            rate = (float) open.optDouble("rate", 1);
            volume = (float) open.optDouble("volume", 1);
            track = text(open, "track");
        }

        void start() {
            if (active) return;
            active = true;
            if (ended) return;
            load();
            loadCaptions();
        }

        void order(String op, JSONObject order) throws JSONException {
            switch (op) {
                case "play":
                case "pause":
                    playing = op.equals("play") && active;
                    if (ended && playing) seek(0);
                    if (player != null) player.setPlayWhenReady(playing);
                    break;
                case "seek":
                    seek(millis(order.getDouble("value")));
                    break;
                case "rate":
                    rate = (float) order.getDouble("value");
                    if (player != null) player.setPlaybackSpeed(rate);
                    break;
                case "volume":
                    volume = (float) Math.max(0, Math.min(1, order.getDouble("value")));
                    if (player != null) player.setVolume(volume);
                    break;
                case "captions":
                    track = text(order, "track");
                    if (active) loadCaptions();
                    break;
                default:
                    return;
            }
            report();
        }

        private void seek(long to) {
            position = to;
            ended = false;
            attempts = 0;
            if (!active) return;
            long local = found == null ? -1 : to - found.offsetMs;
            boolean here = player != null && local >= 0 && (!found.hls || found.complete || local < player.getDuration());
            if (here) player.seekTo(local);
            else load();
        }

        private void load() {
            detach();
            int now = ++turn;
            report();
            lookup = app.resolve(source, position, new Answer() {
                @Override public void found(Found got) {
                    if (now != turn || !active) {
                        if (got.release != null) got.release.run();
                        return;
                    }
                    found = got;
                    attach();
                }
                @Override public void failed(int reason) {
                    if (now == turn && active) fail(null, reason);
                }
            });
        }

        private void attach() {
            MediaItem item = new MediaItem.Builder().setUri(found.uri)
                    // A playlist still being made is not a broadcast to catch up with.
                    .setLiveConfiguration(new MediaItem.LiveConfiguration.Builder()
                            .setMinPlaybackSpeed(1f).setMaxPlaybackSpeed(1f).build())
                    .build();
            MediaSource media = found.hls
                    ? new HlsMediaSource.Factory(app.data()).createMediaSource(item)
                    : new ProgressiveMediaSource.Factory(app.data()).createMediaSource(item);
            player = new ExoPlayer.Builder(surface.getContext()).build();
            player.setVideoSurfaceView(surface);
            player.setAudioAttributes(AudioAttributes.DEFAULT, true);
            player.setHandleAudioBecomingNoisy(true);
            player.setPlaybackSpeed(rate);
            player.setVolume(volume);
            player.setMediaSource(media, Math.max(0, position - found.offsetMs));
            player.setPlayWhenReady(playing);
            player.addListener(this);
            player.prepare();
        }

        private void loadCaptions() {
            int now = ++captionTurn;
            if (captionLookup != null) captionLookup.run();
            captionLookup = null;
            cues = null;
            stopDrawing();
            report();
            if (track == null) return;
            captionLookup = app.styled(source, track, got -> {
                if (now != captionTurn || !active) {
                    if (got != null) got.close();
                } else if (got == null) {
                    main.post(() -> { if (now == captionTurn && active) loadPlainCaptions(now); });
                } else {
                    drawn = got;
                    drawFrame(0);
                }
            });
        }

        private void drawFrame(long at) {
            Choreographer.getInstance().removeFrameCallback(frame);
            if (drawn == null) return;
            drawn.at(player == null ? position : found.offsetMs + player.getCurrentPosition());
            if (player != null && player.isPlaying()) Choreographer.getInstance().postFrameCallback(frame);
        }

        private void stopDrawing() {
            Choreographer.getInstance().removeFrameCallback(frame);
            if (drawn != null) drawn.close();
            drawn = null;
        }

        private void loadPlainCaptions(int now) {
            captionLookup = app.captions(source, track, bytes -> {
                if (bytes == null || now != captionTurn) return;
                PARSER.execute(() -> {
                    Subtitle parsed;
                    try {
                        parsed = new WebvttParser().parseToLegacySubtitle(bytes, 0, bytes.length);
                    } catch (RuntimeException unreadable) {
                        return;
                    }
                    main.post(() -> {
                        if (now != captionTurn || !active) return;
                        cues = parsed;
                        report();
                    });
                });
            });
        }

        @Override public void onVideoSizeChanged(VideoSize size) {
            if (size.width > 0 && size.height > 0) app.aspect(size.width * size.pixelWidthHeightRatio / size.height);
        }

        @Override public void onEvents(Player from, Player.Events events) {
            if (from != player || player.getPlayerError() != null) return;
            playing = player.getPlayWhenReady();
            if (player.getPlaybackState() == Player.STATE_ENDED) {
                position = found.offsetMs + player.getCurrentPosition();
                playing = false;
                ended = true;
                detach();
            }
            report();
        }

        @Override public void onPlayerError(PlaybackException error) {
            ExoPlayer failed = player;
            if (failed == null) return;
            position = found.offsetMs + failed.getCurrentPosition();
            // A player can't be released from inside its own callback.
            main.post(() -> { if (failed == player) fail(error, 0); });
        }

        private void fail(PlaybackException error, int reason) {
            Problem problem = new Problem(source, found, error, reason, attempts);
            long wait = app.retry(problem);
            detach();
            if (wait >= 0) {
                attempts++;
                main.postDelayed(again, wait);
                report();
                return;
            }
            playing = false;
            active = false;
            report();
            emit("error", app.explain(problem));
        }

        private void report() {
            main.removeCallbacks(tick);
            if (player != null) position = found.offsetMs + player.getCurrentPosition();
            surface.setKeepScreenOn(playing && active);
            boolean ready = player != null && player.getPlaybackState() == Player.STATE_READY;
            boolean timed = player != null && !player.isCurrentMediaItemLive() && player.getDuration() > 0;
            emit("position", position / 1000.0, "playing", playing, "ended", ended,
                    "buffering", active && !ended && !ready, "caption", caption(),
                    "duration", timed ? (player.getDuration() + found.offsetMs) / 1000.0 : null);
            if (player != null && player.isPlaying()) main.postDelayed(tick, 250);
            drawFrame(0);
        }

        private String caption() {
            StringBuilder all = new StringBuilder();
            if (cues == null) return "";
            for (Cue cue : cues.getCues(position * 1000)) {
                if (cue.text == null) continue;
                if (all.length() > 0) all.append('\n');
                all.append(cue.text);
            }
            return all.toString();
        }

        /** Names and values in turn. A null value is left out. */
        private void emit(Object... pairs) {
            try {
                JSONObject status = new JSONObject().put("id", own);
                for (int i = 0; i < pairs.length; i += 2) if (pairs[i + 1] != null) status.put((String) pairs[i], pairs[i + 1]);
                event.accept(status.toString());
            } catch (JSONException impossible) {
                throw new IllegalStateException(impossible);
            }
        }

        private void detach() {
            turn++;
            main.removeCallbacks(tick);
            main.removeCallbacks(again);
            if (lookup != null) lookup.run();
            lookup = null;
            if (player != null) {
                player.removeListener(this);
                player.release();
                player = null;
            }
            if (found != null && found.release != null) found.release.run();
            found = null;
            surface.setKeepScreenOn(false);
        }

        void pause() {
            if (player != null) position = found.offsetMs + player.getCurrentPosition();
            playing = false;
            close();
            report();
        }

        void close() {
            active = false;
            captionTurn++;
            if (captionLookup != null) captionLookup.run();
            captionLookup = null;
            stopDrawing();
            detach();
        }
    }
}
