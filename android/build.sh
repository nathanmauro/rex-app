#!/bin/zsh
# Builds Rex for Android and runs JVM unit tests using JDK 17.
#   ./build.sh          -> testDebugUnitTest + assemblePerf (R8, arm64, debug-signed; adb-installable)
#   ./build.sh perf     -> same as default
#   ./build.sh debug    -> testDebugUnitTest + assembleDebug (unminified dev build)
# AGP's JdkImageTransform (jlink) fails under Oracle GraalVM 21 (`jdk.internal.vm.ci not found`).
set -euo pipefail

here=${0:A:h}
export JAVA_HOME=$(/usr/libexec/java_home -v 17)
export ANDROID_HOME=${ANDROID_HOME:-/opt/homebrew/share/android-commandlinetools}

variant=perf
if [[ $# -gt 0 && ($1 == debug || $1 == perf) ]]; then
  variant=$1
  shift
fi

if [[ $variant == debug ]]; then
  "$here/gradlew" -p "$here" testDebugUnitTest assembleDebug "$@"
  echo "$here/app/build/outputs/apk/debug/app-debug.apk"
else
  "$here/gradlew" -p "$here" testDebugUnitTest assemblePerf "$@"
  echo "$here/app/build/outputs/apk/perf/app-perf.apk"
fi
