allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

// Force all plugin subprojects to compile against SDK 36.
// This uses plugins.withId at apply-time — reliable for plugins that apply
// com.android.library synchronously in their build scripts.
// For plugins that have already self-evaluated (edge case with AGP 9+),
// the per-plugin build.gradle files themselves have compileSdk removed
// (just_audio) so they fall back to the platform default.
subprojects {
    plugins.withId("com.android.library") {
        (extensions.getByName("android") as com.android.build.gradle.LibraryExtension).compileSdk = 36
    }
}

// Old plugins still compile with Java 8 source/target, which javac warns is
// obsolete. Nothing we can fix from here, so silence that warning category.
allprojects {
    tasks.withType<JavaCompile>().configureEach {
        options.compilerArgs.add("-Xlint:-options")
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
