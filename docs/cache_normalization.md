# Vine Polyglot Build Cache Normalization

> **Shared Zero-Cost Compilation Caches Across Isolated Strands**  
> *A technical reference for runtime build-cache injection in `gate` / `submit` / `weave`, thread-safe `ccache` PATH shims, prefix-map normalization, `sccache` / Cargo sharing, `uv` clone links, and non-destructive `.envrc` generation.*

---

## 1. The Multi-Strand Cache Problem

When parallel AI agents spin up isolated strands, default compiler behaviors create severe performance degradation:
1. **Redundant Compilation**: Every strand recompiles dependencies from scratch, wasting CPU minutes.
2. **Path Hash Busting**: Absolute paths in debug info and `__FILE__` / preprocessor expansion bust compiler cache hit rates (`ccache`, `sccache`).
3. **Cross-Strand Corruption**: Sharing a global `NIMCACHE` across concurrent Nim builds causes object/header races, and setting `CCACHE_BASEDIR` to the parent directory of strands can leak mismatched paths across symlinks (`/tmp` vs `/private/tmp`, `/var` vs `/private/var` on macOS).

Vine solves this at **both** runtime (`vine gate`, `vine submit`, `vine weave`) via `buildBuildCacheEnv` (`src/cache.nim`) and shell provisioning (`vine new`) via non-destructive `.envrc` chaining.

---

## 2. Runtime Env Injection & `[cache]` Configuration

During `vine gate`, `vine submit`, and `vine weave` (including isolated `evalDir` epic-to-main evaluation), Vine calls `buildBuildCacheEnv(workingDir, cfg)` and passes the resulting overrides directly to build/test subprocesses (`execCmdExWithTimeout`).

### Configuration (`vine.toml` & Environment Overrides)

```toml
[cache]
enabled = true
ccache = "auto"      # "auto" | "off"
prefix_map = "debug" # "debug" (-fdebug-prefix-map) | "file" (-ffile-prefix-map) | "off"
sccache = "auto"     # "auto" | "off"
go_trimpath = true   # true | false
```

Environment variable overrides (highest precedence):
- `VINE_CACHE_DISABLE=1` / `VINE_CACHE_ENABLED=false` — disables all runtime cache injection.
- `VINE_CACHE_CCACHE=auto|off`
- `VINE_CACHE_PREFIX_MAP=debug|file|off`
- `VINE_CACHE_SCCACHE=auto|off`
- `VINE_CACHE_GO_TRIMPATH=true|false`
- `VINE_CACHE_SHIM_DIR=/path/to/shims` — overrides the default shim directory (`${XDG_CACHE_HOME:-$HOME/.cache}/vine/ccache-shims`).

---

## 3. Polyglot Compiler Normalization Mechanics

### A. C / C++ (`ccache` PATH Shims & Prefix Mapping)
On POSIX hosts when `ccache` is installed and `cache.ccache != "off"`:
1. **Atomic Thread-Safe Shims**: `ensureCcacheShims` atomically writes `0755` POSIX `/bin/sh` shims for `cc`, `c++`, `clang`, `clang++`, `gcc`, and `g++` (via temp file + `moveFile`) into `getCcacheShimDir()` and prepends that directory to `PATH`.
2. **Recursion & Link-Time Safety**:
   - Each shim strips its own `SHIM_DIR` from `PATH`, resolves `REAL_TOOL` via `command -v`, and guards `ccache` execution with `VINE_CCACHE_WRAPPED=1` so `ccache` never recurses into the shim.
   - `ccache` and prefix-map flags are applied **only** when `-c` appears as an exact token in `"$@"`. Link-only invocations (`-Werror`), `-E`, and `--version` execute `exec "$REAL_TOOL" "$@"` unmodified.
3. **Symlink-Safe Path Normalization**:
   - `CCACHE_BASEDIR` is set to `realRoot` (`expandFilename(workingDir)`), alongside `CCACHE_NOHASHDIR=1`, `CMAKE_C_COMPILER_LAUNCHER=ccache`, and `CMAKE_CXX_COMPILER_LAUNCHER=ccache`.
   - Both `VINE_SRC_ROOT` (normalized path) and `VINE_SRC_REALROOT` (resolved physical path) are exported so the shim emits prefix-map flags (`-fdebug-prefix-map=<root>=/vine-src` by default, or `-ffile-prefix-map` when `prefix_map = "file"`) for both when they differ.
   - Defaulting to `"debug"` (`-fdebug-prefix-map`) normalizes debug metadata without rewriting `__FILE__` / Nim `currentSourcePath()` fixture paths at runtime.

### B. Rust (Cargo & `sccache`)
When `Cargo.toml` exists in `workingDir`:
- If `sccache` is on `PATH` and `cache.sccache != "off"`, Vine exports `RUSTC_WRAPPER="$(command -v sccache)"` and appends `--remap-path-prefix=<realRoot>=/vine-src` to `CARGO_ENCODED_RUSTFLAGS` (preserving existing `\x1f`-delimited flags).
- In `.envrc`, if `sccache` is absent, Vine falls back to `CARGO_TARGET_DIR="$CACHE_ROOT/cargo-target"`.

### C. Python (`uv` & Relocatable Venvs)
- `UV_LINK_MODE="clone"` is set when not already defined in the environment, enabling copy-on-write (reflink/clone) package installs with zero extra disk blocks.
- **Relocatability Guard**: If `pyvenv.cfg` has `relocatable = true`, `.venv` is cloned via CoW. Otherwise `UV_VENV_RELOCATABLE=1 uv venv` is used when `venv_policy = "recreate"`.

### D. Nim (Per-Strand `nimcache` Isolation)
- Vine intentionally does **not** emit a shared global `NIMCACHE` in `.envrc` or runtime env overrides; each strand uses its own isolated `nimcache` while benefitting from `ccache` + prefix-map normalization on Nim's generated C/C++ compilation steps.

### E. Go (`GOCACHE` & `-trimpath`)
- Go's `GOCACHE` and `GOMODCACHE` are already global and concurrency-safe across parallel builds.
- When `go.mod` or `go.work` is present in `workingDir` and `cache.go_trimpath` is enabled (the default), Vine injects `-trimpath` into `GOFLAGS` so Go normalizes source paths in action IDs and debug metadata across distinct strand directories.
- Existing `GOFLAGS` tokens are preserved (`GOFLAGS="-mod=readonly"` becomes `GOFLAGS="-mod=readonly -trimpath"`), and explicit `-trimpath` or `-trimpath=...` overrides (such as `-trimpath=false`) are left untouched.
- Repositories whose Go tests depend on absolute paths from `runtime.Caller(0)` for fixture lookups can opt out via `[cache] go_trimpath = false` in `vine.toml` or `VINE_CACHE_GO_TRIMPATH=0`.

---

## 4. Non-Destructive `.envrc` & Direnv Integration

When `vine new` provisions an untracked strand, it synthesizes `$STRAND_DIR/.envrc` (and adds `.envrc` to strand-local `info/exclude`) matching the same `CCACHE_BASEDIR="$PROJECT_ROOT"`, ccache shim `PATH` wiring, `RUSTC_WRAPPER` / `CARGO_TARGET_DIR` fallback, `GOFLAGS` `-trimpath` injection for Go workspaces/modules, and `UV_LINK_MODE="clone"` rules, then authorizes it when `direnv` is installed:
```bash
direnv allow "$STRAND_DIR" >/dev/null 2>&1 || true
```
If `.envrc` is already tracked in Git in the canonical repository, Vine preserves it untouched.
