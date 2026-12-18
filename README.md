# triton-ascend-wheels

**English** | [中文](README.zh-CN.md)

Daily **automated builds** of [triton-ascend](https://github.com/triton-lang/triton-ascend), published as GitHub releases.

Each release corresponds to **one day** of builds. Every wheel is a **self-contained bundle**: triton-ascend itself plus the
AscendNPU-IR bishengir toolchain (`bishengir-compile` / `bishengir-opt` / `hivmc` + template `.bc` libraries, currently 26 `.bc` files). Once the wheel
is installed, the toolchain comes with it — there is no separate bishengir deployment step.

> Since 2026-09-25 `hivmc-a5` is no longer bundled: it was merely a byte-identical copy of `hivmc` (one binary under two names)
> and has no call sites in the source tree (A5 uses the in-process regbase pipeline inside `bishengir-compile`; the A3 path only
> calls `hivmc --version` for version detection).
> **Releases from 20260924 and earlier still ship `hivmc-a5` (13 entries inside the wheel) — that is expected.**

> Since 2026-10-10 the wheels are ~39 MB larger: upstream AscendNPU-IR builds **per-optimization-level template
> bitcode** (`.O0` / `.O2` variants, MR !3967) and `bishengir-compile` selects the variant
> by optimization level / CANN version at runtime, so all variants are shipped inside the wheel
> (currently 26 `.bc` files under `lib/` — `host.{O0,O2}.bc` and `meta_op.*.{920r1,c220,c310}.{O0,O2}.bc`).

## How the builds are made

| Item | Value |
|---|---|
| Trigger | Automatically every day at 01:00 (CST), building two product lines; skipped when neither repository has new commits |
| **dev line** | triton-ascend `main-dev` + AscendNPU-IR `master` |
| **stable line** | triton-ascend `main` + AscendNPU-IR `stable` |
| Source sync | `fetch` to the latest, `reset --hard` for a clean worktree, submodule pointers updated accordingly |
| Build environment | **Ubuntu 24.04 / glibc 2.39** host build (historical builds before 2026-11-09 used Ubuntu 20.04 / glibc 2.31 container) |
| Python | cp311 |
| Platform | linux_x86_64 |

Every release page lists the **full commit ids** of all components (including the `llvm-project` / `shmem` / `torch-mlir`
submodule pointers), the build environment and **glibc version**, the wheel **md5**, and any known issues for that build.

## Install

```bash
pip install --no-deps --force-reinstall <download URL of the wheel in the release>
```

External dependencies you have to provide yourself: the CANN toolkit and torch-npu (currently paired with 2.7.1.post8).

Runtime requirements of the wheels themselves: Linux x86_64, CPython 3.11, **glibc >= 2.38**, **libstdc++ >= GLIBCXX_3.4.32**
(for builds from 2026-11-09 onwards; historical builds before 2026-11-09 required glibc >= 2.29 / GLIBCXX_3.4.26).

## Naming conventions

- Release tag: the **date**, e.g. `20261218` (one release per day, one wheel asset per product line)
- Release title: `2026-12-18 · dev + stable` (the `[每日] ` prefix was dropped on 2026-09-28)
- Wheel file name: `triton_ascend-<version>+git<8 hex>-cp311-cp311-linux_x86_64.whl`, and the **version string carries the build date**:
  - **dev line**: `triton_ascend-3.6.0.post<YYYYMMDD>.dev0+git<8 hex>-...whl` since 2026-12-15 (when upstream `main-dev` `version.txt` changed to `3.6.0.post`); `3.6.0.dev<YYYYMMDD>+git<8 hex>-...whl` before that
  - **stable line**: `triton_ascend-3.6.0.post<YYYYMMDD>+git<8 hex>-...whl`
- ⚠️ Wheels built **before 2026-09-30** do not have the date in the file name (`3.6.0.dev0+git<8 hex>` / `3.6.0+git<8 hex>`)
- ⚠️ Releases **before 2026-09-24** had **one release per product line** (tags like `20260923-ta7b4ee867-npuir15a14c58-dev`);
  those have been **migrated** into per-date releases (`20260922` / `20260923` / `20260924`, each holding two wheels) and the old tags were deleted

## Verifying a download

```bash
md5sum triton_ascend-*.whl          # compare with the md5 printed on the release page
python - <<'PY'
import zipfile, glob
z = zipfile.ZipFile(glob.glob("triton_ascend-*.whl")[0])
n = [x for x in z.namelist() if "bishengir/" in x]
print(len(n), "bishengir entries")   # currently 29 (3 binaries + 26 .bc: .O0/.O2 variants)
                                     # 30 around 20261010 (3 + 27 .bc); 12 between 20260925 and 20261009; 13 on 20260924 and earlier
PY
```

## The two product lines

The repository builds both lines every day at 01:00 and **publishes them in a single release** (tag = the date):

| Line | Sources | Asset |
|---|---|---|
| dev | triton-ascend `main-dev` + AscendNPU-IR `master` | `triton_ascend-3.6.0.post<YYYYMMDD>.dev0+git<8 hex>-cp311-cp311-linux_x86_64.whl` |
| stable | triton-ascend `main` + AscendNPU-IR `stable` | `triton_ascend-3.6.0.post<YYYYMMDD>+git<8 hex>-cp311-cp311-linux_x86_64.whl` |

> Why one release per day: the GitHub release list has no sortable field (measured: `created_at` / `updated_at` / `published_at`
> are none of them a usable sort key), so with two releases per night the dev/stable pair swapped places on the page. Merging
> gives exactly one row per day and a stable order.

**All historical releases are kept** (nothing is pruned automatically), so you can roll back to an earlier build. Downloading:

```bash
# latest night (both product lines)
gh release download --repo jqran/triton-ascend-wheels

# a specific date
gh release download 20261218 --repo jqran/triton-ascend-wheels

# only one line (note: since 2026-12-15 dev wheels also contain '.post<date>.dev0', so '*.post*.whl' matches both lines!)
gh release download 20261218 --repo jqran/triton-ascend-wheels --pattern '*.dev*.whl'            # dev only
gh release download 20261218 --repo jqran/triton-ascend-wheels --pattern '*.post[0-9]*+git*.whl' # stable only (older pre-20260930 wheels have no 'post')
```

## Known issues & missing dates

Some days have no release at all (build machine offline, transient failures) and some earlier days produced only one of
the two product lines; a few older wheels also carry known defects. All of it is documented per date in
**[RELEASE_LOG.md](RELEASE_LOG.md)** — please check it before using an older wheel.

How the combined wheel is built and packaged (Chinese, with source excerpts and a self-check list):
[docs/wheel-packaging.zh-CN.md](docs/wheel-packaging.zh-CN.md).

## Build scripts

The wheels in this repository are produced by the scripts in `ci/`, which you can reuse directly:

| File | Purpose |
|---|---|
| `ci/daily_build.sh` | Main daily build script (host default `USE_CONTAINER=0`, optional container mode): enforces one-package-per-day guard → syncs both repositories → builds AscendNPU-IR (`bishengir-compile/opt` + `hivmc` + 26 `.bc` templates) with commit version self-check → injects them into the triton-ascend wheel via `TRITON_ASCEND_BISHENGIR_PATH` and validates wheel contents → packages & rotates outputs → publishes → updates health board & optional `POST_PUBLISH_HOOK`. Supports `dev` / `stable` / `all` / `--selftest` / `--selftest-all` |
| `ci/publish_release.sh` | Publishes one day's wheels into **one** release (tag = the date, release notes & summary table generated from `BUILD_INFO.txt` and merged per variant). Supports `--dry-run` / `--existing-body-file`. Idempotent: skips same-content assets, deletes & re-uploads when content differs or an upload is incomplete |
| `ci/check_failure.sh` | Login failure banner triggered by `state/ATTENTION` or `state/ATTENTION.sync` (silent when healthy) |
| `ci/ack_last_failure.sh` | Acknowledges and clears login alerts while appending history to `state/health.txt` |
| `ci/check_fn_order.sh` | Static check ensuring bash functions are defined before call sites (including indented blocks) |
| `ci/check_snapshots.py` | Verifies `BUILD_INFO.txt` commits against `git rev-list -1 --first-parent` cutoffs (default `01:00 +0800`) |
| `ci/README.md` | Detailed Chinese usage notes, environment variables, publishing rules, and new-machine setup checklist |

Requirements: Linux (Ubuntu 24.04 host or optional Docker container) + git + python3 + curl + ccache. All paths are derived from `${HOME}` /
environment variables, so the scripts are not tied to a specific machine.
