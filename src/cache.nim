# Build cache normalization: thread-safe ccache PATH shims, prefix-map env, sccache, and uv clone helpers.

import std/[os, strutils]
import config

const
  CcacheShimTools* = ["cc", "c++", "clang", "clang++", "gcc", "g++"]
  ShimPerms = {
    fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec,
    fpOthersRead, fpOthersExec
  }
  CcacheShimScript = """#!/bin/sh
set -eu
TOOL="$(basename "$0")"
case "$0" in
  */*)
    SHIM_RAW="$(dirname "$0")"
    SHIM_DIR="$(cd "$SHIM_RAW" 2>/dev/null && pwd -P || printf '%s' "$SHIM_RAW")"
    SHIM_LOGICAL="$(cd "$SHIM_RAW" 2>/dev/null && pwd || printf '%s' "$SHIM_RAW")"
    ;;
  *)
    SHIM_DIR="${VINE_CACHE_SHIM_DIR:-}"
    SHIM_LOGICAL="$SHIM_DIR"
    ;;
esac

NEW_PATH=""
FIRST=1
REST="${PATH:-}"
while :; do
  case "$REST" in
    *:*)
      ENTRY="${REST%%:*}"
      REST="${REST#*:}"
      HAS_MORE=1
      ;;
    *)
      ENTRY="$REST"
      HAS_MORE=0
      ;;
  esac
  ENTRY_TRIM="${ENTRY%/}"
  if [ -z "$SHIM_DIR" ] || { [ "$ENTRY_TRIM" != "${SHIM_DIR%/}" ] && [ "$ENTRY_TRIM" != "${SHIM_LOGICAL%/}" ]; }; then
    if [ "$FIRST" -eq 1 ]; then
      NEW_PATH="$ENTRY"
      FIRST=0
    else
      NEW_PATH="$NEW_PATH:$ENTRY"
    fi
  fi
  [ "$HAS_MORE" -eq 0 ] && break
done
export PATH="$NEW_PATH"

REAL_TOOL="$(command -v "$TOOL" 2>/dev/null || true)"
if [ -z "$REAL_TOOL" ] || [ ! -x "$REAL_TOOL" ]; then
  echo "vine ccache shim: '$TOOL' not found in PATH" >&2
  exit 127
fi

IS_COMPILE=0
for arg in "$@"; do
  if [ "$arg" = "-c" ]; then
    IS_COMPILE=1
    break
  fi
done

if [ "$IS_COMPILE" -eq 0 ]; then
  exec "$REAL_TOOL" "$@"
fi

MAP1=""
MAP2=""
if [ -n "${VINE_PREFIX_MAP_FLAG:-}" ]; then
  if [ -n "${VINE_SRC_ROOT:-}" ]; then
    MAP1="${VINE_PREFIX_MAP_FLAG}=${VINE_SRC_ROOT}=/vine-src"
  fi
  if [ -n "${VINE_SRC_REALROOT:-}" ] && [ "$VINE_SRC_REALROOT" != "${VINE_SRC_ROOT:-}" ]; then
    if [ -z "$MAP1" ]; then
      MAP1="${VINE_PREFIX_MAP_FLAG}=${VINE_SRC_REALROOT}=/vine-src"
    else
      MAP2="${VINE_PREFIX_MAP_FLAG}=${VINE_SRC_REALROOT}=/vine-src"
    fi
  fi
fi

if [ -z "${VINE_CCACHE_WRAPPED:-}" ] && [ -n "${VINE_CCACHE_BIN:-}" ] && [ -x "$VINE_CCACHE_BIN" ]; then
  export VINE_CCACHE_WRAPPED=1
  if [ -n "$MAP2" ]; then
    exec "$VINE_CCACHE_BIN" "$REAL_TOOL" "$MAP1" "$MAP2" "$@"
  elif [ -n "$MAP1" ]; then
    exec "$VINE_CCACHE_BIN" "$REAL_TOOL" "$MAP1" "$@"
  else
    exec "$VINE_CCACHE_BIN" "$REAL_TOOL" "$@"
  fi
else
  if [ -n "$MAP2" ]; then
    exec "$REAL_TOOL" "$MAP1" "$MAP2" "$@"
  elif [ -n "$MAP1" ]; then
    exec "$REAL_TOOL" "$MAP1" "$@"
  else
    exec "$REAL_TOOL" "$@"
  fi
fi
"""

var shimTempSeq {.global.}: int = 0

proc getCcacheShimDir*(): string =
  let envDir = getEnv("VINE_CACHE_SHIM_DIR", "").strip()
  if envDir.len > 0:
    return envDir.normalizedPath
  let xdg = getEnv("XDG_CACHE_HOME", "").strip()
  let cacheBase = if xdg.len > 0: xdg else: getHomeDir() / ".cache"
  result = (cacheBase / "vine" / "ccache-shims").normalizedPath

