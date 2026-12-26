-keepattributes *Annotation*, Signature
-keep class com.ytmrs.lossless.data.** { *; }

# The NCT host runs Rhino in interpreter mode, with Java access disabled.
# Preserve the interpreter, AST/parser, builtins, RegExp engine, JSON, and JDK18 VMBridge.
-keep class org.mozilla.javascript.* { *; }
-keep class org.mozilla.javascript.ast.** { *; }
-keep class org.mozilla.javascript.jdk18.** { *; }
-keep class org.mozilla.javascript.json.** { *; }
-keep class org.mozilla.javascript.regexp.** { *; }
-keep class org.mozilla.javascript.typedarrays.** { *; }
-keep class org.mozilla.javascript.v8dtoa.** { *; }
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
