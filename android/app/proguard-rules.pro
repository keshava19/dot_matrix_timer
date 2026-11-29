# Keep the app's manifest entry points.
# AAPT2 already generates equivalent rules for manifest components; these
# explicit rules document the only two classes R8 must never rename or drop.
-keep class com.keshava.dotmatrix.MainActivity
-keep class com.keshava.dotmatrix.EndNotificationReceiver
