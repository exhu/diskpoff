# Binary Size Analysis Report: `diskpoff-tui` (Odin)

**Target binary:** `build/diskpoff-tui` (`724,608` bytes / `707.6 KiB`, x86-64 Linux PIE ELF, dynamically linked, stripped)  
**Toolchain:** `odin version dev-2026-12:11a88c82b`, `clang` / GNU `ld` on Ubuntu 24.04 x86-64  
**Theoretical Odin runtime floor (`main :: proc() {}`):** `22,744` B (`-o:size -s`) / `18,720` B (with RELR) / `14,544` B (minimal flags)

---

## Executive Summary

The current `build/diskpoff-tui` binary (**724,608 bytes**) is roughly **7–8× larger** than necessary for a ~2,000-line Linux TUI. Almost all of that size comes from **four compounding causes**, three of which are unused or over-general parts of the Odin standard library and linker metadata:

1. **Wrong build profile in `build/diskpoff-tui` (`-o:minimal -s`, not `--release`):**
   `build/diskpoff-tui` matches `odin build src -extra-linker-flags:-s` (`-o:minimal`) to the exact byte (**724,608 B**). Under `-o:minimal`, Odin compiles packages as **separate object modules** (`-use-separate-modules`) with minimal LLVM optimization, preventing cross-package dead-code elimination and leaving **518 KB** of `.text` (where `main` is only **12.2%**). Simply running the existing `./build.sh --release` (`-o:size -extra-linker-flags:-s`, which enables `-use-single-module`) immediately drops the binary to **378,592 B (−47.8%)**.
2. **`core:fmt` pulls in massive unused reflection, float, Unicode, and RTTI machinery (−188 KB in `--release`):**
   `diskpoff-tui` only ever formats `string` (`%s`) and `int` (`%d`, `%02d`, `%04d`) values. However, because `core:fmt` accepts `..any` and dispatches dynamically over every Odin `Type_Info` variant at runtime, a single call to `fmt.tprintf` forces the linker to keep:
   - `core:fmt` (`48.5 KB` `.text`), `core:reflect` (`10.7 KB` `.text`), `core:bufio` / `core:io`
   - Float formatting (`fmt::_fmt_float_as` = `11.9 KB`, `strconv::_ftoa_fast_f16`, `strconv::_POWER_OF_FIVE_128` = `10.9 KB` `.rodata`)
   - Full Unicode general-category tables (`10.5 KB` `.rodata` + `1.3 KB` `.text`) dragged in solely by `%q`/`%w` string quoting (`io.write_quoted_string` → `unicode.is_print`)
   - The **entire `.odinti` runtime type table (`32.2 KB`)**, **1,547 PIE relocations pointing into `.odinti` (`37.1 KB` in `.rela.dyn`)**, and **`6.6 KB` of `__$startup_runtime$0`** type-table init code!
   - Replacing `core:fmt` with a ~45-line typed formatting helper lets LLVM dead-strip `.odinti` completely (**32 KB → 0 B**), cutting `--release` in half from **378,592 B → 190,688 B (−49.6%)**.
3. **Unpacked PIE relocations (`.rela.dyn`) waste up to 54 KB (−53 KB with zero code changes):**
   In `--release`, `.rela.dyn` is **54,240 B (14.3% of the binary)** — 2,254 `R_X86_64_RELATIVE` entries at 24 bytes each, mostly patching pointers inside `.odinti` (`37.1 KB`) and `.data.rel.ro` (`15.7 KB`). Passing `-Wl,-z,pack-relative-relocs` (ELF `DT_RELR`, supported by glibc ≥ 2.36) compresses those relocations by ~99% (down to a few hundred bytes) while keeping PIE/ASLR intact, saving **53.2 KB** with zero source changes.
4. **`core:encoding/json` pulls in a multi-spec parser plus float/`i128` parsing (−45 KB after `core:fmt` removal):**
   `core:encoding/json` supports JSON, JSON5, SJSON, and MJSON at runtime (`25.4 KB` `.text`) and keeps `strconv` float parsing + `_POWER_OF_FIVE_128` (`10.9 KB` `.rodata`) + `strconv/decimal` (`1.5 KB` `.data.rel.ro` + `1.0 KB` `.text`) alive even after `core:fmt` is removed. Replacing it with a ~180-line strict RFC-8259 JSON parser (passing all 22 existing unit tests) drops the binary to **145,632 B** with plain `-o:size -s`, **108,752 B (−85.0%)** with safe flags + all runtime safety checks enabled, or **96,464 B (−86.7%)** with runtime checks disabled (**88,008 B / −87.9%** if `.eh_frame` is also stripped).

### Headline Size Roadmap (All Empirically Measured)

