"""Bind only in Linux's disposable full native server build."""
from pathlib import Path
from dd_observer import section, definition


def install(tree, server):
    from event_loop import HERE, replace
    import socket_dispatch
    root = Path(__file__).resolve().parents[1]/"tests/dd"
    scheduler = (server/"dd_scheduler.goose").read_text()
    query = section(scheduler, '"SELECT value FROM worker_kv WHERE', '", p);')
    storage = (server/"dd_storage.goose").read_text()
    # Use L58's actual socket and dispatch selector. Reuse the full
    # scheduler, connection table, request compiler and encoding service
    # already linked into this server instead of embedding probe copies.
    selected = socket_dispatch.select(server,storage,query,"","")
    imports = selected[:selected.index("fn main()")]
    selected = selected[selected.index("fn commit_step("):]
    selected = selected.replace(definition(scheduler,"fn pending_commit("),"")
    selected = selected[:selected.index("const CONN_HTTP:")] + selected[selected.index("fn dispatch_writes("):]
    selected = replace(selected,"import guest.dd_encoder_service;","")
    owner = (HERE/"shard_owner.goose").read_text()
    lanes = (root/"native_lanes.goose").read_text()
    module = "\n".join((imports, (root/"admitted.goose").read_text(),
        'const LOOKUP: const u8[:] = '+query+'";',
        section(owner,"struct Ticket","struct Dispatch"),definition(owner,"fn same_ticket("),
        "import sqlite.lane;\nimport sqlite.sql_owner;",
        definition(lanes,"fn incoming("),definition(lanes,"fn terminal("),
        definition(lanes,"fn stop_generation("),selected,(root/"callbacks.goose").read_text()))
    dest = tree/"src/guest"
    (dest/"dd_persistence.goose").write_text(module)
    app = dest/"dd_host.goose"
    app.write_text("import guest.dd_persistence;\n"+replace(app.read_text(),"fn main() {",'''fn main() {
    if arg_count() == 26 {
        var marker: u8[>..] = [];
        arg(8,marker);
        assert(marker[..] == "dd-storage-v1");
        admitted_storage();
        return;
    }'''))
