#!/usr/bin/env bash

#  shellcheck disable=1091  ## 'source is valid here, but shellcheck doesn't know the path to it.'
#  shellcheck disable=2001  ## 'See if you can use ${variable//search/replace} instead.' Complains about good uses of sed.
#  shellcheck disable=2015  ## 'A && B || C is not if-then-else.' The one-line check form. _pass only fails if printing fails, and then _fail counts it too.
#  shellcheck disable=2016  ## 'Expressions don't expand in single quotes, use double quotes for that.' I know, and I often want an explicit '$'.
#  shellcheck disable=2034  ## 'variable appears unused.' Complains about valid use of variable indirection (e.g. later use of local -n var=$1)
#  shellcheck disable=2046  ## 'Quote to prevent word-splitting.' (OK for integers.)
#  shellcheck disable=2059  ## 'Variables in the printf format.' The \U escapes are built into the format on purpose, so printf expands them.
#  shellcheck disable=2086  ## 'Double quote to prevent globbing and word splitting.' (OK for integers.)
#  shellcheck disable=2155  ## 'Declare and assign separately to avoid masking return values.' Cumbersome and unnecessary.
#  shellcheck disable=2162  ## 'read without -r will mangle backslashes.'
#  shellcheck disable=2154  ## 'referenced but not assigned.' False hit on trap strings that assign the var they use (rc=$?).
#  shellcheck disable=2181  ## 'Check exit code directly, not indirectly with $?.'
#  shellcheck disable=2207  ## 'Prefer mapfile or read -a to split command output.'
#  shellcheck disable=2317  ## 'Can't reach.' (an 'exit' used for debugging makes a visual mess.)
#  shellcheck disable=2329  ## 'Never invoked.' False hit on cleanup, which the EXIT trap runs.

##	Purpose:
##		- Exhaustive, CI-friendly test harness for convert-base-v2. Exits non-zero if any check fails.
##		- Table-driven so cases are cheap to add: a check is one line (ID, mode, label, expected, then the argv).
##		- Coverage:
##			- CLI surface (version, help, examples, list).
##			- Deterministic conversions, base-name aliases, negatives, fractionals, precision, lower, raw.
##			- Custom symbol specs, including neg/dec markers.
##			- Errors and robustness: bad bases, bad digits, malformed input, shell-metachar input, oversized input.
##			- Binary/streaming: bit-perfect raw round-trips through every raw-capable base (power-of-2 via bit-packing, plus the base45/ascii85/z85/base91 codecs), fixed spec vectors for each codec, the byte-alignment guard, wrapped-input decoding, and a check that non-codec bases refuse raw binary. The base lists come from --list, so a base that is added or renamed is covered with no edit here.
##			- Performance and profiling (unless --quick): streaming throughput, a peak-memory ceiling on every power-of-2 base, and a codec throughput guard.
##			- Fuzz: random values round-tripped through every defined base (bases enumerated from the binary itself).
##			- Full-coverage symbol fuzz: for every base, a random-length string of its own random symbols is carried through a random target base and back. Base names and alphabets are read from the binary, so all bases are covered.
##			- Interop against the published implementations of the four big bases (qntm's base2048/base32768/base65536 and LLFourn's base2048), unpacked verbatim under utility/interop/thirdparty. Randomized bytes are encoded by both sides and compared, and each side reads the other's output back. Skips with a warning where node or cargo is missing; fails outright if a vendored reference no longer matches its manifest.
##			- Release and helper scripts: package.bash and make clean empty only a dir a build made, and the release, install and pin scripts print their own errors. install.ps1 installs from a stand-in release and refuses a tampered checksum, and the PowerShell files are ASCII. The packaged Windows exes and installers have the icon and the version they were built as. The benchmark and screenshot scripts run their commands clean, and stop when one fails.
##			- CI engine: cicd.bash, run from a copy with fake tools. The fuzz deadline and a real find, the knobs handed to this harness, what --quick runs and skips, the leak checks, -q, the step lines and what turned a step off, the dogfood copy, and the shellcheck, ruff and PSScriptAnalyzer gates. The backlog runs and the merge gate, their areas, --list, and that they never sync, dogfood, publish, install or change a tracked file. The pre-push hook, for main only.
##			- The harness itself: a run against a program that refuses everything, with Go off the PATH, counts each failure and reaches its summary.
##			- Cross-check against the bundled convert-base-v1 and convert-base-v1b scripts: a base both tools share is checked against both, a base only one has is checked against that one. Every output base each tool offers is either mapped or listed as excused, so a gap can't go unnoticed. A missing script skips its suite with a warning that the summary repeats.
##		- Knobs (env):
##			- CICDTEST_EXE ..........: path to the binary under test (default: ../lib/bin/convert-base-v2).
##			- CICDTEST_DO_LONGTEST ..: 1 for the exhaustive run (more fuzz iterations, larger inputs). cicd.bash sets it unless --quick, or with --long.
##			- CICDTEST_DO_PERF ......: 1 to run the performance section. cicd.bash sets it unless --quick.
##			- CICDTEST_QUICK ........: 1 to skip the packaging rebuild check. cicd.bash sets it under --quick.
##			- CICDTEST_FUZZ_ITERS ...: override the fuzz iteration count.
##			- CICDTEST_SELFCHECK ....: 1 in the run the harness makes of itself, which skips that self-check.
##			- CICDTEST_AREAS ........: run only these areas, space-separated. Empty runs them all.
##			                           cicd.bash --backlog-run-quick sets it.
##			- CICD_NO_SKIP ..........: 1 where every tool is installed, as in the container. A skip the run
##			                           didn't ask for, such as a missing node, then fails the run.
##	History: At bottom of script.

##	Copyright © 2023-2026 Jim Collier [ID: 2უNაɘ«҂թȹɤξπ๙¿ձϖ]
##	Licensed under The MIT License (MIT). Full text at:
##		https://mit-license.org/
##	SPDX-License-Identifier: MIT


set -Eeuo pipefail
export LANG="C.UTF-8" LC_ALL="C.UTF-8"

meDir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

## Areas. Each is the sections inside an `if fArea NAME` block, up to its
## `fi  ## area NAME`, and a name can have several blocks. CICDTEST_AREAS cuts
## a run to some of them. --areas prints each name and its sections, and
## fails on a section outside every block, so a new one can't go unlisted.
fAreaList(){
	awk '/^if fArea [a-z0-9]+/ { split($0, w, /[ ;]+/); area = w[3]; open = 1; if (!(area in seen)) { order[++n] = area; seen[area] = 1 }; next }
		/^fi  ## area / { if (!open || $4 != area) bad = bad " " NR; open = 0; next }
		/^[[:space:]]*section "/ {
			s = $0; sub(/^[[:space:]]*section "/, "", s); sub(/".*/, "", s)
			if (!open) bad = bad " " NR; else sections[area] = sections[area] (sections[area] == "" ? "" : "; ") s
		}
		END {
			if (bad != "" || open) { printf "test.bash: a section outside an area, or an area not closed, at line(s)%s\n", bad > "/dev/stderr"; exit 1 }
			for (i = 1; i <= n; i++) printf "%s\t%s\n", order[i], sections[order[i]]
		}' "${BASH_SOURCE[0]}"
}
fArea(){ [[ -z "${CICDTEST_AREAS:-}" || " ${CICDTEST_AREAS} " == *" $1 "* ]]; }
if [[ "${1:-}" == "--areas" ]]; then fAreaList; exit; fi
if [[ -n "${CICDTEST_AREAS:-}" ]]; then
	knownAreas=" $(fAreaList | cut -f1 | tr '\n' ' ')"
	for wantArea in ${CICDTEST_AREAS}; do
		[[ "${knownAreas}" == *" ${wantArea} "* ]] || { printf 'test.bash: no area named %s. They are:%s\n' "${wantArea}" "${knownAreas% }" >&2; exit 2; }
	done
	printf 'Areas: %s\n' "${CICDTEST_AREAS}"
fi

## Binary under test, and the optional legacy binaries for back-compat cross-checks.
EXE="${CICDTEST_EXE:-${meDir}/../lib/bin/convert-base-v2}"
EXE_V1="${meDir}/utility/convert-base-v1"
EXE_V1B="${meDir}/utility/convert-base-v1b"
doLong=0; [[ "${CICDTEST_DO_LONGTEST:-0}" == "1" ]] && doLong=1
## Performance section runs on any long run, or whenever the engine asks for it
## (it does so unless --quick was passed). A long run always includes it.
doPerf=0; { ((doLong)) || [[ "${CICDTEST_DO_PERF:-0}" == "1" ]]; } && doPerf=1
doQuick=0; [[ "${CICDTEST_QUICK:-0}" == "1" ]] && doQuick=1

## Guard against hangs: a check that doesn't return quickly is a failure, not a wait.
TIMEOUT=(); command -v timeout >/dev/null 2>&1 && TIMEOUT=(timeout 60)

## Colors + counters.
b=$'\e[1m'; dim=$'\e[2m'; grn=$'\e[32m'; red=$'\e[31m'; ylw=$'\e[33m'; rst=$'\e[0m'
declare -i TOTAL=0 PASS=0 FAIL=0
declare -a FAILURES=() WARNINGS=() UNASKED=()

source "${meDir}/utility/include/safe-rm.bash"
cbtRoot="$(realpath -- "${TMPDIR:-/tmp}")"
CBT_OUT="$(mktemp "${cbtRoot}/cbt-out.XXXXXX")"; CBT_ERR="$(mktemp "${cbtRoot}/cbt-err.XXXXXX")"; CBT_TMP="$(mktemp -d "${cbtRoot}/cbt.XXXXXX")"
cleanup(){ rm -f -- "${CBT_OUT}" "${CBT_ERR}"; fSafeRmUnder "${cbtRoot}" "${CBT_TMP}" || true; }
trap cleanup EXIT
## Removes what a check made under CBT_TMP: a folder through the guard, anything else as a file.
fTreeGone(){
	local p
	for p in "$@"; do
		if [[ -d "${p}" && ! -L "${p}" ]]; then fSafeRmUnder "${CBT_TMP}" "${p}"; elif [[ -e "${p}" || -L "${p}" ]]; then rm -f -- "${p}"; fi
	done
}

## Sandbox the user config: the binary writes a default one on its first run,
## and that must land here, not in whoever's home is running the tests. The
## warm-up run does the creating, so no later check sees the one-time note.
export XDG_CONFIG_HOME="${CBT_TMP}/xdg"
"${TIMEOUT[@]}" "${EXE}" --get-index-count >/dev/null 2>&1 || true

## Every raw-capable base comes from the RAW column of --list, so a base that is
## added or renamed is covered with no edit here. Both listings are scraped: the
## compatibility bases carry raw bytes like the rest, and the index filter drops
## the header rows. The power-of-2 bases are split out because they convert by
## bit-packing; what is left is the binary-to-text codecs. Up here since the
## streaming, frontend parity and perf areas all use them.
## Columns: INDEX NAME SIZE NEG DEC RAW ALIASES
declare -a RAW_BASES=() POW2_BASES=()
while read -r idx bname bsize _ _ rawcol _; do
	[[ "$idx" =~ ^[0-9]+$ ]] || continue
	[[ "$rawcol" == "yes" && "$bname" != "bytes" ]] || continue
	RAW_BASES+=("$bname")
	(( (bsize & (bsize - 1)) == 0 )) && POW2_BASES+=("$bname")
done < <("${EXE}" --list --list-compat 2>/dev/null)
## Inside $( ) or <( ) a non-zero status is often the answer: cmp and diff on a
## difference, a conversion that was refused. Ending the subshell there only cut
## the output short, so the status is left to whatever reads it.
trap 'rc=$?; ((BASH_SUBSHELL)) || { printf "\n%sHARNESS ABORTED (exit %s) at line %s: %s%s\n" "${red}" "$rc" "$LINENO" "$BASH_COMMAND" "${rst}" >&2; exit $rc; }' ERR

section(){ printf '\n%s>>> %s%s\n' "${b}" "$*" "${rst}"; }

## _run ARGS...           : run EXE with ARGS (argv, never a shell string), capture _out/_err/_rc.
## _run_in FILE ARGS...   : same, but feed FILE on stdin.
## A bare x="$(...)" that runs the program ends the whole run when a conversion
## is refused. A single run goes through these instead, and a pipeline ends in
## "|| true". Either way the check after it judges what came out.
_run(){    _rc=0; "${TIMEOUT[@]}" "${EXE}" "$@"        >"${CBT_OUT}" 2>"${CBT_ERR}" || _rc=$?; _out="$(<"${CBT_OUT}")"; _err="$(<"${CBT_ERR}")"; }
_run_in(){ local f="$1"; shift; _rc=0; "${TIMEOUT[@]}" "${EXE}" "$@" <"$f" >"${CBT_OUT}" 2>"${CBT_ERR}" || _rc=$?; _out="$(<"${CBT_OUT}")"; _err="$(<"${CBT_ERR}")"; }

## Every check has an ID, the first argument here: when the test was written,
## as minutes since 2000-01-01 UTC in lower case Crockford base 32.
## `utility/test-ids.py new` makes one, and `test-ids.py check` refuses a check
## without one or two tests sharing one. Loops share their site's ID, and the label tells the runs apart.
## A bad ID fails the check, so a function handed an empty one shows up.
_pass(){
	[[ "$1" =~ ^[0-9a-hjkmnp-tv-z]{5,}$ ]] || { _fail "$1" "$2" "bad test ID"; return; }
	PASS=$((PASS + 1)); TOTAL=$((TOTAL + 1)); printf '%sPASS %s %s%s\n' "${dim}" "$1" "$2" "${rst}"
}
_fail(){ FAIL=$((FAIL + 1)); TOTAL=$((TOTAL + 1)); printf '%sFAIL %s %s%s\n     %s\n' "${red}" "$1" "$2" "${rst}" "$3"; FAILURES+=("$1 $2 :: $3"); }
## A suite that did not run at all. Not a failure, but it must not read as one
## more quiet line either, so the summary repeats every one of these. IDS is a
## space-separated list of the checks that were skipped, one line each. A third
## argument of "asked" marks a skip the run asked for, like --quick's.
_warn(){
	local wid
	for wid in $1; do
		printf '%sSKIP %s %s%s\n' "${ylw}" "$wid" "$2" "${rst}"
		if [[ "${3:-}" != "asked" ]]; then UNASKED+=("$wid"); fi
	done
	WARNINGS+=("$2 ($1)")
}

## Assert against the last _run/_run_in result.
##   _assert ID MODE LABEL EXPECTED
##   MODE: eq | ne | ok | err | errmsg  (errmsg checks stderr contains EXPECTED)
_assert(){
	local id="$1" mode="$2" label="$3" expected="${4:-}"
	if ((_rc == 124)); then _fail "$id" "$label" "timed out"; return; fi
	case "$mode" in
		eq)     { ((_rc == 0)) && [[ "$_out" == "$expected" ]]; } && _pass "$id" "$label" || _fail "$id" "$label" "rc=$_rc out=[$_out] want=[$expected] err=[$_err]" ;;
		ne)     { ((_rc == 0)) && [[ "$_out" != "$expected" ]]; } && _pass "$id" "$label" || _fail "$id" "$label" "rc=$_rc out=[$_out] should-differ-from=[$expected]" ;;
		ok)     ((_rc == 0)) && _pass "$id" "$label" || _fail "$id" "$label" "expected success, rc=$_rc err=[$_err]" ;;
		err)    ((_rc != 0)) && _pass "$id" "$label" || _fail "$id" "$label" "expected failure, got rc=0 out=[$_out]" ;;
		errmsg) { ((_rc != 0)) && [[ "$_err" == *"$expected"* ]]; } && _pass "$id" "$label" || _fail "$id" "$label" "rc=$_rc err=[$_err] want-substr=[$expected]" ;;
		*)      _fail "$id" "$label" "unknown assert mode '$mode'" ;;
	esac
}

## check ID MODE LABEL EXPECTED -- ARGS...   (ARGS go straight to the binary as argv)
check(){ local id="$1" mode="$2" label="$3" expected="$4"; shift 4; [[ "${1:-}" == "--" ]] && shift; _run "$@"; _assert "$id" "$mode" "$label" "$expected"; }

## Random numbers come from $SRANDOM, which costs no fork.
[[ -n "${SRANDOM:-}" ]] || { printf 'test.bash needs bash 5.1 or later, for $SRANDOM. This is %s.\n' "${BASH_VERSION}" >&2; exit 1; }

## Random base-10 integer, 1..maxlen digits, no leading zeros.
_rand_int(){
	local -i maxlen="$1"
	local -i len=$(( 1 + SRANDOM % maxlen ))
	local digits="" chunk
	while (( ${#digits} < len )); do printf -v chunk '%09d' $(( SRANDOM % 1000000000 )); digits+="$chunk"; done
	digits="${digits:0:len}"
	digits="${digits#"${digits%%[!0]*}"}"
	[[ -z "$digits" ]] && digits="0"
	printf '%s' "$digits"
}


if fArea cli; then
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## CLI surface
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
section "CLI surface"
_run --version
{ ((_rc == 0)) && [[ "$_out" == "convert-base-v2 v"* ]]; } && _pass d9dma "--version prints a version" || _fail d9dma "--version prints a version" "rc=$_rc out=[$_out]"
for _vflag in -v -V; do
	_run "$_vflag"
	{ ((_rc == 0)) && [[ "$_out" == "convert-base-v2 v"* ]]; } && _pass ddf8n "$_vflag prints a version" || _fail ddf8n "$_vflag prints a version" "rc=$_rc out=[$_out]"
done
## The library's lib/vX.Y.Z tags sit on the command's release commits, and a
## build from a clone once stamped the library's version on the command.
_run --version
{ ((_rc == 0)) && [[ "$_out" == "convert-base-v2 v"[1-9]* ]]; } && _pass ddg7f "--version: command tag" || _fail ddg7f "--version: command tag" "out=[$_out]"
## The first line is for scripts: the name, the version, then the build number
## when the build was stamped, with no space at either end. Crockford base32,
## lower case, so no i, l, o or u. A build between releases ends with its date.
## The copyright line follows, and nothing else.
cbVerRe='^convert-base-v2 v[^[:space:]]+( build [0-9a-hjkmnp-tv-z]+( \([0-9]{4}-[0-9]{2}-[0-9]{2}\))?)?'$'\n''Copyright © [0-9-]+ Jim Collier [^'$'\n'']+\.$'
_run --version
{ ((_rc == 0)) && [[ "$_out" =~ ${cbVerRe} ]]; } && _pass ddgdx "--version format" || _fail ddgdx "--version format" "out=[$_out]"
## make stamps the commit's time, never the clock, so a release rebuilds to its checksums.
cbEpoch="$(git -C "${meDir}" log -1 --format=%ct 2>/dev/null || true)"
if [[ -z "${cbEpoch}" ]] || ! command -v make >/dev/null 2>&1; then
	_warn ddgdy "make build stamp not checked (needs git and make)"
else
	cbMake="$(make -n -C "${meDir}/../lib" local debug wasm release 2>/dev/null || true)"
	{ (($(grep -cF -- "-X main.buildEpoch=${cbEpoch}" <<<"$cbMake") == 3)) && grep -qF -- "--build-epoch '${cbEpoch}'" <<<"$cbMake"; } && _pass ddgdy "make build-epoch stamp" || _fail ddgdy "make build-epoch stamp" "want ${cbEpoch} in local, debug, wasm and release: [$cbMake]"
fi
check d9dmb ok  "--help exits 0"          -   --help
check d9dmc ok  "-h exits 0"              -   -h
check d9dmd ok  "--examples exits 0"      -   --examples
## Explicit --help/--examples go to stdout so they can be piped (BxZNl-18).
_run --help
{ ((_rc == 0)) && [[ -n "$_out" ]] && [[ "$_out" == *Usage* ]]; } && _pass d9qda "--help writes to stdout" || _fail d9qda "--help writes to stdout" "rc=$_rc outlen=${#_out}"
_run --examples
{ ((_rc == 0)) && [[ -n "$_out" ]] && [[ "$_out" == *Examples* ]]; } && _pass d9qdb "--examples writes to stdout" || _fail d9qdb "--examples writes to stdout" "rc=$_rc outlen=${#_out}"
_run --version; cbVer="$_out"
_run --about
{ ((_rc == 0)) && [[ "$_out" == "${cbVer}"$'\n'* ]] && [[ "$_out" == *"Copyright ©"* ]] && [[ "$_out" == *GPL-2.0-or-later* ]] && [[ "$_out" == *"https://github.com/jim-collier/convert-base-v2"* ]]; } && _pass ddf3h "--about names version, copyright, license, home" || _fail ddf3h "--about names version, copyright, license, home" "rc=$_rc out=[$_out]"
_run --donate
{ ((_rc == 0)) && [[ "$_out" == *"https://github.com/sponsors/jim-collier"* ]] && [[ "$_out" == *"https://ko-fi.com/jimcollier"* ]]; } && _pass ddf3j "--donate lists both support links" || _fail ddf3j "--donate lists both support links" "rc=$_rc out=[$_out]"
## Several informational flags each print once, in the order given.
_run --donate --version
{ ((_rc == 0)) && [[ "$_out" == "convert-base-v2 is free"* ]] && [[ "$_out" == *$'\n\n'"${cbVer}" ]]; } && _pass ddf3k "--donate --version prints both, in order" || _fail ddf3k "--donate --version prints both, in order" "rc=$_rc out=[$_out]"
_run --version --donate
{ ((_rc == 0)) && [[ "$_out" == "${cbVer}"$'\n\n'"convert-base-v2 is free"* ]]; } && _pass ddf3m "--version --donate prints both, in order" || _fail ddf3m "--version --donate prints both, in order" "rc=$_rc out=[$_out]"
_run --help --donate --help
{ ((_rc == 0)) && [[ "$_out" == "${cbVer}"* ]] && [[ "$_out" == *"https://ko-fi.com/jimcollier"* ]] && (($(grep -c '^Usage:' <<<"$_out") == 1)); } && _pass ddf3n "--help --donate --help prints help once, then donate" || _fail ddf3n "--help --donate --help prints help once, then donate" "rc=$_rc out=[$_out]"
## --about opens with the version and copyright lines, so --version adds nothing to it.
_run --about --version
{ ((_rc == 0)) && (($(grep -cxF -- "${cbVer%%$'\n'*}" <<<"$_out") == 1)) && [[ "$_out" == "${cbVer}"$'\n'* ]]; } && _pass ddf3p "--about covers --version" || _fail ddf3p "--about covers --version" "rc=$_rc out=[$_out]"
## No-args error path keeps help on stderr, exit 2, stdout empty.
_run
{ ((_rc == 2)) && [[ -z "$_out" ]] && [[ -n "$_err" ]]; } && _pass d9qdc "no-args help stays on stderr" || _fail d9qdc "no-args help stays on stderr" "rc=$_rc outlen=${#_out} errlen=${#_err}"
_run --list
{ ((_rc == 0)) && [[ "$_out" == *NAME* ]]; } && _pass d9dme "--list lists bases" || _fail d9dme "--list lists bases" "rc=$_rc"
## --list has an INDEX column, and row 0's name matches --by-index=0 (BxZNl-19).
_run --list
{ ((_rc == 0)) && [[ "$_out" == *INDEX* ]]; } && _pass d9qdg "--list has an INDEX column" || _fail d9qdg "--list has an INDEX column" "rc=$_rc"
## awk consumes the whole stream (NR==2 is the first data row) to avoid a SIGPIPE.
list_idx0="$("${EXE}" --list 2>/dev/null | awk 'NR==2{print $2}' || true)"
_run --get-base-name --by-index=0; byidx0="$_out"
[[ "$list_idx0" == "$byidx0" && -n "$byidx0" ]] && _pass d9qdh "--list INDEX 0 matches --by-index=0" || _fail d9qdh "--list INDEX 0 matches --by-index=0" "list=[$list_idx0] byidx=[$byidx0]"
## --list-compat shows only the v1/v1b compatibility bases, --list only the rest,
## and the two together cover every index exactly once. A compat base must still
## be reachable by name, it just isn't advertised in the everyday listing.
list_n="$("${EXE}" --list 2>/dev/null | awk '$1 ~ /^[0-9]+$/' | wc -l || true)"
compat_n="$("${EXE}" --list-compat 2>/dev/null | awk '$1 ~ /^[0-9]+$/' | wc -l || true)"
_run --get-index-count; total_n="$_out"
(( compat_n > 0 )) && _pass dafew "--list-compat lists compatibility bases (${compat_n})" || _fail dafew "--list-compat lists compatibility bases" "got ${compat_n}"
(( list_n + compat_n == total_n )) && _pass dafex "--list plus --list-compat covers every index" || _fail dafex "--list plus --list-compat covers every index" "list=${list_n} compat=${compat_n} total=${total_n}"
_run --list
{ ((_rc == 0)) && [[ "$_out" != *_compat_* ]]; } && _pass dafey "--list hides compatibility bases" || _fail dafey "--list hides compatibility bases" "rc=$_rc"
check dafez eq  "compat base still resolves" 128_compat_v1 -- --get-base-name 128v1compat
## The byte base gave up these names to the --binary flag.
oldnames=""
for oldname in binary bin raw; do "${EXE}" --get-base-name "$oldname" >/dev/null 2>&1 && oldnames+=" $oldname"; done
[[ -z "$oldnames" ]] && _pass ddg7m "retired byte-base names gone" || _fail ddg7m "retired byte-base names gone" "still resolve:${oldnames}"
## The ALIASES column lists the other names only. Columns: INDEX NAME SIZE NEG DEC RAW ALIASES
aliasdup="$("${EXE}" --list --list-compat 2>/dev/null | awk '$1 ~ /^[0-9]+$/ { for (i = 7; i <= NF; i++) { a = $i; sub(/,$/, "", a); if (a == $2) print $2 } }' || true)"
[[ -z "$aliasdup" ]] && _pass ddg7q "--list alias/name dupes" || _fail ddg7q "--list alias/name dupes" "repeated on: ${aliasdup}"
## A dash digit can't double as the negative marker, so those bases use "~" or
## none. Every base is checked. One already on "~" or off can't break the rule,
## so its digits aren't read.
dashneg=""
while read -r dnidx dnname _ dnneg _; do
	[[ "$dnidx" =~ ^[0-9]+$ ]] || continue
	[[ "$dnneg" == "~" || "$dnneg" == "(off)" ]] && continue
	dnsyms="$("${EXE}" --show-symbols-0 "$dnname" 2>/dev/null | tr '\0' '\n' || true)"
	[[ $'\n'"${dnsyms}"$'\n' == *$'\n-\n'* ]] || continue
	dashneg+=" ${dnname}=${dnneg}"
done < <("${EXE}" --list --list-compat 2>/dev/null)
[[ -z "$dashneg" ]] && _pass ddg7p "dash digit vs neg marker" || _fail ddg7p "dash digit vs neg marker" "bases:${dashneg}"
## The README bases table is generated from the binary, so a renamed base leaves
## it pointing at a name that no longer exists. Nothing else notices that.
README_MD="${meDir}/../README.md"
if [[ -r "${README_MD}" ]]; then
	## Names and aliases from one listing. A README name that is neither still
	## gets the program's own lookup, which also takes a prefix or other case.
	declare -A readme_known=()
	while read -r rkidx rkname _ _ _ _ rkaliases; do
		[[ "$rkidx" =~ ^[0-9]+$ ]] || continue
		readme_known["$rkname"]=1
		read -ra rkalias <<<"${rkaliases//,/ }"
		for rka in "${rkalias[@]}"; do readme_known["$rka"]=1; done
	done < <("${EXE}" --list --list-compat 2>/dev/null)
	readme_stale=""; readme_n=0
	while read -r rname; do
		readme_n=$((readme_n + 1))
		[[ -n "${readme_known["$rname"]:-}" ]] && continue
		"${TIMEOUT[@]}" "${EXE}" --get-base-name "$rname" >/dev/null 2>&1 || readme_stale+=" ${rname}"
	done < <(grep -oP '^\| *[0-9]+ \| *\K[^ |]+' "${README_MD}" | sort -u)
	{ (( readme_n >= 20 )) && [[ -z "$readme_stale" ]]; } \
		&& _pass dakbk "README bases table resolves (${readme_n} names)" \
		|| _fail dakbk "README bases table resolves" "scraped=${readme_n} stale:${readme_stale:- none}"
else
	_warn dakbk "README bases table not checked: no readable file at ${README_MD}"
fi
## The Go example in the library doc has to build against this tree and give
## the command's answer. It's the first ~~~go block there, run as main's body.
GODOC_MD="${meDir}/../use_in_your_code.md"
GODOC_DIR="${CBT_TMP}/godoc"
if ! go env GOVERSION >/dev/null 2>&1; then
	_warn ddype "Go doc example skipped: needs a Go toolchain"
elif ! gdBody="$(awk '/^~~~go$/ {on = 1; next} on && /^~~~$/ {exit} on' "${GODOC_MD}" 2>/dev/null)" || [[ -z "$gdBody" ]]; then
	_fail ddype "Go doc example" "no ~~~go block in ${GODOC_MD}"
else
	mkdir -p "${GODOC_DIR}"
	printf 'module godoc\n\ngo 1.21\n\nrequire github.com/jim-collier/convert-base-v2/lib v0.0.0\n\nreplace github.com/jim-collier/convert-base-v2/lib => %s\n' \
		"$(cd "${meDir}/../lib" && pwd)" >"${GODOC_DIR}/go.mod"
	{
		printf 'package main\n\nimport (\n\t"fmt"\n\n\t"github.com/jim-collier/convert-base-v2/lib/convertbase"\n)\n\nfunc main() {\n'
		printf '%s\n' "$gdBody"
		printf '\tif err != nil {\n\t\tpanic(err)\n\t}\n\tfmt.Println(out)\n}\n'
	} >"${GODOC_DIR}/main.go"
	gdWant="$("${EXE}" --from 10 --to 62 86434491232548995369 2>/dev/null || true)"
	if gdGot="$(cd "${GODOC_DIR}" && GOFLAGS=-mod=mod GOPROXY=off go run . 2>"${CBT_ERR}")" && [[ -n "$gdWant" && "$gdGot" == "$gdWant" ]]; then
		_pass ddype "Go doc example builds and matches the command"
	else
		_fail ddype "Go doc example builds and matches the command" "want=[$gdWant] got=[${gdGot:-}] $(tail -2 "${CBT_ERR}" | tr '\n' ' ')"
	fi
fi
## --by-index outside a query mode is ignored, with a stderr note. The note
## reads like every other unused flag's since 2026100516265602, so the wording
## checked changed from "--by-index is ignored".
_run --by-index 3 255 16
{ ((_rc == 0)) && [[ "$_out" == FF ]] && [[ "$_err" == *"--by-index does nothing"* ]]; } && _pass d9qdj "--by-index note in conversion mode" || _fail d9qdj "--by-index note in conversion mode" "rc=$_rc out=[$_out] err=[$_err]"

## Base-introspection query flags (used by the full-coverage fuzz below).
_run --get-index-count
{ ((_rc == 0)) && [[ "$_out" =~ ^[0-9]+$ ]] && ((_out > 0)); } && _pass d9e24 "--get-index-count prints a count" || _fail d9e24 "--get-index-count prints a count" "rc=$_rc out=[$_out]"
check d9e25 eq     "--get-base-name --by-index=0" 2               -- --get-base-name --by-index=0
check d9e26 eq     "--get-base-name alias hex"    16              -- --get-base-name hex
check d9e27 errmsg "--by-index out of range"      'out of range'  -- --get-base-name --by-index=999999
check d9e28 errmsg "query needs a selector"       'select a base' -- --get-base-name
_run --show-symbols 16
{ ((_rc == 0)) && [[ "$_out" == "0123456789ABCDEF" ]]; } && _pass d9n17 "--show-symbols 16 concatenates 16 symbols" || _fail d9n17 "--show-symbols 16 concatenates 16 symbols" "rc=$_rc out=[$_out]"


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Basic conversions and aliases
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
section "Basic conversions and aliases"
check d9dmf eq  "255 -> 16"               FF        -- 255 16
check d9dmg eq  "255 -> 8"                377       -- 255 8
check d9dmh eq  "255 -> 2"                11111111  -- 255 2
check d9dmj eq  "hex FF -> 10"            255       -- --from 16 FF
check d9dmk eq  "bin 11111111 -> 10"     255       -- --from 2 11111111
check d9dmm eq  "alias hex -> 10"         255       -- --from hex FF
check d9dmn eq  "alias octal out"         377       -- 255 octal
check d9dmp eq  "alias decimal in"        2A        -- --from decimal 42 16
check d9dmq eq  "leading zeros ignored"   FF        -- 000255 16
check d9dmr eq  "--to flag beats posn"    FF        -- --to 16 255 10
## "base"/"base-"/"base_"/"base " prefix on any name or alias.
check d9n2q eq  "base16 prefix"           FF        -- 255 base16
check d9n2r eq  "base-16 prefix"          FF        -- 255 base-16
check d9n2s eq  "base_16 prefix"          FF        -- 255 base_16
check d9n2t eq  "base hex prefix"         FF        -- 255 "base hex"
check d9n2v eq  "base-hex prefix in"      255       -- --from base-hex FF
check d9n2w eq  "base_ prefix on alias"   255       -- --from base_hex FF
## Crockford base32 is asymmetric: reads O as 0, I/L as 1 (case-insensitive),
## but never emits them. O1=1, I1=L1=33, LO=32; output for 24 stays R (no O/I/L).
check d9qcs eq  "32c decode O->0"          1         -- --from 32c --to 10 -- O1
check d9qct eq  "32c decode o->0"          1         -- --from 32c --to 10 -- o1
check d9qcv eq  "32c decode I->1"          33        -- --from 32c --to 10 -- I1
check d9qcw eq  "32c decode L->1"          33        -- --from 32c --to 10 -- L1
check d9qcx eq  "32c decode l->1"          33        -- --from 32c --to 10 -- l1
check d9qcy eq  "32c encode stays strict"  r         -- --from 10 --to 32c -- 24


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Negatives, fractionals, precision, lower, raw
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
section "Negatives, fractionals, precision, lower, raw"
check d9dms eq  "negative -- guard"       -1E240    -- -- -123456 16
check d9dmt eq  "fractional 1.5 -> 16"    1.8       -- 1.5 16
## 1.5 -> base3 is 1.1111...; at precision 2 it rounds half-up (0.111.. -> "12"3), not truncates.
check d9p1r eq  "fractional rounding"     1.12      -- --precision 2 1.5 3
## More fixed fractional pins (fuzz only does integers, so the frac path needs
## its own coverage): signed fractions, a clean power-of-two fraction, and the
## imprecise 0.1 tail rounded to precision.
check d9qe4 eq  "fraction 0.5 -> 16"       0.8       -- --number 0.5 16
check d9qe5 eq  "neg fraction -0.5 -> 2"   -0.1      -- --number --precision 6 -- -0.5 2
check d9qe6 eq  "neg mixed -255.5 -> 16"   -FF.8     -- --number -- -255.5 16
check d9qe7 eq  "fraction 255.5 -> 16"     FF.8      -- --number 255.5 16
check d9qe8 eq  "fraction 0.1 -> 16 p6"     0.19999A -- --number --precision 6 0.1 16
## Auto precision (the default): output frac length tracks the input's scaled by
## base size, so a short decimal input does not grow an invented tail. Weird
## corners: widening (dec->bin), narrowing (hex->dec), an odd base ratio, a
## terminating value that trims, and a big base down to a small one.
check d9s8z eq  "auto 0.1 -> 16"            0.1A      -- --number 0.1 16
check d9s90 eq  "auto 0.1 -> 2"             0.00011   -- --number 0.1 2
check d9s91 eq  "auto 0.1 -> 3"             0.0022    -- --number 0.1 3
check d9s92 eq  "auto FF.8 -> 10"           255.5     -- --from 16 --to 10 FF.8
check d9s93 eq  "auto 0.5 -> 2 (trims)"     0.1       -- --number 0.5 2
check d9s94 eq  "auto 0.9 -> 2 (round up)"  0.11101   -- --number 0.9 2
check d9s95 eq  "auto 288 -> 10"            0.0035    -- --from 288j1 --to 10 0.1
check d9s96 eq  "auto tiny 0.000001 -> 16"  0.000011  -- --number 0.000001 16
## Independent (non-round-trip) known-value pins for bases that otherwise only
## get self-round-trip fuzz, so a bug mirrored in encode+decode can't hide.
check daff0 eq  "pin 1000000 -> 60tc"      4cmf      -- --number 1000000 60tc
check daff1 eq  "pin 65535 -> 60tc"        JCF       -- --number 65535 60tc
check d9qe9 eq  "pin 1000000 -> 62"        4C92      -- --number 1000000 62
check d9qea eq  "pin 1000000 -> 36"        LFLS      -- --number 1000000 36
check d9qeb eq  "pin 1000000 -> 85ipv6"    1rYy      -- --number 1000000 85ipv6
check d9qec eq  "pin 65535 -> 62"          H31       -- --number 65535 62
check d9dmv eq  "--lower on hex"          ff        -- --lower 255 16
check d9dmw errmsg "--lower on mixed-case" "--lower is invalid for mixed-case" -- --lower 9 62
check ddg7h eq  "--upper on 32c"          R         -- --upper --to 32c 24
check ddg7j errmsg "--upper on mixed-case" "--upper is invalid for mixed-case" -- --upper 255 62
check ddg7k errmsg "--upper with --lower"  'not both' -- --upper --lower 255 16
## The case flags apply to digits only. A marker is not a digit, so recasing it
## yields a value the same base cannot read back - and no output would show it.
check dats2 eq  "--lower keeps neg marker" "Nff"    -- --lower --to 16 --to-neg N -- -255
check dats3 eq  "--upper keeps dec marker" "FF.8"   -- --upper --to 16 --to-dec . -- 255.5
check dats4 eq  "--lower keeps both"       "Nff.8"  -- --lower --to 16 --to-neg N -- -255.5
## Precision is bounded, the same way the browser and reactor builds bound it:
## the scale factor is one power of the output base, so a mistyped value asks
## for gigabytes before it asks for anything else.
check dats5 errmsg "precision upper bound" 'at most' -- --precision 100000000 0.1 16
check dats6 ok  "precision at the bound"   -         -- --precision 100000 0.1 16
## --no-newline: exact bytes, no trailing newline.
_run --no-newline 255 16
{ ((_rc == 0)) && [[ "$(wc -c <"${CBT_OUT}")" == "2" ]]; } && _pass d9mxs "--no-newline has no trailing newline" || _fail d9mxs "--no-newline has no trailing newline" "bytes=$(wc -c <"${CBT_OUT}")"
## --raw was this flag's old name, and it overlapped the raw-byte base.
check ddg7n errmsg "--raw is not a flag"   'unknown flag' -- --raw 255 16


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Custom symbol specs
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
section "Custom symbol specs"
check d9dmx eq  "custom in, fractional"   148.25    -- --from-symbols ABCD --to 10 CBBA.B
check d9dmy eq  "custom out, neg+dec"     -9FCC.8M6 -- --from-symbols "aeiouy.-_0" --from-neg "~" --from-dec "/" --to 20ws "~y0-._/ooo"
## Markers are separate from the symbols. The retired in-string tokens must be an
## error, never silently absorbed as a digit.
check dacnz errmsg "retired neg= token"   'no longer part of the symbol spec' -- --from-symbols "0123456789 neg=~" --to 10 5
check dacp0 errmsg "retired dec= token"   'no longer part of the symbol spec' -- --from-symbols "0123456789 dec=," --to 10 5
check dacp1 errmsg "retired pad= token"   'no longer part of the symbol spec' -- --from-symbols "0123456789 pad==" --to 10 5
## Markers apply to named bases too, not just custom alphabets.
check dacp2 eq  "marker on named base"    -255      -- --from 16 --from-neg "~" --to 10 "~ff"
check dacp3 eq  "marker on output base"   "~FF"     -- --from 10 --to 16 --to-neg "~" -- -255
check dacp4 errmsg "marker collides"      'is also a digit' -- --from 16 --from-neg "a" --to 10 ff
check dacp5 errmsg "markers vs bytes"     'is raw bytes' -- --from bytes --from-neg "~" --to 16 5
check d9dmz ok  "custom both sides"       -         -- --from-symbols ABCD --to-symbols 0123 CBBA
check d9dn0 errmsg "one-symbol spec fails" 'at least 2 symbols' -- --from-symbols A 5 16
## Spec parser edge cases: multi-token comma split makes a base-4 alphabet
## (decimal 3 stays a single digit "3"; the old bug made it base-3); escaped
## space is a literal-space digit; a digit that contains a marker is rejected.
check d9qed eq  "spec comma-split -> base4"  3        -- --number --from 10 --to-symbols "0,1 2 3" 3
check d9qee eq  "spec escaped-space digit"   2        -- --from-symbols 'a\ b' --to 10 -- b
check d9qef err "spec marker-in-digit"       -        -- --from-symbols "a b a.b" --to 10 -- a.b
## 85ps carries a literal comma and backslash as their own digits; its alphabet
## must stay exactly 85 symbols (regression pin for the escape/comma-split bug).
sym85=$("${EXE}" --show-symbols-0 85ps 2>/dev/null | tr '\0' '\n' | grep -c . || true)
[[ "$sym85" == 85 ]] && _pass d9qeg "85ps has exactly 85 symbols" || _fail d9qeg "85ps has exactly 85 symbols" "got=$sym85"
fi  ## area cli

if fArea config; then
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Config file loading (a user-defined base via --config)
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
section "Config file"
cfg="${CBT_TMP}/bases.shcl"
{
	printf 'base: myb\n\taliases: mybase, mb\n\tsymbols: "z y x w"\n\n'
	printf 'base: u12\n\tsymbols: "0123456789-_"\n\tnegative: N\n\n'
	printf 'base: nodec\n\tsymbols: 0123456789\n\tdecimal:\n\n'
	printf 'base: fruit4\n\tsymbols:\n\t\t* 🍎\n\t\t* 🍊\n\t\t* 🍋\n\t\t* 🍌\n\n'
	printf 'base: spacey\n\tsymbols: "a b", c, d, e\n'
} >"$cfg"
## The custom 4-symbol base "myb" resolves only when the config is loaded.
check d9qeh eq  "config base loads"        yx        -- --config "$cfg" --from 10 --to myb 6
check d9qej errmsg "config base absent otherwise" 'unknown base' -- --from 10 --to myb 6
check d9qek errmsg "explicit missing config errors" 'no such file' -- --config "${CBT_TMP}/nope.shcl" 255 16
## Extra names from the aliases field; the "base:" line stays canonical.
check dafvq eq  "config alias resolves"    yx        -- --config "$cfg" --from 10 --to mb 6
check dafvr eq  "config canonical name"    myb       -- --config "$cfg" --get-base-name mybase
## A marker set, and a marker switched off on purpose by leaving it empty.
check dafvs eq  "config negative marker"   N11       -- --config "$cfg" --from 10 --to u12 -- -13
check dafvt errmsg "config empty marker disables" 'no decimal marker' -- --config "$cfg" --from 10 --to nodec 12.5
## Both list spellings: stacked one per line, and inline with a symbol that
## carries a space of its own.
check dafvv eq  "config stacked list"      '🍊🍋'    -- --config "$cfg" --from 10 --to fruit4 6
spacesym=$("${EXE}" --config "$cfg" --show-symbols-0 spacey 2>/dev/null | tr '\0' '|' || true)
[[ "$spacesym" == 'a b|c|d|e' ]] && _pass dafvw "config symbol with a space" || _fail dafvw "config symbol with a space" "got='$spacesym'"
## A typo has to fail loudly: silently dropping a field means the wrong alphabet.
printf 'base: x\n\tsybmols: abc\n' >"${CBT_TMP}/typo.shcl"
check dafvx errmsg "config typo rejected"  'unknown field' -- --config "${CBT_TMP}/typo.shcl" 255 16
## A quoted name is a typo too, and it used to slip past the check unseen.
printf 'base: x\n\tsymbols: abc\n\t"weird.field": 1\n' >"${CBT_TMP}/quoted.shcl"
check datqc errmsg "config quoted typo rejected" 'unknown field' -- --config "${CBT_TMP}/quoted.shcl" 255 16
## A field written twice reads back as nothing, so the base would quietly get a
## default instead of what the file says.
printf 'base: x\n\tsymbols: abc\n\tnegative: A\n\tnegative: B\n' >"${CBT_TMP}/twice.shcl"
check datqd errmsg "config repeated field rejected" 'more than once' -- --config "${CBT_TMP}/twice.shcl" 255 16
## A field indented under another one was never read, and the empty field above
## it switched its marker off.
printf 'base: x\n\tsymbols: abc\n\tnegative:\n\t\tdecimal: X\n' >"${CBT_TMP}/nested.shcl"
check ddf58 errmsg "config nested field rejected" 'line 4: base "x": "decimal" is nested under negative' -- --config "${CBT_TMP}/nested.shcl" 255 16
printf 'base: x\n\tsymbols: abc\n  bogus indent\n' >"${CBT_TMP}/bad.shcl"
check dafvy errmsg "config bad line rejected" 'line 3'          -- --config "${CBT_TMP}/bad.shcl" 255 16
## --help goes on past a config that won't load and says why in its config
## section. It used to stop at the error, and called an unreadable file loaded.
_run --config "${CBT_TMP}/bad.shcl" --help
{ ((_rc == 0)) && [[ "$_out" == *Usage:* ]] && grep -qF "bad.shcl" <<<"$_out" && grep -qF "[not loaded]" <<<"$_out" && grep -qF "line 3:" <<<"$_out" && [[ "$_out" == *"(optional user-specified flags)"* ]]; } && _pass ddgsy "--help shows a config error and prints the rest" || _fail ddgsy "--help shows a config error and prints the rest" "rc=$_rc err=[$_err] out=[$_out]"
## Both the default user path, which a normal run skips when it won't open, and
## a typed one, which a normal run refuses.
lockedcfg="${CBT_TMP}/xdg-locked/convert-base-v2/convert-base-v2.shcl"
mkdir -p "${lockedcfg%/*}"
printf 'base: lockd\n\tsymbols: abcd\n##    Format   3\n' >"$lockedcfg"; chmod 000 "$lockedcfg"
if [[ -r "$lockedcfg" ]]; then
	_warn ddgsz "--help unreadable config not checked (running as root)"
else
	for lockedhow in default typed; do
		if [[ "$lockedhow" == default ]]; then XDG_CONFIG_HOME="${CBT_TMP}/xdg-locked" _run --help; else _run --config "$lockedcfg" --help; fi
		{ ((_rc == 0)) && grep -qF "[unreadable]" <<<"$_out" && ! grep -qF "[loaded]" <<<"$_out"; } && _pass ddgsz "--help unreadable config ($lockedhow path)" || _fail ddgsz "--help unreadable config ($lockedhow path)" "rc=$_rc err=[$_err] out=[$_out]"
	done
fi
chmod 600 "$lockedcfg"
## SHCL leaves a backslash alone, so the symbol spec's own escape still puts a
## space inside a digit. SHCL's own escapes are names between two marks, and an
## unknown one is refused.
## Both files name the current format, since one without it is read the old
## way (see the migration section).
printf 'base: bs\n\tsymbols: a\\ b c\n##    Format   3\n' >"${CBT_TMP}/bslash.shcl"
bssym=$("${EXE}" --config "${CBT_TMP}/bslash.shcl" --show-symbols-0 bs 2>/dev/null | tr '\0' '|' || true)
[[ "$bssym" == 'a b|c' ]] && _pass ddf4s "config bare backslash escape" || _fail ddf4s "config bare backslash escape" "got='$bssym'"
printf 'base: bs\n\tsymbols: "a\342\227\211NOPE\342\227\211 b"\n##    Format   3\n' >"${CBT_TMP}/bslashq.shcl"
check ddf4t errmsg "config bad escape rejected" 'line 2'     -- --config "${CBT_TMP}/bslashq.shcl" 255 16
## A raw block under symbols used to be reported as missing symbols, and under
## most other fields it was dropped. Rows of digits are ambiguous, so it's refused.
## Stamped, since a file with no Format line is read the way v3.0.0 read it.
printf 'base: rb\n\tsymbols:\n\t\t~~~\n\t\tABCD\n\t\tEFGH\n\t\t~~~\n##    Format   3\n' >"${CBT_TMP}/rawsym.shcl"
check ddf9c errmsg "config raw block symbols rejected" 'line 2: base "rb": symbols takes a one-line value, not a raw block' -- --config "${CBT_TMP}/rawsym.shcl" 255 16
printf 'base: rb\n\tsymbols: 01\n\taliases:\n\t\t~~~\n\t\trbx\n\t\t~~~\n##    Format   3\n' >"${CBT_TMP}/rawalias.shcl"
check ddf5g errmsg "config raw block alias rejected" 'line 3: base "rb": aliases takes a one-line value, not a raw block' -- --config "${CBT_TMP}/rawalias.shcl" 255 16
## First run writes the default config, and 10emoji comes from it rather than
## from the built-in set. XDG_CONFIG_HOME was sandboxed at the top of the run.
usercfg="${XDG_CONFIG_HOME}/convert-base-v2/convert-base-v2.shcl"
[[ -s "$usercfg" ]] && _pass dafvz "first run creates the user config" || _fail dafvz "first run creates the user config" "missing $usercfg"
## It names its SHCL format, so a later version can tell it from an older file.
grep -Eq '^##    Format   [0-9]+$' "$usercfg" && _pass ddf4v "user config names its format" || _fail ddf4v "user config names its format" "no Format line in $usercfg"
check damym eq  "10emoji comes from config"  '😑😔😘😜' -- --from 10 --to 10emoji 1234
check damyn eq  "10emoji keeps its old name" '😑😔😘😜' -- --from 10 --to emoji10 1234


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Config files written for an older SHCL format
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
section "Config migration"
## An old file as the SHCL 1.x releases wrote one, with no Format line. Under
## the current rules the bare \t is two characters, so oldtab would be one
## digit, and the \# marker would be a backslash.
oldcfg="${CBT_TMP}/oldcfg.shcl"
{
	printf '# my bases\n'
	printf 'base: oldtab\n\tsymbols: 0\\t1\\t2\\t3\n\n'
	printf 'base: oldq\n\taliases: oq\n\tsymbols: "a\\ b"\n\tnegative: \\#\n'
} >"$oldcfg"
## A fresh config dir holding FILE as its user config. Prints the dir.
fMigDir(){ local d="${CBT_TMP}/$1"; mkdir -p "${d}/convert-base-v2"; cp "$2" "${d}/convert-base-v2/convert-base-v2.shcl"; printf '%s' "$d"; }
## How many backups sit beside a user config.
fBackups(){ local -a found=("$1"/convert-base-v2/convert-base-v2_backup_[0-9]*-[0-9]*_format-v1.shcl); [[ -e "${found[0]}" ]] && printf '%s' "${#found[@]}" || printf '0'; }

migdir="$(fMigDir mig1 "$oldcfg")"; migcfg="${migdir}/convert-base-v2/convert-base-v2.shcl"
XDG_CONFIG_HOME="$migdir" _run --from 10 --to oldtab 6
_assert ddf6d eq "old config converts and reads the old way" '12'
[[ "$_err" == *"note: converted ${migcfg}"*"_format-v1.shcl"* ]] && _pass ddf6e "conversion note names the backup" || _fail ddf6e "conversion note names the backup" "err=[$_err]"
nbak="$(fBackups "$migdir")"
if [[ "$nbak" == "1" ]]; then
	bak=("${migdir}"/convert-base-v2/convert-base-v2_backup_*_format-v1.shcl)
	cmp -s "${bak[0]}" "$oldcfg" && _pass ddf6f "backup holds the original bytes" || _fail ddf6f "backup holds the original bytes" "${bak[0]} differs"
else
	_fail ddf6f "backup holds the original bytes" "found ${nbak} backups"
fi
grep -q '^##    Format   3$' "$migcfg" && _pass ddf6g "converted config names format 3" || _fail ddf6g "converted config names format 3" "no Format line in $migcfg"
grep -q '^# my bases$' "$migcfg" && _pass ddf6h "converted config keeps its comments" || _fail ddf6h "converted config keeps its comments" "comment gone from $migcfg"
migsym=$(XDG_CONFIG_HOME="$migdir" "${EXE}" --show-symbols-0 oldtab 2>/dev/null | tr '\0' '|' || true)
[[ "$migsym" == '0|1|2|3' ]] && _pass ddf6j "converted config resolves the same alphabet" || _fail ddf6j "converted config resolves the same alphabet" "got='$migsym'"
XDG_CONFIG_HOME="$migdir" check ddf6k eq "converted config keeps the old marker" '\#ba' -- --from 10 --to oq -- -6
cp "$migcfg" "${CBT_TMP}/mig1-after.shcl"
XDG_CONFIG_HOME="$migdir" _run --from 10 --to oldtab 6
{ ((_rc == 0)) && [[ -z "$_err" ]] && [[ "$(fBackups "$migdir")" == "1" ]] && cmp -s "$migcfg" "${CBT_TMP}/mig1-after.shcl"; } \
	&& _pass ddf6m "second run changes nothing" || _fail ddf6m "second run changes nothing" "rc=$_rc err=[$_err] backups=$(fBackups "$migdir")"

## The same file under the old rules, from v3.0.0, the last release on SHCL 1.x.
## It is built from the tag, so it needs the git history.
repoTop="$(git -C "${meDir}" rev-parse --show-toplevel 2>/dev/null || true)"
oldExe="${CBT_TMP}/convert-base-v2-v3.0.0"
if [[ -z "$repoTop" ]] || ! command -v go >/dev/null 2>&1 || ! git -C "$repoTop" rev-parse -q --verify 'v3.0.0^{commit}' >/dev/null 2>&1; then
	_warn "ddf6n ddf6p" "config migration vs v3.0.0 (needs go and the v3.0.0 tag)"
elif ! { mkdir -p "${CBT_TMP}/v3src" && git -C "$repoTop" archive v3.0.0 lib | tar -x -C "${CBT_TMP}/v3src" \
	&& (cd "${CBT_TMP}/v3src/lib" && go build -o "$oldExe" ./cmd/convert-base-v2); } >"${CBT_ERR}" 2>&1; then
	_fail ddf6n "build v3.0.0 for the migration check" "$(head -c 400 "${CBT_ERR}")"
else
	for mb in oldtab oldq; do
		want=$(XDG_CONFIG_HOME="${CBT_TMP}/xdg" "$oldExe" --config "$oldcfg" --show-symbols-0 "$mb" 2>&1 | tr '\0' '|' || true)
		got=$("${EXE}" --config "${CBT_TMP}/mig1-after.shcl" --show-symbols-0 "$mb" 2>&1 | tr '\0' '|' || true)
		[[ -n "$want" && "$got" == "$want" ]] && _pass ddf6n "converted $mb matches v3.0.0 on the original" || _fail ddf6n "converted $mb matches v3.0.0 on the original" "v3.0.0='$want' now='$got'"
	done
	want=$(XDG_CONFIG_HOME="${CBT_TMP}/xdg" "$oldExe" --config "$oldcfg" --from 10 --to oq -- -6 2>&1 || true)
	got=$("${EXE}" --config "${CBT_TMP}/mig1-after.shcl" --from 10 --to oq -- -6 2>&1 || true)
	[[ "$got" == "$want" ]] && _pass ddf6p "converted marker matches v3.0.0" || _fail ddf6p "converted marker matches v3.0.0" "v3.0.0='$want' now='$got'"
fi

## The old rules read [ab] with an error, and the conversion would turn it into
## a value that loads. It has to stay refused, and stay untouched.
printf 'base: x\n\tsymbols: [ab]\n' >"${CBT_TMP}/oldbad.shcl"
migdir="$(fMigDir mig2 "${CBT_TMP}/oldbad.shcl")"
XDG_CONFIG_HOME="$migdir" _run 255 16
_assert ddf6q errmsg "unconvertible old config refused" "can't be converted"
{ cmp -s "${migdir}/convert-base-v2/convert-base-v2.shcl" "${CBT_TMP}/oldbad.shcl" && [[ "$(fBackups "$migdir")" == "0" ]]; } \
	&& _pass ddf6r "unconvertible old config left alone" || _fail ddf6r "unconvertible old config left alone" "changed, or backups=$(fBackups "$migdir")"

## A directory that cannot be written loses nothing, and the run goes on.
if [[ "$(id -u)" == "0" ]]; then
	_warn "ddf6s ddf6t ddf6v" "config migration in a read-only dir (root writes through it)"
else
	migdir="$(fMigDir mig3 "$oldcfg")"
	chmod 555 "${migdir}/convert-base-v2"
	XDG_CONFIG_HOME="$migdir" _run --from 10 --to oldtab 6
	_assert ddf6s eq "read-only config dir still reads the old way" '12'
	[[ "$_err" == *"couldn't be converted"* ]] && _pass ddf6t "read-only config dir says so" || _fail ddf6t "read-only config dir says so" "err=[$_err]"
	{ cmp -s "${migdir}/convert-base-v2/convert-base-v2.shcl" "$oldcfg" && [[ "$(fBackups "$migdir")" == "0" ]]; } \
		&& _pass ddf6v "read-only config dir loses nothing" || _fail ddf6v "read-only config dir loses nothing" "changed, or backups=$(fBackups "$migdir")"
	chmod 755 "${migdir}/convert-base-v2"
fi

## A file named with --config is never rewritten. It is read the old way.
migdir="$(fMigDir mig4 "$oldcfg")"
_run --config "${migdir}/convert-base-v2/convert-base-v2.shcl" --from 10 --to oldtab 6
_assert ddf6w eq "explicit old config reads the old way" '12'
[[ "$_err" == *"shcl migrate --write"* ]] && _pass ddf6x "explicit old config says how to convert it" || _fail ddf6x "explicit old config says how to convert it" "err=[$_err]"
{ cmp -s "${migdir}/convert-base-v2/convert-base-v2.shcl" "$oldcfg" && [[ "$(fBackups "$migdir")" == "0" ]]; } \
	&& _pass ddf6y "explicit old config left alone" || _fail ddf6y "explicit old config left alone" "changed, or backups=$(fBackups "$migdir")"
fi  ## area config


if fArea cli; then
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Errors and robustness (security by construction: input is argv, never eval'd)
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
section "Errors and robustness"
check d9dn1 errmsg "unknown base"         'unknown base'                       -- 10 nope
## Friendlier stumble messages (BxZNl-16).
check d9qd1 errmsg "unknown base near-match" 'did you mean "hex"'              -- 255 hexx
check d9qd2 errmsg "unknown base to --list"  'see --list'                      -- 255 nope
check d9qd3 errmsg "flags after number"      'flags must come before'          -- 255 16 --lower
check d9qd4 errmsg "neg number without --"   'a "--" separator'                -- -123 16
check d9qd5 errmsg "unknown flag hint"       'unknown flag'                    -- --lowr 255 16
check d9dn2 errmsg "bad digit for base"   'not in base'                        -- --from 2 9
check d9dn3 errmsg "extra positional"     'unexpected extra positional'        -- 1 2 3
check d9dn4 errmsg "precision < 0"        'non-negative integer or'            -- --precision -1 1
check d9s97 errmsg "precision bad word"   'non-negative integer or'            -- --precision foo 1 16
check d9dn5 errmsg "empty input"          'empty input'                        -- "" 16
check d9dn6 err   "multiple decimals"     -                                     -- --from 10 1.2.3 16
check d9dn7 err   "double negative"       -                                     -- -- --5 16
## A decimal marker with no digits on either side is not zero.
for nd in . -.; do check ddgjs errmsg "no digits: '${nd}'" 'no digits in input' -- --from 10 --to 16 -- "$nd"; done
## A flag typed after the NUMBER is named as one, not read as OUTBASE or as an
## extra argument. "-" and a digit is a negative number, so it gets no flag hint,
## and a config base whose name starts with "-" still works as OUTBASE.
for fa in "255 --lower" "255 --about" "ff --from hex" "255 16 --lower"; do
	read -ra faArgs <<<"$fa"
	check ddj7t errmsg "flag after number: ${fa}" 'flags must come before' -- "${faArgs[@]}"
done
check ddj7v errmsg "negative-looking OUTBASE is a base" 'unknown base' -- 255 -5
printf 'base: dashy\n\taliases: -x\n\tsymbols: A B C D\n##    Format   3\n' >"${CBT_TMP}/dashy.shcl"
check ddj80 eq "config base named -x is no flag" CB -- --config "${CBT_TMP}/dashy.shcl" 9 -x

## A command line that can't be parsed exits 2. Input that won't convert exits 1.
for ua in "--lowr 255 16" "255 --lower" "ff --from hex" "1 2 3" "-123 16" "--by-index x --show-symbols" "--show-symbols"; do
	read -ra uaArgs <<<"$ua"; _run "${uaArgs[@]}"
	{ ((_rc == 2)) && [[ "$_err" == error:* ]]; } && _pass ddj7w "usage error exits 2: ${ua}" || _fail ddj7w "usage error exits 2: ${ua}" "rc=$_rc err=[$_err]"
done
for ca in "255 nope" "255 -5" "--from 2 9" "--from 16 --to 64 --binary FFF"; do
	read -ra caArgs <<<"$ca"; _run "${caArgs[@]}"
	((_rc == 1)) && _pass ddj7x "failed conversion exits 1: ${ca}" || _fail ddj7x "failed conversion exits 1: ${ca}" "rc=$_rc err=[$_err]"
done

## Flags that can't go together, or that the mode refuses, are usage errors too.
## So is an argument a query has no use for, which used to be dropped.
for ua in "--precision foo 255" "--binary --number --from 16 --to 64 dead" "--lower --upper 255" "--escape-controls --binary --from 16 --to 64 dead" \
	"--show-symbols hex --lower" "--list foo" "--get-index-count 3" "--by-index 3 --show-symbols hex"; do
	read -ra uaArgs <<<"$ua"; _run "${uaArgs[@]}"
	{ ((_rc == 2)) && [[ "$_err" == error:* ]]; } && _pass ddj88 "refused flags exit 2: ${ua}" || _fail ddj88 "refused flags exit 2: ${ua}" "rc=$_rc out=[$_out] err=[$_err]"
done
## A value the chosen base can't take stays exit 1, as an unknown base does.
printf 'hi' >"${CBT_TMP}/idle_in"
for ca in "--lower --to 62 255" "--to-pad = --to 10 255" "--from bytes --from-neg x --to 64 -"; do
	read -ra caArgs <<<"$ca"; _run_in "${CBT_TMP}/idle_in" "${caArgs[@]}"
	((_rc == 1)) && _pass ddj89 "base refuses the flag, exit 1: ${ca}" || _fail ddj89 "base refuses the flag, exit 1: ${ca}" "rc=$_rc err=[$_err]"
done

## A flag that does nothing in the run gets one note on stderr, and the output
## is what it is without the flag (design.md, "Flags by mode").
for ic in "--precision 5|--binary --from 16 --to 64 dead" "--to-neg ~|--binary --from 16 --to 64 dead" "--from-dec ,|--binary --from 16 --to 64 dead" \
	"--to-pad =|--to 64 255" "--to-tail=|--to 2048tz 255" "--number|--from bytes --to 64 -" "--no-newline|--binary --from 16 dead" \
	"--by-index 3|255 16" "--lower|--show-symbols hex" "--escape-controls|--get-base-name keyboard" "--from 16|--get-index-count" "--get-base-name|--list"; do
	read -ra icFlag <<<"${ic%%|*}"; read -ra icArgs <<<"${ic#*|}"
	_run_in "${CBT_TMP}/idle_in" "${icArgs[@]}"; icWant="$_out"; icErr="$_err"
	_run_in "${CBT_TMP}/idle_in" "${icFlag[@]}" "${icArgs[@]}"
	{ ((_rc == 0)) && [[ -z "$icErr" ]] && [[ "$_out" == "$icWant" ]] && [[ "$_err" == "note: ${icFlag[0]%%=*} does nothing "* ]] && [[ "$_err" != *$'\n'* ]]; } \
		&& _pass ddj8a "unused flag gets one note: ${ic%%|*} with ${ic#*|}" \
		|| _fail ddj8a "unused flag gets one note: ${ic%%|*} with ${ic#*|}" "rc=$_rc out=[$_out] want=[$icWant] err=[$_err] err-without=[$icErr]"
done
## The notes print before the stream starts, once each, and leave it alone.
head -c 3000000 /dev/urandom >"${CBT_TMP}/idle_big"
"${TIMEOUT[@]}" "${EXE}" --from bytes --to 64 <"${CBT_TMP}/idle_big" >"${CBT_TMP}/idle_plain" 2>/dev/null || true
_rc=0; "${TIMEOUT[@]}" "${EXE}" --precision 3 --to-neg '~' --to-neg '~' --from bytes --to 64 <"${CBT_TMP}/idle_big" >"${CBT_TMP}/idle_noted" 2>"${CBT_ERR}" || _rc=$?
{ ((_rc == 0)) && cmp -s "${CBT_TMP}/idle_plain" "${CBT_TMP}/idle_noted" && [[ "$(<"${CBT_ERR}")" == $'note: --to-neg does nothing in byte mode\nnote: --precision does nothing in byte mode' ]]; } \
	&& _pass ddj8b "unused flags vs stream output" \
	|| _fail ddj8b "unused flags vs stream output" "rc=$_rc err=[$(<"${CBT_ERR}")]"
## Every stderr note starts with "note:", the number-or-bytes one included.
_run --from 16 --to 64 deadbeef
[[ "$_err" == "note: "* ]] && _pass ddj8c "number-or-bytes note starts with note:" || _fail ddj8c "number-or-bytes note starts with note:" "err=[$_err]"

## Conflicting base selectors: still convert, but emit a stderr note (BxZNl-17).
_run --to 16 255 8
{ ((_rc == 0)) && [[ "$_out" == FF ]] && [[ "$_err" == *"overrides positional output base"* ]]; } && _pass d9qd6 "conflict note: --to over positional" || _fail d9qd6 "conflict note: --to over positional" "rc=$_rc out=[$_out] err=[$_err]"
_run --from 16 --from-symbols 01 10 10
{ ((_rc == 0)) && [[ "$_out" == 2 ]] && [[ "$_err" == *"--from-symbols overrides --from"* ]]; } && _pass d9qd7 "conflict note: --from-symbols over --from" || _fail d9qd7 "conflict note: --from-symbols over --from" "rc=$_rc out=[$_out] err=[$_err]"
_run --to 16 255 hex
{ ((_rc == 0)) && [[ "$_out" == FF ]] && [[ -z "$_err" ]]; } && _pass d9qd8 "no conflict note when --to and positional agree" || _fail d9qd8 "no conflict note when --to and positional agree" "rc=$_rc out=[$_out] err=[$_err]"
## `echo 255 | prog 16` reads 16 as the NUMBER and leaves the pipe alone. With
## a base name as the only argument and a pipe on stdin, a note says to use -.
pnout="$(printf '255' | "${TIMEOUT[@]}" "${EXE}" 16 2>"${CBT_ERR}")" || true
{ [[ "$pnout" == 16 ]] && grep -qF 'stdin (piped) was ignored' "${CBT_ERR}"; } && _pass ddg7g "pipe + base-name NUMBER note" || _fail ddg7g "pipe + base-name NUMBER note" "out=[$pnout] err=[$(<"${CBT_ERR}")]"
pnout="$(printf '255' | "${TIMEOUT[@]}" "${EXE}" 255 16 2>"${CBT_ERR}")" || true
{ [[ "$pnout" == FF ]] && [[ ! -s "${CBT_ERR}" ]]; } && _pass ddg7r "no pipe note, NUMBER and base given" || _fail ddg7r "no pipe note, NUMBER and base given" "out=[$pnout] err=[$(<"${CBT_ERR}")]"

## Shell-metachar / injection strings are just invalid digits: must error, never execute.
sentinel="${CBT_TMP}/PWNED"
check d9dn8 err "injection: command sub"  -   -- '$(touch '"${sentinel}"')' 16
check d9dn9 err "injection: backticks"    -   -- '`touch '"${sentinel}"'`' 16
check d9dna err "injection: semicolon"    -   -- 'touch '"${sentinel}"'; echo' 16
[[ ! -e "$sentinel" ]] && _pass d9dnb "injection created no file" || _fail d9dnb "injection created no file" "sentinel exists: $sentinel"

## Oversized input stays bounded and correct (round-trips, does not hang or crash).
biglen=2000; ((doLong)) && biglen=8000
big="$(_rand_int "$biglen")"
_run --from 10 --to 62 -- "$big"; enc="$_out"
if ((_rc == 0)); then
	_run --from 62 --to 10 -- "$enc"
	{ ((_rc == 0)) && [[ "$_out" == "$big" ]]; } && _pass d9dnc "oversized input round-trips (${#big} digits)" || _fail d9dnc "oversized input round-trips" "mismatch or rc=$_rc"
else
	_fail d9dnc "oversized input round-trips" "encode rc=$_rc err=[$_err]"
fi

## Invalid UTF-8 on stdin must fail gracefully (no hang, no crash).
printf '\xff\xfe\x00\x9c' >"${CBT_TMP}/badutf8"
_run_in "${CBT_TMP}/badutf8" --from 2048qntm -
((_rc != 0 && _rc != 124)) && _pass d9dnd "invalid UTF-8 stdin errors gracefully" || _fail d9dnd "invalid UTF-8 stdin errors gracefully" "rc=$_rc"

## Every way of printing a result fails the run when stdout can't take it.
## Each case is INPUT:ARGS, where INPUT is null, a number, or raw bytes.
if [[ -w /dev/full ]]; then
	printf '255' >"${CBT_TMP}/full_num"; printf 'ab' >"${CBT_TMP}/full_raw"; : >"${CBT_TMP}/full_null"
	for fcase in "null:255 16" "null:-n 255 16" "null:--version" "null:--help" "null:--list" "null:--list --list-compat" \
		"null:--get-index-count" "null:--get-base-name hex" "null:--show-symbols hex" "null:--show-symbols-0 hex" \
		"num:- 16" "raw:--from bytes --to hex -" "raw:-n --from bytes --to hex -"; do
		read -ra fargs <<<"${fcase#*:}"; frc=0
		"${TIMEOUT[@]}" "${EXE}" "${fargs[@]}" <"${CBT_TMP}/full_${fcase%%:*}" >/dev/full 2>"${CBT_ERR}" || frc=$?
		{ ((frc != 0 && frc != 124)) && grep -qF 'no space left' "${CBT_ERR}"; } && _pass ddgjw "full stdout fails: ${fargs[*]}" || _fail ddgjw "full stdout fails: ${fargs[*]}" "rc=$frc err=[$(<"${CBT_ERR}")]"
	done
else
	_warn ddgjw "write-failure checks skipped: no /dev/full"
fi
fi  ## area cli


if fArea stream; then
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Binary / streaming: bit-perfect round-trips + the byte-alignment guard
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
section "Binary / streaming"
## RAW_BASES and POW2_BASES are scraped at the top.
## Guard the scrapes themselves: if the --list format ever shifts and these parse
## nothing, every loop below passes vacuously. Assert a floor on each.
(( ${#RAW_BASES[@]} >= 8 ))   && _pass d9qem "raw-base scrape found bases (${#RAW_BASES[@]})"          || _fail d9qem "raw-base scrape found bases" "only ${#RAW_BASES[@]} scraped (--list format changed?)"
(( ${#POW2_BASES[@]} >= 20 )) && _pass dakbm "power-of-2 scrape found bases (${#POW2_BASES[@]})" || _fail dakbm "power-of-2 scrape found bases" "only ${#POW2_BASES[@]} scraped (--list format changed?)"

## Every power-of-2 base round-trips raw bytes at every input length: the small
## ones through the bit-packed path, the ones above 8 bits per digit through
## native chunking and a tail. Odd lengths are the ones a zero-padded tail used
## to corrupt, and the last blob is big enough to cross the streaming buffer.
for base in "${POW2_BASES[@]}"; do
	p2fail=0; p2detail=""
	for n in 0 1 2 3 4 5 7 8 15 16 17 31 32 33 64 333 777; do
		src="${CBT_TMP}/bp_src"; mid="${CBT_TMP}/bp_mid"; out="${CBT_TMP}/bp_out"
		head -c "$n" /dev/urandom >"$src"
		rc1=0; rc2=0
		"${TIMEOUT[@]}" "${EXE}" --from bytes --to "$base" <"$src" >"$mid" 2>"${CBT_ERR}" || rc1=$?
		"${TIMEOUT[@]}" "${EXE}" --from "$base" --to bytes <"$mid" >"$out" 2>"${CBT_ERR}" || rc2=$?
		{ ((rc1 == 0 && rc2 == 0)) && cmp -s "$src" "$out"; } || { p2fail=$((p2fail+1)); p2detail="n=${n} rc1=${rc1} rc2=${rc2} err=[$(<"${CBT_ERR}")]"; }
	done
	((p2fail == 0)) && _pass dakbn "binary round-trip via ${base} (all lengths, bit-perfect)" || _fail dakbn "binary round-trip via ${base}" "${p2fail} lengths mismatched, last: ${p2detail}"
done
## Raw binary round-trips through every base the tool advertises as a codec (the
## RAW column of --list): power-of-2 bases via bit-packing, plus base45, ascii85,
## z85, and base91 via their own schemes. Blob lengths force partial final chunks
## so padding/tail handling is exercised; Z85 requires 4-aligned input, so its
## lengths are rounded down. --no-newline both ways stays byte-exact for bases that carry
## newline as a digit.
raw_all_fail=0; raw_all_n=0
for base in "${RAW_BASES[@]}"; do
	for n in 1 2 3 4 5 7 8 11 13 16 17 31 63 100 255 257 $(( 1 + SRANDOM % 512 )); do
		len=$n
		[[ "$base" == "85z" ]] && len=$(( (n / 4) * 4 )) # Z85: multiple of 4 only
		src="${CBT_TMP}/ra_src"; mid="${CBT_TMP}/ra_mid"; out="${CBT_TMP}/ra_out"
		head -c "$len" /dev/urandom >"$src"
		rc1=0; rc2=0
		"${TIMEOUT[@]}" "${EXE}" --from bytes --to "$base" --no-newline <"$src" >"$mid" 2>"${CBT_ERR}" || rc1=$?
		"${TIMEOUT[@]}" "${EXE}" --from "$base" --to bytes --no-newline <"$mid" >"$out" 2>"${CBT_ERR}" || rc2=$?
		raw_all_n=$((raw_all_n + 1))
		{ ((rc1 == 0 && rc2 == 0)) && cmp -s "$src" "$out"; } || { raw_all_fail=$((raw_all_fail+1)); _fail d9jk6 "raw round-trip ${base} n=${len}" "rc1=$rc1 rc2=$rc2 err=[$(<"${CBT_ERR}")]"; }
	done
done
((raw_all_fail == 0)) && _pass d9jk6 "raw round-trip, all codec bases (${#RAW_BASES[@]} bases, ${raw_all_n} blobs)" || printf '  %s%d raw round-trip failures above%s\n' "${red}" "$raw_all_fail" "${rst}"

## Wrapped output must decode back, on both the piped and the argv path, at wrap
## widths that land inside a multi-byte digit. Line breaks have to be dropped
## before the bytes are read as characters, or a split digit looks like bad UTF-8.
## Every raw base is swept, so a codec that quietly stops tolerating wraps shows
## up here. 300 bytes keeps Z85 on its 4-byte boundary. The argv leg needs "--":
## several of these bases carry "-" as a digit, so an encoding can start with one
## and would otherwise be read as a flag.
for base in "${RAW_BASES[@]}"; do
	wrapfail=0
	src="${CBT_TMP}/wr_src"; enc="${CBT_TMP}/wr_enc"; out="${CBT_TMP}/wr_out"
	head -c 300 /dev/urandom >"$src"
	"${TIMEOUT[@]}" "${EXE}" --from bytes --to "$base" --no-newline <"$src" >"$enc" 2>"${CBT_ERR}" || wrapfail=$((wrapfail+1))
	for width in 7 13 40; do
		fold -w "$width" <"$enc" | "${TIMEOUT[@]}" "${EXE}" --from "$base" --to bytes >"$out" 2>"${CBT_ERR}" || wrapfail=$((wrapfail+1))
		cmp -s "$src" "$out" || wrapfail=$((wrapfail+1))
		"${TIMEOUT[@]}" "${EXE}" --from "$base" --to bytes -- "$(fold -w "$width" <"$enc")" >"$out" 2>"${CBT_ERR}" || wrapfail=$((wrapfail+1))
		cmp -s "$src" "$out" || wrapfail=$((wrapfail+1))
	done
	((wrapfail == 0)) && _pass dacw4 "wrapped input decodes via ${base}" || _fail dacw4 "wrapped input decodes via ${base}" "${wrapfail} failures"
done

## A base the tool does NOT advertise as a codec (RAW column "-") must refuse raw
## binary, not silently mis-handle it. Spot-check a spread, including the two
## whole-value base-N encoding (base85-RFC1924) that deliberately doesn't stream.
for base in 10 62 keyboard 60tc 85ipv6 26 36; do
	rc=0; printf 'hi' | "${TIMEOUT[@]}" "${EXE}" --from bytes --to "$base" >/dev/null 2>"${CBT_ERR}" || rc=$?
	((rc != 0)) && _pass d9jk7 "non-codec base ${base} refuses raw binary" || _fail d9jk7 "non-codec base ${base} refuses raw binary" "expected error, got rc=0"
done

## Fixed vectors for the binary-to-text codecs, straight from each official spec
## (RFC 9285, Adobe Ascii85, ZeroMQ RFC 32, basE91). Exact bytes -> exact text,
## so a codec regression is caught precisely, not just as a round-trip drift.
cvec(){ # ID LABEL BASE INPUT_HEX EXPECTED_TEXT
	local id="$1" label="$2" base="$3" hex="$4" want="$5" src got
	src="${CBT_TMP}/cv_src"
	printf '%b' "$(printf '%s' "$hex" | sed 's/../\\x&/g')" >"$src"
	_run_in "$src" --from bytes --to "$base" --no-newline; got="$_out"
	[[ "$got" == "$want" ]] && _pass "$id" "codec vector ${label}" || _fail "$id" "codec vector ${label}" "want=[$want] got=[$got]"
}
cvec d9jk8 "base45 AB"       45   4142             "BB8"
cvec d9jk9 "base45 ietf!"    45   6965746621       "QED8WEX0"
cvec d9jka "ascii85 sure."   85ps 737572652e       "F*2M7/c"
cvec d9jkb "ascii85 zeros"   85ps 00000000         "z"
cvec d9jkc "z85 helloworld"  85z  864fd26fb559f75b "HelloWorld"
cvec d9jkd "base91 test"     91hk 74657374         "fPNKd"
## basE91's reference decoder skips junk. Here it is refused, the same way from
## a pipe as from an argument.
b91pipe="$(printf 'fPN-Kd' | "${TIMEOUT[@]}" "${EXE}" --from 91hk --to bytes 2>&1)" && b91pipe="rc=0 [$b91pipe]"
_run --from 91hk --to bytes -- 'fPN-Kd'
{ ((_rc != 0)) && [[ "$_err" == *"isn't a base-91 symbol"* ]] && [[ "$b91pipe" == *"isn't a base-91 symbol"* ]]; } && _pass ddg79 "base91 refuses junk, argv and pipe" || _fail ddg79 "base91 refuses junk, argv and pipe" "argv rc=$_rc err=[$_err] pipe=[$b91pipe]"
## The four big bases match the published third-party layouts byte-for-byte.
## These fixed vectors (input bytes -> exact output code points) guard that
## interop; they come straight from the reference implementations. Each pins the
## tail/secondary-block handling, and for 65536 the little-endian byte order.
nvec(){ # ID LABEL BASE INPUT_HEX EXPECTED_CODEPOINTS(space-separated hex)
	local id="$1" label="$2" base="$3" hex="$4" cps="$5" src exp="" got cp ch
	src="${CBT_TMP}/nv_src"
	printf '%b' "$(printf '%s' "$hex" | sed 's/../\\x&/g')" >"$src"
	for cp in $cps; do printf -v ch '\\U%08x' "0x${cp}"; printf -v ch "$ch"; exp+="$ch"; done
	_run_in "$src" --from bytes --to "$base"; got="$_out"
	[[ "$got" == "$exp" ]] && _pass "$id" "native vector ${label}" \
		|| _fail "$id" "native vector ${label}" "want=[$cps] got=[$(printf '%s' "$got" | od -An -tx1 | tr -d '\n')]"
}
nvec d9hq1 "65536 lone byte"   65536qntm   00         1500
nvec d9hq2 "65536 byte order"  65536qntm   0102       3601
nvec d9hq3 "65536 pair+tail"   65536qntm   010203     "3601 1503"
nvec d9hq4 "65536 high block"  65536qntm   ffff       285FF
nvec d9hq5 "65536 Hello"       65536qntm   48656c6c6f "9A48 A36C 156F"
nvec d9hq6 "32768 one byte"    32768qntm   00         06BF
nvec d9hq7 "32768 two bytes"   32768qntm   0000       "04A0 025F"
nvec d9hq8 "32768 short tail"  32768qntm   000000000000 "04A0 04A0 04A0 018F"
nvec d9hq9 "2048 one byte"     2048qntm 00         0046
nvec d9hqa "2048 two bytes"    2048qntm 0000       "0038 0110"
nvec d9hqb "2048 three-bit tail" 2048qntm 010203   "0047 01B7 0037"
nvec d9hqc "rust one byte"     2048llfourn    00         00D8
nvec d9hqd "rust tail zero"    2048llfourn    000000     "00D8 00D8 0F0D"
nvec d9hqe "rust tail three"   2048llfourn    010203     "00C5 0140 0F10"

## RFC 4648 padding: every RFC variant (base64 s4, base32 s6, and the URL/hex
## variants 64u/64h/32h) emits '=' padding to the group boundary in codec mode
## (vectors from RFC 4648 s10). Number-mode output is never padded. Decode is
## lenient: padded or unpadded input both accepted.
pipecheck(){ # ID LABEL FROM TO INPUT EXPECTED
	local id="$1" label="$2" f="$3" t="$4" in="$5" want="$6" got
	_run_in <(printf '%s' "$in") --from "$f" --to "$t"; got="$_out"
	[[ "$got" == "$want" ]] && _pass "$id" "$label" || _fail "$id" "$label" "in='$in' want='$want' got='$got'"
}
pipecheck d9hqj "rfc64 pad f"        bytes 64  "f"        "Zg=="
pipecheck d9hqk "rfc64 pad fo"       bytes 64  "fo"       "Zm8="
pipecheck d9hqm "rfc64 pad foobar"   bytes 64  "foobar"   "Zm9vYmFy"
pipecheck d9hqn "rfc32 pad f"        bytes 32  "f"        "MY======"
pipecheck d9hqp "rfc32 pad foob"     bytes 32  "foob"     "MZXW6YQ="
pipecheck d9hqq "rfc32 pad foobar"   bytes 32  "foobar"   "MZXW6YTBOI======"
pipecheck d9qdn "base64url pad foob" bytes 64u "foob"     "Zm9vYg=="
pipecheck d9qdp "base64hex pad foob" bytes 64h "foob"     "PczlOW=="
pipecheck d9qdq "base32hex pad f"    bytes 32h "f"        "CO======"
pipecheck d9hqr "base64 strips pad"  64  bytes "Zm9vYmFy" "foobar"
pipecheck d9hqs "base64url takes pad" 64u bytes "Zm9vYg==" "foob"
## Decode still accepts UNPADDED input on the now-padded variants.
pipecheck d9qdr "base64url takes unpadded" 64u bytes "Zm9vYg" "foob"
## Number-mode output is never padded, even for the RFC variants.
pipecheck d9qds "base64url number unpadded" 10 64u "255" "D_"

## Custom (user-defined) bases can opt into the same padding with --to-pad.
## This custom alphabet mirrors RFC 4648 base32, so its padded output must match.
B32C="ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
_run_in <(printf 'A') --from bytes --to-symbols "$B32C" --to-pad "="; padgot="$_out"
[[ "$padgot" == "IE======" ]] && _pass d9hs5 "custom base32 emits pad" || _fail d9hs5 "custom base32 emits pad" "got='$padgot'"
padrt=$(printf 'A' | "${TIMEOUT[@]}" "${EXE}" --from bytes --to-symbols "$B32C" --to-pad "=" 2>/dev/null | "${TIMEOUT[@]}" "${EXE}" --from-symbols "$B32C" --from-pad "=" --to bytes 2>"${CBT_ERR}" || true)
[[ "$padrt" == "A" ]] && _pass d9hs6 "custom pad round-trips" || _fail d9hs6 "custom pad round-trips" "got='$padrt'"
_run_in <(printf 'IE') --from-symbols "$B32C" --from-pad "=" --to bytes; padun="$_out"
[[ "$padun" == "A" ]] && _pass d9hs7 "custom pad decode takes unpadded" || _fail d9hs7 "custom pad decode takes unpadded" "got='$padun'"
check d9hs8 errmsg "pad collides with digit" 'is also a digit' -- --from-symbols "0123456789ABCDEF" --from-pad "A" --to 10 5
## Padding is a trailing run and nothing else. Both routes must say so the same
## way: the argv one used to name the character instead of the mistake.
check dats7 errmsg "interior pad, argv" 'data after padding' -- --binary --from 64rfc --to bytes "A=BC"
printf 'A=BC' >"${CBT_TMP}/interior-pad"
_run_in "${CBT_TMP}/interior-pad" --binary --from 64rfc --to bytes
_assert dats8 errmsg "interior pad, pipe" 'data after padding'
## A pad is only ever applied on the bit-packed path, one character at a time.
## Definitions that could never take effect are rejected where they are written.
check dacs8 errmsg "multi-char pad rejected" 'must be a single character' -- --from bytes --to 64 --to-pad "==" 5
check dacs9 errmsg "pad above 8 bits rejected" 'at most 256 symbols' -- --from bytes --to 512tt --to-pad "=" 5
check dacsa errmsg "pad on non-2^N rejected" 'at most 256 symbols' -- --from bytes --to 45 --to-pad "=" 5

## A user-defined base above 8 bits streams only once it declares a tail. Without
## one the packing writes a leading length, which can't be known while streaming.
SYM512=""; for ((cp=0x4E00; cp<0x5000; cp++)); do printf -v ch '\\U%08x' "$cp"; printf -v ch "$ch"; SYM512+="${ch} "; done
tailrt=$(head -c 37 /bin/cat | "${TIMEOUT[@]}" "${EXE}" --from bytes --to-symbols "$SYM512" --to-tail "⸐ ⸑" -n 2>/dev/null \
	| "${TIMEOUT[@]}" "${EXE}" --from-symbols "$SYM512" --from-tail "⸐ ⸑" --to bytes -n 2>"${CBT_ERR}" | md5sum | cut -d' ' -f1 || true)
tailwant=$(head -c 37 /bin/cat | md5sum | cut -d' ' -f1)
[[ "$tailrt" == "$tailwant" ]] && _pass dacz2 "custom tail round-trips" || _fail dacz2 "custom tail round-trips" "got='$tailrt'"
## The same base with no tail still round-trips, on the length-prefixed layout.
ntrt=$(head -c 37 /bin/cat | "${TIMEOUT[@]}" "${EXE}" --from bytes --to-symbols "$SYM512" -n 2>/dev/null \
	| "${TIMEOUT[@]}" "${EXE}" --from-symbols "$SYM512" --to bytes -n 2>"${CBT_ERR}" | md5sum | cut -d' ' -f1 || true)
[[ "$ntrt" == "$tailwant" ]] && _pass dacz3 "custom no-tail round-trips" || _fail dacz3 "custom no-tail round-trips" "got='$ntrt'"
## A tail that could never be used is rejected where it is declared.
check dacz4 errmsg "tail below 8 bits rejected" 'above 256 symbols' -- --from bytes --to 64 --to-tail "⸐ ⸑" 5
check dacz5 errmsg "tail not power of 2 rejected" 'power of 2' -- --from bytes --to-symbols "$SYM512" --to-tail "⸐ ⸑ ⸒" 5
check dacz6 errmsg "tail too narrow rejected" 'must be between' -- --from bytes --to 1024tz --to-tail "⸐ ⸑" 5
check dacz7 errmsg "tail on bytes rejected" "don't apply" -- --from bytes --to 16 --from-tail "⸐ ⸑" 5
## Binary decode of a tail base reads one character per digit, so a tail on a
## base of longer digits used to encode bytes it could not decode.
SYM2048W=""; for ((cp=0; cp<2048; cp++)); do printf -v ch '\\U%08x\\U%08x' $((0x4E00 + cp / 64)) $((0x5000 + cp % 64)); printf -v ch "$ch"; SYM2048W+="${ch} "; done
check ddgkm errmsg "tail on two-character digits rejected" 'single character' -- --from bytes --to-symbols "$SYM2048W" --to-tail "⸐ ⸑ ⸒ ⸓ ⸔ ⸕ ⸖ ⸗" 5
printf -- 'base: wide2048\n\tsymbols: "%s"\n\ttail: "⸐ ⸑ ⸒ ⸓ ⸔ ⸕ ⸖ ⸗"\n' "$SYM2048W" >"${CBT_TMP}/tail-wide.shcl"
check ddgkn errmsg "config tail on two-character digits rejected" '"wide2048": a tail needs every digit to be a single character' -- --config "${CBT_TMP}/tail-wide.shcl" --from bytes --to 16 5
## A tail of only commas parses to no symbols, and the tail layout without a
## tail decoded some lengths to the wrong bytes.
## Off since 2026100417280514: the spec parser now refuses a comma-only tail
## first, naming the flag rather than the base and layout. ddgt0 pins it.
## check ddgpp errmsg "comma-only tail rejected" '"2048qntm": binary scheme "qntm" needs tail symbols' -- --from bytes --to 2048qntm --to-tail ',' 5
check ddgt0 errmsg "comma-only tail names the flag" '--to-tail: symbol spec has only commas' -- --from bytes --to 2048qntm --to-tail ',' 5
check ddgt1 errmsg "comma-only symbols names the flag" '--to-symbols: symbol spec has only commas' -- --to-symbols ',' 5
printf -- 'base: cfgcomma\n\tsymbols: 0123456789abcdef\n\ttail: ","\n##    Format   3\n' >"${CBT_TMP}/tail-comma.shcl"
check ddgt2 errmsg "config comma-only tail names the field" 'line 3: base "cfgcomma": tail: symbol spec has only commas' -- --config "${CBT_TMP}/tail-comma.shcl" 5 16
## A digit that isn't valid UTF-8 used to stream out text the same base's
## streaming decode refused.
printf 'hi' >"${CBT_TMP}/hi.bin"
_run_in "${CBT_TMP}/hi.bin" --from bytes --to-symbols $'\x80 \x81 \xc3\xa9 \xc3\xa8'
_assert ddhj5 errmsg "invalid UTF-8 digit refused" 'base "custom(4)": digit "\x80" at index 0 '"isn't valid UTF-8"
printf -- 'base: cfgbadutf\n\tsymbols: "\xff a b c"\n##    Format   3\n' >"${CBT_TMP}/bad-utf8.shcl"
check ddhj6 errmsg "config invalid UTF-8 digit refused" 'base "cfgbadutf": digit "\xff" at index 0 '"isn't valid UTF-8" -- --config "${CBT_TMP}/bad-utf8.shcl" 5 16
## A stray byte later in the quotes made shcl skip the closing quote (E017).
printf -- 'base: cfgbadutf\n\tsymbols: "a b \x80 c"\n##    Format   3\n' >"${CBT_TMP}/bad-utf8-mid.shcl"
check ddj7a errmsg "config invalid UTF-8 digit mid-quote refused" 'base "cfgbadutf": digit "\x80" at index 2 '"isn't valid UTF-8" -- --config "${CBT_TMP}/bad-utf8-mid.shcl" 5 16

## Same tail declared in a config file rather than on the command line.
tailcfg="${CBT_TMP}/tail.shcl"
printf -- 'base: cfgtail\n\tsymbols: "%s"\n\ttail: "⸐ ⸑"\n' "$SYM512" >"$tailcfg"
cfgrt=$(head -c 37 /bin/cat | "${TIMEOUT[@]}" "${EXE}" --config "$tailcfg" --from bytes --to cfgtail -n 2>/dev/null \
	| "${TIMEOUT[@]}" "${EXE}" --config "$tailcfg" --from cfgtail --to bytes -n 2>"${CBT_ERR}" | md5sum | cut -d' ' -f1 || true)
[[ "$cfgrt" == "$tailwant" ]] && _pass dacz8 "config tail round-trips" || _fail dacz8 "config tail round-trips" "got='$cfgrt'"

## Odd-length hex has no whole-byte representation: decoding to binary must error.
check d9dne errmsg "odd hex -> binary guarded" "can't decode to binary" -- --from 16 --to bytes ABC

## --lower/--upper on piped input give the same bytes as recasing the plain
## encode afterward, on the byte path, the --binary route and the wide path.
## The Greek base is one 2-byte rune per digit, so it would take the wide path,
## but it's refused before reading since 2026100519520001.
csrc="${CBT_TMP}/case_src"; c64="${CBT_TMP}/case_64"; cout="${CBT_TMP}/case_out"; cwant="${CBT_TMP}/case_want"
head -c 300001 /dev/urandom >"$csrc"
"${TIMEOUT[@]}" "${EXE}" --from bytes --to 64 -n <"$csrc" >"$c64" 2>/dev/null || true
GREEK_UP="Α Β Γ Δ Ε Ζ Η Θ Ι Κ Λ Μ Ν Ξ Ο Π"
for ccase in hex-lower 32c-upper binary-lower greek-lower; do
	rc1=0; crefuse=0
	case "$ccase" in
		hex-lower)
			"${EXE}" --from bytes --to hex -n <"$csrc" 2>/dev/null | tr 'A-F' 'a-f' >"$cwant" || true
			"${TIMEOUT[@]}" "${EXE}" --from bytes --to hex --lower -n <"$csrc" >"$cout" 2>"${CBT_ERR}" || rc1=$? ;;
		32c-upper)
			"${EXE}" --from bytes --to 32c -n <"$csrc" 2>/dev/null | tr '[:lower:]' '[:upper:]' >"$cwant" || true
			"${TIMEOUT[@]}" "${EXE}" --from bytes --to 32c --upper -n <"$csrc" >"$cout" 2>"${CBT_ERR}" || rc1=$? ;;
		binary-lower)
			"${EXE}" --from bytes --to hex -n <"$csrc" 2>/dev/null | tr 'A-F' 'a-f' >"$cwant" || true
			"${TIMEOUT[@]}" "${EXE}" --binary --from 64 --to hex --lower -n <"$c64" >"$cout" 2>"${CBT_ERR}" || rc1=$? ;;
		greek-lower)
			## Refused now: lower-case Greek doesn't read back as these digits (2026100519520001).
			crefuse=1
			"${TIMEOUT[@]}" "${EXE}" --from bytes --to-symbols "$GREEK_UP" --lower -n <"$csrc" >"$cout" 2>"${CBT_ERR}" || rc1=$? ;;
	esac
	if ((crefuse)); then
		cok=0; { ((rc1 == 1)) && [[ ! -s "$cout" ]] && grep -qF "can't read back" "${CBT_ERR}"; } && cok=1
	else
		cok=0; { ((rc1 == 0)) && [[ -s "$cwant" ]] && cmp -s "$cwant" "$cout"; } && cok=1
	fi
	clabel="case flag on a stream matches recased output (${ccase})"; ((crefuse)) && clabel="case flag on a stream refused (${ccase})"
	((cok)) && _pass ddj73 "$clabel" || _fail ddj73 "$clabel" "rc=${rc1} err=[$(<"${CBT_ERR}")]"
done

## The case flags used to drop to the buffered path, about 5 times the input in
## memory, with the right output, so only a memory ceiling sees it.
if [[ -x /usr/bin/time ]]; then
	cprof="${CBT_TMP}/case_prof"; case_mib=32; case_ceiling=65536 # KiB
	for cflags in "--from bytes --to hex --lower" "--from bytes --to 32c --upper" "--binary --from 64 --to hex --lower"; do
		cpeak=""
		if [[ "$cflags" == --binary* ]]; then
			head -c "$((case_mib * 1024 * 1024))" /dev/zero | "${EXE}" --from bytes --to 64 -n 2>/dev/null \
				| /usr/bin/time -o "$cprof" -f '%M' "${EXE}" $cflags >/dev/null 2>&1 || true
		else
			head -c "$((case_mib * 1024 * 1024))" /dev/zero | /usr/bin/time -o "$cprof" -f '%M' "${EXE}" $cflags >/dev/null 2>&1 || true
		fi
		[[ -s "$cprof" ]] && cpeak=$(tail -1 "$cprof")
		{ [[ "$cpeak" =~ ^[0-9]+$ ]] && ((cpeak < case_ceiling)); } && _pass ddj74 "case flag streams in constant memory (${cflags}, peak ${cpeak} KiB)" || _fail ddj74 "case flag streams in constant memory (${cflags})" "${case_mib} MiB in, peak ${cpeak:-?} KiB, ceiling ${case_ceiling}"
		: >"$cprof"
	done
else
	_warn "ddj74" "case flag memory ceiling: no /usr/bin/time"
fi

## --lower/--upper recase digits only. A pad or tail symbol stays as the base
## spells it, piped or on argv, or the same base can't read the output back.
## The answer is the plain encode through a base whose digits are already
## recased, with the same pad or tail. CJK has no case, so only the tail can
## change there. Greek is refused since 2026100519520001, since upper-case Greek
## doesn't read back as the lower-case digits.
LATIN32="0 1 2 3 4 5 6 7 8 9 A B C D E F G H I J K L M N O Q R S T U V W"
GREEK8_LO="α β γ δ ε ζ η θ"; GREEK8_UP="Α Β Γ Δ Ε Ζ Η Θ"
for kcase in latin-pad latin-pad-dec greek-pad cjk-tail; do
	kin="a"; kread=(); krefuse=0; kback=""; kback2=""
	case "$kcase" in
		latin-pad)     kflags=(--to-symbols "$LATIN32" --to-pad P --lower); kref=(--to-symbols "${LATIN32,,}" --to-pad P)
		               kread=(--from-symbols "$LATIN32" --from-pad P) ;;
		latin-pad-dec) kflags=(--to-symbols "$LATIN32" --to-pad P --to-dec P --lower); kref=(--to-symbols "${LATIN32,,}" --to-pad P --to-dec P)
		               kread=(--from-symbols "$LATIN32" --from-pad P --from-dec P) ;;
		greek-pad)     krefuse=1; kflags=(--to-symbols "$GREEK8_LO" --to-pad ω --upper) ;;
		cjk-tail)      kin="abcdefgh"; kflags=(--to-symbols "$SYM512" --to-tail "x y" --upper); kref=(--to-symbols "$SYM512" --to-tail "x y")
		               kread=(--from-symbols "$SYM512" --from-tail "x y") ;;
	esac
	kpipe=$(printf '%s' "$kin" | "${TIMEOUT[@]}" "${EXE}" --from bytes "${kflags[@]}" 2>"${CBT_ERR}" || true)
	kargv=$("${TIMEOUT[@]}" "${EXE}" --from bytes "${kflags[@]}" "$kin" 2>>"${CBT_ERR}" || true)
	kok=0
	if ((krefuse)); then
		kwant="refused"
		[[ -z "$kpipe" && -z "$kargv" && "$(grep -cF "can't read back" "${CBT_ERR}" || true)" == 2 ]] && kok=1
	else
		kwant=$("${EXE}" --from bytes "${kref[@]}" "$kin" 2>/dev/null || true)
		## Read back through the base itself where its digits take either case, and
		## through the recased base everywhere.
		kback=$(printf '%s' "$kpipe" | "${TIMEOUT[@]}" "${EXE}" "${kref[@]/--to/--from}" --to bytes -n 2>>"${CBT_ERR}" || true)
		if ((${#kread[@]})); then
			kback2=$(printf '%s' "$kargv" | "${TIMEOUT[@]}" "${EXE}" "${kread[@]}" --to bytes -n 2>>"${CBT_ERR}" || true)
		else
			kback2="$kin"
		fi
		[[ -n "$kwant" && "$kpipe" == "$kwant" && "$kargv" == "$kwant" && "$kback" == "$kin" && "$kback2" == "$kin" ]] && kok=1
	fi
	klabel="case flag leaves pad and tail alone (${kcase})"; ((krefuse)) && klabel="case flag refused (${kcase})"
	((kok)) && _pass ddj7g "$klabel" || _fail ddj7g "$klabel" "want='${kwant}' pipe='${kpipe}' argv='${kargv}' back='${kback}' back2='${kback2}' err=[$(<"${CBT_ERR}")]"
done
## A digit that recases into the pad, a tail symbol or a marker would read back
## as that instead, so the flag is refused, the same as for mixed-case digits.
for kcase in pad tail marker; do
	case "$kcase" in
		pad)    kwant='padding symbol';  kflags=(--from bytes --to-symbols "$GREEK8_LO" --to-pad Α --upper a) ;;
		tail)   kwant='tail symbol';     kflags=(--from bytes --to-symbols "${SYM512/一 /ж }" --to-tail "Ж y" --upper abcdefgh) ;;
		marker) kwant='negative marker'; kflags=(--to-symbols "$GREEK8_UP" --to-neg β --lower -- -9) ;;
	esac
	check ddj7h errmsg "case flag refused when a digit recases into the ${kcase}" "$kwant" -- "${kflags[@]}"
done
## Input takes the other case only for one-letter ASCII digits, so recasing a
## longer digit or one from another script writes what the same base can't read
## back, or reads as some other digit (long s uppercases to S). Refused with
## exit 1 before any input is read (2026100519520001).
printf 'hi' >"${CBT_TMP}/rb_in"
for rcase in multi-letter greek greek-pipe long-s; do
	case "$rcase" in
		multi-letter) rwant='--lower is invalid for output base "custom(4)": lowercasing digit "Ab" gives "ab"'; rargs=(--to-symbols "Ab Cd Ef Gh" --lower 9) ;;
		greek)        rwant='--upper is invalid for output base "custom(4)": uppercasing digit "α" gives "Α"';  rargs=(--to-symbols "α β γ δ" --upper 9) ;;
		greek-pipe)   rwant='--lower is invalid for output base "custom(16)": lowercasing digit "Α" gives "α"'; rargs=(--from bytes --to-symbols "$GREEK_UP" --lower) ;;
		long-s)       rwant='--upper is invalid for output base "custom(2)": uppercasing digit "ſ" gives "S"';  rargs=(--to-symbols "s ſ" --upper 3) ;;
	esac
	_run_in "${CBT_TMP}/rb_in" "${rargs[@]}"
	{ ((_rc == 1)) && [[ -z "$_out" && "$_err" == *"$rwant"* ]]; } && _pass ddjyg "case flag refused (${rcase})" \
		|| _fail ddjyg "case flag refused (${rcase})" "rc=$_rc out=[$_out] err=[$_err] want-substr=[$rwant]"
done
## A digit the flag leaves as it is doesn't count: uncased multi-letter digits,
## CJK, and CJK beside one-letter ASCII digits all still recase and read back.
for rsyms in "0! 1! 2! 3!" "一 二 三 四" "a b 一 二"; do
	rout=$("${TIMEOUT[@]}" "${EXE}" --to-symbols "$rsyms" --upper 9 2>"${CBT_ERR}" || true)
	rback=$("${TIMEOUT[@]}" "${EXE}" --from-symbols "$rsyms" --to 10 "${rout:-x}" 2>>"${CBT_ERR}" || true)
	[[ -n "$rout" && "$rback" == 9 ]] && _pass ddjyh "case flag ok (${rsyms})" \
		|| _fail ddjyh "case flag ok (${rsyms})" "out='${rout}' back='${rback}' err=[$(<"${CBT_ERR}")]"
done


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## --binary: byte re-encoding between two text bases (like basenc)
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Without a mode flag, two power-of-2 text bases convert numerically (leading
## zeros dropped) and a note goes to stderr. --binary routes through the bytes
## base so the result matches the two-stage pipe and basenc byte-for-byte.
section "--binary byte mode"

## Known vector: the four bytes 0xDE 0xAD 0xBE 0xEF as base64.
_run --binary --from 16 --to 64 deadbeef; bm="$_out"
[[ "$bm" == "3q2+7w==" ]] && _pass d9mzy "--binary hex->64 (argv)" || _fail d9mzy "--binary hex->64 (argv)" "got='$bm'"

## Streaming (stdin) must match the argv result.
_run_in <(printf 'deadbeef') --binary --from 16 --to 64; bms="$_out"
[[ "$bms" == "3q2+7w==" ]] && _pass d9mzz "--binary hex->64 (stream)" || _fail d9mzz "--binary hex->64 (stream)" "got='$bms'"

## --binary must equal the explicit two-stage route through the bytes base.
bmp=$(printf 'deadbeef' | "${TIMEOUT[@]}" "${EXE}" --from 16 --to bytes 2>/dev/null | "${TIMEOUT[@]}" "${EXE}" --from bytes --to 32 2>/dev/null || true)
_run --binary --from 16 --to 32 deadbeef; bm32="$_out"
[[ "$bm32" == "$bmp" ]] && _pass d9n00 "--binary == pipe-through-bytes (hex->32)" || _fail d9n00 "--binary == pipe-through-bytes" "flag='$bm32' pipe='$bmp'"

## Aliases -b and --bin behave the same.
_run_in <(printf 'deadbeef') -b --from 16 --to 64; bmb="$_out"
_run_in <(printf 'deadbeef') --bin --from 16 --to 64; bmbin="$_out"
{ [[ "$bmb" == "3q2+7w==" ]] && [[ "$bmbin" == "3q2+7w==" ]]; } && _pass d9n01 "--binary aliases -b/--bin" || _fail d9n01 "--binary aliases -b/--bin" "b='$bmb' bin='$bmbin'"

## Round-trip through byte mode restores the bytes (case normalizes to base-16 canonical).
bmrt=$(printf 'deadbeef' | "${TIMEOUT[@]}" "${EXE}" -b --from 16 --to 64 2>/dev/null | "${TIMEOUT[@]}" "${EXE}" -b --from 64 --to 16 2>/dev/null || true)
[[ "$bmrt" == "DEADBEEF" ]] && _pass d9n02 "--binary round-trip 16<->64" || _fail d9n02 "--binary round-trip 16<->64" "got='$bmrt'"

## A non-power-of-2 base has no byte encoding: --binary must error.
check d9n03 errmsg "--binary rejects non-pow2" 'byte mode requires a power-of-2' -- --binary --from 10 --to 64 255

## --binary and --number are mutually exclusive.
check d9n04 errmsg "--binary + --number conflict" 'not both' -- --binary --number --from 16 --to 64 dead

## The ambiguity note: fires on pow2->pow2 with no mode flag, on stderr only, and
## stdout still carries the numeric result.
_run --from 16 --to 64 deadbeef
{ ((_rc == 0)) && [[ "$_out" == "Derb7v" ]] && [[ "$_err" == *"--binary"* ]]; } && _pass d9n05 "pow2->pow2 note on stderr" || _fail d9n05 "pow2->pow2 note on stderr" "out='$_out' err='$_err'"

## --number asserts numeric intent and silences the note.
_run --number --from 16 --to 64 deadbeef
{ ((_rc == 0)) && [[ "$_out" == "Derb7v" ]] && [[ -z "$_err" ]]; } && _pass d9n06 "--number silences note" || _fail d9n06 "--number silences note" "out='$_out' err='$_err'"

## -N alias silences too.
_run -N --from 16 --to 64 deadbeef
[[ -z "$_err" ]] && _pass d9n07 "-N alias silences note" || _fail d9n07 "-N alias silences note" "err='$_err'"

## No note when a non-power-of-2 base is involved (no byte ambiguity).
_run --from 10 --to 16 255
[[ -z "$_err" ]] && _pass d9n08 "no note for non-pow2 conversion" || _fail d9n08 "no note for non-pow2 conversion" "err='$_err'"
fi  ## area stream


if fArea cli; then
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Keyboard (text) base: a plain-text document is valid input as-is
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Every printable keyboard character plus tab/newline/return is a digit, so
## source code, prose, JSON, and the like convert with no escaping. Like binary
## it holds newline as a digit, so it needs --no-newline output and file-based checks.
## Round-trips are exact except a leading zero-digit (tab), which vanishes like
## any leading zero, so the samples start on a non-tab byte.
section "Keyboard (text) base"
ksrc="${CBT_TMP}/kb_src"; kmid="${CBT_TMP}/kb_mid"; kout="${CBT_TMP}/kb_out"
printf 'def f(x):\n\treturn {"k": [1, 2], "s": "a+b/c=d"}  # note\n' >"$ksrc"
kfail=0
for tb in 16 10; do
	if "${TIMEOUT[@]}" "${EXE}" --from keyboard --to "$tb" <"$ksrc" >"$kmid" 2>"${CBT_ERR}" \
		&& "${TIMEOUT[@]}" "${EXE}" --from "$tb" --to keyboard --no-newline <"$kmid" >"$kout" 2>"${CBT_ERR}" \
		&& cmp -s "$ksrc" "$kout"; then :; else kfail=$((kfail+1)); fi
done
((kfail == 0)) && _pass d9hsx "keyboard sample round-trips (base 16 and 10)" || _fail d9hsx "keyboard sample round-trips" "${kfail} of 2 failed"
## Random text blobs of only valid keyboard bytes, forced to start on a non-tab
## byte so no leading digit is lost.
krand_fail=0
for len in 1 2 5 33 200 1500; do
	{ printf '#'; head -c "$((len * 8 + 64))" /dev/urandom | LC_ALL=C tr -cd '\11\12\15\40-\176' | head -c "$len"; } >"$ksrc" || true
	if "${TIMEOUT[@]}" "${EXE}" --from keyboard --to 16 <"$ksrc" >"$kmid" 2>"${CBT_ERR}" \
		&& "${TIMEOUT[@]}" "${EXE}" --from 16 --to keyboard --no-newline <"$kmid" >"$kout" 2>"${CBT_ERR}" \
		&& cmp -s "$ksrc" "$kout"; then :; else krand_fail=$((krand_fail+1)); fi
done
((krand_fail == 0)) && _pass d9hsy "keyboard random text round-trips (6 blobs)" || _fail d9hsy "keyboard random text round-trips" "${krand_fail} lengths mismatched"


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Control-character escapes
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Tab, newline and return are digits of the keyboard base, so they can also be
## written as a name. Input takes raw and escaped forms mixed, always; output
## writes them only when asked. The pins are literal on both sides, so a change
## to either direction shows up here rather than cancelling itself out.
section "Control-character escapes"
kesc_lf=$'A\nB'
check daqt8 eq "escape LF reads as the raw character"   "102225" -- --from keyboard --to 10 -n 'A⊳LFB'
check daqt9 eq "raw LF reads the same"                  "102225" -- --from keyboard --to 10 -n "$kesc_lf"
check daqta eq "lowercase name"                         "102225" -- --from keyboard --to 10 -n 'A⊳lfB'
check daqtb eq "NEWLINE alias"                          "102225" -- --from keyboard --to 10 -n 'A⊳NEWLINEB'
check daqtc eq "hex form"                               "102225" -- --from keyboard --to 10 -n 'A⊳x0AB'
check daqtd eq "escaped output"                         'A⊳LFB'  -- --from 10 --to keyboard --escape-controls -n 102225
check daqte eq "output stays raw without the flag"      "$kesc_lf" -- --from 10 --to keyboard -n 102225
## Raw and escaped in one value, and the same value written the other way.
check daqtf eq "raw and escaped mixed"      "52830726402316" -- --from keyboard --to 10 -n 'x⊳HTy⊳CRz⊳LFw'
check daqtg eq "all three escaped on output" 'x⊳HTy⊳CRz⊳LFw' -- --from 10 --to keyboard --escape-controls -n 52830726402316
## A base with no control digits never grows an escape.
check daqth eq "no escapes where there are no controls" '!4' -- --from 10 --to keyboard --escape-controls -n 6472
## --show-symbols is where the alphabet is actually legible.
_run --show-symbols --escape-controls keyboard
{ ((_rc == 0)) && [[ "$_out" == *'⊳HT⊳LF⊳CR'* ]]; } \
	&& _pass daqtj "--show-symbols escapes the control digits" \
	|| _fail daqtj "--show-symbols escapes the control digits" "rc=$_rc out=[$_out]"
## Guards.
check daqtk errmsg "unrecognized escape is an error"    "unrecognized escape" -- --from keyboard --to 10 -n 'A⊳ZZZB'
check daqtm errmsg "escape the base cannot carry"       "not in base"         -- --from 16 --to 10 -n '⊳LF'
check daqtn errmsg "escaping is refused in byte mode"   "number conversions only" -- --from 10 --to 16 --binary --escape-controls -n 65
## The marker is not a digit of any built-in base, so it is never mistaken for one.
check daqtp err "a bare marker is not a digit"          "" -- --from keyboard --to 10 -n 'A⊳'
fi  ## area cli


if fArea fuzz; then
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Fuzz: random values round-tripped through every defined base
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
section "Fuzz round-trips (all bases)"
## Column 2 is NAME (column 1 is the INDEX). Both listings, so the compatibility
## bases get fuzzed too; the index filter drops the header rows.
mapfile -t BASE_NAMES < <("${EXE}" --list --list-compat 2>/dev/null | awk '$1 ~ /^[0-9]+$/ {print $2}')
## Floor check so a --list format change can't silently empty the fuzz set.
(( ${#BASE_NAMES[@]} >= 50 )) && _pass d9qen "base-name scrape found bases (${#BASE_NAMES[@]})" || _fail d9qen "base-name scrape found bases" "only ${#BASE_NAMES[@]} scraped (--list format changed?)"
declare -a FUZZ_BASES=()
## bytes and keyboard both carry newline as a digit, so their output can't
## survive $(...) capture (it strips trailing newlines). Both get their own
## file-based, --no-newline round-trip sections instead.
for n in "${BASE_NAMES[@]}"; do
	case "$n" in bytes|98keyboard) continue ;; esac
	FUZZ_BASES+=("$n")
done
printf '  %s%d bases under fuzz%s\n' "${dim}" "${#FUZZ_BASES[@]}" "${rst}"

## Deterministic matrix: a few fixed values through every base (fast, always on).
matrix_fail=0; matrix_n=0
for base in "${FUZZ_BASES[@]}"; do
	for val in 0 1 255 1000000 987654321000055555555550000123456789; do
		_run --from 10 --to "$base" -- "$val"; enc="$_out"; ((_rc == 0)) || { matrix_fail=$((matrix_fail+1)); continue; }
		_run --from "$base" --to 10 -- "$enc"; matrix_n=$((matrix_n + 1))
		{ ((_rc == 0)) && [[ "$_out" == "$val" ]]; } || matrix_fail=$((matrix_fail+1))
	done
done
((matrix_fail == 0)) && _pass d9dnf "all-base matrix round-trip (${matrix_n} conversions)" || _fail d9dnf "all-base matrix round-trip" "${matrix_fail} of ${matrix_n} failed"

## Randomized fuzz: random base, random large value.
iters="${CICDTEST_FUZZ_ITERS:-60}"; ((doLong)) && iters="${CICDTEST_FUZZ_ITERS:-800}"
maxlen=48; ((doLong)) && maxlen=160
fuzz_fail=0
## An empty scrape has already failed above, and a modulo by its size would end the run.
for ((i=0; i<iters && ${#FUZZ_BASES[@]} > 0; i++)); do
	idx=$(( SRANDOM % ${#FUZZ_BASES[@]} ))
	base="${FUZZ_BASES[idx]}"
	val="$(_rand_int "$maxlen")"
	_run --from 10 --to "$base" -- "$val"; enc="$_out"; ((_rc == 0)) || { fuzz_fail=$((fuzz_fail+1)); _fail d9dng "fuzz enc base=$base val-len=${#val}" "rc=$_rc err=[$_err]"; continue; }
	## A lone "-" output (a base whose single digit is "-", e.g. hostname value 36)
	## is the read-stdin sentinel as a positional, so it can't round-trip via argv.
	[[ "$enc" == "-" ]] && continue
	_run --from "$base" --to 10 -- "$enc"
	{ ((_rc == 0)) && [[ "$_out" == "$val" ]]; } || { fuzz_fail=$((fuzz_fail+1)); _fail d9dng "fuzz round-trip base=$base" "val=[$val] enc=[$enc] got=[$_out] rc=$_rc"; }
done
((fuzz_fail == 0)) && _pass d9dng "randomized fuzz round-trip (${iters} iterations, maxlen ${maxlen})" || printf '  %s%d fuzz failures above%s\n' "${red}" "$fuzz_fail" "${rst}"

## Full-coverage symbol round-trip: for every base (not just a handful), build a
## random-length string from its own randomly chosen symbols, carry it through a
## random target base, and bring it back. Bases, names, and symbol alphabets all
## come from the binary itself (--get-index-count, --get-base-name, --show-symbols-0),
## so every defined base is exercised with no hand-maintained tables. The first
## symbol is kept off the zero digit so the source string is already canonical and
## a clean string compare is a valid round-trip check. The bytes base (raw bytes)
## is the one left out; it is covered bit-perfectly in its own section above.
_run --get-index-count; n_bases="$_out"
## Names by index from one listing. An index it leaves out gets a name no base
## has, so its round trips fail. An empty one would read as base 10 and pass.
declare -a IDX_NAME=()
while read -r lidx lname _; do
	[[ "$lidx" =~ ^[0-9]+$ ]] || continue
	IDX_NAME[lidx]="$lname"
done < <("${EXE}" --list --list-compat 2>/dev/null)
declare -a ELIGIBLE=()
for ((i=0; i<n_bases; i++)); do
	IDX_NAME[i]="${IDX_NAME[i]:-unlisted-index-${i}}"
	case "${IDX_NAME[i]}" in bytes|98keyboard) continue ;; esac
	ELIGIBLE+=("$i")
done

## Symbols are loaded once per base, on first use, into a per-index array.
declare -A SYM_LOADED=()
_load_syms(){
	local idx="$1"
	[[ -n "${SYM_LOADED[$idx]:-}" ]] && return
	mapfile -d '' -t "SYMS_${idx}" < <("${EXE}" --show-symbols-0 --by-index="$idx")
	SYM_LOADED[$idx]=1
}

## Random string of `1..maxlen` symbols from base at index $1. First symbol is a
## non-zero digit (index 1..size-1) so there is no leading-zero ambiguity.
_rand_symbols(){
	local -n syms="SYMS_$1"
	local -i size=${#syms[@]}
	local -i len=$(( 1 + SRANDOM % maxlen ))
	local out=""; local -i j rand_val idx
	for ((j = 0; j < len; j++)); do
		rand_val=SRANDOM
		if ((j == 0)); then idx=$(( 1 + rand_val % (size - 1) )); else idx=$(( rand_val % size )); fi
		out+="${syms[idx]}"
	done
	printf '%s' "$out"
}

symfuzz_fail=0; symfuzz_n=0
for ((i = 0; i < iters && ${#ELIGIBLE[@]} > 0; i++)); do
	src_idx="${ELIGIBLE[$(( SRANDOM % ${#ELIGIBLE[@]} ))]}"
	tgt_idx="${ELIGIBLE[$(( SRANDOM % ${#ELIGIBLE[@]} ))]}"
	_load_syms "$src_idx"
	src_name="${IDX_NAME[src_idx]}"; tgt_name="${IDX_NAME[tgt_idx]}"
	src_str="$(_rand_symbols "$src_idx")"
	## A lone "-" as a positional value is the read-stdin sentinel, not a digit,
	## so a base that carries "-" in its alphabet (hostname, username, ...) can't
	## pass the single-digit "-" through argv. Skip just that one string on either
	## side; any longer value that merely contains "-" is unambiguous and fine.
	[[ "$src_str" == "-" ]] && continue
	_run --from "$src_name" --to "$tgt_name" -- "$src_str"; encoded="$_out"; ((_rc == 0)) || { symfuzz_fail=$((symfuzz_fail+1)); _fail d9e29 "symbol fuzz enc $src_name->$tgt_name" "src=[$src_str] rc=$_rc err=[$_err]"; continue; }
	[[ "$encoded" == "-" ]] && continue
	_run --from "$tgt_name" --to "$src_name" -- "$encoded"; symfuzz_n=$((symfuzz_n + 1))
	{ ((_rc == 0)) && [[ "$_out" == "$src_str" ]]; } || { symfuzz_fail=$((symfuzz_fail+1)); _fail d9e29 "symbol fuzz round-trip $src_name<->$tgt_name" "src=[$src_str] enc=[$encoded] got=[$_out] rc=$_rc"; }
done
((symfuzz_fail == 0)) && _pass d9e29 "full-coverage symbol round-trip (${symfuzz_n} iterations, ${#ELIGIBLE[@]} bases, maxlen ${maxlen})" || printf '  %s%d symbol-fuzz failures above%s\n' "${red}" "$symfuzz_fail" "${rst}"
fi  ## area fuzz


if fArea compat; then
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Back-compat against the bundled v1 and v1b binaries (gating, byte-for-byte)
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Each entry is "v2-base:legacy-base[:extra-v2-flag]". For a shared base, v2 must
## reproduce the legacy output byte-for-byte (encode side), and must read that
## output back to the original (decode side). The legacy tools only accept base 10
## (among a few) as input, so the tests feed base-10 values.
##
## v1 and v1b disagree on several alphabets, which is what the compatibility bases
## exist for, so each legacy binary gets its own map.
## A base both tools share is listed in both maps, so it is checked against both.
## A base only one tool has is listed only there.
V1_MAP=(
	2:2  8:8  10:10  16:16  26:26  36:36  52:52  62:62
	32rfc:32  32hex:32h  32crock:32c:--upper  32ws:32w
	64hex:64u  64code:64j1u
	38hostname:38ho
	48ws_compat_v1:48j1  64ws_compat_v1:64j1uw  128_compat_v1:128j1
	256_compat_v1:256j1  288_compat_v1:288j1
)
V1B_MAP=(
	2:2  8:8  10:10  16:16  26:26  36:36  52:52  62:62
	32rfc:32  32hex:32h  32crock:32c:--upper  32ws:32w
	64rfc:64  64url:64u  64hex:64h  64code:64jc1
	38hostname:38ho  39username:39us  45email:45em
	48ws_compat_v1:48v1compat  64ws_compat_v1:64v1compat  128_compat_v1:128v1compat
	48ws_compat_v1b:48jc1ws  64ws_compat_v1b:64jc1ws  128ws_compat_v1b:128jc1ws
	128_compat_v1b:128jc1  256_compat_v1:256jc1  288_compat_v1:288jc1
)
## Every output base each tool offers, one entry per distinct alphabet (the tools
## take several spellings of each; these are the canonical ones). The coverage
## check below fails on anything here that neither the map nor the excused list
## accounts for, so a v2 base that could close a gap gets noticed.
V1_BASES=(2 8 10 16 26 32 32h 32c 32w 36 38us 38ho 48j1 52 62 64 64u 64j1u 64j1uw 128j1 256j1 288j1)
V1B_BASES=(2 8 10 16 26 32 32h 32c 32w 36 38ho 39us 45em 48jc1ws 48v1compat 52 62 64 64u 64h
           64jc1 64jc1ws 64v1compat 128jc1 128jc1ws 128v1compat 256jc1 288jc1)
## Excused: a legacy base with no v2 counterpart to compare against. Both were
## confirmed by walking each alphabet symbol by symbol against every v2 base, not
## assumed, and both are permanent - neither is a gap waiting to be closed. So
## they are simply excused, with no warning to sit in the output forever.
##   - v1 "38us" is 38 symbols (0-9 a-z - _). v2's username is 39, adding ".",
##     which v1b's "39us" already did. v2 carries the v1b alphabet, not v1's.
##   - v1 "64" is hex-ordered (0-9 A-Z a-z + /), which is neither RFC 4648 §4 nor
##     any v2 base. v1b fixed it to the RFC order. v1's "64u" is the one that does
##     match a v2 base, and it is v2's 64h.
## Everything else either tool offers has a v2 counterpart and is mapped above, so
## the v1b side excuses nothing.
V1_EXCUSED=(38us 64)
V1B_EXCUSED=()
## v2 base-45 is RFC 9285, a different alphabet than the legacy "45em"; neither
## legacy tool has a plain base-45.
##
## 32c encodes with --upper: v2 emits Crockford's alphabet in lower case for
## legibility, and both legacy tools emit upper case. Same digits, same order.

## fCheckCoverage ID LABEL MAPVAR ALLVAR EXCUSEDVAR
## A legacy base that no map reaches is a silent hole, and a map entry naming a
## base the tool doesn't have is a stale entry, so both directions are checked.
fCheckCoverage(){
	local id="$1" label="$2"; local -n _map="$3" _all="$4" _excused="$5"
	local pair tok missing="" stale=""
	local -A covered=()
	for pair in "${_map[@]}"; do tok="${pair#*:}"; covered["${tok%%:*}"]=1; done
	for tok in "${_all[@]}"; do
		[[ -n "${covered[$tok]:-}" ]] && continue
		[[ " ${_excused[*]} " == *" ${tok} "* ]] || missing+=" ${tok}"
	done
	for tok in "${!covered[@]}"; do
		[[ " ${_all[*]} " == *" ${tok} "* ]] || stale+=" ${tok}"
	done
	## Name the excused ones in the pass line: they are a deliberate, permanent
	## part of the coverage, not something to go hunting through comments for.
	local note="none"; ((${#_excused[@]})) && note="${_excused[*]}"
	{ [[ -z "$missing" ]] && [[ -z "$stale" ]]; } \
		&& _pass "$id" "${label} base coverage (${#_all[@]} bases, excused: ${note})" \
		|| _fail "$id" "${label} base coverage" "unmapped:${missing:- none} stale:${stale:- none}"
}

## fCheckLegacy ENCODE_ID ROUNDTRIP_ID BINARY LABEL MAP...
fCheckLegacy(){
	local encid="$1" rtid="$2" exe="$3" label="$4"; shift 4
	local pair v2n lgn extra enc_fail rt_fail detail val o2 o1 back r
	local reps=3; ((doLong)) && reps=20
	for pair in "$@"; do
		v2n="${pair%%:*}"; lgn="${pair#*:}"; extra="${lgn#*:}"; lgn="${lgn%%:*}"
		[[ "$extra" == "$lgn" ]] && extra=""
		## A renamed v2 base would otherwise read as a byte mismatch on every
		## single value, which says nothing about what actually went wrong.
		if ! "${TIMEOUT[@]}" "${EXE}" --get-base-name "$v2n" >/dev/null 2>&1; then
			_fail "$encid" "v2 base ${v2n} exists (mapped to ${label} ${lgn})" "unknown base - renamed or removed?"
			continue
		fi
		enc_fail=0; rt_fail=0; detail=""
		for ((r=0; r<reps; r++)); do
			val="$(_rand_int 30)"
			o2="$("${EXE}" ${extra} --from 10 --to "$v2n" -- "$val" 2>/dev/null || true)"
			o1="$("${exe}" --ibase 10 "$val" "$lgn"                 2>/dev/null || true)"
			if [[ -z "$o1" || "$o2" != "$o1" ]]; then enc_fail=1; detail="val=[$val] v2=[$o2] ${label}=[$o1]"; fi
			## A lone "-" encoding (hostname value 36, and others carrying "-" as
			## a digit) is the read-stdin sentinel as a positional, so it can't be
			## fed back through argv. Skip just that one value; anything longer is
			## unambiguous. Same guard the fuzz loops use.
			[[ "$o1" == "-" ]] && continue
			back="$("${EXE}" --from "$v2n" --to 10 -- "$o1" 2>/dev/null || true)"
			[[ -n "$o1" && "$back" == "$val" ]] || { rt_fail=1; detail="val=[$val] ${label}enc=[$o1] v2dec=[$back]"; }
		done
		((enc_fail == 0)) && _pass "$encid" "v2==${label} encode: ${v2n} (== ${label} ${lgn})" || _fail "$encid" "v2==${label} encode: ${v2n} (== ${label} ${lgn})" "$detail"
		((rt_fail == 0))  && _pass "$rtid" "${label}->v2 round-trip: ${v2n} (from ${label} ${lgn})" || _fail "$rtid" "${label}->v2 round-trip: ${v2n} (from ${label} ${lgn})" "$detail"
	done
}

## Don't skip silently: a missing legacy script means that back-compat suite did
## not run, which is easy to mistake for "passed". The summary repeats it.
section "Back-compat vs v1 (byte-for-byte + round-trip)"
if [[ -x "${EXE_V1}" ]]; then
	fCheckCoverage dakbp v1 V1_MAP V1_BASES V1_EXCUSED
	fCheckLegacy daff2 daff3 "${EXE_V1}" v1 "${V1_MAP[@]}"
else
	_warn "dakbp daff2 daff3" "v1 back-compat skipped: script not found at ${EXE_V1}"
fi

section "Back-compat vs v1b (byte-for-byte + round-trip)"
if [[ -x "${EXE_V1B}" ]]; then
	fCheckCoverage dakbq v1b V1B_MAP V1B_BASES V1B_EXCUSED
	fCheckLegacy d9dyp d9dyq "${EXE_V1B}" v1b "${V1B_MAP[@]}"
else
	_warn "dakbq d9dyp d9dyq" "v1b back-compat skipped: script not found at ${EXE_V1B}"
fi
fi  ## area compat


if fArea interop; then
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Interop: the four big bases against the implementations that defined them
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## The fixed vectors earlier pin a handful of known inputs, copied down by hand.
## These run randomized bytes through the published implementations themselves -
## qntm's three npm packages and LLFourn's Rust crate, unpacked verbatim under
## utility/interop/thirdparty - and check all three directions:
##   encode  : our output equals theirs, byte for byte
##   decode  : we read back what they wrote
##   xdecode : they read back what we wrote
## Encode alone would not be enough. A shared misreading of the tail rules can
## survive it, and only feeding each side the other's output catches that.
##
## Lengths start at zero and run up consecutively before going random, because
## every disagreement these bases have ever had was about the final partial
## chunk. The widths are 11, 15 and 16 bits, so the byte-boundary cycle closes
## at 11, 15 and 2 bytes respectively - well inside the consecutive run.
INTEROP_DIR="${meDir}/utility/interop"
INTEROP_QNTM="${INTEROP_DIR}/drivers/qntm.mjs"
INTEROP_RSBIN="${INTEROP_DIR}/build/release/llfourn2048"
nSamples=40; ((doLong)) && nSamples=200

## fInteropSamples FILE COUNT -> one lowercase hex string per line, no separators.
fInteropSamples(){
	local file="$1"; local -i count="$2" i len
	: >"$file"
	for ((i = 0; i < count; i++)); do
		if ((i <= 24)); then len=$i; else len=$(( 1 + SRANDOM % 4096 )); fi
		((len)) && head -c "$len" /dev/urandom | od -An -tx1 -v | tr -d ' \n' >>"$file"
		echo >>"$file"
	done
}

## Name the sample that broke, not just the fact that something did. A tail bug
## shows up at one specific length and that length is the whole diagnosis.
fFirstDiff(){ # OURS THEIRS
	local a="$1" b="$2" n
	n="$(cmp "$a" "$b" 2>&1 | sed -n 's/.*line \([0-9][0-9]*\).*/\1/p' | head -1)"
	[[ -n "$n" ]] || n=1
	## The two line counts are part of the diagnosis: unequal means one side gave
	## up early, and then the named sample is the last one they agreed on.
	printf 'sample %s of %s/%s: ours=[%.60s] ref=[%.60s]' \
		"$n" "$(wc -l <"$a")" "$(wc -l <"$b")" "$(sed -n "${n}p" "$a")" "$(sed -n "${n}p" "$b")"
}

## fCheckInterop V2BASE LABEL REF...   (REF is an adapter taking encode|decode)
fCheckInterop(){
	local v2base="$1" label="$2"; shift 2
	local samples="${CBT_TMP}/io_samples" theirs="${CBT_TMP}/io_theirs" ours="${CBT_TMP}/io_ours"
	local ourdec="${CBT_TMP}/io_ourdec" theirdec="${CBT_TMP}/io_theirdec" bin="${CBT_TMP}/io_bin"
	local hex enc

	fInteropSamples "$samples" "$nSamples"
	if ! "$@" encode <"$samples" >"$theirs" 2>"${CBT_ERR}"; then
		_fail dan8e "interop ${label}" "reference adapter would not run: $(head -2 "${CBT_ERR}")"
		return
	fi

	while IFS= read -r hex; do
		printf '%b' "$(printf '%s' "$hex" | sed 's/../\\x&/g')" >"$bin"
		"${TIMEOUT[@]}" "${EXE}" --from bytes --to "$v2base" --no-newline <"$bin" 2>/dev/null || true
		echo
	done <"$samples" >"$ours"
	cmp -s "$ours" "$theirs" \
		&& _pass dan8e "interop encode == ${label} (${nSamples} samples)" \
		|| _fail dan8e "interop encode == ${label}" "$(fFirstDiff "$ours" "$theirs")"

	while IFS= read -r enc; do
		printf '%s' "$enc" >"$bin"
		"${TIMEOUT[@]}" "${EXE}" --from "$v2base" --to bytes <"$bin" 2>/dev/null | od -An -tx1 -v | tr -d ' \n' || true
		echo
	done <"$theirs" >"$ourdec"
	cmp -s "$ourdec" "$samples" \
		&& _pass dan8f "interop decode of ${label} output (${nSamples} samples)" \
		|| _fail dan8f "interop decode of ${label} output" "$(fFirstDiff "$ourdec" "$samples")"

	if ! "$@" decode <"$ours" >"$theirdec" 2>"${CBT_ERR}"; then
		_fail dan8g "interop ${label} reads our output" "reference adapter would not run: $(head -2 "${CBT_ERR}")"
		return
	fi
	cmp -s "$theirdec" "$samples" \
		&& _pass dan8g "interop ${label} reads our output (${nSamples} samples)" \
		|| _fail dan8g "interop ${label} reads our output" "$(fFirstDiff "$theirdec" "$samples")"
}

section "Interop vs the published reference implementations"
if [[ ! -d "${INTEROP_DIR}/thirdparty" ]]; then
	_warn "dan8h dan8e dan8f dan8g" "interop skipped: no vendored references at ${INTEROP_DIR}/thirdparty (utility/interop/fetch.bash --refresh)"
else
	## Pinned versions, so a pass line says which release we agree with.
	declare -A INTEROP_VER=()
	# shellcheck disable=1091  ## 'Not following.' The pin file is data, next to the suite it describes.
	source "${INTEROP_DIR}/pins.env"
	for pin in "${INTEROP_PINS[@]}"; do
		IFS='|' read -r ipName ipVer _rest <<< "${pin}"
		INTEROP_VER["${ipName}"]="${ipVer}"
	done

	## An edited reference is worse than no reference: every check would still
	## pass, against something nobody published. So this one fails, never skips.
	if "${INTEROP_DIR}/fetch.bash" --verify >/dev/null 2>&1; then
		_pass dan8h "interop references verbatim (${#INTEROP_PINS[@]} pinned packages)"
	else
		_fail dan8h "interop references verbatim" "$("${INTEROP_DIR}/fetch.bash" --verify 2>&1 | tail -2)"
	fi

	if command -v node >/dev/null 2>&1; then
		fCheckInterop 2048qntm  "qntm base2048 ${INTEROP_VER[base2048-qntm]}"   node "${INTEROP_QNTM}" 2048
		fCheckInterop 32768qntm "qntm base32768 ${INTEROP_VER[base32768-qntm]}" node "${INTEROP_QNTM}" 32768
		fCheckInterop 65536qntm "qntm base65536 ${INTEROP_VER[base65536-qntm]}" node "${INTEROP_QNTM}" 65536
	else
		_warn "dan8e dan8f dan8g" "interop vs qntm base2048/base32768/base65536 skipped: node not installed"
	fi

	## The crate is a library, so the adapter around it has to be compiled. It
	## builds offline from the vendored source in a few seconds and is cached
	## after that, so this is not a per-run cost.
	if command -v cargo >/dev/null 2>&1; then
		CARGO_TARGET_DIR="${INTEROP_DIR}/build" cargo build --release --offline --quiet \
			--manifest-path "${INTEROP_DIR}/drivers/llfourn2048/Cargo.toml" >/dev/null 2>&1 || true
	fi
	if [[ -x "${INTEROP_RSBIN}" ]]; then
		fCheckInterop 2048llfourn "llfourn base2048 ${INTEROP_VER[base2048-llfourn]}" "${INTEROP_RSBIN}"
	else
		_warn "dan8e dan8f dan8g" "interop vs llfourn base2048 skipped: no adapter binary and cargo could not build one"
	fi
fi
fi  ## area interop


if fArea wasm; then
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Reactor module: the callable WebAssembly library, driven from a host
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Builds the wasip1 reactor and exercises the whole ABI from a wazero host:
## exports present and _start absent, conversions against known answers, base
## metadata, the error codes, stale-pointer and double-free detection, and a
## work loop that must end with zero outstanding regions. The host program has
## its own module so the library keeps zero dependencies; fetching wazero needs
## the network once, so an uncached offline build skips with a warning. The
## reactor build itself needs Go 1.24+ (wasmexport landed there); an older
## toolchain skips rather than failing with a confusing compiler error.
section "Reactor module"
REACTOR_HOST_DIR="${meDir}/utility/reactor-host"
REACTOR_WASM="${CBT_TMP}/convert-base-reactor.wasm"
goMinor="$(go env GOVERSION 2>/dev/null | sed -E 's/^go1\.([0-9]+).*$/\1/' || true)"
if [[ ! "${goMinor}" =~ ^[0-9]+$ ]] || ((goMinor < 24)); then
	_warn "daq8s ddgvh" "reactor module skipped: needs a Go 1.24+ toolchain (have $(go env GOVERSION 2>/dev/null || echo none))"
elif ! (cd "${meDir}/../lib" && GOOS=wasip1 GOARCH=wasm go build -trimpath -buildmode=c-shared -o "${REACTOR_WASM}" ./reactor) >"${CBT_ERR}" 2>&1; then
	_fail daq8s "reactor module build" "$(tail -2 "${CBT_ERR}")"
elif ! (cd "${REACTOR_HOST_DIR}" && go build -o "${CBT_TMP}/reactor-host" .) >"${CBT_ERR}" 2>&1; then
	_warn "daq8s ddgvh" "reactor ABI skipped: host harness would not build (wazero not cached and offline?): $(tail -1 "${CBT_ERR}")"
elif "${CBT_TMP}/reactor-host" "${REACTOR_WASM}" >"${CBT_OUT}" 2>"${CBT_ERR}"; then
	_pass daq8s "reactor ABI (exports, conversions, metadata, streams, errors, leak loops)"
	## A call's cost must not grow with the regions a host holds open.
	if "${CBT_TMP}/reactor-host" --regions "${REACTOR_WASM}" >"${CBT_OUT}" 2>"${CBT_ERR}"; then
		_pass ddgvh "reactor call cost with 10,000 regions open"
	else
		_fail ddgvh "reactor call cost with 10,000 regions open" "$(tail -1 "${CBT_ERR}")"
	fi
else
	_fail daq8s "reactor ABI" "$(tail -1 "${CBT_ERR}")"
fi


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## WASI command: the whole command as a WASI module, under wazero
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Same build as make wasm, run through reactor-host --wasi with no env and no
## dirs, like a bare wasmtime run. Stdout and exit status have to match the
## native command for numbers, errors and a binary stream both ways. No config
## reaches the module, so no case uses a config base.
section "WASI command"
WASI_WASM="${CBT_TMP}/convert-base-v2.wasm"
WASI_HOST="${CBT_TMP}/reactor-host"
if ! go env GOVERSION >/dev/null 2>&1; then
	_warn "ddypc ddypd" "WASI command skipped: needs a Go toolchain"
elif ! (cd "${meDir}/../lib" && GOOS=wasip1 GOARCH=wasm go build -trimpath -o "${WASI_WASM}" ./cmd/convert-base-v2) >"${CBT_ERR}" 2>&1; then
	_fail ddypc "WASI command build" "$(tail -2 "${CBT_ERR}")"
elif [[ ! -x "${WASI_HOST}" ]] && ! (cd "${REACTOR_HOST_DIR}" && go build -o "${WASI_HOST}" .) >"${CBT_ERR}" 2>&1; then
	_warn "ddypc ddypd" "WASI command skipped: host would not build (wazero not cached and offline?): $(tail -1 "${CBT_ERR}")"
else
	wasiBad=""; wasiN=0
	## wasi_case STDIN ARGS...
	wasi_case() {
		local in="$1" wrc=0 nrc=0
		shift
		"${WASI_HOST}" --wasi "${WASI_WASM}" "$@" <"$in" >"${CBT_TMP}/wasi_w" 2>/dev/null || wrc=$?
		"${EXE}" "$@" <"$in" >"${CBT_TMP}/wasi_n" 2>/dev/null || nrc=$?
		wasiN=$((wasiN + 1))
		if [[ "$wrc" != "$nrc" ]] || ! cmp -s "${CBT_TMP}/wasi_w" "${CBT_TMP}/wasi_n"; then
			wasiBad+=" [$* rc ${wrc}/${nrc}]"
		fi
		return 0
	}
	wasi_case /dev/null --from hex --to 10 ff
	wasi_case /dev/null --to 64emoji -- -62831853.0717958647692528676655
	wasi_case /dev/null --to 2048qntm 86434491232548995369
	wasi_case /dev/null --from 36 --to 10 --precision 40 zz.zz
	wasi_case /dev/null --from hex nope
	wasi_case /dev/null --bogus
	printf 'hi\nthere' >"${CBT_TMP}/wasi_text"
	wasi_case "${CBT_TMP}/wasi_text" --from keyboard --to 10 -
	(( ${#wasiBad} == 0 && wasiN == 7 )) && _pass ddypc "WASI command matches the native one (${wasiN} cases)" || _fail ddypc "WASI command matches the native one" "differs:${wasiBad}"

	wasiBad=""; wasiN=0
	head -c 30000 /dev/urandom >"${CBT_TMP}/wasi_raw"
	for wb in 64rfc 91hk 32768qntm; do
		wasi_case "${CBT_TMP}/wasi_raw" --binary --to "$wb"
		cp "${CBT_TMP}/wasi_n" "${CBT_TMP}/wasi_enc"
		wasi_case "${CBT_TMP}/wasi_enc" --binary --from "$wb" --to bytes
		cmp -s "${CBT_TMP}/wasi_w" "${CBT_TMP}/wasi_raw" || wasiBad+=" [${wb} round trip]"
	done
	(( ${#wasiBad} == 0 )) && _pass ddypd "WASI command streams binary both ways (${wasiN} cases)" || _fail ddypd "WASI command streams binary both ways" "differs:${wasiBad}"
fi


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Browser module: the js/wasm build's own tests, run under node
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Go's wasm runner hands node the whole environment, and node refuses one
## over about 8K. So the tests get a short one, with the job counts cicd set,
## less GOMAXPROCS: the wasm program gets it too, and dies over 1 (newosproc).
## Each prints its own line and ID.
section "Browser module"
goRoot="$(go env GOROOT 2>/dev/null || true)"
wasmExec="${goRoot}/lib/wasm/go_js_wasm_exec"
[[ -x "$wasmExec" ]] || wasmExec="${goRoot}/misc/wasm/go_js_wasm_exec"
if ! command -v node >/dev/null 2>&1 || [[ ! -x "$wasmExec" ]]; then
	_warn "ddg7e ddg7c ddg7d ddj92" "browser module tests skipped: needs node and Go's go_js_wasm_exec"
else
	bwrc=0; bwJobs=()
	for bwVar in GOFLAGS GO19CONCURRENTCOMPILATION; do [[ -z "${!bwVar:-}" ]] || bwJobs+=("${bwVar}=${!bwVar}"); done
	(cd "${meDir}/../lib" && env -i PATH="$PATH" HOME="$HOME" GOCACHE="$(go env GOCACHE)" GOMODCACHE="$(go env GOMODCACHE)" "${bwJobs[@]}" \
		GOOS=js GOARCH=wasm go test -json -count=1 -exec "$wasmExec" ./wasm) 2>&1 | python3 "${meDir}/utility/test-ids.py" report || bwrc=$?
	((bwrc == 0)) && _pass ddg7e "browser module tests" || _fail ddg7e "browser module tests" "exit ${bwrc}, see the lines above"
fi


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Frontend parity: the Go module, the reactor and the browser module against the command
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Conversion behavior lives in the library, but each frontend has its own
## resolve-and-call plumbing, so the same requests run through all three: the
## command, the module natively (utility/module-driver), and the reactor
## (reactor-host --batch), and the answers must agree byte for byte. Every
## listed base, compat included, gets an integer both directions plus a signed
## fractional value; a base that can't represent one must refuse it in all
## three places, so agreement covers the error cases too. The compat and
## interop suites stay on the command alone on purpose: parity here extends
## what they establish to the other frontends transitively. The browser
## module joins at the end, and is held to the reactor's error codes as well.
section "Frontend parity"
MODDRV_DIR="${meDir}/utility/module-driver"
MODDRV="${CBT_TMP}/module-driver"
RHOST="${CBT_TMP}/reactor-host"
if ! go env GOVERSION >/dev/null 2>&1; then
	_warn "daqpm daqpn daqpp daqpq ddj94 ddj93" "frontend parity skipped: needs a Go toolchain"
elif ! (cd "${MODDRV_DIR}" && go build -o "${MODDRV}" .) >"${CBT_ERR}" 2>&1; then
	_fail daqpm "module driver build" "$(tail -2 "${CBT_ERR}")"
else
	preq="${CBT_TMP}/parity_req"; pcli="${CBT_TMP}/parity_cli"; pout="${CBT_TMP}/parity_out"
	: >"$preq"; : >"$pcli"
	pn=0
	## parity_case FROM TO PRECISION VALUE: append the request in the driver
	## protocol, run the command on it, and append the command's answer. The
	## command's trailing newline is stripped by the head; values travel as hex
	## so digits carrying tabs or newlines (the keyboard base) survive intact.
	## --config /dev/null pins the command to the built-in bases: the module
	## and the reactor load no config, so the sandbox's worked example
	## (10emoji) exists only on the command's side. Config loading has its own
	## checks above.
	parity_case() {
		local from="$1" to="$2" prec="$3" val="$4" rc=0 hexv hexo
		hexv="$(printf '%s' "$val" | xxd -p | tr -d '\n')"
		printf '%s\t%s\t%s\t%s\n' "$from" "$to" "$prec" "$hexv" >>"$preq"
		local args=(--config /dev/null --from "$from" --to "$to")
		((prec >= 0)) && args+=(--precision "$prec")
		"${TIMEOUT[@]}" "${EXE}" "${args[@]}" -- "$val" >"${CBT_OUT}" 2>/dev/null || rc=$?
		if ((rc == 0)); then
			hexo="$(head -c -1 "${CBT_OUT}" | xxd -p | tr -d '\n')"
			printf 'ok\t%s\n' "$hexo" >>"$pcli"
		else
			printf 'err\n' >>"$pcli"
		fi
		pn=$((pn + 1))
	}
	declare -a PARITY_BASES=()
	while read -r pidx pname _; do
		[[ "$pidx" =~ ^[0-9]+$ ]] || continue
		[[ "$pname" == "bytes" ]] && continue
		PARITY_BASES+=("$pname")
	done < <("${EXE}" --config /dev/null --list --list-compat 2>/dev/null)
	(( ${#PARITY_BASES[@]} >= 30 )) && _pass daqpn "parity scrape found bases (${#PARITY_BASES[@]})" || _fail daqpn "parity scrape found bases" "only ${#PARITY_BASES[@]} scraped (--list format changed?)"
	for pname in "${PARITY_BASES[@]}"; do
		parity_case 10 "$pname" -1 "12345678901234567890"
		if [[ "$(tail -1 "$pcli")" == ok* ]]; then
			pfwd="$(tail -1 "$pcli" | cut -f2 | xxd -r -p)"
			parity_case "$pname" 10 -1 "$pfwd"
		fi
		parity_case 10 "$pname" 8 "-255.755"
	done
	parity_case 10 16 -1 "."
	parity_case 10 16 -1 "-."
	if "${MODDRV}" <"$preq" >"$pout" 2>"${CBT_ERR}"; then
		cmp -s "$pcli" "$pout" && _pass daqpm "module answers match the command (${pn} cases)" || _fail daqpm "module answers match the command" "first diff: $(diff "$pcli" "$pout" | head -3 | tr '\n' ' ')"
	else
		_fail daqpm "module driver run" "$(tail -1 "${CBT_ERR}")"
	fi
	if [[ -x "$RHOST" && -s "$REACTOR_WASM" ]]; then
		if "$RHOST" --batch "$REACTOR_WASM" <"$preq" >"$pout" 2>"${CBT_ERR}"; then
			cmp -s "$pcli" "$pout" && _pass daqpp "reactor answers match the command (${pn} cases)" || _fail daqpp "reactor answers match the command" "first diff: $(diff "$pcli" "$pout" | head -3 | tr '\n' ' ')"
		else
			_fail daqpp "reactor batch run" "$(tail -1 "${CBT_ERR}")"
		fi
		## Stream parity: one raw payload through the command's pipe and the
		## reactor's push streams, both directions, over every raw-capable
		## base. Deliberately odd chunk sizes so digit groups straddle the
		## write boundaries; the length is a multiple of 4 so z85 is legal.
		psrc="${CBT_TMP}/parity_src"
		head -c 3332 /dev/urandom >"$psrc"
		for pname in "${RAW_BASES[@]}"; do
			sfail=""; rc1=0; rc2=0; rc3=0; rc4=0
			"${TIMEOUT[@]}" "${EXE}" -n --from bytes --to "$pname" <"$psrc" >"${CBT_TMP}/ps_cli" 2>/dev/null || rc1=$?
			"$RHOST" --stream "$REACTOR_WASM" bytes "$pname" 7 <"$psrc" >"${CBT_TMP}/ps_rea" 2>/dev/null || rc2=$?
			if ((rc1 == 0 && rc2 == 0)); then
				cmp -s "${CBT_TMP}/ps_cli" "${CBT_TMP}/ps_rea" || sfail="encode mismatch"
				"${TIMEOUT[@]}" "${EXE}" -n --from "$pname" --to bytes <"${CBT_TMP}/ps_cli" >"${CBT_TMP}/ps_dcli" 2>/dev/null || rc3=$?
				"$RHOST" --stream "$REACTOR_WASM" "$pname" bytes 11 <"${CBT_TMP}/ps_cli" >"${CBT_TMP}/ps_drea" 2>/dev/null || rc4=$?
				{ ((rc3 == 0 && rc4 == 0)) && cmp -s "${CBT_TMP}/ps_dcli" "${CBT_TMP}/ps_drea" && cmp -s "$psrc" "${CBT_TMP}/ps_drea"; } || sfail="${sfail:+$sfail, }decode mismatch rc=${rc3}/${rc4}"
			else
				sfail="encode rc=${rc1}/${rc2}"
			fi
			[[ -z "$sfail" ]] && _pass daqpq "stream parity via ${pname}" || _fail daqpq "stream parity via ${pname}" "$sfail"
		done
	else
		_warn "daqpp daqpq" "reactor parity skipped: reactor module or host not built"
	fi
	## Browser parity: the same requests through convertBase.convert(), the
	## call a page makes, under node. Its answers must match the command's, and
	## its answers and error codes the reactor's. A few failures the reactor can
	## also be given are added, so each code they reach is compared. Codes 3
	## and 4 need a symbol spec, which the reactor doesn't take; the browser
	## module's own tests (ddj92) cover those.
	BROWSER_WASM="${CBT_TMP}/convert-base.wasm"
	wasmExecJs="${goRoot}/lib/wasm/wasm_exec.js"
	[[ -f "$wasmExecJs" ]] || wasmExecJs="${goRoot}/misc/wasm/wasm_exec.js"
	if ! command -v node >/dev/null 2>&1 || [[ ! -f "$wasmExecJs" ]]; then
		_warn "ddj94 ddj93" "browser parity skipped: needs node and Go's wasm_exec.js"
	elif ! (cd "${meDir}/../lib" && GOOS=js GOARCH=wasm go build -trimpath -o "${BROWSER_WASM}" ./wasm) >"${CBT_ERR}" 2>&1; then
		_fail ddj94 "browser module build" "$(tail -2 "${CBT_ERR}")"
	else
		pcreq="${CBT_TMP}/parity_creq"; pbro="${CBT_TMP}/parity_bro"; prea="${CBT_TMP}/parity_rea"
		cp "$preq" "$pcreq"
		for pcase in "hexx|16|-1|1" "10|hexx|-1|1" "10|38hostname|-1|-5" "10|16|-1|12z" "10|16|-1|" "10|16|100001|1" "|16|-1|1"; do
			IFS='|' read -r pfrom pto pprec pval <<<"$pcase"
			printf '%s\t%s\t%s\t%s\n' "$pfrom" "$pto" "$pprec" "$(printf '%s' "$pval" | xxd -p | tr -d '\n')" >>"$pcreq"
		done
		if ! node "${meDir}/utility/browser-driver.js" "$wasmExecJs" "${BROWSER_WASM}" <"$pcreq" >"$pbro" 2>"${CBT_ERR}"; then
			_fail ddj94 "browser driver run" "$(tail -1 "${CBT_ERR}")"
		else
			## The command gives no code, so the browser's are dropped for this one.
			head -n "$pn" "$pbro" | sed -E 's/^err\t.*$/err/' | cmp -s "$pcli" - && _pass ddj94 "browser answers match the command (${pn} cases)" || _fail ddj94 "browser answers match the command" "first diff: $(head -n "$pn" "$pbro" | sed -E 's/^err\t.*$/err/' | diff "$pcli" - | head -3 | tr '\n' ' ')"
			if [[ ! -x "$RHOST" || ! -s "$REACTOR_WASM" ]]; then
				_warn "ddj93" "browser error code parity skipped: reactor module or host not built"
			elif ! "$RHOST" --batch-codes "$REACTOR_WASM" <"$pcreq" >"$prea" 2>"${CBT_ERR}"; then
				_fail ddj93 "reactor batch-codes run" "$(tail -1 "${CBT_ERR}")"
			else
				## A missing code kind means the added cases stopped reaching it,
				## and the comparison would pass without looking at it.
				pkinds="$(awk -F'\t' '$1 == "err" { print $2 }' "$prea" | sort -un | tr '\n' ' ')"
				if ! cmp -s "$prea" "$pbro"; then
					_fail ddj93 "browser answers and error codes match the reactor" "first diff: $(diff "$prea" "$pbro" | head -3 | tr '\n' ' ')"
				elif [[ "$pkinds" != "1 2 5 6 " ]]; then
					_fail ddj93 "browser answers and error codes match the reactor" "codes reached: ${pkinds:-none}, want 1 2 5 6"
				else
					_pass ddj93 "browser answers and error codes match the reactor ($(wc -l <"$pcreq") cases, codes ${pkinds% })"
				fi
			fi
		fi
	fi
fi
fi  ## area wasm


if fArea release; then
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## The macOS universal binary is joined here, not by lipo, and there is no Mac
## to run it on. Its tests check the fat layout against hand-made slices and
## against the real command cross-built for both Macs.
section "macOS universal binary"
## Each Go test there prints its own line and ID. This check is the suite.
if ! go env GOVERSION >/dev/null 2>&1; then
	_warn "ddf3v ddf3w ddf3x ddf3y ddf3z ddf40" "macOS universal binary tests skipped: needs a Go toolchain"
else
	mfrc=0
	(cd "${meDir}/utility/macho-fat" && go test -json -count=1 .) 2>&1 | python3 "${meDir}/utility/test-ids.py" report || mfrc=$?
	((mfrc == 0)) && _pass ddf3v "macho-fat tests" || _fail ddf3v "macho-fat tests" "exit ${mfrc}, see the lines above"
fi


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Release notes. The downloads table is built from the asset names package.bash
## writes, so these fixtures use the same names. Every bare unix binary is a stub
## that answers --version, so the build line is checked on any host.
section "Release notes"
rnDir="${CBT_TMP}/rn"; rnDist="${rnDir}/dist"; mkdir -p "${rnDist}"
for rnName in checksums.txt convert-base-v2.wasm notes.txt \
	convert-base-v2_9.9.9~beta1_amd64.deb convert-base-v2_9.9.9~beta1_arm64.deb \
	convert-base-v2-9.9.9~beta1-1.x86_64.rpm convert-base-v2-9.9.9~beta1-1.aarch64.rpm \
	convert-base-v2-{linux,darwin,freebsd}-{x86_64,arm64}{,.tgz} convert-base-v2-darwin-universal{,.tgz} \
	convert-base-v2-windows-{x86_64,arm64}{.exe,.zip,-setup.exe} convert-base-v2-9.9.9.beta1-freebsd-{x86_64,arm64}.pkg; do
	if [[ "${rnName}" =~ ^convert-base-v2-(linux|darwin|freebsd)-[a-z0-9_]+$ ]]; then
		printf '#!/bin/sh\necho "convert-base-v2 v9.9.9-beta1 build abcde"\n' >"${rnDist}/${rnName}"; chmod +x "${rnDist}/${rnName}"
	else
		: >"${rnDist}/${rnName}"
	fi
done
printf '%s\n' '## vNEXT - DATE' '' '## v9.9.9-beta1 - 2026-10-04' '' '### Added' '' '- Something new.' '' '## v9.9.8 - 2026-10-01' '' '- Older.' >"${rnDir}/changelog.md"
rnU="https://github.com/o/r/releases/download/v9.9.9-beta1"
rnWant="$(cat <<EOF
### Added

- Something new.

### Downloads

| OS | x86_64 | arm64 | Universal
| :--- | :--- | :--- | :---
| Linux | [binary](${rnU}/convert-base-v2-linux-x86_64), [.tgz](${rnU}/convert-base-v2-linux-x86_64.tgz), [.deb](${rnU}/convert-base-v2_9.9.9.beta1_amd64.deb), [.rpm](${rnU}/convert-base-v2-9.9.9.beta1-1.x86_64.rpm) | [binary](${rnU}/convert-base-v2-linux-arm64), [.tgz](${rnU}/convert-base-v2-linux-arm64.tgz), [.deb](${rnU}/convert-base-v2_9.9.9.beta1_arm64.deb), [.rpm](${rnU}/convert-base-v2-9.9.9.beta1-1.aarch64.rpm) |
| macOS | [binary](${rnU}/convert-base-v2-darwin-x86_64), [.tgz](${rnU}/convert-base-v2-darwin-x86_64.tgz) | [binary](${rnU}/convert-base-v2-darwin-arm64), [.tgz](${rnU}/convert-base-v2-darwin-arm64.tgz) | [binary](${rnU}/convert-base-v2-darwin-universal), [.tgz](${rnU}/convert-base-v2-darwin-universal.tgz)
| Windows | [.exe](${rnU}/convert-base-v2-windows-x86_64.exe), [.zip](${rnU}/convert-base-v2-windows-x86_64.zip), [installer](${rnU}/convert-base-v2-windows-x86_64-setup.exe) | [.exe](${rnU}/convert-base-v2-windows-arm64.exe), [.zip](${rnU}/convert-base-v2-windows-arm64.zip), [installer](${rnU}/convert-base-v2-windows-arm64-setup.exe) |
| FreeBSD | [binary](${rnU}/convert-base-v2-freebsd-x86_64), [.tgz](${rnU}/convert-base-v2-freebsd-x86_64.tgz), [.pkg](${rnU}/convert-base-v2-9.9.9.beta1-freebsd-x86_64.pkg) | [binary](${rnU}/convert-base-v2-freebsd-arm64), [.tgz](${rnU}/convert-base-v2-freebsd-arm64.tgz), [.pkg](${rnU}/convert-base-v2-9.9.9.beta1-freebsd-arm64.pkg) |
| WebAssembly (WASI) |  |  | [.wasm](${rnU}/convert-base-v2.wasm)

Also: [notes.txt](${rnU}/notes.txt)

Checksums for every file: [checksums.txt](${rnU}/checksums.txt)

---

convert-base-v2 v9.9.9-beta1 build abcde
EOF
)"
rnrc=0; rnGot="$(bash "${meDir}/utility/release-notes.bash" --version v9.9.9-beta1 --dist "${rnDist}" --repo o/r --changelog "${rnDir}/changelog.md" 2>"${CBT_ERR}")" || rnrc=$?
{ ((rnrc == 0)) && [[ "${rnGot}" == "${rnWant}" ]]; } && _pass ddge1 "release notes: changelog, downloads table, build line" || _fail ddge1 "release notes: changelog, downloads table, build line" "rc=${rnrc} diff: $(diff <(printf '%s\n' "${rnWant}") <(printf '%s\n' "${rnGot}") || true)"
grep -qF "not a known asset, listed under the table: notes.txt" "${CBT_ERR}" && _pass ddge2 "release notes: unknown asset warning" || _fail ddge2 "release notes: unknown asset warning" "stderr=[$(<"${CBT_ERR}")]"
## A --no-arm run, and a build that says another version: only the column that
## has something, and no build line rather than a wrong one.
rnDist2="${rnDir}/dist2"; mkdir -p "${rnDist2}"
cp -p "${rnDist}"/convert-base-v2-linux-x86_64{,.tgz} "${rnDist}"/convert-base-v2-windows-x86_64.zip "${rnDist2}/"
rnGot="$(bash "${meDir}/utility/release-notes.bash" --version v9.9.9 --dist "${rnDist2}" --repo o/r --changelog "${rnDir}/changelog.md" 2>"${CBT_ERR}" || true)"
rnU="https://github.com/o/r/releases/download/v9.9.9"
rnWant="$(printf '%s\n' 'See changelog.md.' '' '### Downloads' '' '| OS | x86_64' '| :--- | :---' "| Linux | [binary](${rnU}/convert-base-v2-linux-x86_64), [.tgz](${rnU}/convert-base-v2-linux-x86_64.tgz)" "| Windows | [.zip](${rnU}/convert-base-v2-windows-x86_64.zip)")"
{ [[ "${rnGot}" == "${rnWant}" ]] && grep -qF "so the notes name no build number" "${CBT_ERR}"; } && _pass ddge3 "release notes: sparse table, no build line" || _fail ddge3 "release notes: sparse table, no build line" "got=[${rnGot}] stderr=[$(<"${CBT_ERR}")]"


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Release packaging, as a prerelease, twice. The second run has another umask
## and time zone and comes seconds later, so anything taken from the clock or
## the host shows up as a changed checksum.
section "Release packaging"
## --out is cleared only when a build made it. The go here always fails, so
## each run stops right after the clearing and builds nothing.
pgDir="${CBT_TMP}/pg"; pgBin="${pgDir}/bin"; pgMark=".convert-base-v2-dist"
mkdir -p "${pgBin}" "${pgDir}/theirs" "${pgDir}/empty"
printf '#!/bin/sh\nexit 1\n' >"${pgBin}/go"; chmod +x "${pgBin}/go"
echo keep >"${pgDir}/theirs/notes.txt"
## What a dir holds, for a failure message.
fNames(){ find "$1" -mindepth 1 -maxdepth 1 -printf '%f ' 2>&1 || true; }
fPgRun(){ PATH="${pgBin}:${PATH}" bash "${meDir}/utility/package.bash" --version v9.9.9 --build-epoch 1700000000 --out "$1" >/dev/null 2>"${CBT_ERR}"; }
pgrc=0; fPgRun "${pgDir}/theirs" || pgrc=$?
{ ((pgrc != 0)) && [[ -f "${pgDir}/theirs/notes.txt" ]] && grep -qF "no sign a build made them" "${CBT_ERR}"; } && _pass ddgk9 "package.bash: foreign --out kept" \
	|| _fail ddgk9 "package.bash: foreign --out kept" "rc=${pgrc} left: [$(fNames "${pgDir}/theirs")] err=[$(<"${CBT_ERR}")]"
fPgRun "${pgDir}/ours" || true
mkdir -p "${pgDir}/ours/sub"; echo old >"${pgDir}/ours/old.tgz"
fPgRun "${pgDir}/ours" || true
fPgRun "${pgDir}/empty" || true
{ [[ -f "${pgDir}/ours/${pgMark}" && -f "${pgDir}/empty/${pgMark}" && ! -e "${pgDir}/ours/old.tgz" && ! -e "${pgDir}/ours/sub" ]]; } && _pass ddgka "package.bash: own or empty --out" \
	|| _fail ddgka "package.bash: own or empty --out" "ours: [$(fNames "${pgDir}/ours")] empty: [$(fNames "${pgDir}/empty")]"
## make clean takes the same rule. BINARY is pointed away from lib/'s own build.
mkdir -p "${pgDir}/mc-theirs" "${pgDir}/mc-ours"; echo keep >"${pgDir}/mc-theirs/notes.txt"; : >"${pgDir}/mc-ours/${pgMark}"; : >"${pgDir}/mc-ours/old.tgz"
mcrc=0; make -s -C "${meDir}/../lib" clean BINARY="${pgDir}/no-binary" DIST="${pgDir}/mc-theirs" >/dev/null 2>&1 || mcrc=$?
make -s -C "${meDir}/../lib" clean BINARY="${pgDir}/no-binary" DIST="${pgDir}/mc-ours" >/dev/null 2>&1 || true
{ ((mcrc != 0)) && [[ -f "${pgDir}/mc-theirs/notes.txt" && ! -e "${pgDir}/mc-ours" ]]; } && _pass ddgkc "make clean: own dist only" \
	|| _fail ddgkc "make clean: own dist only" "rc=${mcrc} theirs: [$(fNames "${pgDir}/mc-theirs")] ours: [$(fNames "${pgDir}/mc-ours")]"
## The two full packaging runs take several seconds each, so --quick skips them.
if ((doQuick)); then
	_warn "ddge9 ddgkb de5ec de5ee ddgea ddgeb de57e de57f dee9w" "packaging rebuild checks skipped: --quick" asked
else
	pkDir="${CBT_TMP}/pk"; pkrc=0
	pkArgs=(--version v9.9.9-beta1 --build-epoch 1700000000)
	bash "${meDir}/utility/package.bash" "${pkArgs[@]}" --out "${pkDir}/a" >/dev/null 2>"${CBT_ERR}" || pkrc=$?
	## A stray GOAMD64 must not change the bytes either.
	( umask 077; TZ=Pacific/Kiritimati GOAMD64=v3 bash "${meDir}/utility/package.bash" "${pkArgs[@]}" --out "${pkDir}/b" >/dev/null 2>>"${CBT_ERR}" ) || pkrc=$?
	pkSums="${pkDir}/a/checksums.txt"
	if ((pkrc != 0)) || [[ ! -s "${pkSums}" ]]; then
		_fail ddge9 "release assets rebuild to the same bytes" "package.bash exit ${pkrc}: $(tail -5 "${CBT_ERR}")"
	else
		pkDiff="$(diff "${pkSums}" "${pkDir}/b/checksums.txt" | sed -n 's/^> [0-9a-f]* *//p' | tr '\n' ' ' || true)"
		[[ -z "${pkDiff}" ]] && _pass ddge9 "release assets rebuild to the same bytes" || _fail ddge9 "release assets rebuild to the same bytes" "differ: ${pkDiff}"
	fi
	## Plain x86-64, so a Core 2 Duo or a Phenom II can run them.
	pkLevels=""
	for pkBin in "${pkDir}"/b/convert-base-v2-{linux,freebsd,darwin}-x86_64 "${pkDir}/b/convert-base-v2-windows-x86_64.exe"; do
		pkLevels+="$(go version -m "${pkBin}" 2>/dev/null | sed -n 's/^[[:space:]]*build[[:space:]]*GOAMD64=//p' || true),"
	done
	[[ "${pkLevels}" == "v1,v1,v1,v1," ]] && _pass de5ec "x86_64 release builds target plain x86-64" \
		|| _fail de5ec "x86_64 release builds target plain x86-64" "GOAMD64 by linux,freebsd,darwin,windows: [${pkLevels}]"
	## And it runs on an emulated Penryn, the last Core 2 Duo, and a Phenom II.
	## A v2 build is the control, since Go refuses to start on either.
	if ! command -v qemu-x86_64 >/dev/null 2>&1; then
		_warn "de5ee" "old CPU check skipped: needs qemu-x86_64, from qemu-user"
	else
		pkV2="${pkDir}/convert-base-v2-v2"
		(cd "${meDir}/../lib" && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 GOAMD64=v2 go build -trimpath -o "${pkV2}" ./cmd/convert-base-v2) >"${CBT_ERR}" 2>&1 || true
		## Big enough for math/big, which picks its own code by CPU.
		pkNum="$(printf '9%.0s' {1..120})"
		pkWant="$("${pkDir}/b/convert-base-v2-linux-x86_64" "${pkNum}" 62 2>&1 || true)"
		pkCpus=""
		for pkModel in Penryn phenom; do
			pkGot="$("${TIMEOUT[@]}" qemu-x86_64 -cpu "${pkModel}" "${pkDir}/b/convert-base-v2-linux-x86_64" "${pkNum}" 62 2>&1 || true)"
			pkCtl=0; "${TIMEOUT[@]}" qemu-x86_64 -cpu "${pkModel}" "${pkV2}" 255 16 >/dev/null 2>&1 || pkCtl=$?
			pkCpus+="${pkModel}:$([[ -n "${pkWant}" && "${pkGot}" == "${pkWant}" ]] && echo same || echo "[${pkGot:0:80}]"):$((pkCtl != 0 && pkCtl != 124));"
		done
		[[ "${pkCpus}" == "Penryn:same:1;phenom:same:1;" && -x "${pkV2}" ]] && _pass de5ee "x86_64 release build runs on a Core 2 Duo and a Phenom II" \
			|| _fail de5ee "x86_64 release build runs on a Core 2 Duo and a Phenom II" "model:output:control-refused [${pkCpus}] v2 build: $([[ -x "${pkV2}" ]] && echo ok || head -c 300 "${CBT_ERR}")"
	fi
	## The mark stays out of checksums.txt, which lists what gets uploaded.
	{ [[ -s "${pkSums}" && -f "${pkDir}/a/${pgMark}" ]] && ! grep -qF -- "${pgMark}" "${pkSums}"; } && _pass ddgkb "dist mark is not a release asset" \
		|| _fail ddgkb "dist mark is not a release asset" "mark: $([[ -f "${pkDir}/a/${pgMark}" ]] && echo yes || echo no), sums: $(grep -cF -- "${pgMark}" "${pkSums}" 2>/dev/null || true)"
	## Explorer's icon and Details tab. The fixed version is four numbers, and a
	## beta is flagged prerelease (0x2) in the exe. The installer gets the same
	## icon and version, less the flag. The resource is gone from the source dir
	## after, so no later build picks up a stale one.
	pkWant=(icon_groups=1 "icon_sizes=16,32,48,64,128,256" fixed_file_version=9.9.9.0 fixed_product_version=9.9.9.0
		string.FileVersion=9.9.9-beta1 string.ProductVersion=9.9.9-beta1 "string.CompanyName=Jim Collier")
	## Prints what's missing, if anything. No ID marker in LegalCopyright, since Explorer shows it.
	fPeHas(){
		local file="$1" want got; shift
		got="$(python3 -I "${meDir}/utility/pe-resources.py" "${file}" 2>&1 || true)"
		for want in "$@"; do grep -qxF -- "${want}" <<<"${got}" || { printf 'missing [%s] in: %s' "${want}" "$(tr '\n' ' ' <<<"${got}")"; return 1; }; done
		grep -qE '^string\.LegalCopyright=Copyright © [0-9-]+ Jim Collier\.' <<<"${got}" || { printf 'LegalCopyright: [%s]' "$(grep -F LegalCopyright <<<"${got}" || true)"; return 1; }
	}
	if ! command -v goversioninfo >/dev/null 2>&1; then
		_warn "de57e de57f" "Windows resource checks skipped: goversioninfo not installed"
	else
		for pkExe in convert-base-v2-windows-x86_64.exe convert-base-v2-windows-arm64.exe; do
			pkWhy="$(fPeHas "${pkDir}/a/${pkExe}" "${pkWant[@]}" fixed_flags=0x2 string.OriginalFilename=convert-base-v2.exe)" \
				&& [[ -z "$(find "${meDir}/../lib/cmd/convert-base-v2" -name '*.syso')" ]] \
				&& _pass de57e "Windows exe icon and version: ${pkExe}" || _fail de57e "Windows exe icon and version: ${pkExe}" "${pkWhy:-a .syso was left in lib/cmd/convert-base-v2}"
		done
		if ! command -v makensis >/dev/null 2>&1; then
			_warn de57f "installer resource check skipped: makensis not installed"
		else
			for pkExe in convert-base-v2-windows-x86_64-setup.exe convert-base-v2-windows-arm64-setup.exe; do
				pkWhy="$(fPeHas "${pkDir}/a/${pkExe}" "${pkWant[@]}")" \
					&& _pass de57f "installer icon and version: ${pkExe}" || _fail de57f "installer icon and version: ${pkExe}" "${pkWhy}"
			done
		fi
	fi
	if ! command -v nfpm >/dev/null 2>&1; then
		_warn "ddgea ddgeb" "prerelease package checks skipped: nfpm not installed"
	elif [[ -s "${pkSums}" ]]; then
		## GitHub turns any character outside [A-Za-z0-9._-] into a dot on upload.
		pkBad="$(awk '{ sub(/^\*/, "", $2); if ($2 !~ /^[A-Za-z0-9._-]+$/) printf "%s ", $2 }' "${pkSums}")"
		pkCheck="$(cd "${pkDir}/a" && sha256sum -c --quiet checksums.txt 2>&1 || true)"
		pkDebs="$(find "${pkDir}/a" -maxdepth 1 -type f \( -name '*.deb' -o -name '*.rpm' \) | wc -l)"
		{ [[ -z "${pkBad}" && -z "${pkCheck}" ]] && ((pkDebs == 4)); } && _pass ddgea "prerelease asset names" \
			|| _fail ddgea "prerelease asset names" "renamed on upload: [${pkBad}] check: [${pkCheck}] packages: ${pkDebs}"
		## The version inside keeps the ~, so a beta sorts below its final.
		pkVers=""
		command -v dpkg-deb >/dev/null 2>&1 && pkVers+="$(dpkg-deb -f "${pkDir}"/a/*_amd64.deb Version 2>&1 || true) "
		command -v rpm >/dev/null 2>&1 && pkVers+="$(rpm -qp --qf '%{VERSION}' "${pkDir}"/a/*.x86_64.rpm 2>/dev/null || true) "
		if [[ -z "${pkVers}" ]]; then
			_warn ddgeb "package version check skipped: neither dpkg-deb nor rpm installed"
		else
			[[ "${pkVers}" =~ ^(9\.9\.9~beta1 )+$ ]] && _pass ddgeb "prerelease package version keeps its ~" || _fail ddgeb "prerelease package version keeps its ~" "got [${pkVers}]"
		fi
	fi
	## FreeBSD .pkg: the two manifests first, then each file at the absolute path
	## and with the checksum +MANIFEST gives it, and a version pkg can read.
	if ! command -v zstd >/dev/null 2>&1; then
		_warn dee9w "FreeBSD .pkg check skipped: zstd not installed"
	else
		pkWhy=""
		for pkArch in x86_64:amd64 arm64:aarch64; do
			pkFile="convert-base-v2-9.9.9.beta1-freebsd-${pkArch%%:*}.pkg"
			grep -qE "^[0-9a-f]{64}  ${pkFile//./\\.}\$" "${pkSums}" 2>/dev/null || { pkWhy+="${pkFile} not in checksums.txt; "; continue; }
			zstd -qdc "${pkDir}/a/${pkFile}" >"${pkDir}/fbsd.tar" 2>/dev/null || { pkWhy+="${pkFile} isn't zstd; "; continue; }
			pkWhy+="$(python3 -I - "${pkDir}/fbsd.tar" "FreeBSD:*:${pkArch#*:}" <<-'EOF'
				import hashlib, json, sys, tarfile
				t = tarfile.open(sys.argv[1]); names = t.getnames()
				m = json.load(t.extractfile("+MANIFEST")); c = json.load(t.extractfile("+COMPACT_MANIFEST"))
				bad = []
				if names[:2] != ["+COMPACT_MANIFEST", "+MANIFEST"]: bad.append(f"order {names[:2]}")
				if sorted(names[2:]) != sorted(m.get("files", {})): bad.append(f"files {names[2:]}")
				for n in names[2:]:
				    f = t.extractfile(n)
				    if f is None or m["files"].get(n, {}).get("sum") != "1$" + hashlib.sha256(f.read()).hexdigest(): bad.append(f"sum {n}")
				if (m["version"], m["abi"], m["name"]) != ("9.9.9.beta1", sys.argv[2], "convert-base-v2"): bad.append(f"meta {m['version']} {m['abi']}")
				if "files" in c or {k: v for k, v in m.items() if k != "files"} != c: bad.append("compact manifest")
				if "/usr/local/bin/convert-base-v2" not in names: bad.append("no binary")
				print("; ".join(bad) + ("; " if bad else ""), end="")
			EOF
			)" || pkWhy+="${pkFile} unreadable; "
		done
		[[ -z "${pkWhy}" ]] && _pass dee9w "FreeBSD .pkg per arch, manifests first, sums match" || _fail dee9w "FreeBSD .pkg per arch, manifests first, sums match" "${pkWhy}"
	fi
fi


## The setup .exe keeps a long machine PATH, adds its folder once, and its
## uninstaller takes the folder out again (2026102519371715). About 40 s of
## Wine, and the image has no Wine, so a container run asks for the skip.
if ((doQuick)); then
	_warn defkt "setup PATH check skipped: --quick" asked
elif ! command -v wine >/dev/null 2>&1 || ! command -v makensis >/dev/null 2>&1; then
	if [[ "${CICD_IN_CONTAINER:-0}" == "1" ]]; then _warn defkt "setup PATH check skipped: no Wine in the image" asked
	else _warn defkt "setup PATH check skipped: wine or makensis not installed"; fi
else
	wpDir="${CBT_TMP}/wp"; mkdir -p "${wpDir}"; wprc=0
	wpOut="$(bash "${meDir}/utility/wine-setup-path.bash" "${wpDir}" 2>&1)" || wprc=$?
	((wprc == 0)) && _pass defkt "setup .exe keeps a long machine PATH, and uninstall takes its folder out" \
		|| _fail defkt "setup .exe keeps a long machine PATH, and uninstall takes its folder out" "rc=${wprc}: $(tr '\n' ' ' <<<"${wpOut}")"
	fSafeRmUnder "${CBT_TMP}" "${wpDir}" >/dev/null || true
fi

## Where every packager should be installed, a missing one stops the run before
## the cross builds, not a minute in.
pnDir="${CBT_TMP}/pn"; mkdir -p "${pnDir}/bin"; ln -s "$(command -v dirname)" "${pnDir}/bin/dirname"
pnrc=0; pnOut="$(CICD_NO_SKIP=1 PATH="${pnDir}/bin" "${BASH}" "${meDir}/utility/package.bash" --out "${pnDir}/out" 2>&1)" || pnrc=$?
{ ((pnrc == 1)) && [[ "${pnOut}" == *"ERROR: nfpm missing"* && ! -e "${pnDir}/out" ]]; } && _pass ddrpp "package.bash missing nfpm, NO_SKIP" \
	|| _fail ddrpp "package.bash missing nfpm, NO_SKIP" "rc=${pnrc} out=[${pnOut}]"


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Release and helper scripts. A failed lookup prints the script's own message
## instead of ending it at exit 1, and a pipeline still works when the tool in
## front writes more than a pipe holds. Fake tools stand in for the real ones.
section "Release and helper scripts"
crDir="${CBT_TMP}/cr"
mkdir -p "${crDir}/repo/lib/cmd/convert-base-v2" "${crDir}/norepo/lib/cmd/convert-base-v2" "${crDir}/nofile"
for crRoot in repo norepo; do
	printf 'package main\n\nvar version = "v9.9.9"\n' >"${crDir}/${crRoot}/lib/cmd/convert-base-v2/main.go"
	printf '# x\n\nNo badge here.\n' >"${crDir}/${crRoot}/README.md"
done
git -C "${crDir}/repo" init -q >/dev/null 2>&1 || true
for crCase in "nofile|no 'var version'" "norepo|could not list the tags" "repo|no Lifecycle badge found"; do
	crRoot="${crCase%%|*}"; crWant="${crCase#*|}"; crrc=0
	bash "${meDir}/utility/check-release.bash" --repo "${crDir}/${crRoot}" >/dev/null 2>"${CBT_ERR}" || crrc=$?
	{ ((crrc == 1)) && grep -qF -- "${crWant}" "${CBT_ERR}"; } && _pass ddgkd "check-release says why: ${crWant}" \
		|| _fail ddgkd "check-release says why: ${crWant}" "rc=${crrc} err=[$(<"${CBT_ERR}")]"
done

inDir="${CBT_TMP}/in"; mkdir -p "${inDir}/bin" "${inDir}/home"
cat >"${inDir}/bin/curl" <<'EOF'
#!/bin/sh
out=""; url=""
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; -*) shift ;; *) url="$1"; shift ;; esac; done
case "$url" in
	*api.github.com*) cat "$FAKE_RELEASE" ;;
	*/checksums.txt) echo "0000  convert-base-v2-other" >"$out" ;;
	*) echo bin >"$out" ;;
esac
EOF
chmod +x "${inDir}/bin/curl"
## The API lists releases one field per line, as GitHub serves it.
fInList(){ local t; printf '[\n'; for t in "$@"; do printf '  {\n    "tag_name": "%s",\n    "draft": %s,\n    "prerelease": %s\n  },\n' "${t%%:*}" "$( [[ "${t}" == *:draft ]] && echo true || echo false)" "$( [[ "${t}" == *:pre* ]] && echo true || echo false)"; done; printf ']\n'; }
fInRun(){ inrc=0; HOME="${inDir}/home" FAKE_RELEASE="${inDir}/release.json" PATH="${inDir}/bin:${PATH}" bash "${meDir}/../install.bash" "$@" </dev/null >"${CBT_OUT}" 2>"${CBT_ERR}" || inrc=$?; inOut="$(<"${CBT_OUT}")"; }
for inCase in '{"message": "Not Found"}|'"couldn't determine the stable release tag" 'v9.9.9|no checksum for convert-base-v2-'; do
	if [[ "${inCase}" == v* ]]; then fInList "${inCase%%|*}" >"${inDir}/release.json"; else printf '%s\n' "${inCase%%|*}" >"${inDir}/release.json"; fi
	inWant="${inCase#*|}"; fInRun -y
	{ ((inrc == 1)) && grep -qF -- "${inWant}" "${CBT_ERR}"; } && _pass ddgke "install.bash says why: ${inWant}" \
		|| _fail ddgke "install.bash says why: ${inWant}" "rc=${inrc} err=[$(<"${CBT_ERR}")]"
done
## Newest by version, not by listing order: a pre-release sorts below its
## final, beta10 above beta9, and a draft never counts.
fInList v3.0.0 v3.1.0-beta2:pre v99.0.0:draft v3.1.0-beta10:pre v3.1.0-beta9:pre v2.0.0 v3.0.1-rc1:pre >"${inDir}/release.json"
fInRun -y; inStable="${inOut}"
fInRun -y --release=dev; inDev="${inOut}"
fInRun -y --release dev; inDev2="${inOut}"
{ [[ "${inStable}" == *"Release: v3.0.0 (stable)"* && "${inDev}" == *"Release: v3.1.0-beta10 (dev)"* && "${inDev2}" == *"Release: v3.1.0-beta10 (dev)"* ]]; } && _pass ddydt "install.bash picks newest version" \
	|| _fail ddydt "install.bash picks newest version" "stable=[${inStable}] dev=[${inDev}]"
## No stable release yet: stable takes the newest pre-release, and says so.
fInList v1.0.0-rc2:pre v1.0.0-rc10:pre >"${inDir}/release.json"
fInRun -y
{ [[ "${inOut}" == *"No stable release yet"* && "${inOut}" == *"Release: v1.0.0-rc10 (stable)"* ]]; } && _pass ddydv "install.bash, pre-releases only" \
	|| _fail ddydv "install.bash, pre-releases only" "rc=${inrc} out=[${inOut}]"
## --version, no --arch, and a closed stdin at the prompt is a no.
inOk=""
fInRun --version; [[ "${inrc}" == 0 && "${inOut}" =~ ^convert-base-v2\ installer\ v[0-9]+\.[0-9]+\.[0-9]+$ ]] && inOk+="version "
fInRun --arch x86_64; [[ "${inrc}" == 1 ]] && grep -qF 'unknown option: --arch' "${CBT_ERR}" && inOk+="arch "
fInRun; [[ "${inrc}" == 1 && "${inOut}" == *"aborted; nothing was touched"* && ! -e "${inDir}/home/.local/bin/convert-base-v2" ]] && inOk+="prompt"
[[ "${inOk}" == "version arch prompt" ]] && _pass ddydw "install.bash options" \
	|| _fail ddydw "install.bash options" "passed=[${inOk}] last rc=${inrc} out=[${inOut}]"
## Already current, read from the installed build's --version, with the name in
## front as now, or without it as before 3.0.1.
fInList v3.0.0 >"${inDir}/release.json"; mkdir -p "${inDir}/home/.local/bin"
for inLine in "convert-base-v2 v3.0.0 build abcde" "convert-base-v2 v3.0.0\nCopyright" "v3.0.0 build abcde" "v3.0.0"; do
	printf '#!/bin/sh\nprintf "%s\\n"\n' "${inLine}" >"${inDir}/home/.local/bin/convert-base-v2"; chmod +x "${inDir}/home/.local/bin/convert-base-v2"
	fInRun -y
	{ ((inrc == 0)) && [[ "${inOut}" == *"is already v3.0.0; nothing to do"* ]]; } && _pass ddys7 "install.bash sees it's current: ${inLine}" \
		|| _fail ddys7 "install.bash sees it's current: ${inLine}" "rc=${inrc} out=[${inOut}]"
done
rm -f "${inDir}/home/.local/bin/convert-base-v2"

## PowerShell files stay ASCII. The one-liner reads install.ps1 through irm,
## which keeps a byte-order mark, and the parse then fails. With no mark,
## Windows PowerShell 5.1 reads anything else in the ANSI code page.
psFiles="$(git -C "${meDir}/.." ls-files -- '*.ps1' '*.psm1' '*.psd1' 2>/dev/null || true)"; psBad=""
while IFS= read -r psF; do
	[[ -n "${psF}" && -f "${meDir}/../${psF}" ]] || continue
	[[ -z "$(LC_ALL=C tr -d '\000-\177' <"${meDir}/../${psF}" | head -c1)" ]] || psBad+="${psF} "
done <<<"${psFiles}"
{ [[ -z "${psBad}" ]] && grep -qx 'install.ps1' <<<"${psFiles}"; } && _pass de582 "PowerShell files are ASCII" \
	|| _fail de582 "PowerShell files are ASCII" "non-ASCII: [${psBad}] tracked: [$(tr '\n' ' ' <<<"${psFiles}")]"

## install.ps1 gets the same checks, plus a real install from a release with a
## real checksums.txt, a tampered one, a read-only folder, and the prompt. The
## two web cmdlets are stood in for by functions defined before it runs. Most
## runs use the README's one-liner form, where an exit would close the caller's
## shell. A file run is what gives an exit code.
psIds="de583 de584 de585 de586 de587 de588 de589 de58a de58b de58c"
if ! command -v pwsh >/dev/null 2>&1; then
	_warn "${psIds}" "install.ps1 checks skipped: pwsh not installed"
else
	psDir="${CBT_TMP}/ps"; psFix="${psDir}/fix"; psHome="${psDir}/home"; psBin="${psDir}/home/.local/bin/convert-base-v2"
	mkdir -p "${psFix}/dist" "${psHome}" "${psDir}/tmp"
	psRaw="$(CBV_PS1="${meDir}/../install.ps1" pwsh -NoProfile -NonInteractive -Command '$t = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($env:CBV_PS1)); $e = $null; $null = [System.Management.Automation.Language.Parser]::ParseInput($t, [ref]$null, [ref]$e); $e.Count' 2>&1 </dev/null)" || true
	[[ "${psRaw}" == 0 ]] && _pass de583 "install.ps1 parses from its raw bytes" || _fail de583 "install.ps1 parses from its raw bytes" "errors=[${psRaw}]"
	cat >"${psDir}/run.ps1" <<'EOF'
function Invoke-RestMethod {
	[CmdletBinding()]
	param([string]$Uri, [switch]$UseBasicParsing)
	Add-Content -LiteralPath (Join-Path -Path $env:CBV_FIX -ChildPath 'urls.log') -Value $Uri
	$json = Join-Path -Path $env:CBV_FIX -ChildPath 'release.json'
	if (-not (Test-Path -LiteralPath $json)) { throw 'No such host is known.' }
	Get-Content -Raw -LiteralPath $json | ConvertFrom-Json
}
function Invoke-WebRequest {
	[CmdletBinding()]
	param([string]$Uri, [string]$OutFile, [switch]$UseBasicParsing)
	Add-Content -LiteralPath (Join-Path -Path $env:CBV_FIX -ChildPath 'urls.log') -Value $Uri
	$src = Join-Path -Path (Join-Path -Path $env:CBV_FIX -ChildPath 'dist') -ChildPath ($Uri -replace '^.*/', '')
	if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw 'Response status code does not indicate success: 404 (Not Found).' }
	Copy-Item -LiteralPath $src -Destination $OutFile
}
$mode = $args[0]
$rest = @(if ($args.Count -gt 1) { $args[1..($args.Count - 1)] })
if ($mode -eq 'file') {
	& $env:CBV_PS1 @rest
	exit $LASTEXITCODE
}
& ([scriptblock]::Create([IO.File]::ReadAllText($env:CBV_PS1))) @rest
## Strict mode left on would throw at the unset variable.
"caller still here, EAP=$ErrorActionPreference, unset=$($null -eq $notSetAnywhere)"
EOF
	psOs="$(uname -s | tr '[:upper:]' '[:lower:]')"; psArch="$(uname -m)"
	case "${psArch}" in amd64) psArch=x86_64 ;; aarch64) psArch=arm64 ;; esac
	psAsset="convert-base-v2-${psOs}-${psArch}"
	## The release the packaging checks made, when they ran, so the asset asked
	## for has a name package.bash writes. Otherwise a stub that answers
	## --version the same way, with an archive whose name starts with the
	## asset's listed first in checksums.txt.
	if [[ -s "${pkDir:-}/a/checksums.txt" && -f "${pkDir:-}/a/${psAsset}" ]]; then
		cp "${pkDir}/a/${psAsset}" "${pkDir}/a/checksums.txt" "${psFix}/dist/"; psFrom="packaged"
	else
		printf '#!/bin/sh\necho "convert-base-v2 v9.9.9-beta1 build abcde"\n' >"${psFix}/dist/${psAsset}"; echo decoy >"${psFix}/dist/${psAsset}.tgz"
		(cd "${psFix}/dist" && sha256sum "${psAsset}.tgz" "${psAsset}" >checksums.txt); psFrom="stub"
	fi
	chmod +x "${psFix}/dist/${psAsset}"; cp "${psFix}/dist/checksums.txt" "${psDir}/checksums.good"
	psVerLine="$("${psFix}/dist/${psAsset}" --version 2>/dev/null || true)"; psVerLine="${psVerLine%%$'\n'*}"; psTag="${psVerLine#convert-base-v2 }"; psTag="${psTag%% *}"
	## fPsRun STDIN MODE ARGS...: block is the one-liner form, file runs the file.
	fPsRun(){
		local psIn="$1"; shift; psRc=0
		printf '%s' "${psIn}" >"${psDir}/stdin"; : >"${psFix}/urls.log"
		env -u DISPLAY NO_COLOR=1 HOME="${psHome}" TMPDIR="${psDir}/tmp" CBV_FIX="${psFix}" CBV_PS1="${meDir}/../install.ps1" \
			"${TIMEOUT[@]}" pwsh -NoProfile -File "${psDir}/run.ps1" "$@" <"${psDir}/stdin" >"${CBT_OUT}" 2>"${CBT_ERR}" || psRc=$?
		psOut="$(<"${CBT_OUT}")"; psErr="$(<"${CBT_ERR}")"
	}
	fPsTail(){ printf 'rc=%s out=[%s] err=[%s]' "${psRc}" "$(tail -4 <<<"${psOut}")" "$(head -c 400 <<<"${psErr}")"; }
	## Nothing written, nothing left in the temp dir, and only the lookup fetched.
	fPsUntouched(){ [[ ! -e "${psBin}" && ! -e "${psHome}/.local/bin/.convert-base-v2.new" && -z "$(ls -A "${psDir}/tmp")" ]] && [[ "$(<"${psFix}/urls.log")" == *"/releases?per_page=100" ]]; }

	psOk=""
	fPsRun "" file -Version; [[ "${psRc}" == 0 && "${psOut}" =~ ^convert-base-v2\ installer\ v[0-9]+\.[0-9]+\.[0-9]+$ ]] && psOk+="version "
	fPsRun "" block -Help; [[ "${psRc}" == 0 && "${psOut}" == *"-Release stable|dev"* && "${psOut}" == *"-Target user|system"* ]] && psOk+="help "
	fPsRun "" file -Arch x86_64; grep -qF "'Arch'" "${CBT_ERR}" && [[ ! -s "${psFix}/urls.log" ]] && psOk+="arch"
	[[ "${psOk}" == "version help arch" ]] && _pass de584 "install.ps1 options" || _fail de584 "install.ps1 options" "passed=[${psOk}] $(fPsTail)"

	fInList v3.0.0 v3.1.0-beta2:pre v99.0.0:draft v3.1.0-beta10:pre v3.1.0-beta9:pre v2.0.0 v3.0.1-rc1:pre >"${psFix}/release.json"
	fPsRun n block; psStable="${psOut}"
	fPsRun n block -Release dev
	{ [[ "${psStable}" == *"Release: v3.0.0 (stable)"* && "${psOut}" == *"Release: v3.1.0-beta10 (dev)"* ]]; } && _pass de585 "install.ps1 picks newest version" \
		|| _fail de585 "install.ps1 picks newest version" "stable=[${psStable}] dev=[${psOut}]"
	fInList v1.0.0-rc2:pre v1.0.0-rc10:pre >"${psFix}/release.json"
	fPsRun n block
	{ [[ "${psOut}" == *"No stable release yet"* && "${psOut}" == *"Release: v1.0.0-rc10 (stable)"* ]]; } && _pass de586 "install.ps1, pre-releases only" \
		|| _fail de586 "install.ps1, pre-releases only" "$(fPsTail)"

	## A real install, in the one-liner form. The shell that ran it keeps its
	## preferences, has no strict mode, and is still there afterward.
	fInList "${psTag}" >"${psFix}/release.json"
	fPsRun "" block -Yes
	psUrls="$(tr '\n' ' ' <"${psFix}/urls.log")"; psU="https://github.com/jim-collier/convert-base-v2/releases/download/${psTag}"
	{ ((psRc == 0)) && [[ -n "${psTag}" && -x "${psBin}" && "$("${psBin}" --version 2>&1 | head -n 1)" == "${psVerLine}" && "${psOut}" == *"[ Installed: ${psVerLine} ]"* ]] \
		&& [[ "${psUrls}" == *"/releases?per_page=100 ${psU}/${psAsset} ${psU}/checksums.txt " && "${psOut}" == *"caller still here, EAP=Continue, unset=True"* ]] \
		&& [[ ! -e "${psHome}/.local/bin/.convert-base-v2.new" && -z "$(ls -A "${psDir}/tmp")" ]]; } && _pass de587 "install.ps1 installs, ${psFrom} release" \
		|| _fail de587 "install.ps1 installs, ${psFrom} release" "tag=[${psTag}] urls=[${psUrls}] $(fPsTail)"
	mkdir -p "${psHome}/.local/bin"
	for psLine in "convert-base-v2 ${psTag} build abcde" "convert-base-v2 ${psTag}\nCopyright" "${psTag} build abcde" "${psTag}"; do
		printf '#!/bin/sh\nprintf "%s\\n"\n' "${psLine}" >"${psBin}"; chmod +x "${psBin}"
		fPsRun "" file -Yes
		{ ((psRc == 0)) && [[ "${psOut}" == *"is already ${psTag}; nothing to do"* ]]; } && _pass de588 "install.ps1 sees it's current: ${psLine}" \
			|| _fail de588 "install.ps1 sees it's current: ${psLine}" "$(fPsTail)"
	done
	rm -f "${psBin}"

	## One changed digit in the asset's checksum.
	awk -v a="${psAsset}" '$2 == a { $1 = (substr($1, 1, 1) == "0" ? "1" : "0") substr($1, 2); print $1 "  " $2; next } { print }' "${psDir}/checksums.good" >"${psFix}/dist/checksums.txt"
	fPsRun "" file -Yes
	{ ((psRc == 1)) && [[ "${psErr}" == *"checksum mismatch"* && ! -e "${psBin}" && ! -e "${psHome}/.local/bin/.convert-base-v2.new" && -z "$(ls -A "${psDir}/tmp")" ]]; } && _pass de589 "install.ps1 refuses a tampered checksum" \
		|| _fail de589 "install.ps1 refuses a tampered checksum" "$(fPsTail)"
	cp "${psDir}/checksums.good" "${psFix}/dist/checksums.txt"; rm -f "${psBin}"

	## Refused before any download, with the folder named.
	mkdir -p "${psHome}/.local/bin"; chmod 555 "${psHome}/.local/bin"
	fPsRun "" file -Yes
	chmod 755 "${psHome}/.local/bin"; rm -f "${psBin}"
	{ ((psRc == 1)) && [[ "${psErr}" == *"can't write to ${psHome}/.local/bin - permission denied"* ]] && fPsUntouched; } && _pass de58a "install.ps1, read-only folder" \
		|| _fail de58a "install.ps1, read-only folder" "urls=[$(tr '\n' ' ' <"${psFix}/urls.log")] $(fPsTail)"

	## No, a closed stdin, then yes.
	psOk=""
	fPsRun $'n\n' file; { ((psRc == 1)) && [[ "${psOut}" == *"aborted; nothing was touched"* ]] && fPsUntouched; } && psOk+="no "
	fPsRun "" file; { ((psRc == 1)) && [[ "${psOut}" == *"aborted; nothing was touched"* ]] && fPsUntouched; } && psOk+="closed "
	fPsRun $'y\n' file; { ((psRc == 0)) && [[ -x "${psBin}" ]]; } && psOk+="yes"
	[[ "${psOk}" == "no closed yes" ]] && _pass de58b "install.ps1 prompt" || _fail de58b "install.ps1 prompt" "passed=[${psOk}] $(fPsTail)"
	rm -f "${psBin}"

	for psCase in "offline|couldn't reach the GitHub API" "notfound|couldn't determine the stable release tag" "nosum|no checksum for ${psAsset} in checksums.txt"; do
		case "${psCase%%|*}" in
			offline) rm -f "${psFix}/release.json" ;;
			notfound) printf '%s\n' '{"message": "Not Found"}' >"${psFix}/release.json" ;;
			nosum) fInList "${psTag}" >"${psFix}/release.json"; grep -v " ${psAsset}\$" "${psDir}/checksums.good" >"${psFix}/dist/checksums.txt" || true ;;
		esac
		fPsRun "" file -Yes
		{ ((psRc == 1)) && [[ "${psErr}" == *"${psCase#*|}"* && ! -e "${psBin}" ]]; } && _pass de58c "install.ps1 says why: ${psCase#*|}" \
			|| _fail de58c "install.ps1 says why: ${psCase#*|}" "$(fPsTail)"
	done
	cp "${psDir}/checksums.good" "${psFix}/dist/checksums.txt"
fi

## magick lists pango first, then more than a pipe holds. Any other call
## exits 42, which shows the pango probe passed.
gsDir="${CBT_TMP}/gs"; mkdir -p "${gsDir}/bin" "${gsDir}/repo/lib"
printf '%s\n' '#!/bin/sh' '[ "$1" = -list ] || exit 42' 'echo "PANGO* PANGO r-- Pango Markup Language"' "head -c 1000000 /dev/zero | tr '\\0' x" >"${gsDir}/bin/magick"
printf '%s\n' '#!/bin/sh' 'exit 0' >"${gsDir}/bin/fc-match"
printf '%s\n' '#!/bin/sh' 'echo 0' >"${gsDir}/bin/cbv"
chmod +x "${gsDir}/bin/magick" "${gsDir}/bin/fc-match" "${gsDir}/bin/cbv"
gsrc=0; PATH="${gsDir}/bin:${PATH}" bash "${meDir}/../utility/gen-screenshots.bash" "${gsDir}/repo" "${gsDir}/bin/cbv" >/dev/null 2>"${CBT_ERR}" || gsrc=$?
{ ((gsrc == 42)) && ! grep -qF "lacks the pango delegate" "${CBT_ERR}"; } && _pass ddgkf "gen-screenshots pango probe" \
	|| _fail ddgkf "gen-screenshots pango probe" "rc=${gsrc} err=[$(tail -3 "${CBT_ERR}")]"

## go version -m names the pinned nfpm, then writes more than a pipe holds.
ptDir="${CBT_TMP}/pt"; mkdir -p "${ptDir}/bin" "${ptDir}/home"
cat >"${ptDir}/bin/go" <<'EOF'
#!/bin/sh
[ "$1" = version ] || exit 0
printf 'nfpm: go1.0\n\tpath\tx\n\tmod\tgithub.com/goreleaser/nfpm/v2\t%s\th1:x\n' "$FAKE_MOD"
head -c 1000000 /dev/zero | tr '\0' x
EOF
printf '%s\n' '#!/bin/sh' >"${ptDir}/bin/nfpm"
chmod +x "${ptDir}/bin/go" "${ptDir}/bin/nfpm"
ptWant="$(sed -n 's/^NFPM_VERSION=//p' "${meDir}/tool-versions.env")"
ptrc=0; ptOut="$(HOME="${ptDir}/home" FAKE_MOD="${ptWant}" PATH="${ptDir}/bin:${PATH}" bash "${meDir}/utility/pin-tools.bash" 2>&1)" || ptrc=$?
{ ((ptrc == 0)) && [[ -n "${ptWant}" && "${ptOut}" != *"installing nfpm"* ]]; } && _pass ddgkg "pin-tools nfpm version" \
	|| _fail ddgkg "pin-tools nfpm version" "rc=${ptrc} want=${ptWant} out=[${ptOut}]"
## shellcheck and ruff are only compared. A version that merely starts with
## the pinned one is a different version.
ptSc="$(sed -n 's/^SHELLCHECK_VERSION=//p' "${meDir}/tool-versions.env")"; ptRuff="$(sed -n 's/^RUFF_VERSION=//p' "${meDir}/tool-versions.env")"
printf '%s\n' '#!/bin/sh' "printf 'ShellCheck\\nversion: ${ptSc}\\nlicense: x\\n'" >"${ptDir}/bin/shellcheck"
printf '%s\n' '#!/bin/sh' "echo 'ruff ${ptRuff}1'" >"${ptDir}/bin/ruff"
chmod +x "${ptDir}/bin/shellcheck" "${ptDir}/bin/ruff"
ptrc=0; ptOut="$(HOME="${ptDir}/home" FAKE_MOD="${ptWant}" PATH="${ptDir}/bin:${PATH}" bash "${meDir}/utility/pin-tools.bash" 2>&1)" || ptrc=$?
{ ((ptrc == 0)) && [[ -n "${ptSc}" && -n "${ptRuff}" && "${ptOut}" == *"WARNING: ruff is not the pinned ${ptRuff}"* && "${ptOut}" != *"shellcheck is not"* ]]; } && _pass ddgsq "pin-tools: unpinned shellcheck/ruff" \
	|| _fail ddgsq "pin-tools: unpinned shellcheck/ruff" "rc=${ptrc} out=[${ptOut}]"

## awk -v would read the backslash as an escape and miss the heading.
rbDir="${CBT_TMP}/rb"; mkdir -p "${rbDir}/dist"; rbVer='v9.9.9-b\q'
printf '%s\n' "## ${rbVer} - 2026-10-04" '' '- Backslash.' >"${rbDir}/changelog.md"
rbGot="$(bash "${meDir}/utility/release-notes.bash" --version "${rbVer}" --dist "${rbDir}/dist" --repo o/r --changelog "${rbDir}/changelog.md" 2>/dev/null || true)"
[[ "${rbGot%%$'\n'*}" == "- Backslash." ]] && _pass ddgkh "release notes backslash version" \
	|| _fail ddgkh "release notes backslash version" "got=[${rbGot%%$'\n'*}]"

## A pin with an empty name. Unchecked, that is a remove of all of thirdparty/.
feDir="${CBT_TMP}/fe"; mkdir -p "${feDir}/bin" "${feDir}/src/pkg" "${feDir}/thirdparty/keep"
echo keep >"${feDir}/thirdparty/keep/file"; echo x >"${feDir}/src/pkg/file"
tar czf "${feDir}/pkg.tgz" -C "${feDir}/src" pkg || true
cp "${meDir}/utility/interop/fetch.bash" "${feDir}/"; mkdir -p "${CBT_TMP}/include"; cp "${meDir}/utility/include/safe-rm.bash" "${CBT_TMP}/include/"
printf 'INTEROP_PINS=("|1.0|https://example.invalid/pkg.tgz|%s|example.invalid/pkg")\n' "$(sha256sum "${feDir}/pkg.tgz" | cut -d' ' -f1)" >"${feDir}/pins.env"
printf '%s\n' '#!/bin/sh' 'while [ $# -gt 0 ]; do [ "$1" = -o ] && { cp "$FAKE_TGZ" "$2"; exit 0; }; shift; done' 'exit 7' >"${feDir}/bin/curl"
chmod +x "${feDir}/bin/curl"
ferc=0; FAKE_TGZ="${feDir}/pkg.tgz" PATH="${feDir}/bin:${PATH}" bash "${feDir}/fetch.bash" --refresh >/dev/null 2>"${CBT_ERR}" || ferc=$?
{ ((ferc != 0)) && [[ -f "${feDir}/thirdparty/keep/file" ]] && grep -qF "not a plain directory name" "${CBT_ERR}"; } && _pass ddgkj "interop refresh bad pin name" \
	|| _fail ddgkj "interop refresh bad pin name" "rc=${ferc} left: [$(fNames "${feDir}/thirdparty")] err=[$(<"${CBT_ERR}")]"

## The benchmark times only runs that worked. A 1 MiB blob and one run keep
## each of these to about a second.
bnFail="${CBT_TMP}/bn-fail"; printf '%s\n' '#!/bin/sh' 'echo "unknown base" >&2' 'exit 1' >"${bnFail}"; chmod +x "${bnFail}"
bnrc=0; BENCH_SIZE_MIB=1 BENCH_RUNS=1 bash "${meDir}/../utility/bench-encoders.bash" "${bnFail}" >/dev/null 2>"${CBT_ERR}" || bnrc=$?
{ ((bnrc != 0)) && grep -qF "bench-encoders: failed:" "${CBT_ERR}"; } && _pass ddgmp "bench-encoders failed conversion" \
	|| _fail ddgmp "bench-encoders failed conversion" "rc=${bnrc} err=[$(tail -3 "${CBT_ERR}")]"
bnrc=0; BENCH_SIZE_MIB=1 BENCH_RUNS=1 bash "${meDir}/../utility/bench-encoders.bash" "${EXE}" >"${CBT_OUT}" 2>"${CBT_ERR}" || bnrc=$?
{ ((bnrc == 0)) && ! grep -qF "failed:" "${CBT_ERR}" && (($(grep -cE '^\| convert-base-v2 +\|' "${CBT_OUT}" || true) == 3)); } && _pass ddgmq "bench-encoders rows" \
	|| _fail ddgmq "bench-encoders rows" "rc=${bnrc} err=[$(tail -3 "${CBT_ERR}")]"

## The screenshot script against the real binary, with a magick that draws
## nothing and notes each picture it was asked for.
ssDir="${CBT_TMP}/ss"; mkdir -p "${ssDir}/bin" "${ssDir}/repo/lib"
printf '%s\n' '#!/bin/sh' '[ "$1" = -list ] && { echo "PANGO* PANGO r-- Pango Markup Language"; exit 0; }' 'echo draw >>"$SS_DRAWN"' >"${ssDir}/bin/magick"
printf '%s\n' '#!/bin/sh' 'exit 0' >"${ssDir}/bin/fc-match"
chmod +x "${ssDir}/bin/magick" "${ssDir}/bin/fc-match"
ssrc=0; SS_DRAWN="${ssDir}/drawn" PATH="${ssDir}/bin:${PATH}" bash "${meDir}/../utility/gen-screenshots.bash" "${ssDir}/repo" "${EXE}" >/dev/null 2>"${CBT_ERR}" || ssrc=$?
{ ((ssrc == 0)) && [[ ! -s "${CBT_ERR}" ]]; } && _pass ddgmr "gen-screenshots scenes" \
	|| _fail ddgmr "gen-screenshots scenes" "rc=${ssrc} err=[$(head -3 "${CBT_ERR}")]"
: >"${ssDir}/drawn"
ssrc=0; SS_DRAWN="${ssDir}/drawn" PATH="${ssDir}/bin:${PATH}" bash "${meDir}/../utility/gen-screenshots.bash" "${ssDir}/repo" "${bnFail}" >/dev/null 2>"${CBT_ERR}" || ssrc=$?
{ ((ssrc != 0)) && [[ ! -s "${ssDir}/drawn" ]]; } && _pass ddgms "gen-screenshots stops on failure" \
	|| _fail ddgms "gen-screenshots stops on failure" "rc=${ssrc} drawn: $(wc -l <"${ssDir}/drawn")"

## The demo gif encodes frames in batches as they come. A real render takes over
## a minute, so its Movie is fed made-up frames: small ones across many batch
## edges against one Pillow save of the same frames, then 400 full-size ones
## whose peak memory must stay under half of what holding them all would take.
## A one-word command types at the same pace as the first word of a longer one.
dgDir="${CBT_TMP}/dg"; mkdir -p "${dgDir}"
dgrc=0; python3 -B - "${meDir}/utility/gen-demo-gif.py" "${dgDir}" >"${CBT_OUT}" 2>"${CBT_ERR}" <<'EOF' || dgrc=$?
import importlib.util, random, resource, sys
spec = importlib.util.spec_from_file_location("gendemogif", sys.argv[1])
gd = importlib.util.module_from_spec(spec)
try:
	spec.loader.exec_module(gd)
except SystemExit:
	sys.exit(3)
from PIL import Image, ImageDraw
outDir = sys.argv[2]
pal = gd.build_palette((196, 148, 108), (160, 136, 200), []).getpalette()

def fCanvas(w, h):
	img = Image.new("P", (w, h), 5)
	img.putpalette(pal)
	return img

try:
	w, h, n = gd.CANVAS_W, gd.CANVAS_H, 400
	canvas = fCanvas(w, h)
	before = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
	mov = gd.Movie()
	for i in range(n):
		ImageDraw.Draw(canvas).rectangle([i * 2, 100, i * 2 + 9, 120], fill=6)
		mov.add(canvas.copy(), 20)
	mov.save(f"{outDir}/mem.gif")
	grewMiB = (resource.getrusage(resource.RUSAGE_SELF).ru_maxrss - before) / 1024
	heldMiB = n * w * h / 2**20
	print(f"memory {'ok' if grewMiB < heldMiB / 2 else 'FAIL'} grew {grewMiB:.0f} MiB, all frames {heldMiB:.0f} MiB")
except Exception as e:
	print(f"memory FAIL {e!r}")

class OldMovie:
	##	The single-save Movie from before batching, as the reference.
	def __init__(self):
		self.frames, self.durs, self._rem = [], [], 0.0
	def add(self, img, ms):
		ms += self._rem
		dur = max(20, int(round(ms / 10.0)) * 10)
		self._rem = ms - dur if ms > 20 else 0.0
		if self.frames and img.tobytes() == self.frames[-1].tobytes():
			self.durs[-1] += dur
		else:
			self.frames.append(img)
			self.durs.append(dur)

try:
	rng, bad = random.Random(7), []
	for n in (1, 2, 3, 4, 5, 7, 8, 60):
		canvas, mov, old = fCanvas(64, 48), gd.Movie(), OldMovie()
		mov.BATCH = 3
		for i in range(n):
			if i == 0 or rng.random() > 0.2:
				x, y = rng.randrange(64), rng.randrange(48)
				ImageDraw.Draw(canvas).rectangle([x, y, x + rng.randrange(1, 40), y + rng.randrange(1, 30)], fill=rng.randrange(40))
			ms = rng.uniform(5, 700)
			mov.add(canvas.copy(), ms)
			old.add(canvas.copy(), ms)
		mov.save(f"{outDir}/new{n}.gif")
		old.frames[0].save(f"{outDir}/old{n}.gif", format="GIF", save_all=True, append_images=old.frames[1:], duration=old.durs, loop=0, optimize=False)
		with open(f"{outDir}/new{n}.gif", "rb") as f1, open(f"{outDir}/old{n}.gif", "rb") as f2:
			if f1.read() != f2.read() or mov.durs != old.durs:
				bad.append(n)
	print(f"identity {'ok' if not bad else 'FAIL'} {bad or ''}")
except Exception as e:
	print(f"identity FAIL {e!r}")

try:
	alone = [e.delay for e in gd.type_events("cat", random.Random(5), (180, 180), typos=False)]
	first = [e.delay for e in gd.type_events("cat x", random.Random(5), (180, 180), typos=False)][:3]
	print(f"leadword {'ok' if alone == first else 'FAIL'} {alone} {first}")
except Exception as e:
	print(f"leadword FAIL {e!r}")
EOF
if ((dgrc == 3)); then
	_warn "ddgq4 ddgq5 ddgwc" "demo gif checks: no Pillow"
else
	grep -q "^identity ok" "${CBT_OUT}" && _pass ddgq4 "demo gif batches match one Pillow save" \
		|| _fail ddgq4 "demo gif batches match one Pillow save" "rc=${dgrc} out=[$(<"${CBT_OUT}")] err=[$(tail -3 "${CBT_ERR}")]"
	grep -q "^memory ok" "${CBT_OUT}" && _pass ddgq5 "demo gif frame memory" \
		|| _fail ddgq5 "demo gif frame memory" "rc=${dgrc} out=[$(<"${CBT_OUT}")] err=[$(tail -3 "${CBT_ERR}")]"
	grep -q "^leadword ok" "${CBT_OUT}" && _pass ddgwc "demo gif one-word typing" \
		|| _fail ddgwc "demo gif one-word typing" "rc=${dgrc} out=[$(<"${CBT_OUT}")] err=[$(tail -3 "${CBT_ERR}")]"
fi

## Demo commands run in a home of their own, after the scenario's setup=, so the
## gif never shows the config of whoever renders it. The setup only passes in a
## private home, and the step leaves a mark in the real one only if it saw the
## setup's file. The private home is gone afterward.
dhDir="${CBT_TMP}/dh"; mkdir -p "${dhDir}/home" "${dhDir}/tmp"
cat >"${dhDir}/sc.toml" <<'EOF'
end_hold = 0.1
end_black = 0.1
setup = '[ "$HOME" != "$DH_REAL" ] && [ "$XDG_CONFIG_HOME" = "$HOME/.config" ] && mkdir -p "$XDG_CONFIG_HOME" && touch "$XDG_CONFIG_HOME/made"'
[[step]]
show = "true"
run = '[ -e "$XDG_CONFIG_HOME/made" ] && touch "$DH_REAL/step-saw-setup"'
EOF
if ((dgrc == 3)); then
	_warn "ddrq8 ddrt4" "demo gif private home and missing glyphs: no Pillow"
else
	dhrc=0; HOME="${dhDir}/home" DH_REAL="${dhDir}/home" TMPDIR="${dhDir}/tmp" python3 -B "${meDir}/utility/gen-demo-gif.py" --quiet \
		--scenario "${dhDir}/sc.toml" --out "${dhDir}/out.gif" --bin true >"${CBT_OUT}" 2>&1 || dhrc=$?
	{ ((dhrc == 0)) && [[ -e "${dhDir}/home/step-saw-setup" && ! -e "${dhDir}/home/.config" && -z "$(ls -A "${dhDir}/tmp")" ]]; } && _pass ddrq8 "demo gif private home, after setup=" \
		|| _fail ddrq8 "demo gif private home, after setup=" "rc=${dhrc} home=[$(ls -A "${dhDir}/home")] tmp=[$(ls -A "${dhDir}/tmp")] out=[$(tail -2 "${CBT_OUT}")]"
	## A char no font has would show as a box, so it fails before anything renders.
	printf '%s\n' 'end_hold = 0.1' 'end_black = 0.1' '[[step]]' 'show = "true"' 'run = "printf \"a\\U0010FFFDb\""' >"${dhDir}/nofont.toml"
	dhrc=0; TMPDIR="${dhDir}/tmp" python3 -B "${meDir}/utility/gen-demo-gif.py" --quiet \
		--scenario "${dhDir}/nofont.toml" --out "${dhDir}/nofont.gif" --bin true >"${CBT_OUT}" 2>&1 || dhrc=$?
	{ ((dhrc == 1)) && grep -qF 'no font draws U+10FFFD' "${CBT_OUT}" && [[ ! -e "${dhDir}/nofont.gif" ]]; } && _pass ddrt4 "demo gif missing glyph" \
		|| _fail ddrt4 "demo gif missing glyph" "rc=${dhrc} out=[$(tail -2 "${CBT_OUT}")]"
fi

## flame-report.py is the startup gate's reader. A flamegraph it can't read is
## a skip, exit 2, never a traceback. Root reads a mode-000 file anyway, so
## that case only runs where the mode holds.
frDir="${CBT_TMP}/fr"; mkdir -p "${frDir}"
printf '<svg total_samples="9">\xff\xfe</svg>\n' >"${frDir}/flame_20260101-000000_latest.svg"
printf '<svg total_samples="9"></svg>\n' >"${frDir}/locked.svg"; chmod 000 "${frDir}/locked.svg"
frCases=("${frDir}/flame_20260101-000000_latest.svg")
[[ -r "${frDir}/locked.svg" ]] || frCases+=("${frDir}/locked.svg")
for frFile in "${frCases[@]}"; do
	frrc=0; python3 "${meDir}/utility/flame-report.py" --file "${frFile}" >/dev/null 2>"${CBT_ERR}" || frrc=$?
	{ ((frrc == 2)) && ! grep -qF "Traceback" "${CBT_ERR}"; } && _pass ddgte "flame-report unreadable svg: ${frFile##*/}" \
		|| _fail ddgte "flame-report unreadable svg: ${frFile##*/}" "rc=${frrc} err=[$(tail -2 "${CBT_ERR}")]"
done
chmod 600 "${frDir}/locked.svg"
## The divide and conquer parse and format, and what they call, are big-int
## time. Every frame here has self time only in those.
frPkg="github.com/jim-collier/convert-base-v2/lib/convertbase"
{
	printf '<svg total_samples="100">\n'
	for frFrame in "all 100 0 100" "${frPkg}.parseDigits 84 0 40" "${frPkg}.newDCState 68 0 10" "${frPkg}.wordChunk 52 0 10" \
		"${frPkg}.(*dcState).parse 68 10 30" "${frPkg}.(*dcState).parseLeaf 52 10 30" "${frPkg}.formatDigits 84 40 60" \
		"${frPkg}.(*dcState).growPows 68 40 10" "${frPkg}.(*dcState).format 68 50 50" "${frPkg}.(*dcState).formatLeaf 52 50 50"; do
		read -r frName frY frX frW <<<"${frFrame}"
		printf '<g><title>%s (%s samples)</title><rect x="0" y="%s" width="1" height="15" fg:x="%s" fg:w="%s"/></g>\n' "${frName}" "${frW}" "${frY}" "${frX}" "${frW}"
	done
	printf '</svg>\n'
} >"${frDir}/flame_20260101-000001_latest.svg"
frrc=0; python3 "${meDir}/utility/flame-report.py" --file "${frDir}/flame_20260101-000001_latest.svg" >"${CBT_OUT}" 2>"${CBT_ERR}" || frrc=$?
{ ((frrc == 0)) && grep -qE '^  big-int, math/big convert\.*: 100\.0%$' "${CBT_OUT}"; } && _pass ddgtf "flame-report big-int bucket" \
	|| _fail ddgtf "flame-report big-int bucket" "rc=${frrc} out=[$(head -8 "${CBT_OUT}" | tr '\n' ' ')] err=[$(tail -2 "${CBT_ERR}")]"

## test-ids.py reads test.bash by pattern. An array of command words is not a
## test call, while a call inside a subshell still is. It runs from a copy, so
## the fixture can stand in for test.bash.
tiDir="${CBT_TMP}/ti"; mkdir -p "${tiDir}/cicd/utility"
cp "${meDir}/utility/test-ids.py" "${tiDir}/cicd/utility/"
{
	printf '%s\n' 'RUFF_CMD=(ruff check .)' 'scCmd=(check -x)' 'lintArgs+=(_fail --quiet)' '_pass ddgtg "kept"'
	printf '%s _pass ddgth "kept in a subshell" )\n' '('
} >"${tiDir}/cicd/test.bash"
tirc=0; tiOut="$(python3 "${tiDir}/cicd/utility/test-ids.py" check 2>&1)" || tirc=$?
{ ((tirc == 0)) && [[ "${tiOut}" == "OK: 2 test IDs, all distinct" ]]; } && _pass ddgth "test-ids bash array" \
	|| _fail ddgth "test-ids bash array" "rc=${tirc} out=[${tiOut}]"

## The base 62 IDs before 2026-10-25 were converted once. One that comes back,
## in the harness or a Go test, is refused.
toDir="${CBT_TMP}/to"; mkdir -p "${toDir}/cicd/utility" "${toDir}/a"
cp "${meDir}/utility/test-ids.py" "${toDir}/cicd/utility/"
printf '%s\n' '_pass EAAAAAA "old form"' >"${toDir}/cicd/test.bash"
printf 'module example.com/m\n' >"${toDir}/go.mod"
printf '%s\n' 'package a' '' '// Test ID: EAAAAAB' 'func TestOld(t *testing.T) {}' >"${toDir}/a/x_test.go"
torc=0; toOut="$(python3 "${toDir}/cicd/utility/test-ids.py" check 2>&1)" || torc=$?
{ ((torc == 1)) && [[ "${toOut}" == *"_pass has no test ID (got 'EAAAAAA')"* && "${toOut}" == *"TestOld needs a"* ]]; } && _pass dedq9 "test-ids refuses a base 62 ID" \
	|| _fail dedq9 "test-ids refuses a base 62 ID" "rc=${torc} out=[${toOut}]"

## A new ID skips a minute that's taken. Tests that shared a minute were pushed
## into later ones, so the next free one can be a while off.
tnDir="${CBT_TMP}/tn"; mkdir -p "${tnDir}/cicd/utility"
cp "${meDir}/utility/test-ids.py" "${tnDir}/cicd/utility/"
: >"${tnDir}/cicd/test.bash"
tnA="$(python3 "${tnDir}/cicd/utility/test-ids.py" new 2>&1 || true)"
printf '_pass %s "taken"\n' "${tnA}" >"${tnDir}/cicd/test.bash"
tnB="$(python3 "${tnDir}/cicd/utility/test-ids.py" new 2 2>&1 | tr '\n' ' ' || true)"
{ [[ "${tnA}" =~ ^[0-9a-hjkmnp-tv-z]{5}$ && "${tnB}" =~ ^[0-9a-hjkmnp-tv-z]{5}\ [0-9a-hjkmnp-tv-z]{5}\ $ && "${tnB}" != *"${tnA}"* ]]; } \
	&& _pass dedqa "test-ids new skips a taken minute" \
	|| _fail dedqa "test-ids new skips a taken minute" "first=[${tnA}] next=[${tnB}]"

## One line per test: PASS, FAIL or SKIP, then the ID and the label.
tlId="dedq8"
tlOut="$( { _pass "${tlId}" "a label"; _fail "${tlId}" "a label" "why"; _warn "${tlId}" "a reason" asked; } | sed 's/\x1b\[[0-9;]*m//g')"
[[ "${tlOut}" == "PASS ${tlId} a label"$'\n'"FAIL ${tlId} a label"$'\n'"     why"$'\n'"SKIP ${tlId} a reason" ]] && _pass dedq8 "per-test line format" \
	|| _fail dedq8 "per-test line format" "out=[${tlOut}]"

## Go tests are keyed by import path, since two packages can share a directory
## name. A compile error prints under the package it broke.
tgDir="${CBT_TMP}/tg"; mkdir -p "${tgDir}/cicd/utility" "${tgDir}/a/util" "${tgDir}/b/util"
cp "${meDir}/utility/test-ids.py" "${tgDir}/cicd/utility/"
printf '%s\n' '_pass ddgtg "kept"' >"${tgDir}/cicd/test.bash"
printf 'module example.com/m\n' >"${tgDir}/go.mod"
printf '%s\n' 'package util' '' '// Test ID: ddgtj' 'func TestSame(t *testing.T) {}' >"${tgDir}/a/util/x_test.go"
printf '%s\n' 'package util' '' '// Test ID: ddgtk' 'func TestSame(t *testing.T) {}' >"${tgDir}/b/util/x_test.go"
tgrc=0; tgOut="$(python3 "${tgDir}/cicd/utility/test-ids.py" check 2>&1)" || tgrc=$?
tgRep="$(printf '%s\n' '{"Action":"pass","Package":"example.com/m/a/util","Test":"TestSame"}' '{"Action":"pass","Package":"example.com/m/b/util","Test":"TestSame"}' \
	| python3 "${tgDir}/cicd/utility/test-ids.py" report 2>&1 || true)"
{ ((tgrc == 0)) && [[ "${tgOut}" == "OK: 3 test IDs, all distinct" ]] && grep -qxF "PASS ddgtj TestSame (util)" <<<"${tgRep}" && grep -qxF "PASS ddgtk TestSame (util)" <<<"${tgRep}"; } \
	&& _pass ddgwd "test-ids same-name packages" \
	|| _fail ddgwd "test-ids same-name packages" "rc=${tgrc} check=[${tgOut}] report=[$(tr '\n' ' ' <<<"${tgRep}")]"
tgRep="$(printf '%s\n' '{"ImportPath":"example.com/m/a/util [example.com/m/a/util.test]","Action":"build-output","Output":"a/util/x_test.go:4:1: undefined: oops\n"}' \
	'{"ImportPath":"example.com/m/a/util [example.com/m/a/util.test]","Action":"build-fail"}' '{"Action":"fail","Package":"example.com/m/a/util"}' \
	| python3 "${tgDir}/cicd/utility/test-ids.py" report 2>&1 || true)"
grep -qF "undefined: oops" <<<"${tgRep}" && _pass ddgwe "test-ids compile error" \
	|| _fail ddgwe "test-ids compile error" "report=[$(tr '\n' ' ' <<<"${tgRep}")]"
## A race report is longer than the usual tail, and its top says where the race
## is, so it shows from there. The same goes for goleak's list after the tests.
tgRep="$( {
	printf '%s\n' '{"Action":"output","Package":"example.com/m/a/util","Test":"TestSame","Output":"WARNING: DATA RACE\n"}' \
		'{"Action":"output","Package":"example.com/m/a/util","Test":"TestSame","Output":"Write at 0x00c by goroutine 7:\n"}'
	for i in $(seq 30); do printf '{"Action":"output","Package":"example.com/m/a/util","Test":"TestSame","Output":"  frame %s\\n"}\n' "$i"; done
	printf '%s\n' '{"Action":"fail","Package":"example.com/m/a/util","Test":"TestSame"}' \
		'{"Action":"output","Package":"example.com/m/b/util","Output":"goleak: Errors on successful test run: found unexpected goroutines:\n"}'
	for i in $(seq 30); do printf '{"Action":"output","Package":"example.com/m/b/util","Output":"  leaked %s\\n"}\n' "$i"; done
	printf '%s\n' '{"Action":"fail","Package":"example.com/m/b/util"}'
} | python3 "${tgDir}/cicd/utility/test-ids.py" report 2>&1 || true)"
{ grep -qF "Write at 0x00c by goroutine 7" <<<"${tgRep}" && grep -qF "frame 30" <<<"${tgRep}" && grep -qF "goleak: Errors on successful test run" <<<"${tgRep}"; } \
	&& _pass de553 "test-ids race and leak reports from the top" \
	|| _fail de553 "test-ids race and leak reports from the top" "report=[$(tr '\n' ' ' <<<"${tgRep}")]"
## Every Go package with tests runs goleak, and the tag --no-leakcheck builds
## with drops it. The browser module only builds for js/wasm.
if command -v go >/dev/null 2>&1 && [[ -d "${meDir}/../lib" ]]; then
	glList(){ (cd "${meDir}/../lib" && go list -f '{{if or .TestGoFiles .XTestGoFiles}}{{.ImportPath}} {{.TestImports}} {{.XTestImports}}{{end}}' "$@" 2>/dev/null) | grep -v '^$' || true; }
	glOn="$(glList ./...; GOOS=js GOARCH=wasm glList ./wasm)"
	glOff="$(glList -tags=noleakcheck ./...; GOOS=js GOARCH=wasm glList -tags=noleakcheck ./wasm)"
	glBad="$(grep -v 'go.uber.org/goleak' <<<"${glOn}" | cut -d' ' -f1 || true)$(grep 'go.uber.org/goleak' <<<"${glOff}" | cut -d' ' -f1 || true)"
	{ [[ -z "${glBad}" ]] && (( $(wc -l <<<"${glOn}") >= 4 )) && grep -q '/wasm ' <<<"${glOn}"; } && _pass dee8p "every Go package with tests runs goleak, and noleakcheck drops it" \
		|| _fail dee8p "every Go package with tests runs goleak, and noleakcheck drops it" "bad=[${glBad}] on=[$(cut -d' ' -f1 <<<"${glOn}" | tr '\n' ' ')]"
else
	_warn dee8p "goleak in every Go package (no go here)"
fi
fi  ## area release


if fArea ci; then
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## CI engine. cicd.bash runs from a copy with a stub config, so every stage is
## off or fake. The fake harness writes down the knobs it was handed, the fake
## go fuzzes as FAKE_FUZZ says, and cp fails for anything under CE_CPFAIL.
section "CI engine"
ceDir="${CBT_TMP}/ce"; ceRepo="${ceDir}/repo"; ceBin="${ceDir}/bin"
mkdir -p "${ceRepo}/cicd/utility/include" "${ceRepo}/lib" "${ceBin}" "${ceDir}/home/bin" "${ceDir}/sys" "${ceDir}/tmp"
cp "${meDir}/cicd.bash" "${ceRepo}/cicd/"; cp "${meDir}/utility/include/gfs-rotate.bash" "${meDir}/utility/include/machine-use.bash" "${meDir}/utility/include/safe-rm.bash" "${ceRepo}/cicd/utility/include/"
printf '%s\n' '#!/bin/sh' 'echo v0.0.0' >"${ceRepo}/lib/out"; chmod +x "${ceRepo}/lib/out"
cat >"${ceRepo}/cicd/config.bash" <<'EOF'
APP_NAME="cbv-test"; EXE_NAME="cbv-test"; SRC_DIR="lib"
FMT_CMD=(); NATIVE_BUILD_CMD=(${CE_BUILD_FAIL:+false}); NATIVE_BUILD_CMD+=(true); NATIVE_BUILD_OUT="lib/out"; STAGED_BIN="lib/bin/cbv-test"; RELEASE_BUILD_CMD=()
PIN_TOOLS_CMD=(); VENDOR_CHECK_CMD=(); INTEROP_CHECK_CMD=(); VET_CMD=(); LINT_CMD=(); STATICCHECK_CMD=()
UNIT_TEST_CMD=(true); TEST_ID_CMD=(); TEST_CMD=(sh -c 'env | grep "^CICDTEST_" | sort >"$CE_KNOBS"; printf "%s|%s|%s|%s\n" "$TMPDIR" "$TEMP" "$TMP" "$(cat "$TMPDIR/run.pid" 2>/dev/null)" >"$CE_KNOBS.tmp"')
GO_TEST_PKG="."; FUZZ_ENABLE=1; FUZZ_TIME="1s"; FUZZ_TIME_QUICK="1s"; FUZZ_MINIMIZE_TIME="1s"; FUZZ_MINIMIZE_TIME_QUICK="1s"
VULN_PROBE=(false); VULN_CMD=(${CE_VULN:+true}); PROFILE_ENABLE=${CE_PROFILE:-0}; PROFILE_STRICT=0; PROFILE_BENCH="BenchmarkX"; PROFILE_TIME="1s"; PROFILE_OUT_DIR="prof"; LINT_LOG_DIR="${CE_LOGDIR:-}"; BUILD_CROSS=${CE_CROSS:-0}; RELEASE_ARTIFACT_DIR="dist"
RELEASE_CMD=(sh -c 'mkdir -p dist && echo "win $$" >dist/cbv-test-windows-x86_64.exe && echo "mac $$" >dist/cbv-test-darwin-universal')
CONTAINER_DIR="cicd/container"; CONTAINER_IMAGE="cbv-test-cicd"; CONTAINER_VOLUME="cbv-test-cache"; CONTAINER_MOUNTS=("demos" "nowhere")
CONTAINER_DEFAULT=${CE_CONTAINER_DEFAULT:-0}; CONTAINER_CONTEXTS=("ctx=${CE_CTX:-ctxdir}"); CONTAINER_CONTEXT_MISSING=(--no-demogif)
DOGFOOD_FIXED_DESTS=(${CE_DEST:+"${CE_DEST}"}); DOGFOOD_CROSS=(); DOGFOOD_LOCAL="${CE_LOCAL:-}"
DO_SCREENSHOTS=0; SCREENSHOT_CMD=(none); DO_DEMOGIF=${CE_GIF:-0}; DEMOGIF_CMD=(gif.py); DEMOGIF_OUT="gif/demo.gif"; DEMOGIF_ARCHIVE_DIR="gif/old"; DEMOGIF_CONTAINER_ONLY=1
PREPUBLISH_HOOK=""; GIT_PUBLISH=(); PUBLISH_AUTO_MESSAGE=""
[[ -z "${CE_NET:-}" ]] || { VENDOR_CHECK_CMD=(echo vendor-net); INTEROP_CHECK_CMD=(echo interop-net); VULN_PROBE=(true); VULN_CMD=(echo vuln-net); }
RACE_PROBE=("${CE_RACE_PROBE:-true}"); RACE_TEST_CMD=(echo race-ran); SOAK_CMD=(sh -c 'echo "soak-ran $CICD_SOAK_OUT"'); SOAK_OUT_DIR="soak"
CODEQL_PROBE=("${CE_CODEQL_PROBE:-true}"); CODEQL_CMD=(sh -c 'echo "codeql-ran $1"; exit "${CE_CODEQL_RC:-0}"' sh); CODEQL_OUT_DIR="codeql"
## Each stand-in writes down the job counts it was handed. The harness can make
## the box busy partway, for the steps after it.
if [[ -n "${CE_JOBS:-}" ]]; then
	TEST_CMD=(sh -c 'echo "harness GOMAXPROCS=$GOMAXPROCS GOFLAGS=$GOFLAGS CARGO_BUILD_JOBS=$CARGO_BUILD_JOBS RAYON_NUM_THREADS=$RAYON_NUM_THREADS CPU_CAP=$CPU_CAP GO19CONCURRENTCOMPILATION=$GO19CONCURRENTCOMPILATION" >>"$CE_JOBS"
		echo "nice=$(nice) io=$(ionice -p $$ 2>/dev/null || echo none)" >>"$CE_JOBS"
		if [ -n "${CE_LOAD_LATER:-}" ]; then echo "$CE_LOAD_LATER 1.00 1.00 1/100 1" >"$CICD_LOADAVG_FILE"; fi')
	VET_CMD=(true); LINT_PROBE=(true); LINT_CMD=(sh -c 'echo "lint $*" >>"$CE_JOBS"' sh); LINT_JOBS_FLAG="--concurrency"
	RACE_TEST_CMD=(sh -c 'echo "race GOMAXPROCS=$GOMAXPROCS GOFLAGS=$GOFLAGS" >>"$CE_JOBS"')
	SOAK_CMD=(sh -c 'echo "soak GOMAXPROCS=$GOMAXPROCS" >>"$CE_JOBS"')
	CODEQL_CMD=(sh -c 'echo "codeql GOMAXPROCS=$GOMAXPROCS" >>"$CE_JOBS"' sh)
	BUILD_CROSS=1; RELEASE_CMD=(sh -c 'echo "cross GOMAXPROCS=$GOMAXPROCS" >>"$CE_JOBS"; mkdir -p dist && echo x >dist/cbv-test-windows-x86_64.exe')
fi
## Areas for --backlog-run-quick and --list: two Go packages and two harness areas.
UNIT_AREAS_CMD=(printf '%s\n' ./pkga ./sub/pkgb); TEST_AREAS_CMD=(printf '%s\t%s\n' alpha "Alpha one" beta "Beta one; Beta two"); QUICK_AREAS=(format lint go alpha)
MERGE_GATE_SKIP=(notes.md 'docs/*')
[[ -z "${CE_AREAS:-}" ]] || { FMT_CHECK_CMD=(true); VET_CMD=(true); UNIT_TEST_CMD=(sh -c 'echo "unit-ran $*"' sh ./...); }
## One leak check of each length, codeql's from CE_LEAK_LEN.
[[ -z "${CE_LEAK_LEN:-}" ]] || { declare -A LEAK_LENGTH=([race]=fast [soak]=slow [codeql]="${CE_LEAK_LEN}"); GOLEAK_OFF_TAG="noleakcheck"
	UNIT_TEST_CMD=(sh -c 'echo "unit-ran GOFLAGS=$GOFLAGS $*"' sh ./...); RACE_TEST_CMD=(sh -c 'echo "race-ran $*"' sh ./...); }
[[ -z "${CE_REMOTE:-}" ]] || REMOTE_CMD=(echo remote-ran)
case "${CE_REMOTE_HOSTS:-}" in
	"") ;;
	none) REMOTE_CMD=(true); REMOTE_HOSTS=(); REMOTE_LOCAL="nowhere.bash" ;;
	*) REMOTE_CMD=(sh -c 'echo "remote-args $CICD_CROSS_RAN $*"' sh); REMOTE_HOSTS=('vmA|freebsd-x86_64|a@box'); REMOTE_WRAP=(hold '{}' --) ;;
esac
EOF
cat >"${ceBin}/go" <<'EOF'
#!/bin/sh
case "$*" in
	*-list*) echo FuzzA ;;
	*-fuzz*)
		if [ -n "${CE_JOBS:-}" ]; then echo "fuzz GOMAXPROCS=$GOMAXPROCS $*" >>"$CE_JOBS"; fi
		echo "--- FAIL: FuzzA"
		case "${FAKE_FUZZ:-}" in
			deadline) echo "    context deadline exceeded"; exit 1 ;;
			find) echo "    Failing input written to testdata/fuzz/FuzzA/0123"; exit 1 ;;
		esac ;;
esac
exit 0
EOF
printf '%s\n' '#!/bin/sh' 'for a; do last="$a"; done' \
	'if [ -n "${CE_CPFAIL:-}" ]; then case "$last" in "$CE_CPFAIL"/*) echo "cp: fake failure" >&2; exit 1 ;; esac; fi' \
	"exec $(command -v cp) \"\$@\"" >"${ceBin}/cp"
printf '%s\n' '#!/bin/sh' 'echo "$*" >>"$CE_SUDO_LOG"' 'exit 1' >"${ceBin}/sudo"
## Three older tags of the image, a dangling image and a container of the run,
## all as if labeled, for the cleanup to find.
cat >"${ceBin}/docker" <<'EOF'
#!/bin/sh
echo "$*" >>"$CE_DOCKER_LOG"
case "$1 $2" in
	version*) exit "${CE_DAEMON_RC:-0}" ;;
	"image inspect")
		case "$*" in
			*LastTagTime*) case "$*" in *0ld0ld*) echo 100 ;; *pr3v10us*) echo 200 ;; *zzz*) echo 50 ;; *) echo 300 ;; esac ;;
			*) [ -n "${CE_HAVE_IMAGE:-}" ]; exit $? ;;
		esac ;;
	"image ls")
		case "$*" in
			*dangling=true*) echo d4ngl3d4ngl3 ;;
			*--format*) printf '%s\n' cbv-test-cicd:0ld0ld0ld0ld cbv-test-cicd:zzz000000000 cbv-test-cicd:pr3v10us0000 ;;
		esac ;;
	"ps -aq") echo c0ffeec0ffee ;;
	"ps -a") echo cbv-test-kept ;;
	"volume inspect")
		[ -n "${CE_HAVE_VOL:-}" ] || exit 1
		case "$*" in *--format*) echo "${CE_VOL_PROJ:-}" ;; esac ;;
	## Docker's total reads once, then fails, as on a busy daemon. Other
	## projects' images are in the -v list too.
	"system df")
		case "$*" in
			*" -v "*) printf '%s\n' "I sha256:d4ngl3d4ngl3e5e5 100MB <none>:<none>" "I sha256:0ld0ld0ld0ldaaaa 200MB cbv-test-cicd:0ld0ld0ld0ld" \
				"I sha256:2222zzzz0000bbbb 300MB cbv-test-cicd:zzz000000000" "I sha256:pr3v10us0000cccc 400MB cbv-test-cicd:pr3v10us0000" \
				"I sha256:07he707he7dddd 5GB other-cicd:1" "V cbv-test-cache ${CE_VOL_SIZE:-1.5GB}" "V other-cache 9GB" ;;
			*) [ "$(grep -c '^system df --format' "$CE_DOCKER_LOG")" -le 1 ] || exit 1; printf '%s\n' 1GB 2.5GB ;;
		esac ;;
	"builder prune") printf 'Total:\t12.5MB\n' ;;
	build*)
		if [ -n "${CE_BUILD_SIGINT:-}" ]; then kill -INT "$PPID"; exit 1; fi
		exit "${CE_BUILD_RC:-0}" ;;
	run*)
		## Ctrl+C reaches the pipeline and this, its foreground child. The real
		## one passes it to the container and exits 130 when that does.
		case "${CE_RUN_SIGINT:-}" in
			self) kill -INT "$PPID"; kill -INT $$ ;;
			proxy) kill -INT "$PPID"; exit 130 ;;
		esac
		## The real run inside ends on a blank line.
		printf 'inner run\n\n'; exit "${CE_RUN_RC:-0}" ;;
esac
exit 0
EOF
## The memory scope. Each stand-in logs what it was asked, when CE_SCOPE_LOG
## names a file, and runs the rest. The probe answers CE_SCOPE_RC.
cat >"${ceBin}/systemd-run" <<'EOF'
#!/bin/sh
if [ -n "${CE_SCOPE_LOG:-}" ]; then echo "systemd-run $*" >>"$CE_SCOPE_LOG"; fi
if [ "$*" = "--user --scope --quiet true" ]; then exit "${CE_SCOPE_RC:-0}"; fi
while [ $# -gt 0 ]; do case "$1" in -p) shift 2 ;; --*) shift ;; *) break ;; esac; done
exec "$@"
EOF
cat >"${ceBin}/choom" <<'EOF'
#!/bin/sh
if [ -n "${CE_SCOPE_LOG:-}" ]; then echo "choom $*" >>"$CE_SCOPE_LOG"; fi
shift 3
exec "$@"
EOF
chmod +x "${ceBin}/systemd-run" "${ceBin}/choom"
## 24 GiB, so the default cap is 8g, short of either clamp.
echo "MemTotal:       25165824 kB" >"${ceDir}/meminfo"
## A pipeline killed by Ctrl+C would take this harness down with it, the way
## bash treats a child that died of SIGINT, so that run goes through this.
printf '%s\n' 'import subprocess, sys' 'rc = subprocess.run(sys.argv[1:]).returncode' 'sys.exit(128 - rc if rc < 0 else rc)' >"${ceBin}/nosig.py"
chmod +x "${ceBin}/go" "${ceBin}/cp" "${ceBin}/sudo" "${ceBin}/docker"
mkdir -p "${ceRepo}/cicd/container" "${ceDir}/demos-real"
printf '%s\n' 'FROM scratch' >"${ceRepo}/cicd/container/Dockerfile"
printf '%s\n' '## pins' 'FOO_VERSION=1.2' >"${ceRepo}/cicd/tool-versions.env"
ln -s "${ceDir}/demos-real" "${ceRepo}/demos"
mkdir -p "${ceRepo}/ctxdir"; : >"${ceRepo}/ctxdir/font.ttf"
## Stands in for the gif tool, run as python3 gif.py --out OUT --bin BIN.
printf '%s\n' 'import sys' 'open(sys.argv[sys.argv.index("--out") + 1], "w").write("gif")' >"${ceRepo}/gif.py"
mkdir -p "${ceRepo}/gif"
## Knobs from whatever runs this harness must not leak into the copy.
fCeRun(){
	: >"${ceDir}/knobs"; : >"${ceDir}/sudo.log"; : >"${ceDir}/docker.log"; ceRc=0
	local -a ceWrap=(); if [[ -n "${CE_WRAP:-}" ]]; then ceWrap=(python3 "${ceBin}/nosig.py"); fi
	## nproc takes its count from OMP_NUM_THREADS when that's set.
	local -a ceMachine=()
	if [[ -n "${CE_NPROC:-}" ]]; then ceMachine+=("OMP_NUM_THREADS=${CE_NPROC}"); fi
	if [[ -n "${CE_LOADAVG:-}" ]]; then ceMachine+=("CICD_LOADAVG_FILE=${CE_LOADAVG}"); fi
	if [[ -n "${CE_JOBS_MAX:-}" ]]; then ceMachine+=("CICD_JOBS_MAX=${CE_JOBS_MAX}"); fi
	if [[ -n "${CE_GOFLAGS:-}" ]]; then ceMachine+=("GOFLAGS=${CE_GOFLAGS}"); fi
	## The memory cap from the fixture unless a case names one, and the scope
	## through the stand-ins.
	ceMachine+=("CICD_MEMINFO_FILE=${CE_MEMINFO:-${ceDir}/meminfo}")
	if [[ -n "${CE_MEM_CAP+set}" ]]; then ceMachine+=("CICD_MEM_CAP=${CE_MEM_CAP}"); fi
	( cd "${ceDir}" && env -u CICDTEST_EXE -u CICDTEST_DO_LONGTEST -u CICDTEST_DO_PERF -u CICDTEST_QUICK \
		-u OMP_NUM_THREADS -u CICD_LOADAVG_FILE -u CICD_JOBS_MAX -u GOFLAGS -u CPU_CAP \
		-u CICD_MEM_CAP -u CICD_MEMINFO_FILE -u CICD_MEM_SCOPE "${ceMachine[@]}" \
		HOME="${ceDir}/home" TMPDIR="${ceDir}/tmp" HOST_TEMP="${ceDir}/tmp" PATH="${ceBin}:${PATH}" CE_KNOBS="${ceDir}/knobs" CE_SUDO_LOG="${ceDir}/sudo.log" \
		CICD_NO_SKIP="${CE_NO_SKIP:-0}" CICD_IN_CONTAINER="${CE_INSIDE:-0}" CICD_DOCKER="${CE_DOCKER:-${ceBin}/docker}" CE_DOCKER_LOG="${ceDir}/docker.log" \
		CICD_IMAGE_PREBUILT="${CE_PREBUILT:-0}" CICD_STEPS="${CE_STEPS:-}" "${ceWrap[@]}" bash "${ceRepo}/cicd/cicd.bash" "$@" </dev/null >"${CBT_OUT}" 2>&1 ) || ceRc=$?
	ceOut="$(<"${CBT_OUT}")"; ceKnobs="$(<"${ceDir}/knobs")"; ceSudo="$(<"${ceDir}/sudo.log")"; ceTmp="$(ls -A "${ceDir}/tmp")"
	ceDocker="$(<"${ceDir}/docker.log")"
}
fCeTail(){ printf 'rc=%s tmp=[%s] out=[%s]' "${ceRc}" "${ceTmp}" "$(tail -4 "${CBT_OUT}" | tr '\n' ' ')"; }
## The last run's steps as "N/M NAME RESULT;" each, after a check of the shared
## step format: a blank line and a rule of 79 bullets before each Starting line,
## local time to the hundredth, numbers that count up by one under one M, a PASS
## or FAIL that closes the step it started, then a blank line. No 2 blank lines
## in a row, and one at the very end. Anything off comes first, after "BAD".
fCeSteps(){
	awk 'BEGIN { rule = ""; for (i = 0; i < 79; i++) rule = rule "\342\200\242" }
		{ line[NR] = $0 }
		END {
			for (i = 1; i <= NR; i++) {
				if (line[i] == "" && line[i - 1] == "" && i > 1) bad = bad "double-blank:" i " "
				if (line[i] !~ /^\[ [^ ]+: Step /) continue
				if (line[i] !~ /^\[ [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]\.[0-9][0-9]: Step [0-9]+ of [0-9]+; (Starting|PASS|FAIL) .+ \]$/) { bad = bad "format:" i " "; continue }
				s = line[i]; sub(/^\[ [^ ]+ Step /, "", s); sub(/ \]$/, "", s)
				n = s; sub(/ .*/, "", n); m = s; sub(/^[0-9]+ of /, "", m); sub(/;.*/, "", m)
				word = s; sub(/^[^;]*; /, "", word); name = word; sub(/ .*/, "", word); sub(/^[A-Za-z]+ /, "", name)
				if (total == "") total = m; else if (m != total) bad = bad "total:" i " "
				if (word == "Starting") {
					if (open != "") bad = bad "unclosed:" open " "
					if (want != "" && n != want) bad = bad "number:" i " "
					if (line[i - 1] != rule || line[i - 2] != "") bad = bad "rule:" i " "
					open = name; want = n + 1
				} else {
					if (name != open) bad = bad "closes-other:" i " "
					if (line[i + 1] != "") bad = bad "no-blank-after:" i " "
					steps = steps n "/" m " " name " " word ";"; open = ""
				}
			}
			if (open != "") bad = bad "unclosed:" open " "
			if (NR && line[NR] != "") bad = bad "no-blank-at-end "
			printf "%s%s\n", (bad == "" ? "" : "BAD " bad), steps
		}' "${CBT_OUT}"
}

## Go reports its own -fuzztime deadline as a failure (G18): that passes with a
## note, and a real find fails the stage with its own message.
FAKE_FUZZ=deadline fCeRun -y
{ ((ceRc == 0)) && [[ "${ceOut}" == *"NOTE: fuzz FuzzA reported the -fuzztime deadline"* && -z "${ceTmp}" ]]; } && _pass ddgme "fuzz deadline note" \
	|| _fail ddgme "fuzz deadline note" "$(fCeTail)"
ceFuzzPass="$(grep -E '^(PASS|FAIL) .*\(fuzz, ' <<<"${ceOut}" || true)"
FAKE_FUZZ="find" fCeRun -y
{ ((ceRc == 1)) && [[ "${ceOut}" == *"FAILED: fuzz FuzzA found a failure"* && "${ceOut}" != *"CICD ABORTED"* && -z "${ceTmp}" ]]; } && _pass ddgmf "fuzz find fails stage" \
	|| _fail ddgmf "fuzz find fails stage" "$(fCeTail)"
## Each fuzz target gets a PASS or FAIL line like any other test, with no ID
## here since the stub config turns the ID tool off.
ceFuzzFail="$(grep -E '^(PASS|FAIL) .*\(fuzz, ' <<<"${ceOut}" || true)"
[[ "${ceFuzzPass}" == "PASS ----- FuzzA (fuzz, "* && "${ceFuzzFail}" == "FAIL ----- FuzzA (fuzz, "* ]] && _pass dedqb "fuzz PASS and FAIL lines" \
	|| _fail dedqb "fuzz PASS and FAIL lines" "pass=[${ceFuzzPass}] fail=[${ceFuzzFail}]"

## The run folder is ${HOST_TEMP}/<project>/<time>_<NNN>, the steps get it as
## TMPDIR, TEMP and TMP, and it holds the run's pid. A taken name counts up.
ceRealTmp="$(realpath -- "${ceDir}/tmp")"; ceProj="${ceRealTmp}/cbv-test"; ceNow="$(date +%s)"; mkdir -p "${ceProj}"
for ((ceS = 0; ceS < 40; ceS++)); do printf -v ceStamp '%(%Y%m%d-%H%M%S)T' "$((ceNow + ceS))"; mkdir -p "${ceProj}/${ceStamp}_001"; done
fCeRun -y
IFS='|' read -r ceRunDir ceRunTemp ceRunTmp2 ceRunPid <"${ceDir}/knobs.tmp" || true
{ ((ceRc == 0)) && [[ "${ceRunDir}" =~ ^${ceProj}/[0-9]{8}-[0-9]{6}_002$ && "${ceRunTemp}" == "${ceRunDir}" && "${ceRunTmp2}" == "${ceRunDir}" && "${ceRunPid}" =~ ^[0-9]+$ && ! -e "${ceRunDir}" ]]; } \
	&& _pass dee7s "run folder under HOST_TEMP, in TMPDIR, TEMP and TMP, with run.pid, gone after" \
	|| _fail dee7s "run folder under HOST_TEMP, in TMPDIR, TEMP and TMP, with run.pid, gone after" "dir=[${ceRunDir}] temp=[${ceRunTemp}] tmp=[${ceRunTmp2}] pid=[${ceRunPid}] $(fCeTail)"
for ceD in "${ceProj}"/*_001; do fSafeRmUnder "${ceProj}" "${ceD}" || true; done; rmdir "${ceProj}" || true
## --keep-temp keeps it and says where.
fCeRun -y --keep-temp; ceKeepOut="${ceOut}"
IFS='|' read -r ceRunDir _ _ _ <"${ceDir}/knobs.tmp" || true
{ ((ceRc == 0)) && [[ -n "${ceRunDir}" && -d "${ceRunDir}" && "${ceOut}" == *"[ kept temp folder ${ceRunDir} (--keep-temp) ]"* ]]; } \
	&& _pass dee7t "--keep-temp keeps the run folder and prints it" || _fail dee7t "--keep-temp keeps the run folder and prints it" "dir=[${ceRunDir}] $(fCeTail)"
if [[ -n "${ceRunDir}" && -d "${ceRunDir}" ]]; then fSafeRmUnder "${ceProj}" "${ceRunDir}" || true; rmdir "${ceProj}" || true; fi
## A run removes the project's run folders older than 2 days whose run.pid
## names no live process, and nothing else: a live one, one with no run.pid, a
## new one, and another project's.
ceOld="$(date -d '3 days ago' +%Y%m%d-%H%M%S)"; sh -c 'exit 0' & ceDead=$!; wait "${ceDead}" || true
mkdir -p "${ceProj}/${ceOld}_001" "${ceProj}/${ceOld}_002" "${ceProj}/${ceOld}_003" "${ceProj}/20990101-000000_001" "${ceRealTmp}/other/${ceOld}_001"
echo "${ceDead}" >"${ceProj}/${ceOld}_001/run.pid"; echo "$$" >"${ceProj}/${ceOld}_002/run.pid"; echo "${ceDead}" >"${ceProj}/20990101-000000_001/run.pid"; echo "${ceDead}" >"${ceRealTmp}/other/${ceOld}_001/run.pid"
head -c 300000 /dev/zero >"${ceProj}/${ceOld}_001/leftover"
touch -d '3 days ago' "${ceProj}/${ceOld}_001" "${ceProj}/${ceOld}_002" "${ceProj}/${ceOld}_003" "${ceRealTmp}/other/${ceOld}_001"
fCeRun -y
{ ((ceRc == 0)) && [[ ! -e "${ceProj}/${ceOld}_001" && -d "${ceProj}/${ceOld}_002" && -d "${ceProj}/${ceOld}_003" && -d "${ceProj}/20990101-000000_001" && -d "${ceRealTmp}/other/${ceOld}_001" ]] \
	&& [[ "${ceOut}" == *"removed stale run folder ${ceProj}/${ceOld}_001"* ]]; } && _pass dee7v "stale run folders of ours go, and nothing else" \
	|| _fail dee7v "stale run folders of ours go, and nothing else" "left=[$(find "${ceProj}" "${ceRealTmp}/other" -mindepth 1 -maxdepth 1 2>&1 | tr '\n' ' ')] $(fCeTail)"
## One line at the end says what went, the stale folder and the run's own, and
## about what that freed. --keep-temp leaves the run folder out of it.
{ ((ceRc == 0)) && grep -qE '^\[ cleanup: removed 1 stale run folder\(s\) \([0-9.]+ (KB|MB)\), the run folder \([0-9.]+ (KB|MB)\); about [0-9.]+ (KB|MB) freed \]$' <<<"${ceOut}" \
	&& [[ "${ceKeepOut}" == *"[ cleanup: nothing to remove ]"* ]]; } && _pass dee8z "one cleanup line: stale folders, the run folder, and about what it freed" \
	|| _fail dee8z "one cleanup line: stale folders, the run folder, and about what it freed" "keep=[$(grep 'cleanup:' <<<"${ceKeepOut}" || true)] $(fCeTail)"
for ceD in "${ceProj}"/*_00[0-9] "${ceRealTmp}/other/${ceOld}_001"; do if [[ -d "${ceD}" ]]; then fSafeRmUnder "${ceRealTmp}" "${ceD}" || true; fi; done; rmdir "${ceProj}" "${ceRealTmp}/other" || true
## The guard refuses what it should, and removes the rest.
ceSr="${ceRealTmp}/sr"; mkdir -p "${ceSr}/a/b" "${ceSr}/c" "${ceRealTmp}/sr2"; touch "${ceSr}/a/b/f"; ln -s "${ceSr}" "${ceRealTmp}/srlink"; ceRefused=""
for ceP in "" "rel/tmp/x" "${ceSr}/../sr" "${ceSr}//a" "${ceRealTmp}/srlink" "${ceRealTmp}/srlink/a" "/etc/cbv-test-no" "${ceSr}/nothere" "${ceSr}/a"$'\n'"b"; do
	if fSafeRm "${ceP}" 2>/dev/null; then ceRefused+="took:${ceP} "; fi
done
fSafeRm "${ceSr}" "${ceSr}/c" 2>/dev/null && ceRefused+="took:two "
fSafeRmUnder "${ceSr}" "${ceSr}" 2>/dev/null && ceRefused+="took:parent "
fSafeRmUnder "${ceSr}" "${ceRealTmp}/sr2" 2>/dev/null && ceRefused+="took:outside "
fSafeRmUnder / /cbv-test-no 2>/dev/null && ceRefused+="took:root "
fSafeRmUnder "${ceRealTmp}" "${ceRealTmp}/srlink" 2>/dev/null && ceRefused+="took:underlink "
{ [[ -z "${ceRefused}" && -d "${ceSr}/a" && -d "${ceRealTmp}/sr2" ]] && fSafeRm "${ceSr}/a" && fSafeRmUnder "${ceSr}" "${ceSr}/c" && [[ ! -e "${ceSr}/a" && ! -e "${ceSr}/c" && -d "${ceSr}" ]]; } \
	&& _pass dee7w "safe-rm refuses bad paths and links, and removes good ones" || _fail dee7w "safe-rm refuses bad paths and links, and removes good ones" "[${ceRefused}] $(find "${ceSr}" -mindepth 1 | tr '\n' ' ')"
rm -f "${ceRealTmp}/srlink"; rmdir "${ceSr}" "${ceRealTmp}/sr2" 2>/dev/null || true

## The harness runs its perf section, and skips the packaging rebuilds, as
## --quick says. A plain -y run also keeps its plan and progress lines; -q drops them.
fCeRun -y; ceKnobsFull="${ceKnobs}"; ceOutFull="${ceOut}"
fCeRun -y --quick; ceKnobsQuick="${ceKnobs}"
for ceName in Full Quick; do
	ceVar="ceKnobs${ceName}"; ceWant=1; [[ "${ceName}" == Quick ]] && ceWant=0
	grep -qxF "CICDTEST_DO_PERF=${ceWant}" <<<"${!ceVar}" && _pass ddgmg "harness perf section asked for: ${ceName} run, ${ceWant}" \
		|| _fail ddgmg "harness perf section asked for: ${ceName} run, ${ceWant}" "knobs=[${!ceVar}]"
done
{ grep -qxF "CICDTEST_QUICK=1" <<<"${ceKnobsQuick}" && grep -qxF "CICDTEST_QUICK=0" <<<"${ceKnobsFull}"; } && _pass ddgmh "--quick reaches the harness" \
	|| _fail ddgmh "--quick reaches the harness" "full=[${ceKnobsFull}] quick=[${ceKnobsQuick}]"
## A plain run has the long tests, and --quick leaves them out unless --long
## is named too, before or after it.
ceLong=""
for ceArgs in "-y" "-y --quick" "-y --quick --long" "-y --long --quick"; do
	fCeRun ${ceArgs}; ceLong+="$(grep -oxE 'CICDTEST_DO_LONGTEST=[01]' <<<"${ceKnobs}" || echo none);"
done
[[ "${ceLong}" == "CICDTEST_DO_LONGTEST=1;CICDTEST_DO_LONGTEST=0;CICDTEST_DO_LONGTEST=1;CICDTEST_DO_LONGTEST=1;" ]] && _pass de54e "long tests: plain on, --quick off, --long back on" \
	|| _fail de54e "long tests: plain on, --quick off, --long back on" "got=[${ceLong}]"

## --quick still cross-compiles, and --no-cross wins in either order.
fTreeGone "${ceRepo}/dist"; CE_CROSS=1 fCeRun -y --quick; ceQuickCross=0
{ ((ceRc == 0)) && [[ -f "${ceRepo}/dist/cbv-test-windows-x86_64.exe" && "${ceOut}" == *"OK: release artifacts"* ]]; } && ceQuickCross=1
fTreeGone "${ceRepo}/dist"; CE_CROSS=1 fCeRun -y --no-cross --quick; ceNoCross="${ceRc}"
CE_CROSS=1 fCeRun -y --quick --no-cross
{ ((ceQuickCross && ceNoCross == 0 && ceRc == 0)) && [[ ! -e "${ceRepo}/dist" && "${ceOut}" == *"Cross + package (--no-cross)"* && "${ceOut}" != *"Starting Cross"* ]]; } && _pass de54f "--quick cross-compiles, --no-cross wins" \
	|| _fail de54f "--quick cross-compiles, --no-cross wins" "quick made it: ${ceQuickCross}; $(fCeTail)"
fTreeGone "${ceRepo}/dist"

## A plain run has the leak checks, -q included, and --quick leaves them out unless
## --leakcheck is named too, before or after it. The backlog quick run never runs them.
ceLeak=""
for ceArgs in "-y" "-q" "-y --quick" "-y --quick --leakcheck" "-y --leakcheck --quick" "--backlog-run-quick"; do
	fCeRun ${ceArgs}; ceLeak+="$(grep -cxE "race-ran|soak-ran ${ceRepo}/soak|codeql-ran ${ceRepo}/codeql/codeql_[0-9]{8}-[0-9]{6}\.sarif" <<<"${ceOut}" || true);"
done
{ [[ "${ceLeak}" == "3;3;0;3;3;0;" && -d "${ceRepo}/soak" && -d "${ceRepo}/codeql" ]]; } && _pass de550 "leak checks: plain on, --quick off, --leakcheck back on, not in the backlog quick run" \
	|| _fail de550 "leak checks: plain on, --quick off, --leakcheck back on, not in the backlog quick run" "got=[${ceLeak}] $(fCeTail)"
## --no-leakcheck drops them from a full run, and the last of the pair wins.
ceNoLeak=""
for ceArgs in "-y --no-leakcheck" "-y --leakcheck --no-leakcheck" "-y --no-leakcheck --leakcheck"; do
	fCeRun ${ceArgs}; ceNoLeak+="${ceRc}:$(grep -cxE "race-ran|soak-ran ${ceRepo}/soak|codeql-ran ${ceRepo}/codeql/codeql_[0-9]{8}-[0-9]{6}\.sarif" <<<"${ceOut}" || true);"
done
[[ "${ceNoLeak}" == "0:0;0:0;0:3;" ]] && _pass de5d7 "--no-leakcheck skips the leak checks, last flag wins" \
	|| _fail de5d7 "--no-leakcheck skips the leak checks, last flag wins" "got=[${ceNoLeak}] $(fCeTail)"
## Each leak check runs by its length: fast in every run, slow in a plain run
## and --long, hours only with --long. A length that isn't one of those stops it.
fCeLeaks(){ local l=""; grep -q '^race-ran ' <<<"${ceOut}" && l+=r; grep -q '^soak-ran ' <<<"${ceOut}" && l+=s; grep -q '^codeql-ran ' <<<"${ceOut}" && l+=c; printf '%s' "${l:--}"; }
ceLens=""
for ceArgs in "-y --quick" "--backlog-run-quick" "-y" "--backlog-run-full" "-y --long" "-y --quick --long"; do
	CE_LEAK_LEN=hours fCeRun ${ceArgs}; ceLens+="${ceRc}:$(fCeLeaks);"
done
CE_LEAK_LEN=weekly fCeRun -y
{ [[ "${ceLens}" == "0:r;0:r;0:rs;0:rs;0:rsc;0:rsc;" ]] && ((ceRc == 2)) && [[ "${ceOut}" == *"LEAK_LENGTH[codeql] is weekly, not fast, slow or hours"* ]]; } \
	&& _pass dee8q "leak checks by length: fast always, slow in a plain run, hours with --long" \
	|| _fail dee8q "leak checks by length: fast always, slow in a plain run, hours with --long" "got=[${ceLens}] $(fCeTail)"
## --leakcheck adds every length, --no-leakcheck drops every one, and of the two
## the last one named wins.
ceLens=""
for ceArgs in "-y --quick --leakcheck" "--backlog-run-quick --leakcheck" "-y --long --no-leakcheck" "--backlog-run-quick --no-leakcheck" "-y --no-leakcheck --leakcheck" "-y --leakcheck --no-leakcheck"; do
	CE_LEAK_LEN=hours fCeRun ${ceArgs}; ceLens+="${ceRc}:$(fCeLeaks);"
done
[[ "${ceLens}" == "0:rsc;0:rsc;0:-;0:-;0:rsc;0:-;" ]] && _pass dee8r "--leakcheck adds every leak check, --no-leakcheck drops every one" \
	|| _fail dee8r "--leakcheck adds every leak check, --no-leakcheck drops every one" "got=[${ceLens}] $(fCeTail)"
## goleak is in the unit tests, so --no-leakcheck builds them with the tag that drops it.
CE_LEAK_LEN=hours fCeRun -y; ceUnitOn="$(grep '^unit-ran ' <<<"${ceOut}" || true)"
CE_LEAK_LEN=hours fCeRun -y --no-leakcheck
{ ((ceRc == 0)) && [[ -n "${ceUnitOn}" && "${ceUnitOn}" != *"-tags="* ]] && grep -qE '^unit-ran GOFLAGS=.* -tags=noleakcheck \./\.\.\.$' <<<"${ceOut}" \
	&& [[ "${ceOut}" == *"OK: unit tests, without goleak (--no-leakcheck)"* ]]; } && _pass dee8s "--no-leakcheck runs the unit tests without goleak" \
	|| _fail dee8s "--no-leakcheck runs the unit tests without goleak" "on=[${ceUnitOn}] $(fCeTail)"
## In a backlog quick run the race run takes the Go areas named, and none is no race run.
CE_AREAS=1 CE_LEAK_LEN=hours fCeRun --backlog-run-quick pkga; ceRaceA="${ceRc}:$(grep '^race-ran ' <<<"${ceOut}" || true)"
CE_AREAS=1 CE_LEAK_LEN=hours fCeRun --backlog-run-quick alpha
{ [[ "${ceRaceA}" == "0:race-ran ./pkga" ]] && ((ceRc == 0)) && ! grep -q '^race-ran' <<<"${ceOut}" && [[ "${ceOut}" == *"race leak check skipped (no Go area named)"* ]]; } \
	&& _pass dee8t "backlog quick run: the race run takes the Go areas named" \
	|| _fail dee8t "backlog quick run: the race run takes the Go areas named" "pkga=[${ceRaceA}] $(fCeTail)"
## -race needs cgo. Without it the race run warns and the soak test still runs,
## except where every tool must be there.
CE_RACE_PROBE=false fCeRun -y --quick --leakcheck; ceNoCgo=0
{ ((ceRc == 0)) && [[ "${ceOut}" == *"WARNING: race detector skipped"* ]] && grep -q '^soak-ran ' <<<"${ceOut}" && ! grep -qx 'race-ran' <<<"${ceOut}"; } && ceNoCgo=1
CE_RACE_PROBE=false CE_NO_SKIP=1 fCeRun -y --quick --leakcheck
{ ((ceNoCgo && ceRc == 1)) && [[ "${ceOut}" == *"FAILED: race detector skipped"* ]]; } && _pass de552 "race detector without cgo" \
	|| _fail de552 "race detector without cgo" "warned=${ceNoCgo} $(fCeTail)"
## CodeQL is a leak check too: --quick drops it and --leakcheck brings it back,
## with the SARIF going to its own artifact dir.
fCeRun -y --quick; ceCqQuick="${ceOut}"
fCeRun -y --quick --leakcheck
{ ((ceRc == 0)) && ! grep -q '^codeql-ran' <<<"${ceCqQuick}" && grep -qE "^codeql-ran ${ceRepo}/codeql/codeql_[0-9-]+\.sarif$" <<<"${ceOut}" \
	&& [[ "${ceOut}" == *"OK: CodeQL clean, SARIF in codeql/"* ]]; } && _pass de55f "CodeQL runs under --leakcheck, not under --quick" \
	|| _fail de55f "CodeQL runs under --leakcheck, not under --quick" "$(fCeTail)"
## Any CodeQL result fails the stage, with its own message.
CE_CODEQL_RC=1 fCeRun -y --quick --leakcheck
{ ((ceRc == 1)) && [[ "${ceOut}" == *"FAILED: CodeQL found something"* && "${ceOut}" != *"CICD ABORTED"* ]]; } && _pass de55g "CodeQL result fails the stage" \
	|| _fail de55g "CodeQL result fails the stage" "$(fCeTail)"
## It's only in the image, so a host run warns and goes on, and the container fails.
CE_CODEQL_PROBE=false fCeRun -y --quick --leakcheck; ceNoCq=0
{ ((ceRc == 0)) && [[ "${ceOut}" == *"WARNING: CodeQL skipped"* ]] && ! grep -q '^codeql-ran' <<<"${ceOut}"; } && ceNoCq=1
CE_CODEQL_PROBE=false CE_NO_SKIP=1 fCeRun -y --quick --leakcheck
{ ((ceNoCq && ceRc == 1)) && [[ "${ceOut}" == *"FAILED: CodeQL skipped"* ]]; } && _pass de55h "CodeQL missing: warns here, fails in the container" \
	|| _fail de55h "CodeQL missing: warns here, fails in the container" "warned=${ceNoCq} $(fCeTail)"

## The vendor and interop pin checks and govulncheck reach another host, so
## --quick leaves them out.
CE_NET=1 fCeRun -y; ceNetFull="$(grep -oE '^(vendor|interop|vuln)-net$' <<<"${ceOut}" | tr '\n' ' ' || true)"
CE_NET=1 fCeRun -y --quick; ceNetQuick="$(grep -oE '^(vendor|interop|vuln)-net$' <<<"${ceOut}" | tr '\n' ' ' || true)"
{ ((ceRc == 0)) && [[ "${ceNetFull}" == "vendor-net interop-net vuln-net " && -z "${ceNetQuick}" ]]; } && _pass de54g "--quick skips checks that reach another host" \
	|| _fail de54g "--quick skips checks that reach another host" "full=[${ceNetFull}] quick=[${ceNetQuick}] $(fCeTail)"

fCeRun -q
{ ((ceRc == 0)) && [[ "${ceOutFull}" == *"Repo root ..."* && "${ceOut}" != *"Repo root ..."* && "${ceOut}" == *"Turned off ..........: "* \
	&& "${ceOut}" == *"; Starting Tests ]"* && "${ceOut}" == *"; PASS Tests ]"* && "${ceOut}" == *"OK: integration harness"* ]]; } && _pass ddgmj "-q output" \
	|| _fail ddgmj "-q output" "$(fCeTail)"

## Step output: a rule, a Starting line, the output and a PASS or FAIL line,
## each with the time and "Step N of M", and blank lines between. A step that's
## off isn't counted, and the first section says what turned it off.
CE_NET=1 CE_CROSS=1 CE_DEST="${ceDir}/home/bin" fCeRun -y; ceSteps="$(fCeSteps)"
{ ((ceRc == 0)) && [[ "${ceSteps}" == "1/5 Pins PASS;2/5 Native build PASS;3/5 Tests PASS;4/5 Cross + package PASS;5/5 Dogfood PASS;" ]] \
	&& [[ "${ceOut}" == *"[ "*": cbv-test local CI/CD: 5 steps ]"* && "${ceOut}" == *"[ "*": cbv-test CI/CD: done. ]" ]]; } \
	&& _pass dedpn "step lines: rule, time, Step N of M, PASS, blank lines" \
	|| _fail dedpn "step lines: rule, time, Step N of M, PASS, blank lines" "steps=[${ceSteps}] $(fCeTail)"
fTreeGone "${ceRepo}/dist"
CE_NET=1 CE_CROSS=1 fCeRun -y --quick --no-cross; ceSteps="$(fCeSteps)"
ceOffAt="$(grep -n '^Turned off \.\.\.' "${CBT_OUT}" | cut -d: -f1 || true)"; ceStartAt="$(grep -n '; Starting ' "${CBT_OUT}" | head -1 | cut -d: -f1 || true)"
{ ((ceRc == 0)) && [[ "${ceSteps}" == "1/2 Native build PASS;2/2 Tests PASS;" && -n "${ceOffAt}" && -n "${ceStartAt}" ]] && ((ceOffAt < ceStartAt)) \
	&& [[ "${ceOut}" == *"Turned off ..........: Pins (--quick)"$'\n'"                       Format (no FMT_CMD in config.bash)"$'\n'* ]] \
	&& [[ "${ceOut}" == *$'\n'"                       Profiler (--quick)"$'\n'"                       Cross + package (--no-cross)"$'\n'* ]] \
	&& [[ "${ceOut}" == *$'\n'"                       Demo gif (--quick)"$'\n'* && "${ceOut}" == *"cbv-test local CI/CD: 2 steps ]"* ]]; } \
	&& _pass dedpp "steps turned off aren't counted, and the first section says why" \
	|| _fail dedpp "steps turned off aren't counted, and the first section says why" "steps=[${ceSteps}] $(fCeTail)"
## A step that fails, by its own check or by an error that stops the run, ends
## on FAIL, and the run ends on a blank line.
FAKE_FUZZ="find" fCeRun -y; ceStepsFind="$(fCeSteps)"; ceRcFind="${ceRc}"
CE_BUILD_FAIL=1 fCeRun -y; ceSteps="$(fCeSteps)"
{ ((ceRcFind == 1 && ceRc == 1)) && [[ "${ceStepsFind}" == "1/2 Native build PASS;2/2 Tests FAIL;" && "${ceSteps}" == "1/2 Native build FAIL;" && "${ceOut}" == *"CICD ABORTED"* ]]; } \
	&& _pass dedpq "a failed step ends on FAIL" \
	|| _fail dedpq "a failed step ends on FAIL" "find=[${ceStepsFind}] abort=[${ceSteps}] $(fCeTail)"
## A failed run keeps its log past the rotation, and a passing one doesn't.
CE_LOGDIR=lintlog fCeRun -y; ceLogs=("${ceDir}/repo/lintlog"/failed_*.log); ceLogOk=0; [[ -e "${ceLogs[0]}" ]] && ceLogOk=${#ceLogs[@]}
CE_LOGDIR=lintlog CE_BUILD_FAIL=1 fCeRun -y; ceLogs=("${ceDir}/repo/lintlog"/failed_*.log); ceLogBad=0; [[ -e "${ceLogs[0]}" ]] && ceLogBad=${#ceLogs[@]}
ceLogFile="${ceLogs[0]}"
{ [[ "${ceLogOk}" == 0 && "${ceLogBad}" == 1 && -n "${ceLogFile}" ]] && grep -q "CICD ABORTED" "${ceLogFile}"; } \
	&& _pass deh07 "a failed run keeps its log" \
	|| _fail deh07 "a failed run keeps its log" "ok=${ceLogOk} bad=${ceLogBad} file=[${ceLogFile}]"
## Retired 2026-10-25 by the standard flags reset item: --gate is now another
## name for --backlog-run-quick, which runs the main pipeline's steps. dedr8,
## dedr9 and dedra check those.
#fCeRun --gate; ceSteps="$(fCeSteps)"
#{ ((ceRc == 0)) && [[ "${ceSteps}" == "1/1 Unit tests PASS;" && "${ceOut}" == *": Merge gate: 1 step ]"* ]] \
#	&& [[ "${ceOut}" == *"Turned off ..........: Format check (no FMT_CHECK_CMD in config.bash)"$'\n'"                       Lint (no VET_CMD in config.bash)"* ]]; } \
#	&& _pass dedpv "gate steps" \
#	|| _fail dedpv "gate steps" "steps=[${ceSteps}] $(fCeTail)"

## --list shows the steps a run with the other flags would take, what's off and
## why, and the areas, with a * on the ones a quick run takes. It runs nothing.
fCeRun --list --merge-gate
{ ((ceRc == 0)) && [[ -z "${ceKnobs}" && -z "${ceTmp}" && "${ceOut}" != *"; Starting "* ]] \
	&& [[ "${ceOut}" == *": cbv-test --merge-gate: 2 steps ]"$'\n''  1  Native build'$'\n''  2  Tests'$'\n'"Turned off ..........: "* ]] \
	&& [[ "${ceOut}" == *"Dogfood (--merge-gate)"* && "${ceOut}" == *"Backup + publish (--merge-gate)"* && "${ceOut}" == *"Format (--merge-gate)"* ]] \
	&& grep -qxE '  \* go +the Go unit tests, every package' <<<"${ceOut}" && grep -qxE '    pkgb +the Go unit tests in \./sub/pkgb' <<<"${ceOut}" \
	&& grep -qxE '  \* alpha +harness: Alpha one' <<<"${ceOut}" && grep -qxE '    beta +harness: Beta one; Beta two' <<<"${ceOut}"; } \
	&& _pass dedr7 "--list shows the steps and areas, and runs nothing" \
	|| _fail dedr7 "--list shows the steps and areas, and runs nothing" "$(fCeTail)"

## --backlog-run-quick with no area runs QUICK_AREAS: the format check, lint,
## every Go package and the alpha harness area, as a quick run with no pins,
## cross builds, fuzz, leak checks or checks that reach another host.
fTreeGone "${ceRepo}/dist"; CE_AREAS=1 CE_CROSS=1 CE_NET=1 fCeRun --backlog-run-quick; ceSteps="$(fCeSteps)"
{ ((ceRc == 0)) && [[ "${ceSteps}" == "1/4 Format check PASS;2/4 Native build PASS;3/4 Lint PASS;4/4 Tests PASS;" && ! -e "${ceRepo}/dist" ]] \
	&& grep -qxF "CICDTEST_AREAS=alpha" <<<"${ceKnobs}" && grep -qxF "CICDTEST_QUICK=1" <<<"${ceKnobs}" && grep -qxF "CICDTEST_DO_LONGTEST=0" <<<"${ceKnobs}" \
	&& grep -qxF "unit-ran ./..." <<<"${ceOut}" && ! grep -qE '^(race-ran|soak-ran|codeql-ran|vendor-net|interop-net|vuln-net)|\(fuzz, ' <<<"${ceOut}" \
	&& [[ "${ceOut}" == *"Pins (--backlog-run-quick)"* && "${ceOut}" == *"Cross + package (--backlog-run-quick)"* ]]; } \
	&& _pass dedr8 "--backlog-run-quick with no area runs QUICK_AREAS, and only quick checks" \
	|| _fail dedr8 "--backlog-run-quick with no area runs QUICK_AREAS, and only quick checks" "steps=[${ceSteps}] knobs=[${ceKnobs}] $(fCeTail)"
## Named areas run only themselves: a Go package narrows the unit tests, a
## harness area goes to the harness, and a step none of them asks for is off.
## A name that isn't an area stops the run before it starts.
CE_AREAS=1 fCeRun --backlog-run-quick beta pkgb -q; ceNamed="${ceRc}:$(fCeSteps):$(grep -xF 'CICDTEST_AREAS=beta' <<<"${ceKnobs}" || true):$(grep -x 'unit-ran .*' <<<"${ceOut}" || true)"
ceNamedOff=0; [[ "${ceOut}" == *"Format check (not in the areas named)"$'\n'*"Lint (not in the areas named)"* ]] && ceNamedOff=1
CE_AREAS=1 fCeRun --backlog-run-quick lint; ceLint="${ceRc}:$(fCeSteps):${ceKnobs}:$(grep -c 'unit-ran' <<<"${ceOut}" || true)"
ceLintOff=0; [[ "${ceOut}" == *"Native build (no harness area named)"* && "${ceOut}" == *"Tests (no test area named)"* ]] && ceLintOff=1
fCeRun --backlog-run-quick nope
{ [[ "${ceNamed}" == "0:1/2 Native build PASS;2/2 Tests PASS;:CICDTEST_AREAS=beta:unit-ran ./sub/pkgb" && "${ceLint}" == "0:1/1 Lint PASS;::0" ]] && ((ceNamedOff && ceLintOff)) \
	&& ((ceRc == 2)) && [[ "${ceOut}" == "unknown area: nope (--list shows them)" ]]; } \
	&& _pass dedr9 "--backlog-run-quick runs only the areas named" \
	|| _fail dedr9 "--backlog-run-quick runs only the areas named" "named=[${ceNamed}] off=${ceNamedOff} lint=[${ceLint}] off=${ceLintOff} $(fCeTail)"

## --gate and --ci are other names, and say so in one line. --slow is --long.
## Two of the three runs can't go together.
CE_AREAS=1 fCeRun --backlog-run-quick; ceQuickSteps="$(fCeSteps)"
CE_AREAS=1 fCeRun --gate; ceAlias="$(fCeSteps)|$(grep -cxE '\[ NOTE: --gate is another name for --backlog-run-quick \]' <<<"${ceOut}" || true)|"
CE_AREAS=1 fCeRun --merge-gate; ceGateSteps="$(fCeSteps)"
CE_AREAS=1 fCeRun --ci; ceAlias+="$(fCeSteps)|$(grep -cxE '\[ NOTE: --ci is another name for --merge-gate \]' <<<"${ceOut}" || true)|"
fCeRun -y --quick --slow; ceAlias+="$(grep -xE 'CICDTEST_DO_LONGTEST=[01]' <<<"${ceKnobs}" || true)|"
fCeRun --merge-gate --backlog-run-quick; ceAlias+="${ceRc}:${ceOut}"
[[ "${ceAlias}" == "${ceQuickSteps}|1|${ceGateSteps}|1|CICDTEST_DO_LONGTEST=1|2:pick one of --backlog-run-quick, --backlog-run-full and --merge-gate" \
	&& "${ceGateSteps}" == "1/4 Format check PASS;2/4 Native build PASS;3/4 Lint PASS;4/4 Tests PASS;" ]] \
	&& _pass dedra "--gate, --ci and --slow are other names" \
	|| _fail dedra "--gate, --ci and --slow are other names" "got=[${ceAlias}] gate=[${ceGateSteps}]"

## The other hosts are a step of their own, from REMOTE_CMD, after the cross
## builds. --no-remote turns it off and says so, and so does the quick run.
ceRemote=""
for ceArgs in "-y" "-y --no-remote" "--backlog-run-quick" "--merge-gate"; do
	CE_REMOTE=1 fCeRun ${ceArgs}; ceRemote+="${ceRc}:$(grep -cx remote-ran <<<"${ceOut}" || true):$(grep -oE '(Step [0-9]+ of [0-9]+; PASS Other hosts|Other hosts \([^)]*\))' <<<"${ceOut}" | head -1 || true);"
done
fCeRun -y; ceRemote+="$(grep -oE 'Other hosts \([^)]*\)' <<<"${ceOut}" || true);"
[[ "${ceRemote}" == "0:1:Step 3 of 3; PASS Other hosts;0:0:Other hosts (--no-remote);0:0:Other hosts (--backlog-run-quick);0:1:Step 3 of 3; PASS Other hosts;Other hosts (no REMOTE_CMD in config.bash);" ]] \
	&& _pass dedrb "other hosts step, and --no-remote" \
	|| _fail dedrb "other hosts step, and --no-remote" "got=[${ceRemote}] $(fCeTail)"

## The step hands REMOTE_CMD the hold command as --wrap words, then the boxes,
## and is off when REMOTE_HOSTS is there but empty.
ceRemote=""
CE_REMOTE_HOSTS=1 fCeRun -y; ceRemote+="${ceRc}:$(grep '^remote-args' <<<"${ceOut}" || true);"
CE_REMOTE_HOSTS=none fCeRun -y; ceRemote+="${ceRc}:$(grep -oE 'Other hosts \([^)]*\)' <<<"${ceOut}" || true)"
[[ "${ceRemote}" == "0:remote-args 0 --wrap hold --wrap {} --wrap -- vmA|freebsd-x86_64|a@box;0:Other hosts (no boxes in nowhere.bash)" ]] \
	&& _pass dee75 "other hosts step gets the boxes and the hold" \
	|| _fail dee75 "other hosts step gets the boxes and the hold" "got=[${ceRemote}] $(fCeTail)"

## The runner itself, against stand-ins: an ssh that runs the command here, with
## the box's temp root in a folder of its own, and a hold that writes down its box.
## A run folder of ours from 2020 is stale, and keep isn't ours.
rhDir="${CBT_TMP}/rh"; rhBox="${rhDir}/box/cbv"
mkdir -p "${rhDir}/bin" "${rhDir}/dist" "${rhBox}/20200101-000000_001" "${rhBox}/keep"
cat >"${rhDir}/bin/ssh" <<'EOF'
#!/bin/sh
while [ "$1" = -o ]; do shift 2; done
case "$1" in gone@*) exit 255 ;; esac
case "$1" in root@*) shift; c="$(printf '%s' "$*" | sed "s,'/usr/,'$RH_ROOT/usr/,g")"; PATH="$RH_FAKE:$PATH" TMPDIR="$RH_BOX" exec sh -c "$c" ;; esac
shift
TMPDIR="$RH_BOX" PATH="${RH_PATH:+$RH_PATH:}$PATH" exec sh -c "$*"
EOF
## pkg as root on the box, over a folder of its own. Its package is the stub.
mkdir -p "${rhDir}/fake"
cat >"${rhDir}/fake/pkg" <<'EOF'
#!/bin/sh
r="$RH_ROOT/usr/local"
case "$1" in
	info) [ -e "$RH_ROOT/installed" ] ;;
	add) echo add >>"$RH_PKG_LOG"; mkdir -p "$r/bin" "$r/share/licenses/cbv" && cp "$2" "$r/bin/cbv" && chmod +x "$r/bin/cbv" && : >"$r/share/licenses/cbv/license.md" && : >"$RH_ROOT/installed" ;;
	delete) echo delete >>"$RH_PKG_LOG"; [ -z "${RH_PKG_KEEP:-}" ] || exit 0; rm -f "$RH_ROOT/installed" "$r/bin/cbv" "$r/share/licenses/cbv/license.md" && rmdir "$r/share/licenses/cbv" ;;
esac
EOF
## dpkg the same way, for a .deb.
cat >"${rhDir}/fake/dpkg" <<'EOF'
#!/bin/sh
r="$RH_ROOT/usr"
case "$1" in
	-s) [ -e "$RH_ROOT/installed" ] ;;
	-i) echo add >>"$RH_PKG_LOG"; mkdir -p "$r/bin" "$r/share/doc/cbv" && cp "$2" "$r/bin/cbv" && chmod +x "$r/bin/cbv" && : >"$r/share/doc/cbv/copyright" && : >"$RH_ROOT/installed" ;;
	-P) echo delete >>"$RH_PKG_LOG"; [ -z "${RH_PKG_KEEP:-}" ] || exit 0; rm -f "$RH_ROOT/installed" "$r/bin/cbv" "$r/share/doc/cbv/copyright" && rmdir "$r/share/doc/cbv" ;;
esac
EOF
printf '%s\n' '#!/bin/sh' 'echo "hold $1" >>"$RH_HOLDS"' 'if [ -n "${RH_HOLD_RC:-}" ]; then exit "$RH_HOLD_RC"; fi' 'shift 2' 'exec "$@"' >"${rhDir}/bin/hold"
## The stubs' --version line is a real one's shape, for install.bash's current check.
printf '%s\n' '#!/bin/sh' 'if [ "$1" = --version ]; then echo "convert-base-v2 v9.9.9 build stub"; else echo "stub $*"; fi' >"${rhDir}/ref"
printf '%s\n' '#!/bin/sh' 'if [ "$1" = --version ]; then echo "convert-base-v2 v9.9.9 build stub"; else echo "stub${RH_ODD:-} $*"; fi' >"${rhDir}/dist/cbv-freebsd-x86_64"
cp "${rhDir}/dist/cbv-freebsd-x86_64" "${rhDir}/dist/cbv-9.9.9-freebsd-x86_64.pkg"
cp "${rhDir}/dist/cbv-freebsd-x86_64" "${rhDir}/dist/cbv-darwin-x86_64"
cp "${rhDir}/dist/cbv-freebsd-x86_64" "${rhDir}/dist/cbv-linux-arm64"
cp "${rhDir}/dist/cbv-freebsd-x86_64" "${rhDir}/dist/cbv_9.9.9_arm64.deb"
## A Mac, as far as install.bash can tell.
mkdir -p "${rhDir}/mac"
printf '%s\n' '#!/bin/sh' 'case "$1" in -s) echo Darwin ;; -m) echo x86_64 ;; *) echo Darwin x86_64 ;; esac' >"${rhDir}/mac/uname"
chmod +x "${rhDir}/bin/ssh" "${rhDir}/bin/hold" "${rhDir}/ref" "${rhDir}/dist/cbv-freebsd-x86_64" "${rhDir}/dist/cbv-darwin-x86_64" "${rhDir}/dist/cbv-linux-arm64" "${rhDir}/fake/pkg" "${rhDir}/fake/dpkg" "${rhDir}/mac/uname"
fRhRun(){
	local run; run="$(mktemp -d "${rhDir}/run.XXXXXX")"; : >"${rhDir}/holds"; mkdir -p "${rhBox}/20200101-000000_001"; touch -d 2020-01-01 "${rhBox}/20200101-000000_001"; rhRc=0
	rhRoot="$(mktemp -d "${rhDir}/root.XXXXXX")"; : >"${rhDir}/pkglog"
	[[ -z "${RH_PRE:-}" ]] || { mkdir -p "${rhRoot}/usr/local/bin"; : >"${rhRoot}/${RH_PRE}"; }
	rhOut="$(RH_ROOT="${rhRoot}" RH_FAKE="${rhDir}/fake" RH_PKG_LOG="${rhDir}/pkglog" RH_BOX="${rhDir}/box${RH_SLASH:-}" RH_HOLDS="${rhDir}/holds" CICD_SSH="${rhDir}/bin/ssh" CICD_APP=cbv CICD_DIST="${rhDir}/dist" CICD_REF_BIN="${rhDir}/ref" \
		CICD_RUN_TMP="${run}" CICD_CROSS_RAN=1 bash "${meDir}/utility/remote-hosts.bash" --wrap "${rhDir}/bin/hold" --wrap '{}' --wrap -- "$@" 2>&1)" || rhRc=$?
	rhHolds="$(tr '\n' ',' <"${rhDir}/holds")"; rhLeft="$(cd "${rhBox}" && printf '%s,' *)"
	rhPkg="$(tr '\n' ',' <"${rhDir}/pkglog")"; rhLeftRoot="$(cd "${rhRoot}" && find . -mindepth 1 ! -type d | sort | tr '\n' ',')"
}
fRhRun 'vmA|freebsd-x86_64|a@box'
[[ "${rhRc}" == 0 && "${rhHolds}" == "hold vmA," && "${rhLeft}" == "keep," ]] && grep -qxF 'PASS dee6x freebsd-x86_64 on vmA' <<<"${rhOut}" \
	&& grep -qE '^vmA: work folder .*/box/cbv/[0-9]{8}-[0-9]{6}_001$' <<<"${rhOut}" \
	&& _pass dee71 "other hosts: a box runs inside its hold, and its folders are removed" \
	|| _fail dee71 "other hosts: a box runs inside its hold, and its folders are removed" "rc=${rhRc} holds=[${rhHolds}] left=[${rhLeft}] out=[${rhOut}]"
fRhRun 'vmGone|freebsd-x86_64|gone@box' 'vmA|freebsd-x86_64|a@box'
[[ "${rhRc}" == 0 && "${rhHolds}" == "hold vmGone,hold vmA," ]] && grep -qxF 'SKIP dee6x freebsd-x86_64 on vmGone, no answer' <<<"${rhOut}" \
	&& grep -qxF 'WARNING: vmGone skipped, no answer' <<<"${rhOut}" && grep -qxF 'PASS dee6x freebsd-x86_64 on vmA' <<<"${rhOut}" \
	&& _pass dee72 "other hosts: a box that doesn't answer is a SKIP, and the rest go on" \
	|| _fail dee72 "other hosts: a box that doesn't answer is a SKIP, and the rest go on" "rc=${rhRc} holds=[${rhHolds}] out=[${rhOut}]"
RH_HOLD_RC=3 fRhRun 'vmA|freebsd-x86_64|a@box'
[[ "${rhRc}" == 0 ]] && grep -qxF "SKIP dee6x freebsd-x86_64 on vmA, couldn't have it (exit 3)" <<<"${rhOut}" && grep -q '^WARNING: vmA skipped' <<<"${rhOut}" \
	&& _pass dee73 "other hosts: a box the hold can't have is a SKIP" \
	|| _fail dee73 "other hosts: a box the hold can't have is a SKIP" "rc=${rhRc} out=[${rhOut}]"
RH_ODD=-odd fRhRun 'vmA|freebsd-x86_64|a@box'
[[ "${rhRc}" == 1 && "${rhLeft}" == "keep," ]] && grep -qxF 'FAIL dee6x freebsd-x86_64 on vmA' <<<"${rhOut}" && grep -qxF '> stub-odd 255 16' <<<"${rhOut}" \
	&& _pass dee74 "other hosts: answers that differ from the native build fail" \
	|| _fail dee74 "other hosts: answers that differ from the native build fail" "rc=${rhRc} left=[${rhLeft}] out=[${rhOut}]"
## The package, where a root login is given: added, run, removed, and nothing left.
fRhRun 'vmA|freebsd-x86_64|a@box|root@box'
[[ "${rhRc}" == 0 && "${rhPkg}" == "add,delete," && -z "${rhLeftRoot}" && "${rhLeft}" == "keep," ]] && grep -qxF 'PASS dee9x freebsd-x86_64 package on vmA' <<<"${rhOut}" \
	&& grep -qxF 'PASS dee6x freebsd-x86_64 on vmA' <<<"${rhOut}" \
	&& _pass dee9y "other hosts: the package is installed, runs, and is removed" \
	|| _fail dee9y "other hosts: the package is installed, runs, and is removed" "rc=${rhRc} pkg=[${rhPkg}] root left=[${rhLeftRoot}] left=[${rhLeft}] out=[${rhOut}]"
## Somebody's install, or a binary in its place, is left alone. No root login is a SKIP.
rhGuard=""
RH_PRE=installed fRhRun 'vmA|freebsd-x86_64|a@box|root@box'
[[ "${rhRc}" == 0 && -z "${rhPkg}" && "${rhLeftRoot}" == "./installed," ]] && grep -qxF "SKIP dee9x freebsd-x86_64 package on vmA, cbv is already installed on vmA, so it's left alone" <<<"${rhOut}" || rhGuard+="installed: rc=${rhRc} pkg=[${rhPkg}] root=[${rhLeftRoot}] out=[${rhOut}] "
RH_PRE=usr/local/bin/cbv fRhRun 'vmA|freebsd-x86_64|a@box|root@box'
[[ "${rhRc}" == 0 && -z "${rhPkg}" && "${rhLeftRoot}" == "./usr/local/bin/cbv," ]] && grep -qxF "SKIP dee9x freebsd-x86_64 package on vmA, /usr/local/bin/cbv on vmA isn't from the package, so it's left alone" <<<"${rhOut}" || rhGuard+="binary: rc=${rhRc} pkg=[${rhPkg}] root=[${rhLeftRoot}] out=[${rhOut}] "
fRhRun 'vmA|freebsd-x86_64|a@box'
[[ "${rhRc}" == 0 && -z "${rhPkg}" ]] && grep -qxF 'SKIP dee9x freebsd-x86_64 package on vmA, no root login for vmA' <<<"${rhOut}" || rhGuard+="no root: rc=${rhRc} out=[${rhOut}] "
[[ -z "${rhGuard}" ]] && _pass dee9z "other hosts: an install already there is left alone, and no root login is a SKIP" \
	|| _fail dee9z "other hosts: an install already there is left alone, and no root login is a SKIP" "${rhGuard}"
## A package that won't go away fails.
RH_PKG_KEEP=1 fRhRun 'vmA|freebsd-x86_64|a@box|root@box'
[[ "${rhRc}" == 1 && "${rhPkg}" == "add,delete," ]] && grep -qxF 'FAIL dee9x freebsd-x86_64 package on vmA, pkg delete left the package or its files on vmA' <<<"${rhOut}" \
	&& _pass deea0 "other hosts: a package that isn't removed fails" \
	|| _fail deea0 "other hosts: a package that isn't removed fails" "rc=${rhRc} pkg=[${rhPkg}] out=[${rhOut}]"
## The arm64 .deb the same way, through dpkg: added, run and removed, one already
## there left alone, and one that won't go away a FAIL.
rhDeb=""
fRhRun 'debA|linux-arm64|a@box|root@box'
[[ "${rhRc}" == 0 && "${rhPkg}" == "add,delete," && -z "${rhLeftRoot}" && "${rhLeft}" == "keep," ]] && grep -qxF 'PASS defmy linux-arm64 on debA' <<<"${rhOut}" \
	&& grep -qxF 'PASS defmz linux-arm64 package on debA' <<<"${rhOut}" || rhDeb+="pass: rc=${rhRc} pkg=[${rhPkg}] root=[${rhLeftRoot}] left=[${rhLeft}] out=[${rhOut}] "
RH_PRE=installed fRhRun 'debA|linux-arm64|a@box|root@box'
[[ "${rhRc}" == 0 && -z "${rhPkg}" ]] && grep -qxF "SKIP defmz linux-arm64 package on debA, cbv is already installed on debA, so it's left alone" <<<"${rhOut}" || rhDeb+="installed: rc=${rhRc} pkg=[${rhPkg}] out=[${rhOut}] "
RH_PKG_KEEP=1 fRhRun 'debA|linux-arm64|a@box|root@box'
[[ "${rhRc}" == 1 && "${rhPkg}" == "add,delete," ]] && grep -qxF 'FAIL defmz linux-arm64 package on debA, dpkg -P left the package or its files on debA' <<<"${rhOut}" || rhDeb+="kept: rc=${rhRc} pkg=[${rhPkg}] out=[${rhOut}] "
[[ -z "${rhDeb}" ]] && _pass defn0 "other hosts: the arm64 .deb is installed, runs, and is removed" \
	|| _fail defn0 "other hosts: the arm64 .deb is installed, runs, and is removed" "${rhDeb}"

## install.bash on a Mac: it installs this build from a stand-in release, finds
## it current on a second run, leaves nothing in its TMPDIR, and the installed
## binary answers as the native build does. TMPDIR ends in a slash, as on macOS.
RH_SLASH=/ RH_PATH="${rhDir}/mac" fRhRun 'macA|darwin-x86_64|a@box'
rhMac="${rhRc}:${rhLeft}:$(grep -cxE 'PASS defmk darwin-x86_64 on macA|PASS defmn darwin-x86_64 install.bash on macA|macA: work folder .*/box/cbv/[0-9]{8}-[0-9]{6}_001' <<<"${rhOut}" || true)"
RH_SLASH=/ RH_PATH="${rhDir}/mac" RH_ODD=-odd fRhRun 'macA|darwin-x86_64|a@box'
rhMac+=";${rhRc}:${rhLeft}:$(grep -cxE "FAIL defmk darwin-x86_64 on macA|FAIL defmn darwin-x86_64 install.bash on macA, the installed binary's answers differ from the native build's" <<<"${rhOut}" || true)"
[[ "${rhMac}" == "0:keep,:3;1:keep,:2" ]] \
	&& _pass defmp "other hosts: install.bash on a Mac, against a stand-in release" \
	|| _fail defmp "other hosts: install.bash on a Mac, against a stand-in release" "got=[${rhMac}] out=[${rhOut}]"

## --backlog-run-full and --merge-gate run every check a plain run does: the pins,
## long tests, fuzz, leak checks, the checks that reach another host, and the
## cross builds. Format turns into the format check, and nothing is dogfooded.
ceFull=""
for ceMode in --merge-gate --backlog-run-full; do
	fTreeGone "${ceRepo}/dist" "${ceDir}/home/bin/cbv-test"; CE_AREAS=1 CE_NET=1 CE_CROSS=1 CE_DEST="${ceDir}/home/bin" fCeRun "${ceMode}"
	ceFull+="${ceMode}:${ceRc}:$(fCeSteps)"
	ceFull+=":$(grep -cxE "race-ran|soak-ran ${ceRepo}/soak|codeql-ran ${ceRepo}/codeql/codeql_[0-9]{8}-[0-9]{6}\.sarif|vendor-net|interop-net|vuln-net|PASS ----- FuzzA \(fuzz, 1s\)|unit-ran \./\.\.\." <<<"${ceOut}" || true)"
	ceFull+=":$(grep -E '^CICDTEST_(DO_LONGTEST|QUICK|DO_PERF|AREAS)=' <<<"${ceKnobs}" | tr '\n' ' ' || true)"
	[[ -f "${ceRepo}/dist/cbv-test-windows-x86_64.exe" && ! -e "${ceDir}/home/bin/cbv-test" && "${ceOut}" == *"Dogfood (${ceMode})"* ]] && ceFull+=":ok"
	ceFull+=";"
done
ceFullWant="1/6 Pins PASS;2/6 Format check PASS;3/6 Native build PASS;4/6 Lint PASS;5/6 Tests PASS;6/6 Cross + package PASS;:8:CICDTEST_AREAS= CICDTEST_DO_LONGTEST=1 CICDTEST_DO_PERF=1 CICDTEST_QUICK=0 :ok;"
[[ "${ceFull}" == "--merge-gate:0:${ceFullWant}--backlog-run-full:0:${ceFullWant}" ]] \
	&& _pass dedrc "--backlog-run-full and --merge-gate run every check" \
	|| _fail dedrc "--backlog-run-full and --merge-gate run every check" "got=[${ceFull}] $(fCeTail)"
fTreeGone "${ceRepo}/dist"

## Machine use. Half the CPUs, a quarter when the 1-minute load is over half the
## CPU count, a quarter for the heavy steps either way, and never under 1.
mjGot=""
for mjCase in "32 10.00 16 8 0" "32 16.00 16 8 0" "32 16.01 8 8 1" "32 16 16 8 0" "16 8.009 8 4 0" "7 0.5 3 1 0" \
	"4 3 1 1 1" "2 0 1 1 0" "1 0.51 1 1 1" "1 0.50 1 1 0" "0 0 1 1 0" "x y 1 1 0" "08 09.08 2 2 1" "32 1.5.3 16 8 0"; do
	read -r mjCpus mjLoad mjWant <<<"${mjCase}"
	mjGot="$( source "${meDir}/utility/include/machine-use.bash"; fMachineJobs "${mjCpus}" "${mjLoad}"; echo "${machineJobs} ${machineJobsHeavy} ${machineBusy}" )"
	[[ "${mjGot}" == "${mjWant}" ]] && _pass dednt "job counts: ${mjCpus} CPUs, load ${mjLoad}" \
		|| _fail dednt "job counts: ${mjCpus} CPUs, load ${mjLoad}" "want=[${mjWant}] got=[${mjGot}]"
done
## Memory cap: a third of the RAM, 4g to 32g, or CICD_MEM_CAP. A bad value is
## refused and never read as arithmetic. "-" is no CICD_MEM_CAP, and "rc1" a
## refusal. The KB figures are 6, 24, 99 and 125 GiB, and none.
fMemCase(){  ## meminfo KB or "", CICD_MEM_CAP or -, want
	local memFile="${ceDir}/meminfo-case" got rc=0
	if [[ -n "$1" ]]; then echo "MemTotal:       $1 kB" >"${memFile}"; else : >"${memFile}"; fi
	got="$( source "${meDir}/utility/include/machine-use.bash"
		if [[ "$2" == "-" ]]; then unset CICD_MEM_CAP; else export CICD_MEM_CAP="$2"; fi
		export CICD_MEMINFO_FILE="${memFile}"
		fMachineMem || exit 1
		echo "${machineMem:-empty} ${machineMemArgs[*]:-}" )" || rc=$?
	if ((rc)); then got="rc${rc}"; fi
	[[ "${got% }" == "$3" ]] && _pass df2tw "memory cap: RAM ${1:-unread}, CICD_MEM_CAP ${2}" \
		|| _fail df2tw "memory cap: RAM ${1:-unread}, CICD_MEM_CAP ${2}" "want=[$3] got=[${got}]"
}
fMemCase 6291456 - "4g --memory 4g --memory-swap 4g --oom-score-adj 1000"
fMemCase 25165824 - "8g --memory 8g --memory-swap 8g --oom-score-adj 1000"
fMemCase 103809024 - "32g --memory 32g --memory-swap 32g --oom-score-adj 1000"
fMemCase 131072000 - "32g --memory 32g --memory-swap 32g --oom-score-adj 1000"
fMemCase "" - "4g --memory 4g --memory-swap 4g --oom-score-adj 1000"
fMemCase 25165824 7g "7g --memory 7g --memory-swap 7g --oom-score-adj 1000"
fMemCase 25165824 7G "7g --memory 7g --memory-swap 7g --oom-score-adj 1000"
fMemCase 25165824 512m "512m --memory 512m --memory-swap 512m --oom-score-adj 1000"
fMemCase 25165824 none "empty"
for memBad in 7gb "7 g" -1g 0g g 1.5g "1g;true" 'x[$(touch '"${ceDir}"'/mem-ran)]'; do fMemCase 25165824 "${memBad}" "rc1"; done
[[ ! -e "${ceDir}/mem-ran" ]] && _pass df2v1 "memory cap: a bad value runs nothing" \
	|| _fail df2v1 "memory cap: a bad value runs nothing" "the subscript ran"
## A run on 16 CPUs at load 2 that stays that way: every step at nice 19 and
## idle I/O, the harness and lint at 8, and the heavy steps at 4 anyway.
ceLoad="${ceDir}/loadavg"; mjLog="${ceDir}/jobs.log"
echo "2.00 1.00 1.00 1/100 1" >"${ceLoad}"; : >"${mjLog}"
CE_JOBS="${mjLog}" CE_NPROC=16 CE_LOADAVG="${ceLoad}" CE_GOFLAGS="-mod=mod -p=99 -parallel=99" fCeRun -y
mjJobs="$(<"${mjLog}")"; mjIo="none"; if command -v ionice >/dev/null 2>&1; then mjIo="idle"; fi
grep -qxF "nice=19 io=${mjIo}" <<<"${mjJobs}" && _pass dednv "the run is at nice 19 and idle I/O" \
	|| _fail dednv "the run is at nice 19 and idle I/O" "jobs=[${mjJobs}] $(fCeTail)"
{ ((ceRc == 0)) && grep -qxF "harness GOMAXPROCS=8 GOFLAGS=-mod=mod -p=8 -parallel=8 CARGO_BUILD_JOBS=8 RAYON_NUM_THREADS=8 CPU_CAP=8 GO19CONCURRENTCOMPILATION=0" <<<"${mjJobs}" \
	&& grep -qxF "lint --concurrency=8" <<<"${mjJobs}" && grep -qxF "cross GOMAXPROCS=8" <<<"${mjJobs}" \
	&& [[ "${ceOut}" == *"Jobs ................: 8 jobs, 4 for the heavy steps (load 2.00 on 16 CPUs)"* && "${ceOut}" != *"jobs now"* ]]; } \
	&& _pass dednw "half the CPUs for a step on a quiet box" \
	|| _fail dednw "half the CPUs for a step on a quiet box" "jobs=[${mjJobs}] $(fCeTail)"
{ grep -qE '^fuzz GOMAXPROCS=4 .* -parallel 4 \.$' <<<"${mjJobs}" && grep -qxF "race GOMAXPROCS=4 GOFLAGS=-mod=mod -p=4 -parallel=4" <<<"${mjJobs}" \
	&& grep -qxF "soak GOMAXPROCS=4" <<<"${mjJobs}" && grep -qxF "codeql GOMAXPROCS=4" <<<"${mjJobs}"; } \
	&& _pass dednx "a quarter for fuzz, race, soak and CodeQL on a quiet box" \
	|| _fail dednx "a quarter for fuzz, race, soak and CodeQL on a quiet box" "jobs=[${mjJobs}]"
## The box gets busy during the tests, so the next step drops to a quarter.
echo "2.00 1.00 1.00 1/100 1" >"${ceLoad}"; : >"${mjLog}"
CE_JOBS="${mjLog}" CE_NPROC=16 CE_LOADAVG="${ceLoad}" CE_LOAD_LATER="12.00" fCeRun -y
mjJobs="$(<"${mjLog}")"
{ ((ceRc == 0)) && grep -qE '^harness GOMAXPROCS=8 ' <<<"${mjJobs}" && grep -qxF "cross GOMAXPROCS=4" <<<"${mjJobs}" \
	&& [[ "${ceOut}" == *"jobs now 4 jobs, 4 for the heavy steps (load 12.00 on 16 CPUs, busy)"* ]]; } \
	&& _pass dedny "load checked again before each step" \
	|| _fail dedny "load checked again before each step" "jobs=[${mjJobs}] $(fCeTail)"
## In a container nproc counts the host's CPUs, so the --cpus it got is the most.
for mjCase in "2 2 2" "6 6 4" "99 8 4"; do
	read -r mjMax mjWant mjWantHeavy <<<"${mjCase}"
	echo "2.00 1.00 1.00 1/100 1" >"${ceLoad}"; : >"${mjLog}"
	CE_JOBS="${mjLog}" CE_NPROC=16 CE_LOADAVG="${ceLoad}" CE_INSIDE=1 CE_JOBS_MAX="${mjMax}" fCeRun -y
	mjJobs="$(<"${mjLog}")"
	{ ((ceRc == 0)) && grep -qE "^harness GOMAXPROCS=${mjWant} " <<<"${mjJobs}" && grep -qE "^race GOMAXPROCS=${mjWantHeavy} " <<<"${mjJobs}" \
		&& [[ "${ceOut}" == *"at most ${mjMax} in this container)"* ]]; } \
		&& _pass dedp0 "in a container, at most its --cpus: ${mjMax}" \
		|| _fail dedp0 "in a container, at most its --cpus: ${mjMax}" "jobs=[${mjJobs}] $(fCeTail)"
done
fTreeGone "${ceRepo}/dist"

## Dogfood: a copy that fails is an error, and sudo is tried only as sudo -n,
## and only when someone is there.
CE_DEST="${ceDir}/home/bin" fCeRun -y
ceOk=0; { ((ceRc == 0)) && [[ -f "${ceDir}/home/bin/cbv-test" && "${ceOut}" == *"OK: installed -> "* ]]; } && ceOk=1
CE_DEST="${ceDir}/home/bin" CE_CPFAIL="${ceDir}/home/bin" fCeRun -y
{ ((ceOk && ceRc == 1)) && [[ "${ceOut}" == *"could not install"* && "${ceOut}" != *"OK: installed"* && -z "${ceSudo}" ]]; } && _pass ddgmk "dogfood: failed copy under HOME" \
	|| _fail ddgmk "dogfood: failed copy under HOME" "good copy ok=${ceOk}; sudo=[${ceSudo}] $(fCeTail)"
CE_DEST="${ceDir}/sys" CE_CPFAIL="${ceDir}/sys" fCeRun -y
{ ((ceRc == 1)) && [[ -z "${ceSudo}" && "${ceOut}" != *"OK: installed"* ]]; } && _pass ddgmm "dogfood: unattended, no sudo" \
	|| _fail ddgmm "dogfood: unattended, no sudo" "sudo=[${ceSudo}] $(fCeTail)"
CE_DEST="${ceDir}/sys" CE_CPFAIL="${ceDir}/sys" fCeRun
{ ((ceRc == 1)) && [[ "${ceSudo}" == "-n cp -f "* && "${ceOut}" == *"even with sudo -n"* ]]; } && _pass ddgmn "dogfood: attended, sudo -n only" \
	|| _fail ddgmn "dogfood: attended, sudo -n only" "sudo=[${ceSudo}] $(fCeTail)"

## The cross builds, with dirs from a file outside the repo: each goes to the
## first dir that exists, under its own name, and only when stage 6 made it this
## run. --no-dogfood drops the file's lists too.
mkdir -p "${ceDir}/priv" "${ceDir}/home/win" "${ceDir}/home/mac"
cat >"${ceDir}/priv/dogfood.bash" <<EOF
DOGFOOD_CROSS=(
	"cbv-test-windows-x86_64.exe|cbv-test.exe|${ceDir}/home/nope|${ceDir}/home/win"
	"cbv-test-darwin-universal|cbv-test|${ceDir}/home/mac"
)
EOF
fCeCrossClean(){ fTreeGone "${ceDir}/home/win" "${ceDir}/home/mac" "${ceRepo}/dist"; mkdir -p "${ceDir}/home/win" "${ceDir}/home/mac"; }
fCeCrossNone(){ [[ -z "$(ls -A "${ceDir}/home/win")$(ls -A "${ceDir}/home/mac")" ]]; }
fCeCrossClean; CE_CROSS=1 CE_LOCAL="../priv/dogfood.bash" fCeRun -y
{ ((ceRc == 0)) && cmp -s "${ceRepo}/dist/cbv-test-windows-x86_64.exe" "${ceDir}/home/win/cbv-test.exe" && cmp -s "${ceRepo}/dist/cbv-test-darwin-universal" "${ceDir}/home/mac/cbv-test" \
	&& [[ "${ceOut}" == *"OK: installed -> ${ceDir}/home/win/cbv-test.exe"* && ! -e "${ceDir}/home/nope" ]]; } && _pass ddys8 "dogfood: cross builds to the local file's dirs" \
	|| _fail ddys8 "dogfood: cross builds to the local file's dirs" "$(fCeTail)"
fCeCrossClean; mkdir -p "${ceRepo}/dist"; echo stale >"${ceRepo}/dist/cbv-test-windows-x86_64.exe"
CE_LOCAL="../priv/dogfood.bash" fCeRun -y
{ ((ceRc == 0)) && fCeCrossNone && [[ "${ceOut}" == *"the cross + package step didn't run"* ]]; } && _pass ddys9 "dogfood: no cross copy without stage 6" \
	|| _fail ddys9 "dogfood: no cross copy without stage 6" "$(fCeTail)"
fCeCrossClean; CE_CROSS=1 CE_LOCAL="../priv/dogfood.bash" fCeRun -y --no-dogfood
{ ((ceRc == 0)) && [[ -f "${ceRepo}/dist/cbv-test-windows-x86_64.exe" ]] && fCeCrossNone; } && _pass ddysa "dogfood: --no-dogfood skips the cross builds" \
	|| _fail ddysa "dogfood: --no-dogfood skips the cross builds" "$(fCeTail)"
fTreeGone "${ceRepo}/dist"
## The public config names no personal dir.
if grep -nE '/synced/|/Dropbox/|/mnt/zfs/' "${meDir}/config.bash" >"${CBT_OUT}"; then _fail ddysb "config.bash names no personal dir" "$(tr '\n' ' ' <"${CBT_OUT}")"
else _pass ddysb "config.bash names no personal dir"; fi

## A missing tool warns, except under CICD_NO_SKIP, where it fails the run.
CE_VULN=1 fCeRun -y; ceWarned=0
{ ((ceRc == 0)) && [[ "${ceOut}" == *"WARNING: govulncheck skipped"* ]]; } && ceWarned=1
CE_VULN=1 CE_NO_SKIP=1 fCeRun -y
{ ((ceWarned && ceRc == 1)) && [[ "${ceOut}" == *"FAILED: govulncheck skipped"* && "${ceOut}" != *"OK: tests passed"* ]]; } && _pass ddrpg "missing tool under NO_SKIP" \
	|| _fail ddrpg "missing tool under NO_SKIP" "warned=${ceWarned} $(fCeTail)"

## --container, against a docker that logs what it's asked. The image is
## tagged by a hash, built when missing with the pins as build args and the
## contexts by real path, and the one it replaces is removed. The run inside
## gets this user, the repo and extra mounts at the same paths, and the flags
## that leave the profiler, dogfood and publish to the host.
fCeTag(){ sed -n 's/^image inspect //p' <<<"${ceDocker}" | head -1; }
## Cross builds are on, and would fail here, so the host must leave stage 6 alone too.
echo "2.00 1.00 1.00 1/100 1" >"${ceLoad}"
CE_NPROC=16 CE_LOADAVG="${ceLoad}" CE_CROSS=1 CE_DEST="${ceDir}/home/bin" fCeRun -y --container --long
ceTag="$(fCeTag)"
## Retired 2026-10-25 by the container reset items: the build and run lines
## now have labels and a name, and old tags go only after a pass, at the end.
## dedm7 and dedm8 check the same things.
#{ ((ceRc == 0)) && [[ "${ceTag}" =~ ^cbv-test-cicd:[0-9a-f]{12}$ ]] \
#	&& grep -qxF "build -t ${ceTag} --build-arg FOO_VERSION=1.2 --build-context ctx=$(readlink -f "${ceRepo}/ctxdir") ${ceRepo}/cicd/container" <<<"${ceDocker}" \
#	&& grep -qxF "rmi cbv-test-cicd:0ld0ld0ld0ld" <<<"${ceDocker}"; } && _pass ddrph "--container image rebuild" \
#	|| _fail ddrph "--container image rebuild" "docker=[${ceDocker}] $(fCeTail)"
ceTz=""; [[ -e /etc/localtime ]] && ceTz=" -v /etc/localtime:/etc/localtime:ro"
#ceRunWant="run --rm --init --user $(id -u):$(id -g) -v ${ceRepo}:${ceRepo} -v cbv-test-cache:/cache${ceTz} -v $(readlink -f "${ceDir}/demos-real"):${ceRepo}/demos -w ${ceRepo} ${ceTag} bash ${ceRepo}/cicd/cicd.bash -y --no-profile --no-dogfood --no-publish --long"
#grep -qxF "${ceRunWant}" <<<"${ceDocker}" && _pass ddrpj "--container user and repo path" \
#	|| _fail ddrpj "--container user and repo path" "want=[${ceRunWant}] docker=[${ceDocker}]"
## Everything the run makes in docker has the project and run labels, and the
## container a name from both.
ceRunName="$(sed -n 's/^build .*--label dev\.run=\([^ ]*\) .*/\1/p' <<<"${ceDocker}")"
ceLabels="--label dev.project=cbv-test --label dev.run=${ceRunName}"
## Retired 2026-10-25 by the CPU and priority reset item: the run line now
## has a CPU limit. dednz checks the same things, and the limit.
#ceRunWant="run --rm --init -e TINI_KILL_PROCESS_GROUP=1 --name cbv-test-${ceRunName}-stages ${ceLabels} --user $(id -u):$(id -g) -v ${ceRepo}:${ceRepo} -v cbv-test-cache:/cache${ceTz} -v $(readlink -f "${ceDir}/demos-real"):${ceRepo}/demos -w ${ceRepo} ${ceTag} bash ${ceRepo}/cicd/cicd.bash -y --no-profile --no-dogfood --no-publish --long"
#{ ((ceRc == 0)) && [[ "${ceTag}" =~ ^cbv-test-cicd:[0-9a-f]{12}$ && "${ceRunName}" == cicd-run.* ]] \
#	&& grep -qxF "build -t ${ceTag} ${ceLabels} --build-arg FOO_VERSION=1.2 --build-context ctx=$(readlink -f "${ceRepo}/ctxdir") ${ceRepo}/cicd/container" <<<"${ceDocker}" \
#	&& grep -qxF "volume create ${ceLabels} cbv-test-cache" <<<"${ceDocker}" && grep -qxF "${ceRunWant}" <<<"${ceDocker}"; } \
#	&& _pass dedm7 "--container build, volume and run are labeled" \
#	|| _fail dedm7 "--container build, volume and run are labeled" "run=[${ceRunName}] docker=[${ceDocker}] $(fCeTail)"
## The container also gets the run's job count, 8 of 16 CPUs here, as its CPU
## limit and a low share, since nice on the docker client stops there.
## Retired 2026-10-25 by the step output reset item: the run line now has
## the step list. dedps checks the same things, and the list.
#ceRunWant="run --rm --init -e TINI_KILL_PROCESS_GROUP=1 --name cbv-test-${ceRunName}-stages ${ceLabels} --cpus 8 --cpu-shares 256 -e CICD_JOBS_MAX=8 --user $(id -u):$(id -g) -v ${ceRepo}:${ceRepo} -v cbv-test-cache:/cache${ceTz} -v $(readlink -f "${ceDir}/demos-real"):${ceRepo}/demos -w ${ceRepo} ${ceTag} bash ${ceRepo}/cicd/cicd.bash -y --no-profile --no-dogfood --no-publish --long"
#{ ((ceRc == 0)) && [[ "${ceTag}" =~ ^cbv-test-cicd:[0-9a-f]{12}$ && "${ceRunName}" == cicd-run.* ]] \
#	&& grep -qxF "build -t ${ceTag} ${ceLabels} --build-arg FOO_VERSION=1.2 --build-context ctx=$(readlink -f "${ceRepo}/ctxdir") ${ceRepo}/cicd/container" <<<"${ceDocker}" \
#	&& grep -qxF "volume create ${ceLabels} cbv-test-cache" <<<"${ceDocker}" && grep -qxF "${ceRunWant}" <<<"${ceDocker}"; } \
#	&& _pass dednz "--container build, volume and run are labeled, and the run has a CPU limit" \
#	|| _fail dednz "--container build, volume and run are labeled, and the run has a CPU limit" "run=[${ceRunName}] docker=[${ceDocker}] $(fCeTail)"
## The steps are numbered across both runs, so the one inside gets the host's
## list: the container's steps, then the profiler, dogfood, screenshots and
## publish, as far as each is on.
ceRunWant="run --rm --init -e TINI_KILL_PROCESS_GROUP=1 --name cbv-test-${ceRunName}-stages ${ceLabels} --cpus 8 --cpu-shares 256 --memory 8g --memory-swap 8g --oom-score-adj 1000 -e CICD_JOBS_MAX=8 -e CICD_STEPS=Native build|Tests|Cross + package|Dogfood --user $(id -u):$(id -g) -v ${ceRepo}:${ceRepo} -v cbv-test-cache:/cache${ceTz} -v $(readlink -f "${ceDir}/demos-real"):${ceRepo}/demos -w ${ceRepo} ${ceTag} bash ${ceRepo}/cicd/cicd.bash -y --no-profile --no-dogfood --no-publish --long"
{ ((ceRc == 0)) && [[ "${ceTag}" =~ ^cbv-test-cicd:[0-9a-f]{12}$ && "${ceRunName}" =~ ^[0-9]{8}-[0-9]{6}_[0-9]{3}$ ]] \
	&& grep -qxF "build -t ${ceTag} ${ceLabels} --build-arg FOO_VERSION=1.2 --build-context ctx=$(readlink -f "${ceRepo}/ctxdir") ${ceRepo}/cicd/container" <<<"${ceDocker}" \
	&& grep -qxF "volume create ${ceLabels} cbv-test-cache" <<<"${ceDocker}" && grep -qxF "${ceRunWant}" <<<"${ceDocker}"; } \
	&& _pass dedps "--container build, volume and run are labeled, and the run has a CPU limit and the step list" \
	|| _fail dedps "--container build, volume and run are labeled, and the run has a CPU limit and the step list" "run=[${ceRunName}] docker=[${ceDocker}] $(fCeTail)"
## After a pass: the run's containers, then the dangling images and every older
## tag but the newest, then the week-old build cache. Each lookup is by label,
## and nothing is forced or pruned system-wide.
ceGone="$(grep -E '^(rm|rmi|volume rm|builder|system prune)' <<<"${ceDocker}" | tr '\n' ';' || true)"
{ ((ceRc == 0)) && [[ "${ceGone}" == "rm -f c0ffeec0ffee;rmi d4ngl3d4ngl3;rmi cbv-test-cicd:0ld0ld0ld0ld;rmi cbv-test-cicd:zzz000000000;builder prune -f --filter until=168h;" ]] \
	&& grep -qxF "ps -aq --filter label=dev.project=cbv-test --filter label=dev.run=${ceRunName}" <<<"${ceDocker}" \
	&& grep -qxF "image ls -q --filter dangling=true --filter label=dev.project=cbv-test" <<<"${ceDocker}" \
	&& grep -qxF "image ls cbv-test-cicd --filter label=dev.project=cbv-test --format {{.Repository}}:{{.Tag}}" <<<"${ceDocker}" \
	&& [[ "${ceOut}" == *"[ cleanup: removed 1 container(s), 3 image(s), build cache older than a week (12.5MB), the run folder ("*"); about "*" freed ]"* ]] \
	&& [[ "$(grep -n 'cleanup: removed 1 container' <<<"${ceOut}" | cut -d: -f1)" -lt "$(grep -n 'CI/CD: done' <<<"${ceOut}" | cut -d: -f1)" ]]; } \
	&& _pass dedm8 "docker cleanup after a pass" \
	|| _fail dedm8 "docker cleanup after a pass" "gone=[${ceGone}] docker=[${ceDocker}] $(fCeTail)"
## What it freed is what it removed: 3 images of 100, 200 and 300 MB, and
## 12.5 MB of build cache, plus a run folder of a few KB. Docker's total isn't
## read, since another project can change it, and it can come back empty.
[[ "${ceOut}" == *"; about 612.5 MB freed ]"* ]] && _pass deeay "cleanup counts only what it removed" \
	|| _fail deeay "cleanup counts only what it removed" "line=[$(grep 'cleanup:' <<<"${ceOut}" || true)]"
ceStepsCont="$(fCeSteps)"
{ ((ceRc == 0)) && [[ "${ceOut}" == *"inner run"* && "${ceOut}" == *"Step 4 of 4; Starting Dogfood"* && "${ceOut}" == *"OK: installed -> "* \
	&& "${ceOut}" != *"Starting Native build"* && "${ceOut}" != *"OK: integration harness"* && "${ceOut}" != *"Starting Cross"* ]]; } && _pass ddrpk "--container host stages" \
	|| _fail ddrpk "--container host stages" "$(fCeTail)"
## The container's memory cap moves with CICD_MEM_CAP, and none takes it off.
## Its swap matches, so there is none, and it's first for the OOM killer.
CE_NPROC=16 CE_LOADAVG="${ceLoad}" CE_HAVE_IMAGE=1 CE_HAVE_VOL=1 CE_MEM_CAP=7g fCeRun -y --container
ceMemRun="$(grep '^run ' <<<"${ceDocker}" || true)"
{ ((ceRc == 0)) && [[ "${ceMemRun}" == *" --cpu-shares 256 --memory 7g --memory-swap 7g --oom-score-adj 1000 -e CICD_JOBS_MAX=8 "* ]] \
	&& [[ "$(grep -o -- '--memory ' <<<"${ceMemRun}" | wc -l)" -eq 1 ]]; } \
	&& _pass df2tx "CICD_MEM_CAP 7g on the container run" \
	|| _fail df2tx "CICD_MEM_CAP 7g on the container run" "run=[${ceMemRun}] $(fCeTail)"
CE_NPROC=16 CE_LOADAVG="${ceLoad}" CE_HAVE_IMAGE=1 CE_HAVE_VOL=1 CE_MEM_CAP=none fCeRun -y --container
ceMemRun="$(grep '^run ' <<<"${ceDocker}" || true)"
{ ((ceRc == 0)) && [[ -n "${ceMemRun}" && "${ceMemRun}" != *--memory* && "${ceMemRun}" != *--oom-score-adj* ]]; } \
	&& _pass df2ty "CICD_MEM_CAP none on the container run" \
	|| _fail df2ty "CICD_MEM_CAP none on the container run" "run=[${ceMemRun}] $(fCeTail)"
## A bad cap stops the run before it makes its folder or asks docker anything.
CE_HAVE_IMAGE=1 CE_HAVE_VOL=1 CE_MEM_CAP='x[$(touch '"${ceDir}"'/mem-ran-ci)]' CE_SCOPE_LOG="${ceDir}/scope.log" fCeRun -y --container
{ ((ceRc == 2)) && [[ "${ceOut}" == "CICD_MEM_CAP 'x["*"isn't a size like 24g, or none" && -z "${ceDocker}" && -z "${ceTmp}" ]] \
	&& [[ ! -e "${ceDir}/mem-ran-ci" && ! -s "${ceDir}/scope.log" ]]; } \
	&& _pass df2tz "a bad CICD_MEM_CAP starts nothing" \
	|| _fail df2tz "a bad CICD_MEM_CAP starts nothing" "docker=[${ceDocker}] $(fCeTail)"
## The run on the host goes into a capped user scope once, under choom 1000,
## and runs as before where user systemd doesn't answer.
ceScopeBad=""
ceScopeWant="systemd-run --user --scope --quiet true"$'\n'"systemd-run --user --scope --quiet -p MemoryMax=8G -p MemorySwapMax=0 -p OOMPolicy=continue choom -n 1000 -- bash ${ceRepo}/cicd/cicd.bash -y --no-container"$'\n'"choom -n 1000 -- bash ${ceRepo}/cicd/cicd.bash -y --no-container"
: >"${ceDir}/scope.log"; CE_SCOPE_LOG="${ceDir}/scope.log" fCeRun -y --no-container
((ceRc == 0)) || ceScopeBad+=" the run failed;"
[[ "$(<"${ceDir}/scope.log")" == "${ceScopeWant}" ]] || ceScopeBad+=" asked [$(tr '\n' '|' <"${ceDir}/scope.log")];"
: >"${ceDir}/scope.log"; CE_SCOPE_LOG="${ceDir}/scope.log" CE_MEM_CAP=none fCeRun -y --no-container
{ ((ceRc == 0)) && [[ ! -s "${ceDir}/scope.log" ]]; } || ceScopeBad+=" none asked [$(tr '\n' '|' <"${ceDir}/scope.log")];"
: >"${ceDir}/scope.log"; CE_SCOPE_LOG="${ceDir}/scope.log" CE_SCOPE_RC=1 fCeRun -y --no-container
{ ((ceRc == 0)) && [[ "$(<"${ceDir}/scope.log")" == "systemd-run --user --scope --quiet true" ]]; } || ceScopeBad+=" no user systemd asked [$(tr '\n' '|' <"${ceDir}/scope.log")];"
[[ -z "${ceScopeBad}" ]] && _pass df2v0 "the run on this machine goes into a capped scope" \
	|| _fail df2v0 "the run on this machine goes into a capped scope" "${ceScopeBad} $(fCeTail)"
## The host run's steps take up the numbers after the container's, and the run
## inside numbers its own from the list it's handed, with no first section.
CE_INSIDE=1 CE_STEPS="Native build|Tests|Dogfood" fCeRun -y; ceSteps="$(fCeSteps)"
{ ((ceRc == 0)) && [[ "${ceStepsCont}" == "4/4 Dogfood PASS;" && "${ceSteps}" == "1/3 Native build PASS;2/3 Tests PASS;" ]] \
	&& [[ "${ceOut}" != *"local CI/CD"* && "${ceOut}" != *"Turned off"* && "${ceOut}" != *"container part done"* ]]; } \
	&& _pass dedpr "step numbers across the container and host runs" \
	|| _fail dedpr "step numbers across the container and host runs" "host=[${ceStepsCont}] inside=[${ceSteps}] $(fCeTail)"
## The steps run in the order they're numbered, in a container run and a plain
## one, with the profiler and other hosts both on, since those two swapped once.
CE_PROFILE=1 CE_REMOTE=1 CE_CROSS=1 CE_HAVE_IMAGE=1 CE_DEST="${ceDir}/home/bin" fCeRun -y --container; ceOrder="${ceRc}:$(fCeSteps)|"
CE_PROFILE=1 CE_REMOTE=1 CE_CROSS=1 fCeRun -y; ceOrder+="${ceRc}:$(fCeSteps)"
[[ "${ceOrder}" == "0:4/6 Profiler PASS;5/6 Other hosts PASS;6/6 Dogfood PASS;|0:1/5 Native build PASS;2/5 Tests PASS;3/5 Profiler PASS;4/5 Cross + package PASS;5/5 Other hosts PASS;" ]] \
	&& _pass deeaz "steps run in the order they're numbered" \
	|| _fail deeaz "steps run in the order they're numbered" "got=[${ceOrder}] $(fCeTail)"
CE_HAVE_IMAGE=1 CE_RUN_RC=1 CE_DEST="${ceDir}/home/bin" fCeRun -y --container
{ ((ceRc == 1)) && [[ "${ceOut}" == *"the run in the container failed"* && "${ceOut}" != *"OK: installed"* && "${ceDocker}" != *"build "* ]]; } && _pass ddrpm "--container inner failure" \
	|| _fail ddrpm "--container inner failure" "docker=[${ceDocker}] $(fCeTail)"
## A failed run cleans up too, but keeps the older tags, since nothing newer passed.
ceGone="$(grep -E '^(rm|rmi|volume rm|builder|system prune)' <<<"${ceDocker}" | tr '\n' ';' || true)"
{ ((ceRc == 1)) && [[ "${ceGone}" == "rm -f c0ffeec0ffee;rmi d4ngl3d4ngl3;builder prune -f --filter until=168h;" && "${ceOut}" == *"cleanup: removed 1 container(s)"* ]]; } \
	&& _pass dedm9 "docker cleanup after a failure" \
	|| _fail dedm9 "docker cleanup after a failure" "gone=[${ceGone}] $(fCeTail)"
## So does Ctrl+C in the middle of the container run or the image build, and
## it stops the run rather than go on to the host stages.
for ceSig in self proxy build; do
	case "${ceSig}" in
		build) CE_BUILD_SIGINT=1 CE_WRAP=1 CE_DEST="${ceDir}/home/bin" fCeRun -y --container ;;
		*) CE_HAVE_IMAGE=1 CE_RUN_SIGINT="${ceSig}" CE_WRAP=1 CE_DEST="${ceDir}/home/bin" fCeRun -y --container ;;
	esac
	ceGone="$(grep -E '^(rm|rmi|volume rm|builder|system prune)' <<<"${ceDocker}" | tr '\n' ';' || true)"
	{ ((ceRc == 130)) && [[ "${ceGone}" == "rm -f c0ffeec0ffee;rmi d4ngl3d4ngl3;builder prune -f --filter until=168h;" && -z "${ceTmp}" ]] \
		&& [[ "${ceOut}" == *"STOPPED: Ctrl+C"* && "${ceOut}" != *"inner run"* && "${ceOut}" != *"OK: installed"* && "${ceOut}" != *"; Starting "* ]]; } \
		&& _pass dedma "docker cleanup after Ctrl+C: ${ceSig}" \
		|| _fail dedma "docker cleanup after Ctrl+C: ${ceSig}" "gone=[${ceGone}] $(fCeTail)"
done
## --keep-temp keeps the run's containers, and says which.
CE_HAVE_IMAGE=1 fCeRun -y --container --keep-temp
ceGone="$(grep -E '^(rm|rmi|volume rm|builder|system prune)' <<<"${ceDocker}" | tr '\n' ';' || true)"
{ ((ceRc == 0)) && grep -qE '^run --init -e TINI_KILL_PROCESS_GROUP=1 --name cbv-test-[0-9]{8}-[0-9]{6}_[0-9]{3}-stages ' <<<"${ceDocker}" && [[ "${ceGone}" != *"rm -f"* && "${ceGone}" == *"builder prune"* ]] \
	&& [[ "${ceOut}" == *"[ kept container cbv-test-kept (--keep-temp) ]"* ]]; } && _pass dedmb "--keep-temp keeps the containers" \
	|| _fail dedmb "--keep-temp keeps the containers" "gone=[${ceGone}] docker=[${ceDocker}] $(fCeTail)"
## It keeps the run folder too, which dee7t checks. Gone here so later checks start clean.
for ceD in "${ceRealTmp}/cbv-test"/*_[0-9][0-9][0-9]; do if [[ -d "${ceD}" ]]; then fSafeRmUnder "${ceRealTmp}/cbv-test" "${ceD}" || true; fi; done; rmdir "${ceRealTmp}/cbv-test" 2>/dev/null || true
## The cache volume goes once it's over the cap, and only when it's labeled ours.
ceVol=""
for ceCase in "cbv-test 2.5GB" "cbv-test 1.5GB" "other 9GB" " 9GB"; do
	read -r ceProj ceSize <<<"${ceCase}"; [[ "${ceCase}" == " "* ]] && { ceSize="${ceProj}"; ceProj=""; }
	CE_HAVE_IMAGE=1 CE_HAVE_VOL=1 CE_VOL_PROJ="${ceProj}" CE_VOL_SIZE="${ceSize}" fCeRun -y --container
	ceVol+="${ceRc}:$(grep -c '^volume rm cbv-test-cache$' <<<"${ceDocker}" || true):$(grep -c '^volume create' <<<"${ceDocker}" || true):$(grep -c 'has no dev.project=cbv-test label' <<<"${ceOut}" || true);"
done
[[ "${ceVol}" == "0:1:0:0;0:0:0:0;0:0:0:1;0:0:0:1;" ]] && _pass dedmc "cache volume emptied over the cap, ours only" \
	|| _fail dedmc "cache volume emptied over the cap, ours only" "got=[${ceVol}] $(fCeTail)"
## The gif's fallback fonts are pinned only in the container, so a host run
## leaves it alone rather than flip it back and forth.
rm -f "${ceRepo}/gif/demo.gif"; CE_GIF=1 fCeRun -y; ceGifHost=0; [[ -e "${ceRepo}/gif/demo.gif" ]] && ceGifHost=1
CE_GIF=1 CE_INSIDE=1 fCeRun -y
{ ((ceRc == 0 && ! ceGifHost)) && [[ -s "${ceRepo}/gif/demo.gif" ]]; } && _pass ddrq7 "demo gif container-only" \
	|| _fail ddrq7 "demo gif container-only" "host made it: ${ceGifHost}; $(fCeTail)"
## --leakcheck goes to the run inside, as --long does.
CE_HAVE_IMAGE=1 fCeRun -y --container --quick --leakcheck
{ ((ceRc == 0)) && grep -qE '^run .* --no-publish --quick --leakcheck$' <<<"${ceDocker}"; } && _pass de551 "--leakcheck reaches the container run" \
	|| _fail de551 "--leakcheck reaches the container run" "docker=[${ceDocker}] $(fCeTail)"
CE_HAVE_IMAGE=1 fCeRun -y --container --no-leakcheck
{ ((ceRc == 0)) && grep -qE '^run .* --no-publish --no-leakcheck$' <<<"${ceDocker}"; } && _pass de5d8 "--no-leakcheck reaches the container run" \
	|| _fail de5d8 "--no-leakcheck reaches the container run" "docker=[${ceDocker}] $(fCeTail)"
CE_INSIDE=1 fCeRun -y --container
{ ((ceRc == 2)) && [[ "${ceOut}" == *"--container is for the host"* && -z "${ceDocker}" ]]; } && _pass ddrpn "--container is refused inside the container" \
	|| _fail ddrpn "--container is refused inside the container" "docker=[${ceDocker}] $(fCeTail)"

## A missing context builds from an empty dir, which is removed after, gets its
## own tag, and the run inside gets CONTAINER_CONTEXT_MISSING.
CE_CTX=nope fCeRun -y --container
ceCtx="$(sed -n 's/.*--build-context ctx=\([^ ]*\) .*/\1/p' <<<"${ceDocker}")"
{ ((ceRc == 0)) && [[ -n "${ceCtx}" && "${ceCtx}" != *ctxdir* && ! -e "${ceCtx}" && "$(fCeTag)" != "${ceTag}" ]] \
	&& grep -qE '^run .* --no-publish --no-demogif$' <<<"${ceDocker}"; } && _pass ddrt2 "missing build context" \
	|| _fail ddrt2 "missing build context" "ctx=[${ceCtx}] docker=[${ceDocker}] $(fCeTail)"
## A failed build used to leave that empty dir in TMPDIR.
CE_CTX=nope CE_BUILD_RC=1 fCeRun -y --container
## Retired 2026-10-25: a failed build now runs the stages on the host, so the
## run passes. dedme checks TMPDIR the same way.
#{ ((ceRc == 1)) && [[ "${ceOut}" == *"could not build cbv-test-cicd:"* && -z "${ceTmp}" ]]; } && _pass de5e3 "failed image build leaves nothing in TMPDIR" \
#	|| _fail de5e3 "failed image build leaves nothing in TMPDIR" "docker=[${ceDocker}] $(fCeTail)"
{ ((ceRc == 0)) && [[ "${ceOut}" == *"NOTE: could not build cbv-test-cicd:"*", so the container steps run on the host"* && "${ceOut}" == *"OK: integration harness"* ]] \
	&& [[ -z "${ceTmp}" && "${ceOut}" != *"inner run"* ]] && ! grep -q '^run ' <<<"${ceDocker}" && grep -q '^builder prune' <<<"${ceDocker}"; } \
	&& _pass dedme "failed image build runs on the host" \
	|| _fail dedme "failed image build runs on the host" "docker=[${ceDocker}] $(fCeTail)"
## Planned with the demo gif in the container, which a host run doesn't make,
## so the steps are counted again.
CE_GIF=1 CE_BUILD_RC=1 fCeRun -y --container; ceSteps="$(fCeSteps)"
{ ((ceRc == 0)) && [[ "${ceOut}" == *"cbv-test local CI/CD: 3 steps ]"* && "${ceSteps}" == "1/2 Native build PASS;2/2 Tests PASS;" ]]; } \
	&& _pass dedpt "failed image build counts the steps again" \
	|| _fail dedpt "failed image build counts the steps again" "steps=[${ceSteps}] $(fCeTail)"
## No docker, or one with no daemon to answer, runs every stage here with a
## note, whether asked for or the default.
ceNoDocker=""
for ceCase in missing daemon default; do
	case "${ceCase}" in
		missing) CE_DOCKER="${ceDir}/nowhere/docker" fCeRun -y --container ;;
		daemon)  CE_DAEMON_RC=1 fCeRun -y --container ;;
		default) CE_DAEMON_RC=1 CE_CONTAINER_DEFAULT=1 fCeRun -y ;;
	esac
	ceNoDocker+="${ceCase}:${ceRc}:$(grep -c '^\[ NOTE: no working docker here, so every step runs on the host \]$' <<<"${ceOut}" || true):$(grep -c 'OK: integration harness' <<<"${ceOut}" || true):$(grep -cvE '^(version |$)' <<<"${ceDocker}" || true);"
done
[[ "${ceNoDocker}" == "missing:0:1:1:0;daemon:0:1:1:0;default:0:1:1:0;" ]] && _pass dedmd "no working docker runs on the host" \
	|| _fail dedmd "no working docker runs on the host" "got=[${ceNoDocker}] $(fCeTail)"

## Hosted CI builds the image under the tag --image-tag prints, before the
## run, so that has to be the tag the run looks for, with the context there or
## not. Under CICD_IMAGE_PREBUILT=1 a missing image fails rather than build.
ceTagGot=""
for ceCtxCase in ctxdir nope; do
	CE_CTX="${ceCtxCase}" fCeRun --image-tag; ceTagOut="${ceOut}"; ceTagRc="${ceRc}"; ceTagDocker="${ceDocker}"
	CE_CTX="${ceCtxCase}" CE_HAVE_IMAGE=1 CE_PREBUILT=1 fCeRun -y --container
	{ ((ceTagRc == 0 && ceRc == 0)) && [[ -z "${ceTagDocker}" && "${ceTagOut}" =~ ^cbv-test-cicd:[0-9a-f]{12}$ && "${ceTagOut}" == "$(fCeTag)" && "${ceTagGot}" != "${ceTagOut}" ]] \
		&& grep -q '^run ' <<<"${ceDocker}"; } && _pass de563 "--image-tag is the tag a run uses: context ${ceCtxCase}" \
		|| _fail de563 "--image-tag is the tag a run uses: context ${ceCtxCase}" "printed=[${ceTagOut}] rc=${ceTagRc} docker=[${ceDocker}] $(fCeTail)"
	ceTagGot="${ceTagOut}"
done
CE_PREBUILT=1 fCeRun -y --container
{ ((ceRc == 1)) && [[ "${ceOut}" == *"CICD_IMAGE_PREBUILT=1 says it was built before this run"* && "${ceDocker}" != *"build "* && "${ceDocker}" != *"run "* ]]; } && _pass de564 "CICD_IMAGE_PREBUILT: no image fails, no build" \
	|| _fail de564 "CICD_IMAGE_PREBUILT: no image fails, no build" "docker=[${ceDocker}] $(fCeTail)"

## With CONTAINER_DEFAULT=1 a plain run goes to the container, --host stays
## here, and so does a run already inside.
CE_CONTAINER_DEFAULT=1 fCeRun -y; ceDefRun=0; grep -q '^run ' <<<"${ceDocker}" && ceDefRun=1
CE_CONTAINER_DEFAULT=1 fCeRun -y --host; ceHostOk=0; { ((ceRc == 0)) && [[ -z "${ceDocker}" && "${ceOut}" == *"OK: integration harness"* ]]; } && ceHostOk=1
CE_CONTAINER_DEFAULT=1 CE_INSIDE=1 fCeRun -y
{ ((ceDefRun && ceHostOk && ceRc == 0)) && [[ -z "${ceDocker}" && "${ceOut}" == *"OK: integration harness"* ]]; } && _pass ddrt3 "CONTAINER_DEFAULT routing" \
	|| _fail ddrt3 "CONTAINER_DEFAULT routing" "default ran=${ceDefRun} host ok=${ceHostOk} $(fCeTail)"
CE_CONTAINER_DEFAULT=1 fCeRun -y --no-container
{ ((ceRc == 0)) && [[ -z "${ceDocker}" && "${ceOut}" == *"OK: integration harness"* && "${ceOut}" != *"NOTE: no working"* ]]; } && _pass dedmf "--no-container runs here" \
	|| _fail dedmf "--no-container runs here" "docker=[${ceDocker}] $(fCeTail)"

## Lint: shellcheck and ruff check what the engine finds in a git repo of
## fixtures. A finding fails the run, and so does finding nothing to check,
## since a linter handed no files passes.
if command -v shellcheck >/dev/null 2>&1 && command -v ruff >/dev/null 2>&1; then
	clRepo="${ceDir}/lint"
	mkdir -p "${clRepo}/cicd/utility/include" "${clRepo}/lib" "${clRepo}/skip"
	cp "${meDir}/cicd.bash" "${clRepo}/cicd/"; cp "${meDir}/utility/include/gfs-rotate.bash" "${meDir}/utility/include/machine-use.bash" "${meDir}/utility/include/safe-rm.bash" "${clRepo}/cicd/utility/include/"
	cp "${ceRepo}/lib/out" "${clRepo}/lib/out"
	## The linter commands are the real config's; the file list is the fixtures'.
	cp "${ceRepo}/cicd/config.bash" "${clRepo}/cicd/config.bash"
	grep -E '^(SHELLCHECK_PROBE|SHELLCHECK_CMD|RUFF_PROBE|RUFF_CMD)=' "${meDir}/config.bash" >>"${clRepo}/cicd/config.bash"
	cat >>"${clRepo}/cicd/config.bash" <<'EOF'
VET_CMD=(true); TEST_CMD=(true); FUZZ_ENABLE=0; DOGFOOD_FIXED_DESTS=()
SHELLCHECK_EXCLUDE=(cicd/ lib/ skip/ ${CL_SH_EXCLUDE:-})
EOF
	printf '%s\n' '#!/usr/bin/env bash' 'echo "${1:-}"' >"${clRepo}/ok.bash"
	printf '%s\n' '#!/bin/sh' 'echo "$1"' >"${clRepo}/tool"
	printf '%s\n' '#!/usr/bin/env node' 'console.log(1)' >"${clRepo}/run.mjs"
	printf '%s\n' '#!/usr/bin/env bash' 'echo $1' >"${clRepo}/skip/bad.bash"
	printf '%s\n' 'import sys' 'print(sys.argv)' >"${clRepo}/ok.py"
	printf '%s\n' 'import os' >"${clRepo}/skip/bad.py"
	printf '%s\n' '[tool.ruff]' 'extend-exclude = ["skip/"]' >"${clRepo}/pyproject.toml"
	chmod +x "${clRepo}/tool" "${clRepo}/run.mjs"
	git -C "${clRepo}" init -q
	fClRun(){
		clRc=0
		( cd "${clRepo}" && git add -A && env -u CICDTEST_EXE -u CICDTEST_DO_LONGTEST -u CICDTEST_DO_PERF -u CICDTEST_QUICK \
			HOME="${ceDir}/home" TMPDIR="${ceDir}/tmp" HOST_TEMP="${ceDir}/tmp" CICD_NO_SKIP=0 CICD_IN_CONTAINER=0 bash "${clRepo}/cicd/cicd.bash" -y </dev/null >"${CBT_OUT}" 2>&1 ) || clRc=$?
		clOut="$(<"${CBT_OUT}")"
	}
	fClTail(){ printf 'rc=%s out=[%s]' "${clRc}" "$(grep -E 'OK: (shellcheck|ruff)|FAILED|ABORTED|SC[0-9]{4}|\.py:' "${CBT_OUT}" | head -4 | tr '\n' ' ')"; }

	fClRun
	{ ((clRc == 0)) && [[ "${clOut}" == *"OK: shellcheck clean (2 files)"* && "${clOut}" == *"OK: ruff clean (1 files)"* ]]; } && _pass ddgsh "lint file selection" \
		|| _fail ddgsh "lint file selection" "$(fClTail)"
	printf '%s\n' '#!/bin/sh' 'echo $1' >"${clRepo}/tool"
	fClRun
	{ ((clRc != 0)) && [[ "${clOut}" == *"tool:2:"*"[SC2086]"* && "${clOut}" != *"OK: shellcheck clean"* ]]; } && _pass ddgsj "lint: shellcheck finding, no .bash name" \
		|| _fail ddgsj "lint: shellcheck finding, no .bash name" "$(fClTail)"
	clFound="${clOut}"
	printf '%s\n' '#!/bin/sh' 'echo "$1"' >"${clRepo}/tool"
	printf '%s\n' 'import os' >"${clRepo}/bad.py"
	fClRun
	{ ((clRc != 0)) && [[ "${clOut}" == *"bad.py:1:"*"F401"* && "${clOut}" != *"OK: ruff clean"* ]]; } && _pass ddgsk "lint: ruff finding" \
		|| _fail ddgsk "lint: ruff finding" "$(fClTail)"
	## The startup look at the newest run log has to show both kinds.
	mkdir -p "${ceDir}/lintlog"; printf '%s\n%s\n' "${clFound}" "${clOut}" >"${ceDir}/lintlog/run_20260101-000000.log"
	clReport="$(bash "${meDir}/utility/lint-report.bash" --file "${ceDir}/lintlog/run_20260101-000000.log" 2>&1 || true)"
	{ [[ "${clReport}" == "FLAG "*"tool:2:"*"[SC2086]"* && "${clReport}" == *"bad.py:1:"*"F401"* ]]; } && _pass ddgsp "lint-report findings" \
		|| _fail ddgsp "lint-report findings" "report=[${clReport}]"
	rm -f "${clRepo}/bad.py"
	CL_SH_EXCLUDE="ok.bash tool" fClRun
	{ ((clRc != 0)) && [[ "${clOut}" == *"FAILED: shellcheck: no Bash files found to check"* ]]; } && _pass ddgsm "lint: shellcheck, no files" \
		|| _fail ddgsm "lint: shellcheck, no files" "$(fClTail)"
	printf '%s\n' '[tool.ruff]' 'extend-exclude = ["*.py"]' >"${clRepo}/pyproject.toml"
	fClRun
	{ ((clRc != 0)) && [[ "${clOut}" == *"FAILED: ruff: no Python files found to check"* && "${clOut}" == *"OK: shellcheck clean"* ]]; } && _pass ddgsn "lint: ruff, no files" \
		|| _fail ddgsn "lint: ruff, no files" "$(fClTail)"
else
	_warn "ddgsh ddgsj ddgsk ddgsp ddgsm ddgsn" "lint stage checks skipped: needs shellcheck and ruff"
fi

## PSScriptAnalyzer takes every tracked PowerShell file, with the real settings
## and runner. A finding fails the run, and so does finding nothing to check.
if pwsh -NoProfile -NonInteractive -Command 'Import-Module PSScriptAnalyzer -ErrorAction Stop' </dev/null >/dev/null 2>&1; then
	plRepo="${ceDir}/pslint"
	mkdir -p "${plRepo}/cicd/utility/include" "${plRepo}/lib"
	cp "${meDir}/cicd.bash" "${plRepo}/cicd/"; cp "${meDir}/utility/include/gfs-rotate.bash" "${meDir}/utility/include/machine-use.bash" "${meDir}/utility/include/safe-rm.bash" "${plRepo}/cicd/utility/include/"
	cp "${meDir}/utility/pssa-lint.ps1" "${plRepo}/cicd/utility/"; cp "${meDir}/../PSScriptAnalyzerSettings.psd1" "${plRepo}/"
	cp "${ceRepo}/lib/out" "${plRepo}/lib/out"
	cp "${ceRepo}/cicd/config.bash" "${plRepo}/cicd/config.bash"
	grep -E '^(PSSA_PROBE|PSSA_CMD)=' "${meDir}/config.bash" >>"${plRepo}/cicd/config.bash"
	printf '%s\n' 'VET_CMD=(true); TEST_CMD=(true); FUZZ_ENABLE=0; DOGFOOD_FIXED_DESTS=(); SHELLCHECK_CMD=(); RUFF_CMD=()' >>"${plRepo}/cicd/config.bash"
	printf '%s\n' '[CmdletBinding()]' 'param([string]$Name)' 'Write-Output "hi $Name"' >"${plRepo}/ok.ps1"
	git -C "${plRepo}" init -q
	## The module may be in this user's own module dir, which follows HOME.
	plModPath="$(pwsh -NoProfile -NonInteractive -Command '$env:PSModulePath' </dev/null 2>/dev/null || true)"
	fPlRun(){
		plRc=0
		( cd "${plRepo}" && git add -A && env -u CICDTEST_EXE -u CICDTEST_DO_LONGTEST -u CICDTEST_DO_PERF -u CICDTEST_QUICK \
			HOME="${ceDir}/home" TMPDIR="${ceDir}/tmp" HOST_TEMP="${ceDir}/tmp" PSModulePath="${plModPath}" CICD_NO_SKIP=0 CICD_IN_CONTAINER=0 bash "${plRepo}/cicd/cicd.bash" -y </dev/null >"${CBT_OUT}" 2>&1 ) || plRc=$?
		plOut="$(<"${CBT_OUT}")"
	}
	fPlTail(){ printf 'rc=%s out=[%s]' "${plRc}" "$(grep -E 'PSScriptAnalyzer|FAILED|ABORTED|\.ps1:' "${CBT_OUT}" | head -4 | tr '\n' ' ')"; }
	fPlRun
	{ ((plRc == 0)) && [[ "${plOut}" == *"OK: PSScriptAnalyzer clean (3 files)"* ]]; } && _pass de58d "lint: PSScriptAnalyzer file selection" \
		|| _fail de58d "lint: PSScriptAnalyzer file selection" "$(fPlTail)"
	printf '%s\n' 'gci .' >"${plRepo}/bad.ps1"
	fPlRun
	{ ((plRc != 0)) && [[ "${plOut}" == *"bad.ps1:1:1: warning:"*"[PSAvoidUsingCmdletAliases]"* && "${plOut}" != *"OK: PSScriptAnalyzer clean"* ]]; } && _pass de58e "lint: PSScriptAnalyzer finding" \
		|| _fail de58e "lint: PSScriptAnalyzer finding" "$(fPlTail)"
	git -C "${plRepo}" rm -q --cached bad.ps1 ok.ps1 PSScriptAnalyzerSettings.psd1 cicd/utility/pssa-lint.ps1
	printf '%s\n' '*.ps1' '*.psd1' >"${plRepo}/.gitignore"
	fPlRun
	{ ((plRc != 0)) && [[ "${plOut}" == *"FAILED: PSScriptAnalyzer: no PowerShell files found to check"* ]]; } && _pass de58f "lint: PSScriptAnalyzer, no files" \
		|| _fail de58f "lint: PSScriptAnalyzer, no files" "$(fPlTail)"
else
	_warn "de58d de58e de58f" "PowerShell lint checks skipped: needs pwsh and PSScriptAnalyzer"
fi

## Hosted CI. The workflows read their pins from tool-versions.env and name
## none of them, so a bump there reaches them all. Actions are pinned by major
## version, which Dependabot keeps current.
wfDir="${meDir}/../.github/workflows"
wfPins=""; wfUses=""
while IFS='=' read -r wfKey wfVal; do
	[[ "${wfKey}" =~ ^[A-Z_]+$ && -n "${wfVal}" ]] || continue
	wfPins+="$(grep -rnF -- "${wfVal#v}" "${wfDir}" | sed "s|^${wfDir}/||" || true)"
done <"${meDir}/tool-versions.env"
wfUses="$(grep -rhoE 'uses:[[:space:]]*[^[:space:]]+' "${wfDir}" | grep -vE '^uses:[[:space:]]*[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+@v[0-9]+$' || true)"
{ [[ -z "${wfPins}" && -z "${wfUses}" ]] && grep -qE 'uses:' "${wfDir}/ci.yml"; } && _pass de565 "workflows: no pin of their own, actions by major version" \
	|| _fail de565 "workflows: no pin of their own, actions by major version" "pins=[${wfPins}] uses=[${wfUses}]"
## The pipeline job builds the image as cicd.bash would: the tag it prints,
## the pins as build args, and every named context the Dockerfile copies from.
## Then the run must find that image rather than build its own.
wfCi="$(<"${wfDir}/ci.yml")"; wfMiss=""
wfCtxDir="$(sed -n 's/^CONTAINER_DIR="\(.*\)"$/\1/p' "${meDir}/config.bash")"
for wfWant in 'bash cicd/cicd.bash --image-tag' "grep -E '^[A-Z_]+=' cicd/tool-versions.env" "context: ${wfCtxDir:-none}" 'load: true' \
	'cache-from: type=gha' 'cache-to: type=gha' 'CICD_IMAGE_PREBUILT: "1"' 'run: bash cicd/cicd.bash --container --merge-gate'; do
	[[ "${wfCi}" == *"${wfWant}"* ]] || wfMiss+="[${wfWant}] "
done
while read -r wfFrom; do
	[[ "${wfCi}" == *[[:space:]]"${wfFrom}="* ]] || wfMiss+="[context ${wfFrom}] "
done < <(sed -n 's/^COPY --from=\([A-Za-z0-9_-]*\) .*/\1/p' "${meDir}/../${wfCtxDir:-none}/Dockerfile" 2>/dev/null)
{ [[ -n "${wfCtxDir}" && -z "${wfMiss}" ]] && grep -q '^COPY --from=' "${meDir}/../${wfCtxDir}/Dockerfile"; } && _pass de566 "ci.yml builds the image cicd.bash runs" \
	|| _fail de566 "ci.yml builds the image cicd.bash runs" "missing: ${wfMiss}"
## The pipeline job is the merge gate, for a push or pull request to main, or
## by hand, and never a --quick run. The plain Go and macOS jobs keep running
## on every push to main or dev and every pull request.
wfPipe="$(awk '/^  pipeline:/ { on = 1; print; next } /^  [a-z]/ { on = 0 } on' "${wfDir}/ci.yml")"
wfOthers="$(awk '/^  (build|macos-arm64|darwin-universal|macos-universal):/ { on = 1; next } /^  [a-z]/ { on = 0 } on && /^    if:/' "${wfDir}/ci.yml")"
{ [[ "${wfPipe}" == *"github.event_name == 'workflow_dispatch'"* && "${wfPipe}" == *"(github.event_name == 'push' && github.ref == 'refs/heads/main')"* \
	&& "${wfPipe}" == *"(github.event_name == 'pull_request' && github.base_ref == 'main')"* && "${wfPipe}" == *"run: bash cicd/cicd.bash --container --merge-gate"* ]] \
	&& [[ -z "${wfOthers}" ]] && ! grep -qE 'run: .*cicd\.bash.* --quick' "${wfDir}/ci.yml" && grep -qxE '    branches: \[main, dev\]' "${wfDir}/ci.yml"; } \
	&& _pass dedrh "ci.yml: the merge gate, for main only" \
	|| _fail dedrh "ci.yml: the merge gate, for main only" "pipeline=[${wfPipe//$'\n'/ }] others=[${wfOthers}]"
## The paths a push to main can change without the merge gate. Each pattern
## matches a tracked file, so none is stale, and none matches what a build or
## test reads.
mgSkip="$(source "${meDir}/config.bash" >/dev/null 2>&1; printf '%s\n' "${MERGE_GATE_SKIP[@]}")"
mgFiles="$(git -C "${meDir}/.." ls-files)"; mgBad=""
while IFS= read -r mgPat; do
	mgHit=0
	# shellcheck disable=2053  ## the pattern is meant to glob
	while IFS= read -r mgFile; do if [[ "${mgFile}" == ${mgPat} ]]; then mgHit=1; break; fi; done <<<"${mgFiles}"
	((mgHit)) || mgBad+="[${mgPat} matches nothing] "
done <<<"${mgSkip}"
for mgFile in README.md use_in_your_code.md changelog.md license.md project/design.md lib/reactor/README.md lib/go.mod cicd/cicd.bash assets/mascot.png; do
	# shellcheck disable=2053  ## the pattern is meant to glob
	while IFS= read -r mgPat; do if [[ -n "${mgPat}" && "${mgFile}" == ${mgPat} ]]; then mgBad+="[${mgPat} skips ${mgFile}] "; fi; done <<<"${mgSkip}"
done
[[ -n "${mgSkip}" && -z "${mgBad}" ]] && _pass dedrg "MERGE_GATE_SKIP: each pattern matches, none skips what a test reads" \
	|| _fail dedrg "MERGE_GATE_SKIP: each pattern matches, none skips what a test reads" "list=[${mgSkip//$'\n'/ }] ${mgBad}"
## Hosted CI gets a new volume each run, a copy of the image's /cache, so a
## root-owned dir there broke the Go cache only on the runner. The Dockerfile's
## last RUN refuses one at build time; layers after it would get past it.
wfLastRun="$(grep -E '^RUN ' "${meDir}/../${wfCtxDir:-none}/Dockerfile" 2>/dev/null | tail -n 1)"
[[ "${wfLastRun}" == *"find /cache/home "* ]] && _pass de5e1 "the image's last step checks /cache/home is empty" \
	|| _fail de5e1 "the image's last step checks /cache/home is empty" "last RUN=[${wfLastRun}]"
if [[ "${CICD_IN_CONTAINER:-0}" == "1" && "$(id -u)" != "0" ]]; then
	wfRootOwned="$(find "${HOME}" -mindepth 1 -maxdepth 2 -user 0 2>/dev/null | head -n 5 || true)"
	[[ -z "${wfRootOwned}" ]] && _pass de5e2 "nothing root-owned in the container's HOME" \
		|| _fail de5e2 "nothing root-owned in the container's HOME" "found=[${wfRootOwned//$'\n'/ }]"
fi


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Remote sync and the merge gate, on scratch repos with a bare origin. The
## engine is the CI engine copy above, with its config.
section "Remote sync and merge gate"
syDir="${CBT_TMP}/sy"; syA="${syDir}/a"; syB="${syDir}/b"
mkdir -p "${syDir}/home" "${syDir}/tmp"
fSyGit(){ env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE HOME="${syDir}/home" git -c user.name=t -c user.email=t@example.com -c init.defaultBranch=dev "$@"; }
fSyGit init -q --bare "${syDir}/o.git"
fSyGit init -q "${syA}"
mkdir -p "${syA}/cicd/utility/include" "${syA}/lib"
cp "${ceRepo}/cicd/cicd.bash" "${ceRepo}/cicd/config.bash" "${syA}/cicd/"
cp "${ceRepo}/cicd/utility/include/gfs-rotate.bash" "${ceRepo}/cicd/utility/include/machine-use.bash" "${ceRepo}/cicd/utility/include/safe-rm.bash" "${syA}/cicd/utility/include/"
cp "${meDir}/utility/pre-push" "${syA}/cicd/utility/"
cp "${ceRepo}/lib/out" "${syA}/lib/"
printf '%s\n' '[[ -z "${CE_GATE_FAIL:-}" ]] || UNIT_TEST_CMD=(false)' >>"${syA}/cicd/config.bash"
printf '%s\n' 'lib/bin/' 'prof/' >"${syA}/.gitignore"; printf 'one\n' >"${syA}/notes.txt"
fSyGit -C "${syA}" add -A; fSyGit -C "${syA}" commit -qm one
fSyGit -C "${syA}" config user.name t; fSyGit -C "${syA}" config user.email t@example.com
fSyGit -C "${syA}" remote add origin "${syDir}/o.git"; fSyGit -C "${syA}" push -q -u origin dev 2>/dev/null
fSyGit clone -q "${syDir}/o.git" "${syB}" 2>/dev/null
fSyPushB(){ printf '%s\n' "$2" >>"${syB}/$1"; fSyGit -C "${syB}" commit -qam "b $1"; fSyGit -C "${syB}" push -q origin dev 2>/dev/null; }
fSyRun(){
	syRc=0
	( cd "${syDir}" && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u CICDTEST_EXE -u CICDTEST_DO_LONGTEST -u CICDTEST_DO_PERF -u CICDTEST_QUICK \
		HOME="${syDir}/home" TMPDIR="${syDir}/tmp" HOST_TEMP="${syDir}/tmp" PATH="${ceBin}:${PATH}" CE_KNOBS="${syDir}/knobs" CICD_NO_SKIP=0 CICD_IN_CONTAINER=0 \
		bash "${syA}/cicd/cicd.bash" -y "$@" </dev/null >"${CBT_OUT}" 2>&1 ) || syRc=$?
	syOut="$(<"${CBT_OUT}")"
}
fSyTail(){ printf 'rc=%s out=[%s]' "${syRc}" "$(tail -5 "${CBT_OUT}" | tr '\n' ' ')"; }
fSyHead(){ fSyGit -C "$1" rev-parse HEAD; }

## Behind only: fast-forwards, and an edit in the tree comes through it.
fSyPushB notes.txt two; printf 'mine\n' >"${syA}/lib/out.note"; printf 'edit\n' >>"${syA}/.gitignore"
fSyRun
{ ((syRc == 0)) && [[ "${syOut}" == *"OK: fast-forwarded 1 commit(s) from origin/dev"* && "$(fSyHead "${syA}")" == "$(fSyHead "${syB}")" ]] \
	&& grep -qx edit "${syA}/.gitignore" && [[ -f "${syA}/lib/out.note" && -z "$(fSyGit -C "${syA}" stash list)" ]]; } && _pass ddydg "sync: behind, fast-forward" \
	|| _fail ddydg "sync: behind, fast-forward" "$(fSyTail)"
{ [[ -x "${syA}/.git/hooks/pre-push" ]] && grep -qF 'cicd/utility/pre-push' "${syA}/.git/hooks/pre-push"; } && _pass ddydh "gate hook added" \
	|| _fail ddydh "gate hook added" "hook=[$(cat "${syA}/.git/hooks/pre-push" 2>&1)]"
fSyGit -C "${syA}" checkout -q -- .gitignore

## --no-sync leaves it behind.
fSyPushB notes.txt three; syWas="$(fSyHead "${syA}")"
fSyRun --no-sync
{ ((syRc == 0)) && [[ "$(fSyHead "${syA}")" == "${syWas}" && "${syOut}" != *"fast-forwarded"* ]]; } && _pass ddydj "sync: --no-sync" \
	|| _fail ddydj "sync: --no-sync" "$(fSyTail)"

## A change to the pipeline itself starts the run over on the new copy.
fSyPushB cicd/config.bash '## from b'
fSyRun
{ ((syRc == 0)) && [[ "${syOut}" == *"OK: fast-forwarded 2 commit(s)"* && "${syOut}" == *"starting over"* && "${syOut}" == *"OK: integration harness"* ]] \
	&& [[ "$(grep -c 'fast-forwarded' <<<"${syOut}")" == 1 ]]; } && _pass ddydk "sync: pipeline changed, restart" \
	|| _fail ddydk "sync: pipeline changed, restart" "$(fSyTail)"

## Diverged stops before anything is built.
fSyPushB notes.txt four; printf 'a\n' >>"${syA}/notes.txt"; fSyGit -C "${syA}" commit -qam "a"
fSyRun
{ ((syRc == 1)) && [[ "${syOut}" == *"have diverged (1 ahead, 1 behind)"* && "${syOut}" != *"; Starting "* ]]; } && _pass ddydm "sync: diverged stops" \
	|| _fail ddydm "sync: diverged stops" "$(fSyTail)"
fSyGit -C "${syA}" reset -q --hard origin/dev

## No upstream, or no remote to reach, warns and goes on.
fSyGit -C "${syA}" checkout -q -b solo
fSyRun
{ ((syRc == 0)) && [[ "${syOut}" == *"WARNING: no upstream branch"* && "${syOut}" == *"OK: integration harness"* ]]; } && _pass ddydn "sync: no upstream warns" \
	|| _fail ddydn "sync: no upstream warns" "$(fSyTail)"
fSyGit -C "${syA}" checkout -q dev
fSyGit -C "${syA}" remote set-url origin "${syDir}/gone.git"
fSyRun
{ ((syRc == 0)) && [[ "${syOut}" == *"WARNING: couldn't fetch"* && "${syOut}" == *"OK: integration harness"* ]]; } && _pass ddydp "sync: offline warns" \
	|| _fail ddydp "sync: offline warns" "$(fSyTail)"
fSyGit -C "${syA}" remote set-url origin "${syDir}/o.git"

## The hook gates dev and main only, and not a delete or a publish.
syZeros="0000000000000000000000000000000000000000"; syHeadA="$(fSyHead "${syA}")"
fSyHook(){
	syRc=0
	## In a container run the outer step list and container flag would reach the gate it starts.
	( cd "${syA}" && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u CICD_GATE_PASSED -u CICD_STEPS CICD_NO_SKIP=0 CICD_IN_CONTAINER=0 \
		HOME="${syDir}/home" TMPDIR="${syDir}/tmp" HOST_TEMP="${syDir}/tmp" PATH="${ceBin}:${PATH}" "$@" \
		bash "${syA}/.git/hooks/pre-push" origin "${syDir}/o.git" <<<"${syLine}" >"${CBT_OUT}" 2>&1 ) || syRc=$?
	syOut="$(<"${CBT_OUT}")"
}
## Retired 2026-10-25 by the standard flags reset item: a push to dev is no
## longer gated. dedrf checks the hook now.
#syLine="refs/heads/dev ${syHeadA} refs/heads/dev ${syZeros}"; fSyHook env
#syDev=0; { ((syRc == 0)) && [[ "${syOut}" == *"OK: gate passed"* && "${syOut}" != *"Starting Tests ]"* ]]; } && syDev=1
#syLine="refs/heads/x ${syHeadA} refs/heads/feature ${syZeros}"; fSyHook env
#syFeat=0; { ((syRc == 0)) && [[ -z "${syOut}" ]]; } && syFeat=1
#syLine="(delete) ${syZeros} refs/heads/main ${syHeadA}"; fSyHook env
#syDel=0; { ((syRc == 0)) && [[ -z "${syOut}" ]]; } && syDel=1
#syLine="refs/heads/dev ${syHeadA} refs/heads/dev ${syZeros}"; fSyHook env CICD_GATE_PASSED=1
#syPub=0; { ((syRc == 0)) && [[ -z "${syOut}" ]]; } && syPub=1
#((syDev && syFeat && syDel && syPub)) && _pass ddydq "pre-push: dev/main only" \
#	|| _fail ddydq "pre-push: dev/main only" "dev=${syDev} feature=${syFeat} delete=${syDel} publish=${syPub} $(fSyTail)"

## The hook runs the merge gate for a push to main only, and not for one that
## changes only the paths MERGE_GATE_SKIP names. A main it can't compare
## against, new or never fetched here, is gated. Dev, other branches, deletes
## and the pipeline's own publish go through.
syBase="$(fSyHead "${syA}")"
fSyGit -C "${syA}" checkout -q -b hk
mkdir -p "${syA}/docs"; printf 'd\n' >"${syA}/docs/a.md"; printf 'n\n' >"${syA}/notes.md"
fSyGit -C "${syA}" add docs/a.md notes.md; fSyGit -C "${syA}" commit -qm docs; syDocs="$(fSyHead "${syA}")"
printf 'c\n' >"${syA}/lib/code.txt"; fSyGit -C "${syA}" add lib/code.txt; fSyGit -C "${syA}" commit -qm code; syCode="$(fSyHead "${syA}")"
fSyGit -C "${syA}" checkout -q dev
syHk=""; syOther=""
for syCase in "dev:${syCode}:${syBase}" "feature:${syCode}:${syZeros}" "main:${syDocs}:${syBase}" "main:${syCode}:${syDocs}" "main:${syCode}:${syBase}" \
	"main:${syDocs}:${syZeros}" "main:${syDocs}:1111111111111111111111111111111111111111" "main:${syZeros}:${syBase}" "main:${syCode}:${syBase}:published"; do
	IFS=: read -r syRef syLocal syRemote syPub <<<"${syCase}"
	syLine="refs/heads/hk ${syLocal} refs/heads/${syRef} ${syRemote}"
	if [[ -n "${syPub}" ]]; then fSyHook env CICD_GATE_PASSED=1; else fSyHook env CE_KNOBS="${syDir}/knobs"; fi
	if [[ "${syOut}" == *"running the merge gate for main"* && "${syOut}" == *"local CI/CD (--merge-gate): "* && "${syOut}" == *"CI/CD: done."* ]]; then syHk+="gate:${syRc};"
	elif [[ "${syOut}" == "[ pre-push: only paths in MERGE_GATE_SKIP changed, so no merge gate for main ]" ]]; then syHk+="skip:${syRc};"
	elif [[ -z "${syOut}" ]]; then syHk+="none:${syRc};"
	else syHk+="other:${syRc};"; syOther="${syOther:-${syOut//$'\n'/ }}"; fi
done
fSyGit -C "${syA}" branch -qD hk
[[ "${syHk}" == "none:0;none:0;skip:0;gate:0;gate:0;gate:0;gate:0;none:0;none:0;" ]] && _pass dedrf "pre-push: main only, and not for the skip list" \
	|| _fail dedrf "pre-push: main only, and not for the skip list" "got=[${syHk}] first other=[${syOther}]"

## A failed gate refuses the push, and a hook already there is left alone.
syLine="refs/heads/main ${syHeadA} refs/heads/main ${syZeros}"; fSyHook env CE_GATE_FAIL=1
{ ((syRc != 0)) && [[ "${syOut}" == *"running the merge gate"* && "${syOut}" != *"OK: gate passed"* ]]; } && _pass ddyds "pre-push: failed gate refuses" \
	|| _fail ddyds "pre-push: failed gate refuses" "$(fSyTail)"
printf '%s\n' '#!/bin/sh' 'exit 0' >"${syDir}/mine"; chmod +x "${syDir}/mine"
fSyGit -C "${syA}" config core.hooksPath "${syDir}/hooks2"; mkdir -p "${syDir}/hooks2"; cp "${syDir}/mine" "${syDir}/hooks2/pre-push"
fSyRun --no-sync
{ ((syRc == 0)) && cmp -s "${syDir}/mine" "${syDir}/hooks2/pre-push" && [[ "${syOut}" == *"CI/CD: done."* && "${syOut}" != *"added the pre-push hook"* ]]; } && _pass ddydr "a run keeps an existing hook" \
	|| _fail ddydr "a run keeps an existing hook" "$(fSyTail)"
fSyGit -C "${syA}" config --unset core.hooksPath

## The backlog runs and the merge gate never sync, dogfood, publish, install,
## prompt, or rewrite a tracked file. This clone is one commit behind, and
## every stage that could leaves a mark: format and the screenshots write a
## tracked file, the gif replaces one and archives the old, the pins install,
## publish commits and pushes, dogfood copies, and a plain run adds the hook.
hoDir="${syDir}/ho"; hoA="${hoDir}/a"; hoMarks="${hoDir}/marks"
mkdir -p "${hoDir}/home"
fSyGit init -q --bare "${hoDir}/o.git"
fSyGit init -q "${hoA}"
mkdir -p "${hoA}/cicd/utility/include" "${hoA}/lib" "${hoA}/gif"
cp "${ceRepo}/cicd/cicd.bash" "${ceRepo}/cicd/config.bash" "${hoA}/cicd/"
cp "${ceRepo}/cicd/utility/include/gfs-rotate.bash" "${ceRepo}/cicd/utility/include/machine-use.bash" "${ceRepo}/cicd/utility/include/safe-rm.bash" "${hoA}/cicd/utility/include/"
cp "${meDir}/utility/pre-push" "${hoA}/cicd/utility/"; cp "${ceRepo}/lib/out" "${hoA}/lib/"; cp "${ceRepo}/gif.py" "${hoA}/"
printf '%s\n' '#!/usr/bin/env bash' 'echo shot >>"$1/tracked.txt"' >"${hoA}/shot.bash"
cat >>"${hoA}/cicd/config.bash" <<'EOF'
FMT_CMD=(sh -c 'echo formatted >>tracked.txt'); FMT_CHECK_CMD=(true)
PIN_TOOLS_CMD=(sh -c 'for a; do [ "$a" = --check ] && exit 0; done; touch "$HO_MARKS/installed"' sh)
DOGFOOD_FIXED_DESTS=("${HO_MARKS}/bin"); DO_SCREENSHOTS=1; SCREENSHOT_CMD=(shot.bash)
DO_DEMOGIF=1; DEMOGIF_CONTAINER_ONLY=0; DEMOGIF_ARCHIVE_DIR="${HO_MARKS}/gifs"
GIT_PUBLISH=(sh -c 'git commit -q --allow-empty -m published && git push -q origin HEAD:refs/heads/published' sh)
EOF
printf 'base\n' >"${hoA}/tracked.txt"; printf 'old gif\n' >"${hoA}/gif/demo.gif"
printf '%s\n' 'lib/bin/' 'soak/' 'codeql/' 'prof/' 'dist/' >"${hoA}/.gitignore"
fSyGit -C "${hoA}" add -A; fSyGit -C "${hoA}" commit -qm one
fSyGit -C "${hoA}" config user.name t; fSyGit -C "${hoA}" config user.email t@example.com
fSyGit -C "${hoA}" remote add origin "${hoDir}/o.git"; fSyGit -C "${hoA}" push -q -u origin dev 2>/dev/null
hoBase="$(fSyHead "${hoA}")"
fSyGit clone -q "${hoDir}/o.git" "${hoDir}/b" 2>/dev/null; printf 'b\n' >"${hoDir}/b/other.txt"
fSyGit -C "${hoDir}/b" add other.txt; fSyGit -C "${hoDir}/b" commit -qm b; fSyGit -C "${hoDir}/b" push -q origin dev 2>/dev/null
hoAhead="$(fSyHead "${hoDir}/b")"
## Back to one commit behind, with no marks, and optionally another cicd.bash.
fHoReset(){
	fSyGit -C "${hoA}" reset -q --hard "${hoBase}"; fSyGit -C "${hoA}" clean -qfd
	fSyGit -C "${hoDir}/o.git" update-ref refs/heads/dev "${hoAhead}"
	fSyGit -C "${hoDir}/o.git" update-ref -d refs/heads/published 2>/dev/null || true
	fTreeGone "${hoMarks}" "${hoA}/.git/hooks/pre-push"; mkdir -p "${hoMarks}/bin"
	if [[ -n "${1:-}" ]]; then cp "$1" "${hoA}/cicd/cicd.bash"; fi
	hoStatus="$(fSyGit -C "${hoA}" status --porcelain)"; hoRefs="$(fSyGit -C "${hoDir}/o.git" for-each-ref)"
}
## No -y, and stdin closed, so a prompt would fail the run.
fHoRun(){
	hoRc=0
	( cd "${hoDir}" && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u CICDTEST_EXE -u CICDTEST_DO_LONGTEST -u CICDTEST_DO_PERF -u CICDTEST_QUICK -u CICDTEST_AREAS \
		HOME="${hoDir}/home" TMPDIR="${syDir}/tmp" HOST_TEMP="${syDir}/tmp" PATH="${ceBin}:${PATH}" CE_KNOBS="${hoDir}/knobs" HO_MARKS="${hoMarks}" CICD_NO_SKIP=0 CICD_IN_CONTAINER=0 \
		bash "${hoA}/cicd/cicd.bash" "$@" </dev/null >"${CBT_OUT}" 2>&1 ) || hoRc=$?
	hoOut="$(<"${CBT_OUT}")"
}
## The marks the last run left, by name, or nothing.
fHoMarks(){
	local m=""
	[[ "$(fSyGit -C "${hoA}" status --porcelain)" == "${hoStatus}" ]] || m+="tracked "
	[[ "$(fSyHead "${hoA}")" == "${hoBase}" ]] || m+="head "
	[[ "$(fSyGit -C "${hoDir}/o.git" for-each-ref)" == "${hoRefs}" ]] || m+="pushed "
	[[ ! -e "${hoMarks}/installed" ]] || m+="installed "
	[[ -z "$(ls -A "${hoMarks}/bin")" ]] || m+="dogfood "
	[[ ! -e "${hoA}/.git/hooks/pre-push" ]] || m+="hook "
	[[ ! -e "${hoMarks}/gifs" ]] || m+="gif-archive "
	[[ "${hoOut}" != *"; Starting Dogfood ]"* && "${hoOut}" != *"; Starting Backup + publish ]"* && "${hoOut}" != *"fast-forwarded"* ]] || m+="ran "
	[[ "${hoOut}" != *"Publish commit message"* ]] || m+="prompt "
	((hoRc == 0)) || m+="rc=${hoRc} "
	printf '%s' "${m% }"
}
hoGot=""
for hoMode in --backlog-run-quick --backlog-run-full --merge-gate --gate --ci; do
	fHoReset; fHoRun "${hoMode}"; hoGot+="${hoMode}:[$(fHoMarks)] "
done
## Each line of cicd.bash that keeps a stage off, taken out on its own, leaves
## that stage's mark on a merge gate run. So a clean run above means the stages
## were off, not that nothing could tell. Each is MARK|LINE|WHAT TO PUT THERE.
hoMut=""
while IFS='|' read -r hoWant hoLine hoNew; do
	if ! awk -v l="${hoLine}" -v r="${hoNew}" '$0 == l { n++; if (r != "") print r; next } { print } END { exit n != 1 }' "${ceRepo}/cicd/cicd.bash" >"${hoDir}/cicd.mut"; then
		hoMut+="${hoWant}:not-one-line "; continue
	fi
	fHoReset "${hoDir}/cicd.mut"; fHoRun --merge-gate; hoMarksGot="$(fHoMarks)"
	if [[ " ${hoMarksGot} " == *" ${hoWant} "* ]]; then hoMut+="${hoWant}:ok "; else hoMut+="${hoWant}:missed[${hoMarksGot}] "; fi
done <<'EOF'
head|	do_sync=0|
tracked|	FMT_CMD=()|
dogfood|	DOGFOOD_FIXED_DESTS=(); DOGFOOD_CROSS=()|
tracked|	DO_SCREENSHOTS=0|
pushed|	GIT_PUBLISH=()|
installed|	if ((${#PIN_TOOLS_CMD[@]})); then PIN_TOOLS_CMD+=(--check); fi|
tracked|	if [[ -n "${run_mode}" ]]; then demogif_tmp="${run_tmp}/demo.gif"; fi|
hook|	if [[ -z "${run_mode}" ]]; then fInstallGateHook; fi|	fInstallGateHook
EOF
## And a plain run leaves every mark there is.
fHoReset; fHoRun -y -m plain; hoPlain="$(fHoMarks)"
{ [[ "${hoGot}" == "--backlog-run-quick:[] --backlog-run-full:[] --merge-gate:[] --gate:[] --ci:[] " && "${hoPlain}" == "tracked head pushed installed dogfood hook gif-archive ran" ]]; } \
	&& _pass dedrd "the backlog runs and the merge gate change nothing they mustn't" \
	|| _fail dedrd "the backlog runs and the merge gate change nothing they mustn't" "got=[${hoGot}] plain=[${hoPlain}] $(tail -3 "${CBT_OUT}" | tr '\n' ' ')"
[[ "${hoMut}" == "head:ok tracked:ok dogfood:ok tracked:ok pushed:ok installed:ok tracked:ok hook:ok " ]] \
	&& _pass dedre "each stage left on in the merge gate is caught" \
	|| _fail dedre "each stage left on in the merge gate is caught" "got=[${hoMut}]"
fi  ## area ci


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Harness self-check. This whole run again, against a program that refuses
## everything, with Go off the PATH and the perf section on. Nearly every check
## fails, and each failure has to be counted and the run carried on to the
## summary. A section that needs Go skips instead. A fake go stands in for a
## missing one, since go can share a dir with tools the run needs.
if fArea self && [[ "${CICDTEST_SELFCHECK:-0}" != "1" ]]; then
	section "Harness self-check"
	## Every section is in an area, and a run of one area runs only its
	## sections and passes. A name that isn't an area stops the run first.
	haRc=0; haList="$(bash "${meDir}/test.bash" --areas 2>&1)" || haRc=$?
	haSections="$(grep -cE '^[[:space:]]*section "' "${meDir}/test.bash")"
	haListed="$(cut -s -f2 <<<"${haList}" | tr ';' '\n' | grep -c . || true)"
	haRun=0; CICDTEST_AREAS=config bash "${meDir}/test.bash" </dev/null >"${CBT_TMP}/areas-one.out" 2>&1 || haRun=$?
	haRan="$(grep -aoE '>>> [^[:cntrl:]]*' "${CBT_TMP}/areas-one.out" | tr '\n' ';' || true)"
	haBad=0; CICDTEST_AREAS="config nope" bash "${meDir}/test.bash" </dev/null >"${CBT_TMP}/areas-bad.out" 2>&1 || haBad=$?
	{ ((haRc == 0 && haRun == 0 && haBad == 2)) && [[ "${haListed}" == "${haSections}" && "${haRan}" == ">>> Config file;>>> Config migration;" ]] \
		&& grep -qF 'no area named nope' "${CBT_TMP}/areas-bad.out" && ! grep -qE '^(PASS|FAIL) ' "${CBT_TMP}/areas-bad.out"; } \
		&& _pass dedrj "harness areas: every section in one, one runs alone" \
		|| _fail dedrj "harness areas: every section in one, one runs alone" "rc=${haRc}/${haRun}/${haBad} listed=${haListed} of ${haSections} ran=[${haRan}] $(tail -2 "${CBT_TMP}/areas-one.out" | tr '\n' ' ')"
	hsDir="${CBT_TMP}/hs"; mkdir -p "${hsDir}/bin" "${hsDir}/tmp"
	printf '%s\n' '#!/bin/sh' 'echo "refused" >&2' 'exit 1' >"${hsDir}/refuse"
	printf '%s\n' '#!/bin/sh' 'echo "go: command not found" >&2' 'exit 127' >"${hsDir}/bin/go"
	chmod +x "${hsDir}/refuse" "${hsDir}/bin/go"
	hsrc=0
	CICDTEST_SELFCHECK=1 CICDTEST_AREAS="" CICDTEST_EXE="${hsDir}/refuse" CICDTEST_DO_LONGTEST=0 CICDTEST_DO_PERF=1 CICDTEST_QUICK=1 CICDTEST_FUZZ_ITERS=2 CICD_NO_SKIP=1 \
		TMPDIR="${hsDir}/tmp" PATH="${hsDir}/bin:${PATH}" bash "${meDir}/test.bash" </dev/null >"${hsDir}/out" 2>&1 || hsrc=$?
	hsSummary="$(grep -E 'FAIL +[0-9]+ of [0-9]+ checks failed' "${hsDir}/out" || true)"
	hsAbort="$(grep -F 'HARNESS ABORTED' "${hsDir}/out" | head -3 || true)"
	{ ((hsrc == 1)) && [[ -n "${hsSummary}" && -z "${hsAbort}" ]]; } && _pass ddgmx "all-fail run reaches summary" \
		|| _fail ddgmx "all-fail run reaches summary" "rc=${hsrc} aborts=[${hsAbort}] tail=[$(tail -3 "${hsDir}/out" | tr '\n' ' ')]"
	## Under CICD_NO_SKIP the skips Go's absence caused fail the run, and the
	## one --quick asked for doesn't.
	hsNoSkip="$(grep -F 'skipped under CICD_NO_SKIP=1: ' "${hsDir}/out" || true)"
	{ [[ "${hsNoSkip}" == *daq8s* && "${hsNoSkip}" != *ddge9* ]]; } && _pass ddrpf "NO_SKIP asked vs unasked" \
		|| _fail ddrpf "NO_SKIP asked vs unasked" "line=[${hsNoSkip}]"
	grep -qF 'reactor module skipped: needs a Go 1.24+ toolchain' "${hsDir}/out" && _pass ddgmy "reactor skip, no Go" \
		|| _fail ddgmy "reactor skip, no Go" "no skip line for the reactor section"
	hsGoFail="$(grep -oE ' FAIL (EloQXv[6-9]|ErftBA[89A-D]) ' "${hsDir}/out" | sort -u | tr -d '\n' || true)"
	{ grep -qF 'frontend parity skipped: needs a Go toolchain' "${hsDir}/out" && grep -qF 'macOS universal binary tests skipped: needs a Go toolchain' "${hsDir}/out" \
		&& [[ -z "${hsGoFail}" ]]; } && _pass ddgtm "parity/macOS skip, no Go" \
		|| _fail ddgtm "parity/macOS skip, no Go" "skip lines missing or failures: [${hsGoFail}]"
	## A failed interop check names the first sample that differs.
	if command -v node >/dev/null 2>&1 && [[ -d "${meDir}/utility/interop/thirdparty" ]]; then
		hsDiff="$(grep -m1 -A1 -F 'interop encode == qntm base2048' "${hsDir}/out" | tail -1 || true)"
		[[ "${hsDiff}" =~ ^\ +sample\ [0-9]+\ of\ [0-9]+/[0-9]+:\  ]] && _pass ddgmz "interop failure detail" \
			|| _fail ddgmz "interop failure detail" "detail=[${hsDiff}]"
	else
		_warn ddgmz "interop detail not checked: needs node and the vendored references"
	fi
fi  ## area self


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Performance: streaming throughput of the binary path (long test only)
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## A repeatable throughput baseline for the streaming binary<->text path, with
## the system base64 alongside for context. Round-trips must still be
## bit-perfect; the numbers are informational and guard against regressions.
if fArea perf && ((doPerf)); then
	section "Performance and profiling"
	perf_mib=4
	perfsrc="${CBT_TMP}/perf_src"; perfmid="${CBT_TMP}/perf_mid"; perfout="${CBT_TMP}/perf_out"
	head -c "$((perf_mib * 1024 * 1024))" /dev/urandom >"$perfsrc"
	for base in 16 64u; do
		t0=$(date +%s.%N)
		"${TIMEOUT[@]}" "${EXE}" --from bytes --to "$base" <"$perfsrc" >"$perfmid" 2>/dev/null || true
		"${TIMEOUT[@]}" "${EXE}" --from "$base" --to bytes <"$perfmid" >"$perfout" 2>/dev/null || true
		t1=$(date +%s.%N)
		if cmp -s "$perfsrc" "$perfout"; then
			mbps=$(awk "BEGIN{d=$t1-$t0; if(d>0) printf \"%.1f\", 2*$perf_mib/d; else print \"inf\"}")
			_pass d9hsg "perf ${base}: ${perf_mib} MiB round-trip (~${mbps} MiB/s)"
		else
			_fail d9hsg "perf ${base} round-trip" "output mismatch"
		fi
	done
	if command -v base64 >/dev/null 2>&1; then
		t0=$(date +%s.%N); base64 <"$perfsrc" >/dev/null; t1=$(date +%s.%N)
		refbps=$(awk "BEGIN{d=$t1-$t0; if(d>0) printf \"%.1f\", $perf_mib/d; else print \"inf\"}")
		printf '  %sreference: system base64 encode ~%s MiB/s%s\n' "${dim}" "$refbps" "${rst}"
	fi

	## Resource profile: peak memory and wall time for a large streaming encode,
	## via GNU time when available. Informational, but it flags a memory or speed
	## regression the throughput number alone would miss.
	if [[ -x /usr/bin/time ]]; then
		prof="${CBT_TMP}/prof"
		/usr/bin/time -v "${EXE}" --from bytes --to 64u <"$perfsrc" >"$perfmid" 2>"$prof" || true
		peak=$(awk -F': ' '/Maximum resident set size/{print $2}' "$prof")
		wall=$(awk -F': ' '/wall clock/{print $NF}' "$prof")
		printf '  %sprofile: base64url encode of %s MiB - peak RSS %s KiB, wall %s%s\n' "${dim}" "$perf_mib" "${peak:-?}" "${wall:-?}" "${rst}"
	fi

	## Peak memory must not scale with input size for any base that streams. This
	## is the guard that matters for the multi-byte bases: if one of them quietly
	## stops taking the streaming path it still produces correct output, just at
	## several hundred MiB instead of about twenty, which no round-trip check sees.
	if [[ -x /usr/bin/time ]]; then
		memsrc="${CBT_TMP}/mem_src"; memenc="${CBT_TMP}/mem_enc"; memprof="${CBT_TMP}/mem_prof"
		mem_mib=24
		mem_ceiling=120000 # KiB; streaming sits near 20 MiB, buffered runs 10-25x the input
		head -c "$((mem_mib * 1024 * 1024))" /dev/urandom >"$memsrc"
		## Every power-of-2 base, since which of the two streaming paths a base
		## takes depends on its symbol widths, and that is exactly what a new or
		## renamed base changes. The codecs are left out: they still buffer.
		for base in "${POW2_BASES[@]}"; do
			/usr/bin/time -f '%M' "${EXE}" --from bytes --to "$base" --no-newline <"$memsrc" >"$memenc" 2>"$memprof" || true
			encpeak=$(tail -1 "$memprof")
			/usr/bin/time -f '%M' "${EXE}" --from "$base" --to bytes <"$memenc" >/dev/null 2>"$memprof" || true
			decpeak=$(tail -1 "$memprof")
			if [[ "$encpeak" =~ ^[0-9]+$ && "$decpeak" =~ ^[0-9]+$ ]] \
				&& ((encpeak < mem_ceiling && decpeak < mem_ceiling)); then
				_pass dacw5 "constant memory via ${base} (${mem_mib} MiB in, peak ${encpeak}/${decpeak} KiB)"
			else
				_fail dacw5 "constant memory via ${base}" "peak enc=${encpeak} dec=${decpeak} KiB, ceiling ${mem_ceiling}"
			fi
		done
	fi

	## Throughput of a non-power-of-2 binary-to-text codec (base91), so a speed
	## regression in the codec path shows up next to the bit-packing numbers. Must
	## still round-trip bit-perfectly.
	cxsrc="${CBT_TMP}/cx_src"; cxmid="${CBT_TMP}/cx_mid"; cxout="${CBT_TMP}/cx_out"
	cx_mib=1; ((doLong)) && cx_mib=4
	head -c "$((cx_mib * 1024 * 1024))" /dev/urandom >"$cxsrc"
	t0=$(date +%s.%N)
	"${TIMEOUT[@]}" "${EXE}" --from bytes --to 91hk --no-newline <"$cxsrc" >"$cxmid" 2>/dev/null || true
	"${TIMEOUT[@]}" "${EXE}" --from 91hk --to bytes --no-newline <"$cxmid" >"$cxout" 2>/dev/null || true
	t1=$(date +%s.%N)
	if cmp -s "$cxsrc" "$cxout"; then
		cxbps=$(awk "BEGIN{d=$t1-$t0; if(d>0) printf \"%.1f\", 2*$cx_mib/d; else print \"inf\"}")
		_pass d9jke "codec profile: ${cx_mib} MiB base-91 round-trip (~${cxbps} MiB/s)"
	else
		_fail d9jke "codec profile round-trip" "output mismatch"
	fi
fi  ## area perf


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
## Summary
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
printf '\n%s' "${b}"
printf '========================================================================%s\n' "${rst}"
for w in "${WARNINGS[@]}"; do printf '%s  SKIPPED  %s%s\n' "${ylw}" "$w" "${rst}"; done
## With every tool installed, a skip nobody asked for means one is missing after all.
noSkipFail=0
if [[ "${CICD_NO_SKIP:-0}" == "1" ]] && ((${#UNASKED[@]})); then
	noSkipFail=1
	printf '%s  FAIL  skipped under CICD_NO_SKIP=1: %s%s\n' "${red}${b}" "${UNASKED[*]}" "${rst}"
fi
## A run that checked nothing proves nothing.
if ((TOTAL == 0)); then
	printf '%s  FAIL  no checks ran%s\n' "${red}${b}" "${rst}"
	exit 1
fi
if ((FAIL == 0 && ! noSkipFail)); then
	printf '%s  PASS  %d/%d checks%s\n' "${grn}${b}" "$PASS" "$TOTAL" "${rst}"
	exit 0
fi
if ((FAIL)); then
	printf '%s  FAIL  %d of %d checks failed%s\n' "${red}${b}" "$FAIL" "$TOTAL" "${rst}"
	for f in "${FAILURES[@]}"; do printf '    %s- %s%s\n' "${red}" "$f" "${rst}"; done
fi
exit 1


#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
##	Script history:
#••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••••
##		- 2026-07-03 JC: Rewrote as a self-contained, table-driven harness. Bases enumerated from the binary, so new bases are covered automatically. Added security/robustness and binary-alignment checks. Prior harness kept under legacy/.