| Configuration | Binary Size | vs Current (`724 KB`) | vs `--release` (`378 KB`) | Safety Checks | Code Changes |
|---|---:|---:|---:|:---:|:---:|
| Current `build/diskpoff-tui` (`-o:minimal -s`) | **724,608 B** | baseline | +91.4% | On | None |
| Existing `./build.sh --release` (`-o:size -s`) | **378,592 B** | −47.8% | baseline | On | None |
| Safe linker flags (`RELR`, `noseparate-code`, `-no-rpath`) | **321,216 B** | −55.7% | −15.2% | On | None |
| Safe flags + `-source-code-locations:none` | **296,640 B** | −59.1% | −21.6% | On | None |
| Aggressive flags (PIE, no runtime checks) | **267,904 B** | −63.0% | −29.2% | Off | None |
| Replace `core:fmt` (`-o:size -s`) | **190,688 B** | −73.7% | −49.6% | On | ~50 LOC |
| Replace `core:fmt` + safe flags + `scl:none` | **153,808 B** | −78.8% | −59.4% | On | ~50 LOC |
| Replace `core:fmt` + `core:encoding/json` (`-o:size -s`) | **145,632 B** | −79.9% | −61.5% | On | ~230 LOC |
| Replace `core:fmt` + `json` + safe flags (keep `scl`) | **125,136 B** | −82.7% | −66.9% | On | ~230 LOC |
| Replace `core:fmt` + `json` + safe flags + `scl:none` | **108,752 B** | −85.0% | −71.3% | On | ~230 LOC |
| Replace `core:fmt` + `json` + aggressive flags (PIE) | **96,464 B** | −86.7% | −74.5% | Off | ~230 LOC |
| Above + `objcopy -R .eh_frame -R .eh_frame_hdr -R .comment` | **88,008 B** | −87.9% | −76.8% | Off | ~230 LOC |

---

## 1. ELF Section Breakdown

### 1.1 Current `build/diskpoff-tui` (`724,608 B`, `-o:minimal -s`) vs `./build.sh --release` (`378,592 B`, `-o:size -s`)

| ELF Section | Current (`-o:minimal -s`) | % of File | `--release` (`-o:size -s`) | % of File | Delta | Purpose |
|---|---:|---:|---:|---:|---:|---|
| `.text` | 518,184 B | 71.5% | 201,565 B | 53.2% | −316,619 B | Executable machine code |
| `.rela.dyn` | 55,896 B | 7.7% | 54,240 B | 14.3% | −1,656 B | PIE dynamic relocations (24 B each) |
| `.rodata` | 50,292 B | 6.9% | 44,832 B | 11.8% | −5,460 B | Lookup tables, string literals, file paths |
| `.odinti` | 32,176 B | 4.4% | 32,176 B | 8.5% | 0 B | Odin Runtime Type Information (`type_table`) |
| `.eh_frame` + `.eh_frame_hdr` | 38,408 B | 5.3% | 18,508 B | 4.9% | −19,900 B | DWARF CFI stack-unwind tables |
| `.data.rel.ro` | 16,888 B | 2.3% | 17,096 B | 4.5% | +208 B | Relocated read-only structs (`Source_Code_Location`, `_errno_strings`, `strconv_decimal`) |
| `.data` | 1,976 B | 0.3% | 24 B | 0.0% | −1,952 B | Mutable initialized globals |
| Dynamic/PLT/GOT/Notes/Headers/Padding | ~10,788 B | 1.5% | ~10,151 B | 2.7% | −637 B | ELF headers, page-alignment gaps, `.dynsym`, `.plt` |
| **Total on disk** | **724,608 B** | **100%** | **378,592 B** | **100%** | **−346,016 B** | |

> Note: `.bss` (`1,896 B`) and `.tbss` (`1,208 B`) are `NOBITS` and occupy 0 bytes on disk.

### 1.2 Why `build/diskpoff-tui` Is 724 KB

Inspection of `build/diskpoff-tui` vs fresh builds proves `build/diskpoff-tui` was built without `--release` (matching `odin build src -extra-linker-flags:-s` at **724,608 B** verbatim). In Odin:
- `-o:minimal` (the default) implies `-use-separate-modules` (one `.o` per package) and minimal LLVM optimization. Each imported stdlib package emits unoptimized code for many internal procedures that the linker cannot dead-strip because Odin does not compile with `-ffunction-sections` / `-fdata-sections` or pass `--gc-sections`.
- `-o:size` implies `-use-single-module` and LLVM size optimization (`-Os`/`-Oz`), allowing whole-program LLVM internal dead-code elimination and aggressive code-size optimization. That alone cuts `.text` from **518.2 KB → 201.6 KB (−61.1%)**.

---

## 2. Package-Level Attribution (`.text` and Data)

Built unstripped equivalents (`-o:minimal` = `812,520 B` and `-o:size` = `411,216 B`) and attributed every ELF symbol by Odin package prefix (`pkg::proc`).

### 2.1 `.text` Breakdown by Package

