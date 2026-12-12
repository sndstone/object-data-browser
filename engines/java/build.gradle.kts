plugins {
    application
}

repositories {
    mavenCentral()
}

dependencies {
    implementation(platform("software.amazon.awssdk:bom:2.41.29"))
    implementation("software.amazon.awssdk:s3")
    implementation("software.amazon.awssdk:sts")
    implementation("software.amazon.awssdk:sso")
    implementation("software.amazon.awssdk:ssooidc")
    implementation("software.amazon.awssdk:apache-client")
    implementation("com.fasterxml.jackson.core:jackson-databind:2.19.2")
    implementation("net.java.dev.jna:jna-platform:5.18.1")
}

application {
    mainClass.set("com.example.s3browser.Main")
}

java {
    toolchain {
        languageVersion.set(JavaLanguageVersion.of(21))
    }
}

// Dependency-free regression checks; no test framework is needed by this engine.
val transferRegressionTest by tasks.registering(JavaExec::class) {
    dependsOn(tasks.testClasses)
    classpath = sourceSets["test"].runtimeClasspath
    mainClass.set("com.example.s3browser.TransferRegressionTest")
}

tasks.test {
    dependsOn(transferRegressionTest)
    // The executable harness is run above, rather than discovered as a JUnit test.
    exclude("**/TransferRegressionTest*.class")
}
