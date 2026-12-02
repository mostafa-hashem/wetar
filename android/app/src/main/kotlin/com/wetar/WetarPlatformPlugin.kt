package com.wetar

import android.Manifest
import android.app.Activity
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.database.Cursor
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.media.audiofx.BassBoost
import android.media.audiofx.Virtualizer
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Log
import android.util.Size
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.documentfile.provider.DocumentFile
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.Executors

/**
 * Native Android bridge for folder-scoped MediaStore scanning, SAF folder trees,
 * runtime permissions, thumbnail loading, hardware BassBoost/Virtualizer, file pickers,
 * native sharing, battery exemption helpers, and Open-With intent delivery.
 */
class WetarPlatformPlugin(
    private val activity: Activity,
    flutterEngine: FlutterEngine,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    private val methodChannel = MethodChannel(
        flutterEngine.dartExecutor.binaryMessenger,
        "com.wetar/platform",
    )
    private val eventChannel = EventChannel(
        flutterEngine.dartExecutor.binaryMessenger,
        "com.wetar/events",
    )

    private val executor = Executors.newCachedThreadPool()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var eventSink: EventChannel.EventSink? = null
    private var pendingInitialEvent: Map<String, Any?>? = null
    private var observingMedia = false
    private val mediaObserver = object : ContentObserver(mainHandler) {
        override fun onChange(selfChange: Boolean, uri: Uri?) {
            eventSink?.success(mapOf("type" to "folder_changed"))
        }
    }

    private var pendingPermissionResult: MethodChannel.Result? = null
    private var pendingPickerResult: MethodChannel.Result? = null
    private var pendingPickerMode: Int = 0
    private var pendingSaveBytes: ByteArray? = null
    private var pendingSaveSourcePath: String? = null

    private var bassBoost: BassBoost? = null
    private var virtualizer: Virtualizer? = null
    private var attachedAudioSessionId: Int = 0

    init {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        startMediaObserver()
        pendingInitialEvent?.let { initial ->
            events?.success(initial)
            pendingInitialEvent = null
        }
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
        stopMediaObserver()
    }

    private fun startMediaObserver() {
        if (eventSink == null || observingMedia) return
        try {
            activity.contentResolver.registerContentObserver(
                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                true,
                mediaObserver,
            )
            observingMedia = true
        } catch (_: SecurityException) {
            // The observer is retried after permission is granted.
        }
    }

    private fun stopMediaObserver() {
        if (!observingMedia) return
        activity.contentResolver.unregisterContentObserver(mediaObserver)
        observingMedia = false
    }

    fun handleIncomingIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action ?: return
        val payload: Map<String, Any?>? = when (action) {
            Intent.ACTION_VIEW -> {
                val uri = intent.data ?: return
                val mime = intent.type ?: activity.contentResolver.getType(uri)
                val displayName = queryDisplayName(uri)
                if (!isSupportedAudioFile(displayName ?: uri.toString(), mime)) {
                    return
                }
                val pathOrTemp = resolveReadableUriToPathOrCopy(uri)
                val parentDir = if (pathOrTemp != null && !pathOrTemp.startsWith(activity.cacheDir.absolutePath)) {
                    File(pathOrTemp).parent
                } else {
                    null
                }
                mapOf(
                    "type" to "open_with",
                    "uri" to uri.toString(),
                    "filePath" to pathOrTemp,
                    "parentFolderPath" to parentDir,
                    "displayName" to displayName,
                    "mimeType" to mime,
                )
            }
            "com.wetar.SHORTCUT_SHUFFLE" -> mapOf("type" to "shortcut", "target" to "shuffle_all")
            "com.wetar.SHORTCUT_FAVORITES" -> mapOf("type" to "shortcut", "target" to "favorites")
            "com.wetar.SHORTCUT_CAR_MODE" -> mapOf("type" to "shortcut", "target" to "car_mode")
            else -> null
        }
        if (payload != null) {
            emitOrQueueEvent(payload)
        }
    }

    private fun emitOrQueueEvent(event: Map<String, Any?>) {
        mainHandler.post {
            val sink = eventSink
            if (sink != null) {
                sink.success(event)
            } else {
                pendingInitialEvent = event
            }
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "checkPermissions" -> result.success(currentPermissionsMap())
            "requestPermissions" -> handleRequestPermissions(call, result)
            "openAppSettings" -> {
                val intent = Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.fromParts("package", activity.packageName, null),
                )
                activity.startActivity(intent)
                result.success(true)
            }
            "listAudioFolders" -> {
                executor.execute {
                    try {
                        val folders = queryAudioFolders()
                        mainHandler.post { result.success(folders) }
                    } catch (t: Throwable) {
                        mainHandler.post { result.error("FOLDER_QUERY_FAILED", t.message ?: t.javaClass.simpleName, null) }
                    }
                }
            }
            "scanSelectedFolders" -> {
                @Suppress("UNCHECKED_CAST")
                val args = call.arguments as? Map<String, Any?> ?: emptyMap()
                executor.execute {
                    try {
                        val scanId = args["scanId"]
                        val scanned = scanFolders(args) { folderId ->
                            mainHandler.post {
                                eventSink?.success(
                                    mapOf("type" to "scan_folder_completed", "scanId" to scanId, "folderId" to folderId),
                                )
                            }
                        }
                        mainHandler.post { result.success(scanned) }
                    } catch (t: Throwable) {
                        mainHandler.post { result.error("SCAN_FAILED", t.message ?: t.javaClass.simpleName, null) }
                    }
                }
            }
            "loadAlbumArtThumbnail" -> {
                val uriStr = call.argument<String>("uri")
                val filePath = call.argument<String>("filePath")
                val sizePx = call.argument<Int>("sizePx") ?: 256
                val outPath = call.argument<String>("outputPath")
                executor.execute {
                    try {
                        val bytes = extractThumbnailBytes(uriStr, filePath, sizePx)
                        if (bytes != null && outPath != null) {
                            val outFile = File(outPath)
                            outFile.parentFile?.mkdirs()
                            FileOutputStream(outFile).use { it.write(bytes) }
                            mainHandler.post { result.success(outPath) }
                        } else {
                            mainHandler.post { result.success(bytes) }
                        }
                    } catch (_: Exception) {
                        mainHandler.post { result.success(null) }
                    }
                }
            }
            "pickSafFolder" -> launchSafFolderPicker(result)
            "pickFile" -> {
                @Suppress("UNCHECKED_CAST")
                val mimeTypes = call.argument<List<String>>("mimeTypes") ?: listOf("*/*")
                launchFilePicker(mimeTypes, result)
            }
            "pickGalleryImage" -> launchGalleryPicker(result)
            "saveFile" -> {
                val fileName = call.argument<String>("fileName") ?: "wetar_export"
                val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
                val bytes = call.argument<ByteArray>("bytes")
                val sourcePath = call.argument<String>("sourcePath")
                launchSavePicker(fileName, mimeType, bytes, sourcePath, result)
            }
            "shareFiles" -> {
                @Suppress("UNCHECKED_CAST")
                val paths = call.argument<List<String>>("paths") ?: emptyList()
                val mimeType = call.argument<String>("mimeType") ?: "*/*"
                val subject = call.argument<String>("subject")
                shareLocalFiles(paths, mimeType, subject, result)
            }
            "attachAudioEffects" -> {
                val sessionId = call.argument<Int>("audioSessionId") ?: 0
                result.success(attachSessionEffects(sessionId))
            }
            "setBassBoost" -> {
                val enabled = call.argument<Boolean>("enabled") ?: false
                val strength = call.argument<Int>("strength") ?: 0
                result.success(applyBassBoost(enabled, strength))
            }
            "setVirtualizer" -> {
                val enabled = call.argument<Boolean>("enabled") ?: false
                val strength = call.argument<Int>("strength") ?: 0
                result.success(applyVirtualizer(enabled, strength))
            }
            "isIgnoringBatteryOptimizations" -> {
                val pm = activity.getSystemService(Context.POWER_SERVICE) as PowerManager
                result.success(pm.isIgnoringBatteryOptimizations(activity.packageName))
            }
            "openBatteryOptimizationSettings" -> {
                val intent = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                activity.startActivity(intent)
                result.success(true)
            }
            "updateHomeWidget" -> {
                val title = call.argument<String>("title")
                val artist = call.argument<String>("artist")
                val artworkPath = call.argument<String>("artworkPath")
                val isPlaying = call.argument<Boolean>("isPlaying") ?: false
                WetarMusicWidgetProvider.updateAll(
                    activity,
                    title,
                    artist,
                    artworkPath,
                    isPlaying,
                )
                result.success(true)
            }
            "setKeepScreenOn" -> {
                val keepOn = call.argument<Boolean>("keepOn") ?: false
                mainHandler.post {
                    if (keepOn) {
                        activity.window.addFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    } else {
                        activity.window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    }
                }
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun currentPermissionsMap(): Map<String, Boolean> {
        val audioPermission = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.READ_MEDIA_AUDIO
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }
        val audioGranted = ContextCompat.checkSelfPermission(
            activity,
            audioPermission,
        ) == PackageManager.PERMISSION_GRANTED
        val notificationsGranted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ContextCompat.checkSelfPermission(
                activity,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        return mapOf(
            "audio" to audioGranted,
            "notifications" to notificationsGranted,
        )
    }

    private fun handleRequestPermissions(call: MethodCall, result: MethodChannel.Result) {
        if (pendingPermissionResult != null) {
            result.error("PERMISSION_IN_PROGRESS", "Permission request already active", null)
            return
        }
        val includeNotifications = call.argument<Boolean>("includeNotifications") ?: true
        val toRequest = mutableListOf<String>()
        val audioPermission = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.READ_MEDIA_AUDIO
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }
        if (ContextCompat.checkSelfPermission(activity, audioPermission) != PackageManager.PERMISSION_GRANTED) {
            toRequest.add(audioPermission)
        }
        if (includeNotifications && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (ContextCompat.checkSelfPermission(activity, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                toRequest.add(Manifest.permission.POST_NOTIFICATIONS)
            }
        }
        if (toRequest.isEmpty()) {
            result.success(currentPermissionsMap())
            return
        }
        pendingPermissionResult = result
        ActivityCompat.requestPermissions(activity, toRequest.toTypedArray(), REQ_PERMISSIONS)
    }

    fun handlePermissionResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != REQ_PERMISSIONS) return false
        val pending = pendingPermissionResult
        pendingPermissionResult = null
        startMediaObserver()
        pending?.success(currentPermissionsMap())
        return true
    }

    private fun queryAudioFolders(): List<Map<String, Any?>> {
        val folders = linkedMapOf<String, MutableFolderAgg>()
        val seenPaths = HashSet<String>()

        fun addCandidate(path: String, mime: String?, file: File = File(path)) {
            val normalized = normalizePath(path)
            if (!seenPaths.add(normalized) || !isSupportedAudioFile(normalized, mime)) return
            if (!file.isFile) return
            val parent = file.parentFile ?: return
            val parentPath = normalizePath(parent.absolutePath)
            val agg = folders.getOrPut(parentPath) {
                MutableFolderAgg(
                    rootPath = parentPath,
                    displayName = parent.name.ifBlank { parentPath },
                    volumeLabel = inferVolumeLabel(parentPath),
                )
            }
            agg.trackCount += 1
        }

        val projection = arrayOf(
            MediaStore.Audio.Media.DATA,
            MediaStore.Audio.Media.MIME_TYPE,
        )
        activity.contentResolver.query(
            MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
            projection,
            null,
            null,
            null,
        )?.use { cursor ->
            val dataCol = cursor.getColumnIndex(MediaStore.Audio.Media.DATA)
            val mimeCol = cursor.getColumnIndex(MediaStore.Audio.Media.MIME_TYPE)
            if (dataCol >= 0) {
                while (cursor.moveToNext()) {
                    val path = cursor.getString(dataCol) ?: continue
                    val mime = if (mimeCol >= 0) cursor.getString(mimeCol) else null
                    addCandidate(path, mime)
                }
            }
        }

        // Also query MediaStore.Files for audio formats stored outside MediaStore.Audio
        // (e.g. .opus, .ape, .wv, .mka, .dsf) while strictly excluding video files.
        val filesProjection = arrayOf(
            MediaStore.Files.FileColumns.DATA,
            MediaStore.Files.FileColumns.MIME_TYPE,
        )
        val filesSelection = "${MediaStore.Files.FileColumns.MEDIA_TYPE} = ${MediaStore.Files.FileColumns.MEDIA_TYPE_AUDIO} " +
            "OR ${MediaStore.Files.FileColumns.MIME_TYPE} LIKE 'audio/%' " +
            "OR ${MediaStore.Files.FileColumns.MIME_TYPE} IN ('application/ogg', 'application/flac', 'application/x-flac', 'application/opus')"
        try {
            activity.contentResolver.query(
                MediaStore.Files.getContentUri("external"),
                filesProjection,
                filesSelection,
                null,
                null,
            )?.use { cursor ->
                val dataCol = cursor.getColumnIndex(MediaStore.Files.FileColumns.DATA)
                val mimeCol = cursor.getColumnIndex(MediaStore.Files.FileColumns.MIME_TYPE)
                if (dataCol >= 0) {
                    while (cursor.moveToNext()) {
                        val path = cursor.getString(dataCol) ?: continue
                        val mime = if (mimeCol >= 0) cursor.getString(mimeCol) else null
                        addCandidate(path, mime)
                    }
                }
            }
        } catch (_: Exception) {
        }

        // Check direct children of discovered folders so unindexed audio extensions are counted too.
        val discoveredFolderPaths = folders.keys.toList()
        for (folderPath in discoveredFolderPaths) {
            val children = File(folderPath).listFiles() ?: continue
            for (child in children) {
                if (child.name.startsWith(".")) continue
                addCandidate(child.absolutePath, null, child)
            }
        }

        return folders.values
            .sortedBy { it.displayName.lowercase() }
            .map {
                mapOf(
                    "rootPath" to it.rootPath,
                    "displayName" to it.displayName,
                    "volumeLabel" to it.volumeLabel,
                    "trackCount" to it.trackCount,
                    "sourceKind" to "mediastore",
                )
            }
    }

    private fun scanFolders(args: Map<String, Any?>, onFolderCompleted: (Int) -> Unit): Map<String, Any?> {
        @Suppress("UNCHECKED_CAST")
        val foldersArg = args["folders"] as? List<Map<String, Any?>> ?: emptyList()

        @Suppress("UNCHECKED_CAST")
        val existingByPath = args["existingModified"] as? Map<String, Number> ?: emptyMap()

        val mediaStoreFolders = mutableListOf<FolderRule>()
        val safFolders = mutableListOf<FolderRule>()

        for (raw in foldersArg) {
            val id = (raw["id"] as? Number)?.toInt() ?: continue
            val rootPath = raw["rootPath"] as? String ?: continue
            val sourceKind = raw["sourceKind"] as? String ?: "mediastore"
            val includeSub = raw["includeSubfolders"] as? Boolean ?: true

            @Suppress("UNCHECKED_CAST")
            val excluded = (raw["excludedSubfolders"] as? List<String>) ?: emptyList()
            val rule = FolderRule(
                id = id,
                rootPath = normalizePath(rootPath),
                sourceKind = sourceKind,
                includeSubfolders = includeSub,
                excludedSubfolders = excluded.map { normalizePath(it) },
            )
            if (sourceKind == "saf") {
                safFolders.add(rule)
            } else {
                mediaStoreFolders.add(rule)
            }
        }

        val availableFolderIds = mutableSetOf<Int>()
        for (rule in mediaStoreFolders) {
            if (File(rule.rootPath).isDirectory) {
                availableFolderIds.add(rule.id)
            }
        }

        val discoveredTracks = mutableListOf<Map<String, Any?>>()
        val activeKeys = mutableListOf<String>()
        val seenPaths = HashSet<String>()
        val probeBudget = ProbeBudget()

        if (mediaStoreFolders.isNotEmpty()) {
            queryMediaStoreAudioInto(
                mediaStoreFolders = mediaStoreFolders,
                existingByPath = existingByPath,
                availableFolderIds = availableFolderIds,
                seenPaths = seenPaths,
                activeKeys = activeKeys,
                outTracks = discoveredTracks,
                probeBudget = probeBudget,
            )
            queryMediaStoreFilesInto(
                mediaStoreFolders = mediaStoreFolders,
                existingByPath = existingByPath,
                availableFolderIds = availableFolderIds,
                seenPaths = seenPaths,
                activeKeys = activeKeys,
                outTracks = discoveredTracks,
                probeBudget = probeBudget,
            )

            // Safely supplement MediaStore with bounded iterative local traversal
            // so formats skipped by MediaStore still appear without hanging on large/cyclic trees.
            val visitedCanonicalDirs = HashSet<String>()
            for (rule in mediaStoreFolders) {
                val rootDir = File(rule.rootPath)
                if (rule.id in availableFolderIds) {
                    walkLocalFolder(
                        rootDir = rootDir,
                        rule = rule,
                        allRules = mediaStoreFolders,
                        visitedCanonicalDirs = visitedCanonicalDirs,
                        seenPaths = seenPaths,
                        existingByPath = existingByPath,
                        activeKeys = activeKeys,
                        outTracks = discoveredTracks,
                        probeBudget = probeBudget,
                    )
                }
                onFolderCompleted(rule.id)
            }
        }

        for (rule in safFolders) {
            val safKeys = mutableListOf<String>()
            val safTracks = mutableListOf<Map<String, Any?>>()
            try {
                walkSafTree(rule, existingByPath, safKeys, safTracks)
                availableFolderIds.add(rule.id)
                activeKeys.addAll(safKeys)
                discoveredTracks.addAll(safTracks)
            } catch (e: Exception) {
                // A failed provider listing is not evidence that existing tracks were deleted.
                Log.w("WetarScan", "Could not read a selected document tree", e)
            }
            onFolderCompleted(rule.id)
        }

        return mapOf(
            "availableFolderIds" to availableFolderIds.toList(),
            "activeStableKeys" to activeKeys,
            "tracks" to discoveredTracks,
        )
    }

    private fun querySelectedMedia(
        uri: Uri,
        projection: Array<String>,
        rules: List<FolderRule>,
        mediaSelection: String? = null,
        read: (Cursor) -> Unit,
    ) {
        val dataColumn = MediaStore.MediaColumns.DATA
        for (batch in rules.chunked(64)) {
            // Bound by the slash after each root, so Music cannot include MusicBackup.
            // Range arguments also keep %, _ and other filename characters literal.
            val paths = batch.joinToString(" OR ") { "($dataColumn >= ? AND $dataColumn < ?)" }
            val args = batch.flatMap { rule ->
                val root = rule.rootPath.trimEnd('/')
                listOf("$root/", "${root}0")
            }.toTypedArray()
            val selection = if (mediaSelection == null) paths else "($mediaSelection) AND ($paths)"
            val cursor = checkNotNull(
                activity.contentResolver.query(uri, projection, selection, args, null),
            ) { "MediaStore returned no cursor" }
            cursor.use(read)
        }
    }

    private fun queryMediaStoreAudioInto(
        mediaStoreFolders: List<FolderRule>,
        existingByPath: Map<String, Number>,
        availableFolderIds: MutableSet<Int>,
        seenPaths: MutableSet<String>,
        activeKeys: MutableList<String>,
        outTracks: MutableList<Map<String, Any?>>,
        probeBudget: ProbeBudget,
    ) {
        val projection = buildList {
            add(MediaStore.Audio.Media._ID)
            add(MediaStore.Audio.Media.DATA)
            add(MediaStore.Audio.Media.TITLE)
            add(MediaStore.Audio.Media.ARTIST)
            add(MediaStore.Audio.Media.ALBUM)
            add(MediaStore.Audio.Media.ALBUM_ID)
            add(MediaStore.Audio.Media.DURATION)
            add(MediaStore.Audio.Media.TRACK)
            add(MediaStore.Audio.Media.YEAR)
            add(MediaStore.Audio.Media.SIZE)
            add(MediaStore.Audio.Media.DATE_MODIFIED)
            add(MediaStore.Audio.Media.DATE_ADDED)
            add(MediaStore.Audio.Media.MIME_TYPE)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                add(MediaStore.Audio.Media.ALBUM_ARTIST)
                add(MediaStore.Audio.Media.GENRE)
                add(MediaStore.Audio.Media.BITRATE)
                add(MediaStore.Audio.Media.CD_TRACK_NUMBER)
            }
        }.toTypedArray()

        querySelectedMedia(
            MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
            projection,
            mediaStoreFolders,
        ) { cursor ->
            val idCol = cursor.getColumnIndex(MediaStore.Audio.Media._ID)
            val dataCol = cursor.getColumnIndex(MediaStore.Audio.Media.DATA)
            check(idCol >= 0 && dataCol >= 0)
            val titleCol = cursor.getColumnIndex(MediaStore.Audio.Media.TITLE)
            val artistCol = cursor.getColumnIndex(MediaStore.Audio.Media.ARTIST)
            val albumCol = cursor.getColumnIndex(MediaStore.Audio.Media.ALBUM)
            val albumIdCol = cursor.getColumnIndex(MediaStore.Audio.Media.ALBUM_ID)
            val durationCol = cursor.getColumnIndex(MediaStore.Audio.Media.DURATION)
            val trackCol = cursor.getColumnIndex(MediaStore.Audio.Media.TRACK)
            val yearCol = cursor.getColumnIndex(MediaStore.Audio.Media.YEAR)
            val sizeCol = cursor.getColumnIndex(MediaStore.Audio.Media.SIZE)
            val modifiedCol = cursor.getColumnIndex(MediaStore.Audio.Media.DATE_MODIFIED)
            val addedCol = cursor.getColumnIndex(MediaStore.Audio.Media.DATE_ADDED)
            val mimeCol = cursor.getColumnIndex(MediaStore.Audio.Media.MIME_TYPE)
            val albumArtistCol = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                cursor.getColumnIndex(MediaStore.Audio.Media.ALBUM_ARTIST)
            } else -1
            val genreCol = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                cursor.getColumnIndex(MediaStore.Audio.Media.GENRE)
            } else -1
            val bitrateCol = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                cursor.getColumnIndex(MediaStore.Audio.Media.BITRATE)
            } else -1

            while (cursor.moveToNext()) {
                val filePath = cursor.getString(dataCol) ?: continue
                val normalizedFile = normalizePath(filePath)
                if (normalizedFile in seenPaths) continue
                val rawMime = if (mimeCol >= 0) cursor.getString(mimeCol) else null
                if (!isSupportedAudioFile(normalizedFile, rawMime)) continue
                val localFile = File(normalizedFile)
                val parentFolder = normalizePath(localFile.parent ?: continue)
                val matchedRule = matchBestFolderRule(parentFolder, mediaStoreFolders) ?: continue
                if (!localFile.isFile) continue
                availableFolderIds.add(matchedRule.id)

                seenPaths.add(normalizedFile)
                val modifiedSec = if (modifiedCol >= 0) cursor.getLong(modifiedCol) else 0L
                val prevModified = existingByPath[normalizedFile]?.toLong()
                if (prevModified != null && prevModified == modifiedSec) {
                    activeKeys.add(normalizedFile)
                    continue
                }

                val mediaId = cursor.getLong(idCol)
                val contentUri = ContentUris.withAppendedId(
                    MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                    mediaId,
                ).toString()
                val albumId = if (albumIdCol >= 0) cursor.getLong(albumIdCol) else 0L
                val artworkUri = if (albumId > 0L) {
                    ContentUris.withAppendedId(
                        Uri.parse("content://media/external/audio/albumart"),
                        albumId,
                    ).toString()
                } else null

                val rawTrack = if (trackCol >= 0) cursor.getInt(trackCol) else 0
                val discNumber = if (rawTrack >= 1000) rawTrack / 1000 else 1
                val trackNumber = if (rawTrack >= 1000) rawTrack % 1000 else rawTrack

                val fallbackTitle = localFile.nameWithoutExtension
                var title = (if (titleCol >= 0) cursor.getString(titleCol) else null)?.takeIf { it.isNotBlank() } ?: fallbackTitle
                var artist = if (artistCol >= 0) cursor.getString(artistCol) else null
                var album = if (albumCol >= 0) cursor.getString(albumCol) else null
                var albumArtist = if (albumArtistCol >= 0) cursor.getString(albumArtistCol) else null
                var genre = if (genreCol >= 0) cursor.getString(genreCol) else null
                var year = if (yearCol >= 0) cursor.getInt(yearCol) else 0
                var durationMs = if (durationCol >= 0) cursor.getLong(durationCol) else 0L
                var bitrateKbps = if (bitrateCol >= 0) cursor.getInt(bitrateCol) / 1000 else 0
                var sampleRateHz = 0
                var resolvedTrackNumber = trackNumber

                if (durationMs <= 0L && probeBudget.consume()) {
                    val fallbackMeta = readLocalFileAudioMetadata(localFile, fallbackTitle)
                    if (fallbackMeta.isDisguisedVideo) {
                        continue
                    }
                    if (fallbackMeta.durationMs > 0L) durationMs = fallbackMeta.durationMs
                    if (fallbackMeta.title?.isNotBlank() == true && title == fallbackTitle) {
                        title = fallbackMeta.title
                    }
                    if (artist.isNullOrBlank()) artist = fallbackMeta.artist
                    if (album.isNullOrBlank()) album = fallbackMeta.album
                    if (albumArtist.isNullOrBlank()) albumArtist = fallbackMeta.albumArtist
                    if (genre.isNullOrBlank()) genre = fallbackMeta.genre
                    if (year <= 0) year = fallbackMeta.year
                    if (resolvedTrackNumber <= 0) resolvedTrackNumber = fallbackMeta.trackNumber
                    if (bitrateKbps <= 0) bitrateKbps = fallbackMeta.bitrateKbps
                    sampleRateHz = fallbackMeta.sampleRateHz
                }

                activeKeys.add(normalizedFile)
                outTracks.add(
                    mapOf(
                        "stableKey" to normalizedFile,
                        "folderId" to matchedRule.id,
                        "uri" to contentUri,
                        "filePath" to normalizedFile,
                        "folderPath" to parentFolder,
                        "title" to title,
                        "artist" to artist,
                        "album" to album,
                        "albumArtist" to albumArtist,
                        "genre" to genre,
                        "year" to year,
                        "trackNumber" to resolvedTrackNumber,
                        "discNumber" to discNumber,
                        "durationMs" to durationMs,
                        "bitrateKbps" to bitrateKbps,
                        "sampleRateHz" to sampleRateHz,
                        "channels" to 2,
                        "sizeBytes" to (if (sizeCol >= 0) cursor.getLong(sizeCol) else localFile.length()),
                        "mimeType" to (rawMime ?: inferAudioMimeFromName(localFile.name)),
                        "dateModifiedSec" to modifiedSec,
                        "dateAddedSec" to (if (addedCol >= 0) cursor.getLong(addedCol) else modifiedSec),
                        "artworkUri" to (artworkUri ?: contentUri),
                    ),
                )
            }
        }
    }

    private fun queryMediaStoreFilesInto(
        mediaStoreFolders: List<FolderRule>,
        existingByPath: Map<String, Number>,
        availableFolderIds: MutableSet<Int>,
        seenPaths: MutableSet<String>,
        activeKeys: MutableList<String>,
        outTracks: MutableList<Map<String, Any?>>,
        probeBudget: ProbeBudget,
    ) {
        val projection = buildList {
            add(MediaStore.Files.FileColumns._ID)
            add(MediaStore.Files.FileColumns.DATA)
            add(MediaStore.Files.FileColumns.TITLE)
            add(MediaStore.Files.FileColumns.MIME_TYPE)
            add(MediaStore.Files.FileColumns.SIZE)
            add(MediaStore.Files.FileColumns.DATE_MODIFIED)
            add(MediaStore.Files.FileColumns.DATE_ADDED)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                add(MediaStore.MediaColumns.DURATION)
            }
        }.toTypedArray()
        val selection = "${MediaStore.Files.FileColumns.MEDIA_TYPE} = ${MediaStore.Files.FileColumns.MEDIA_TYPE_AUDIO} " +
            "OR ${MediaStore.Files.FileColumns.MIME_TYPE} LIKE 'audio/%' " +
            "OR ${MediaStore.Files.FileColumns.MIME_TYPE} IN ('application/ogg', 'application/flac', 'application/x-flac', 'application/opus')"
        try {
            querySelectedMedia(
                MediaStore.Files.getContentUri("external"),
                projection,
                mediaStoreFolders,
                selection,
            ) { cursor ->
                val dataCol = cursor.getColumnIndex(MediaStore.Files.FileColumns.DATA)
                check(dataCol >= 0)
                val idCol = cursor.getColumnIndex(MediaStore.Files.FileColumns._ID)
                val titleCol = cursor.getColumnIndex(MediaStore.Files.FileColumns.TITLE)
                val mimeCol = cursor.getColumnIndex(MediaStore.Files.FileColumns.MIME_TYPE)
                val sizeCol = cursor.getColumnIndex(MediaStore.Files.FileColumns.SIZE)
                val modifiedCol = cursor.getColumnIndex(MediaStore.Files.FileColumns.DATE_MODIFIED)
                val addedCol = cursor.getColumnIndex(MediaStore.Files.FileColumns.DATE_ADDED)
                val durationCol = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    cursor.getColumnIndex(MediaStore.MediaColumns.DURATION)
                } else -1

                while (cursor.moveToNext()) {
                    val filePath = cursor.getString(dataCol) ?: continue
                    val normalizedFile = normalizePath(filePath)
                    if (normalizedFile in seenPaths) continue
                    val rawMime = if (mimeCol >= 0) cursor.getString(mimeCol) else null
                    if (!isSupportedAudioFile(normalizedFile, rawMime)) continue
                    val localFile = File(normalizedFile)
                    val parentFolder = normalizePath(localFile.parent ?: continue)
                    val matchedRule = matchBestFolderRule(parentFolder, mediaStoreFolders) ?: continue
                    if (!localFile.isFile) continue
                    availableFolderIds.add(matchedRule.id)

                    seenPaths.add(normalizedFile)
                    val modifiedSec = if (modifiedCol >= 0) cursor.getLong(modifiedCol) else (localFile.lastModified() / 1000L)
                    val prevModified = existingByPath[normalizedFile]?.toLong()
                    if (prevModified != null && prevModified == modifiedSec) {
                        activeKeys.add(normalizedFile)
                        continue
                    }

                    val fallbackTitle = localFile.nameWithoutExtension
                    val storeDurationMs = if (durationCol >= 0) cursor.getLong(durationCol) else 0L
                    val probed = if (storeDurationMs <= 0L && probeBudget.consume()) {
                        readLocalFileAudioMetadata(localFile, fallbackTitle)
                    } else {
                        SafAudioMeta(title = fallbackTitle, durationMs = storeDurationMs)
                    }
                    if (probed.isDisguisedVideo) continue

                    val mediaId = if (idCol >= 0) cursor.getLong(idCol) else 0L
                    val contentUri = if (mediaId > 0L) {
                        ContentUris.withAppendedId(
                            MediaStore.Files.getContentUri("external"),
                            mediaId,
                        ).toString()
                    } else {
                        Uri.fromFile(localFile).toString()
                    }
                    val title = probed.title?.takeIf { it.isNotBlank() }
                        ?: (if (titleCol >= 0) cursor.getString(titleCol) else null)?.takeIf { it.isNotBlank() }
                        ?: fallbackTitle

                    activeKeys.add(normalizedFile)
                    outTracks.add(
                        mapOf(
                            "stableKey" to normalizedFile,
                            "folderId" to matchedRule.id,
                            "uri" to contentUri,
                            "filePath" to normalizedFile,
                            "folderPath" to parentFolder,
                            "title" to title,
                            "artist" to probed.artist,
                            "album" to probed.album,
                            "albumArtist" to probed.albumArtist,
                            "genre" to probed.genre,
                            "year" to probed.year,
                            "trackNumber" to probed.trackNumber,
                            "discNumber" to 1,
                            "durationMs" to probed.durationMs,
                            "bitrateKbps" to probed.bitrateKbps,
                            "sampleRateHz" to probed.sampleRateHz,
                            "channels" to 2,
                            "sizeBytes" to (if (sizeCol >= 0) cursor.getLong(sizeCol) else localFile.length()),
                            "mimeType" to (rawMime ?: inferAudioMimeFromName(localFile.name)),
                            "dateModifiedSec" to modifiedSec,
                            "dateAddedSec" to (if (addedCol >= 0) cursor.getLong(addedCol) else modifiedSec),
                            "artworkUri" to normalizedFile,
                        ),
                    )
                }
            }
        } catch (_: Exception) {
        }
    }

    private fun walkLocalFolder(
        rootDir: File,
        rule: FolderRule,
        allRules: List<FolderRule>,
        visitedCanonicalDirs: MutableSet<String>,
        seenPaths: MutableSet<String>,
        existingByPath: Map<String, Number>,
        activeKeys: MutableList<String>,
        outTracks: MutableList<Map<String, Any?>>,
        probeBudget: ProbeBudget,
    ) {
        val stack = ArrayDeque<Pair<File, Int>>()
        stack.addLast(rootDir to 0)
        var visitedCount = 0

        while (stack.isNotEmpty() && visitedCount < MAX_WALK_DIRS_PER_FOLDER) {
            val (dir, depth) = stack.removeLast()
            val canonical = try {
                dir.canonicalPath
            } catch (_: Exception) {
                dir.absolutePath
            }
            if (!visitedCanonicalDirs.add(canonical)) continue
            visitedCount += 1

            val parentFolder = normalizePath(dir.absolutePath)
            if (depth > 0 && File(dir, ".nomedia").exists()) {
                continue
            }

            val children = dir.listFiles() ?: continue
            val bestRule = matchBestFolderRule(parentFolder, allRules)
            for (child in children) {
                val name = child.name
                if (name.startsWith(".")) continue
                val childPath = child.absolutePath
                if (childPath in seenPaths) continue
                if (rule.includeSubfolders && depth < MAX_WALK_DEPTH && child.isDirectory) {
                    if (childPath.contains("/Android/data/") || childPath.endsWith("/Android/data") ||
                        childPath.contains("/Android/obb/") || childPath.endsWith("/Android/obb")
                    ) {
                        continue
                    }
                    val isExcluded = rule.excludedSubfolders.any { ex ->
                        childPath == ex || childPath.startsWith("$ex/")
                    }
                    if (isExcluded) continue
                    stack.addLast(child to (depth + 1))
                } else if (bestRule != null && isSupportedAudioFile(name, null) && child.isFile) {
                    val normalizedFile = childPath
                    seenPaths.add(normalizedFile)

                    val modifiedSec = child.lastModified() / 1000L
                    val prevMod = existingByPath[normalizedFile]?.toLong()
                    if (prevMod != null && prevMod == modifiedSec) {
                        activeKeys.add(normalizedFile)
                        continue
                    }

                    val meta = if (probeBudget.consume()) {
                        readLocalFileAudioMetadata(child, child.nameWithoutExtension)
                    } else {
                        SafAudioMeta(title = child.nameWithoutExtension)
                    }
                    if (meta.isDisguisedVideo) continue

                    activeKeys.add(normalizedFile)
                    val fileUri = Uri.fromFile(child).toString()
                    outTracks.add(
                        mapOf(
                            "stableKey" to normalizedFile,
                            "folderId" to bestRule.id,
                            "uri" to fileUri,
                            "filePath" to normalizedFile,
                            "folderPath" to parentFolder,
                            "title" to (meta.title ?: child.nameWithoutExtension),
                            "artist" to meta.artist,
                            "album" to meta.album,
                            "albumArtist" to meta.albumArtist,
                            "genre" to meta.genre,
                            "year" to meta.year,
                            "trackNumber" to meta.trackNumber,
                            "discNumber" to 1,
                            "durationMs" to meta.durationMs,
                            "bitrateKbps" to meta.bitrateKbps,
                            "sampleRateHz" to meta.sampleRateHz,
                            "channels" to 2,
                            "sizeBytes" to child.length(),
                            "mimeType" to inferAudioMimeFromName(name),
                            "dateModifiedSec" to modifiedSec,
                            "dateAddedSec" to modifiedSec,
                            "artworkUri" to normalizedFile,
                        ),
                    )
                }
            }
        }
    }

    private fun walkSafTree(
        rule: FolderRule,
        existingByPath: Map<String, Number>,
        activeKeys: MutableList<String>,
        outTracks: MutableList<Map<String, Any?>>,
    ) {
        val treeUri = Uri.parse(rule.rootPath)
        val directories = ArrayDeque<Pair<String, String>>()
        directories.addLast(DocumentsContract.getTreeDocumentId(treeUri) to "")
        val visited = HashSet<String>()
        val projection = arrayOf(
            Document.COLUMN_DOCUMENT_ID,
            Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_MIME_TYPE,
            Document.COLUMN_LAST_MODIFIED,
            Document.COLUMN_SIZE,
        )

        while (directories.isNotEmpty()) {
            val (parentId, parentPath) = directories.removeLast()
            if (!visited.add(parentId)) continue
            val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentId)
            val cursor = checkNotNull(activity.contentResolver.query(childrenUri, projection, null, null, null))
            cursor.use {
                check(!cursor.extras.getBoolean(DocumentsContract.EXTRA_LOADING))
                check(cursor.extras.getString(DocumentsContract.EXTRA_ERROR) == null)
                val idCol = cursor.getColumnIndexOrThrow(Document.COLUMN_DOCUMENT_ID)
                val nameCol = cursor.getColumnIndexOrThrow(Document.COLUMN_DISPLAY_NAME)
                val mimeCol = cursor.getColumnIndexOrThrow(Document.COLUMN_MIME_TYPE)
                val modifiedCol = cursor.getColumnIndex(Document.COLUMN_LAST_MODIFIED)
                val sizeCol = cursor.getColumnIndex(Document.COLUMN_SIZE)
                while (cursor.moveToNext()) {
                    val name = cursor.getString(nameCol) ?: continue
                    if (name.startsWith(".")) continue
                    val mime = cursor.getString(mimeCol).orEmpty()
                    val id = cursor.getString(idCol) ?: continue
                    val uri = DocumentsContract.buildDocumentUriUsingTree(treeUri, id)
                    val docUri = uri.toString()
                    if (mime == Document.MIME_TYPE_DIR) {
                        if (!rule.includeSubfolders) continue
                        val relativePath = if (parentPath.isEmpty()) name else "$parentPath/$name"
                        if (relativePath !in rule.excludedSubfolders && docUri !in rule.excludedSubfolders) {
                            directories.addLast(id to relativePath)
                        }
                        continue
                    }
                    if (!isSupportedAudioFile(name, mime)) continue

                    val modifiedSec = if (modifiedCol >= 0) cursor.getLong(modifiedCol) / 1000L else 0L
                    val prevMod = existingByPath[docUri]?.toLong()
                    if (modifiedSec > 0 && prevMod == modifiedSec) {
                        activeKeys.add(docUri)
                        continue
                    }

                    val meta = readSafMetadata(uri, name)
                    if (meta.isDisguisedVideo) continue

                    activeKeys.add(docUri)
                    outTracks.add(
                        mapOf(
                            "stableKey" to docUri,
                            "folderId" to rule.id,
                            "uri" to docUri,
                            "filePath" to docUri,
                            "folderPath" to rule.rootPath,
                            "title" to (meta.title ?: name.substringBeforeLast('.')),
                            "artist" to meta.artist,
                            "album" to meta.album,
                            "albumArtist" to meta.albumArtist,
                            "genre" to meta.genre,
                            "year" to meta.year,
                            "trackNumber" to meta.trackNumber,
                            "discNumber" to 1,
                            "durationMs" to meta.durationMs,
                            "bitrateKbps" to meta.bitrateKbps,
                            "sampleRateHz" to meta.sampleRateHz,
                            "channels" to 2,
                            "sizeBytes" to (if (sizeCol >= 0) cursor.getLong(sizeCol) else 0L),
                            "mimeType" to mime.ifEmpty { inferAudioMimeFromName(name) },
                            "dateModifiedSec" to modifiedSec,
                            "dateAddedSec" to modifiedSec,
                            "artworkUri" to docUri,
                        ),
                    )
                }
            }
        }
    }

    private fun readLocalFileAudioMetadata(file: File, fallbackTitle: String): SafAudioMeta {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(file.absolutePath)
            extractMetadataFromRetriever(retriever, file.name, fallbackTitle)
        } catch (_: Exception) {
            SafAudioMeta(title = fallbackTitle)
        } finally {
            try {
                retriever.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun readSafMetadata(uri: Uri, fallbackName: String): SafAudioMeta {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(activity, uri)
            extractMetadataFromRetriever(
                retriever,
                fallbackName,
                fallbackName.substringBeforeLast('.'),
            )
        } catch (_: Exception) {
            SafAudioMeta(title = fallbackName.substringBeforeLast('.'))
        } finally {
            try {
                retriever.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun extractMetadataFromRetriever(
        retriever: MediaMetadataRetriever,
        fileName: String,
        fallbackTitle: String,
    ): SafAudioMeta {
        val hasVideo = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_VIDEO)
        val hasAudio = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_AUDIO)
        val ext = fileName.substringAfterLast('.', "").lowercase()
        val disguisedVideo = hasVideo.equals("yes", ignoreCase = true) &&
            (hasAudio != "yes" || ext in AMBIGUOUS_CONTAINER_EXTENSIONS)
        if (disguisedVideo) {
            return SafAudioMeta(title = fallbackTitle, isDisguisedVideo = true)
        }
        val durationMs = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
        val bitrate = (retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_BITRATE)?.toIntOrNull() ?: 0) / 1000
        val year = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_YEAR)?.take(4)?.toIntOrNull() ?: 0
        val trackNo = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_CD_TRACK_NUMBER)
            ?.substringBefore('/')?.toIntOrNull() ?: 0
        val sampleRate = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_SAMPLERATE)?.toIntOrNull() ?: 0
        } else 0
        return SafAudioMeta(
            title = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_TITLE)
                ?.takeIf { it.isNotBlank() } ?: fallbackTitle,
            artist = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ARTIST),
            album = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ALBUM),
            albumArtist = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ALBUMARTIST),
            genre = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_GENRE),
            year = year,
            trackNumber = trackNo,
            durationMs = durationMs,
            bitrateKbps = bitrate,
            sampleRateHz = sampleRate,
        )
    }

    private fun extractThumbnailBytes(uriStr: String?, filePath: String?, sizePx: Int): ByteArray? {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && !uriStr.isNullOrBlank()) {
            try {
                val bmp = activity.contentResolver.loadThumbnail(
                    Uri.parse(uriStr),
                    Size(sizePx, sizePx),
                    null,
                )
                return compressBitmap(bmp, sizePx)
            } catch (_: Exception) {
            }
        }

        val retriever = MediaMetadataRetriever()
        try {
            if (!filePath.isNullOrBlank() && !filePath.startsWith("content://")) {
                retriever.setDataSource(filePath)
            } else if (!uriStr.isNullOrBlank()) {
                retriever.setDataSource(activity, Uri.parse(uriStr))
            } else {
                return null
            }
            val embedded = retriever.embeddedPicture ?: return null
            val decoded = BitmapFactory.decodeByteArray(embedded, 0, embedded.size) ?: return null
            return compressBitmap(decoded, sizePx)
        } catch (_: Exception) {
            return null
        } finally {
            try {
                retriever.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun compressBitmap(bitmap: Bitmap, maxEdge: Int): ByteArray {
        val ratio = minOf(maxEdge.toFloat() / bitmap.width, maxEdge.toFloat() / bitmap.height, 1.0f)
        val scaled = if (ratio < 1.0f) {
            Bitmap.createScaledBitmap(
                bitmap,
                (bitmap.width * ratio).toInt().coerceAtLeast(1),
                (bitmap.height * ratio).toInt().coerceAtLeast(1),
                true,
            )
        } else bitmap
        val out = ByteArrayOutputStream()
        scaled.compress(Bitmap.CompressFormat.JPEG, 84, out)
        if (scaled != bitmap) scaled.recycle()
        bitmap.recycle()
        return out.toByteArray()
    }

    private fun launchSafFolderPicker(result: MethodChannel.Result) {
        if (pendingPickerResult != null) {
            result.error("PICKER_ACTIVE", "Another picker is already open", null)
            return
        }
        pendingPickerResult = result
        pendingPickerMode = REQ_PICK_SAF_FOLDER
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PREFIX_URI_PERMISSION,
            )
        }
        activity.startActivityForResult(intent, REQ_PICK_SAF_FOLDER)
    }

    private fun launchFilePicker(mimeTypes: List<String>, result: MethodChannel.Result) {
        if (pendingPickerResult != null) {
            result.error("PICKER_ACTIVE", "Another picker is already open", null)
            return
        }
        pendingPickerResult = result
        pendingPickerMode = REQ_PICK_FILE
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = if (mimeTypes.size == 1) mimeTypes.first() else "*/*"
            if (mimeTypes.size > 1) {
                putExtra(Intent.EXTRA_MIME_TYPES, mimeTypes.toTypedArray())
            }
        }
        activity.startActivityForResult(intent, REQ_PICK_FILE)
    }

    private fun launchGalleryPicker(result: MethodChannel.Result) {
        if (pendingPickerResult != null) {
            result.error("PICKER_ACTIVE", "Another picker is already open", null)
            return
        }
        pendingPickerResult = result
        pendingPickerMode = REQ_PICK_FILE
        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Intent(MediaStore.ACTION_PICK_IMAGES).apply {
                type = "image/*"
            }
        } else {
            Intent(Intent.ACTION_PICK, MediaStore.Images.Media.EXTERNAL_CONTENT_URI).apply {
                type = "image/*"
            }
        }
        try {
            activity.startActivityForResult(intent, REQ_PICK_FILE)
        } catch (_: Exception) {
            val fallback = Intent(Intent.ACTION_GET_CONTENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "image/*"
            }
            try {
                activity.startActivityForResult(fallback, REQ_PICK_FILE)
            } catch (e: Exception) {
                pendingPickerResult = null
                pendingPickerMode = 0
                result.error("PICKER_UNAVAILABLE", e.message, null)
            }
        }
    }

    private fun launchSavePicker(
        fileName: String,
        mimeType: String,
        bytes: ByteArray?,
        sourcePath: String?,
        result: MethodChannel.Result,
    ) {
        if (pendingPickerResult != null) {
            result.error("PICKER_ACTIVE", "Another picker is already open", null)
            return
        }
        pendingPickerResult = result
        pendingPickerMode = REQ_SAVE_FILE
        pendingSaveBytes = bytes
        pendingSaveSourcePath = sourcePath
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = mimeType
            putExtra(Intent.EXTRA_TITLE, fileName)
        }
        activity.startActivityForResult(intent, REQ_SAVE_FILE)
    }

    fun handleActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != pendingPickerMode) return false
        val pending = pendingPickerResult
        pendingPickerResult = null
        pendingPickerMode = 0

        if (resultCode != Activity.RESULT_OK || data?.data == null) {
            pendingSaveBytes = null
            pendingSaveSourcePath = null
            pending?.success(null)
            return true
        }
        val uri = data.data!!

        when (requestCode) {
            REQ_PICK_SAF_FOLDER -> {
                val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION
                try {
                    activity.contentResolver.takePersistableUriPermission(uri, flags)
                } catch (_: SecurityException) {
                }
                val doc = DocumentFile.fromTreeUri(activity, uri)
                pending?.success(
                    mapOf(
                        "rootPath" to uri.toString(),
                        "displayName" to (doc?.name ?: uri.lastPathSegment ?: "Folder"),
                        "sourceKind" to "saf",
                    ),
                )
            }
            REQ_PICK_FILE -> {
                executor.execute {
                    val copied = copyUriToImportsCache(uri)
                    mainHandler.post { pending?.success(copied) }
                }
            }
            REQ_SAVE_FILE -> {
                val bytes = pendingSaveBytes
                val sourcePath = pendingSaveSourcePath
                pendingSaveBytes = null
                pendingSaveSourcePath = null
                executor.execute {
                    val ok = try {
                        activity.contentResolver.openOutputStream(uri)?.use { out ->
                            if (bytes != null) {
                                out.write(bytes)
                            } else if (sourcePath != null) {
                                File(sourcePath).inputStream().use { it.copyTo(out) }
                            }
                        }
                        true
                    } catch (_: Exception) {
                        false
                    }
                    mainHandler.post { pending?.success(ok) }
                }
            }
        }
        return true
    }

    private fun shareLocalFiles(
        paths: List<String>,
        mimeType: String,
        subject: String?,
        result: MethodChannel.Result,
    ) {
        if (paths.isEmpty()) {
            result.success(false)
            return
        }
        try {
            val uris = ArrayList(
                paths.map { path ->
                    val file = File(path)
                    FileProvider.getUriForFile(activity, "${activity.packageName}.fileprovider", file)
                },
            )
            val intent = if (uris.size == 1) {
                Intent(Intent.ACTION_SEND).apply {
                    putExtra(Intent.EXTRA_STREAM, uris.first())
                }
            } else {
                Intent(Intent.ACTION_SEND_MULTIPLE).apply {
                    putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
                }
            }
            intent.type = mimeType
            if (!subject.isNullOrBlank()) {
                intent.putExtra(Intent.EXTRA_SUBJECT, subject)
            }
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            activity.startActivity(Intent.createChooser(intent, subject))
            result.success(true)
        } catch (e: Exception) {
            result.error("SHARE_FAILED", e.message, null)
        }
    }

    private fun attachSessionEffects(sessionId: Int): Map<String, Any> {
        if (sessionId <= 0) {
            return mapOf("bassBoostSupported" to false, "virtualizerSupported" to false)
        }
        if (attachedAudioSessionId != sessionId) {
            releaseEffects()
            attachedAudioSessionId = sessionId
            try {
                bassBoost = BassBoost(0, sessionId)
            } catch (_: Exception) {
                bassBoost = null
            }
            try {
                virtualizer = Virtualizer(0, sessionId)
            } catch (_: Exception) {
                virtualizer = null
            }
        }
        return mapOf(
            "bassBoostSupported" to (bassBoost?.strengthSupported == true),
            "virtualizerSupported" to (virtualizer?.strengthSupported == true),
        )
    }

    private fun applyBassBoost(enabled: Boolean, strength: Int): Boolean {
        val bb = bassBoost ?: return false
        return try {
            bb.enabled = enabled
            if (bb.strengthSupported) {
                bb.setStrength(strength.coerceIn(0, 1000).toShort())
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun applyVirtualizer(enabled: Boolean, strength: Int): Boolean {
        val v = virtualizer ?: return false
        return try {
            v.enabled = enabled
            if (v.strengthSupported) {
                v.setStrength(strength.coerceIn(0, 1000).toShort())
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun releaseEffects() {
        try {
            bassBoost?.release()
        } catch (_: Exception) {
        }
        try {
            virtualizer?.release()
        } catch (_: Exception) {
        }
        bassBoost = null
        virtualizer = null
    }

    private fun resolveReadableUriToPathOrCopy(uri: Uri): String? {
        if (uri.scheme == "file") return uri.path
        return copyUriToImportsCache(uri)
    }

    private fun copyUriToImportsCache(uri: Uri): String? {
        return try {
            val name = queryDisplayName(uri) ?: "imported_${System.currentTimeMillis()}"
            val safeName = name.replace(Regex("[^A-Za-z0-9._\\-\\u0600-\\u06FF ]"), "_")
            val importsDir = File(activity.cacheDir, "imports").apply { mkdirs() }
            val dest = File(importsDir, "${System.currentTimeMillis()}_$safeName")
            activity.contentResolver.openInputStream(uri)?.use { input ->
                FileOutputStream(dest).use { output -> input.copyTo(output) }
            }
            dest.absolutePath
        } catch (_: Exception) {
            null
        }
    }

    private fun queryDisplayName(uri: Uri): String? {
        if (uri.scheme == "file") return File(uri.path ?: "").name
        activity.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0) return c.getString(idx)
            }
        }
        return uri.lastPathSegment
    }

    private fun matchBestFolderRule(trackParent: String, rules: List<FolderRule>): FolderRule? {
        var best: FolderRule? = null
        for (rule in rules) {
            val matches = if (rule.includeSubfolders) {
                trackParent == rule.rootPath || trackParent.startsWith("${rule.rootPath}/")
            } else {
                trackParent == rule.rootPath
            }
            if (!matches) continue
            val isExcluded = rule.excludedSubfolders.any { ex ->
                trackParent == ex || trackParent.startsWith("$ex/")
            }
            if (isExcluded) continue
            if (best == null || rule.rootPath.length > best.rootPath.length) {
                best = rule
            }
        }
        return best
    }

    private fun isSupportedAudioFile(pathOrName: String, mimeType: String?): Boolean {
        val cleanMime = mimeType?.trim()?.lowercase() ?: ""
        if (cleanMime.startsWith("video/") ||
            cleanMime.startsWith("image/") ||
            cleanMime.startsWith("text/")
        ) {
            return false
        }
        val slash = pathOrName.lastIndexOf('/')
        val base = if (slash >= 0) pathOrName.substring(slash + 1) else pathOrName
        val dot = base.lastIndexOf('.')
        val ext = if (dot > 0 && dot < base.length - 1) base.substring(dot + 1).lowercase() else ""
        if (ext.isNotEmpty()) {
            if (ext in VIDEO_EXTENSIONS) return false
            return ext in AUDIO_EXTENSIONS
        }
        return cleanMime.startsWith("audio/") || cleanMime in AUDIO_APPLICATION_MIMES
    }

    private fun inferAudioMimeFromName(name: String): String {
        val ext = name.substringAfterLast('.', "").lowercase()
        return when (ext) {
            "mp3", "mp2", "mp1", "mpga", "mpa" -> "audio/mpeg"
            "m4a", "m4b", "m4r", "m4p", "alac", "f4a" -> "audio/mp4"
            "aac" -> "audio/aac"
            "3ga" -> "audio/3gpp"
            "flac" -> "audio/flac"
            "ogg", "oga", "spx" -> "audio/ogg"
            "opus" -> "audio/opus"
            "mka" -> "audio/x-matroska"
            "wav", "wave" -> "audio/wav"
            "aiff", "aif", "aifc" -> "audio/aiff"
            "caf" -> "audio/x-caf"
            "wv" -> "audio/x-wavpack"
            "ape" -> "audio/x-ape"
            "wma" -> "audio/x-ms-wma"
            "amr" -> "audio/amr"
            "awb" -> "audio/amr-wb"
            else -> "audio/*"
        }
    }

    private fun normalizePath(path: String): String =
        if (path.length > 1 && path.endsWith("/")) path.dropLast(1) else path

    private fun inferVolumeLabel(path: String): String =
        if (path.startsWith("/storage/emulated/0")) "Internal Storage"
        else if (path.startsWith("/storage/")) path.removePrefix("/storage/").substringBefore('/')
        else "Device Storage"

    fun dispose() {
        stopMediaObserver()
        releaseEffects()
        executor.shutdown()
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
    }

    private data class FolderRule(
        val id: Int,
        val rootPath: String,
        val sourceKind: String,
        val includeSubfolders: Boolean,
        val excludedSubfolders: List<String>,
    )

    private data class MutableFolderAgg(
        val rootPath: String,
        val displayName: String,
        val volumeLabel: String,
        var trackCount: Int = 0,
    )

    private data class SafAudioMeta(
        val title: String? = null,
        val artist: String? = null,
        val album: String? = null,
        val albumArtist: String? = null,
        val genre: String? = null,
        val year: Int = 0,
        val trackNumber: Int = 0,
        val durationMs: Long = 0L,
        val bitrateKbps: Int = 0,
        val sampleRateHz: Int = 0,
        val isDisguisedVideo: Boolean = false,
    )

    private class ProbeBudget {
        private var deadlineNs = 0L
        private var count = 0

        fun consume(): Boolean {
            if (count == 0) deadlineNs = System.nanoTime() + 2_500_000_000L
            if (count >= MAX_METADATA_PROBES_PER_SCAN || System.nanoTime() > deadlineNs) return false
            count += 1
            return true
        }
    }

    private companion object {
        const val REQ_PERMISSIONS = 4101
        const val REQ_PICK_SAF_FOLDER = 4102
        const val REQ_PICK_FILE = 4103
        const val REQ_SAVE_FILE = 4104
        const val MAX_WALK_DEPTH = 10
        const val MAX_WALK_DIRS_PER_FOLDER = 800
        const val MAX_METADATA_PROBES_PER_SCAN = 40
        val AMBIGUOUS_CONTAINER_EXTENSIONS = setOf(
            "m4a", "m4b", "m4r", "m4p", "3ga", "f4a", "ogg", "oga", "opus", "mka", "wma", "asf",
        )
        val AUDIO_EXTENSIONS = setOf(
            "mp3", "mp2", "mp1", "mpga", "mpa",
            "m4a", "m4b", "m4r", "m4p", "aac", "alac", "3ga", "f4a",
            "ogg", "oga", "opus", "spx", "flac", "mka",
            "wav", "wave", "aiff", "aif", "aifc", "caf", "pcm", "au", "snd",
            "wv", "ape", "tta", "tak", "shn", "dsf", "dff", "dsd", "mlp",
            "wma", "amr", "awb", "ac3", "eac3", "ec3", "dts",
            "mid", "midi", "kar", "imy", "ota", "rtttl", "rtx", "xmf", "mxmf",
        )
        val VIDEO_EXTENSIONS = setOf(
            "mp4", "m4v", "mkv", "webm", "mov", "qt", "avi", "wmv", "flv", "f4v",
            "3gp", "3g2", "3gpp", "3gpp2", "ts", "mts", "m2ts", "vob",
            "mpg", "mpeg", "mpe", "mpv", "m2v", "ogv", "ogm",
            "divx", "xvid", "asf", "rm", "rmvb", "swf", "dv", "amv",
            "h264", "h265", "hevc",
        )
        val AUDIO_APPLICATION_MIMES = setOf(
            "application/ogg",
            "application/flac",
            "application/x-flac",
            "application/opus",
        )
    }
}