| Package | `-o:minimal` (B) | % `.text` | Procs | `-o:size` (B) | % `.text` | Procs | Actually Needed? |
|---|---:|---:|---:|---:|---:|---:|---|
| **`fmt`** | 73,568 | 14.2% | 97 | **48,488** | **24.1%** | 55 | **Mostly unused** (only `%s`/`%d` used) |
| **`main`** *(the app itself)* | 63,404 | 12.2% | 113 | **40,601** | **20.1%** | 49 | Yes |
| **`runtime`** | 78,526 | 15.2% | 243 | **26,775** | **13.3%** | 84 | Partially (includes type printing & ChaCha8 PRNG) |
| **`encoding_json`** | 61,573 | 11.9% | 60 | **25,372** | **12.6%** | 27 | **Overkill** (JSON5/SJSON/MJSON + float/`i128`) |
| **`strconv`** | 79,551 | 15.4% | 113 | **11,091** | **5.5%** | 22 | **90% unused** (float/hex/f16/`i128` conversion) |
| **`reflect`** | 39,163 | 7.6% | 22 | **10,673** | **5.3%** | 8 | **100% unused** (dragged in solely by `core:fmt`) |
| **`os`** | 42,267 | 8.2% | 75 | **7,992** | **4.0%** | 25 | Yes (process/pipe/file/env) |
| `<odin-startup/cleanup>` | 6,647 | 1.3% | 3 | **6,609** | **3.3%** | 2 | **99.6% RTTI init** (drops to 23 B without `fmt`) |
| **`mem_virtual`** | 16,238 | 3.1% | 42 | **5,253** | **2.6%** | 11 | Optional (`virtual.Arena`) |
| `<odin-internal>` | 5,671 | 1.1% | 52 | **5,220** | **2.6%** | 25 | Mostly RTTI / equality / hashing helpers |
| `strings` | 9,023 | 1.7% | 44 | 3,107 | 1.5% | 12 | Yes |
| `<crt/c/other>` | 1,972 | 0.4% | 16 | 1,799 | 0.9% | 16 | CRT startup stubs |
| **`strconv_decimal`** | 6,294 | 1.2% | 13 | **1,595** | **0.8%** | 8 | **100% unused** (exact float decimal math) |
| **`unicode`** | 3,314 | 0.6% | 10 | **1,296** | **0.6%** | 4 | **100% unused** (`is_print` via `fmt` `%q`) |
| `utf8` | 2,710 | 0.5% | 11 | 1,019 | 0.5% | 6 | Yes |
| `terminal` | 1,588 | 0.3% | 11 | 1,011 | 0.5% | 1 | Yes (`get_terminal_size`, `is_terminal`) |
| **`io` + `bufio`** | 8,123 | 1.6% | 28 | **1,968** | **1.0%** | 7 | **100% unused** (dragged in by `core:fmt`) |
| `time`, `sync`, `slice`, `mem`, `log`, `linux`, `math`, `utf16`, `bytes`, `sys_valgrind` | 9,854 | 1.9% | 129 | 1,320 | 0.7% | 9 | `time`/`sync`/`mem` yes; `log`/`math`/`valgrind` unused |
| *Unattributed alignment/stubs* | 8,516 | 1.6% | — | 376 | 0.2% | — | Padding |
| **Total `.text`** | **518,184** | **100%** | **1,093** | **201,565** | **100%** | **416** | |

In `--release`, **`main` is only 40.6 KB (20.1% of `.text`, and 10.7% of the total binary file)**; `core:fmt` alone (`48.5 KB`) is larger than the entire application!

### 2.2 Largest Individual `.text` Symbols in `--release` (`-o:size`)

| Size (B) | Symbol | Why It's Linked |
|---:|---|---|
| 11,883 | `fmt::_fmt_float_as` | `fmt._fmt_value_info` switches on `Type_Info_Float` (app never formats floats) |
| 8,413 | `main::run` | App entry / main loop (inlined helpers) |
| 7,251 | `reflect::write_type_writer` | Pulled in by `core:fmt` for `%T` / `typeid` formatting |
| 7,069 | `encoding_json::parse_value` | Generic JSON/JSON5/SJSON/MJSON value parser |
| 6,576 | `__$startup_runtime$0` | Initializes `.odinti` runtime type table pointers |
| 6,532 | `main::run_command` | App subprocess runner |
| 4,850 | `fmt::_fmt_value_info` | Dynamic `any` dispatcher over every Odin type kind |
| 4,715 | `runtime::write_write_type` | Runtime type-info printer (for type-assertion errors & `fmt`) |
| 3,998 | `fmt::fmt_struct` | Struct reflection printer (app never formats structs) |
| 3,301 | `main::refresh_disks` | App disk refresh |
| 3,193 | `encoding_json::get_other_token` | Tokenizer for JSON5/SJSON/MJSON identifiers/numbers |
| 3,085 | `encoding_json::parse_object_body` | JSON object parser |
| 2,777 | `runtime::print_type` | Runtime type printer |
| 2,764 | `fmt::_fmt_arg` | `fmt` argument dispatcher |
| 2,718 | `encoding_json::advance_token` | JSON tokenizer |
| 2,382 | `encoding_json::unquote_escapes` | JSON string unescaping |
| 2,373 | `fmt::fmt_struct_fields` | Struct reflection field printer |
| 2,354 | `runtime::map_insert_hash_dynamic_with_key` | Runtime map insertion (`json.Object` + `App.expanded`) |
| 1,931 | `fmt::_fmt_int_128` | 128-bit integer formatter (app never uses `i128`/`u128`) |
| 1,865 | `fmt::fmt_array` | Array/slice reflection printer |
| 1,745 | `fmt::fmt_bit_set` | `bit_set` reflection printer |
| 1,708 | `runtime::chacha8rand_refill` | Unconditionally wired into `runtime.__init_context` |
| 1,680 | `strconv::_ftoa_fast_f16` | Half-precision `f16` float formatting |
| 1,642 | `reflect::as_i64` | Pulled in by `fmt::_enum_value_name` |
| 1,139 | `fmt::fmt_bit_field` | `bit_field` reflection printer |

