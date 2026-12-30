# Shizuku loads this Binder in a separate process and calls its constructor
# reflectively; the release optimizer cannot see those entry points.
-keep class dev.pocketarchive.pocket_archive.ShizukuBackupUserService { *; }
