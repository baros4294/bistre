package dev.bistre.bistre_app

import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import java.io.File

/**
 * The file viewer's and the update's Android actions (`A-106`, `3C P2-1`).
 *
 * A file leaves the app only as a `content://` URI from the app's FileProvider
 * (`res/xml/shared_paths.xml`), strictly confined to canonical paths inside
 * `filesDir/bistre_data/attachments/` or `cacheDir/shared_exports/` (never exposing
 * `cacheDir/saf_exports/` DB backups, private `filesDir` roots, or symlinks).
 */
object ViewerFiles {
    /**
     * Canonicalizes [path] and verifies it is a regular non-symlink file inside the viewer-allowed
     * FileProvider roots (`bistre_data/attachments/` or `cacheDir/shared_exports/`).
     */
    internal fun resolveAllowedViewerFile(context: Context, path: String): File? {
        val clean = path.trim()
        if (clean.isEmpty() || clean.indexOf('\u0000') >= 0) return null
        val rawFile = File(clean)
        if (SafWorkspaceMirror.isSymlink(rawFile)) return null
        val canonical = runCatching { rawFile.canonicalFile }.getOrNull() ?: return null
        if (!canonical.isFile || SafWorkspaceMirror.isSymlink(canonical)) return null
        val allowedRoots = listOf(
            File(context.filesDir, "bistre_data/attachments"),
            File(context.cacheDir, SharedFiles.SHARED_EXPORTS_DIR),
        ).mapNotNull { root ->
            runCatching { root.canonicalPath.trimEnd(File.separatorChar) + File.separatorChar }
                .getOrNull()
        }
        return if (allowedRoots.any { prefix -> canonical.path.startsWith(prefix) }) {
            canonical
        } else {
            null
        }
    }

    /** Opens [path] in the app the user picks; false when outside allowed roots or no app opens it. */
    fun openInApp(context: Context, path: String): Boolean {
        val file = resolveAllowedViewerFile(context, path) ?: return false
        val uri = sharedUri(context, file) ?: return false
        val view = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mimeOf(file))
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        return runCatching { context.startActivity(Intent.createChooser(view, null)) }
            .onFailure { Log.w("Bistre", "file not opened: ${it.message}") }
            .isSuccess
    }

    /** Puts the picture at [path] on the clipboard; false when outside allowed roots. */
    fun copyPicture(context: Context, path: String): Boolean {
        val file = resolveAllowedViewerFile(context, path) ?: return false
        val uri = sharedUri(context, file) ?: return false
        val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            ?: return false
        clipboard.setPrimaryClip(ClipData.newUri(context.contentResolver, file.name, uri))
        return true
    }

    /**
     * Checks `canRequestPackageInstalls()` (opening `ACTION_MANAGE_UNKNOWN_APP_SOURCES` when
     * denied) before opening the system installer on the verified update APK (`3C P2-1`).
     * Only non-symlink `bistre.apk` inside `bistre_data/ota_staging/` qualifies.
     */
    fun installUpdate(context: Context, path: String): Boolean {
        val rawFile = File(path.trim())
        if (SafWorkspaceMirror.isSymlink(rawFile)) return false
        val staging = runCatching {
            File(context.filesDir, "bistre_data/ota_staging").canonicalPath.trimEnd(File.separatorChar) +
                File.separatorChar
        }.getOrNull() ?: return false
        val file = runCatching { rawFile.canonicalFile }.getOrNull() ?: return false
        if (!file.isFile || file.name != "bistre.apk" || !file.path.startsWith(staging)) return false

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !context.packageManager.canRequestPackageInstalls()
        ) {
            val settingsIntent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${context.packageName}"),
            ).apply {
                if (context !is Activity) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            runCatching { context.startActivity(settingsIntent) }
                .onFailure { Log.w("Bistre", "unknown-sources settings not opened: ${it.message}") }
            return false
        }

        val uri = sharedUri(context, file) ?: return false
        val install = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return runCatching { context.startActivity(install) }
            .onFailure { Log.w("Bistre", "installer not opened: ${it.message}") }
            .isSuccess
    }

    private fun sharedUri(context: Context, file: File): Uri? =
        runCatching { FileProvider.getUriForFile(context, "${context.packageName}.files", file) }
            .onFailure { Log.w("Bistre", "file not shared: ${it.message}") }
            .getOrNull()

    private fun mimeOf(file: File): String =
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase()) ?: "*/*"
}