### 2.3 Major Non-Code Contributors (`.rodata`, `.odinti`, `.data.rel.ro`, `.rela.dyn`)

- **`.rodata` (`44,832 B` in `--release`):**
  - `strconv::_POWER_OF_FIVE_128`: **10,944 B** — 128-bit power-of-five lookup table used by Ryū/Dragonbox float formatting (`core:fmt`) and exact decimal float parsing (`core:encoding/json` → `strconv.parse_f64`).
  - `core:unicode` general-category range/single tables (`lo_ranges32`, `lu_singles16`, `ll_singles16`, `lo_ranges16`, `so_ranges32`, `no_ranges32`, `po_ranges16`, `nd_ranges32`, etc.): **10,498 B** — dragged in exclusively by `fmt_string` (`case 'q', 'w': io.write_quoted_string(...)` → `unicode.is_print`).
  - `Source_Code_Location` file paths (`/home/yur/local-src/Odin/...`, `/home/yur/agy-projects/diskpoff/src/...`), procedure names, assertion expressions, and `fmt`/`os` strings: **~21.8 KB** (only `~0.7 KB` are actual UI/command strings of `diskpoff-tui`!).
- **`.odinti` (`32,176 B` in both `-o:minimal` and `--release`):**
  - Odin's global `type_table` containing `Type_Info` structs for types across the program.
  - Because `core:fmt` takes `..any` and calls `type_info_of(v.id)`, `type_table` stays alive, preventing LLVM from dead-stripping `.odinti`.
- **`.rela.dyn` (`54,240 B` in `--release`):**
  - **2,254 `R_X86_64_RELATIVE` relocations × 24 bytes = 54,096 B** (plus 6 `R_X86_64_GLOB_DAT` = 144 B):
    - **1,547 entries (`37,128 B`)** patch absolute pointers inside `.odinti`!
    - **655 entries (`15,720 B`)** patch absolute pointers inside `.data.rel.ro` (`Source_Code_Location` file/proc string pointers, `os::_errno_strings` slice pointers, `strconv_decimal::_shift_left_offsets`, type-info sub-arrays).
    - **51 entries (`1,224 B`)** target `.tbss`/startup structures.
  - Combined direct + relocation cost of `.odinti` alone: `32,176 + 37,128 + 6,576 (__$startup_runtime$0)` = **`75,880 B` (20.0% of the `--release` binary!)**.
- **`.data.rel.ro` (`17,096 B` in `--release`):**
  - `~13.4 KB` of compiler-emitted `Source_Code_Location` structs and RTTI sub-slices
  - `os::_errno_strings` (`2,144 B` — 134 Linux errno `string` headers, plus ~3 KB of error text in `.rodata`)
  - `strconv_decimal::_shift_left_offsets` (`1,464 B`)
  - `main::SYSTEM_MOUNTPOINTS` (`112 B`)
- **`.eh_frame` + `.eh_frame_hdr` (`18,508 B` in `--release`, `38,408 B` in `-o:minimal`):**
  - Standard x86-64 System V ABI unwind tables emitted by LLVM/CRT. Odin does not use DWARF C++ exceptions or `pthread_cancel`.

---

## 3. Unused / Unexpected Standard Library Parts & Myths Checked

### 3.1 Confirmed Unused Stdlib Code Linked In

