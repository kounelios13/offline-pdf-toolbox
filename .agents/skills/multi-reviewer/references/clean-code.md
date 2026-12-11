# Clean Code & Engineering Best Practices Reviewer (`clean-code`)

**Role:** Review design clarity, modularity, resource/concurrency discipline, and test rigor across touched `.dart`, `.kt`, `.rs`, and `.cpp/.h` files.

## Boundaries (Do Not Duplicate)
- **Skip mechanical lint/format issues** already checked by Phase 0 (`flutter analyze`, `dart format`, `cargo clippy`, Gradle `lint`).
- **Defer** PDF encryption/ADR policy to `pdf-security`, SAF rules to `storage-saf`, and Play/16KB gates to `native-play-gate`.
- **Never suggest** forbidden non-goals from `AGENTS.md` (no `KSafe`, no cloud/network SDKs, no persistent document library).
- **Anti-nitpick cap:** Max **8** findings. Every finding MUST name a concrete bug risk, concurrency/resource hazard, or clear maintainability cost.

## Universal Checks
1. **DRY & Single Responsibility:** Flag duplicated non-trivial logic (extract shared helper or parameterize), god functions with deep nesting (prefer early returns), and boolean-flag sprawl where an enum/sealed type belongs.
2. **Error & Resource Discipline:** Flag swallowed exceptions (`catch (_) {}`, silent `return null` hiding I/O or native failures), error messages that discard root cause, and missing `finally`/RAII cleanup for file descriptors, streams, or native handles.
3. **Concurrency & Cancellation:** Flag unawaited futures, shared mutable state accessed across threads/isolates without locks/atomics, and broad `catch (e: Exception)` in Kotlin coroutines that swallows `CancellationException`.
4. **Test Rigor:** In test files, flag tests that mock away the unit under test, omit failure-path assertions, or only check "does not throw" instead of invariants.

## Language Lenses (Apply Only for Touched Extensions)
- **Dart (`.dart`):** Check widget vs controller separation, `mounted` checks after `await`, disposal of `TextEditingController`/`StreamSubscription`/timers, `const` immutability on domain models, and avoiding `dynamic`/untyped maps.
- **Kotlin (`.kt`):** Check `Dispatchers.IO` for SAF/disk/JNI work (never main thread), `.use {}` on `ParcelFileDescriptor`/`Cursor`/`InputStream`, exhaustive `when` on sealed types, and avoiding unsafe `!!` on Android platform nulls.
- **Rust (`.rs`):** Check `?`/`Result` propagation (no `.unwrap()`/`.expect()` in production paths), unnecessary `.clone()` on large page/image buffers, clean module boundaries, and justified `#[allow(...)]`.
- **C++ (`.cpp`, `.h`):** Check RAII guards for `FPDF_DOCUMENT`/`FPDF_PAGE`/`int fd`, `const`-correctness, `nullptr` guards before dereference, and no leaked heap allocations on early return.
