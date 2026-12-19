let g = read_goal();
if g == () {
    return #{ action: "no_goal" };
}
if g.status != "active" {
    return #{ action: "not_active", status: g.status };
}

let outcome = args.outcome;
if outcome == 0 {
    return #{ action: "completed_turn" };
}

let reason = if outcome == 1 {
    "Paused after turn cancellation or stop request."
} else if outcome == 3 {
    "Paused after turn round budget ended."
} else {
    "Paused after turn failure or interruption."
};

g = pause_goal(g, reason);
persist_goal(g);
return #{ action: "fenced_paused", id: g.id, outcome: outcome };
