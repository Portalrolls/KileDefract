#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

swiftc \
  -I Sources/Core/Zip/include \
  -lz \
  Sources/Core/Zip/KDZip.swift \
  Sources/Core/Zip/KDZipWriter.swift \
  Sources/Core/MachO/KDMachO.swift \
  Sources/Core/APK/KDBinaryXML.swift \
  Sources/Core/APK/KDResourceTable.swift \
  Sources/Core/APK/KDApkAnalyzer.swift \
  Tests/main.swift \
  Tests/ZipTests.swift \
  Tests/MachOTests.swift \
  Tests/ApkTests.swift \
  -o /tmp/kdtests

/tmp/kdtests
