package app.deskweave.android;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioTrack;
import android.util.Log;

import java.util.concurrent.ArrayBlockingQueue;

final class TabletAudio extends Thread {
    private final ArrayBlockingQueue<byte[]> queue = new ArrayBlockingQueue<>(5);
    private volatile boolean running = true;
    private volatile boolean muted;
    private AudioTrack track;

    TabletAudio(boolean muted) {
        super("PadWireAudioPlayback");
        this.muted = muted;
    }

    void offer(byte[] pcm) {
        if (!running || muted || pcm.length == 0 || pcm.length > 32_768 ||
                (pcm.length & 3) != 0) return;
        if (!queue.offer(pcm)) {
            queue.poll();
            queue.offer(pcm);
        }
    }

    void setMuted(boolean muted) {
        this.muted = muted;
        if (muted) queue.clear();
    }

    void close() {
        running = false;
        queue.clear();
        interrupt();
    }

    @Override
    public void run() {
        try {
            int minimum = AudioTrack.getMinBufferSize(48_000,
                    AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT);
            if (minimum <= 0) return;
            track = new AudioTrack.Builder()
                    .setAudioAttributes(new AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
                            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                    .setAudioFormat(new AudioFormat.Builder()
                            .setSampleRate(48_000)
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO).build())
                    .setBufferSizeInBytes(Math.max(minimum, 19_200))
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                    .build();
            track.play();
            while (running) {
                byte[] pcm = queue.take();
                if (muted) continue;
                int offset = 0;
                while (running && !muted && offset < pcm.length) {
                    int written = track.write(pcm, offset, pcm.length - offset,
                            AudioTrack.WRITE_BLOCKING);
                    if (written <= 0) break;
                    offset += written;
                }
                if (queue.remainingCapacity() == 0) {
                    queue.clear();
                    track.pause();
                    track.flush();
                    track.play();
                }
            }
        } catch (InterruptedException ignored) {
            // Connection ended.
        } catch (RuntimeException error) {
            Log.w("PadWire", "Audio playback unavailable", error);
        } finally {
            if (track != null) {
                try { track.stop(); } catch (IllegalStateException ignored) { }
                track.release();
                track = null;
            }
        }
    }
}