proc ensureCcacheShims*(shimDir: string): bool =
  when not defined(posix):
    return false
  else:
    if shimDir.len == 0:
      return false
    try:
      createDir(shimDir)
      for tool in CcacheShimTools:
        let targetPath = shimDir / tool
        var needsWrite = true
        if fileExists(targetPath):
          try:
            if readFile(targetPath) == CcacheShimScript:
              let perms = getFilePermissions(targetPath)
              if fpUserExec in perms:
                needsWrite = false
              else:
                setFilePermissions(targetPath, ShimPerms)
                needsWrite = false
          except CatchableError:
            needsWrite = true
        if needsWrite:
          inc shimTempSeq
          let tmpPath = shimDir / (".tmp-" & tool & "-" & $getCurrentProcessId() & "-" & $shimTempSeq)
          try:
            writeFile(tmpPath, CcacheShimScript)
            setFilePermissions(tmpPath, ShimPerms)
            moveFile(tmpPath, targetPath)
            setFilePermissions(targetPath, ShimPerms)
          except CatchableError:
            if fileExists(tmpPath):
              try: removeFile(tmpPath)
              except CatchableError: discard
            return false
      return true
    except CatchableError:
      return false

proc resolvePrefixMapFlag*(mode: string): string =
  case mode.strip().toLowerAscii
  of "debug": "-fdebug-prefix-map"
  of "file": "-ffile-prefix-map"
  else: ""

proc buildBuildCacheEnv*(workingDir: string, cfg: VineConfig): seq[(string, string)] =
  result = @[]
  if not cfg.cacheEnabled or workingDir.len == 0:
    return result

  let rawRoot = workingDir.normalizedPath
  var realRoot = rawRoot
  try:
    if dirExists(rawRoot) or symlinkExists(rawRoot):
      realRoot = expandFilename(rawRoot).normalizedPath
  except CatchableError:
    realRoot = rawRoot

  when defined(posix):
    if cfg.cacheCcache != "off":
      let ccachePath = findExe("ccache")
      if ccachePath.len > 0:
        let shimDir = getCcacheShimDir()
        if ensureCcacheShims(shimDir):
          let curPath = getEnv("PATH", "")
          let pathEntries = if curPath.len > 0: curPath.split(PathSep) else: @[]
          var hasShim = false
          for entry in pathEntries:
            if entry == shimDir:
              hasShim = true
              break
          let newPath = if hasShim: curPath
                        elif curPath.len > 0: shimDir & $PathSep & curPath
                        else: shimDir
          result.add(("PATH", newPath))
          result.add(("VINE_CCACHE_BIN", ccachePath))
          result.add(("VINE_SRC_ROOT", rawRoot))
          result.add(("VINE_SRC_REALROOT", realRoot))
          result.add(("VINE_PREFIX_MAP_FLAG", resolvePrefixMapFlag(cfg.cachePrefixMap)))
        result.add(("CCACHE_BASEDIR", realRoot))
        result.add(("CCACHE_NOHASHDIR", "1"))
        result.add(("CMAKE_C_COMPILER_LAUNCHER", "ccache"))
        result.add(("CMAKE_CXX_COMPILER_LAUNCHER", "ccache"))

  if fileExists(rawRoot / "Cargo.toml") and cfg.cacheSccache != "off":
    let sccachePath = findExe("sccache")
    if sccachePath.len > 0:
      result.add(("RUSTC_WRAPPER", sccachePath))
      let remapFlag = "--remap-path-prefix=" & realRoot & "=/vine-src"
      let existingFlags = getEnv("CARGO_ENCODED_RUSTFLAGS", "")
      let newFlags = if existingFlags.len == 0: remapFlag
                     elif remapFlag in existingFlags.split('\x1f'): existingFlags
                     else: existingFlags & "\x1f" & remapFlag
      result.add(("CARGO_ENCODED_RUSTFLAGS", newFlags))

  if (fileExists(rawRoot / "go.mod") or fileExists(rawRoot / "go.work")) and cfg.cacheGoTrimpath:
    let existingGoFlags = getEnv("GOFLAGS", "").strip()
    var hasTrimpath = false
    for tok in existingGoFlags.splitWhitespace():
      if tok == "-trimpath" or tok.startsWith("-trimpath="):
        hasTrimpath = true
        break
    let newGoFlags = if existingGoFlags.len == 0: "-trimpath"
                     elif hasTrimpath: existingGoFlags
                     else: existingGoFlags & " -trimpath"
    result.add(("GOFLAGS", newGoFlags))

  if getEnv("UV_LINK_MODE", "").len == 0:
    result.add(("UV_LINK_MODE", "clone"))
