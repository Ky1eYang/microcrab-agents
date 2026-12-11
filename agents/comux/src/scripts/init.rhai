vars::set_scoped("comux_env", args.comux_env, "visible", "persisted", ["client"]);
vars::set_scoped("comux_session_id", "", "visible", "persisted", ["client"]);
if args.excluded_tools.len() > 0 {
    session::exclude_tools(args.excluded_tools);
}
