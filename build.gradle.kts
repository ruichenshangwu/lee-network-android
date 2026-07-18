@file:Suppress("UNUSED_VARIABLE")

import com.android.build.gradle.AppExtension
import com.android.build.gradle.BaseExtension
import java.net.URL
import java.security.KeyStore
import java.util.*

buildscript {
    repositories {
        mavenCentral()
        google()
        maven("https://raw.githubusercontent.com/MetaCubeX/maven-backup/main/releases")
    }
    dependencies {
        classpath(libs.build.android)
        classpath(libs.build.kotlin.common)
        classpath(libs.build.kotlin.serialization)
        classpath(libs.build.ksp)
        classpath(libs.build.golang)
    }
}

subprojects {
    repositories {
        mavenCentral()
        google()
        maven("https://raw.githubusercontent.com/MetaCubeX/maven-backup/main/releases")
    }

    val isApp = name == "app"

    apply(plugin = if (isApp) "com.android.application" else "com.android.library")

    fun queryConfigProperty(key: String): Any? {
        val localProperties = Properties()
        val localPropertiesFile = rootProject.file("local.properties")
        if (localPropertiesFile.exists()) {
            localProperties.load(localPropertiesFile.inputStream())
        } else {
            return null
        }
        return localProperties.getProperty(key)
    }

    extensions.configure<BaseExtension> {
        buildFeatures.buildConfig = true
        defaultConfig {
            if (isApp) {
                val customApplicationId = queryConfigProperty("custom.application.id") as? String?
                applicationId = customApplicationId.takeIf { it?.isNotBlank() == true } ?: "com.github.metacubex.clash"
            }

            project.name.let { name ->
                namespace = if (name == "app") "com.github.kr328.clash"
                else "com.github.kr328.clash.$name"
            }

            minSdk = 21
            targetSdk = 35

            versionName = "2.11.32"
            versionCode = 211032

            resValue("string", "release_name", "v$versionName")
            resValue("integer", "release_code", "$versionCode")

            ndk {
                abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86", "x86_64")
            }

            externalNativeBuild {
                cmake {
                    abiFilters("arm64-v8a", "armeabi-v7a", "x86", "x86_64")
                }
            }

            if (!isApp) {
                consumerProguardFiles("consumer-rules.pro")
            } else {
                setProperty("archivesBaseName", "cmfa-$versionName")
            }
        }

        ndkVersion = "29.0.14206865"

        compileSdkVersion(defaultConfig.targetSdk!!)

        if (isApp) {
            packagingOptions {
                resources {
                    excludes.add("DebugProbesKt.bin")
                }
            }
        }

        productFlavors {
            flavorDimensions("feature")

            val removeSuffix = (queryConfigProperty("remove.suffix") as? String)?.toBoolean() == true

            create("alpha") {
                isDefault = true
                dimension = flavorDimensionList[0]
                if (!removeSuffix) {
                    versionNameSuffix = ".Alpha"
                }


                buildConfigField("boolean", "PREMIUM", "Boolean.parseBoolean(\"false\")")

                resValue("string", "launch_name", "@string/launch_name_alpha")
                resValue("string", "application_name", "@string/application_name_alpha")

                if (isApp && !removeSuffix) {
                    applicationIdSuffix = ".alpha"
                }
            }

            create("meta") {

                dimension = flavorDimensionList[0]
                if (!removeSuffix) {
                    versionNameSuffix = ".Meta"
                }

                buildConfigField("boolean", "PREMIUM", "Boolean.parseBoolean(\"false\")")

                resValue("string", "launch_name", "@string/launch_name_meta")
                resValue("string", "application_name", "@string/application_name_meta")

                if (isApp && !removeSuffix) {
                    applicationIdSuffix = ".meta"
                }
            }
        }

        sourceSets {
            getByName("meta") {
                java.srcDirs("src/foss/java")
            }
            getByName("alpha") {
                java.srcDirs("src/foss/java")
            }
        }

        val signingPropertiesFile = rootProject.file("signing.properties")
        val releaseSigningProperties = Properties().apply {
            if (isApp && signingPropertiesFile.isFile) {
                signingPropertiesFile.inputStream().use(this::load)
            }
        }
        val requiredSigningProperties = listOf(
            "keystore.path",
            "keystore.password",
            "key.alias",
            "key.password",
        )

        fun releaseSigningStructureError(): String? {
            if (!signingPropertiesFile.isFile) {
                return "Release signing configuration error: signing.properties is missing."
            }

            val missingProperties = requiredSigningProperties.filter {
                releaseSigningProperties.getProperty(it).isNullOrBlank()
            }
            if (missingProperties.isNotEmpty()) {
                return "Release signing configuration error: missing required field(s): ${missingProperties.joinToString()}."
            }

            val keystoreFile = rootProject.file(releaseSigningProperties.getProperty("keystore.path"))
            if (!keystoreFile.isFile) {
                return "Release signing configuration error: keystore.path does not point to an existing file."
            }

            return null
        }

        fun releaseSigningContentError(): String? {
            releaseSigningStructureError()?.let { return it }

            val keystoreFile = rootProject.file(releaseSigningProperties.getProperty("keystore.path"))
            val storePassword = releaseSigningProperties.getProperty("keystore.password").toCharArray()
            val keyAlias = releaseSigningProperties.getProperty("key.alias")
            val keyPassword = releaseSigningProperties.getProperty("key.password").toCharArray()
            val keyStoreTypes = linkedSetOf(KeyStore.getDefaultType(), "JKS", "PKCS12")
            var loadedKeyStore: KeyStore? = null

            for (keyStoreType in keyStoreTypes) {
                try {
                    loadedKeyStore = KeyStore.getInstance(keyStoreType).apply {
                        keystoreFile.inputStream().use { load(it, storePassword) }
                    }
                    break
                } catch (_: Exception) {
                    // Try the next supported keystore type without exposing credentials.
                }
            }

            val keyStore = loadedKeyStore
                ?: return "Release signing configuration error: keystore file is invalid or keystore.password is incorrect."
            if (!keyStore.containsAlias(keyAlias)) {
                return "Release signing configuration error: key.alias does not exist in the keystore."
            }
            if (!keyStore.isKeyEntry(keyAlias)) {
                return "Release signing configuration error: key.alias is not a private key entry."
            }

            return try {
                if (keyStore.getKey(keyAlias, keyPassword) == null) {
                    "Release signing configuration error: key.alias does not resolve to a private key."
                } else {
                    null
                }
            } catch (_: Exception) {
                "Release signing configuration error: key.password is incorrect or the private key is invalid."
            }
        }

        signingConfigs {
            if (isApp && releaseSigningStructureError() == null) {
                create("release") {
                    storeFile = rootProject.file(releaseSigningProperties.getProperty("keystore.path"))
                    storePassword = releaseSigningProperties.getProperty("keystore.password")
                    keyAlias = releaseSigningProperties.getProperty("key.alias")
                    keyPassword = releaseSigningProperties.getProperty("key.password")
                }
            }
        }

        if (isApp) {
            val appProject = project
            gradle.taskGraph.whenReady {
                val releaseBuildRequested = allTasks.any {
                    it.project == appProject && it.name.contains("Release", ignoreCase = true)
                }
                if (releaseBuildRequested) {
                    releaseSigningContentError()?.let { throw GradleException(it) }
                }
            }
        }

        buildTypes {
            named("release") {
                isMinifyEnabled = isApp
                isShrinkResources = isApp
                if (isApp) {
                    signingConfig = signingConfigs.findByName("release")
                }
                proguardFiles(
                    getDefaultProguardFile("proguard-android-optimize.txt"),
                    "proguard-rules.pro"
                )
            }
            named("debug") {
                versionNameSuffix = ".debug"
            }
        }

        buildFeatures.apply {
            dataBinding {
                isEnabled = name != "hideapi"
            }
        }

        if (isApp) {
            this as AppExtension

            splits {
                abi {
                    isEnable = true
                    isUniversalApk = true
                    reset()
                    include("arm64-v8a", "armeabi-v7a", "x86", "x86_64")
                }
            }
        }

        compileOptions {
            sourceCompatibility = JavaVersion.VERSION_21
            targetCompatibility = JavaVersion.VERSION_21
        }
    }
}

task("clean", type = Delete::class) {
    delete(rootProject.buildDir)
}

tasks.wrapper {
    distributionType = Wrapper.DistributionType.ALL

    doLast {
        val sha256 = URL("$distributionUrl.sha256").openStream()
            .use { it.reader().readText().trim() }

        file("gradle/wrapper/gradle-wrapper.properties")
            .appendText("distributionSha256Sum=$sha256")
    }
}
