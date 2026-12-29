extends RefCounted
## Backend time provider — delegates every conversion to the STATIC
## `SolvisBackend` functions (D57: Rust owns the time model).
##
## The conversions are static class methods, so calling them spawns NO worker
## thread and touches NO disk cache (`SolvisBackend`'s `#[init]` does that, but
## we never instantiate it here). This script is therefore side-effect-free to
## load and use.
##
## It references `SolvisBackend` as a global, which only resolves once the
## GDExtension is registered — so the scene/harness RUNTIME-load this script
## (via `load(...)`, not `preload`) exactly when `ClassDB.class_exists
## ("SolvisBackend")` is true. When the extension is absent the mock provider
## is used instead, and this script is never compiled (mock-first, D49).

func date_to_jd(date: String) -> float:
	return SolvisBackend.date_to_jd(date)

func jd_to_date(jd: float) -> String:
	return SolvisBackend.jd_to_date(jd)

func format_datetime(jd: float) -> String:
	return SolvisBackend.jd_to_datetime(jd)

func unix_to_jd(secs: float) -> float:
	return SolvisBackend.unix_to_jd(secs)

func jd_to_unix(jd: float) -> float:
	return SolvisBackend.jd_to_unix(jd)