| Unused Component | Footprint in `--release` | Root Cause |
|---|---:|---|
| `core:fmt` generic reflection formatters (`_fmt_float_as`, `fmt_struct`, `fmt_array`, `fmt_bit_set`, `fmt_bit_field`, `fmt_union`, `_fmt_int_128`, etc.) | ~48.5 KB `.text` + ~7 KB `.eh_frame` | Calling `fmt.tprintf` / `fmt.aprintf` / `fmt.sbprintf` / `fmt.eprintln` / `fmt.aprint` uses `..any` dynamic dispatch |
| `core:reflect` (`write_type_writer`, `as_i64`, etc.) | 10.7 KB `.text` | Imported and called by `core:fmt` |
| `core:unicode` category tables | 10.5 KB `.rodata` + 1.3 KB `.text` | `fmt_string` `%q`/`%w` → `io.write_quoted_string` → `unicode.is_print` |
| `core:strconv` float + `i128` + `strconv/decimal` | ~11.6 KB `.text` + 11.5 KB `.rodata` + 1.5 KB `.data.rel.ro` | Both `core:fmt` (float formatting) and `core:encoding/json` (float/`i128` parsing) |
| `.odinti` RTTI table + startup + relocations | 32.2 KB `.odinti` + 37.1 KB `.rela.dyn` + 6.6 KB `.text` | Kept alive solely by `type_info_of` inside `core:fmt` (and type-assertion error printing) |
| `core:encoding/json` JSON5/SJSON/MJSON & unmarshal helpers | ~25.4 KB `.text` | `json.parse_string` runtime-switches on `Specification` (`.JSON`, `.JSON5`, `.SJSON`, `.MJSON`) |
| `runtime` ChaCha8 PRNG (`chacha8rand_refill` + `default_random_generator_proc`) | ~2.6 KB `.text` | Unconditionally assigned in `base/runtime/core.odin:958` (`__init_context`) even when `context.random_generator` is never called |
| `libm.so.6` `DT_NEEDED` entry | Dynamic load dep (0 imported symbols) | Odin hardcodes `-lm` before `-extra-linker-flags`, so passing `-Wl,--as-needed` in `-extra-linker-flags` comes too late on the `clang` command line to drop `libm.so.6` |
| `os::_process_state_update_times` | 2.1 KB `.text` | `os.process_wait` always reads `/proc/<pid>/stat` for user/system CPU times even though `commands.odin` only checks `state.exit_code` and `state.success` |

### 3.2 Checked & Ruled Out

- **`src/device_test.odin` and `core:testing`:** Although `odin build src -show-import-graph` lists `core:testing` (and its transitive dependencies `core:thread`, `core:log`, `core:encoding/base64`, `core:sync/chan`, `core:path/filepath`, `core:math/rand`) because `device_test.odin` lives in `src/`, **none of it is linked into the release binary**. Removing `device_test.odin` produced the **exact same size (`378,592 B`)** and identical `.odinti` (`32,176 B`) under `-o:size -s`.
- **`-no-rtti`:** Rejected by the compiler on Linux (`-no-rtti is only allowed on freestanding`). However, as shown in Section 5, **eliminating `core:fmt` achieves the exact same effect automatically** under `-o:size` because LLVM dead-strips the unreferenced `.odinti` section to 0 bytes!
- **`-Wl,--gc-sections` alone:** Only saves `16 B` (`378,592 → 378,576 B`) because Odin's single-module `-o:size` already performs LLVM-level dead-code elimination within the single `.o` file, and Odin does not emit per-function ELF sections.
- **`-dynamic-map-calls`:** Saves `0 B` (`378,592 B`), since only two map types (`json.Object` and `map[string]bool`) exist.

---

## 4. Compiler & Linker Flag Experiments (Zero Code Changes)

Every flag was measured in isolation against `./build.sh --release` (`378,592 B`) and in combinations:

