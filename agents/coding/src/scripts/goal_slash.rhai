fn new_goal_record(objective, constraints, args, wm) {
    let id = "g_" + session::random_bytes(8);
    let wm_epoch = if wm != () { wm.epoch_id } else { args.epoch_id };
    let wm_gen = if wm != () { wm.baseline_generation } else { 0 };
    let wm_item = if wm != () { wm.item_index } else { -1 };
    let initial_decl = if constraints.len() > 0 {
        objective + "\n" + constraints[0]
    } else {
        objective
    };
    return #{
        id: id,
        status: "active",
        objective: objective,
        constraints: constraints,
        reason: "",
        blocker: "",
        initial_epoch_id: args.epoch_id,
        initial_turn_id: args.turn_id,
        authorized_epoch_id: args.epoch_id,
        authorized_turn_id: args.turn_id,
        initial_slash_turn_consumed: false,
        last_wake_epoch_id: 0,
        last_wake_turn_id: 0,
        last_turn_text_only: false,
        input_watermark_epoch: wm_epoch,
        input_watermark_gen: wm_gen,
        input_watermark_item: wm_item,
        verified_progress: [],
        eval_non_pass_streak: 0,
        next_segment_seq: 2,
        evidence_overflow: false,
        pending_turn_receipts: [],
        unsettled_jobs: [],
        unresolved_failures: [],
        history_segments: [
            #{
                seq: 1,
                turn_id: args.turn_id,
                source: "user_declaration",
                kind: "initial_goal",
                summary: utf8_truncate_prefix(initial_decl, 400)
            }
        ],
        last_evaluated_epoch_id: 0,
        last_evaluated_turn_id: 0,
        last_wake_disposition: ()
    };
}

let batch = slash::batch_facts();
let instruction = trimmed(args.raw_args);
let body = trimmed(batch.body.text);
if instruction.len() == 0 && body.len() == 0 {
    let current = read_goal();
    if current == () {
        return #{ status: "direct", message: "No active Coding goal." };
    }
    return #{ status: "summary", goal: current };
}

// Compose just one execution directive when a batch replaces its own goal.
for cmd in batch.commands {
    if cmd.index > args.batch_index && cmd.command == "goal"
        && (trimmed(cmd.raw_args).len() > 0 || body.len() > 0) {
        return #{ status: "direct", message: "Superseded by the next /goal in this submission." };
    }
}

let objective = if instruction.len() > 0 { instruction } else { body };
let constraints = if instruction.len() > 0 && body.len() > 0 { [body] } else { [] };
let created = new_goal_record(objective, constraints, args, batch.prior_direct_input_watermark);
persist_goal(created);
return #{ status: "continue", goal: created };
