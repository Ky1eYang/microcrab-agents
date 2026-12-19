let g = read_goal();
if g == () || g.status != "active" {
    return #{ recorded: false };
}

let pending = if "pending_turn_receipts" in g && g.pending_turn_receipts != () {
    g.pending_turn_receipts
} else {
    []
};
if pending.len() >= 32 {
    pending = trim_tail(pending, 31);
    g.evidence_overflow = true;
}

let seq = if "next_segment_seq" in g && g.next_segment_seq != () {
    g.next_segment_seq
} else {
    1
};
g.next_segment_seq = seq + 1;

let kind = if "kind" in args && args.kind != () { args.kind } else { "execute" };
let summary = if "summary" in args && args.summary != () { args.summary } else { "" };
let resource_version = if "resource_version" in args { args.resource_version } else { () };
let process_id = if "process_id" in args { args.process_id } else { () };

pending.push(#{
    seq: seq,
    tool: args.tool,
    kind: kind,
    scope: args.scope,
    outcome: args.outcome,
    resource_version: resource_version,
    process_id: process_id,
    summary: summary
});
g.pending_turn_receipts = pending;
persist_goal(g);
return #{ recorded: true, seq: seq };
