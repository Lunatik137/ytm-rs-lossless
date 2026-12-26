-keepattributes *Annotation*, Signature
-keep class com.ytmrs.lossless.data.** { *; }

# The NCT host runs Rhino in interpreter mode, with Java access disabled.
# Preserve the standard JS builtins Rhino discovers by reflection.
-keep class org.mozilla.javascript.Native** { *; }
-keep class org.mozilla.javascript.typedarrays.** { *; }
-dontwarn java.beans.BeanDescriptor
-dontwarn java.beans.BeanInfo
-dontwarn java.beans.IntrospectionException
-dontwarn java.beans.Introspector
-dontwarn java.beans.PropertyDescriptor

# Shrink unused libraries (especially the extended icon set) while preserving JNI and model names.
-dontobfuscate
-dontoptimize
-keep class ai.onnxruntime.** { *; }
-keep class com.ytmrs.lossless.player.** { *; }
-keepclassmembers class * {
    @android.webkit.JavascriptInterface <methods>;
}
