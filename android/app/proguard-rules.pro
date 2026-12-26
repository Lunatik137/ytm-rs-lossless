-keepattributes *Annotation*, Signature
-keep class com.ytmrs.lossless.data.** { *; }

# The NCT host runs Rhino in interpreter mode, with Java access disabled.
# Preserve the standard JS builtins, RegExp engine, and JDK18 VMBridge Rhino loads by reflection.
-keep class org.mozilla.javascript.Native** { *; }
-keep class org.mozilla.javascript.typedarrays.** { *; }
-keep class org.mozilla.javascript.regexp.** { *; }
-keep class org.mozilla.javascript.jdk18.** { *; }
-keep class org.mozilla.javascript.json.** { *; }
-keep class org.mozilla.javascript.VMBridge { *; }
-keep class org.mozilla.javascript.ScriptRuntime { *; }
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
