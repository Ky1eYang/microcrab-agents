//! Static, parameterized Rhai workflow scripts executed via `microcrab:session/session@0.6.0::eval-rhai`.
//! Never string-interpolate untrusted inputs into Rhai source code; always pass JSON via `args`.

pub const init_script =
    \\vars::set_scoped("orchestrator_env", args.env, "visible", "persisted", ["client"]);
    \\vars::set_scoped("orchestrator_topology", #{ nodes: #{}, edges: [] }, "visible", "persisted");
    \\vars::set_scoped("orchestrator_mcp", #{}, "visible", "persisted");
    \\#{ ok: true }
;

pub const deploy_topology_script =
    \\let topo = if vars::has("orchestrator_topology") { vars::get("orchestrator_topology") } else { #{ nodes: #{}, edges: [] } };
    \\if topo == () { topo = #{ nodes: #{}, edges: [] }; }
    \\if !("nodes" in topo) || topo.nodes == () { topo.nodes = #{}; }
    \\if !("edges" in topo) || topo.edges == () { topo.edges = []; }
    \\let deployed_roles = [];
    \\for node in args.nodes {
    \\    let role = node.role;
    \\    if role in topo.nodes {
    \\        throw "INVALID_ARGUMENT: role '" + role + "' is already active in orchestrator_topology";
    \\    }
    \\    let req = #{
    \\        action: "start",
    \\        target: node.target,
    \\        role: role,
    \\        input: node.input,
    \\        interaction: node.interaction
    \\    };
    \\    if "mode" in node && node.mode != () { req.mode = node.mode; }
    \\    if "model_id" in node && node.model_id != () { req.model_id = node.model_id; }
    \\    if "context_mode" in node && node.context_mode != () { req.context_mode = node.context_mode; }
    \\    if "context_k" in node && node.context_k != () { req.context_k = node.context_k; }
    \\    if "references" in node && node.references != () { req.references = node.references; }
    \\    if "auto_allow" in node && node.auto_allow != () { req.auto_allow = node.auto_allow; }
    \\    if "timeout_ms" in node && node.timeout_ms != () { req.timeout_ms = node.timeout_ms; }
    \\    let receipt = session::delegate(req);
    \\    let entry = #{
    \\        role: role,
    \\        target: receipt.target,
    \\        mode: receipt.mode,
    \\        interaction: node.interaction,
    \\        child_id: receipt.child_id,
    \\        agent_id: receipt.agent_id,
    \\        handle_id: receipt.handle_id,
    \\        peers: []
    \\    };
    \\    topo.nodes[role] = entry;
    \\    deployed_roles.push(entry);
    \\}
    \\let linked_edges = [];
    \\for edge in args.edges {
    \\    let from_node = topo.nodes[edge.from_role];
    \\    let to_node = topo.nodes[edge.to_role];
    \\    if from_node.agent_id == () || to_node.agent_id == () {
    \\        throw "UNAVAILABLE: peer link requires persistent child communication identities";
    \\    }
    \\    let res = session::delegate(#{
    \\        action: "link",
    \\        source_agent_id: from_node.agent_id,
    \\        peer_agent_id: to_node.agent_id,
    \\        direction: edge.direction
    \\    });
    \\    if !(to_node.agent_id in topo.nodes[edge.from_role].peers) {
    \\        topo.nodes[edge.from_role].peers.push(to_node.agent_id);
    \\    }
    \\    if edge.direction == "bidirectional" && !(from_node.agent_id in topo.nodes[edge.to_role].peers) {
    \\        topo.nodes[edge.to_role].peers.push(from_node.agent_id);
    \\    }
    \\    let erec = #{
    \\        from_role: edge.from_role,
    \\        to_role: edge.to_role,
    \\        from_agent_id: from_node.agent_id,
    \\        to_agent_id: to_node.agent_id,
    \\        direction: edge.direction
    \\    };
    \\    topo.edges.push(erec);
    \\    linked_edges.push(res);
    \\}
    \\vars::set_scoped("orchestrator_topology", topo, "visible", "persisted");
    \\#{
    \\    status: "deployed",
    \\    preset: args.preset,
    \\    nodes: deployed_roles,
    \\    edges: linked_edges
    \\}
;

