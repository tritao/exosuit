# Exosuit JNI entry points (native/exosuit_jni.c -> libhaxeon.so) and runtime bridges.
-keep class com.exosuit.mobile.HaxeonRuntime { *; }
-keep class com.exosuit.mobile.NativeKitMessageBridge { *; }
-keepclasseswithmembernames class * {
    native <methods>;
}
