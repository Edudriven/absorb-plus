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
// finalizeDsl runs after each plugin's android { ... } block, so plugins that
// hardcode an older compileSdk (e.g. file_picker) are still bumped to 36.
subprojects {
    plugins.withId("com.android.library") {
        extensions.configure<com.android.build.api.variant.LibraryAndroidComponentsExtension> {
            finalizeDsl { extension ->
                if ((extension.compileSdk ?: 0) < 36) {
                    extension.compileSdk = 36
                }
            }
        }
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
