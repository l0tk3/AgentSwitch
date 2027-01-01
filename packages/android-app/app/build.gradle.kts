import java.util.Properties
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.kotlin.serialization)
}

// The release key, where there is one (README, "Signing"): `keystore.properties` beside `settings.gradle.kts` — never
// checked in — or the same four values from the environment (a release job). Without either a release build is signed
// with the debug key of the machine, so that anyone can still build one. Setting
// `AGENTSWITCH_ANDROID_REQUIRE_RELEASE_KEY=1` (tag releases in CI) fails closed instead of falling back to debug.
val requireReleaseKey = System.getenv("AGENTSWITCH_ANDROID_REQUIRE_RELEASE_KEY")?.trim() == "1"
val releaseKey: Map<String, String>? = run {
    val env = mapOf(
        "storeFile" to "AGENTSWITCH_ANDROID_KEYSTORE", "storePassword" to "AGENTSWITCH_ANDROID_KEYSTORE_PASSWORD",
        "keyAlias" to "AGENTSWITCH_ANDROID_KEY_ALIAS", "keyPassword" to "AGENTSWITCH_ANDROID_KEY_PASSWORD",
    )
    val file = rootProject.file("keystore.properties")
    val saved = if (file.isFile) Properties().apply { file.inputStream().use { load(it) } } else null
    val values = env.mapValues { (name, variable) -> (saved?.getProperty(name) ?: System.getenv(variable))?.trim().orEmpty() }
    val resolved = if (values.values.all { it.isNotEmpty() }) values else null
    if (requireReleaseKey && resolved == null) {
        throw GradleException("AGENTSWITCH_ANDROID_REQUIRE_RELEASE_KEY=1 requires keystore.properties or all four AGENTSWITCH_ANDROID_KEYSTORE* environment variables.")
    }
    if (resolved != null) {
        val ks = rootProject.file(resolved.getValue("storeFile"))
        if (!ks.isFile) throw GradleException("Configured Android release keystore does not exist: ${ks.path}")
    }
    resolved
}

android {
    namespace = "com.agentswitch.android"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.agentswitch.android"
        minSdk = 29
        targetSdk = 36
        versionCode = 90
        versionName = "1.8.10"
        // The libraries that carry machine code (the terminal emulator) for the phones there are —
        // 64-bit ARM — and for an emulator on an Intel machine; the 32-bit ones would only make the package larger.
        ndk {
            abiFilters += listOf("arm64-v8a", "x86_64")
        }
    }

    signingConfigs {
        releaseKey?.let { key ->
            create("release") {
                storeFile = rootProject.file(key.getValue("storeFile"))
                storePassword = key.getValue("storePassword")
                keyAlias = key.getValue("keyAlias")
                keyPassword = key.getValue("keyPassword")
            }
        }
    }

    // Termux's own native library opens a local shell, which this app never does (a terminal here is the Mac's, its
    // screen alone is drawn): left out. It is also the one library built for 4 KB pages, which Android 15 and later
    // warn about and a phone with 16 KB pages cannot load.
    packaging {
        jniLibs { excludes += "**/libtermux.so" }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            signingConfig = signingConfigs.findByName("release") ?: run {
                if (requireReleaseKey) throw GradleException("Release signing configuration missing while AGENTSWITCH_ANDROID_REQUIRE_RELEASE_KEY=1.")
                signingConfigs.getByName("debug")
            }
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    testOptions {
        unitTests.all { it.useJUnitPlatform() }
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }
}

kotlin {
    compilerOptions {
        jvmTarget = JvmTarget.JVM_17
    }
}

dependencies {
    implementation(project(":kit"))
    implementation(libs.kotlinx.coroutines.android)
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.lifecycle.process)
    implementation(platform(libs.androidx.compose.bom))
    implementation(libs.androidx.compose.ui)
    implementation(libs.androidx.compose.ui.graphics)
    implementation(libs.androidx.compose.foundation)
    implementation(libs.androidx.compose.material3)
    implementation(libs.androidx.compose.ui.tooling.preview)
    debugImplementation(libs.androidx.compose.ui.tooling)
    // A terminal's screen (docs/terminal-v0.md §0: not a terminal core of our own): Termux's emulator and renderer.
    implementation(libs.termux.terminal.view)
    // The QR scanner of the pairing flow: the camera through CameraX, the code read by ZXing (no Google Play services).
    implementation(libs.androidx.camera.core)
    implementation(libs.androidx.camera.camera2)
    implementation(libs.androidx.camera.lifecycle)
    implementation(libs.androidx.camera.view)
    implementation(libs.zxing.core)
    // The home screen's Channels widget (docs/app-v0.md §6) and its refresh while the app is away.
    implementation(libs.androidx.glance.appwidget)
    implementation(libs.androidx.work.runtime)

    testImplementation(kotlin("test-junit5"))
    testImplementation(libs.junit.jupiter)
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

