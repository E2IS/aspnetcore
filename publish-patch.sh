#!/usr/bin/env bash
#
# E2IS: build the patched SignalR Java client jar and publish it to a Maven repository.
#
# Patch: ReplaySubject.create() -> ReplaySubject.createWithSize(1) in HubConnection.stream()
#        and InvocationRequest, to stop unbounded memory growth on long streams
#        (upstream issue: https://github.com/dotnet/aspnetcore/issues/63134).
#
# Lives in the repo root; builds the Java client in src/SignalR/clients/java/signalr.
#
# Usage (Git Bash on Windows, or bash on Linux/macOS), from the repo root:
#   ./publish-patch.sh                 # build + install into local Maven repo (~/.m2)
#   ./publish-patch.sh 7.0.9-patch.2   # same, with a different version
#
# Publish to a remote Maven repository (Nexus, Artifactory, GitHub Packages, Azure Artifacts...):
#   MAVEN_REPO_URL=https://nexus.example.com/repository/maven-releases \
#   MAVEN_REPO_ID=e2is-releases \
#   ./publish-patch.sh
#   MAVEN_REPO_ID must match a <server><id> in ~/.m2/settings.xml that holds the username/password.
#
# Requirements:
#   - JDK 9-14 (JDK 11 recommended). Gradle 6.5 cannot run on JDK 15+, and gradle.properties
#     uses --add-exports which JDK 8 does not understand. Set SIGNALR_JDK to point at one
#     if it is not found automatically.
#   - Maven (mvn) for remote publishing. For a local install it is optional.
#
# Consume it in an app:
#   repositories { mavenLocal() }      // or your remote repo
#   implementation 'com.microsoft.signalr:signalr:7.0.9-patch'

set -euo pipefail

VERSION="${1:-${PATCH_VERSION:-7.0.9-patch}}"
GROUP_ID="com.microsoft.signalr"
ARTIFACT_ID="signalr"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLIENT_DIR="$SCRIPT_DIR/src/SignalR/clients/java/signalr"

log()  { printf '\n==> %s\n' "$*"; }
fail() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

[ -x "$CLIENT_DIR/gradlew" ] || [ -f "$CLIENT_DIR/gradlew" ] \
    || fail "SignalR Java client not found at $CLIENT_DIR. Keep this script in the aspnetcore repo root."
cd "$CLIENT_DIR"

# ---------------------------------------------------------------- pick a JDK (9-14)
java_major() {
    local v
    v="$("$1/bin/java" -version 2>&1 | awk -F'"' '/version/ {print $2; exit}')"
    [ -n "$v" ] || { echo 0; return; }
    local major="${v%%.*}"
    if [ "$major" = "1" ]; then major="$(echo "$v" | cut -d. -f2)"; fi
    echo "$major"
}

find_jdk() {
    local c m
    for c in "${SIGNALR_JDK:-}" "${JAVA_HOME:-}" \
             /c/Program\ Files/Java/jdk-1[1-4]* \
             /c/Program\ Files/Eclipse\ Adoptium/jdk-1[1-4]* \
             /c/Program\ Files/Microsoft/jdk-1[1-4]* \
             /c/Program\ Files/Zulu/zulu-1[1-4]* \
             /c/Program\ Files/Amazon\ Corretto/jdk1[1-4]* \
             /usr/lib/jvm/*1[1-4]* \
             /Library/Java/JavaVirtualMachines/*1[1-4]*/Contents/Home; do
        [ -n "$c" ] && [ -x "$c/bin/java" ] || continue
        m="$(java_major "$c")"
        if [ "$m" -ge 9 ] && [ "$m" -le 14 ]; then echo "$c"; return 0; fi
    done
    return 1
}

JDK="$(find_jdk)" || fail "No JDK 9-14 found. Install JDK 11 and/or set SIGNALR_JDK=/path/to/jdk-11."
export JAVA_HOME="$JDK"
log "Using JDK $(java_major "$JDK") at $JDK"
log "Version: $GROUP_ID:$ARTIFACT_ID:$VERSION"

# ---------------------------------------------------------------- make sure the patch is in the source
SRC=core/src/main/java/com/microsoft/signalr
grep -q 'ReplaySubject.createWithSize(1)' "$SRC/InvocationRequest.java" \
    || fail "Patch missing in $SRC/InvocationRequest.java (expected ReplaySubject.createWithSize(1))."
grep -q 'ReplaySubject.createWithSize(1)' "$SRC/HubConnection.java" \
    || fail "Patch missing in $SRC/HubConnection.java (expected ReplaySubject.createWithSize(1))."

# ---------------------------------------------------------------- build
log "Building jar, sources jar and pom"
chmod +x ./gradlew 2>/dev/null || true
# clean runs on its own: core/build.gradle writes the pom at configuration time,
# so a clean in the same invocation would delete it again.
./gradlew :core:clean --console=plain
./gradlew :core:jar :core:sourceJar :core:generatePOM \
    -PpackageVersion="$VERSION" --console=plain

LIBS=core/build/libs
JAR="$LIBS/$ARTIFACT_ID-$VERSION.jar"
SOURCES="$LIBS/$ARTIFACT_ID-$VERSION-sources.jar"
POM="$LIBS/$ARTIFACT_ID-$VERSION.pom"
for f in "$JAR" "$SOURCES" "$POM"; do [ -f "$f" ] || fail "Build output not found: $f"; done

# ---------------------------------------------------------------- verify the compiled jar has the patch
log "Verifying patch inside $JAR"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
( cd "$TMP" && "$JAVA_HOME/bin/jar" xf "$CLIENT_DIR/$JAR" com/microsoft/signalr/InvocationRequest.class )
"$JAVA_HOME/bin/javap" -c -p "$TMP/com/microsoft/signalr/InvocationRequest.class" \
    | grep -q 'ReplaySubject.createWithSize' \
    || fail "Built jar does NOT contain the patch. Aborting."
echo "OK: jar uses ReplaySubject.createWithSize"

# ---------------------------------------------------------------- publish
if [ -n "${MAVEN_REPO_URL:-}" ]; then
    command -v mvn >/dev/null 2>&1 || fail "mvn is required to publish to $MAVEN_REPO_URL"
    [ -n "${MAVEN_REPO_ID:-}" ] || fail "Set MAVEN_REPO_ID to the <server><id> in ~/.m2/settings.xml"
    log "Deploying to $MAVEN_REPO_URL (server id: $MAVEN_REPO_ID)"
    mvn -B deploy:deploy-file \
        -Durl="$MAVEN_REPO_URL" -DrepositoryId="$MAVEN_REPO_ID" \
        -Dfile="$JAR" -DpomFile="$POM" -Dsources="$SOURCES"
    DEST="$MAVEN_REPO_URL"
elif command -v mvn >/dev/null 2>&1; then
    log "Installing into local Maven repository with mvn"
    mvn -B install:install-file -Dfile="$JAR" -DpomFile="$POM" -Dsources="$SOURCES"
    DEST="local Maven repository (~/.m2)"
else
    log "mvn not found - copying into ~/.m2 directly"
    M2="$HOME/.m2/repository/${GROUP_ID//.//}/$ARTIFACT_ID/$VERSION"
    mkdir -p "$M2"
    cp "$JAR" "$SOURCES" "$POM" "$M2/"
    DEST="$M2"
fi

log "Done: $GROUP_ID:$ARTIFACT_ID:$VERSION published to $DEST"
cat <<EOF

Use it in your app (build.gradle):
    repositories { mavenLocal() }   // or your company Maven repo
    dependencies { implementation '$GROUP_ID:$ARTIFACT_ID:$VERSION' }
EOF