pub const link_script =
    \\let topo = if vars::has("orchestrator_topology") { vars::get("orchestrator_topology") } else { #{ nodes: #{}, edges: [] } };
    \\if topo == () || !("nodes" in topo) { throw "INVALID_ARGUMENT: no active orchestrator_topology"; }
    \\let from_role = if "from_role" in args && args.from_role != () { args.from_role } else { () };
    \\let from_agent_id = if "from_agent_id" in args && args.from_agent_id != () { args.from_agent_id } else { () };
    \\if from_agent_id == () && from_role != () {
    \\    if !(from_role in topo.nodes) { throw "INVALID_ARGUMENT: unknown from_role '" + from_role + "'"; }
    \\    from_agent_id = topo.nodes[from_role].agent_id;
    \\}
    \\let to_role = if "to_role" in args && args.to_role != () { args.to_role } else { () };
    \\let to_agent_id = if "to_agent_id" in args && args.to_agent_id != () { args.to_agent_id } else { () };
    \\if to_agent_id == () && to_role != () {
    \\    if !(to_role in topo.nodes) { throw "INVALID_ARGUMENT: unknown to_role '" + to_role + "'"; }
    \\    to_agent_id = topo.nodes[to_role].agent_id;
    \\}
    \\if from_agent_id == () || to_agent_id == () {
    \\    throw "INVALID_ARGUMENT: both source and peer role/agent_id are required";
    \\}
    \\let receipt = session::delegate(#{
    \\    action: args.action,
    \\    source_agent_id: from_agent_id,
    \\    peer_agent_id: to_agent_id,
    \\    direction: args.direction
    \\});
    \\for r in topo.nodes.keys() {
    \\    let n = topo.nodes[r];
    \\    if n.agent_id == from_agent_id {
    \\        if args.action == "link" {
    \\            if !(to_agent_id in n.peers) { topo.nodes[r].peers.push(to_agent_id); }
    \\        } else {
    \\            let next = [];
    \\            for p in n.peers { if p != to_agent_id { next.push(p); } }
    \\            topo.nodes[r].peers = next;
    \\        }
    \\    }
    \\    if args.direction == "bidirectional" && n.agent_id == to_agent_id {
    \\        if args.action == "link" {
    \\            if !(from_agent_id in n.peers) { topo.nodes[r].peers.push(from_agent_id); }
    \\        } else {
    \\            let next = [];
    \\            for p in n.peers { if p != from_agent_id { next.push(p); } }
    \\            topo.nodes[r].peers = next;
    \\        }
    \\    }
    \\}
    \\if args.action == "link" {
    \\    topo.edges.push(#{
    \\        from_role: from_role,
    \\        to_role: to_role,
    \\        from_agent_id: from_agent_id,
    \\        to_agent_id: to_agent_id,
    \\        direction: args.direction
    \\    });
    \\} else {
    \\    let kept = [];
    \\    for e in topo.edges {
    \\        let direct_match = e.from_agent_id == from_agent_id && e.to_agent_id == to_agent_id;
    \\        let rev_match = args.direction == "bidirectional" && e.from_agent_id == to_agent_id && e.to_agent_id == from_agent_id;
    \\        if !direct_match && !rev_match { kept.push(e); }
    \\    }
    \\    topo.edges = kept;
    \\}
    \\vars::set_scoped("orchestrator_topology", topo, "visible", "persisted");
    \\receipt
;

pub const dispatch_script =
    \\let topo = if vars::has("orchestrator_topology") { vars::get("orchestrator_topology") } else { #{ nodes: #{}, edges: [] } };
    \\if topo == () || !("nodes" in topo) { throw "INVALID_ARGUMENT: no active orchestrator_topology"; }
    \\let node = ();
    \\if "role" in args && args.role != () {
    \\    if !(args.role in topo.nodes) { throw "INVALID_ARGUMENT: unknown role '" + args.role + "'"; }
    \\    node = topo.nodes[args.role];
    \\} else if "agent_id" in args && args.agent_id != () {
    \\    for r in topo.nodes.keys() {
    \\        if topo.nodes[r].agent_id == args.agent_id { node = topo.nodes[r]; break; }
    \\    }
    \\}
    \\if args.channel == "follow_up" {
    \\    if node == () { throw "INVALID_ARGUMENT: follow_up requires a deployed topology role or agent_id"; }
    \\    let req = #{
    \\        action: "follow_up",
    \\        child_id: node.child_id,
    \\        target: node.target,
    \\        input: args.text
    \\    };
    \\    if "references" in args && args.references != () { req.references = args.references; }
    \\    session::delegate(req)
    \\} else {
    \\    let aid = if node != () { node.agent_id } else { args.agent_id };
    \\    if aid == () { throw "INVALID_ARGUMENT: message dispatch requires role or agent_id"; }
    \\    let req = #{
    \\        agent_id: aid,
    \\        intent: args.intent,
    \\        body: args.text
    \\    };
    \\    if "exchange_id" in args && args.exchange_id != () { req.exchange_id = args.exchange_id; }
    \\    if "references" in args && args.references != () { req.references = args.references; }
    \\    session::send_message(req)
    \\}
;