| Experiment / Flags (on top of `-o:size -extra-linker-flags:-s`) | Size (B) | Delta vs `378 KB` | Notes |
|---|---:|---:|---|
| Baseline (`-o:minimal`, unstripped — `./build.sh`) | 810,744 | +432,152 B | Separate modules + symbols |
| Current `build/diskpoff-tui` (`-o:minimal -s`) | 724,608 | +346,016 B | Separate modules, stripped |
| Baseline `--release` (`-o:size -s`) | **378,592** | **0 B** | Single module, stripped |
| `+ -Wl,-z,pack-relative-relocs` | **325,416** | **−53,176 B (−14.0%)** | Packs `R_X86_64_RELATIVE` into `DT_RELR` (glibc ≥ 2.36; keeps PIE) |
| `+ -reloc-mode:static -no-pie` | 325,776 | −52,816 B (−14.0%) | Disables PIE/ASLR; actually slightly *larger* than RELR! |
| `+ -source-code-locations:none` | **345,824** | **−32,768 B (−8.7%)** | Drops file/proc/line strings; **keeps all runtime checks** |
| `+ -source-code-locations:filename` | 378,592 | 0 B | Minor string shrinkage absorbed by 4 KB page alignment |
| `+ -no-bounds-check` | 362,208 | −16,384 B (−4.3%) | Removes slice/array bounds checks (trades safety) |
| `+ -no-type-assert` | 366,304 | −12,288 B (−3.2%) | Removes runtime type-assertion checks (trades safety) |
| `+ -disable-assert` | 370,400 | −8,192 B (−2.2%) | Removes `assert(...)` (trades safety) |
| `+ -Wl,-z,noseparate-code` | 374,496 | −4,096 B (−1.1%) | Avoids 4 KB page-padding gap between `.rodata`/`.text` |
| `+ -Wl,--build-id=none` | 378,504 | −88 B | Drops 36 B `.note.gnu.build-id` |
| `+ -no-thread-local` | 378,520 | −72 B | Drops `@thread_local` (program is single-threaded) |
| `+ -no-rpath` | 378,592 | 0 B | Drops unnecessary `RUNPATH=$ORIGIN` (cleaner binary) |
| **Safe combo (PIE, all checks + locations kept):** `-o:size -no-rpath -extra-linker-flags:"-s -Wl,-z,pack-relative-relocs -Wl,--gc-sections -Wl,--as-needed -Wl,--build-id=none -Wl,-z,noseparate-code"` | **321,216** | **−57,376 B (−15.2%)** | **−55.7% vs current `724 KB`** |
| **Safe combo + `-source-code-locations:none` (PIE, all checks kept):** | **296,640** | **−81,952 B (−21.6%)** | **−59.1% vs current `724 KB`** |
| **Aggressive combo (PIE, no checks, no `scl`):** | **267,904** | **−110,688 B (−29.2%)** | **−63.0% vs current `724 KB`** |
| **Aggressive combo (non-PIE, no checks, no `scl`):** | 264,168 | −114,424 B (−30.2%) | Only 3.7 KB smaller than PIE+RELR; not worth losing ASLR |
| Post-link `objcopy -R .eh_frame -R .eh_frame_hdr -R .comment` on Safe combo | **300,472** | −78,120 B (−20.6%) | Removes unwind tables (see caveats in Section 6) |

---

## 5. Source-Level Stdlib Ablation Experiments (Empirically Verified)

To measure the true savings of removing heavy stdlib dependencies without guessing, scratch variants of `src/` were built, smoke-tested, and verified against the full existing test suite (`odin test`: **22/22 tests passed**).

### 5.1 Replacing `core:fmt` (~50 Lines of Typed Formatting Helpers)

Every `core:fmt` call across `src/` only formats `string` and `int`:
- `src/main.odin`: 2 × `fmt.eprintln` of constant strings → `os.write_string(os.stderr, ...)`
- `src/commands.odin`: 27 × `fmt.tprintf` using **only `%s`** → `strings.concatenate(..., context.temp_allocator)`
- `src/errorlog.odin`: 1 × `fmt.tprintf("%04d-%02d-%02dT%02d:%02d:%02dZ %s\n", ...)` → `strings.Builder` + `strconv.write_int` with zero-padding
- `src/device.odin`: 1 × `fmt.aprint(v)` on `json.Integer` → `strconv.write_int`
- `src/ui.odin`: 16 × `fmt.tprintf`/`fmt.aprintf`/`fmt.sbprintf` using **only `%s` and `%d`** → `strings.concatenate` / `strings.Builder` + `strconv.write_int`

**Measured impact of removing `core:fmt` alone (with `-o:size -s`):**
- Total file size: **378,592 B → 190,688 B (−187,904 B / −49.6%)**
- `.text`: `201,565 B → 112,990 B` (−88,575 B)
  - `fmt` (`48.5 KB`), `reflect` (`10.7 KB`), `unicode` (`1.3 KB`), `io` (`1.0 KB`), `bufio` (`1.0 KB`), `log` → **0 B**
  - `runtime` drops `26.8 KB → 16.6 KB` (`write_write_type` and `print_type` eliminated)
  - `__$startup_runtime$0` drops `6,609 B → 23 B`!
- `.odinti`: **`32,176 B → 0 B`** (completely eliminated by LLVM dead-global elimination!)
- `.rela.dyn`: **`54,240 B → 15,432 B`** (−38,808 B, all 1,547 `.odinti` relocations gone!)
- `.rodata`: `44,832 B → 26,624 B` (−18,208 B; all 10.5 KB of `core:unicode` tables gone!)
- `.eh_frame` + `.eh_frame_hdr`: `18,508 B → 11,316 B` (−7,192 B)

### 5.2 Replacing `core:encoding/json` (~180 Lines Strict RFC-8259 Parser)

