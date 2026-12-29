package dev.bistre.bistre_app

import android.content.Context
import android.system.Os
import android.system.OsConstants
import java.io.File
import java.nio.file.Files
import java.util.Locale

/**
 * Canonical path-confinement, secret-path parity, and symlink-rejection policy for Android SAF
 * mirrors and Termux staging directories.
 */
internal object SafPathPolicy {
    val SKIPPED_TREE_DIRS: Set<String> = setOf(
        ".git",
        "node_modules",
        "target",
        "build",
        ".gradle",
        ".dart_tool",
        ".idea",
        "__pycache__",
        ".venv",
        "venv",
        ".next",
        "dist",
    )

    private val FORBIDDEN_SECRET_DIRS: Set<String> = setOf(
        ".git",
        ".ssh",
        ".gnupg",
        ".aws",
        ".kube",
        ".docker",
    )

    private val FORBIDDEN_SECRET_FILES: Set<String> = setOf(
        ".env",
        ".envrc",
        ".gitmodules",
        "vault.bin",
        "id_rsa",
        "id_ed25519",
        "id_ecdsa",
        "id_dsa",
        ".npmrc",
        ".netrc",
        ".pypirc",
        "kubeconfig",
        "minisign.key",
        "key.properties",
        "secrets.yaml",
        "secrets.yml",
        "secrets.json",
        "credentials.json",
        ".htpasswd",
    )

    private val FORBIDDEN_SECRET_EXTENSIONS: Set<String> = setOf(
        "pem",
        "key",
        "p12",
        "pfx",
        "jks",
        "keystore",
        "kdbx",
    )

    private val FORBIDDEN_SHORT_NAME_PREFIXES: List<String> = listOf(
        "env", "envrc", "git", "gitmod", "ssh", "gnupg", "aws", "kube", "docker", "cred", "secret",
        "vault", "bistre", "id_rsa", "id_ed2", "id_ecd", "id_dsa", "npmrc", "netrc", "pypirc",
        "minisi", "key", "hooks", "config", "htpass",
    )

    @Volatile
    var symlinkDetectorOverride: ((File) -> Boolean)? = null

    /** Validates a single child display name from SAF or local directory listings. */
    fun isSafeChildName(rawName: String): Boolean {
        val name = rawName.trim()
        if (name.isEmpty() || name == "." || name == "..") return false
        for (ch in name) {
            if (ch == '/' || ch == '\\' || ch.code < 0x20 || ch == '\u007F') return false
        }
        return true
    }

    /** Exact Kotlin parity mirror of `crates/bistre-core/src/tools/secret_paths.rs::is_forbidden_secret_path`. */
    fun isForbiddenSecretPathKotlinParity(raw: String): Boolean {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return false
        if (trimmed.indexOf('\u0000') >= 0 ||
            trimmed.startsWith("/") ||
            trimmed.startsWith("\\") ||
            isWindowsUncOrDrivePrefix(trimmed)
        ) {
            return true
        }
        val slashNorm = trimmed.replace('\\', '/')
        val cleanSegments = mutableListOf<String>()
        for (seg in slashNorm.split('/')) {
            if (seg.isEmpty() || seg == ".") continue
            if (seg == ".." || seg.contains(':') || isWindowsReservedDeviceName(seg)) {
                return true
            }
            val winClean = seg.trimEnd('.', ' ').lowercase(Locale.ROOT)
            if (winClean.isEmpty() || winClean == "..") return true
            if (isSuspiciousShortName(winClean) || winClean in FORBIDDEN_SECRET_DIRS) {
                return true
            }
            cleanSegments.add(winClean)
        }
        if (cleanSegments.isEmpty()) return false
        return cleanSegments.any { isForbiddenFilename(it) }
    }

    private fun isWindowsUncOrDrivePrefix(trimmed: String): Boolean {
        if (trimmed.startsWith("\\\\") || trimmed.startsWith("//")) return true
        return trimmed.length >= 2 && trimmed[0].isLetter() && trimmed[1] == ':'
    }

    private fun isWindowsReservedDeviceName(segment: String): Boolean {
        val beforeAds = segment.substringBefore(':')
        val cleaned = beforeAds.trim().trimEnd('.', ' ')
        val stem = cleaned.substringBefore('.')
        val upper = stem.uppercase(Locale.ROOT)
        if (upper == "CON" || upper == "PRN" || upper == "AUX" || upper == "NUL") {
            return true
        }
        val rest = when {
            upper.startsWith("COM") -> upper.removePrefix("COM")
            upper.startsWith("LPT") -> upper.removePrefix("LPT")
            else -> return false
        }
        return rest.length == 1 && rest[0] in '0'..'9'
    }

