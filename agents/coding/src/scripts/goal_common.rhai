fn trimmed(s) {
    let copy = "" + s;
    copy.trim();
    return copy;
}

fn trim_tail(list, max_len) {
    if list.len() <= max_len {
        return list;
    }
    let out = [];
    let i = list.len() - max_len;
    while i < list.len() {
        out.push(list[i]);
        i += 1;
    }
    return out;
}

fn read_goal() {
    let all = vars::get_all();
    if all == () || !("coding.goal" in all) {
        return ();
    }
    return all["coding.goal"];
}

fn persist_goal(g) {
    vars::set_scoped("coding.goal", g, "invisible", "persisted", ["agent"]);
}

fn pause_goal(g, reason) {
    g.status = "paused";
    g.authorized_turn_id = 0;
    g.last_wake_turn_id = 0;
    g.pending_turn_receipts = [];
    g.reason = reason;
    return g;
}

fn append_segment(g, seg) {
    let segs = if "history_segments" in g && g.history_segments != () {
        g.history_segments
    } else {
        []
    };
    if segs.len() >= 48 {
        segs = trim_tail(segs, 47);
        g.evidence_overflow = true;
    }
    segs.push(seg);
    g.history_segments = segs;
    return g;
}

fn segment_cost(seg) {
    let cost = 112;
    if "summary" in seg && seg.summary != () {
        cost += utf8_byte_len("" + seg.summary);
    }
    if "scope" in seg && seg.scope != () {
        cost += utf8_byte_len("" + seg.scope);
    }
    if "tool" in seg && seg.tool != () {
        cost += utf8_byte_len("" + seg.tool);
    }
    if "outcome" in seg && seg.outcome != () {
        cost += utf8_byte_len("" + seg.outcome);
    }
    return cost;
}
