# JSch loads cryptographic providers and algorithms by class name via reflection.
# R8 cannot infer these reflective references; keep the implementations intact.
-keep class com.jcraft.jsch.** { *; }
-keep interface com.jcraft.jsch.** { *; }
-dontwarn com.jcraft.jsch.**