    private fun isSuspiciousShortName(winCleanLower: String): Boolean {
        val base = winCleanLower.substringBefore('.')
        val tilde = base.indexOf('~')
        if (tilde < 0) return false
        val prefix = base.substring(0, tilde)
        val digits = base.substring(tilde + 1)
        if (digits.isEmpty() || !digits.all { it in '0'..'9' }) return false
        val cleanPrefix = prefix.trimStart('.')
        return cleanPrefix.length >= 3 && FORBIDDEN_SHORT_NAME_PREFIXES.any { p ->
            p.startsWith(cleanPrefix) || cleanPrefix.startsWith(p)
        }
    }

    private fun isForbiddenFilename(winCleanLower: String): Boolean {
        if (winCleanLower in FORBIDDEN_SECRET_FILES ||
            winCleanLower.startsWith(".env.") ||
            winCleanLower.startsWith(".envrc.") ||
            winCleanLower.startsWith("bistre_vault") ||
            winCleanLower.startsWith("bistre.sqlite") ||
            winCleanLower.startsWith("bistre.db")
        ) {
            return true
        }
        val dot = winCleanLower.lastIndexOf('.')
        if (dot > 0 && dot < winCleanLower.length - 1) {
            val ext = winCleanLower.substring(dot + 1)
            if (ext in FORBIDDEN_SECRET_EXTENSIONS) return true
        }
        return false
    }

    /** Returns `true` if [file] is a POSIX symlink (checked via `Os.lstat`, fallback `Files.isSymbolicLink`). */
    fun isSymlink(file: File): Boolean {
        symlinkDetectorOverride?.let { return it(file) }
        try {
            val st = Os.lstat(file.path)
            return OsConstants.S_ISLNK(st.st_mode)
        } catch (_: Throwable) {
            // Fall through to java.nio.file check for JVM/Robolectric unit tests or missing files.
        }
        return runCatching { Files.isSymbolicLink(file.toPath()) }.getOrDefault(false)
    }

    fun normalizeRelPath(raw: String): String? {
        val trimmed = raw.trim().replace('\\', '/')
        if (trimmed.isEmpty() || trimmed.startsWith("/")) return null
        if (trimmed.any { it.code < 0x20 || it == '\u007F' }) return null
        val parts = trimmed.split('/').filter { it.isNotEmpty() && it != "." }
        if (parts.isEmpty() || parts.any { it == ".." }) return null
        return parts.joinToString("/")
    }

    /**
     * Resolves [relPath] strictly inside [root], rejecting secret paths, skipped trees, symlinks
     * along any ancestor or target, and canonical-path escapes.
     */
    fun resolveConfinedFile(
        root: File,
        relPath: String,
        isForbiddenSecret: (String) -> Boolean,
    ): File? {
        val norm = normalizeRelPath(relPath) ?: return null
        if (isForbiddenSecret(norm)) return null
        val segments = norm.split('/')
        if (segments.any { !isSafeChildName(it) || it.lowercase(Locale.ROOT) in SKIPPED_TREE_DIRS }) {
            return null
        }
        val canonRoot = runCatching { root.canonicalFile }.getOrNull() ?: return null
        if (isSymlink(root)) return null
        var cur = canonRoot
        for (seg in segments) {
            cur = File(cur, seg)
            if (isSymlink(cur)) return null
        }
        val canonTarget = runCatching { cur.canonicalFile }.getOrNull() ?: return null
        val prefix = canonRoot.path.trimEnd(File.separatorChar) + File.separatorChar
        if (!canonTarget.path.startsWith(prefix)) return null
        return cur
    }

    /** Returns `true` when [path] points inside private app-only storage that Termux's UID cannot read. */
    fun isPrivateAppPath(context: Context, path: String): Boolean {
        val clean = path.trim()
        if (clean.isEmpty()) return false
        val canonical = runCatching { File(clean).canonicalPath }.getOrDefault(clean)
        val privateRoots = listOfNotNull(
            runCatching { context.filesDir.canonicalPath }.getOrNull(),
            runCatching { context.cacheDir.canonicalPath }.getOrNull(),
            runCatching { context.noBackupFilesDir.canonicalPath }.getOrNull(),
        )
        for (root in privateRoots) {
            val prefix = root.trimEnd(File.separatorChar) + File.separatorChar
            if (canonical == root || canonical.startsWith(prefix)) return true
        }
        val normalized = clean.replace('\\', '/')
        return normalized.startsWith("/data/user/") ||
            normalized.startsWith("/data/data/${context.packageName}/")
    }
}
