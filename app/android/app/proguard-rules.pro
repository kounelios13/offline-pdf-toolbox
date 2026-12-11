# R8 keep rules for Offline PDF Toolbox (ADR-006)

# Keep Pigeon bridge DTOs and Host/Flutter APIs
-keep class com.offlinepdftoolbox.bridge.** { *; }
-keep class com.offlinepdftoolbox.isolated.** { *; }
-keep class com.offlinepdftoolbox.worker.** { *; }

# Keep Rust JNI bridge classes and native method signatures (ADR-006)
-keep class com.offlinepdftoolbox.rust.** { *; }
-keepclasseswithmembernames class com.offlinepdftoolbox.rust.** {
    native <methods>;
}

# Keep WorkManager / RoomDatabase_Impl reflection constructors under R8 full mode
-keep class * extends androidx.room.RoomDatabase { <init>(); }
-keep class androidx.work.impl.WorkDatabase_Impl { <init>(); }

# Keep PDFBox-Android & BouncyCastle JCA providers / filter classes tested under R8 release mode
-keep class com.tom_roush.pdfbox.** { *; }
-keep class org.bouncycastle.jce.provider.** { *; }
-keep class org.bouncycastle.jcajce.provider.** { *; }
-dontwarn org.bouncycastle.**
-dontwarn javax.imageio.**
-dontwarn java.awt.**
# Legacy 4 KB JCenter jp2-android is intentionally excluded (Sec 14 / ADR-006);
# JPEG2000 rendering routes through isolated PDFium/OpenJPEG.
-dontwarn com.gemalto.jp2.**