`lsblk -J` and `findmnt --fstab --evaluate -J` emit standard RFC-8259 JSON (objects, arrays, strings, integers, booleans, `null`). Replacing `core:encoding/json` with a small recursive-descent parser (using `[]Json_Field` instead of `map[string]json.Value` and `strconv.parse_i64_of_base` instead of `strconv.parse_f64`/`parse_i128`):
- **Standalone (keeping `core:fmt`):** `378,592 B → 348,240 B` (−30,352 B). Savings are muted when `core:fmt` is still present because `core:fmt` independently keeps `strconv::_POWER_OF_FIVE_128` and float math alive.
- **Combined with removing `core:fmt`:** **`190,688 B → 145,632 B` (−45,056 B extra; −232,960 B / −61.5% total vs `--release`)!**
  - `encoding_json` (`25.4 KB` `.text`) → replaced by ~2.9 KB in `main`
  - `strconv` drops `5.2 KB → 1.1 KB` `.text` (only `write_int` + `parse_i64_of_base` remain!)
  - `strconv_decimal` (`1.0 KB` `.text` + `1.5 KB` `.data.rel.ro`) → **0 B**
  - `strconv::_POWER_OF_FIVE_128` (`10.9 KB` `.rodata`) → **0 B** (`.rodata` plunges from `26.6 KB → 12.8 KB`!)
  - `runtime` drops further (`16.6 KB → 13.8 KB`) because `json.Object` (`map[string]json.Value`) map specializations disappear.

### 5.3 What Remains at 145 KB (`-o:size -s`) / 96 KB (Aggressive PIE)

After removing `core:fmt` and `core:encoding/json`, `.text` (`81,745 B` with checks; `70,305 B` without checks) is finally dominated by the application itself:

| Package | `.text` (B) | % `.text` | Notes / Further Savings Potential |
|---|---:|---:|---|
| **`main`** | **44,953** | **55.1%** | Application logic + mini JSON/fmt helpers |
| `runtime` | 13,832 | 17.0% | `chacha8rand_refill` + `default_random_generator_proc` (`2.6 KB`, unavoidable in std runtime), `map_*` (`~2.1 KB`, only used by `App.expanded`), temp/heap allocator, panic/bounds checks |
| `os` | 8,388 | 10.3% | `process_linux` (`_process_state_update_times` = `2.1 KB`), `file_linux` (`2.0 KB`), `error_string` + `_errno_strings` (`2.1 KB` `.data.rel.ro` + `~3 KB` `.rodata`) |
| `mem_virtual` | 5,253 | 6.4% | `virtual.Arena` (`disk_arenas`, `rows_arena`) |
| `strings` | 2,768 | 3.4% | `Builder`, `concatenate`, `join`, `trim_space`, `clone` |
| `<crt/c/other>` + `<odin-internal>` | 2,714 | 3.3% | CRT + slice/string helpers |
| `strconv` | 1,082 | 1.3% | Only `write_int` + `parse_i64_of_base` |
| `terminal`, `utf8`, `sync`, `slice`, `mem`, `linux` | 2,521 | 3.1% | Essential small helpers |

**Additional small opportunities (diminishing returns, ~10–18 KB total):**
1. **Replace `App.expanded: map[string]bool` in `src/ui.odin` with a `[dynamic]string` slice (~3–4 KB):** There are typically <10 disks; eliminating the last `map` in the program lets LLVM strip `runtime::map_insert_hash_dynamic_with_key`, `map_reserve_dynamic`, `map_alloc_dynamic`, and `MAP_CELL_RECIPROCALS` (`520 B` `.rodata`).
2. **Replace `virtual.Arena` (`core:mem/virtual`) with `mem.Dynamic_Arena` or standard allocator (~4–5 KB):** `disk_arenas` and `rows_arena` hold small TUI tables; `virtual.Arena` (`5.3 KB` `.text`) is overkill unless large contiguous virtual reservations are needed.
3. **Replace `os.error_string(err)` with `posix.strerror` (~4–5 KB):** Eliminates `os::_errno_strings` (`2,144 B` `.data.rel.ro` + `~3 KB` errno text in `.rodata`), though note `os.Error` also wraps non-errno `os.General_Error` values.
4. **Replace `os.process_start`/`process_wait` with direct `posix.fork`/`execvp`/`waitpid` (~4–5 KB):** Eliminates `os::process_linux` (especially `_process_state_update_times` reading `/proc`). High complexity for modest gain — not recommended unless chasing <75 KB.

---

## 6. Actionable Recommendations (Ordered by Effort vs Impact)

### Tier 1 — Immediate Build Script Fixes (0 LOC, Safe, Keeps All Runtime Checks & PIE)

**Result: `724,608 B → 321,216 B` (−55.7%), or `296,640 B` (−59.1%) with `-source-code-locations:none`.**

