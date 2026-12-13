-keepattributes *Annotation*, Signature
-keep class com.ytmrs.lossless.data.** { *; }

# Shrink unused libraries (especially the extended icon set) while preserving JNI and model names.
-dontobfuscate
-dontoptimize
-keep class ai.onnxruntime.** { *; }
-keep class com.ytmrs.lossless.player.** { *; }
-keepclassmembers class * {
    @android.webkit.JavascriptInterface <methods>;
}
