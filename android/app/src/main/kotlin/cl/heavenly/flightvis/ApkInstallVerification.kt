package cl.heavenly.flightvis

/**
 * Pure checks applied to an on-disk update APK before the system installer runs.
 */
object ApkInstallVerification {
    enum class Failure {
        /** [archivePackageName] is missing or does not match the installed app. */
        PackageName,
        /** Archive signing certificate digests do not match the installed app. */
        Signers,
        /** Archive [archiveVersionCode] does not match metadata or is not newer than installed. */
        VersionCode,
    }

    data class Params(
        val applicationId: String,
        val expectedVersionCode: Long,
        val installedVersionCode: Long,
        val installedSignerSha256: Set<String>,
        /** Platform-trusted rotation history for the installed app; must include archive signers. */
        val trustedSignerSha256: Set<String>,
        val archivePackageName: String?,
        val archiveVersionCode: Long?,
        val archiveSignerSha256: Set<String>,
    )

    /**
     * Returns the first failed check, or `null` when the archive may be installed.
     */
    fun verify(params: Params): Failure? {
        val archivePackage = params.archivePackageName
        if (archivePackage.isNullOrEmpty() || archivePackage != params.applicationId) {
            return Failure.PackageName
        }

        if (params.archiveSignerSha256.isEmpty() || params.installedSignerSha256.isEmpty()) {
            return Failure.Signers
        }
        if (params.installedSignerSha256 != params.archiveSignerSha256 ||
            !params.trustedSignerSha256.containsAll(params.archiveSignerSha256)
        ) {
            return Failure.Signers
        }

        val archiveVersion = params.archiveVersionCode
        if (archiveVersion == null ||
            archiveVersion != params.expectedVersionCode ||
            archiveVersion <= params.installedVersionCode
        ) {
            return Failure.VersionCode
        }

        return null
    }
}