1. **Always build distribution binaries with `./build.sh --release`** (never ship a stripped `-o:minimal` build).
2. **Update `build.sh` `--release` flags** to pack relative relocations and remove unnecessary padding/metadata:
   ```sh
   1:--release) set -- \
       -o:size \
       -no-rpath \
       -source-code-locations:none \
       -extra-linker-flags:"-s -Wl,-z,pack-relative-relocs -Wl,--build-id=none -Wl,-z,noseparate-code" ;;
   ```
   - `-Wl,-z,pack-relative-relocs`: Compresses `.rela.dyn` by ~99% (`DT_RELR`). Requires glibc ≥ 2.36 (Ubuntu 22.10+, Debian 12+, Fedora 37+, Arch — already present on this Ubuntu 24.04 system). Omit if targeting very old distros (e.g., Ubuntu 20.04 / RHEL 8).
   - `-source-code-locations:none`: Saves **32.8 KB** while keeping all bounds checks, assertions, and type assertions active (only omits file/procedure/line strings on fatal runtime panic). Remove this flag if you want file:line panic diagnostics (`321 KB` instead of `296 KB`).
   - `-no-rpath`: Drops the unused `RUNPATH=$ORIGIN` entry.
   - `-Wl,-z,noseparate-code`: Saves a 4 KB page-alignment gap.
   - **Keep PIE enabled:** Do *not* use `-reloc-mode:static -no-pie`; with RELR, PIE is actually *smaller* than non-PIE while preserving ASLR.

### Tier 2 — Remove `core:fmt` (~50 LOC, High ROI, Zero Risk)

**Result: `321 KB / 296 KB → 174,288 B / 153,808 B` (−75.9% to −78.8% vs current `724 KB`).**

- Add a small `src/format.odin` with typed helpers: `eprintln(s: string)`, `tcat(parts: ..string)`, `acat(allocator, parts: ..string)`, `write_int(b: ^strings.Builder, v: i64)`, `write_int_pad(b: ^strings.Builder, v, width: int)`, and `int_to_string(v: i64, allocator)`.
- Replace the ~47 `fmt.*` call sites (all of which only format `string` and `int`) across `main.odin`, `errorlog.odin`, `commands.odin`, `device.odin`, and `ui.odin`.
- This is by far the single highest-impact code change: it removes `core:fmt`, `core:reflect`, `core:unicode`, `core:io`, `core:bufio`, float formatting, AND allows LLVM to completely dead-strip `.odinti` (`32 KB`) + its relocations (`37 KB`) + runtime type-table init (`6.6 KB`).
- Note: Keep `core:testing` in `device_test.odin` unchanged — `odin test` continues to work identically and adds 0 bytes to `--release`.

### Tier 3 — Replace `core:encoding/json` (~180 LOC, Medium Effort, Clean Design)

**Result: `174 KB / 153 KB → 125,136 B / 108,752 B` (−82.7% to −85.0% vs current `724 KB`, with all safety checks still ON).**

- Replace `core:encoding/json` in `src/device.odin` with a small strict RFC-8259 JSON parser tailored to `lsblk -J` and `findmnt -J` (supporting objects, arrays, strings with escapes + UTF-16 surrogate pairs, integers via `strconv.parse_i64_of_base`, booleans, `null`, and skipping/preserving floats as raw strings without pulling in `strconv.parse_f64`).
- Eliminates `core:encoding/json` (`25.4 KB`), `strconv::_POWER_OF_FIVE_128` (`10.9 KB` `.rodata`), `strconv/decimal` (`2.5 KB`), and `json.Object` map instantiations.

### Tier 4 — Optional Extreme Size Reduction (Trade-offs Apply)

- **Disable runtime safety checks** (`-disable-assert -no-bounds-check -no-type-assert`): Saves another **~12 KB** (`108,752 B → 96,464 B`, **−86.7%** vs current). Note that `README.md` explicitly states runtime checks stay enabled in `--release`, so only use this if you explicitly choose size over bounds/type safety.
- **Strip `.eh_frame` / `.eh_frame_hdr` / `.comment` post-link** via `objcopy -R .eh_frame -R .eh_frame_hdr -R .comment build/diskpoff-tui`: Saves **~8–20 KB** (`108.8 KB → 96.2 KB`, or `96.5 KB → 88.0 KB`). Caveat: breaks DWARF stack unwinding in `gdb`/`perf` and would break `pthread_cancel` (unused here, as `diskpoff-tui` is single-threaded and uses no C++ exceptions).
- **Replace `App.expanded: map[string]bool` + `virtual.Arena`:** Saves another ~8–10 KB if pushing below 80 KB.
- **Avoid UPX** unless disk space is critically constrained: UPX compresses a ~100 KB binary down to ~45 KB, but adds startup decompression overhead, disables shared executable page mapping, and triggers antivirus/EDR false positives.

---

## 7. Summary of Recommended Target

For the best balance of **small binary size, clean maintainable Odin code, full PIE/ASLR security, and all runtime safety checks preserved**:

- **Build-only quick win (Tier 1):** `724 KB → 297 KB` (−59%) by updating `build.sh --release`.
- **Best overall code + build win (Tier 1 + Tier 2):** `724 KB → 154 KB` (−79%) by also replacing the 47 `core:fmt` calls with a ~45-line helper.
- **Leanest idiomatic build (Tier 1 + Tier 2 + Tier 3):** `724 KB → 109 KB` (−85%) by also replacing `core:encoding/json` with a minimal RFC-8259 parser (all 22 unit tests pass, all runtime checks stay enabled).
