# Shared stock-DD SQL transport. Only edit a freshly unpacked source tree.
build_stock_consumer() {
    local stage=$1 output=$2 opt=$3
    local src="$stage/src"
    local goosew=toolchain/goose-to-wasm-v2026.6-2-linux-x64/bin/goosew
    local aot=toolchain/wtime/wtime-aot
    # Leave the checkout and all synchronous operations untouched. Drop the asynchronous
    # worker entry point from the test copy and keep the consumer's own open pragmas.
    sed -i '/^thread_fn sql_worker()/,$d' "$src/dd_storage.goose"
    echo 'fn db_drain_workers() { abort("async worker outside oracle scope"); }' >> "$src/dd_storage.goose"
    sed -n '/^fn dd_db_open(/,$p' "$src/sqlite/host.goose" > "$stage/open.goose"
    cat tests/dd/transport.goose "$stage/open.goose" > "$src/sqlite/host.goose"
    cp tests/dd/{state_trace,group_trace}.goose "$src"
    cp tests/dd/consumer.goose "$src/consumer.goose"
    "$goosew" "$src/consumer.goose" --target wasm-direct "$opt" -o "$output/dd.wasm"
    "$aot" "$output/dd.wasm" --backend x64 -o "$output/dd-consumer"
}
