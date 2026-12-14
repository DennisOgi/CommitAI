# Daily / WebRTC use JNI and reflection; keep them intact in minified release builds.
-keep class co.daily.** { *; }
-keep class org.webrtc.** { *; }
-dontwarn org.webrtc.**
-keep class com.hiennv.flutter_callkit_incoming.** { *; }
-dontwarn com.google.android.play.core.**

# The native call screen (flutter_callkit_incoming) keeps its calls as JSON through Jackson, which
# reads generic types at run time; minifying them breaks accepting a call with the app closed.
-keepattributes Signature,*Annotation*,EnclosingMethod,InnerClasses
-keep class com.fasterxml.jackson.** { *; }
-dontwarn com.fasterxml.jackson.databind.**
-dontwarn java.beans.**
-dontwarn org.w3c.dom.bootstrap.**
