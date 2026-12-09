# NativeKit JNI entry points and Java callbacks resolved by name from libnativekit.so
# (nativekit_android.cpp, tls_stream_android.cpp, http_android.cpp).
-keep class io.nativekit.** { *; }
-keep interface io.nativekit.** { *; }
-keepclasseswithmembernames class * {
    native <methods>;
}
