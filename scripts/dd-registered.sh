#!/usr/bin/env bash
# Linux's registered native driver needs a private Linux checkout.
set -euo pipefail
cd "$(dirname "$0")/.."
linux=${1:?usage: scripts/dd-registered.sh /path/to/goose-linux [--check-blocker | --composed] [/path/to/goose-codecs [--https /path/to/goose-https [--stock-dd /path/to/dd_server]]]}
shift
mode=()
pin=45dcc259855d6fc68da6fc31ab369690bdf74000
selector=dd_registered
unset DD_OVERFLOW_STOCK DD_OVERFLOW_HTTPS
if [[ ${1:-} == --composed ]]; then
    shift
    if [[ $# == 5 && $4 == --stock-dd ]]; then
        DD_OVERFLOW_STOCK=$(realpath -e "$5")
        DD_OVERFLOW_HTTPS=$(realpath -e "$3")
        export DD_OVERFLOW_STOCK DD_OVERFLOW_HTTPS
        set -- "$1" "$2" "$3"
    fi
    [[ $# == 3 && $2 == --https ]] || { echo "composed gate requires codecs and HTTPS checkouts" >&2; exit 2; }
    selector=dd_composed
    pin=2e6084b41c638944f69b9021bc09fec5c42e05e9
    mode=(--persist)
fi
if [[ $selector == dd_registered && ${1:-} == --check-blocker ]]; then mode=(--check-blocker); shift; fi
if (( $# > 1 )) && [[ $# != 3 || $2 != --https ]]; then exit 2; fi
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
git -C "$linux" archive "$pin" | tar -xf - -C "$stage"
cmp vendor/dd-abi/sql_abi.tsv "$stage/integration/sql_abi.tsv"
cmp vendor/dd-abi/sql_abi.py "$stage/integration/sql_abi.py"
(cd vendor/dd-abi && sha256sum -c SHA256SUMS)
mkdir "$stage/build"
for input in toolchain/linux/*.tar.gz; do
    if [[ -f "$input" ]]; then cp "$input" "$stage/build/"; fi
done
for digest in 836c4efae609a4bff5a58fbf4290801073ee5f4162d8fee6ea07c93d68f19892 f87b98eaee971505eb8068b0c09de28feec996050d3394bff3360b1635346512; do
    if [[ -f "toolchain/$digest" ]]; then cp "toolchain/$digest" "$stage/build/$digest.tar.gz"; fi
done
dd=toolchain/abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67
if [[ -f "$dd" ]]; then cp "$dd" "$stage/build/dd.tar.gz"; fi
/usr/bin/python3 -B "scripts/$selector.py" "$stage/integration"
source scripts/dd_stock.sh
rev=ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae
echo "${dd#toolchain/}  $dd" | sha256sum --check --status
export GOOSEW_DAEMON=0
for opt in -O0 -O2; do
    oracle=$(mktemp -d "$stage/oracle.XXXXXX")
    mkdir "$oracle/out" "$oracle/tests"
    tar -xzf "$dd" --strip-components=1 -C "$oracle" "dd-$rev/src"
    build_stock_consumer "$oracle" "$oracle/out" "$opt"
    if [[ -n ${DD_OVERFLOW_STOCK:-} ]]; then
        toolchain/goose-to-wasm-v2026.6-25-linux-x64/bin/goosew main.goose --target wasm-direct \
            --wasm-memory64 --wasm-fixed-regions --wasm-max-pages 65536 "$opt" -o "$oracle/out/reader.wasm"
        toolchain/wtime/wtime-aot "$oracle/out/reader.wasm" --backend x64 -o "$oracle/out/reader"
    fi
    cp tests/{dd_admitted,dd_overflow,dd_callbacks,dd_mutations,dd_dispatch,dd_lanes,dd_oracle,wal_append}.py "$oracle/tests/"
    export DD_STOCK_TEST="$oracle/tests/dd_mutations.py"
    GOOSE_OPT="$opt" GOOSEW_DAEMON=0 /usr/bin/python3 -B "$stage/integration/full_dd_native.py" "${mode[@]}" "$PWD" "$@"
    if [[ -n ${DD_OVERFLOW_STOCK:-} ]]; then
        test -f "$oracle/tests/overflow-verified"
    fi
done
if [[ -n ${DD_OVERFLOW_STOCK:-} ]]; then
    echo "PASS overflow deployment differential in both native profiles"
elif [[ $selector == dd_composed ]]; then
    echo "NOT RUN overflow deployment differential requires --stock-dd /path/to/pinned/dd_server" >&2
fi
