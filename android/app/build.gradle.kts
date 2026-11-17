plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "app.leaf"
    compileSdk = 35
    defaultConfig {
        applicationId = "app.leaf"
        // JGit 7.x는 Java 17 / Android API 33+ 권장, 6.x(java.nio 사용)는 minSdk 26 이상에서 동작. 6.10 사용.
        minSdk = 26
        targetSdk = 35
        versionCode = 1
        versionName = "0.1"
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
    buildFeatures { compose = true }
    packaging {
        // JGit이 끌어오는 jar들의 메타 파일 충돌 방지
        resources.excludes += setOf("META-INF/*.SF", "META-INF/*.DSA", "META-INF/*.RSA", "META-INF/DEPENDENCIES", "META-INF/LICENSE*", "META-INF/NOTICE*", "META-INF/INDEX.LIST", "META-INF/versions/**", "plugin.properties")
    }
}

// 공용 렌더러를 원본 수정 없이 assets/leaf-renderer 로 복사한다.
val syncRenderer by tasks.registering(Copy::class) {
    from(rootProject.file("../shared/renderer/web"))
    into(layout.projectDirectory.dir("src/main/assets/leaf-renderer"))
}
val syncSample by tasks.registering(Copy::class) {
    from(rootProject.file("../shared/samples/llm-wiki"))
    into(layout.projectDirectory.dir("src/main/assets/leaf-sample"))
}
tasks.matching { it.name.startsWith("merge") && it.name.endsWith("Assets") }.configureEach { dependsOn(syncRenderer, syncSample) }

dependencies {
    implementation(platform("androidx.compose:compose-bom:2024.10.01"))
    implementation("androidx.compose.material3:material3")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.webkit:webkit:1.12.1")           // WebViewAssetLoader
    implementation("androidx.documentfile:documentfile:1.0.1") // SAF
    // 순수 Java git. SSH 없이 HTTPS + PAT만 쓰므로 jsch/sshd 계열은 넣지 않는다.
    implementation("org.eclipse.jgit:org.eclipse.jgit:6.10.0.202406032230-r") {
        exclude(group = "org.slf4j")
    }
    implementation("org.slf4j:slf4j-nop:1.7.36")
    testImplementation("junit:junit:4.13.2")
}
