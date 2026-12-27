package moe.quill.platform;

import android.content.Context;
import android.media.Image;
import android.util.Size;

import androidx.camera.core.CameraSelector;
import androidx.camera.core.ExperimentalGetImage;
import androidx.camera.core.ImageAnalysis;
import androidx.camera.core.ImageProxy;
import androidx.camera.core.Preview;
import androidx.camera.lifecycle.ProcessCameraProvider;
import androidx.lifecycle.Lifecycle;
import androidx.lifecycle.LifecycleOwner;

import com.google.mlkit.vision.barcode.BarcodeScanner;
import com.google.mlkit.vision.barcode.BarcodeScannerOptions;
import com.google.mlkit.vision.barcode.BarcodeScanning;
import com.google.mlkit.vision.barcode.common.Barcode;
import com.google.mlkit.vision.common.InputImage;

import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.function.Consumer;
import java.util.function.Predicate;

/** One rear camera session. Open and close on the main thread, after camera permission. */
public final class QrCamera implements AutoCloseable {
    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private final BarcodeScanner scanner = BarcodeScanning.getClient(new BarcodeScannerOptions.Builder()
            .setBarcodeFormats(Barcode.FORMAT_QR_CODE).build());
    private final Preview preview = new Preview.Builder().build();
    private final ImageAnalysis analysis = new ImageAnalysis.Builder()
            .setTargetResolution(new Size(1280, 720))
            .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST).build();
    private final LifecycleOwner owner;
    private final Predicate<String> accept;
    private ProcessCameraProvider bound;
    private volatile boolean closed;

    /** Return true to stop at this raw value, false to keep looking. No frames leave the service. */
    public QrCamera(Context context, LifecycleOwner owner, Preview.SurfaceProvider surface,
                    Predicate<String> accept, Consumer<Exception> error) {
        this.owner = owner;
        this.accept = accept;
        preview.setSurfaceProvider(surface);
        var provider = ProcessCameraProvider.getInstance(context);
        provider.addListener(() -> {
            if (closed || owner.getLifecycle().getCurrentState() == Lifecycle.State.DESTROYED) return;
            try {
                bound = provider.get();
                analysis.setAnalyzer(worker, this::analyze);
                bound.bindToLifecycle(owner, CameraSelector.DEFAULT_BACK_CAMERA, preview, analysis);
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
                error.accept(interrupted);
            } catch (ExecutionException | RuntimeException failure) {
                error.accept(failure);
            }
        }, context.getMainExecutor());
    }

    @androidx.annotation.OptIn(markerClass = ExperimentalGetImage.class)
    private void analyze(ImageProxy frame) {
        boolean submitted = false;
        try {
            if (closed) return;
            Image image = frame.getImage();
            if (image == null) return;
            InputImage input = InputImage.fromMediaImage(image, frame.getImageInfo().getRotationDegrees());
            scanner.process(input).addOnCompleteListener(result -> {
                try {
                    if (closed || !result.isSuccessful()
                            || !owner.getLifecycle().getCurrentState().isAtLeast(Lifecycle.State.RESUMED)) return;
                    for (Barcode item : result.getResult()) {
                        String raw = item.getRawValue();
                        if (raw != null && accept.test(raw)) {
                            close();
                            break;
                        }
                    }
                } finally {
                    frame.close();
                }
            });
            submitted = true;
        } finally {
            if (!submitted) frame.close();
        }
    }

    @Override public void close() {
        if (closed) return;
        closed = true;
        analysis.clearAnalyzer();
        if (bound != null) bound.unbind(preview, analysis);
        worker.execute(scanner::close);
        worker.shutdown();
    }
}
