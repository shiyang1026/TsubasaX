# Preserve gomobile-generated Java/JNI bindings for libtsubasax.aar when R8 shrinking is enabled.
-keep class io.github.shiyang1026.tsubasax.libtsubasax.** { *; }
-keep interface io.github.shiyang1026.tsubasax.libtsubasax.** { *; }
-keep class go.** { *; }
-keep interface go.** { *; }
-dontwarn io.github.shiyang1026.tsubasax.libtsubasax.**
-dontwarn go.**

# Preserve AIDL IPC contracts and VPN service entrypoints.
-keep class io.github.shiyang1026.tsubasax.vpn.ITsubasaVpnService { *; }
-keep class io.github.shiyang1026.tsubasax.vpn.ITsubasaVpnService$* { *; }
-keep class io.github.shiyang1026.tsubasax.vpn.ITsubasaVpnCallback { *; }
-keep class io.github.shiyang1026.tsubasax.vpn.ITsubasaVpnCallback$* { *; }
-keep class io.github.shiyang1026.tsubasax.vpn.TsubasaVpnService { *; }
-keep class io.github.shiyang1026.tsubasax.vpn.TsubasaTileService { *; }