// Settings › About › 开源许可 (OpenSourceLicenses.kt) lists every library a release carries, by its license, from
// `assets/licenses/libraries.txt`, and the files of others the app bundles from `bundled.txt`. Both are checked here, and
// a release build runs this: the libraries against what the release build actually resolves — what `kit` and `app`
// bring in, every library they bring in in turn, platforms (BOMs, which carry nothing) left out — so a library added,
// removed or moved to another version fails it until the list says so; every font in `res/font` against `bundled.txt`;
// and each line as the page reads it (no line it would skip): its columns, each library once, at least one license
// and not only a notice, every text it names there and not empty, and no text in the folder that nothing names.
abstract class CheckOpenSourceLicenses : DefaultTask() {
    @get:Input abstract val shipped: SetProperty<String>
    @get:InputDirectory @get:PathSensitive(PathSensitivity.RELATIVE) abstract val licenses: DirectoryProperty
    @get:InputDirectory @get:PathSensitive(PathSensitivity.RELATIVE) abstract val fonts: DirectoryProperty
    @get:OutputFile abstract val stamp: RegularFileProperty

    @TaskAction
    fun check() {
        val folder = licenses.get().asFile
        val problems = mutableListOf<String>()
        fun lines(name: String) = File(folder, name).readLines().withIndex()
            .filter { (_, line) -> line.isNotBlank() && !line.trimStart().startsWith("#") }
            .map { (i, line) -> "$name:${i + 1}" to line }
        val named = mutableSetOf<String>()
        fun texts(where: String, column: String) {
            val texts = column.split(' ')
            if (texts.any { it.isEmpty() }) problems += "$where: the texts are one space apart"
            if (texts.none { it.isNotEmpty() && !it.startsWith("NOTICE") }) problems += "$where: no license, only a notice or nothing"
            for (text in texts.filter { it.isNotEmpty() }) {
                named += text
                val file = File(folder, "$text.txt")
                if (!file.isFile || file.readText().isBlank()) problems += "$where: $text.txt is not there or is empty"
            }
        }

        val listed = mutableSetOf<String>()
        for ((where, line) in lines("libraries.txt")) {
            val columns = line.split('\t')
            val coordinate = columns[0].split(':')
            if (columns.size != 2 || coordinate.size != 3 || coordinate.any { it.isEmpty() || it != it.trim() }) {
                problems += "$where: not `group:name:version<TAB>texts`"
                continue
            }
            if (!listed.add(columns[0])) problems += "$where: ${columns[0]} is listed again"
            texts(where, columns[1])
        }
        val bundled = mutableSetOf<String>()
        for ((where, line) in lines("bundled.txt")) {
            val columns = line.split('\t')
            if (columns.size != 4 || columns.take(3).any { it.isEmpty() || it != it.trim() }) {
                problems += "$where: not `path<TAB>name<TAB>version<TAB>texts`"
                continue
            }
            if (!bundled.add(columns[0])) problems += "$where: ${columns[0]} is listed again"
            if (!File(fonts.get().asFile.parentFile.parentFile, columns[0]).isFile) problems += "$where: app/src/main/${columns[0]} is not there"
            texts(where, columns[3])
        }
        val fontFiles = fonts.get().asFile.listFiles().orEmpty().filter { it.isFile }.map { "res/font/${it.name}" }
        for (font in fontFiles - bundled) problems += "bundled.txt: $font is not listed"
        for (shippedOne in shipped.get() - listed) problems += "libraries.txt: not listed: $shippedOne"
        for (extra in listed - shipped.get()) problems += "libraries.txt: not carried: $extra"
        val unnamed = folder.listFiles().orEmpty().map { it.name }
            .filter { it != "libraries.txt" && it != "bundled.txt" && (!it.endsWith(".txt") || it.removeSuffix(".txt") !in named) }
        for (file in unnamed.sorted()) problems += "$file: no line names it"

        if (problems.isNotEmpty()) throw GradleException(
            "assets/licenses is not what a release carries (Settings › About › 开源许可):\n" + problems.joinToString("") { "  $it\n" },
        )
        stamp.get().asFile.writeText((listed.sorted() + bundled.sorted()).joinToString("\n"))
    }
}

val checkOpenSourceLicenses = tasks.register<CheckOpenSourceLicenses>("checkOpenSourceLicenses") {
    licenses.set(layout.projectDirectory.dir("src/main/assets/licenses"))
    fonts.set(layout.projectDirectory.dir("src/main/res/font"))
    stamp.set(layout.buildDirectory.file("licenses/checked.txt"))
    shipped.set(
        configurations.named("releaseRuntimeClasspath").flatMap { it.incoming.resolutionResult.rootComponent }.map { root ->
            val seen = mutableSetOf<ResolvedComponentResult>()
            val queue = ArrayDeque(listOf(root))
            while (queue.isNotEmpty()) {
                val component = queue.removeFirst()
                if (!seen.add(component)) continue
                component.dependencies.filterIsInstance<ResolvedDependencyResult>().forEach { queue.add(it.selected) }
            }
            seen.mapNotNull { component ->
                val id = component.id as? ModuleComponentIdentifier ?: return@mapNotNull null
                val platform = component.variants.isNotEmpty() && component.variants.all { variant ->
                    variant.attributes.keySet().any { key ->
                        key.name == Category.CATEGORY_ATTRIBUTE.name && variant.attributes.getAttribute(key).toString().let { it == Category.REGULAR_PLATFORM || it == Category.ENFORCED_PLATFORM }
                    }
                }
                if (platform) null else "${id.group}:${id.module}:${id.version}"
            }.toSet()
        },
    )
}
tasks.matching { it.name == "preReleaseBuild" }.configureEach { dependsOn(checkOpenSourceLicenses) }
tasks.named("check") { dependsOn(checkOpenSourceLicenses) }
