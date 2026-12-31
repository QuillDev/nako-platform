package moe.quill.platform;

import android.app.Activity;
import android.content.Context;
import android.hardware.biometrics.BiometricManager;
import android.hardware.biometrics.BiometricPrompt;
import android.os.Build;
import android.os.CancellationSignal;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyPermanentlyInvalidatedException;
import android.security.keystore.KeyProperties;
import java.security.GeneralSecurityException;
import java.security.Key;
import java.security.KeyFactory;
import java.security.KeyPairGenerator;
import java.security.KeyStore;
import java.security.PublicKey;
import java.security.spec.MGF1ParameterSpec;
import java.security.spec.X509EncodedKeySpec;
import javax.crypto.Cipher;
import javax.crypto.spec.OAEPParameterSpec;
import javax.crypto.spec.PSource;

/** Seals a secret that Android opens only for a fingerprint, and never after a new one is added. Needs Android 11. */
public final class FingerprintKey {
    public interface Opened {
        void yes(byte[] secret);
        /** The user backed out, or the reader is busy. The secret is still there. */
        void no();
        /** The secret can't be opened again. */
        void gone();
    }

    private static final String STORE = "AndroidKeyStore";
    private static final String CIPHER = "RSA/ECB/OAEPWithSHA-256AndMGF1Padding";
    // Android Keystore only supports SHA-1 here for the mask.
    private static final OAEPParameterSpec PADDING =
        new OAEPParameterSpec("SHA-256", "MGF1", MGF1ParameterSpec.SHA1, PSource.PSpecified.DEFAULT);
    private final String alias;

    public FingerprintKey(String alias) { this.alias = alias; }

    public static boolean available(Context context) {
        if (Build.VERSION.SDK_INT < 30) return false;
        BiometricManager manager = context.getSystemService(BiometricManager.class);
        return manager != null && manager.canAuthenticate(BiometricManager.Authenticators.BIOMETRIC_STRONG) == BiometricManager.BIOMETRIC_SUCCESS;
    }

    private static KeyStore store() throws GeneralSecurityException, java.io.IOException {
        KeyStore store = KeyStore.getInstance(STORE);
        store.load(null);
        return store;
    }

    /** Nothing sealed before this opens again. */
    public void clear() {
        try { store().deleteEntry(alias); } catch (GeneralSecurityException | java.io.IOException ignored) { }
    }

    /** Makes a new key, which replaces the last one. Sealing needs only its public half, so it doesn't ask for a finger. */
    public byte[] seal(byte[] secret) throws GeneralSecurityException {
        if (Build.VERSION.SDK_INT < 30) throw new GeneralSecurityException("Needs Android 11");
        clear();
        KeyPairGenerator maker = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_RSA, STORE);
        maker.initialize(new KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_DECRYPT)
            .setKeySize(2048)
            .setDigests(KeyProperties.DIGEST_SHA256)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_RSA_OAEP)
            .setUserAuthenticationRequired(true)
            .setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG)
            .setInvalidatedByBiometricEnrollment(true)
            .build());
        byte[] made = maker.generateKeyPair().getPublic().getEncoded();
        PublicKey open = KeyFactory.getInstance("RSA").generatePublic(new X509EncodedKeySpec(made));
        Cipher cipher = Cipher.getInstance(CIPHER);
        cipher.init(Cipher.ENCRYPT_MODE, open, PADDING);
        return cipher.doFinal(secret);
    }

    /** Asks for a fingerprint. Call on the main thread, which also gets the answer. */
    public void open(Activity activity, String title, byte[] sealed, CancellationSignal cancel, Opened done) {
        if (Build.VERSION.SDK_INT < 30) { done.gone(); return; }
        Cipher cipher;
        try {
            Key key = store().getKey(alias, null);
            if (key == null) { done.gone(); return; }
            cipher = Cipher.getInstance(CIPHER);
            cipher.init(Cipher.DECRYPT_MODE, key, PADDING);
        } catch (KeyPermanentlyInvalidatedException e) {
            clear();
            done.gone();
            return;
        } catch (Exception e) {
            done.no();
            return;
        }
        BiometricPrompt prompt = new BiometricPrompt.Builder(activity)
            .setTitle(title)
            .setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG)
            .setConfirmationRequired(false)
            .setNegativeButton("Cancel", activity.getMainExecutor(), (dialog, which) -> done.no())
            .build();
        prompt.authenticate(new BiometricPrompt.CryptoObject(cipher), cancel, activity.getMainExecutor(),
            new BiometricPrompt.AuthenticationCallback() {
                @Override public void onAuthenticationSucceeded(BiometricPrompt.AuthenticationResult result) {
                    byte[] secret;
                    try { secret = result.getCryptoObject().getCipher().doFinal(sealed); } catch (Exception e) { done.no(); return; }
                    done.yes(secret);
                }
                @Override public void onAuthenticationError(int code, CharSequence message) { done.no(); }
            });
    }
}
