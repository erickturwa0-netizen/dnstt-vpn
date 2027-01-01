# JSch loads cryptographic providers and algorithms by class name via reflection.
# R8 cannot infer these reflective references; keep the implementations intact.
-keep class com.jcraft.jsch.** { *; }
-keep interface com.jcraft.jsch.** { *; }
-dontwarn com.jcraft.jsch.**

# Engine services are loaded by class name and their JNI entry points are native.
-keep class com.etuza.tunnelplus.engine.** { *; }
-keep class com.etuza.engine.api.** { *; }
-keep class com.dnstt.vpn.EngineModuleInstaller { *; }
-keep class com.dnstt.vpn.AccessCodeReplyReceiver { *; }
-keep class com.etuza.tunnelplus.engine.slipstream.SlipstreamNative { *; }
-keep class mobile.** { *; }
-keep class go.** { *; }
-keep class libv2ray.** { *; }
