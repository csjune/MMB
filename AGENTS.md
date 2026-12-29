# AGENTS.md — `MMB` Project Rules

## Versioning

- When updating `lml` (including `lml-std` / `lml-ext` dependencies), bump the **patch** version (`MAJOR.MINOR.PATCH`, e.g., `0.6.0` -> `0.6.1`).
- Keep the version synchronized across all 5 places:
  1. `lml.json` (`"version"`)
  2. `mmb.rc` (`FILEVERSION`, `PRODUCTVERSION`, `FileVersion`, `ProductVersion`)
  3. `ir/state_layout.ll` (`@s_mmb_ver` UTF-16 array)
  4. `ir/test_runner.ll` (`@w_ver`, `@w_tip1`)
  5. `ir/test_runner_linux.ll` (`@w_ver`, `@w_tip1`)

## Verification

- Run `lml lint`, `lml lint --abi` (with and without `--dev`, for both `windows-x64` and `linux-x64`), `lml test`, and `lml build` (and verify Linux IR modules with `clang -x ir -target x86_64-unknown-linux-gnu` when working on Windows).
