-keepattributes *Annotation*, InnerClasses
-dontnote kotlinx.serialization.AnnotationsKt
-keepclassmembers class kotlinx.serialization.json.** {
    *** Companion;
}
-keepclasseswithmembers class kotlinx.serialization.json.** {
    kotlinx.serialization.KSerializer serializer(...);
}
-keep,includedescriptorclasses class dev.nathan.rex.model.**$$serializer { *; }
-keepclassmembers class dev.nathan.rex.model.** {
    *** Companion;
}

# kotlinx.serialization: keep generated serializers and companions for every @Serializable model.
-keepattributes RuntimeVisibleAnnotations,AnnotationDefault
-if @kotlinx.serialization.Serializable class **
-keepclassmembers class <1> {
    static <1>$Companion Companion;
}
-if @kotlinx.serialization.Serializable class ** {
    static **$* *;
}
-keepclassmembers class <2>$<3> {
    kotlinx.serialization.KSerializer serializer(...);
}
-keep,includedescriptorclasses class dev.nathan.rex.**$$serializer { *; }

# OkHttp / Okio: optional platform integrations are absent on Android.
-dontwarn okhttp3.internal.platform.**
-dontwarn org.conscrypt.**
-dontwarn org.bouncycastle.**
-dontwarn org.openjsse.**

# LiveKit + WebRTC: JNI and reflection-heavy; keep the whole stack.
-keep class io.livekit.** { *; }
-keep class livekit.** { *; }
-keep class org.webrtc.** { *; }
-dontwarn org.webrtc.**
-keep class com.google.protobuf.** { *; }
-dontwarn com.google.protobuf.**
-keep class com.twilio.audioswitch.** { *; }
-dontwarn javax.annotation.**
-dontwarn org.slf4j.**
-keep class livekit.org.** { *; }
-dontwarn livekit.org.jni_zero.**
