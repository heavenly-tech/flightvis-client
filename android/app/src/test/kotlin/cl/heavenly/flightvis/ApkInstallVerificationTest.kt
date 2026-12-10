package cl.heavenly.flightvis

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ApkInstallVerificationTest {
    private val baseParams = ApkInstallVerification.Params(
        applicationId = "cl.heavenly.flightvis",
        expectedVersionCode = 13L,
        installedVersionCode = 12L,
        installedSignerSha256 = setOf("aa"),
        trustedSignerSha256 = setOf("aa", "bb"),
        archivePackageName = "cl.heavenly.flightvis",
        archiveVersionCode = 13L,
        archiveSignerSha256 = setOf("aa"),
    )

    @Test
    fun verify_success() {
        assertNull(ApkInstallVerification.verify(baseParams))
    }

    @Test
    fun verify_packageNameMismatch() {
        val result = ApkInstallVerification.verify(
            baseParams.copy(archivePackageName = "evil.example"),
        )
        assertEquals(ApkInstallVerification.Failure.PackageName, result)
    }

    @Test
    fun verify_signerMismatch() {
        val result = ApkInstallVerification.verify(
            baseParams.copy(archiveSignerSha256 = setOf("zz")),
        )
        assertEquals(ApkInstallVerification.Failure.Signers, result)
    }

    @Test
    fun verify_signerNotInTrustedHistory() {
        val result = ApkInstallVerification.verify(
            baseParams.copy(
                installedSignerSha256 = setOf("aa"),
                trustedSignerSha256 = setOf("cc"),
                archiveSignerSha256 = setOf("aa"),
            ),
        )
        assertEquals(ApkInstallVerification.Failure.Signers, result)
    }

    @Test
    fun verify_versionCodeNotExpected() {
        val result = ApkInstallVerification.verify(
            baseParams.copy(archiveVersionCode = 14L),
        )
        assertEquals(ApkInstallVerification.Failure.VersionCode, result)
    }

    @Test
    fun verify_versionCodeNotNewerThanInstalled() {
        val result = ApkInstallVerification.verify(
            baseParams.copy(
                expectedVersionCode = 12L,
                archiveVersionCode = 12L,
                installedVersionCode = 12L,
            ),
        )
        assertEquals(ApkInstallVerification.Failure.VersionCode, result)
    }
}