pub const status_script =
    \\let topo = if vars::has("orchestrator_topology") { vars::get("orchestrator_topology") } else { #{ nodes: #{}, edges: [] } };
    \\if topo == () || !("nodes" in topo) { return #{ roles: [] }; }
    \\let target_roles = if "roles" in args && args.roles != () { args.roles } else { topo.nodes.keys() };
    \\let rows = [];
    \\for r in target_roles {
    \\    if !(r in topo.nodes) { throw "INVALID_ARGUMENT: unknown role '" + r + "'"; }
    \\    let node = topo.nodes[r];
    \\    let st = session::job(#{ id: node.handle_id, action: "status" });
    \\    let row = #{
    \\        role: r,
    \\        target: node.target,
    \\        child_id: node.child_id,
    \\        agent_id: node.agent_id,
    \\        handle_id: node.handle_id,
    \\        status: st.status,
    \\        output: st.output,
    \\        failure: st.failure
    \\    };
    \\    if args.read_updates {
    \\        row.updates = session::job(#{
    \\            id: node.handle_id,
    \\            action: "read",
    \\            args: #{ max_bytes: args.max_bytes }
    \\        });
    \\    }
    \\    rows.push(row);
    \\}
    \\#{ roles: rows }
;

pub const wait_script =
    \\let topo = if vars::has("orchestrator_topology") { vars::get("orchestrator_topology") } else { #{ nodes: #{}, edges: [] } };
    \\if topo == () || !("nodes" in topo) { return #{ timed_out: false, elapsed_ms: 0, changed: false, roles: [] }; }
    \\let target_roles = if "roles" in args && args.roles != () { args.roles } else { topo.nodes.keys() };
    \\if target_roles.len() == 0 { return #{ timed_out: false, elapsed_ms: 0, changed: false, roles: [] }; }
    \\let base = #{};
    \\for r in target_roles {
    \\    if !(r in topo.nodes) { throw "INVALID_ARGUMENT: unknown role '" + r + "'"; }
    \\    let node = topo.nodes[r];
    \\    let st = session::job(#{ id: node.handle_id, action: "status" });
    \\    let end_cur = if "output" in st && st.output != () && "end_cursor" in st.output { st.output.end_cursor } else { 0 };
    \\    base[r] = "" + st.status + ":" + end_cur;
    \\}
    \\let elapsed = 0;
    \\let step = 250;
    \\let snapshots = [];
    \\let changed = false;
    \\loop {
    \\    snapshots = [];
    \\    for r in target_roles {
    \\        let node = topo.nodes[r];
    \\        let st = session::job(#{ id: node.handle_id, action: "status" });
    \\        let end_cur = if "output" in st && st.output != () && "end_cursor" in st.output { st.output.end_cursor } else { 0 };
    \\        let sig = "" + st.status + ":" + end_cur;
    \\        let is_terminal = st.status == "succeeded" || st.status == "failed" || st.status == "cancelled" || st.status == "interrupted";
    \\        if sig != base[r] || is_terminal { changed = true; }
    \\        snapshots.push(#{
    \\            role: r,
    \\            child_id: node.child_id,
    \\            handle_id: node.handle_id,
    \\            status: st.status,
    \\            output: st.output,
    \\            failure: st.failure
    \\        });
    \\    }
    \\    if changed || elapsed >= args.yield_ms { break; }
    \\    let remaining = args.yield_ms - elapsed;
    \\    let nap = if remaining < step { remaining } else { step };
    \\    session::sleep(#{ time_ms: nap });
    \\    elapsed += nap;
    \\}
    \\#{ timed_out: !changed, elapsed_ms: elapsed, changed: changed, roles: snapshots }
;

pub const close_script =
    \\let topo = if vars::has("orchestrator_topology") { vars::get("orchestrator_topology") } else { #{ nodes: #{}, edges: [] } };
    \\if topo == () || !("nodes" in topo) { return #{ closed: [] }; }
    \\let target_roles = if args.all { topo.nodes.keys() } else { args.roles };
    \\let closed = [];
    \\for r in target_roles {
    \\    if !(r in topo.nodes) { throw "INVALID_ARGUMENT: unknown role '" + r + "'"; }
    \\    let node = topo.nodes[r];
    \\    let res = session::delegate(#{
    \\        action: "close",
    \\        child_id: node.child_id,
    \\        target: node.target
    \\    });
    \\    try { session::job(#{ id: node.handle_id, action: "release" }); } catch {}
    \\    topo.nodes.remove(r);
    \\    let next_edges = [];
    \\    for e in topo.edges {
    \\        if e.from_role != r && e.to_role != r { next_edges.push(e); }
    \\    }
    \\    topo.edges = next_edges;
    \\    closed.push(#{ role: r, receipt: res });
    \\}
    \\vars::set_scoped("orchestrator_topology", topo, "visible", "persisted");
    \\#{ closed: closed, remaining_roles: topo.nodes.keys() }
;

pub const mcp_read_script =
    \\if vars::has("orchestrator_mcp") { vars::get("orchestrator_mcp") } else { #{} }
;

pub const mcp_put_script =
    \\let mcp = if vars::has("orchestrator_mcp") { vars::get("orchestrator_mcp") } else { #{} };
    \\if mcp == () { mcp = #{}; }
    \\mcp[args.alias] = args.entry;
    \\vars::set_scoped("orchestrator_mcp", mcp, "visible", "persisted");
    \\mcp[args.alias]
;

pub const mcp_remove_script =
    \\let mcp = if vars::has("orchestrator_mcp") { vars::get("orchestrator_mcp") } else { #{} };
    \\if mcp == () { mcp = #{}; }
    \\if args.alias in mcp { mcp.remove(args.alias); }
    \\vars::set_scoped("orchestrator_mcp", mcp, "visible", "persisted");
    \\#{ removed: args.alias }
;

pub const mount_inline_ref_script =
    \\let ref_id = refs::mount_inline("references", args.title, args.media_type, args.content, args.format);
    \\#{ ref_id: ref_id }
;
