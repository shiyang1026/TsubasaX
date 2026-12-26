-keepattributes Signature,InnerClasses,EnclosingMethod
-keepattributes *Annotation*

# Preserve gomobile-generated JNI and Java bridge classes for libtsubasax.aar.
-keep class io.github.shiyang1026.tsubasax.libtsubasax.** { *; }
-keep interface io.github.shiyang1026.tsubasax.libtsubasax.** { *; }
-keep class go.** { *; }
-keep interface go.** { *; }
-dontwarn io.github.shiyang1026.tsubasax.libtsubasax.**
-dontwarn go.**

# Preserve kotlinx.serialization generated serializers and Companion factories across all modules.
-dontnote kotlinx.serialization.AnnotationsKt
-keep,includedescriptorclasses class io.github.shiyang1026.tsubasax.model.** { *; }
-keepclassmembers class kotlinx.serialization.json.** {
    *** Companion;
}
-keepclasseswithmembers class kotlinx.serialization.json.** {
    kotlinx.serialization.KSerializer serializer(...);
}
-keep,includedescriptorclasses class io.github.shiyang1026.tsubasax.**$$serializer { *; }
-keepclassmembers class io.github.shiyang1026.tsubasax.** {
    *** Companion;
}
-keepclasseswithmembers class io.github.shiyang1026.tsubasax.** {
    kotlinx.serialization.KSerializer serializer(...);
}
-keep,includedescriptorclasses @kotlinx.serialization.Serializable class * {
    *;
}

# Preserve Google Tink Android encryption primitives, keyset protos, and Keystore integration.
-keep class com.google.crypto.tink.** { *; }
-keep interface com.google.crypto.tink.** { *; }
-dontwarn com.google.crypto.tink.**

# Preserve AIDL IPC interfaces, Stubs, and Proxies.
-keep class * implements android.os.IInterface { *; }
-keep class io.github.shiyang1026.tsubasax.vpn.ITsubasaVpnService { *; }
-keep class io.github.shiyang1026.tsubasax.vpn.ITsubasaVpnService$* { *; }
-keep class io.github.shiyang1026.tsubasax.vpn.ITsubasaVpnCallback { *; }
-keep class io.github.shiyang1026.tsubasax.vpn.ITsubasaVpnCallback$* { *; }
-keep class io.github.shiyang1026.tsubasax.vpn.aidl.** { *; }

# Preserve Android entrypoints and platform service components.
-keep class io.github.shiyang1026.tsubasax.TsubasaXApplication { *; }
-keep class io.github.shiyang1026.tsubasax.MainActivity { *; }
-keep class io.github.shiyang1026.tsubasax.VpnAuthorizeActivity { *; }
-keep class io.github.shiyang1026.tsubasax.vpn.TsubasaVpnService { *; }
-keep class io.github.shiyang1026.tsubasax.vpn.TsubasaTileService { *; }
-keep class androidx.core.content.FileProvider { *; }
